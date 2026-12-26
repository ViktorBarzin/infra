echo enabled=$(uci -q get adguardhome.config.enabled); while read -r q; do case $q in ''|*[!0-9A-Za-z=:._\&-]*) exit 2;; esac; sofia-agh-querylog $q | tr -d '\n'; echo; done
