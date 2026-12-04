#!/system/bin/sh
# TEMPORARY boot hook installed by tools/offline-mode-live-test.sh install.
# init runs it as root at the end of every boot, in place of /vendor/etc/preinstall.sh,
# and it re-applies the offline-mode connectivity fix and starts the hotspot diagnostics.
D=/data/vendor/ta

# What the preinstall service normally does (first-boot app install).
sh /vendor/etc/preinstall.sh

# "LTE mode" ($D/lte-mode, "offline-mode-live-test.sh lte on") serves a config that fails
# Tesla's connectivity check, so the car keeps LTE for internet.
conf="$D/lighttpd.conf"
[ -f "$D/lte-mode" ] && [ -f "$D/lighttpd-lte.conf" ] && conf="$D/lighttpd-lte.conf"
if [ -f "$conf" ] && [ -f "$D/status.html" ]; then
  mount -o bind "$conf" /vendor/tesla-android/lighttpd/lighttpd.conf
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

# EXPERIMENT, on while $D/wildcard-dns exists ("offline-mode-live-test.sh wildcard on"):
# answer every DNS name with the spoofed address, so Tesla's cloud hostnames resolve and
# their connections reach the Pi (TLS to them still fails on the certificate). The car's
# queries to 172.16.0.1:53 are redirected to a second dnsmasq on port 5354; netd's own
# dnsmasq keeps doing DHCP.
if [ -f "$D/wildcard-dns" ]; then
  (
    while ! ip -4 addr show wlan0 2> /dev/null | grep -q 'inet 172\.16\.0\.1/'; do sleep 5; done
    for proto in udp tcp; do
      iptables -w -t nat -C PREROUTING -i wlan0 -p $proto --dport 53 -j REDIRECT --to-ports 5354 2> /dev/null \
        || iptables -w -t nat -I PREROUTING -i wlan0 -p $proto --dport 53 -j REDIRECT --to-ports 5354
    done
    while true; do
      dnsmasq --keep-in-foreground --port=5354 --no-resolv --no-hosts --user=root --pid-file \
        --listen-address=172.16.0.1 --bind-interfaces --log-queries \
        --address=/#/104.248.101.213 \
        --address=/youtu.be/216.58.215.78 --address=/www.youtu.be/216.58.215.78
      sleep 5
    done
  ) &
fi

[ -f "$D/diag.sh" ] && exec sh "$D/diag.sh"
