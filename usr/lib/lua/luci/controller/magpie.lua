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

-- 表单值只取第一个字符串。重复参数（?listen_lan=0&listen_lan=0、
-- 书签/脚本重放）在 LuCI 里是 table，to_bool(table) 会落回默认值，
-- 让"关闭局域网"这种开关静默翻回 true。
local function fv(name)
	local v = http.formvalue(name)
	if type(v) == "table" then v = v[1] end
	if v == nil then return nil end
	return tostring(v)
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

-- 版本探测要 fork 93MB 的 Go 二进制，不能每次 status（页面每 15s 轮询）都跑。
-- 结果落 /tmp 缓存文件，TTL 内直接读文件 —— Lua 变量是 per-dispatch 的，
-- 跨请求不保留，所以必须用文件。
local VERSION_CACHE = "/tmp/magpie-version.cache"

local function bin_version(bin, running)
	if not bin or bin == "" or not file_exec(bin) then return "" end

	local now = os.time()
	local cached = read_file(VERSION_CACHE, 512)
	if cached then
		local ts, path, ver = cached:match("^(%d+)\n([^\n]*)\n(.*)$")
		if ts and path == bin and (now - tonumber(ts)) < VERSION_TTL then
			return ver or ""
		end
	end

	-- 服务没跑时不必跑 --version（面板只需要知道装的是哪一版）
	local out = capture("timeout 3 " .. shq(bin) .. " --version 2>/dev/null", 8192)
	local value = ""
	local line = out:match("([^\r\n]+)")
	if line then
		line = trim(line)
		local sem = line:match("v?%d+%.%d+%.%d+[%w%.%-%+]*")
		value = sem or line:sub(1, 48)
	end

	local fh = io.open(VERSION_CACHE, "w")
	if fh then
		fh:write(tostring(now) .. "\n" .. bin .. "\n" .. value)
		fh:close()
	end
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

-- 显隐后的 key：只回前 4 位，够用户确认"是不是这个"，又不足以被读屏拿走
local function mask_key(k)
	if k == nil or k == "" then return "" end
	k = tostring(k)
	if #k <= 6 then return string.rep("•", #k) end
	return k:sub(1, 4) .. string.rep("•", 8)
end

-- 拼 host:port。IPv6 必须加方括号，否则 http://2001:db8::1:3430 永远打不开
local function hostport(host, port)
	host = trim(host or "")
	if host == "" then host = DEF_LAN_IP end
	host = host:gsub("/%d+$", "")            -- 去掉 uci 里可能带的 /24
	if host:find(":", 1, true) and not host:find("^%[") then
		host = "[" .. host .. "]"
	end
	return host .. ":" .. tostring(port)
end

function api_status()
	guard(function()
		local m, lan_ip = cfg_read()
		local data_dir, bin, bun = paths(m)

		local key   = sval(m, "web_key", "")
		local port  = tonumber(sval(m, "port", DEF_PORT)) or tonumber(DEF_PORT)
		local gw    = tonumber(sval(m, "gateway_port", DEF_GW_PORT)) or tonumber(DEF_GW_PORT)
		if port < 1024 or port > 65535 then port = tonumber(DEF_PORT) end
		if gw   < 1024 or gw   > 65535 then gw   = tonumber(DEF_GW_PORT) end

		local https = (sval(m, "tls_cert", "") ~= "" and sval(m, "tls_key", "") ~= "")
		local scheme = https and "https" or "http"

		local pid = find_pid(bin)
		local running = pid ~= nil
		local lan_on = to_bool(m["listen_lan"], true)

		-- key 不再明文下发：页面需要时走 api/reveal（POST、显式点击）
		local q = "?k=" .. urlencode(key)

		send({
			code         = 2000,
			running      = running,
			pid          = pid or 0,
			rss_kb       = running and read_rss(pid) or 0,
			version      = bin_version(bin, running),
			enabled      = to_bool(m["enabled"], true),
			mode         = sval(m, "mode", "serve"),
			port         = port,
			gateway_port = gw,
			listen_lan   = lan_on,
			gateway_only = to_bool(m["gateway_only"], true),
			key          = mask_key(key),
			key_set      = key ~= "",
			data_dir     = data_dir,
			url_local    = scheme .. "://127.0.0.1:" .. tostring(port) .. "/" .. q,
			-- listen_lan=0 时局域网链接必然是死的，不要展示
			url_lan      = lan_on and (scheme .. "://" .. hostport(lan_ip, port) .. "/" .. q) or "",
			fetched      = file_exec(bin),
			bun          = file_exec(bun),
			mirrors      = to_bool(m["mirrors"], true),
			no_accounts  = to_bool(m["no_accounts"], true),
			bin_path     = bin,
			ports_clash  = (port == gw)
		})
	end)
end

-- ---------------------------------------------------------------- API: reveal

-- 单独取明文 key：只有显式点击"显示"才调，且不落任何缓存
function api_reveal()
	guard(function()
		local m = cfg_read()
		local key = sval(m, "web_key", "")
		if key == "" then return fail("还没有设置网页密钥") end
		send({ code = 2000, key = key })
	end)
end

-- ---------------------------------------------------------------- API: control

