-- luci-app-magpie -- LuCI 控制器（Lua 兼容层，luci-compat + luci-lua-runtime）
--
-- 页面：服务 -> Magpie（template magpie/overview）
-- API ：admin/services/magpie/api/{status,control,save,key,fetch,log}
--
-- 约定：所有 API 一律 prepare_content("application/json") + write_json，
--       成功 {code=2000,...}，失败 {code=4001,msg=...}。
-- 数据源：/etc/config/magpie（section main）、/proc、$data_dir/bin/magpie、
--        /etc/init.d/magpie、/usr/sbin/magpie-fetch（见 SPEC.md）。

module("luci.controller.magpie", package.seeall)

local ok_fs, fs = pcall(require, "nixio.fs")
if not ok_fs then fs = nil end

local uci  = require "luci.model.uci"
local sys  = require "luci.sys"
local http = require "luci.http"

-- ---------------------------------------------------------------- 常量

local DEF_DATA_DIR = "/mnt/magpie/home"
local DEF_BUN_PATH = "/mnt/magpie/bun/magpie-bun"
local DEF_PORT     = "3430"
local DEF_GW_PORT  = "3425"
local DEF_LAN_IP   = "192.168.1.1"

local INITD   = "/etc/init.d/magpie"
local FETCHER = "/usr/sbin/magpie-fetch"

local KEY_CHARSET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
local KEY_LEN     = 32
local KEY_MIN     = 16
local KEY_PATTERN = "^[A-Za-z0-9%-%._~]+$"

local TAIL_BYTES  = 2000     -- api/fetch 输出尾部上限
local LOG_LINES   = 100      -- api/log 行数上限
local LOG_BYTES   = 65536    -- 读日志时先截尾的字节数

local VERSION_TTL = 60       -- --version 结果缓存秒数

-- ---------------------------------------------------------------- 基础工具

local function shq(s)
	return "'" .. tostring(s or ""):gsub("'", "'\\''") .. "'"
end

local function trim(s)
	if not s then return "" end
	return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function read_file(path, maxbytes)
	local fh = io.open(path, "rb")
	if not fh then return nil end
	local data
	if maxbytes then
		data = fh:read(maxbytes)
	else
		data = fh:read("*a")
	end
	fh:close()
	return data
end

local function file_exists(path)
	if fs and fs.access then
		return fs.access(path) and true or false
	end
	return sys.call("test -e " .. shq(path)) == 0
end

local function file_exec(path)
	if not path or path == "" then return false end
	if fs and fs.access then
		return fs.access(path, "x") and true or false
	end
	return sys.call("test -x " .. shq(path)) == 0
end

-- 只读 popen：用标准 io.popen。
-- 真机（ImmortalWrt 25.12 / LuCI 26.298）实测：nixio 兼容层的 fs.popen 返回的
-- 对象在 :read() 时抛 "loop in gettable"，整条 API 直接 500，所以不再优先用它。
local function popen_ro(cmd)
	local ok, h = pcall(io.popen, cmd, "r")
	if ok and h then return h end
	if fs and fs.popen then
		local ok2, h2 = pcall(fs.popen, cmd, "r")
		if ok2 and h2 then return h2 end
	end
	return nil
end

local function capture(cmd, maxbytes)
	local fh = popen_ro(cmd)
	if not fh then return "" end
	local ok, data = pcall(function() return fh:read("*a") end)
	pcall(function() fh:close() end)
	if not ok or not data then data = "" end
	if maxbytes and #data > maxbytes then
		data = data:sub(1, maxbytes)
	end
	return data
end

-- 从 s 的尾部截取不超过 n 字节，不切碎 UTF-8，尽量从行首开始
local function tail_bytes(s, n)
	if not s or s == "" then return "" end
	if #s <= n then return s end
	local cut = #s - n + 1
	while cut < #s do
		local b = s:byte(cut)
		if b and b >= 0x80 and b < 0xC0 then
			cut = cut + 1
		else
			break
		end
	end
	local nl = s:find("\n", cut, true)
	if nl and (nl - cut) < 400 then cut = nl + 1 end
	return s:sub(cut)
