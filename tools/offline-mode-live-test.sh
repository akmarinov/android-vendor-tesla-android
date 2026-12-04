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
# To keep the fix across reboots and power cuts (stock images, where /vendor is a
# plain read-only ext4 without dm-verity):
#   tools/offline-mode-live-test.sh install    # then: adb reboot
#   tools/offline-mode-live-test.sh uninstall  # then: adb reboot
# "install" rewrites one path in /vendor/etc/init/init.tesla-android.rc directly on
# the block device: the preinstall service, which init starts at the end of every
# boot, then runs /data/vendor/ta/boot.sh (it still runs preinstall.sh itself). That
# script re-applies everything "apply" does. "uninstall" writes the original bytes back.
#   tools/offline-mode-live-test.sh wildcard on|off  # experiment, takes effect next boot:
#     answer every DNS name with the spoofed address (needs "install")
#   tools/offline-mode-live-test.sh lte on|off       # takes effect next boot: fail Tesla's
#     connectivity check so the car keeps its own LTE; open http://172.16.0.1 (needs "install")
# Run "uninstall" before a factory reset (the hook script lives on /data). An OTA update
# installs a fresh /vendor and so drops the hook by itself.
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
hook_dir=/data/vendor/ta
rc_prefix="service preinstall /system/bin/sh "
rc_orig="/vendor/etc/preinstall.sh"
rc_hook="/data/vendor/ta/boot.sh  " # same length as rc_orig: patched in place
icmp_rule="PREROUTING -d 104.248.101.213/32 -i wlan0 -p icmp -j DNAT --to-destination 172.16.0.1"

adb root > /dev/null
adb wait-for-device

# Prints the byte offset of the preinstall script path inside the /vendor block device,
# after checking the service line occurs exactly once with the expected path ($1).
rc_offset() {
  local want=$1 img found=0
  img=$(mktemp)
  # Drop the page cache first: an earlier in-place write went to the partition underneath,
  # so cached /vendor pages may still show the old bytes until a reboot.
  adb shell "sync; echo 3 > /proc/sys/vm/drop_caches"
  adb exec-out "dd if=$vendor_dev bs=1M 2> /dev/null" > "$img"
  python3 - "$img" "$rc_prefix" "$want" << 'PY'
import re, sys
data = open(sys.argv[1], 'rb').read()
prefix, want = sys.argv[2].encode(), sys.argv[3].encode()
hits = [m.start() for m in re.finditer(re.escape(prefix + want), data)]
if len(hits) != 1:
    sys.exit("expected exactly one preinstall service line, found %d" % len(hits))
print(hits[0] + len(prefix))
PY
  found=$?
  rm -f "$img"
  return $found
}

