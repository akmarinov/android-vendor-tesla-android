#!/usr/bin/env bash
# TEMPORARY: try the offline-mode connectivity-check fix and the hotspot diagnostics on a
# Pi that is already running Tesla Android, without building or flashing an image.
#
# Changes last until the Pi reboots. Needs a userdebug build (adb root) and the Pi on this
# computer's USB port, powered from it, within Wi-Fi range of the car.
#
#   tools/offline-mode-live-test.sh apply     # patch the running Pi
#   (let the car join the Tesla-Android Wi-Fi and open the Tesla Android page)
#   tools/offline-mode-live-test.sh collect   # pull logs into ./ta-diag-<time>
#   tools/offline-mode-live-test.sh revert    # undo without rebooting
#
# Meant for images without the tesla-android-diag service: apply/revert stop every
# tcpdump and the diag logcat writer, including that service's.
#
# What "apply" does:
#   - serves Tesla's current 46-byte connectivity page with matching headers
#   - logs every non-Tesla-Android HTTP request with its User-Agent (lighttpd.probe.log)
#   - answers pings to the spoofed 104.248.101.213
#   - records DNS, DHCP, pings, connection attempts and TLS server names on wlan0
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
remote=/data/local/tmp/ta-live
conf=/vendor/tesla-android/lighttpd/lighttpd.conf
page=/vendor/tesla-android/lighttpd/www-default/online/status.html
icmp_rule="PREROUTING -d 104.248.101.213/32 -i wlan0 -p icmp -j DNAT --to-destination 172.16.0.1"

adb root > /dev/null
adb wait-for-device

stop_diag() {
  # The [x] pattern keeps pkill from matching this adb shell's own command line.
  adb shell "pkill -f '[t]a-live/diag.sh'; pkill -f '[l]ogcat -b main,system -v threadtime -f /data/vendor/tesla-android/diag'; pkill -x tcpdump; true"
}

case "${1:-}" in
  apply)
    stop_diag
    adb shell "umount $conf $page 2> /dev/null; mkdir -p $remote"
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    # The Pi's own config with its old connectivity-check blocks replaced by this repo's.
    adb shell cat "$conf" | sed '/^# Offline mode headers/,$d' > "$tmp/lighttpd.conf"
    sed -n '/^# Offline mode: answer/,$p' "$repo/services/lighttpd/lighttpd.conf" >> "$tmp/lighttpd.conf"
    adb push -q "$tmp/lighttpd.conf" "$remote/lighttpd.conf"
    adb push -q "$repo/services/lighttpd/www-default/online/status.html" "$remote/status.html"
    adb push -q "$repo/services/diag/tesla-android-diag.sh" "$remote/diag.sh"
    adb shell "/vendor/bin/lighttpd -tt -f $remote/lighttpd.conf"
    adb shell "mount -o bind $remote/lighttpd.conf $conf && mount -o bind $remote/status.html $page && stop lighttpd && start lighttpd"
    adb shell "iptables -t nat -C $icmp_rule 2> /dev/null || iptables -t nat -I $icmp_rule"
    adb shell "nohup sh $remote/diag.sh > /dev/null 2>&1 &"
    sleep 2
    adb shell "pidof lighttpd > /dev/null && pidof tcpdump > /dev/null" \
      && echo "Applied. Connect the car, open the Tesla Android page, then run: $0 collect" \
      || { echo "Something did not start; check: adb shell ps -A | grep -E 'lighttpd|tcpdump'"; exit 1; }
    ;;
  collect)
    out="ta-diag-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$out"
    adb shell "chmod -R a+r /data/vendor/tesla-android/diag /data/vendor/tesla-android/lighttpd" || true
    adb pull /data/vendor/tesla-android/diag "$out/" > /dev/null || true
    adb pull /data/vendor/tesla-android/lighttpd "$out/" > /dev/null || true
    adb logcat -d -b all > "$out/logcat-all.txt" || true
    adb shell "iptables -t nat -L -v -n" > "$out/iptables-nat.txt" || true
    echo "Saved to $out"
    ;;
  revert)
    stop_diag
    adb shell "umount $conf $page 2> /dev/null; stop lighttpd; start lighttpd; iptables -t nat -D $icmp_rule 2> /dev/null; true"
    echo "Reverted (a reboot also undoes everything)."
    ;;
  *)
    sed -n '2,24p' "$0"
    exit 2
    ;;
esac
