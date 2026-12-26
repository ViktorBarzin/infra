-- The Flint's second syslog copy, over UDP to Log Center on the Synology NAS.
-- Usage: lua sofia-syslog-nas.lua <hostname> <ip> <port>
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

if not arg then
	return { format = format }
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

local host, ip, port = arg[1], arg[2], tonumber(arg[3])
local udp = assert(require("socket").udp())
assert(udp:setpeername(ip, port))
-- -l 1: start from the newest line, so a restart resends one line, not the ring.
local log = assert(io.popen("exec /sbin/logread -f -l 1 -p " .. PIDFILE))
for line in log:lines() do
	udp:send(format(line, host))
end
