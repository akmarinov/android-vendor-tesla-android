#!/system/bin/sh
# TEMPORARY boot hook installed by tools/offline-mode-live-test.sh install.
# init runs it as root at the end of every boot, in place of /vendor/etc/preinstall.sh,
# and it re-applies the offline-mode connectivity fix and starts the hotspot diagnostics.
D=/data/vendor/ta

# What the preinstall service normally does (first-boot app install).
sh /vendor/etc/preinstall.sh

if [ -f "$D/lighttpd.conf" ] && [ -f "$D/status.html" ]; then
  mount -o bind "$D/lighttpd.conf" /vendor/tesla-android/lighttpd/lighttpd.conf
  mount -o bind "$D/status.html" /vendor/tesla-android/lighttpd/www-default/online/status.html
  stop lighttpd
  start lighttpd
fi

# Answer pings to the spoofed address once netd has installed its tether NAT rules.
rule="PREROUTING -d 104.248.101.213/32 -i wlan0 -p icmp -j DNAT --to-destination 172.16.0.1"
i=0
while [ "$i" -lt 120 ]; do
  if iptables -w -t nat -C $rule 2> /dev/null; then
    break
  fi
  if iptables -w -t nat -S PREROUTING 2> /dev/null | grep -q '104\.248\.101\.213'; then
    iptables -w -t nat -I $rule
  fi
  i=$((i + 1))
  sleep 5
done &

[ -f "$D/diag.sh" ] && exec sh "$D/diag.sh"
