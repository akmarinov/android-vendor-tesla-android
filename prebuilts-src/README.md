# arm64 prebuilt sources

Reproducible build recipe for the two arm64 (`aarch64-linux-android`) binaries
committed in this repo:

| committed file | device path | built by |
|---|---|---|
| `services/lighttpd/lighttpd` | `/vendor/bin/lighttpd` | `build-arm64.sh` |
| `services/iosTethering/bin/usbmuxd` | `/system/bin/usbmuxd` | `build-arm64.sh` |

Both are single static binaries: OpenSSL, zlib, PCRE2, curl and the whole
libimobiledevice stack are linked in, so the binaries need **bionic only**
(`libc.so`, `libm.so`, `libdl.so`). Nothing else from the build tree is
shipped — no `.so` files.

`build-arm64.sh` downloads the exact tarballs (pinned by sha256), verifies
them, applies the patches in `patches/`, builds everything and runs the
post-build checks (AArch64, PIE, bionic-only `NEEDED`, no `RPATH`, version
strings).

## Versions

| component | version | notes |
|---|---|---|
| Android NDK | r27d (r27.3.13750724), clang r5638803 | target `aarch64-linux-android`, **min API 34**, PIE, `-z max-page-size=16384`, stripped; zip sha256 `e69092f9d2bf5ad1199039880a14eb91c03cc971ab5c6968fc08a8e6b84e7bb7` |
| lighttpd | 1.4.85 | static-plugin build (`LIGHTTPD_STATIC=yes`), autoconf (not meson) |
| OpenSSL | 3.5.9 LTS | static; `no-shared no-tests no-apps no-engine no-legacy no-comp no-dso` |
| zlib | 1.4 | static (`--static`) |
| PCRE2 | 10.49 | 8-bit only, static |
| curl | 8.15.0 | static, HTTPS only, CA path `/system/etc/security/cacerts`; needed by libtatsu |
| libplist | 2.8.1 | static |
| libimobiledevice-glue | 1.3.3 | static |
| libusb | 1.0.30 | static, `--disable-udev` (Android/`libusb` hotplug path), `--disable-log` |
| libtatsu | 1.1.1 | static (libimobiledevice requires it) |
| libusbmuxd | 2.1.1 | static |
| libimobiledevice | 1.4.0 | static, `--with-openssl --without-readline` |
| usbmuxd | `1.1.1.git20261120` | master @ `7bcdc4104da6db55af3275da3e0ec86996c0f6ab` (2026-11-22), `--without-systemd --without-udev`; no published release is new enough (1.1.1 predates libusbmuxd 2.x) |