function api_control()
	guard(function()
		local action = trim(fv("action") or "")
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

		-- 固定 /tmp 文件名会被本机任意进程预先软链到别的文件（我们以 root 写），
		-- 用 mktemp 拿一个只属于本次调用的路径。
		local script = table.concat({
			"o=$(mktemp /tmp/magpie-control.XXXXXX 2>/dev/null) || { echo '__RC__97'; exit 0; }",
			shq(INITD) .. " " .. action .. " > \"$o\" 2>&1",
			"rc=$?",
			"cat \"$o\"",
			"rm -f \"$o\"",
			"echo \"__RC__$rc\"",
			"exit 0",
		}, "; ")
		local out = capture(script, 16384) or ""
		-- 退出码由脚本自己打在最后一行，避免再跑一次 init（restart 不能跑两次）
		local rc = 0
		local body, tail = out:match("^(.-)__RC__(%d+)%s*$")
		if tail then
			out = body
			rc = tonumber(tail) or 0
		end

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

		local port = fv("port")
		if port ~= nil then
			local n = tonumber(trim(port))
			if not n or n ~= math.floor(n) or n < 1024 or n > 65535 then
				return fail("网页端口需为 1024-65535 的整数")
			end
			setopt("port", tostring(math.floor(n)))
		end

		local gw = fv("gateway_port")
		if gw ~= nil then
			local n = tonumber(trim(gw))
			if not n or n ~= math.floor(n) or n < 1024 or n > 65535 then
				return fail("网关端口需为 1024-65535 的整数")
			end
			setopt("gateway_port", tostring(math.floor(n)))
		end

		local mode = fv("mode")
		if mode ~= nil and trim(mode) ~= "" then
			mode = trim(mode)
			if mode ~= "serve" and mode ~= "web" then
				return fail("mode 只能是 serve 或 web")
			end
			setopt("mode", mode)
		end

		-- 端口不能相同：serve 会在同一端口先绑网关再绑页面，
		-- 结果是页面能开、/v1/models 永远超时
		local p1 = c:get("magpie", "main", "port")
		local p2 = c:get("magpie", "main", "gateway_port")
		if p1 and p2 and tostring(p1) == tostring(p2) then
			return fail("网页端口和网关端口不能相同（都是 " .. tostring(p1) .. "）")
		end

		-- enabled 之前不在这里，导致页面提示"自启已关闭"却没有任何开关能打开
		local bools = { "enabled", "listen_lan", "gateway_only", "mirrors", "no_accounts" }
		local i
		for i = 1, #bools do
			local v = fv(bools[i])
			if v ~= nil then
				setopt(bools[i], to_bool(v, true) and "1" or "0")
			end
		end

		if #changed == 0 then
			return fail("没有需要保存的字段")
		end

		-- commit 会失败（overlay 只读、flash 满、rpcd 无写权限）：
		-- 以前不检查，接口照样回 2000，用户以为存上了
		local ok, err = c:commit("magpie")
		if ok == false or (err ~= nil and ok ~= true) then
			return fail("写入 /etc/config/magpie 失败：" .. tostring(err or "uci commit 返回失败") ..
				"（overlay 只读或已满？）")
		end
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
		local sub = trim(fv("subaction") or "")
		local c = uci.cursor()

		if sub == "regen" then
			local k = random_key(KEY_LEN)
			if not k or #k < KEY_LEN then
				return fail("无法从 /dev/urandom 读取随机数")
			end
			c:set("magpie", "main", "web_key", k)
			local ok, err = c:commit("magpie")
			if ok == false or (err ~= nil and ok ~= true) then
				return fail("写入失败：" .. tostring(err or "uci commit 返回失败") ..
					"（新密钥没有保存，重启后会变）")
			end
			return send({ code = 2000, msg = "已生成新密钥，重启服务后生效", key = k })
		end

		if sub == "set" then
			local k = trim(fv("key") or "")
			if #k < KEY_MIN then
				return fail("密钥至少 " .. tostring(KEY_MIN) .. " 位")
			end
			if not k:match(KEY_PATTERN) then
				return fail("密钥只能包含字母、数字和 - . _ ~")
			end
			if #k > 128 then
				return fail("密钥最长 128 位（现在 " .. tostring(#k) .. " 位）")
			end
			-- 这是局域网里唯一的口令，16 个相同字符等于没有
			if k:match("^(.)%1+$") then
				return fail("密钥不能是同一个字符重复（换一个更随机的）")
			end
			c:set("magpie", "main", "web_key", k)
			local ok2, err2 = c:commit("magpie")
			if ok2 == false or (err2 ~= nil and ok2 ~= true) then
				return fail("写入失败：" .. tostring(err2 or "uci commit 返回失败"))
			end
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

		local latest = fv("latest")
		local args = ""
		if to_bool(latest, false) then
			args = " --latest"
		end

		-- 90MB 的下载远超 uhttpd 的请求超时（默认 60s）：后台跑，
		-- 页面靠 15s 轮询 status 的 fetched 字段与「查看日志」跟进。
		-- 日志放 data_dir/log，不再用 /tmp 固定名（本机进程可预先软链成任意文件，
		-- api/log 会把它读出来，等于任意文件读）
		local m = cfg_read()
		local data_dir = paths(m)
		sys.call("mkdir -p " .. shq(data_dir .. "/log") .. " 2>/dev/null")
		local tmp = data_dir .. "/log/fetch.log"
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
		local flog = data_dir .. "/log/fetch.log"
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
	-- acl_depends 把每个页面/接口绑到 rpcd 的 luci-app-magpie 组：
	-- 没有它，任何能登录 LuCI 的账号都能调这些接口。
	local p = entry({"admin", "services", "magpie"}, template("magpie/overview"), _("Magpie"), 42)
	p.leaf = true
	p.acl_depends = { "luci-app-magpie" }

	local apis = { "status", "reveal", "control", "save", "key", "fetch", "log" }
	local i
	for i = 1, #apis do
		local e = entry({"admin", "services", "magpie", "api", apis[i]}, call("api_" .. apis[i]))
		e.leaf = true
		e.acl_depends = { "luci-app-magpie" }
	end
end
