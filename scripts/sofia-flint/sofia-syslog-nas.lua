-- The Flint's second syslog copy, over UDP to Log Center on the Synology NAS,
-- sent only while the Loki copy's receiver (system.log_ip, alloy-syslog on the
-- R730) does not accept a TCP connection. Each line Log Center stores wakes the
-- NAS disks, so a copy of every line kept them spinning around the clock.
-- Usage: lua sofia-syslog-nas.lua <hostname> <nas ip> <nas port> <loki ip> <loki port>
--
-- logread -r would send each line at its own level. Log Center mails on every
-- line at err or worse and can filter its mail only by severity or keyword,
-- not by host, and the GL MediaTek Wi-Fi stack logs routine events at err and
-- crit (wappd, kernel WiFi@ERROR). So this copy goes out at warning at most,
-- with the original level kept in the text ("[err] ..."). The Loki copy
-- (system.log_ip) keeps the real levels.
-- Installed by scripts/sofia-flint/provision.sh; tests: sofia_syslog_nas_test.py.

local FACILITY = {
	kern = 0, user = 1, mail = 2, daemon = 3, auth = 4, syslog = 5, lpr = 6,
	news = 7, uucp = 8, cron = 9, authpriv = 10, ftp = 11,
	local0 = 16, local1 = 17, local2 = 18, local3 = 19,
	local4 = 20, local5 = 21, local6 = 22, local7 = 23,
}
local SEVERITY = {
	emerg = 0, alert = 1, crit = 2, err = 3, warn = 4, warning = 4,
	notice = 5, info = 6, debug = 7,
}
local WORST = SEVERITY.warning

-- One line as `logread -f` prints it, e.g.
-- "Sat Dec 26 19:00:16 2026 daemon.err wappd[6967]: STA ... already in the list."
-- to an RFC 3164 packet.
local function format(line, host)
	local mon, day, clock, fac, sev, rest =
		line:match("^%a+ (%a+) +(%d+) (%d+:%d+:%d+) %d+ (%w+)%.(%w+) (.*)$")
	local f, s = FACILITY[fac], SEVERITY[sev]
	if not f or not s then
		return "<13>" .. line
	end
	if s < WORST then
		local tag, msg = rest:match("^([^%s:]*): (.*)$")
		if tag then
			rest = tag .. ": [" .. sev .. "] " .. msg
		else
			rest = "[" .. sev .. "] " .. rest
		end
		s = WORST
	end
	return string.format("<%d>%s %2d %s %s %s", f * 8 + s, mon, tonumber(day), clock, host, rest)
end

-- Decides which lines go to the NAS. It keeps the last RING_SECONDS of lines
-- and checks the Loki receiver at most once per PROBE_SECONDS, when a line
-- comes in. When the check fails it sends the kept lines, which logd may
-- already have lost on its broken connection, and then every line until a
-- check passes again. A line kept here may also have reached Loki; a duplicate
-- in Log Center is harmless.
local PROBE_SECONDS, RING_SECONDS, RING_MAX = 60, 300, 500

local function gate(now, loki_up)
	local ring, checked, down = {}, nil, false
	return function(packet)
		local t = now()
		while #ring > 0 and (#ring >= RING_MAX or t - ring[1][1] > RING_SECONDS) do
			table.remove(ring, 1)
		end
		if not checked or t - checked >= PROBE_SECONDS then
			checked = t
			local was_down = down
			down = not loki_up()
			if down and not was_down then
				local out = {}
				for _, kept in ipairs(ring) do
					out[#out + 1] = kept[2]
				end
				ring = {}
				out[#out + 1] = packet
				return out
			end
		end
		if down then
			return { packet }
		end
		ring[#ring + 1] = { t, packet }
		return {}
	end
end

if not arg then
	return { format = format, gate = gate }
end

-- procd starts services with SIGPIPE ignored, so a logread whose reader has
-- died never exits. logread writes its pid here; a new run stops the old one
-- (sofia-syslog-nas.init's stop_service does the same).
local PIDFILE = "/var/run/sofia-syslog-nas.logread"
local f = io.open(PIDFILE)
local pid = f and f:read("*n")
if f then f:close() end
local c = pid and io.open("/proc/" .. pid .. "/cmdline")
if c then
	if c:read("*a"):find(PIDFILE, 1, true) then os.execute("kill " .. pid) end
	c:close()
end

local socket = require("socket")
local host, ip, port = arg[1], arg[2], tonumber(arg[3])
local loki_ip, loki_port = arg[4], tonumber(arg[5])
local udp = assert(socket.udp())
assert(udp:setpeername(ip, port))

local function loki_up()
	local tcp = socket.tcp()
	tcp:settimeout(3)
	local ok = tcp:connect(loki_ip, loki_port)
	tcp:close()
	return ok ~= nil
end

local pass = gate(socket.gettime, loki_up)
-- -l 1: start from the newest line, so a restart resends one line, not the ring.
local log = assert(io.popen("exec /sbin/logread -f -l 1 -p " .. PIDFILE))
for line in log:lines() do
	for _, packet in ipairs(pass(format(line, host))) do
		udp:send(packet)
	end
end
