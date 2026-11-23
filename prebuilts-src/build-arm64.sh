#!/usr/bin/env bash
#
# Builds the arm64 (aarch64-linux-android) prebuilts shipped in this repo:
#
#   services/lighttpd/lighttpd          -> /vendor/bin/lighttpd
#   services/iosTethering/bin/usbmuxd   -> /system/bin/usbmuxd
#
# Everything (OpenSSL, zlib, PCRE2, curl, the libimobiledevice stack) is
# statically linked; the result needs bionic only (libc/libm/libdl).
#
# Usage:
#   ANDROID_NDK_HOME=/path/to/android-ndk-r27d ./build-arm64.sh [options]
#
# Options:
#   -o DIR   output directory for the two binaries  (default: ./out)
#   -c DIR   tarball cache, looked up then downloaded here
#            (default: <output>/../dl)
#   -w DIR   scratch working directory              (default: <output>/work)
#   -j N     parallel compile jobs                   (default: host CPUs)
#   -h       help
#
# Host requirements: bash, curl, tar (gz/bz2/xz), make, perl, patch,
# pkg-config, and autoconf + automake + libtool (glibtoolize on macOS) to
# regenerate lighttpd's and usbmuxd's configure scripts.
# Developed and verified on macOS/arm64 with NDK r27d; on Linux use the
# linux-x86_64 NDK host directory (picked automatically).

set -euo pipefail

# ---------------------------------------------------------------- pinned -----
# Sources are pinned by tarball sha256. OpenSSL, zlib, curl and PCRE2 publish
# digests upstream and these were checked against them; for lighttpd and the
# libimobiledevice family upstream publishes no machine-readable checksum, so
# the digest pinned here is that of the release tarball the shipped binaries
# were built from (see README.md).
readonly NDK_VERSION="r27d"
readonly NDK_SHA256="e69092f9d2bf5ad1199039880a14eb91c03cc971ab5c6968fc08a8e6b84e7bb7"
readonly ANDROID_API=34
readonly TRIARCH=aarch64-linux-android
readonly USBMUXD_VERSION="1.1.1.git20261120"

# name | url | sha256 | tar extractor flag | top-level dir in the tarball
SOURCES=(
  "openssl-3.5.9.tar.gz|https://github.com/openssl/openssl/releases/download/openssl-3.5.9/openssl-3.5.9.tar.gz|603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a|z|openssl-3.5.9"
  "zlib-1.4.tar.gz|https://github.com/madler/zlib/releases/download/v1.4/zlib-1.4.tar.gz|02dd159783677a749c04adbdd02b55b8a2bcc7e054f51b76b549199a916ad584|z|zlib-1.4"
  "pcre2-10.49.tar.gz|https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.49/pcre2-10.49.tar.gz|929f0b20e62879252a15886b06c89f1edef61a363cbd5826fb041080a5e557ae|z|pcre2-10.49"
  "curl-8.15.0.tar.xz|https://curl.se/download/curl-8.15.0.tar.xz|6cd0a8a5b126ddfda61c94dc2c3fc53481ba7a35461cf7c5ab66aa9d6775b609|J|curl-8.15.0"
  "lighttpd-1.4.85.tar.xz|https://download.lighttpd.net/lighttpd/releases-1.4.x/lighttpd-1.4.85.tar.xz|18de51b393bac4a6827879e1a7ff377c169e414bae92cd245091d80fc2601d13|J|lighttpd-1.4.85"
  "libplist-2.8.1.tar.bz2|https://github.com/libimobiledevice/libplist/releases/download/2.8.1/libplist-2.8.1.tar.bz2|2a1792e5820e1657c173735fde75baeebd6dd967d2ac47be1e3891ddc64ebefa|j|libplist-2.8.1"
  "libimobiledevice-glue-1.3.3.tar.bz2|https://github.com/libimobiledevice/libimobiledevice-glue/releases/download/1.3.3/libimobiledevice-glue-1.3.3.tar.bz2|920ce01382a32695f49b23292b4979a03f0afd16c58e8755d8b7f41804acc1a9|j|libimobiledevice-glue-1.3.3"
  "libusb-1.0.30.tar.bz2|https://github.com/libusb/libusb/releases/download/v1.0.30/libusb-1.0.30.tar.bz2|fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf|j|libusb-1.0.30"
  "libtatsu-1.1.1.tar.bz2|https://github.com/libimobiledevice/libtatsu/releases/download/1.1.1/libtatsu-1.1.1.tar.bz2|18f471f131c1d55ccc02fa09565d870030c6ce92f737b89fe1b3849941ebb303|j|libtatsu-1.1.1"
  "libusbmuxd-2.1.1.tar.bz2|https://github.com/libimobiledevice/libusbmuxd/releases/download/2.1.1/libusbmuxd-2.1.1.tar.bz2|5546f1aba1c3d1812c2b47d976312d00547d1044b84b6a461323c621f396efce|j|libusbmuxd-2.1.1"
  "libimobiledevice-1.4.0.tar.bz2|https://github.com/libimobiledevice/libimobiledevice/releases/download/1.4.0/libimobiledevice-1.4.0.tar.bz2|23cc0077e221c7d991bd0eb02150a0d49199bcca1ddf059edccee9ffd914939d|j|libimobiledevice-1.4.0"
  # usbmuxd publishes nothing newer than 1.1.1 (which predates the
  # libusbmuxd 2.x / libimobiledevice 1.4 generation). The shipped binary is
  # built from master at commit
  # 7bcdc4104da6db55af3275da3e0ec86996c0f6ab (2026-11-22, "preflight:
  # serialize device visibility and notifications"); this is the source
  # archive for exactly that commit, pinned by digest.
  "usbmuxd-7bcdc41.tar.gz|https://github.com/libimobiledevice/usbmuxd/archive/7bcdc4104da6db55af3275da3e0ec86996c0f6ab.tar.gz|8ff82d4bd55f9c39a39ed2ccfd4fc5e1fb92f776074f8729bc909ef5db71d93c|z|usbmuxd-7bcdc4104da6db55af3275da3e0ec86996c0f6ab"
)

