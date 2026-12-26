-- Multi-WAN collector for prometheus-node-exporter-lua on the Sofia Flint.
-- kmwan, GL's failover, lists each line it tracks in /proc/gl-kmwan/config as
-- "<interface>:online" or "<interface>:offline"; this exports
--   sofia_kmwan_online{interface}  1 online, 0 offline
-- wan is A1, secondwan the backup line through rpi-sofia
-- (docs/architecture/networking.md, "Backup WAN through rpi-sofia").
-- provision.sh copies it to /usr/lib/lua/prometheus-collectors/.
local function scrape()
  local f = io.open("/proc/gl-kmwan/config")
  if not f then return end
  local online = metric("sofia_kmwan_online", "gauge")
  for line in f:lines() do
    local iface, state = line:match("^([%w_]+):(%a+)$")
    if iface then
      online({ interface = iface }, state == "online" and 1 or 0)
    end
  end
  f:close()
end

return { scrape = scrape }