lighttpd's compiled-in modules are `access accesslog alias auth authn_file
deflate dirlisting expire indexfile openssl proxy redirect rewrite setenv
staticfile`. `mod_h2` is deliberately **not** registered: `plugins_load()` in
the static build then clears `h2proto`, so ALPN offers `http/1.1` only — the
behaviour of the 1.4.58 binary these replace. curl and the idevice tools built
along the way (`iproxy`, `ideviceinfo`, …) are not installed by `vendor.mk` and
are not shipped.

## patches/

Each diff is against the pristine upstream tree (verified to apply with
`patch -p1` after a clean extract) and nothing else is modified anywhere.

* `lighttpd-static-modules.patch` — rewrites the `LIGHTTPD_STATIC` branch of
  `src/Makefile.am` down to the modules this deployment needs (drops
  ajp13/cgi/evhost/extforward/fastcgi/rrdtool/scgi/simple_vhost/sockproxy/ssi/
  status/userdir/vhostdb/webdav/h2 and the DB, Lua, Kerberos, LDAP, PAM and
  alternate-TLS conditionals there) and adds `src/plugin-static.h`, the
  `PLUGIN_INIT()` list lighttpd's documented static-plugin mechanism expects.
  Fewer modules = smaller binary and no `dlopen()` path at all.
* `lighttpd-mod_openssl-3.5x.patch` — upstream 1.4.85 warns "openssl is out of
  support" for every build except exactly `0x30500000` (3.5.0). The check is a
  typo: the whole 3.5.x LTS line is supported. Patched to exempt
  `>= 0x30500000`; without it the server logs a false EOL error on every
  start with OpenSSL 3.5.9.
* `usbmuxd-android.patch`
  * `-f` / `--foreground` accepted as a no-op. Master replaced `--foreground`
    with `--background`, so `init.tesla-android.rc`'s
    `usbmuxd -f -n -z` would hit `usage(); exit(2)` and the service would
    loop. (The first revision of this patch only added `f` to the optstring;
    with no `case 'f'` the flag still fell into `default:` and exited 2 —
    confirmed by disassembling the shipped binary and by a host harness of
    `parse_opts`. The patch now adds the handler, so `-f` is truly ignored.)
  * `DEFAULT_LOCKFILE` → `/data/local/tmp/usbmuxd.pid` (was
    `/var/run/usbmuxd.pid`), matching the pidfile baked into the previous
    on-device build; `/var/run` is not writable that early on this device.
  * pair-record directory on Android → `/data/local/tmp/lockdown` (was
    `/var/lib/lockdown`; `/var/lib` does not exist at boot on Android).
    `conf.c` already creates it with `mkdir_with_parents(..., 0755)`.
  * The listening socket stays the default `/var/run/usbmuxd`, which is what
    libusbmuxd clients (and the previous binary) use.

## build

```sh
export ANDROID_NDK_HOME=/path/to/android-ndk-r27d
./build-arm64.sh -o /tmp/ab/out -c /tmp/ab/dl -j 8
```

* `-o` output dir for `lighttpd` + `usbmuxd` (default `./out`), `-c` tarball
  cache (default `<out>/../dl`; tarballs are looked up there first, then
  downloaded and stored, so re-runs need no network), `-w` scratch dir
  (default `<out>/work`, logs in `<out>/work/logs`), `-j` jobs.
* Host needs: bash, curl, tar (gz/bz2/xz), make, perl, patch, pkg-config, and
  autoconf + automake + libtool (`glibtoolize` on macOS) — the lighttpd
  tarball ships no `configure`, and usbmuxd comes from a git archive.
  Developed on macOS/arm64; on Linux the script uses the `linux-x86_64` NDK
  host directory.
* `vendor.mk` install rules are unchanged: overwrite
  `services/lighttpd/lighttpd` and `services/iosTethering/bin/usbmuxd` with the
  two outputs (no other files go into the image).
* `SOURCE_DATE_EPOCH` is pinned (2026-11-22T16:38:07Z) so OpenSSL's `built on:`
  string matches the shipped binaries.

## Reproducibility

The build is *source*-reproducible: same NDK, same pinned tarballs, same
patches, same flags, no network beyond the pinned URLs. It is **not**
bit-reproducible, so a rebuild elsewhere will not reproduce the shipped
sha256 below:

* absolute paths under the `-w` work directory are baked in: lighttpd's
  `LIBRARY_DIR`/`SBIN_DIR` come from `--prefix`, and OpenSSL embeds the
  `--sysroot=` of its toolchain shim plus `ENGINESDIR`/`MODULESDIR`. Source paths
  in `__FILE__` (lighttpd and usbmuxd log messages) are mapped to `/build` with
  `-ffile-prefix-map`. The shipped binaries were built with
  `-w /tmp/ta-arm64-prebuilts` so no user or machine path ends up in them; use
  the same `-w` to get identical strings. Any other work directory hashes
  differently.
* the shipped binaries come from this script. An earlier interactive build
  (never released) had three defects the script fixes:
  1. `case 'f':` — that `usbmuxd` had `f` in its optstring but no handler, so
     `-f` fell into `default:` and exited 2; `usbmuxd -f -n -z` could not start.
  2. no redundant `-D__ANDROID_API__`: the NDK `<triplet><api>-clang` wrapper
     predefines it, so defining it again tripped `-Wmacro-redefined` inside
     autoconf's `-Werror` probes. The earlier `libimobiledevice` was
     configured with `HAVE_PLIST_JSON` and `HAVE_PLIST_UNIX_DATE` silently off;
     the rebuild has both on.
  3. PCRE2 now sees a usable `-Werror`, so it builds with `-fvisibility=hidden`
     and stops exporting its internal `_pcre2_*` symbols.
* `src/config.h` that this script generates for lighttpd is byte-identical to
  the one the earlier interactive build used (verified with `diff`), so the
  feature set is unchanged.

Verified 2026-11-23 by running the script from scratch (`-c` cache, `-w /tmp/ta-arm64-prebuilts`, NDK r27d,
macOS/arm64 host; exit 0, all post-build checks pass):

```
shipped  services/lighttpd/lighttpd        6658520 B  28e530de1e344aa9868dd05de2871b6de4bdaef4183ee37479760a530fdb7b69
shipped  services/iosTethering/bin/usbmuxd 5034720 B  0a95fada891173b12f7e7183fc7267e1a0061f046b7a3c811147334398be9e9b
```

Both rebuilt binaries are `EM_AARCH64`, `DYN` (PIE, interpreter
`/system/bin/linker64`), carry no `RPATH`/`RUNPATH`; `lighttpd` NEEDs
`libdl.so libc.so`, `usbmuxd` NEEDs `libm.so libdl.so libc.so`. The script
checks all of that plus the embedded strings (`lighttpd/1.4.85 (ssl)`,
`1.1.1.git20261120`, `/data/local/tmp/usbmuxd.pid`, OpenSSL `built on: Sun Nov
22 16:38:07 2026 UTC` from the pinned `SOURCE_DATE_EPOCH`). `lighttpd -V` and
`usbmuxd --version` cannot be executed here (no arm64 Android runtime, no qemu
on this host), hence the string checks; the `-f`-is-a-no-op fix was proven
separately by extracting the patched `usage()` and `parse_opts()` verbatim from
`main.c` and running them on the host: patched → exit 0 with `-n`/`-z` applied,
pristine → `invalid option -- f`, exit 2.

## On-device checks after swapping the binaries

```
lighttpd -V                  # lighttpd/1.4.85 (ssl) …
usbmuxd --version            # usbmuxd 1.1.1.git20261120
usbmuxd -f -n -z            # must start and stay in the foreground, exit 0 on signal
ls /data/local/tmp/usbmuxd.pid
logcat -s lighttpd           # no "openssl … out of support" line
```

`services/lighttpd/lighttpd.conf` for 1.4.85 also needs the three metadata
edits (re-add `ssl.openssl.ssl-conf-cmd "MinProtocol" => "TLSv1.2"`, drop
`ssl.honor-cipher-order`, replace `ssl.session-cache` with
`server.feature-flags += ( "ssl.session-cache" => "enable" )`); those are
tracked with the lighttpd config, not here.