# applied with `patch -p1` inside the named source tree, in order
PATCHES=(
  "lighttpd-static-modules.patch|lighttpd-1.4.85"
  "lighttpd-mod_openssl-3.5x.patch|lighttpd-1.4.85"
  "usbmuxd-android.patch|usbmuxd"
)

readonly USBMUXD_SHA_DIR="usbmuxd-7bcdc4104da6db55af3275da3e0ec86996c0f6ab"

# ---------------------------------------------------------------- helpers ----
log() { printf '[arm64] %s\n' "$*"; }
die() { printf '[arm64] error: %s\n' "$*" >&2; exit 1; }

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    die "need shasum or sha256sum"
  fi
}

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "missing required tool: $1"; }

usage() { sed -n '11,26p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

# ---------------------------------------------------------------- options ----
OUT="" CACHE="" WORK="" JOBS=""
while getopts ":o:c:w:j:h" opt; do
  case "$opt" in
    o) OUT=$OPTARG ;;
    c) CACHE=$OPTARG ;;
    w) WORK=$OPTARG ;;
    j) JOBS=$OPTARG ;;
    h) usage ;;
    *) usage ;;
  esac
done

HERE=$(cd "$(dirname "$0")" && pwd -P)
OUT=${OUT:-$HERE/out}
CACHE=${CACHE:-$(dirname "$OUT")/dl}
[ -n "$JOBS" ] || JOBS=$( (sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4) )

