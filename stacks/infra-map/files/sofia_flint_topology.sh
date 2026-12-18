echo ---ADDR---; ip -j addr;
echo; echo ---ROUTE---; ip -j -4 route;
echo; echo ---BRLINK---; bridge -j link;
echo; echo ---BRVLAN---; bridge -j vlan;
echo; echo ---FDB---; bridge -j fdb show;
echo; echo ---SWITCH---; swconfig dev switch0 show 2>/dev/null | grep -E '^Port|link:';
echo ---UCI---; uci -q show network | grep -E '^network\.[^.=]+(\.(name|type|ports|ipaddr|netmask|proto|device|vlan_id|target|gateway|interface))?=';
uci -q show wireless | grep -E '^wireless\.[^.=]+(\.(ssid|network|disabled|device|mode|band))?=';
uci -q -X show port_forward | grep -E '^port_forward\.[^.=]+(\.(name|proto|src_dport|dest_ip|dest_port|enabled))?=';
echo ---ARP---; cat /proc/net/arp;
echo ---LEASES---; cat /tmp/dhcp.leases;
echo ---WIFI---; for i in $(ls /sys/class/net); do case $i in ra*) echo @$i; iwinfo $i info | head -1; iwinfo $i assoclist | grep -E '^[0-9A-F]{2}:';; esac; done
