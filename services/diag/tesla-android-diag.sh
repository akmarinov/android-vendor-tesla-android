#!/system/bin/sh
# TEMPORARY diagnostics for the offline-mode connectivity check on new Tesla firmware.
# Records what the car does on the hotspot: DNS queries, DHCP, pings, TCP connection
# attempts and TLS handshakes (server names), plus hotspot clients once a minute.
# Stream payloads are not captured.
#
# Collect with the Pi on a computer's USB port:
#   adb root && adb pull /data/vendor/tesla-android/diag
#   adb pull /data/vendor/tesla-android/lighttpd
# boot.0 is the current boot, boot.1 the one before, and so on.

DIAG=/data/vendor/tesla-android/diag
KEEP=5

mkdir -p "$DIAG"
rm -rf "$DIAG/boot.$((KEEP - 1))"
i=$((KEEP - 2))
while [ "$i" -ge 0 ]; do
  [ -d "$DIAG/boot.$i" ] && mv "$DIAG/boot.$i" "$DIAG/boot.$((i + 1))"
  i=$((i - 1))
done
OUT="$DIAG/boot.0"
mkdir -p "$OUT"

{
  echo "build: $(getprop ro.tesla-android.build.version)"
  echo "date: $(date) uptime: $(cat /proc/uptime)"
  getprop | grep -E 'tesla|softap|offline'
} > "$OUT/info.txt"

# dnsmasq logs queries/DHCP here (netd starts it with --log-queries --log-dhcp).
logcat -b main,system -v threadtime -f "$OUT/logcat-net.txt" -r 1024 -n 3 \
  dnsmasq:V hostapd:V netd:V TetherController:V Tethering:V SoftApManager:V '*:S' &

if [ -x /system/bin/tcpdump ]; then
  (
    # Restart whenever the hotspot interface comes back; run numbers cycle 1..10 so
    # disk use stays bounded (10 runs x 3 files x 2 MB per boot).
    runs=0
    while true; do
      while ! ip link show wlan0 > /dev/null 2>&1; do sleep 5; done
      runs=$((runs % 10 + 1))
      # UDP (DNS/DHCP), ICMP, TCP SYN/FIN/RST and TLS handshake records (for SNI).
      # -U writes each packet out at once (the sync loop below then stores it).
      tcpdump -i wlan0 -n -U -s 512 -C 2 -W 3 -w "$OUT/wlan0-run$runs.pcap" \
        'udp or icmp or icmp6 or (tcp[tcpflags] & (tcp-syn|tcp-fin|tcp-rst) != 0) or (tcp port 443 and tcp[((tcp[12] & 0xf0) >> 2)] = 0x16)' \
        > /dev/null 2>> "$OUT/tcpdump.err"
      sleep 5
    done
  ) &
else
  echo "tcpdump not in this build (user variant?)" > "$OUT/tcpdump.err"
fi

# The Pi loses power without a shutdown (the car cuts USB power), and written data sits in
# the page cache for up to ~30 s before the kernel stores it. Flush it to disk often.
while true; do
  sleep 10
  sync
done &

while true; do
  if [ -f "$OUT/clients.txt" ] && [ "$(stat -c %s "$OUT/clients.txt")" -gt 1048576 ]; then
    mv "$OUT/clients.txt" "$OUT/clients.old.txt"
  fi
  {
    echo "== $(date +%s) up $(cut -d' ' -f1 /proc/uptime)"
    ip neigh show dev wlan0 2> /dev/null
    iw dev wlan0 station dump 2> /dev/null | grep -E '^Station|connected time'
    iptables -t nat -L PREROUTING -v -n 2> /dev/null | grep -E '104\.248|216\.58'
  } >> "$OUT/clients.txt"
  sleep 60
done