mkdir -p "$OUT" "$CACHE"
OUT=$(cd "$OUT" && pwd -P)
CACHE=$(cd "$CACHE" && pwd -P)
[ -n "$WORK" ] || WORK=$OUT/work
case "$WORK" in /*) : ;; *) WORK=$PWD/$WORK ;; esac
mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd -P)
case "$WORK" in "$OUT"|"$CACHE") die "working directory must differ from output/cache" ;; esac

case "$WORK" in *[[:space:]]*) die "work directory must not contain spaces (it goes into CFLAGS): $WORK" ;; esac
SRC=$WORK/src BUILD=$WORK/build PREFIX=$WORK/prefix LOGS=$WORK/logs TCROOT=$WORK/toolchain

need_cmd curl; need_cmd tar; need_cmd make; need_cmd perl; need_cmd patch
PKG_CONFIG=${PKG_CONFIG:-$(command -v pkg-config || command -v pkgconf || true)}
[ -n "$PKG_CONFIG" ] || die "pkg-config not found (or set PKG_CONFIG=/path/to/pkg-config)"

# ------------------------------------------------------------------- NDK -----
[ -n "${ANDROID_NDK_HOME:-}" ] || die "set ANDROID_NDK_HOME to the $NDK_VERSION NDK directory"
NDK=$(cd "$ANDROID_NDK_HOME" && pwd -P)
[ -f "$NDK/source.properties" ] || die "$NDK is not an NDK (no source.properties)"
if ! grep -q "Pkg.Revision = ${NDK_VERSION/r/}" "$NDK/source.properties" 2>/dev/null \
   && ! grep -q "Pkg.ReleaseName = $NDK_VERSION" "$NDK/source.properties" 2>/dev/null; then
  log "warning: NDK is not $NDK_VERSION: $(grep -m1 'Pkg.Revision' "$NDK/source.properties" || echo unknown)"
  log "         expected sha256 of the $NDK_VERSION zip: $NDK_SHA256"
fi

case "$(uname -s)" in
  Darwin) HOST_TAG=darwin-x86_64 ;;
  Linux)  HOST_TAG=linux-x86_64 ;;
  *) die "unsupported host: $(uname -s)" ;;
esac
TC=$NDK/toolchains/llvm/prebuilt/$HOST_TAG/bin
[ -x "$TC/$TRIARCH$ANDROID_API-clang" ] || die "no $TC/$TRIARCH$ANDROID_API-clang"

# OpenSSL's android-arm64 target only finds an NDK through $ANDROID_NDK_ROOT,
# and only in the "standalone toolchain" layout (AndroidVersion.txt,
# bin/<triplet>-clang, sysroot/). Lay that out as symlinks over the unified
# NDK so OpenSSL uses exactly this toolchain and API level.
rm -rf "$TCROOT"
mkdir -p "$TCROOT/bin"
printf '%s\n' "$ANDROID_API" > "$TCROOT/AndroidVersion.txt"
ln -sfn "$NDK/toolchains/llvm/prebuilt/$HOST_TAG/sysroot" "$TCROOT/sysroot"
# The NDK's <triplet><api>-clang is a wrapper that execs "$(dirname $0)/clang",
# so the plain names have to resolve next to the symlinked ones.
ln -s "$TC/clang"                       "$TCROOT/bin/clang"
ln -s "$TC/clang++"                     "$TCROOT/bin/clang++"
ln -s "$TC/$TRIARCH$ANDROID_API-clang"   "$TCROOT/bin/$TRIARCH-clang"
ln -s "$TC/$TRIARCH$ANDROID_API-clang"   "$TCROOT/bin/$TRIARCH-gcc"
ln -s "$TC/$TRIARCH$ANDROID_API-clang++" "$TCROOT/bin/$TRIARCH-clang++"
for t in ar nm objcopy ranlib strip; do
  ln -s "$TC/llvm-$t" "$TCROOT/bin/$TRIARCH-$t"
done

# ------------------------------------------------------------ cross env ------
export PATH="$TCROOT/bin:$PATH"
export CHOST=$TRIARCH
export CC=$TC/$TRIARCH$ANDROID_API-clang
export CXX=$TC/$TRIARCH$ANDROID_API-clang++
export AR=$TC/llvm-ar
export NM=$TC/llvm-nm
export RANLIB=$TC/llvm-ranlib
export STRIP=$TC/llvm-strip
export READELF=$TC/llvm-readelf
export OBJCOPY=$TC/llvm-objcopy
# No -D__ANDROID_API__ here on purpose: the NDK's <triplet><api>-clang wrapper
# passes --target=...android$API, which predefines it. Defining it again trips
# -Wmacro-redefined, and autoconf compiles its AC_CHECK_DECLS probes with
# -Werror - so every decl check would fail and configure would silently
# disable features it could not see (HAVE_PLIST_JSON in libimobiledevice).
export CPPFLAGS=
# -ffile-prefix-map keeps the build directory out of __FILE__ strings (lighttpd and
# usbmuxd log messages). OpenSSL and lighttpd still embed --prefix/--sysroot paths
# under $WORK, so build with a neutral -w (e.g. /tmp/ta-arm64-prebuilts).
export CFLAGS="-O2 -ffunction-sections -fdata-sections -fPIC -ffile-prefix-map=$WORK=/build"
export CXXFLAGS="-O2 -ffunction-sections -fdata-sections -fPIC -ffile-prefix-map=$WORK=/build"
export LDFLAGS="-L$PREFIX/lib -Wl,--gc-sections -Wl,-z,max-page-size=16384 -pie"
export PKG_CONFIG
export PKG_CONFIG_PATH=
export PKG_CONFIG_LIBDIR=$PREFIX/lib/pkgconfig
# Fixed build stamp so OpenSSL's "built on:" (hence libcrypto.a) is stable;
# 1795365487 = 2026-11-22T16:38:07Z, the stamp baked into the prebuilts in the
# repo, so a rebuild reproduces the same version string. Override to change it.
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-1795365487}

mkdir -p "$SRC" "$BUILD" "$PREFIX/lib" "$LOGS"

# bionic has no libpthread (pthreads are in libc), but libimobiledevice's
# configure probes -lpthread and records it in LIBS/.la files; an empty stub
# on the library search path satisfies those links and adds nothing to the
# binary (the result still NEEDs only libc/libm/libdl).
printf 'int __limd_pthread_shim_unused(void) { return 0; }\n' > "$WORK/pthread_stub.c"
$CC -c -O2 -o "$WORK/pthread_stub.o" "$WORK/pthread_stub.c"
$AR rcs "$PREFIX/lib/libpthread.a" "$WORK/pthread_stub.o"
$RANLIB "$PREFIX/lib/libpthread.a"

# ------------------------------------------------------- fetch + unpack ------
for spec in "${SOURCES[@]}"; do
  IFS='|' read -r n u s _ _ <<< "$spec"
  f=$CACHE/$n
  if [ -f "$f" ]; then
    log "cached  $n"
  else
    log "fetch   $n"
    curl -fL --retry 3 -o "$f.part" "$u"
    mv "$f.part" "$f"
  fi
  got=$(sha256_file "$f")
  [ "$got" = "$s" ] || die "sha256 mismatch for $n: got $got want $s"
done

rm -rf "$SRC"; mkdir -p "$SRC"
for spec in "${SOURCES[@]}"; do
  IFS='|' read -r n _ _ tf top <<< "$spec"
  case "$n" in
    usbmuxd-*) log "unpack  $n -> usbmuxd"
               mkdir -p "$SRC/usbmuxd"
               tar "x${tf}f" "$CACHE/$n" -C "$SRC/usbmuxd" ;;
    *)         log "unpack  $n"
               tar "x${tf}f" "$CACHE/$n" -C "$SRC" ;;
  esac
  [ -d "$SRC/$top" ] || [ "$top" = "$USBMUXD_SHA_DIR" ] || die "$top missing after unpack"
done
# GitHub archives nest everything under usbmuxd-<sha>; flatten it.
if [ -d "$SRC/usbmuxd/$USBMUXD_SHA_DIR" ]; then
  mv "$SRC/usbmuxd/$USBMUXD_SHA_DIR" "$SRC/usbmuxd.flat"
  rmdir "$SRC/usbmuxd"
  mv "$SRC/usbmuxd.flat" "$SRC/usbmuxd"
fi
[ -f "$SRC/usbmuxd/configure.ac" ] || die "usbmuxd tree not where expected"

# Version string for the git archive (git-version-gen has no .git here).
printf '%s\n' "$USBMUXD_VERSION" > "$SRC/usbmuxd/.tarball-version"

for spec in "${PATCHES[@]}"; do
  IFS='|' read -r p d <<< "$spec"
  log "patch   $p -> $d"
  lg=$LOGS/patch-${p%.patch}.log
  ( cd "$SRC/$d" && patch -p1 --forward -i "$HERE/patches/$p" ) > "$lg" 2>&1 \
    || { cat "$lg"; die "patch $p failed (see $lg)"; }
done

# ---------------------------------------------------------- build helpers ----
configure_autotools() { # build-dir src-dir [extra args...]
  local b=$1 s=$2; shift 2
  mkdir -p "$b"
  ( cd "$b" && "$s/configure" --host="$CHOST" --prefix="$PREFIX" "$@" ) \
    > "$LOGS/$(basename "$b").conf.log" 2>&1 \
    || { tail -30 "$LOGS/$(basename "$b").conf.log"; die "configure failed for $s"; }
}

build_install() { # build-dir [target]
  local b=$1 t=${2:-}
  if [ -n "$t" ]; then
    make -C "$b" -j"$JOBS" "$t" > "$LOGS/$(basename "$b").build.log" 2>&1 \
      || { tail -40 "$LOGS/$(basename "$b").build.log"; die "build failed in $b ($t)"; }
  else
    make -C "$b" -j"$JOBS" > "$LOGS/$(basename "$b").build.log" 2>&1 \
      || { tail -40 "$LOGS/$(basename "$b").build.log"; die "build failed in $b"; }
  fi
  make -C "$b" install >> "$LOGS/$(basename "$b").build.log" 2>&1 \
    || { tail -40 "$LOGS/$(basename "$b").build.log"; die "install failed in $b"; }
}

need_autoreconf() { # src-dir
  need_cmd autoreconf
  command -v glibtoolize >/dev/null 2>&1 || command -v libtoolize >/dev/null 2>&1 \
    || die "libtool is required (glibtoolize on macOS) to regenerate $1's configure"
  log "autoreconf $1"
  ( cd "$1" && autoreconf --force --install ) > "$LOGS/$(basename "$1").autoreconf.log" 2>&1 \
    || { tail -30 "$LOGS/$(basename "$1").autoreconf.log"; die "autoreconf failed in $1"; }
}

# ---------------------------------------------------------------- builds -----
log "prefix: $PREFIX"

# 1. OpenSSL 3.5.9 LTS: static, no apps/engines/legacy provider/DYNAMIC engine.
#    The android-arm64 target wants the standalone-toolchain layout (the shim
#    above) and CC=clang: it then drives everything as $triarch-$tool, so the
#    binutils from the exported cross environment must stay out of its way -
#    an absolute $AR would be used as "<triplet>-$AR".
(
  export ANDROID_NDK_ROOT=$TCROOT
  unset AR ARFLAGS RANLIB NM OBJCOPY STRIP
  mkdir -p "$BUILD/openssl-b"
  ( cd "$BUILD/openssl-b" \
    && "$SRC/openssl-3.5.9/Configure" android-arm64 CC=clang \
         no-shared no-tests no-apps no-engine no-legacy no-comp no-dso \
         --prefix="$PREFIX" --libdir=lib --openssldir=/etc/ssl ) \
    > "$LOGS/openssl.conf.log" 2>&1 \
    || { tail -30 "$LOGS/openssl.conf.log"; die "OpenSSL Configure failed"; }
  make -C "$BUILD/openssl-b" -j"$JOBS" > "$LOGS/openssl.build.log" 2>&1 \
    || { tail -40 "$LOGS/openssl.build.log"; die "OpenSSL build failed"; }
  make -C "$BUILD/openssl-b" install_sw >> "$LOGS/openssl.build.log" 2>&1 \
    || { tail -40 "$LOGS/openssl.build.log"; die "OpenSSL install failed"; }
)

# 2. zlib 1.4, static only. CHOST makes zlib's configure cross-aware (without
#    it a Darwin host selects Apple libtool as AR, which writes an archive the
#    NDK linker cannot use); AR/ARFLAGS/RANLIB are pinned anyway. --static
#    keeps it to libz.a, and install-libs (via `install`) skips the test
#    programs, which cannot be linked when cross compiling.
(
  mkdir -p "$BUILD/zlib-b"
  ( cd "$BUILD/zlib-b" \
    && AR=$AR ARFLAGS=rcs RANLIB=$RANLIB \
       "$SRC/zlib-1.4/configure" --prefix="$PREFIX" --static ) \
    > "$LOGS/zlib.conf.log" 2>&1 \
    || { tail -30 "$BUILD/zlib-b/configure.log"; die "zlib configure failed"; }
  # install-libs installs libz.a only; the default target also links test
  # programs against it, which is pointless when cross compiling.
  make -C "$BUILD/zlib-b" install prefix="$PREFIX" > "$LOGS/zlib.build.log" 2>&1 \
    || { tail -40 "$LOGS/zlib.build.log"; die "zlib build/install failed"; }
)

# 3. PCRE2 10.49: 8-bit only, static (mod_rewrite / conditionals).
configure_autotools "$BUILD/pcre2-b" "$SRC/pcre2-10.49" \
  --enable-static --disable-shared \
  --disable-pcre2-16 --disable-pcre2-32 --enable-pcre2-8
build_install "$BUILD/pcre2-b"

# 4. curl 8.15.0: OpenSSL+zlib, no protocols but HTTPS; libtatsu needs it.
configure_autotools "$BUILD/curl-b" "$SRC/curl-8.15.0" \
  --enable-static --disable-shared \
  --without-libidn2 --without-libpsl --without-brotli --without-zstd \
  --without-nghttp2 --without-nghttp3 --without-ngtcp2 \
  --disable-ftp --disable-file --disable-ldap --disable-ldaps --disable-rtsp \
  --disable-dict --disable-telnet --disable-tftp --disable-pop3 --disable-imap \
  --disable-smtp --disable-gopher --disable-mqtt --disable-smb \
  --disable-manual --disable-netrc --disable-progress-meter \
  --enable-symbol-hiding \
  --without-ca-bundle --without-ca-fallback --with-ca-path=/system/etc/security/cacerts \
  --with-openssl="$PREFIX" --with-zlib="$PREFIX"
build_install "$BUILD/curl-b"

# 5. libimobiledevice stack (static). Order matters: each pkg-config's .pc
#    must already be in $PREFIX/lib/pkgconfig.
configure_autotools "$BUILD/libplist-b" "$SRC/libplist-2.8.1" \
  --enable-static --disable-shared --without-cython --without-tests --with-tools
build_install "$BUILD/libplist-b"

configure_autotools "$BUILD/glue-b" "$SRC/libimobiledevice-glue-1.3.3" \
  --enable-static --disable-shared
build_install "$BUILD/glue-b"

configure_autotools "$BUILD/libusb-b" "$SRC/libusb-1.0.30" \
  --enable-static --disable-shared --disable-udev \
  --disable-tests-build --disable-examples-build --disable-log
build_install "$BUILD/libusb-b"

configure_autotools "$BUILD/tatsu-b" "$SRC/libtatsu-1.1.1" \
  --enable-static --disable-shared
build_install "$BUILD/tatsu-b"

configure_autotools "$BUILD/libusbmuxd-b" "$SRC/libusbmuxd-2.1.1" \
  --enable-static --disable-shared
build_install "$BUILD/libusbmuxd-b"

configure_autotools "$BUILD/libimobiledevice-b" "$SRC/libimobiledevice-1.4.0" \
  --enable-static --disable-shared --without-cython --without-readline --with-openssl
build_install "$BUILD/libimobiledevice-b"

# 6. lighttpd 1.4.85 with the modules compiled in (LIGHTTPD_STATIC, see
#    patches/lighttpd-static-modules.patch). Only the server binary is built:
#    lighttpd-angel is not used on Android, and building the target directly
#    skips the unit-test programs (which need libcheck).
need_autoreconf "$SRC/lighttpd-1.4.85"
(
  export LIGHTTPD_STATIC=yes
  # bionic declares preadv2() (API 33+) but keeps RWF_NOWAIT only in
  # <linux/fs.h>, which lighttpd does not include, so with HAVE_PREADV2 the
  # generated code does not compile. Disabling it matches the previous
  # on-device build (and the shipped binary has no preadv2 reference).
  export ac_cv_func_preadv2=no
  configure_autotools "$BUILD/lts-b" "$SRC/lighttpd-1.4.85" \
    --with-openssl \
    --with-openssl-includes="$PREFIX/include" --with-openssl-libs="$PREFIX/lib" \
    --with-pcre2="$PREFIX" --with-zlib="$PREFIX" \
    --without-bzip2 --without-zstd --without-brotli --without-libdeflate \
    --without-webdav-props --without-webdav-locks --without-fam --without-lua \
    --without-xxhash --without-maxminddb --without-mysql --without-pgsql \
    --without-dbi --without-ldap --without-pam --without-krb5 \
    --without-libunwind --without-valgrind --without-nss --without-wolfssl \
    --without-mbedtls --without-gnutls --without-boringssl --without-sasl --without-attr
  lg=$LOGS/lts-b.build.log
  # lighttpd and its BUILT_SOURCES (configparser, generated by lemon with the
  # host compiler; versionstamp.h) live in src/. Building just that target
  # skips lighttpd-angel (unused on Android) and the t/ unit tests (which need
  # libcheck). BUILT_SOURCES are not generated for a single-target build, so
  # generate them first, serially.
  make -C "$BUILD/lts-b/src" parsers versionstamp > "$lg" 2>&1 \
    || { tail -40 "$lg"; die "lighttpd parser generation failed"; }
  make -C "$BUILD/lts-b/src" -j"$JOBS" lighttpd >> "$lg" 2>&1 \
    || { tail -40 "$lg"; die "lighttpd build failed"; }
)
LTS_BIN=$BUILD/lts-b/src/lighttpd
[ -f "$LTS_BIN" ] || die "lighttpd was not produced"

# 7. usbmuxd (source archive from git, so configure must be regenerated).
need_autoreconf "$SRC/usbmuxd"
configure_autotools "$BUILD/usbmuxd-b" "$SRC/usbmuxd" --without-systemd --without-udev
build_install "$BUILD/usbmuxd-b"
USBMUXD_BIN=$BUILD/usbmuxd-b/src/usbmuxd
[ -f "$USBMUXD_BIN" ] || { tail -40 "$LOGS/usbmuxd-b.build.log"; die "usbmuxd was not produced"; }

# ------------------------------------------------------- ship + check --------
for b in "$LTS_BIN:lighttpd" "$USBMUXD_BIN:usbmuxd"; do
  src=${b%:*}; name=${b#*:}
  $STRIP --strip-all -o "$OUT/$name" "$src"
  chmod 755 "$OUT/$name"
done

status=0
for name in lighttpd usbmuxd; do
  f=$OUT/$name
  log "--- $f"
  hdr=$($READELF -h "$f")
  dyn=$($READELF -d "$f")
  printf '%s\n' "$hdr" | grep -E "Machine:|Type:|Entry point address:"
  needed=$(printf '%s\n' "$dyn" | sed -n 's/.*NEEDED.*\[\(.*\)\]/\1/p')
  printf 'NEEDED: %s\n' "$(printf '%s' "$needed" | tr '\n' ' ')"
  printf '%s  %s\n' "$(sha256_file "$f")" "$name"
  case "$hdr" in
    *"Machine:"*"AArch64"*) : ;;
    *) log "error: $name is not AArch64"; status=1 ;;
  esac
  case "$hdr" in
    *"Type:"*"DYN"*) : ;;
    *) log "error: $name is not PIE (expected ET_DYN)"; status=1 ;;
  esac
  case "$dyn" in
    *RUNPATH*|*RPATH*) log "error: $name carries RPATH/RUNPATH"; status=1 ;;
  esac
  while IFS= read -r lib; do
    [ -n "$lib" ] || continue
    case "$lib" in
      libm.so|libc.so|libdl.so) : ;;
      *) log "error: $name has a non-bionic NEEDED entry: $lib"; status=1 ;;
    esac
  done <<< "$needed"
done

# The version strings are compiled in; check them without running the target.
# grep reads a file rather than a pipe: with pipefail set, grep -q exiting on
# the first match would SIGPIPE the producer and fail the pipeline.
strings_check() { # file pattern
  local dump
  dump=$(mktemp "${TMPDIR:-/tmp}/prebuilt-strings.XXXXXX")
  $READELF -p .rodata "$1" > "$dump" 2>/dev/null || true
  strings -a "$1" >> "$dump" 2>/dev/null || true
  if grep -q "$2" "$dump"; then
    log "ok: $(basename "$1") contains /$2/"
  else
    log "error: $1 does not contain /$2/"; status=1
  fi
  rm -f "$dump"
}
strings_check "$OUT/lighttpd" 'lighttpd/1\.4\.85'
strings_check "$OUT/usbmuxd"  "$USBMUXD_VERSION"
strings_check "$OUT/usbmuxd"  '/data/local/tmp/usbmuxd\.pid'

[ "$status" -eq 0 ] || die "post-build checks failed"
log "done: $OUT/lighttpd $OUT/usbmuxd (logs: $LOGS)"