# /vendor sits on a read-only device-mapper device; the partition under it is writable.
# Prints "<partition> <byte offset>" for byte offset $1 of /vendor ($2 bytes long).
rc_target() {
  local off=$1 len=$2 sector=$(( $1 / 512 )) rest=$(( $1 % 512 )) mapped devnum devname
  [ $(( rest + len )) -le 512 ] || { echo "write would cross a sector boundary" >&2; return 1; }
  mapped=$(adb shell "dmctl table \$(cat /sys/block/$(basename "$vendor_dev")/dm/name)" | awk -v s="$sector" -v r="$rest" '
    $2 == "linear," { split($1, a, /[-:]/); if (s >= a[1] && s < a[2]) { print $3, ($4 + s - a[1]) * 512 + r; exit } }')
  [ -n "$mapped" ] || { echo "cannot map offset $off through the device-mapper table" >&2; return 1; }
  devnum=${mapped%% *}
  devname=$(adb shell "grep '^DEVNAME=' /sys/dev/block/$devnum/uevent" | tr -d '\r' | cut -d= -f2)
  [ -n "$devname" ] || { echo "cannot find the device node for $devnum" >&2; return 1; }
  echo "/dev/block/$devname ${mapped#* }"
}

# Writes $2 at byte offset $1 of /vendor (through the underlying partition) and verifies it.
rc_write() {
  local off=$1 text=$2 target dev poff
  target=$(rc_target "$off" "${#text}") || exit 1
  dev=${target% *} poff=${target#* }
  [ "$(adb exec-out "dd if=$dev bs=1 skip=$poff count=${#text} 2> /dev/null")" != "$text" ] || return 0
  adb shell "printf '%s' '$text' | dd of=$dev bs=1 seek=$poff conv=notrunc 2> /dev/null; sync"
  [ "$(adb exec-out "dd if=$dev bs=1 skip=$poff count=${#text} 2> /dev/null")" = "$text" ] \
    || { echo "verification failed at $dev offset $poff"; exit 1; }
}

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
  install)
    vendor_dev=$(adb shell mount | awk '$3 == "/vendor" { print $1 }')
    [ -n "$vendor_dev" ] || { echo "cannot find the /vendor block device"; exit 1; }
    vendor_table=$(adb shell "dmctl table \$(cat /sys/block/$(basename $vendor_dev)/dm/name)") \
      || { echo "cannot read the device-mapper table for /vendor"; exit 1; }
    ! grep -q verity <<< "$vendor_table" \
      || { echo "/vendor uses dm-verity; in-place edits would stop it booting"; exit 1; }
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    adb shell "umount $conf $page 2> /dev/null; true"
    adb shell cat "$conf" | sed '/^# Offline mode headers/,$d' > "$tmp/lighttpd.conf"
    cp "$tmp/lighttpd.conf" "$tmp/lighttpd-lte.conf"
    sed -n '/^# Offline mode: answer/,$p' "$repo/services/lighttpd/lighttpd.conf" >> "$tmp/lighttpd.conf"
    cat "$repo/tools/offline-mode-lte.conf" >> "$tmp/lighttpd-lte.conf"
    sed -n '/^# TEMPORARY diagnostics/,$p' "$repo/services/lighttpd/lighttpd.conf" >> "$tmp/lighttpd-lte.conf"
    adb shell "mkdir -p $hook_dir"
    adb push -q "$tmp/lighttpd.conf" "$hook_dir/lighttpd.conf"
    adb push -q "$tmp/lighttpd-lte.conf" "$hook_dir/lighttpd-lte.conf"
    adb shell "/vendor/bin/lighttpd -tt -f $hook_dir/lighttpd-lte.conf"
    adb push -q "$repo/services/lighttpd/www-default/online/status.html" "$hook_dir/status.html"
    adb push -q "$repo/services/diag/tesla-android-diag.sh" "$hook_dir/diag.sh"
    adb push -q "$repo/tools/offline-mode-boot-hook.sh" "$hook_dir/boot.sh"
    adb shell "/vendor/bin/lighttpd -tt -f $hook_dir/lighttpd.conf"
    if off=$(rc_offset "$rc_hook" 2> /dev/null); then
      echo "Boot hook already installed; files in $hook_dir refreshed."
    else
      off=$(rc_offset "$rc_orig")
      rc_write "$off" "$rc_hook"
      echo "Installed. Reboot to activate: adb reboot"
    fi
    ;;
  uninstall)
    vendor_dev=$(adb shell mount | awk '$3 == "/vendor" { print $1 }')
    off=$(rc_offset "$rc_hook")
    rc_write "$off" "$rc_orig"
    adb shell "rm -rf $hook_dir"
    echo "Uninstalled. Reboot to finish: adb reboot"
    ;;
  wildcard)
    case "${2:-}" in
      on) adb shell "[ -d $hook_dir ] && touch $hook_dir/wildcard-dns" \
            || { echo "run install first"; exit 1; } ;;
      off) adb shell "rm -f $hook_dir/wildcard-dns" ;;
      *) echo "usage: $0 wildcard on|off"; exit 2 ;;
    esac
    echo "Wildcard DNS $2 from the next boot (adb reboot, or plug the Pi into the car)."
    ;;
  lte)
    case "${2:-}" in
      on) adb shell "[ -f $hook_dir/lighttpd-lte.conf ] && touch $hook_dir/lte-mode" \
            || { echo "run install first"; exit 1; } ;;
      off) adb shell "rm -f $hook_dir/lte-mode" ;;
      *) echo "usage: $0 lte on|off"; exit 2 ;;
    esac
    echo "LTE mode $2 from the next boot (adb reboot, or plug the Pi into the car)."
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
    sed -n '2,35p' "$0"
    exit 2
    ;;
esac
