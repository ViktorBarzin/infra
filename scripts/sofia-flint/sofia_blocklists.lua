-- Block list collector for prometheus-node-exporter-lua on the Sofia Flint.
-- sofia-bans (sofia-bans.sh) writes /tmp/sofia-blocklists.prom after every
-- run; this turns its lines into two metrics:
--   sofia_blocklist_last_success_timestamp_seconds{list}  last good download
--   sofia_blocklist_entries{set,family}                    entries in each ipset
-- provision.sh copies it to /usr/lib/lua/prometheus-collectors/.
local function scrape()
  local f = io.open("/tmp/sofia-blocklists.prom")
  if not f then return end
  local fresh = metric("sofia_blocklist_last_success_timestamp_seconds", "gauge")
  local size = metric("sofia_blocklist_entries", "gauge")
  for line in f:lines() do
    local kind, name, family, value = line:match("^(%a+) (%S+) (%S+) (%d+)$")
    if kind == "fresh" then
      fresh({ list = name }, tonumber(value))
    elseif kind == "size" then
      size({ set = name, family = family }, tonumber(value))
    end
  end
  f:close()
end

return { scrape = scrape }
