-- Wi-Fi client collector for prometheus-node-exporter-lua on the Sofia Flint 4.
-- The feed's wifi_stations package finds interfaces through netifd
-- (ubus network.wireless status). GL runs the MediaTek Wi-Fi outside netifd,
-- so that list is empty and the package exports nothing. This collector
-- finds the access-point interfaces in /sys/class/net instead and reads them
-- through iwinfo, which works. Copy it to /usr/lib/lua/prometheus-collectors/.
-- The metric names are those of the feed's wifi_stations collector, plus:
--   ssid label on wifi_stations, and hostname (from the DHCP leases)
--   on the per-client series.
local iwinfo = require "iwinfo"

local PREFIXES = { "ra", "rai", "rax" }
local MAX_INDEX = 15

-- Lease names first; a device with a fixed address has no lease, so the
-- reservation name (dhcp-host=MAC[,MAC],IP,NAME in the dnsmasq config) fills in.
local function lease_names()
  local names = {}
  local conf = io.popen("cat /var/etc/dnsmasq.conf.* 2>/dev/null")
  if conf then
    for line in conf:lines() do
      local fields = line:match("^dhcp%-host=(.+)$")
      if fields then
        local parts = {}
        for part in fields:gmatch("[^,]+") do parts[#parts + 1] = part end
        local name = parts[#parts]
        if not name:match("^set:") and not name:match("^%d+%.%d+%.%d+%.%d+$") then
          for _, part in ipairs(parts) do
            if part:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") then names[part:upper()] = name end
          end
        end
      end
    end
    conf:close()
  end
  local leases = io.open("/tmp/dhcp.leases", "r")
  if not leases then return names end
  for line in leases:lines() do
    local _, mac, _, name = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")
    if mac and name and name ~= "*" then names[mac:upper()] = name end
  end
  leases:close()
  return names
end

local function up_interfaces()
  local found = {}
  for _, prefix in ipairs(PREFIXES) do
    for index = 0, MAX_INDEX do
      local ifname = prefix .. index
      local state = get_contents("/sys/class/net/" .. ifname .. "/operstate")
      if state and state:match("^up") then found[#found + 1] = ifname end
    end
  end
  return found
end

local function scrape()
  local stations = metric("wifi_stations", "gauge")
  local signal = metric("wifi_station_signal_dbm", "gauge")
  local inactive = metric("wifi_station_inactive_milliseconds", "gauge")
  local tx_rate = metric("wifi_station_transmit_kilobits_per_second", "gauge")
  local rx_rate = metric("wifi_station_receive_kilobits_per_second", "gauge")
  local tx_packets = metric("wifi_station_transmit_packets_total", "counter")
  local rx_packets = metric("wifi_station_receive_packets_total", "counter")

  local names = lease_names()
  for _, ifname in ipairs(up_interfaces()) do
    local driver = iwinfo[iwinfo.type(ifname)]
    if driver then
      local ssid = driver.ssid(ifname) or ""
      local count = 0
      for mac, station in pairs(driver.assoclist(ifname) or {}) do
        count = count + 1
        local labels = { ifname = ifname, ssid = ssid, mac = mac, hostname = names[mac:upper()] or "" }
        if station.signal and station.signal ~= 0 then signal(labels, station.signal) end
        if station.inactive then inactive(labels, station.inactive) end
        if station.tx_rate and station.tx_rate ~= 0 then tx_rate(labels, station.tx_rate) end
        if station.rx_rate and station.rx_rate ~= 0 then rx_rate(labels, station.rx_rate) end
        if station.tx_packets then tx_packets(labels, station.tx_packets) end
        if station.rx_packets then rx_packets(labels, station.rx_packets) end
      end
      stations({ ifname = ifname, ssid = ssid }, count)
    end
  end
end

return { scrape = scrape }