end

local function tail_lines(text, n)
	if not text or text == "" then return "" end
	local lines = {}
	for line in (text .. "\n"):gmatch("(.-)\n") do
		lines[#lines + 1] = line
	end
	if #lines > 0 and lines[#lines] == "" then
		table.remove(lines)
	end
	local first = #lines - n + 1
	if first < 1 then first = 1 end
	local out = {}
	for i = first, #lines do
		out[#out + 1] = lines[i]
	end
	return table.concat(out, "\n")
end

local function to_bool(v, default)
	if v == nil then return default and true or false end
	v = tostring(v):lower()
	if v == "" then return default and true or false end
	if v == "1" or v == "true" or v == "on" or v == "yes" or v == "enabled" then
		return true
	end
	if v == "0" or v == "false" or v == "off" or v == "no" or v == "disabled" then
		return false
	end
	return default and true or false
end

local function urlencode(s)
	return (tostring(s or ""):gsub("[^%w%-%._~]", function(c)
		return string.format("%%%02X", string.byte(c))
	end))
end

local function basename(p)
	if not p or p == "" then return "" end
	return (p:match("([^/]+)$")) or p
end

-- ---------------------------------------------------------------- 配置读取

-- 返回 magpie.main 的整表与 network.lan.ipaddr
local function cfg_read()
	local c = uci.cursor()
	local main = c:get_all("magpie", "main") or {}
	local lan_ip = nil
	local ok, v = pcall(function() return c:get("network", "lan", "ipaddr") end)
	-- uci 的 ipaddr 可能是列表（table）：取第一个，别把 table 拼进 URL
	if ok then
		if type(v) == "table" then
			lan_ip = v[1]
		else
			lan_ip = v
		end
	end
	return main, lan_ip
end

local function sval(t, k, d)
	local v = t[k]
	if v == nil or v == "" then return d end
	return tostring(v)
end

-- data_dir / 二进制 / bun 三个派生路径
local function paths(m)
	local data_dir = sval(m, "data_dir", DEF_DATA_DIR)
	local bin = sval(m, "bin", "")
	if bin == "" then bin = data_dir .. "/bin/magpie" end
	local bun = sval(m, "bun_path", DEF_BUN_PATH)
	return data_dir, bin, bun
end

-- ---------------------------------------------------------------- 进程探测

local function proc_entries()
	local out = {}
	if fs and fs.dir then
		local ok, iter = pcall(fs.dir, "/proc")
		if ok and iter then
			local ok2 = pcall(function()
				for name in iter do
					if name then out[#out + 1] = name end
				end
			end)
			if ok2 then return out end
		end
	end
	local txt = capture("ls -1 /proc 2>/dev/null")
	for name in txt:gmatch("[^\r\n]+") do
		out[#out + 1] = name
	end
	return out
end

local function cmdline_args(pid)
	local cl = read_file("/proc/" .. tostring(pid) .. "/cmdline", 4096)
	if not cl or cl == "" then return nil end
	local a = {}
	for part in (cl .. "\0"):gmatch("([^%z]*)%z") do
		if part ~= "" then a[#a + 1] = part end
	end
	if #a == 0 then return nil end
	return a
end

-- 先找 pidfile，再扫 /proc：优先 argv[0] 完全等于 bin，其次 basename 相等
local function find_pid(bin)
	local pidfiles = { "/var/run/magpie.pid", "/tmp/magpie.pid" }
	local i
	for i = 1, #pidfiles do
		local d = read_file(pidfiles[i], 64)
		local p = d and d:match("(%d+)")
		if p and file_exists("/proc/" .. p) then
			local a = cmdline_args(p)
			if a and a[1] and a[1]:find("magpie", 1, true) then
				return tonumber(p)
			end
		end
	end

	local want = basename(bin)
	local pids = proc_entries()
	local found = nil
	local fallback = nil

	for i = 1, #pids do
		local pid = pids[i]:match("^(%d+)$")
		if pid then
			local a = cmdline_args(pid)
			if a and a[1] then
				if a[1] == bin then
					found = tonumber(pid)
					break
				end
				if not fallback and basename(a[1]) == want then
					fallback = tonumber(pid)
				end
				-- 包装脚本没有 exec 的情况：sh <bin> ...
				if not fallback and a[2] == bin then
					local b1 = basename(a[1])
					if b1 == "sh" or b1 == "ash" or b1 == "bash" then
						fallback = tonumber(pid)
					end
				end
			end
		end
	end

	return found or fallback
end

local function read_rss(pid)
	local s = read_file("/proc/" .. tostring(pid) .. "/status", 8192)
	if not s then return 0 end
	local kb = s:match("VmRSS:%s*(%d+)%s*kB")
	return tonumber(kb) or 0
end

-- ---------------------------------------------------------------- 版本

local _v_path, _v_value, _v_time = nil, "", 0

local function bin_version(bin)
	if not bin or bin == "" or not file_exec(bin) then return "" end
	local now = os.time()
	if _v_path == bin and (now - _v_time) < VERSION_TTL then
		return _v_value
	end
	local out = capture("timeout 3 " .. shq(bin) .. " --version 2>/dev/null", 8192)
	local value = ""
	local line = out:match("([^\r\n]+)")
	if line then
		line = trim(line)
		local sem = line:match("v?%d+%.%d+%.%d+[%w%.%-%+]*")
		if sem then
			value = sem
		else
			value = line:sub(1, 48)
		end
	end
	_v_path, _v_value, _v_time = bin, value, now
	return value
end

-- ---------------------------------------------------------------- 响应

local function send(obj)
	http.header("Cache-Control", "no-store, no-cache, must-revalidate")
	http.prepare_content("application/json")
	http.write_json(obj)
end

local function fail(msg)
	send({ code = 4001, msg = tostring(msg or "操作失败") })
end

-- 包一层 pcall：任何 Lua 异常都变成 4001，不吐 500 页面
local function guard(fn)
	local ok, err = pcall(fn)
	if not ok then
		fail("内部错误：" .. tostring(err))
	end
end

-- ---------------------------------------------------------------- API: status

function api_status()
	guard(function()
		local m, lan_ip = cfg_read()
		local data_dir, bin, bun = paths(m)

		local key   = m["web_key"] or ""
		local port  = tonumber(sval(m, "port", DEF_PORT)) or tonumber(DEF_PORT)
		local gw    = tonumber(sval(m, "gateway_port", DEF_GW_PORT)) or tonumber(DEF_GW_PORT)
		local https = (sval(m, "tls_cert", "") ~= "" and sval(m, "tls_key", "") ~= "")
		local scheme = https and "https" or "http"

		local ip = trim(lan_ip or "")
		if ip == "" then ip = DEF_LAN_IP end
		ip = ip:gsub("/%d+$", "")

		local pid = find_pid(bin)
		local running = pid ~= nil

		local query = "?k=" .. urlencode(key)

		send({
			code         = 2000,
			running      = running,
			pid          = pid or 0,
			rss_kb       = running and read_rss(pid) or 0,
			version      = bin_version(bin),
			enabled      = to_bool(m["enabled"], true),
			mode         = sval(m, "mode", "serve"),
			port         = port,
			gateway_port = gw,
			listen_lan   = to_bool(m["listen_lan"], true),
			gateway_only = to_bool(m["gateway_only"], true),
			key          = key,
			data_dir     = data_dir,
			url_local    = scheme .. "://127.0.0.1:" .. tostring(port) .. "/" .. query,
			url_lan      = scheme .. "://" .. ip .. ":" .. tostring(port) .. "/" .. query,
			fetched      = file_exec(data_dir .. "/bin/magpie"),
			bun          = file_exec(bun),
			mirrors      = to_bool(m["mirrors"], true),
			no_accounts  = to_bool(m["no_accounts"], true),
			bin_path     = bin
		})
	end)
end

-- ---------------------------------------------------------------- API: control

function api_control()
	guard(function()
		local action = trim(http.formvalue("action") or "")
		if action ~= "start" and action ~= "stop" and action ~= "restart" then
			return fail("未知操作：" .. action)
		end
		if not file_exists(INITD) then
			return fail("找不到服务脚本 " .. INITD)
		end

		-- start_service 在二进制缺失时直接 return 1（只写 syslog），
		-- 这里先挡一层，给出能看懂的原因
		local m = cfg_read()
		local _, bin = paths(m)
		if (action == "start" or action == "restart") and not file_exec(bin) then
			return fail("本体未下载（" .. bin .. "），先点「下载本体」")
		end

		local tmp = "/tmp/magpie-control.out"
		local rc = sys.call(INITD .. " " .. action .. " > " .. tmp .. " 2>&1")
		local out = read_file(tmp, 8192) or ""
		os.remove(tmp)

		if rc ~= 0 then
			local msg = trim(out)
			if msg == "" then msg = "服务脚本返回 " .. tostring(rc) end
			return send({ code = 4001, msg = msg, action = action, rc = rc })
		end

		-- start_service 首行就是 [ enabled = 1 ] || return 0，enabled=0 时 start 是空操作
		local msg = "已执行 " .. action
		if action == "start" and not to_bool(m["enabled"], true) then
			msg = "已执行 start，但开机自启 enabled=0，服务不会启动"
		end

		send({
			code   = 2000,
			msg    = msg,
			action = action,
			rc     = rc,
			output = tail_bytes(out, TAIL_BYTES)
		})
	end)
end

-- ---------------------------------------------------------------- API: save

function api_save()
	guard(function()
		local c = uci.cursor()
		local changed = {}

		local function setopt(k, v)
			c:set("magpie", "main", k, v)
			changed[#changed + 1] = k
		end

		local port = http.formvalue("port")
		if port ~= nil then
			local n = tonumber(trim(port))
			if not n or n ~= math.floor(n) or n < 1024 or n > 65535 then
				return fail("网页端口需为 1024-65535 的整数")
			end
			setopt("port", tostring(math.floor(n)))
		end

		local gw = http.formvalue("gateway_port")
		if gw ~= nil then
			local n = tonumber(trim(gw))
			if not n or n ~= math.floor(n) or n < 1024 or n > 65535 then
				return fail("网关端口需为 1024-65535 的整数")
			end
			setopt("gateway_port", tostring(math.floor(n)))
		end

		local mode = http.formvalue("mode")
		if mode ~= nil and trim(mode) ~= "" then
			mode = trim(mode)
			if mode ~= "serve" and mode ~= "web" then
				return fail("mode 只能是 serve 或 web")
			end
			setopt("mode", mode)
		end

		local bools = { "listen_lan", "gateway_only", "mirrors", "no_accounts" }
		local i
		for i = 1, #bools do
			local v = http.formvalue(bools[i])
			if v ~= nil then
				setopt(bools[i], to_bool(v, true) and "1" or "0")
			end
		end

		if #changed == 0 then
			return fail("没有需要保存的字段")
		end

		c:commit("magpie")
		send({ code = 2000, msg = "已保存", changed = changed })
	end)
end

-- ---------------------------------------------------------------- API: key

local function random_key(n)
	local fh = io.open("/dev/urandom", "rb")
	if not fh then return nil end
	local out, need = {}, n
	while need > 0 do
		local chunk = fh:read(64)
		if not chunk or #chunk == 0 then
			fh:close()
			return nil
		end
		local i = 1
		while i <= #chunk and need > 0 do
			local b = chunk:byte(i)
			-- 248 = 62 * 4，取模前先丢掉偏置区间，保证均匀
			if b < 248 then
				local idx = (b % 62) + 1
				out[#out + 1] = KEY_CHARSET:sub(idx, idx)
				need = need - 1
			end
			i = i + 1
		end
	end
	fh:close()
	return table.concat(out)
end

function api_key()
	guard(function()
		local sub = trim(http.formvalue("subaction") or "")
		local c = uci.cursor()

		if sub == "regen" then
			local k = random_key(KEY_LEN)
			if not k or #k < KEY_LEN then
				return fail("无法从 /dev/urandom 读取随机数")
			end
			c:set("magpie", "main", "web_key", k)
			c:commit("magpie")
			return send({ code = 2000, msg = "已生成新密钥，重启服务后生效", key = k })
		end

		if sub == "set" then
			local k = trim(http.formvalue("key") or "")
			if #k < KEY_MIN then
				return fail("密钥至少 " .. tostring(KEY_MIN) .. " 位")
			end
			if not k:match(KEY_PATTERN) then
				return fail("密钥只能包含字母、数字和 - . _ ~")
			end
			c:set("magpie", "main", "web_key", k)
			c:commit("magpie")
			return send({ code = 2000, msg = "密钥已保存，重启服务后生效", key = k })
		end

		fail("未知子操作：" .. sub)
	end)
end

-- ---------------------------------------------------------------- API: fetch

function api_fetch()
	guard(function()
		if not file_exec(FETCHER) then
			return fail("找不到可执行的 " .. FETCHER)
		end

		local latest = http.formvalue("latest")
		local args = ""
		if to_bool(latest, false) then
			args = " --latest"
		end

		-- 90MB 的下载远超 uhttpd 的请求超时（默认 60s）：后台跑，
		-- 页面靠 15s 轮询 status 的 fetched 字段与「查看日志」跟进。
		local tmp = "/tmp/magpie-fetch.log"
		os.remove(tmp)
		sys.call("nohup " .. FETCHER .. args .. " > " .. shq(tmp) .. " 2>&1 &")

		send({ code = 2000, msg = "已开始下载（约 90MB，完成后自动重启服务）", started = true })
	end)
end

-- ---------------------------------------------------------------- API: log

function api_log()
	guard(function()
		local m = cfg_read()
		local data_dir = paths(m)
		local logfile = data_dir .. "/log/magpie.log"
		local text, source

		if file_exists(logfile) then
			text = capture("tail -c " .. tostring(LOG_BYTES) .. " " .. shq(logfile) .. " 2>/dev/null")
			source = "file"
		else
			text = capture("logread -e magpie 2>/dev/null")
			source = "logread"
		end

		-- 下载本体的输出单独落一个文件，拼在后面，省得用户去猜
		local flog = "/tmp/magpie-fetch.log"
		if file_exists(flog) then
			local f = capture("tail -c " .. tostring(LOG_BYTES) .. " " .. shq(flog) .. " 2>/dev/null")
			if f ~= nil and trim(f) ~= "" then
				text = text .. "\n--- magpie-fetch ---\n" .. f
				source = source .. "+fetch"
			end
		end

		send({
			code   = 2000,
			source = source,
			path   = logfile,
			text   = tail_lines(text, LOG_LINES)
		})
	end)
end

-- ---------------------------------------------------------------- 路由

function index()
	entry({"admin", "services", "magpie"}, template("magpie/overview"), _("Magpie"), 42).leaf = true

	entry({"admin", "services", "magpie", "api", "status"},  call("api_status")).leaf = true
	entry({"admin", "services", "magpie", "api", "control"}, call("api_control")).leaf = true
	entry({"admin", "services", "magpie", "api", "save"},    call("api_save")).leaf = true
	entry({"admin", "services", "magpie", "api", "key"},     call("api_key")).leaf = true
	entry({"admin", "services", "magpie", "api", "fetch"},   call("api_fetch")).leaf = true
	entry({"admin", "services", "magpie", "api", "log"},     call("api_log")).leaf = true
end
