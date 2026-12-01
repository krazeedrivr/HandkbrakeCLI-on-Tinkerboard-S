#!/bin/bash
# hb-install.sh — HandBrakeCLI 1.3.0 for Debian Stretch (armhf)
# All artifacts live in the CURRENT DIRECTORY — wherever you run it from:
#   ./hbcli-src      source + build tree  (WORK)
#   ./handbrakecli   install prefix; binary lands in its bin/  (PREFIX)
#   ./hb-temp        downloads + build logs + apt package manifest  (TDIR)
#   ./hbcli-src/tools build-only tools (nasm) — kept OUT of the install prefix
# Stretch is EOL: this script rewrites apt sources to archive.debian.org as needed.
# Idempotent: safe to re-run; any failure rolls back the whole install.

set -euo pipefail

HB_TAG="1.3.0"
PREFIX="${PWD}/handbrakecli"
WORK="${PWD}/hbcli-src"
# Temp/log dir — override with TDIR=/some/other/dir if you prefer logs elsewhere
TDIR="${PWD}/hb-temp"
SRC="$WORK/HandBrake"
X265_DIR="$SRC/build/contrib/x265/x265_3.2.1"
TOOLS="$WORK/tools"   # build-only tools (nasm) live here, not in the install prefix
NASM_VER="2.15.05"
MANIFEST="$TDIR/.apt-manifest"

if [ "$(id -u)" != 0 ]; then SUDO=sudo; else SUDO=''; fi
export DEBIAN_FRONTEND=noninteractive

APT_PACKAGES="build-essential git libtool libtool-bin autoconf automake pkg-config bison curl \
zlib1g-dev libbz2-dev libmp3lame-dev libopus-dev libjansson-dev libfribidi-dev libvpx-dev libtheora-dev \
libvorbis-dev libogg-dev libx264-dev libx265-dev libva-dev libfreetype6-dev \
libfontconfig1-dev libharfbuzz-dev libspeex-dev libxml2-dev libass-dev \
libgstreamer1.0-dev gstreamer1.0-plugins-base libglib2.0-dev ffmpeg"

log() { echo "HB-INSTALL: $*" >&2; }
die() { log "FAIL: $*"; rollback; exit 1; }
rollback() {
  [ -d "$WORK" ] && $SUDO rm -rf "$WORK" || true
  [ -d "$PREFIX" ] && $SUDO rm -rf "$PREFIX" || true
  if [ -f "$MANIFEST" ]; then $SUDO apt-get remove -y $(cat "$MANIFEST") >/dev/null 2>&1 || true; fi
}

# --- OS guard: this build path was proven on Debian Stretch (9.x) armhf -----
if [ -f /etc/os-release ]; then . /etc/os-release; fi
if [ "${ID:-}" != "debian" ] || [[ "${VERSION_ID:-}" != 9* ]]; then
  die "Expected Debian Stretch (Debian 9.x) — found ID=${ID:-unknown} VERSION_ID=${VERSION_ID:-unknown}"
fi
ARCH=$(uname -m)
[ "$ARCH" = "armv7l" ] || log "NOTE: expected armhf (armv7l), got $ARCH — continuing, but this build path was proven on armhf"

# --- Backports guard: some deps (x264/x265 dev libs) come from stretch-backports.
# Stretch is EOL: deb.debian.org / security.debian.org no longer serve it (404);
# archive.debian.org does serve stretch + stretch-backports.
if grep -qE '^[^#]*(deb|security)\.debian\.org/debian' /etc/apt/sources.list /etc/apt/sources.list.d/*.list 2>/dev/null; then
  log "Stretch is EOL — rewriting dead deb.debian.org/security.debian.org sources to archive.debian.org"
  $SUDO sed -ri 's#https?://(deb|security)\.debian\.org/debian(-security)?#http://archive.debian.org/debian#g' \
    /etc/apt/sources.list || die "could not rewrite /etc/apt/sources.list (edit sources.list.d files by hand)"
fi
if ! grep -qE '^[^#]*stretch-backports' /etc/apt/sources.list /etc/apt/sources.list.d/*.list 2>/dev/null; then
  log "backports not enabled — adding stretch-backports from archive.debian.org"
  $SUDO bash -c 'echo "deb http://archive.debian.org/debian stretch-backports main" > /etc/apt/sources.list.d/hb-stretch-backports.list' \
    || die "could not add stretch-backports apt source (no sudo?)"
fi
if [ ! -f /etc/apt/apt.conf.d/hb-valid-until ]; then
  # Archive index files are past their Valid-Until; Stretch's apt has no [opt] source
  # syntax, so disable that check via apt.conf.d instead.
  $SUDO bash -c 'echo "Acquire::Check-Valid-Until \"false\";" > /etc/apt/apt.conf.d/hb-valid-until' \
    || die "could not write /etc/apt/apt.conf.d/hb-valid-until"
fi
mkdir -p "$TDIR" || { echo "cannot create $TDIR"; exit 1; }

# --- Step 0: ensure WORK/PREFIX dirs exist & are owned by us ------------------
for d in "$WORK" "$PREFIX"; do
  if [ -d "$d" ]; then
    OWNER=$(stat -c %U "$d")
    if [ "$OWNER" != "$(id -un)" ]; then
      log "Step 0: chown $d ($OWNER -> $(id -un))"
      $SUDO chown -R "$(id -un):$(id -gn)" "$d" || die "chown failed for $d"
    fi
  else
    $SUDO mkdir -p "$d" && $SUDO chown "$(id -un):$(id -gn)" "$d" || die "mkdir $d failed"
    log "Step 0: created $d"
  fi
done

# --- Step 1: system dependencies -----------------------------------------
log "Step 1/8: apt dependencies"
$SUDO apt-get update >$TDIR/hb-apt-update.log 2>&1 || die "apt-get update failed (see $TDIR/hb-apt-update.log)"
NEW_PKGS=""
for p in $APT_PACKAGES; do
  dpkg-query --noerror -W "$p" >/dev/null 2>&1 || NEW_PKGS="$NEW_PKGS $p"
done
if [ -n "$NEW_PKGS" ]; then
  log "apt installing:$NEW_PKGS"
  $SUDO apt-get install -y $NEW_PKGS >$TDIR/hb-apt.log 2>&1 || { tail -30 "$TDIR/hb-apt.log" >&2; die "apt-get install failed"; }
  echo "$NEW_PKGS" > "$MANIFEST"
else
  : > "$MANIFEST"
fi

# --- Step 2: nasm (Stretch apt version is too old for x265) --------------
log "Step 2/8: nasm $NASM_VER into $TOOLS (build-only; NOT part of the install)"
if [ ! -x "$TOOLS/bin/nasm" ]; then
  mkdir -p "$WORK/src" "$TOOLS/bin"
  curl -fsSL --max-time 600 "https://www.nasm.us/pub/nasm/releasebuilds/${NASM_VER}/nasm-${NASM_VER}.tar.xz" \
    > "$TDIR/hb-nasm.txz" || { rm -f "$TDIR/hb-nasm.txz"; die "nasm download failed"; }
  [ "$(md5sum "$TDIR/hb-nasm.txz" | cut -d' ' -f1)" = "1c9802446d7341c41c21eb98c7859064" ] || die "nasm tarball checksum mismatch"
  tar xJf "$TDIR/hb-nasm.txz" -C "$WORK/src" || die "nasm tarball corrupt"
  ( cd "$WORK/src/nasm-$NASM_VER" && ./configure --prefix="$TOOLS" > $TDIR/hb-nasm-conf.log 2>&1 \
    && make -j4 > $TDIR/hb-nasm-make.log 2>&1 && make install >> $TDIR/hb-nasm-make.log 2>&1 ) \
    || { tail -30 "$TDIR/hb-nasm-make.log" >&2; die "nasm build failed"; }
fi
export PATH="$TOOLS/bin:$PATH"

# --- Step 3: HandBrake source --------------------------------------------
log "Step 3/8: HandBrake $HB_TAG source into $SRC"
if [ ! -d "$SRC/.git" ]; then
  rm -rf "$SRC" || true
  git clone --depth 1 --branch "$HB_TAG" https://github.com/HandBrake/HandBrake.git \
    "$SRC" > $TDIR/hb-git.log 2>&1 || { tail -30 "$TDIR/hb-git.log" >&2; die "git clone failed"; }
fi

# --- Step 4: contrib module.defs edits (proven state from probe builds) --
log "Step 4/8: contrib module.defs edits"
add_def_line() { # $1=file  $2=line to append once
  if grep -qF "$2" "$1"; then log "  already set: $(basename "$(dirname "$1")")"; else printf '%s\n' "$2" >> "$1"; fi
}
add_def_line "$SRC/contrib/x265_8bit/module.defs"  'X265_8.CONFIGURE.extra += -DCMAKE_ASM_FLAGS=-DX265_NS=x265'
add_def_line "$SRC/contrib/x265_10bit/module.defs" 'X265_10.CONFIGURE.extra += -DCMAKE_ASM_FLAGS=-DX265_NS=x265_10bit'
add_def_line "$SRC/contrib/x265_12bit/module.defs" 'X265_12.CONFIGURE.extra += -DCMAKE_ASM_FLAGS=-DX265_NS=x265_12bit'
# Build fix: disable x265 ARM assembly (NEON) -> pure-C fallback. Deterministic crash in
# x265_10bit::Search::codeIntraLumaQT() at ~frame 94-103 on Stretch/gcc-4.9. ENABLE_ASSEMBLY is the real cmake knob for x265 3.2.1
# (an ASM=none variable does not exist in that version); with it OFF, arm/asm-primitives.cpp
# (P99-patched) is not compiled at all and PFX namespace defines stay harmless.
add_def_line "$SRC/contrib/x265_8bit/module.defs"  'X265_8.CONFIGURE.extra += -DENABLE_ASSEMBLY=OFF'
add_def_line "$SRC/contrib/x265_10bit/module.defs" 'X265_10.CONFIGURE.extra += -DENABLE_ASSEMBLY=OFF'
add_def_line "$SRC/contrib/x265_12bit/module.defs" 'X265_12.CONFIGURE.extra += -DENABLE_ASSEMBLY=OFF'
# Wipe stale in-tree x265 cmake build dirs so the new flag actually reconfigures (fresh cmake run)
for b in "$SRC/build/contrib/x265/x265_3.2.1/8bit" "$SRC/build/contrib/x265/x265_3.2.1/10bit" "$SRC/build/contrib/x265/x265_3.2.1/12bit"; do
  if [ -f "$b/CMakeCache.txt" ] && ! grep -qE '^ENABLE_ASSEMBLY[^=]*= *OFF' "$b/CMakeCache.txt"; then rm -rf "$b"; log "removed stale x265 cmake dir: $b (reconfigure with ENABLE_ASSEMBLY=OFF)"; fi
done
add_def_line "$SRC/contrib/ffmpeg/module.defs"      'FFMPEG.FETCH = curl -fL --max-time 3600 -o ../download/ffmpeg-4.2.1.tar.bz2 https://ffmpeg.org/releases/ffmpeg-4.2.1.tar.bz2'

# --- Step 5: configure ----------------------------------------------------
log "Step 5/8: ./configure (prefix=$PREFIX, no numa/gtk/nvenc)"
# --force: on an incremental re-run the build/ dir already exists and HB's configure refuses
# to overwrite it without this flag ("ERROR: build directory already exists; use --force"). Harmless on fresh trees.
( cd "$SRC" && ./configure --prefix="$PREFIX" --disable-numa --disable-gtk --disable-nvenc --force \
    > $TDIR/hb-configure.log 2>&1 ) || { tail -30 "$TDIR/hb-configure.log" >&2; die "configure failed"; }

# --- Step 6: x265 ARM namespace fixes -------------------------------------
log "Step 6/8: x265 ARM namespace fixes"
cat <<'X265_ARM_PATCH_EOF' > "$WORK/x265-arm.patch"
diff -ruN A/source/common/arm/asm-primitives.cpp B/source/common/arm/asm-primitives.cpp
--- A/source/common/arm/asm-primitives.cpp	2026-11-25 22:33:26.875409413 -0600
+++ B/source/common/arm/asm-primitives.cpp	2026-11-25 14:38:43.000000000 -0600
@@ -48,77 +48,77 @@
         p.ssim_4x4x2_core = PFX(ssim_4x4x2_core_neon);
 
         // addAvg
-         p.pu[LUMA_4x4].addAvg   = PFX(addAvg_4x4_neon);
-         p.pu[LUMA_4x8].addAvg   = PFX(addAvg_4x8_neon);
-         p.pu[LUMA_4x16].addAvg  = PFX(addAvg_4x16_neon);
-         p.pu[LUMA_8x4].addAvg   = PFX(addAvg_8x4_neon);
-         p.pu[LUMA_8x8].addAvg   = PFX(addAvg_8x8_neon);
-         p.pu[LUMA_8x16].addAvg  = PFX(addAvg_8x16_neon);
-         p.pu[LUMA_8x32].addAvg  = PFX(addAvg_8x32_neon);
-         p.pu[LUMA_12x16].addAvg = PFX(addAvg_12x16_neon);
-         p.pu[LUMA_16x4].addAvg  = PFX(addAvg_16x4_neon);
-         p.pu[LUMA_16x8].addAvg  = PFX(addAvg_16x8_neon);
-         p.pu[LUMA_16x12].addAvg = PFX(addAvg_16x12_neon);
-         p.pu[LUMA_16x16].addAvg = PFX(addAvg_16x16_neon);
-         p.pu[LUMA_16x32].addAvg = PFX(addAvg_16x32_neon);
-         p.pu[LUMA_16x64].addAvg = PFX(addAvg_16x64_neon);
-         p.pu[LUMA_24x32].addAvg = PFX(addAvg_24x32_neon);
-         p.pu[LUMA_32x8].addAvg  = PFX(addAvg_32x8_neon);
-         p.pu[LUMA_32x16].addAvg = PFX(addAvg_32x16_neon);
-         p.pu[LUMA_32x24].addAvg = PFX(addAvg_32x24_neon);
-         p.pu[LUMA_32x32].addAvg = PFX(addAvg_32x32_neon);
-         p.pu[LUMA_32x64].addAvg = PFX(addAvg_32x64_neon);
-         p.pu[LUMA_48x64].addAvg = PFX(addAvg_48x64_neon);
-         p.pu[LUMA_64x16].addAvg = PFX(addAvg_64x16_neon);
-         p.pu[LUMA_64x32].addAvg = PFX(addAvg_64x32_neon);
-         p.pu[LUMA_64x48].addAvg = PFX(addAvg_64x48_neon);
-         p.pu[LUMA_64x64].addAvg = PFX(addAvg_64x64_neon);
+         p.pu[LUMA_4x4].addAvg[NONALIGNED]   = PFX(addAvg_4x4_neon);
+         p.pu[LUMA_4x8].addAvg[NONALIGNED]   = PFX(addAvg_4x8_neon);
+         p.pu[LUMA_4x16].addAvg[NONALIGNED]  = PFX(addAvg_4x16_neon);
+         p.pu[LUMA_8x4].addAvg[NONALIGNED]   = PFX(addAvg_8x4_neon);
+         p.pu[LUMA_8x8].addAvg[NONALIGNED]   = PFX(addAvg_8x8_neon);
+         p.pu[LUMA_8x16].addAvg[NONALIGNED]  = PFX(addAvg_8x16_neon);
+         p.pu[LUMA_8x32].addAvg[NONALIGNED]  = PFX(addAvg_8x32_neon);
+         p.pu[LUMA_12x16].addAvg[NONALIGNED] = PFX(addAvg_12x16_neon);
+         p.pu[LUMA_16x4].addAvg[NONALIGNED]  = PFX(addAvg_16x4_neon);
+         p.pu[LUMA_16x8].addAvg[NONALIGNED]  = PFX(addAvg_16x8_neon);
+         p.pu[LUMA_16x12].addAvg[NONALIGNED] = PFX(addAvg_16x12_neon);
+         p.pu[LUMA_16x16].addAvg[NONALIGNED] = PFX(addAvg_16x16_neon);
+         p.pu[LUMA_16x32].addAvg[NONALIGNED] = PFX(addAvg_16x32_neon);
+         p.pu[LUMA_16x64].addAvg[NONALIGNED] = PFX(addAvg_16x64_neon);
+         p.pu[LUMA_24x32].addAvg[NONALIGNED] = PFX(addAvg_24x32_neon);
+         p.pu[LUMA_32x8].addAvg[NONALIGNED]  = PFX(addAvg_32x8_neon);
+         p.pu[LUMA_32x16].addAvg[NONALIGNED] = PFX(addAvg_32x16_neon);
+         p.pu[LUMA_32x24].addAvg[NONALIGNED] = PFX(addAvg_32x24_neon);
+         p.pu[LUMA_32x32].addAvg[NONALIGNED] = PFX(addAvg_32x32_neon);
+         p.pu[LUMA_32x64].addAvg[NONALIGNED] = PFX(addAvg_32x64_neon);
+         p.pu[LUMA_48x64].addAvg[NONALIGNED] = PFX(addAvg_48x64_neon);
+         p.pu[LUMA_64x16].addAvg[NONALIGNED] = PFX(addAvg_64x16_neon);
+         p.pu[LUMA_64x32].addAvg[NONALIGNED] = PFX(addAvg_64x32_neon);
+         p.pu[LUMA_64x48].addAvg[NONALIGNED] = PFX(addAvg_64x48_neon);
+         p.pu[LUMA_64x64].addAvg[NONALIGNED] = PFX(addAvg_64x64_neon);
 
         // chroma addAvg
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_4x2].addAvg   = PFX(addAvg_4x2_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_4x4].addAvg   = PFX(addAvg_4x4_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_4x8].addAvg   = PFX(addAvg_4x8_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_4x16].addAvg  = PFX(addAvg_4x16_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_6x8].addAvg   = PFX(addAvg_6x8_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_8x2].addAvg   = PFX(addAvg_8x2_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_8x4].addAvg   = PFX(addAvg_8x4_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_8x6].addAvg   = PFX(addAvg_8x6_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_8x8].addAvg   = PFX(addAvg_8x8_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_8x16].addAvg  = PFX(addAvg_8x16_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_8x32].addAvg  = PFX(addAvg_8x32_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_12x16].addAvg = PFX(addAvg_12x16_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_16x4].addAvg  = PFX(addAvg_16x4_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_16x8].addAvg  = PFX(addAvg_16x8_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_16x12].addAvg = PFX(addAvg_16x12_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_16x16].addAvg = PFX(addAvg_16x16_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_16x32].addAvg = PFX(addAvg_16x32_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_24x32].addAvg = PFX(addAvg_24x32_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_32x8].addAvg  = PFX(addAvg_32x8_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_32x16].addAvg = PFX(addAvg_32x16_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_32x24].addAvg = PFX(addAvg_32x24_neon);
-        p.chroma[X265_CSP_I420].pu[CHROMA_420_32x32].addAvg = PFX(addAvg_32x32_neon);
-
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_4x8].addAvg   = PFX(addAvg_4x8_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_4x16].addAvg  = PFX(addAvg_4x16_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_4x32].addAvg  = PFX(addAvg_4x32_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_6x16].addAvg  = PFX(addAvg_6x16_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_8x4].addAvg   = PFX(addAvg_8x4_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_8x8].addAvg   = PFX(addAvg_8x8_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_8x12].addAvg  = PFX(addAvg_8x12_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_8x16].addAvg  = PFX(addAvg_8x16_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_8x32].addAvg  = PFX(addAvg_8x32_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_8x64].addAvg  = PFX(addAvg_8x64_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_12x32].addAvg = PFX(addAvg_12x32_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_16x8].addAvg  = PFX(addAvg_16x8_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_16x16].addAvg = PFX(addAvg_16x16_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_16x24].addAvg = PFX(addAvg_16x24_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_16x32].addAvg = PFX(addAvg_16x32_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_16x64].addAvg = PFX(addAvg_16x64_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_24x64].addAvg = PFX(addAvg_24x64_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_32x16].addAvg = PFX(addAvg_32x16_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_32x32].addAvg = PFX(addAvg_32x32_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_32x48].addAvg = PFX(addAvg_32x48_neon);
-        p.chroma[X265_CSP_I422].pu[CHROMA_422_32x64].addAvg = PFX(addAvg_32x64_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_4x2].addAvg[NONALIGNED]   = PFX(addAvg_4x2_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_4x4].addAvg[NONALIGNED]   = PFX(addAvg_4x4_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_4x8].addAvg[NONALIGNED]   = PFX(addAvg_4x8_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_4x16].addAvg[NONALIGNED]  = PFX(addAvg_4x16_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_6x8].addAvg[NONALIGNED]   = PFX(addAvg_6x8_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_8x2].addAvg[NONALIGNED]   = PFX(addAvg_8x2_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_8x4].addAvg[NONALIGNED]   = PFX(addAvg_8x4_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_8x6].addAvg[NONALIGNED]   = PFX(addAvg_8x6_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_8x8].addAvg[NONALIGNED]   = PFX(addAvg_8x8_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_8x16].addAvg[NONALIGNED]  = PFX(addAvg_8x16_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_8x32].addAvg[NONALIGNED]  = PFX(addAvg_8x32_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_12x16].addAvg[NONALIGNED] = PFX(addAvg_12x16_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_16x4].addAvg[NONALIGNED]  = PFX(addAvg_16x4_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_16x8].addAvg[NONALIGNED]  = PFX(addAvg_16x8_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_16x12].addAvg[NONALIGNED] = PFX(addAvg_16x12_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_16x16].addAvg[NONALIGNED] = PFX(addAvg_16x16_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_16x32].addAvg[NONALIGNED] = PFX(addAvg_16x32_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_24x32].addAvg[NONALIGNED] = PFX(addAvg_24x32_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_32x8].addAvg[NONALIGNED]  = PFX(addAvg_32x8_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_32x16].addAvg[NONALIGNED] = PFX(addAvg_32x16_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_32x24].addAvg[NONALIGNED] = PFX(addAvg_32x24_neon);
+        p.chroma[X265_CSP_I420].pu[CHROMA_420_32x32].addAvg[NONALIGNED] = PFX(addAvg_32x32_neon);
+
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_4x8].addAvg[NONALIGNED]   = PFX(addAvg_4x8_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_4x16].addAvg[NONALIGNED]  = PFX(addAvg_4x16_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_4x32].addAvg[NONALIGNED]  = PFX(addAvg_4x32_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_6x16].addAvg[NONALIGNED]  = PFX(addAvg_6x16_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_8x4].addAvg[NONALIGNED]   = PFX(addAvg_8x4_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_8x8].addAvg[NONALIGNED]   = PFX(addAvg_8x8_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_8x12].addAvg[NONALIGNED]  = PFX(addAvg_8x12_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_8x16].addAvg[NONALIGNED]  = PFX(addAvg_8x16_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_8x32].addAvg[NONALIGNED]  = PFX(addAvg_8x32_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_8x64].addAvg[NONALIGNED]  = PFX(addAvg_8x64_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_12x32].addAvg[NONALIGNED] = PFX(addAvg_12x32_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_16x8].addAvg[NONALIGNED]  = PFX(addAvg_16x8_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_16x16].addAvg[NONALIGNED] = PFX(addAvg_16x16_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_16x24].addAvg[NONALIGNED] = PFX(addAvg_16x24_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_16x32].addAvg[NONALIGNED] = PFX(addAvg_16x32_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_16x64].addAvg[NONALIGNED] = PFX(addAvg_16x64_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_24x64].addAvg[NONALIGNED] = PFX(addAvg_24x64_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_32x16].addAvg[NONALIGNED] = PFX(addAvg_32x16_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_32x32].addAvg[NONALIGNED] = PFX(addAvg_32x32_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_32x48].addAvg[NONALIGNED] = PFX(addAvg_32x48_neon);
+        p.chroma[X265_CSP_I422].pu[CHROMA_422_32x64].addAvg[NONALIGNED] = PFX(addAvg_32x64_neon);
 
         // quant
          p.quant = PFX(quant_neon);
@@ -402,7 +402,7 @@
         p.scale2D_64to32  = PFX(scale2D_64to32_neon);
 
         // scale1D_128to64
-        p.scale1D_128to64 = PFX(scale1D_128to64_neon);
+        p.scale1D_128to64[NONALIGNED] = PFX(scale1D_128to64_neon);
 
         // copy_count
         p.cu[BLOCK_4x4].copy_cnt     = PFX(copy_cnt_4_neon);
@@ -411,37 +411,37 @@
         p.cu[BLOCK_32x32].copy_cnt   = PFX(copy_cnt_32_neon);
 
         // filterPixelToShort
-        p.pu[LUMA_4x4].convert_p2s   = PFX(filterPixelToShort_4x4_neon);
-        p.pu[LUMA_4x8].convert_p2s   = PFX(filterPixelToShort_4x8_neon);
-        p.pu[LUMA_4x16].convert_p2s  = PFX(filterPixelToShort_4x16_neon);
-        p.pu[LUMA_8x4].convert_p2s   = PFX(filterPixelToShort_8x4_neon);
-        p.pu[LUMA_8x8].convert_p2s   = PFX(filterPixelToShort_8x8_neon);
-        p.pu[LUMA_8x16].convert_p2s  = PFX(filterPixelToShort_8x16_neon);
-        p.pu[LUMA_8x32].convert_p2s  = PFX(filterPixelToShort_8x32_neon);
-        p.pu[LUMA_12x16].convert_p2s = PFX(filterPixelToShort_12x16_neon);
-        p.pu[LUMA_16x4].convert_p2s  = PFX(filterPixelToShort_16x4_neon);
-        p.pu[LUMA_16x8].convert_p2s  = PFX(filterPixelToShort_16x8_neon);
-        p.pu[LUMA_16x12].convert_p2s = PFX(filterPixelToShort_16x12_neon);
-        p.pu[LUMA_16x16].convert_p2s = PFX(filterPixelToShort_16x16_neon);
-        p.pu[LUMA_16x32].convert_p2s = PFX(filterPixelToShort_16x32_neon);
-        p.pu[LUMA_16x64].convert_p2s = PFX(filterPixelToShort_16x64_neon);
-        p.pu[LUMA_24x32].convert_p2s = PFX(filterPixelToShort_24x32_neon);
-        p.pu[LUMA_32x8].convert_p2s  = PFX(filterPixelToShort_32x8_neon);
-        p.pu[LUMA_32x16].convert_p2s = PFX(filterPixelToShort_32x16_neon);
-        p.pu[LUMA_32x24].convert_p2s = PFX(filterPixelToShort_32x24_neon);
-        p.pu[LUMA_32x32].convert_p2s = PFX(filterPixelToShort_32x32_neon);
-        p.pu[LUMA_32x64].convert_p2s = PFX(filterPixelToShort_32x64_neon);
-        p.pu[LUMA_48x64].convert_p2s = PFX(filterPixelToShort_48x64_neon);
-        p.pu[LUMA_64x16].convert_p2s = PFX(filterPixelToShort_64x16_neon);
-        p.pu[LUMA_64x32].convert_p2s = PFX(filterPixelToShort_64x32_neon);
-        p.pu[LUMA_64x48].convert_p2s = PFX(filterPixelToShort_64x48_neon);
-        p.pu[LUMA_64x64].convert_p2s = PFX(filterPixelToShort_64x64_neon);
+        p.pu[LUMA_4x4].convert_p2s[NONALIGNED]   = PFX(filterPixelToShort_4x4_neon);
+        p.pu[LUMA_4x8].convert_p2s[NONALIGNED]   = PFX(filterPixelToShort_4x8_neon);
+        p.pu[LUMA_4x16].convert_p2s[NONALIGNED]  = PFX(filterPixelToShort_4x16_neon);
+        p.pu[LUMA_8x4].convert_p2s[NONALIGNED]   = PFX(filterPixelToShort_8x4_neon);
+        p.pu[LUMA_8x8].convert_p2s[NONALIGNED]   = PFX(filterPixelToShort_8x8_neon);
+        p.pu[LUMA_8x16].convert_p2s[NONALIGNED]  = PFX(filterPixelToShort_8x16_neon);
+        p.pu[LUMA_8x32].convert_p2s[NONALIGNED]  = PFX(filterPixelToShort_8x32_neon);
+        p.pu[LUMA_12x16].convert_p2s[NONALIGNED] = PFX(filterPixelToShort_12x16_neon);
+        p.pu[LUMA_16x4].convert_p2s[NONALIGNED]  = PFX(filterPixelToShort_16x4_neon);
+        p.pu[LUMA_16x8].convert_p2s[NONALIGNED]  = PFX(filterPixelToShort_16x8_neon);
+        p.pu[LUMA_16x12].convert_p2s[NONALIGNED] = PFX(filterPixelToShort_16x12_neon);
+        p.pu[LUMA_16x16].convert_p2s[NONALIGNED] = PFX(filterPixelToShort_16x16_neon);
+        p.pu[LUMA_16x32].convert_p2s[NONALIGNED] = PFX(filterPixelToShort_16x32_neon);
+        p.pu[LUMA_16x64].convert_p2s[NONALIGNED] = PFX(filterPixelToShort_16x64_neon);
+        p.pu[LUMA_24x32].convert_p2s[NONALIGNED] = PFX(filterPixelToShort_24x32_neon);
+        p.pu[LUMA_32x8].convert_p2s[NONALIGNED]  = PFX(filterPixelToShort_32x8_neon);
+        p.pu[LUMA_32x16].convert_p2s[NONALIGNED] = PFX(filterPixelToShort_32x16_neon);
+        p.pu[LUMA_32x24].convert_p2s[NONALIGNED] = PFX(filterPixelToShort_32x24_neon);
+        p.pu[LUMA_32x32].convert_p2s[NONALIGNED] = PFX(filterPixelToShort_32x32_neon);
+        p.pu[LUMA_32x64].convert_p2s[NONALIGNED] = PFX(filterPixelToShort_32x64_neon);
+        p.pu[LUMA_48x64].convert_p2s[NONALIGNED] = PFX(filterPixelToShort_48x64_neon);
+        p.pu[LUMA_64x16].convert_p2s[NONALIGNED] = PFX(filterPixelToShort_64x16_neon);
+        p.pu[LUMA_64x32].convert_p2s[NONALIGNED] = PFX(filterPixelToShort_64x32_neon);
+        p.pu[LUMA_64x48].convert_p2s[NONALIGNED] = PFX(filterPixelToShort_64x48_neon);
+        p.pu[LUMA_64x64].convert_p2s[NONALIGNED] = PFX(filterPixelToShort_64x64_neon);
 
         // Block_fill
-        p.cu[BLOCK_4x4].blockfill_s   = PFX(blockfill_s_4x4_neon);
-        p.cu[BLOCK_8x8].blockfill_s   = PFX(blockfill_s_8x8_neon);
-        p.cu[BLOCK_16x16].blockfill_s = PFX(blockfill_s_16x16_neon);
-        p.cu[BLOCK_32x32].blockfill_s = PFX(blockfill_s_32x32_neon);
+        p.cu[BLOCK_4x4].blockfill_s[NONALIGNED]   = PFX(blockfill_s_4x4_neon);
+        p.cu[BLOCK_8x8].blockfill_s[NONALIGNED]   = PFX(blockfill_s_8x8_neon);
+        p.cu[BLOCK_16x16].blockfill_s[NONALIGNED] = PFX(blockfill_s_16x16_neon);
+        p.cu[BLOCK_32x32].blockfill_s[NONALIGNED] = PFX(blockfill_s_32x32_neon);
 
         // Blockcopy_ss
         p.cu[BLOCK_4x4].copy_ss   = PFX(blockcopy_ss_4x4_neon);
@@ -495,21 +495,21 @@
         p.chroma[X265_CSP_I422].cu[BLOCK_422_32x64].copy_sp = PFX(blockcopy_sp_32x64_neon);
 
         // pixel_add_ps
-        p.cu[BLOCK_4x4].add_ps   = PFX(pixel_add_ps_4x4_neon);
-        p.cu[BLOCK_8x8].add_ps   = PFX(pixel_add_ps_8x8_neon);
-        p.cu[BLOCK_16x16].add_ps = PFX(pixel_add_ps_16x16_neon);
-        p.cu[BLOCK_32x32].add_ps = PFX(pixel_add_ps_32x32_neon);
-        p.cu[BLOCK_64x64].add_ps = PFX(pixel_add_ps_64x64_neon);
+        p.cu[BLOCK_4x4].add_ps[NONALIGNED]   = PFX(pixel_add_ps_4x4_neon);
+        p.cu[BLOCK_8x8].add_ps[NONALIGNED]   = PFX(pixel_add_ps_8x8_neon);
+        p.cu[BLOCK_16x16].add_ps[NONALIGNED] = PFX(pixel_add_ps_16x16_neon);
+        p.cu[BLOCK_32x32].add_ps[NONALIGNED] = PFX(pixel_add_ps_32x32_neon);
+        p.cu[BLOCK_64x64].add_ps[NONALIGNED] = PFX(pixel_add_ps_64x64_neon);
 
         // chroma add_ps
-        p.chroma[X265_CSP_I420].cu[BLOCK_420_4x4].add_ps   = PFX(pixel_add_ps_4x4_neon);
-        p.chroma[X265_CSP_I420].cu[BLOCK_420_8x8].add_ps   = PFX(pixel_add_ps_8x8_neon);
-        p.chroma[X265_CSP_I420].cu[BLOCK_420_16x16].add_ps = PFX(pixel_add_ps_16x16_neon);
-        p.chroma[X265_CSP_I420].cu[BLOCK_420_32x32].add_ps = PFX(pixel_add_ps_32x32_neon);
-        p.chroma[X265_CSP_I422].cu[BLOCK_422_4x8].add_ps   = PFX(pixel_add_ps_4x8_neon);
-        p.chroma[X265_CSP_I422].cu[BLOCK_422_8x16].add_ps  = PFX(pixel_add_ps_8x16_neon);
-        p.chroma[X265_CSP_I422].cu[BLOCK_422_16x32].add_ps = PFX(pixel_add_ps_16x32_neon);
-        p.chroma[X265_CSP_I422].cu[BLOCK_422_32x64].add_ps = PFX(pixel_add_ps_32x64_neon);
+        p.chroma[X265_CSP_I420].cu[BLOCK_420_4x4].add_ps[NONALIGNED]   = PFX(pixel_add_ps_4x4_neon);
+        p.chroma[X265_CSP_I420].cu[BLOCK_420_8x8].add_ps[NONALIGNED]   = PFX(pixel_add_ps_8x8_neon);
+        p.chroma[X265_CSP_I420].cu[BLOCK_420_16x16].add_ps[NONALIGNED] = PFX(pixel_add_ps_16x16_neon);
+        p.chroma[X265_CSP_I420].cu[BLOCK_420_32x32].add_ps[NONALIGNED] = PFX(pixel_add_ps_32x32_neon);
+        p.chroma[X265_CSP_I422].cu[BLOCK_422_4x8].add_ps[NONALIGNED]   = PFX(pixel_add_ps_4x8_neon);
+        p.chroma[X265_CSP_I422].cu[BLOCK_422_8x16].add_ps[NONALIGNED]  = PFX(pixel_add_ps_8x16_neon);
+        p.chroma[X265_CSP_I422].cu[BLOCK_422_16x32].add_ps[NONALIGNED] = PFX(pixel_add_ps_16x32_neon);
+        p.chroma[X265_CSP_I422].cu[BLOCK_422_32x64].add_ps[NONALIGNED] = PFX(pixel_add_ps_32x64_neon);
 
         // cpy2Dto1D_shr
         p.cu[BLOCK_4x4].cpy2Dto1D_shr   = PFX(cpy2Dto1D_shr_4x4_neon);
@@ -518,10 +518,10 @@
         p.cu[BLOCK_32x32].cpy2Dto1D_shr = PFX(cpy2Dto1D_shr_32x32_neon);
 
         // ssd_s
-        p.cu[BLOCK_4x4].ssd_s   = PFX(pixel_ssd_s_4x4_neon);
-        p.cu[BLOCK_8x8].ssd_s   = PFX(pixel_ssd_s_8x8_neon);
-        p.cu[BLOCK_16x16].ssd_s = PFX(pixel_ssd_s_16x16_neon);
-        p.cu[BLOCK_32x32].ssd_s = PFX(pixel_ssd_s_32x32_neon);
+        p.cu[BLOCK_4x4].ssd_s[NONALIGNED]   = PFX(pixel_ssd_s_4x4_neon);
+        p.cu[BLOCK_8x8].ssd_s[NONALIGNED]   = PFX(pixel_ssd_s_8x8_neon);
+        p.cu[BLOCK_16x16].ssd_s[NONALIGNED] = PFX(pixel_ssd_s_16x16_neon);
+        p.cu[BLOCK_32x32].ssd_s[NONALIGNED] = PFX(pixel_ssd_s_32x32_neon);
 
         // sse_ss
         p.cu[BLOCK_4x4].sse_ss   = PFX(pixel_sse_ss_4x4_neon);
@@ -548,10 +548,10 @@
         p.chroma[X265_CSP_I422].cu[BLOCK_422_32x64].sub_ps = PFX(pixel_sub_ps_32x64_neon);
 
         // calc_Residual
-        p.cu[BLOCK_4x4].calcresidual   = PFX(getResidual4_neon);
-        p.cu[BLOCK_8x8].calcresidual   = PFX(getResidual8_neon);
-        p.cu[BLOCK_16x16].calcresidual = PFX(getResidual16_neon);
-        p.cu[BLOCK_32x32].calcresidual = PFX(getResidual32_neon);
+        p.cu[BLOCK_4x4].calcresidual[NONALIGNED]   = PFX(getResidual4_neon);
+        p.cu[BLOCK_8x8].calcresidual[NONALIGNED]   = PFX(getResidual8_neon);
+        p.cu[BLOCK_16x16].calcresidual[NONALIGNED] = PFX(getResidual16_neon);
+        p.cu[BLOCK_32x32].calcresidual[NONALIGNED] = PFX(getResidual32_neon);
 
         // sse_pp
         p.cu[BLOCK_4x4].sse_pp   = PFX(pixel_sse_pp_4x4_neon);
@@ -722,31 +722,31 @@
         p.pu[LUMA_64x64].sad_x4 = PFX(sad_x4_64x64_neon);
 
         // pixel_avg_pp
-        p.pu[LUMA_4x4].pixelavg_pp   = PFX(pixel_avg_pp_4x4_neon);
-        p.pu[LUMA_4x8].pixelavg_pp   = PFX(pixel_avg_pp_4x8_neon);
-        p.pu[LUMA_4x16].pixelavg_pp  = PFX(pixel_avg_pp_4x16_neon);
-        p.pu[LUMA_8x4].pixelavg_pp   = PFX(pixel_avg_pp_8x4_neon);
-        p.pu[LUMA_8x8].pixelavg_pp   = PFX(pixel_avg_pp_8x8_neon);
-        p.pu[LUMA_8x16].pixelavg_pp  = PFX(pixel_avg_pp_8x16_neon);
-        p.pu[LUMA_8x32].pixelavg_pp  = PFX(pixel_avg_pp_8x32_neon);
-        p.pu[LUMA_12x16].pixelavg_pp = PFX(pixel_avg_pp_12x16_neon);
-        p.pu[LUMA_16x4].pixelavg_pp  = PFX(pixel_avg_pp_16x4_neon);
-        p.pu[LUMA_16x8].pixelavg_pp  = PFX(pixel_avg_pp_16x8_neon);
-        p.pu[LUMA_16x12].pixelavg_pp = PFX(pixel_avg_pp_16x12_neon);
-        p.pu[LUMA_16x16].pixelavg_pp = PFX(pixel_avg_pp_16x16_neon);
-        p.pu[LUMA_16x32].pixelavg_pp = PFX(pixel_avg_pp_16x32_neon);
-        p.pu[LUMA_16x64].pixelavg_pp = PFX(pixel_avg_pp_16x64_neon);
-        p.pu[LUMA_24x32].pixelavg_pp = PFX(pixel_avg_pp_24x32_neon);
-        p.pu[LUMA_32x8].pixelavg_pp  = PFX(pixel_avg_pp_32x8_neon);
-        p.pu[LUMA_32x16].pixelavg_pp = PFX(pixel_avg_pp_32x16_neon);
-        p.pu[LUMA_32x24].pixelavg_pp = PFX(pixel_avg_pp_32x24_neon);
-        p.pu[LUMA_32x32].pixelavg_pp = PFX(pixel_avg_pp_32x32_neon);
-        p.pu[LUMA_32x64].pixelavg_pp = PFX(pixel_avg_pp_32x64_neon);
-        p.pu[LUMA_48x64].pixelavg_pp = PFX(pixel_avg_pp_48x64_neon);
-        p.pu[LUMA_64x16].pixelavg_pp = PFX(pixel_avg_pp_64x16_neon);
-        p.pu[LUMA_64x32].pixelavg_pp = PFX(pixel_avg_pp_64x32_neon);
-        p.pu[LUMA_64x48].pixelavg_pp = PFX(pixel_avg_pp_64x48_neon);
-        p.pu[LUMA_64x64].pixelavg_pp = PFX(pixel_avg_pp_64x64_neon);
+        p.pu[LUMA_4x4].pixelavg_pp[NONALIGNED]   = PFX(pixel_avg_pp_4x4_neon);
+        p.pu[LUMA_4x8].pixelavg_pp[NONALIGNED]   = PFX(pixel_avg_pp_4x8_neon);
+        p.pu[LUMA_4x16].pixelavg_pp[NONALIGNED]  = PFX(pixel_avg_pp_4x16_neon);
+        p.pu[LUMA_8x4].pixelavg_pp[NONALIGNED]   = PFX(pixel_avg_pp_8x4_neon);
+        p.pu[LUMA_8x8].pixelavg_pp[NONALIGNED]   = PFX(pixel_avg_pp_8x8_neon);
+        p.pu[LUMA_8x16].pixelavg_pp[NONALIGNED]  = PFX(pixel_avg_pp_8x16_neon);
+        p.pu[LUMA_8x32].pixelavg_pp[NONALIGNED]  = PFX(pixel_avg_pp_8x32_neon);
+        p.pu[LUMA_12x16].pixelavg_pp[NONALIGNED] = PFX(pixel_avg_pp_12x16_neon);
+        p.pu[LUMA_16x4].pixelavg_pp[NONALIGNED]  = PFX(pixel_avg_pp_16x4_neon);
+        p.pu[LUMA_16x8].pixelavg_pp[NONALIGNED]  = PFX(pixel_avg_pp_16x8_neon);
+        p.pu[LUMA_16x12].pixelavg_pp[NONALIGNED] = PFX(pixel_avg_pp_16x12_neon);
+        p.pu[LUMA_16x16].pixelavg_pp[NONALIGNED] = PFX(pixel_avg_pp_16x16_neon);
+        p.pu[LUMA_16x32].pixelavg_pp[NONALIGNED] = PFX(pixel_avg_pp_16x32_neon);
+        p.pu[LUMA_16x64].pixelavg_pp[NONALIGNED] = PFX(pixel_avg_pp_16x64_neon);
+        p.pu[LUMA_24x32].pixelavg_pp[NONALIGNED] = PFX(pixel_avg_pp_24x32_neon);
+        p.pu[LUMA_32x8].pixelavg_pp[NONALIGNED]  = PFX(pixel_avg_pp_32x8_neon);
+        p.pu[LUMA_32x16].pixelavg_pp[NONALIGNED] = PFX(pixel_avg_pp_32x16_neon);
+        p.pu[LUMA_32x24].pixelavg_pp[NONALIGNED] = PFX(pixel_avg_pp_32x24_neon);
+        p.pu[LUMA_32x32].pixelavg_pp[NONALIGNED] = PFX(pixel_avg_pp_32x32_neon);
+        p.pu[LUMA_32x64].pixelavg_pp[NONALIGNED] = PFX(pixel_avg_pp_32x64_neon);
+        p.pu[LUMA_48x64].pixelavg_pp[NONALIGNED] = PFX(pixel_avg_pp_48x64_neon);
+        p.pu[LUMA_64x16].pixelavg_pp[NONALIGNED] = PFX(pixel_avg_pp_64x16_neon);
+        p.pu[LUMA_64x32].pixelavg_pp[NONALIGNED] = PFX(pixel_avg_pp_64x32_neon);
+        p.pu[LUMA_64x48].pixelavg_pp[NONALIGNED] = PFX(pixel_avg_pp_64x48_neon);
+        p.pu[LUMA_64x64].pixelavg_pp[NONALIGNED] = PFX(pixel_avg_pp_64x64_neon);
 
         // planecopy
         p.planecopy_cp = PFX(pixel_planecopy_cp_neon);
diff -ruN A/source/common/arm/asm.S B/source/common/arm/asm.S
--- A/source/common/arm/asm.S	2026-11-25 22:33:26.875485025 -0600
+++ B/source/common/arm/asm.S	2026-11-25 17:21:40.000000000 -0600
@@ -43,6 +43,10 @@
 #   define EXTERN_ASM
 #endif
 
+#define PFX3(prefix, name) prefix ## _ ## name
+#define PFX2(prefix, name) PFX3(prefix, name)
+#define PFX(name)          PFX2(X265_NS, name)
+
 #ifdef __ELF__
 #   define ELF
 #else
diff -ruN A/source/common/arm/blockcopy8.h B/source/common/arm/blockcopy8.h
--- A/source/common/arm/blockcopy8.h	2026-11-25 22:33:26.875539023 -0600
+++ B/source/common/arm/blockcopy8.h	2026-11-25 18:31:27.000000000 -0600
@@ -26,98 +26,98 @@
 #ifndef X265_BLOCKCOPY8_ARM_H
 #define X265_BLOCKCOPY8_ARM_H
 
-void x265_blockcopy_pp_16x16_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_8x4_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_8x8_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_8x16_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_8x32_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_12x16_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_4x4_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_4x8_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_4x16_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_16x4_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_16x8_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_16x12_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_16x32_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_16x64_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_24x32_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_32x8_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_32x16_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_32x24_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_32x32_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_32x64_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_48x64_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_64x16_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_64x32_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_64x48_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_64x64_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_2x4_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_2x8_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_2x16_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_6x8_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_6x16_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_8x2_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_8x6_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_8x12_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_8x64_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_12x32_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_4x2_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_4x32_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_16x24_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_24x64_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-void x265_blockcopy_pp_32x48_neon(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-
-void x265_cpy2Dto1D_shr_4x4_neon(int16_t* dst, const int16_t* src, intptr_t srcStride, int shift);
-void x265_cpy2Dto1D_shr_8x8_neon(int16_t* dst, const int16_t* src, intptr_t srcStride, int shift);
-void x265_cpy2Dto1D_shr_16x16_neon(int16_t* dst, const int16_t* src, intptr_t srcStride, int shift);
-void x265_cpy2Dto1D_shr_32x32_neon(int16_t* dst, const int16_t* src, intptr_t srcStride, int shift);
-
-void x265_blockcopy_sp_4x4_neon(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-void x265_blockcopy_sp_8x8_neon(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-void x265_blockcopy_sp_16x16_neon(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-void x265_blockcopy_sp_32x32_neon(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-void x265_blockcopy_sp_64x64_neon(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-
-void x265_blockcopy_ps_4x4_neon(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
-void x265_blockcopy_ps_8x8_neon(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
-void x265_blockcopy_ps_16x16_neon(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
-void x265_blockcopy_ps_32x32_neon(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
-void x265_blockcopy_ps_64x64_neon(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
-
-void x265_blockcopy_ss_4x4_neon(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-void x265_blockcopy_ss_8x8_neon(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-void x265_blockcopy_ss_16x16_neon(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-void x265_blockcopy_ss_32x32_neon(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-void x265_blockcopy_ss_64x64_neon(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+void PFX(blockcopy_pp_16x16_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_8x4_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_8x8_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_8x16_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_8x32_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_12x16_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_4x4_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_4x8_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_4x16_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_16x4_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_16x8_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_16x12_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_16x32_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_16x64_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_24x32_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_32x8_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_32x16_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_32x24_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_32x32_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_32x64_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_48x64_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_64x16_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_64x32_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_64x48_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_64x64_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_2x4_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_2x8_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_2x16_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_6x8_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_6x16_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_8x2_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_8x6_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_8x12_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_8x64_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_12x32_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_4x2_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_4x32_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_16x24_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_24x64_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+void PFX(blockcopy_pp_32x48_neon)(pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+
+void PFX(cpy2Dto1D_shr_4x4_neon) (int16_t* dst, const int16_t* src, intptr_t srcStride, int shift);
+void PFX(cpy2Dto1D_shr_8x8_neon) (int16_t* dst, const int16_t* src, intptr_t srcStride, int shift);
+void PFX(cpy2Dto1D_shr_16x16_neon) (int16_t* dst, const int16_t* src, intptr_t srcStride, int shift);
+void PFX(cpy2Dto1D_shr_32x32_neon) (int16_t* dst, const int16_t* src, intptr_t srcStride, int shift);
+
+void PFX(blockcopy_sp_4x4_neon)(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+void PFX(blockcopy_sp_8x8_neon)(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+void PFX(blockcopy_sp_16x16_neon)(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+void PFX(blockcopy_sp_32x32_neon)(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+void PFX(blockcopy_sp_64x64_neon)(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+
+void PFX(blockcopy_ps_4x4_neon)(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
+void PFX(blockcopy_ps_8x8_neon)(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
+void PFX(blockcopy_ps_16x16_neon)(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
+void PFX(blockcopy_ps_32x32_neon)(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
+void PFX(blockcopy_ps_64x64_neon)(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
+
+void PFX(blockcopy_ss_4x4_neon)(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+void PFX(blockcopy_ss_8x8_neon)(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+void PFX(blockcopy_ss_16x16_neon)(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+void PFX(blockcopy_ss_32x32_neon)(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+void PFX(blockcopy_ss_64x64_neon)(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
 
 // chroma blockcopy
-void x265_blockcopy_ss_4x8_neon(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-void x265_blockcopy_ss_8x16_neon(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-void x265_blockcopy_ss_16x32_neon(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-void x265_blockcopy_ss_32x64_neon(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-
-void x265_blockcopy_sp_4x8_neon(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-void x265_blockcopy_sp_8x16_neon(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-void x265_blockcopy_sp_16x32_neon(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-void x265_blockcopy_sp_32x64_neon(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
-
-void x265_blockcopy_ps_4x8_neon(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
-void x265_blockcopy_ps_8x16_neon(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
-void x265_blockcopy_ps_16x32_neon(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
-void x265_blockcopy_ps_32x64_neon(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
-
-void x265_blockfill_s_4x4_neon(int16_t* dst, intptr_t dstride, int16_t val);
-void x265_blockfill_s_8x8_neon(int16_t* dst, intptr_t dstride, int16_t val);
-void x265_blockfill_s_16x16_neon(int16_t* dst, intptr_t dstride, int16_t val);
-void x265_blockfill_s_32x32_neon(int16_t* dst, intptr_t dstride, int16_t val);
-
-uint32_t x265_copy_cnt_4_neon(int16_t* coeff, const int16_t* residual, intptr_t resiStride);
-uint32_t x265_copy_cnt_8_neon(int16_t* coeff, const int16_t* residual, intptr_t resiStride);
-uint32_t x265_copy_cnt_16_neon(int16_t* coeff, const int16_t* residual, intptr_t resiStride);
-uint32_t x265_copy_cnt_32_neon(int16_t* coeff, const int16_t* residual, intptr_t resiStride);
-
-int x265_count_nonzero_4_neon(const int16_t* quantCoeff);
-int x265_count_nonzero_8_neon(const int16_t* quantCoeff);
-int x265_count_nonzero_16_neon(const int16_t* quantCoeff);
-int x265_count_nonzero_32_neon(const int16_t* quantCoeff);
+void PFX(blockcopy_ss_4x8_neon)(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+void PFX(blockcopy_ss_8x16_neon)(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+void PFX(blockcopy_ss_16x32_neon)(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+void PFX(blockcopy_ss_32x64_neon)(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+
+void PFX(blockcopy_sp_4x8_neon)(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+void PFX(blockcopy_sp_8x16_neon)(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+void PFX(blockcopy_sp_16x32_neon)(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+void PFX(blockcopy_sp_32x64_neon)(pixel* a, intptr_t stridea, const int16_t* b, intptr_t strideb);
+
+void PFX(blockcopy_ps_4x8_neon)(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
+void PFX(blockcopy_ps_8x16_neon)(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
+void PFX(blockcopy_ps_16x32_neon)(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
+void PFX(blockcopy_ps_32x64_neon)(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb);
+
+void PFX(blockfill_s_4x4_neon)(int16_t* dst, intptr_t dstride, int16_t val);
+void PFX(blockfill_s_8x8_neon)(int16_t* dst, intptr_t dstride, int16_t val);
+void PFX(blockfill_s_16x16_neon)(int16_t* dst, intptr_t dstride, int16_t val);
+void PFX(blockfill_s_32x32_neon)(int16_t* dst, intptr_t dstride, int16_t val);
+
+uint32_t PFX(copy_cnt_4_neon)(int16_t* coeff, const int16_t* residual, intptr_t resiStride);
+uint32_t PFX(copy_cnt_8_neon)(int16_t* coeff, const int16_t* residual, intptr_t resiStride);
+uint32_t PFX(copy_cnt_16_neon)(int16_t* coeff, const int16_t* residual, intptr_t resiStride);
+uint32_t PFX(copy_cnt_32_neon)(int16_t* coeff, const int16_t* residual, intptr_t resiStride);
+
+int PFX(count_nonzero_4_neon)(const int16_t* quantCoeff);
+int PFX(count_nonzero_8_neon)(const int16_t* quantCoeff);
+int PFX(count_nonzero_16_neon)(const int16_t* quantCoeff);
+int PFX(count_nonzero_32_neon)(const int16_t* quantCoeff);
 #endif // ifndef X265_I386_PIXEL_ARM_H
diff -ruN A/source/common/arm/blockcopy8.S B/source/common/arm/blockcopy8.S
--- A/source/common/arm/blockcopy8.S	2026-11-25 22:33:26.875508654 -0600
+++ B/source/common/arm/blockcopy8.S	2026-11-25 17:21:40.000000000 -0600
@@ -35,7 +35,7 @@
  * r1   - stridea
  * r2   - b
  * r3   - strideb */
-function x265_blockcopy_sp_4x4_neon
+function PFX(blockcopy_sp_4x4_neon)
     lsl             r3, #1
 .rept 2
     vld1.u16        {q0}, [r2], r3
@@ -48,7 +48,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_sp_8x8_neon
+function PFX(blockcopy_sp_8x8_neon)
     lsl             r3, #1
 .rept 4
     vld1.u16        {q0}, [r2], r3
@@ -61,7 +61,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_sp_16x16_neon
+function PFX(blockcopy_sp_16x16_neon)
     lsl             r3, #1
 .rept 8
     vld1.u16        {q0, q1}, [r2], r3
@@ -76,7 +76,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_sp_32x32_neon
+function PFX(blockcopy_sp_32x32_neon)
     mov             r12, #4
     lsl             r3, #1
     sub             r3, #32
@@ -105,7 +105,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_sp_64x64_neon
+function PFX(blockcopy_sp_64x64_neon)
     mov             r12, #16
     lsl             r3, #1
     sub             r3, #96
@@ -136,7 +136,7 @@
 endfunc
 
 // void blockcopy_ps(int16_t* a, intptr_t stridea, const pixel* b, intptr_t strideb)
-function x265_blockcopy_ps_4x4_neon
+function PFX(blockcopy_ps_4x4_neon)
     lsl             r1, #1
 .rept 2
     vld1.u8         {d0}, [r2], r3
@@ -149,7 +149,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_ps_8x8_neon
+function PFX(blockcopy_ps_8x8_neon)
     lsl             r1, #1
 .rept 4
     vld1.u8         {d0}, [r2], r3
@@ -162,7 +162,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_ps_16x16_neon
+function PFX(blockcopy_ps_16x16_neon)
     lsl             r1, #1
 .rept 8
     vld1.u8         {q0}, [r2], r3
@@ -177,7 +177,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_ps_32x32_neon
+function PFX(blockcopy_ps_32x32_neon)
     lsl             r1, #1
     sub             r1, #32
     mov             r12, #4
@@ -205,7 +205,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_ps_64x64_neon
+function PFX(blockcopy_ps_64x64_neon)
     lsl             r1, #1
     sub             r1, #96
     sub             r3, #32
@@ -235,7 +235,7 @@
 endfunc
 
 // void x265_blockcopy_ss(int16_t* a, intptr_t stridea, const int16_t* b, intptr_t strideb)
-function x265_blockcopy_ss_4x4_neon
+function PFX(blockcopy_ss_4x4_neon)
     lsl             r1, #1
     lsl             r3, #1
 .rept 2
@@ -247,7 +247,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_ss_8x8_neon
+function PFX(blockcopy_ss_8x8_neon)
     lsl             r1, #1
     lsl             r3, #1
 .rept 4
@@ -259,7 +259,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_ss_16x16_neon
+function PFX(blockcopy_ss_16x16_neon)
     lsl             r1, #1
     lsl             r3, #1
 .rept 8
@@ -271,7 +271,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_ss_32x32_neon
+function PFX(blockcopy_ss_32x32_neon)
     lsl             r1, #1
     lsl             r3, #1
     mov             r12, #4
@@ -289,7 +289,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_ss_64x64_neon
+function PFX(blockcopy_ss_64x64_neon)
     lsl             r1, #1
     lsl             r3, #1
     mov             r12, #8
@@ -313,7 +313,7 @@
 endfunc
 
 /******** Chroma blockcopy********/
-function x265_blockcopy_ss_4x8_neon
+function PFX(blockcopy_ss_4x8_neon)
     lsl             r1, #1
     lsl             r3, #1
 .rept 4
@@ -325,7 +325,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_ss_8x16_neon
+function PFX(blockcopy_ss_8x16_neon)
     lsl             r1, #1
     lsl             r3, #1
 .rept 8
@@ -337,7 +337,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_ss_16x32_neon
+function PFX(blockcopy_ss_16x32_neon)
     lsl             r1, #1
     lsl             r3, #1
 .rept 16
@@ -349,7 +349,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_ss_32x64_neon
+function PFX(blockcopy_ss_32x64_neon)
     lsl             r1, #1
     lsl             r3, #1
     mov             r12, #8
@@ -368,7 +368,7 @@
 endfunc
 
 // chroma blockcopy_ps
-function x265_blockcopy_ps_4x8_neon
+function PFX(blockcopy_ps_4x8_neon)
     lsl             r1, #1
 .rept 4
     vld1.u8         {d0}, [r2], r3
@@ -381,7 +381,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_ps_8x16_neon
+function PFX(blockcopy_ps_8x16_neon)
     lsl             r1, #1
 .rept 8
     vld1.u8         {d0}, [r2], r3
@@ -394,7 +394,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_ps_16x32_neon
+function PFX(blockcopy_ps_16x32_neon)
     lsl             r1, #1
     mov             r12, #4
 loop_cps_16x32:
@@ -413,7 +413,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_ps_32x64_neon
+function PFX(blockcopy_ps_32x64_neon)
     lsl             r1, #1
     sub             r1, #32
     mov             r12, #8
@@ -442,7 +442,7 @@
 endfunc
 
 // chroma blockcopy_sp
-function x265_blockcopy_sp_4x8_neon
+function PFX(blockcopy_sp_4x8_neon)
     lsl             r3, #1
 .rept 4
     vld1.u16        {q0}, [r2], r3
@@ -455,7 +455,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_sp_8x16_neon
+function PFX(blockcopy_sp_8x16_neon)
     lsl             r3, #1
 .rept 8
     vld1.u16        {q0}, [r2], r3
@@ -468,7 +468,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_sp_16x32_neon
+function PFX(blockcopy_sp_16x32_neon)
     lsl             r3, #1
     mov             r12, #4
 loop_csp_16x32:
@@ -487,7 +487,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_sp_32x64_neon
+function PFX(blockcopy_sp_32x64_neon)
     mov             r12, #8
     lsl             r3, #1
     sub             r3, #32
@@ -517,7 +517,7 @@
 endfunc
 
 // void x265_blockfill_s_neon(int16_t* dst, intptr_t dstride, int16_t val)
-function x265_blockfill_s_4x4_neon
+function PFX(blockfill_s_4x4_neon)
     vdup.u16        d0, r2
     lsl             r1, #1
 .rept 4
@@ -526,7 +526,7 @@
     bx              lr
 endfunc
 
-function x265_blockfill_s_8x8_neon
+function PFX(blockfill_s_8x8_neon)
     vdup.u16        q0, r2
     lsl             r1, #1
 .rept 8
@@ -535,7 +535,7 @@
     bx              lr
 endfunc
 
-function x265_blockfill_s_16x16_neon
+function PFX(blockfill_s_16x16_neon)
     vdup.u16        q0, r2
     vmov            q1, q0
     lsl             r1, #1
@@ -545,7 +545,7 @@
     bx              lr
 endfunc
 
-function x265_blockfill_s_32x32_neon
+function PFX(blockfill_s_32x32_neon)
     vdup.u16        q0, r2
     vmov            q1, q0
     lsl             r1, #1
@@ -558,7 +558,7 @@
 endfunc
 
 // uint32_t copy_count(int16_t* coeff, const int16_t* residual, intptr_t resiStride)
-function x265_copy_cnt_4_neon
+function PFX(copy_cnt_4_neon)
     lsl             r2, #1
     mov             r12, #8
     veor            d4, d4
@@ -580,7 +580,7 @@
     bx              lr
 endfunc
 
-function x265_copy_cnt_8_neon
+function PFX(copy_cnt_8_neon)
     lsl             r2, #1
     mov             r12, #16
     veor            q8, q8
@@ -604,7 +604,7 @@
     bx              lr
 endfunc
 
-function x265_copy_cnt_16_neon
+function PFX(copy_cnt_16_neon)
     lsl             r2, #1
     mov             r12, #32
     veor            q2, q2
@@ -627,7 +627,7 @@
     bx              lr
 endfunc
 
-function x265_copy_cnt_32_neon
+function PFX(copy_cnt_32_neon)
     lsl             r2, #1
     sub             r2, #32
     mov             r12, #32
@@ -663,7 +663,7 @@
 endfunc
 
 // int  count_nonzero_c(const int16_t* quantCoeff)
-function x265_count_nonzero_4_neon
+function PFX(count_nonzero_4_neon)
     vld1.s16        {d0-d3}, [r0]
     vceq.u16        q0, #0
     vceq.u16        q1, #0
@@ -681,7 +681,7 @@
     bx              lr
 endfunc
 
-function x265_count_nonzero_8_neon
+function PFX(count_nonzero_8_neon)
     vldm            r0, {q8-q15}
     eor             r1, r1
     vceq.u16        q8, #0
@@ -713,7 +713,7 @@
     bx              lr
 endfunc
 
-function x265_count_nonzero_16_neon
+function PFX(count_nonzero_16_neon)
     vldm            r0!, {q8-q15}
     eor             r1, r1
     vceq.u16        q8, #0
@@ -772,7 +772,7 @@
     bx              lr
 endfunc
 
-function x265_count_nonzero_32_neon
+function PFX(count_nonzero_32_neon)
     vldm            r0!, {q8-q15}
     vceq.u16        q8, #0
     vceq.u16        q9, #0
diff -ruN A/source/common/arm/cpu-a.S B/source/common/arm/cpu-a.S
--- A/source/common/arm/cpu-a.S	2026-11-25 22:33:26.875562405 -0600
+++ B/source/common/arm/cpu-a.S	2026-11-25 17:21:40.000000000 -0600
@@ -30,7 +30,7 @@
 
 // done in gas because .fpu neon overrides the refusal to assemble
 // instructions the selected -march/-mcpu doesn't support
-function x265_cpu_neon_test
+function PFX(cpu_neon_test)
     vadd.i16    q0, q0, q0
     bx          lr
 endfunc
@@ -38,7 +38,7 @@
 // return: 0 on success
 //         1 if counters were already enabled
 //         9 if lo-res counters were already enabled
-function x265_cpu_enable_armv7_counter, export=0
+function PFX(cpu_enable_armv7_counter), export=0
     mrc         p15, 0, r2, c9, c12, 0      // read PMNC
     ands        r0, r2, #1
     andne       r0, r2, #9
@@ -51,7 +51,7 @@
     bx          lr
 endfunc
 
-function x265_cpu_disable_armv7_counter, export=0
+function PFX(cpu_disable_armv7_counter), export=0
     mrc         p15, 0, r0, c9, c12, 0      // read PMNC
     bic         r0, r0, #1                  // disable counters
     mcr         p15, 0, r0, c9, c12, 0      // write PMNC
@@ -65,14 +65,14 @@
 
 // return: 0 if transfers neon -> arm transfers take more than 10 cycles
 //         nonzero otherwise
-function x265_cpu_fast_neon_mrc_test
+function PFX(cpu_fast_neon_mrc_test)
     // check for user access to performance counters
     mrc         p15, 0, r0, c9, c14, 0
     cmp         r0, #0
     bxeq        lr
 
     push        {r4-r6,lr}
-    bl          x265_cpu_enable_armv7_counter
+    bl PFX(cpu_enable_armv7_counter)
     ands        r1, r0, #8
     mov         r3, #0
     mov         ip, #4
@@ -100,7 +100,7 @@
 
     // disable counters if we enabled them
     ands        r0, r0, #1
-    bleq        x265_cpu_disable_armv7_counter
+    bleq PFX(cpu_disable_armv7_counter)
 
     lsr         r0, r3, #5
     cmp         r0, #10
diff -ruN A/source/common/arm/dct-a.S B/source/common/arm/dct-a.S
--- A/source/common/arm/dct-a.S	2026-11-25 22:33:26.875583709 -0600
+++ B/source/common/arm/dct-a.S	2026-11-25 17:21:40.000000000 -0600
@@ -37,7 +37,7 @@
 //        dst[3 * line] = ((36 * O[0] - 83 * O[1] + add) >> shift);
 
 /* void dct4_c(const int16_t* src, int16_t* dst, intptr_t srcStride) */
-function x265_dct_4x4_neon
+function PFX(dct_4x4_neon)
     mov             r2, r2, lsl #1
     vld1.16         {d0}, [r0, :64], r2                     // d0  = [03 02 01 00]
     vld1.16         {d1}, [r0, :64], r2                     // d1  = [13 12 11 10]
@@ -163,7 +163,7 @@
 
 // TODO: in the DCT-2D stage, I spending 4x8=32 LD/ST operators because I haven't temporary buffer
 /* void dct8_c(const int16_t* src, int16_t* dst, intptr_t srcStride) */
-function x265_dct_8x8_neon
+function PFX(dct_8x8_neon)
     vpush {q4-q7}
 
     mov r2, r2, lsl #1
@@ -404,7 +404,7 @@
     .word 25,  9        // d3
 
 /* void dct16_c(const int16_t* src, int16_t* dst, intptr_t srcStride) */
-function x265_dct_16x16_neon
+function PFX(dct_16x16_neon)
     push {lr}
 
     // fill 3 of pipeline stall cycles (dependency link on SP)
diff -ruN A/source/common/arm/ipfilter8.h B/source/common/arm/ipfilter8.h
--- A/source/common/arm/ipfilter8.h	2026-11-25 22:33:26.875729485 -0600
+++ B/source/common/arm/ipfilter8.h	2026-11-25 18:31:27.000000000 -0600
@@ -25,318 +25,318 @@
 #ifndef X265_IPFILTER8_ARM_H
 #define X265_IPFILTER8_ARM_H
 
-void x265_filterPixelToShort_4x4_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_4x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_4x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_8x4_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_8x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_8x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_8x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_12x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_16x4_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_16x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_16x12_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_16x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_16x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_16x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_24x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_32x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_32x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_32x24_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_32x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_32x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_48x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_64x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_64x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_64x48_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-void x265_filterPixelToShort_64x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
-
-void x265_interp_8tap_vert_pp_4x4_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_4x8_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_4x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_8x4_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_8x8_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_8x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_8x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_16x4_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_16x8_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_16x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_16x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_16x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_16x12_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_32x8_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_32x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_32x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_32x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_32x24_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_64x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_64x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_64x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_64x48_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_24x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_48x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_pp_12x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-
-void x265_interp_8tap_vert_sp_4x4_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_4x8_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_4x16_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_8x4_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_8x8_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_8x16_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_8x32_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_16x4_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_16x8_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_16x16_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_16x32_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_16x64_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_16x12_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_32x8_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_32x16_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_32x32_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_32x64_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_32x24_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_64x16_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_64x32_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_64x64_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_64x48_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_24x32_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_48x64_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_sp_12x16_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-
-void x265_interp_8tap_vert_ps_4x4_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_4x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_4x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_8x4_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_8x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_8x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_8x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_16x4_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_16x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_16x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_16x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_16x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_16x12_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_32x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_32x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_32x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_32x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_32x24_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_64x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_64x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_64x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_64x48_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_24x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_48x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_8tap_vert_ps_12x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-
-void x265_interp_4tap_vert_pp_8x2_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_8x4_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_8x6_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_8x8_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_8x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_8x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_8x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_8x12_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_16x4_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_16x8_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_16x12_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_16x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_16x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_16x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_16x24_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_32x8_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_32x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_32x24_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_32x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_32x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_32x48_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_24x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_24x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_48x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_64x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_64x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_64x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_pp_64x48_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-
-void x265_interp_4tap_vert_ps_8x2_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_8x4_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_8x6_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_8x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_8x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_8x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_8x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_8x12_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_16x4_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_16x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_16x12_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_16x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_16x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_16x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_16x24_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_32x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_32x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_32x24_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_32x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_32x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_32x48_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_24x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_24x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_48x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_64x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_64x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_64x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_ps_64x48_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
-
-void x265_interp_4tap_vert_sp_8x2_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_8x4_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_8x6_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_8x8_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_8x16_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_8x32_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_8x64_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_8x12_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_16x4_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_16x8_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_16x12_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_16x16_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_16x32_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_16x64_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_16x24_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_32x8_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_32x16_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_32x24_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_32x32_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_32x64_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_32x48_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_24x32_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_24x64_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_48x64_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_64x16_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_64x32_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_64x64_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_vert_sp_64x48_neon(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-
-void x265_interp_horiz_pp_4x4_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_4x8_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_4x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_8x4_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_8x8_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_8x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_8x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_12x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_16x4_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_16x8_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_16x12_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_16x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_16x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_16x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_24x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_32x8_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_32x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_32x24_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_32x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_32x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_48x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_64x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_64x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_64x48_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_horiz_pp_64x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-
-void x265_interp_horiz_ps_4x4_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_4x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_4x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_8x4_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_8x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_8x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_8x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_12x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_16x4_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_16x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_16x12_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_16x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_16x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_16x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_24x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_32x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_32x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_32x24_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_32x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_32x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_48x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_64x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_64x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_64x48_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_horiz_ps_64x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-
-void x265_interp_4tap_horiz_pp_4x2_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_4x4_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_4x8_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_4x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_4x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_8x2_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_8x4_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_8x6_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_8x8_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_8x12_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_8x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_8x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_8x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_12x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_12x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_16x4_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_16x8_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_16x12_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_16x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_16x24_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_16x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_16x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_24x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_24x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_32x8_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_32x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_32x24_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_32x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_32x48_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_32x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_48x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_64x16_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_64x32_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_64x48_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-void x265_interp_4tap_horiz_pp_64x64_neon(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
-
-void x265_interp_4tap_horiz_ps_4x2_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_4x4_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_4x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_4x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_4x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_8x2_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_8x4_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_8x6_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_8x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_8x12_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_8x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_8x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_8x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_12x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_12x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_16x4_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_16x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_16x12_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_16x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_16x24_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_16x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_16x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_24x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_24x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_32x8_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_32x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_32x24_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_32x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_32x48_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_32x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_48x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_64x16_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_64x32_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_64x48_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
-void x265_interp_4tap_horiz_ps_64x64_neon(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(filterPixelToShort_4x4_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_4x8_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_4x16_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_8x4_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_8x8_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_8x16_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_8x32_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_12x16_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_16x4_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_16x8_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_16x12_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_16x16_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_16x32_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_16x64_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_24x32_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_32x8_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_32x16_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_32x24_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_32x32_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_32x64_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_48x64_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_64x16_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_64x32_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_64x48_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+void PFX(filterPixelToShort_64x64_neon) (const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride);
+
+void PFX(interp_8tap_vert_pp_4x4_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_4x8_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_4x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_8x4_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_8x8_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_8x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_8x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_16x4_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_16x8_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_16x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_16x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_16x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_16x12_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_32x8_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_32x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_32x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_32x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_32x24_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_64x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_64x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_64x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_64x48_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_24x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_48x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_pp_12x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+
+void PFX(interp_8tap_vert_sp_4x4_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_4x8_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_4x16_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_8x4_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_8x8_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_8x16_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_8x32_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_16x4_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_16x8_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_16x16_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_16x32_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_16x64_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_16x12_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_32x8_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_32x16_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_32x32_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_32x64_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_32x24_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_64x16_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_64x32_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_64x64_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_64x48_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_24x32_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_48x64_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_sp_12x16_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+
+void PFX(interp_8tap_vert_ps_4x4_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_4x8_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_4x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_8x4_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_8x8_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_8x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_8x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_16x4_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_16x8_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_16x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_16x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_16x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_16x12_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_32x8_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_32x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_32x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_32x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_32x24_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_64x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_64x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_64x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_64x48_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_24x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_48x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_8tap_vert_ps_12x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+
+void PFX(interp_4tap_vert_pp_8x2_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_8x4_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_8x6_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_8x8_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_8x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_8x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_8x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_8x12_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_16x4_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_16x8_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_16x12_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_16x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_16x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_16x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_16x24_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_32x8_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_32x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_32x24_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_32x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_32x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_32x48_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_24x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_24x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_48x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_64x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_64x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_64x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_pp_64x48_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+
+void PFX(interp_4tap_vert_ps_8x2_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_8x4_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_8x6_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_8x8_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_8x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_8x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_8x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_8x12_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_16x4_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_16x8_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_16x12_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_16x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_16x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_16x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_16x24_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_32x8_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_32x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_32x24_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_32x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_32x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_32x48_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_24x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_24x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_48x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_64x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_64x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_64x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_ps_64x48_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx);
+
+void PFX(interp_4tap_vert_sp_8x2_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_8x4_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_8x6_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_8x8_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_8x16_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_8x32_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_8x64_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_8x12_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_16x4_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_16x8_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_16x12_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_16x16_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_16x32_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_16x64_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_16x24_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_32x8_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_32x16_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_32x24_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_32x32_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_32x64_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_32x48_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_24x32_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_24x64_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_48x64_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_64x16_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_64x32_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_64x64_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_vert_sp_64x48_neon)(const int16_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+
+void PFX(interp_horiz_pp_4x4_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_4x8_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_4x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_8x4_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_8x8_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_8x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_8x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_12x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_16x4_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_16x8_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_16x12_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_16x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_16x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_16x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_24x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_32x8_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_32x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_32x24_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_32x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_32x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_48x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_64x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_64x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_64x48_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_horiz_pp_64x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+
+void PFX(interp_horiz_ps_4x4_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_4x8_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_4x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_8x4_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_8x8_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_8x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_8x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_12x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_16x4_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_16x8_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_16x12_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_16x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_16x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_16x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_24x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_32x8_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_32x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_32x24_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_32x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_32x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_48x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_64x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_64x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_64x48_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_horiz_ps_64x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+
+void PFX(interp_4tap_horiz_pp_4x2_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_4x4_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_4x8_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_4x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_4x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_8x2_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_8x4_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_8x6_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_8x8_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_8x12_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_8x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_8x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_8x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_12x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_12x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_16x4_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_16x8_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_16x12_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_16x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_16x24_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_16x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_16x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_24x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_24x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_32x8_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_32x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_32x24_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_32x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_32x48_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_32x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_48x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_64x16_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_64x32_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_64x48_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+void PFX(interp_4tap_horiz_pp_64x64_neon)(const pixel* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int coeffIdx);
+
+void PFX(interp_4tap_horiz_ps_4x2_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_4x4_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_4x8_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_4x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_4x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_8x2_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_8x4_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_8x6_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_8x8_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_8x12_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_8x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_8x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_8x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_12x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_12x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_16x4_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_16x8_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_16x12_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_16x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_16x24_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_16x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_16x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_24x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_24x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_32x8_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_32x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_32x24_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_32x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_32x48_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_32x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_48x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_64x16_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_64x32_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_64x48_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
+void PFX(interp_4tap_horiz_ps_64x64_neon)(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride, int coeffIdx, int isRowExt);
 #endif // ifndef X265_IPFILTER8_ARM_H
diff -ruN A/source/common/arm/ipfilter8.S B/source/common/arm/ipfilter8.S
--- A/source/common/arm/ipfilter8.S	2026-11-25 22:33:26.875665211 -0600
+++ B/source/common/arm/ipfilter8.S	2026-11-25 17:21:40.000000000 -0600
@@ -47,7 +47,7 @@
 .text
 
 // filterPixelToShort(const pixel* src, intptr_t srcStride, int16_t* dst, intptr_t dstStride)
-function x265_filterPixelToShort_4x4_neon
+function PFX(filterPixelToShort_4x4_neon)
     vld1.u32    {d0[]}, [r0], r1
     vld1.u32    {d0[1]}, [r0], r1
     vld1.u32    {d1[]}, [r0], r1
@@ -70,7 +70,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_4x8_neon
+function PFX(filterPixelToShort_4x8_neon)
     add         r3, r3
     vmov.u16    q8, #64
     vmov.u16    q9, #8192
@@ -90,7 +90,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_4x16_neon
+function PFX(filterPixelToShort_4x16_neon)
     add         r3, r3
     vmov.u16    q8, #64
     vmov.u16    q9, #8192
@@ -110,7 +110,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_8x4_neon
+function PFX(filterPixelToShort_8x4_neon)
     add         r3, r3
     vmov.u16    q8, #64
     vmov.u16    q9, #8192
@@ -130,7 +130,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_8x8_neon
+function PFX(filterPixelToShort_8x8_neon)
     add         r3, r3
     vmov.u16    q8, #64
     vmov.u16    q9, #8192
@@ -150,7 +150,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_8x16_neon
+function PFX(filterPixelToShort_8x16_neon)
     add         r3, r3
     vmov.u16    q8, #64
     vmov.u16    q9, #8192
@@ -170,7 +170,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_8x32_neon
+function PFX(filterPixelToShort_8x32_neon)
     add         r3, r3
     vmov.u16    q8, #64
     vmov.u16    q9, #8192
@@ -190,7 +190,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_12x16_neon
+function PFX(filterPixelToShort_12x16_neon)
     add         r3, r3
     vmov.u16    q8, #64
     vmov.u16    q9, #8192
@@ -208,7 +208,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_16x4_neon
+function PFX(filterPixelToShort_16x4_neon)
     add         r3, r3
     vmov.u16    q8, #64
     vmov.u16    q9, #8192
@@ -226,7 +226,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_16x8_neon
+function PFX(filterPixelToShort_16x8_neon)
     add         r3, r3
     vmov.u16    q8, #64
     vmov.u16    q9, #8192
@@ -244,7 +244,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_16x12_neon
+function PFX(filterPixelToShort_16x12_neon)
     add         r3, r3
     vmov.u16    q8, #64
     vmov.u16    q9, #8192
@@ -262,7 +262,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_16x16_neon
+function PFX(filterPixelToShort_16x16_neon)
     add         r3, r3
     vmov.u16    q8, #64
     vmov.u16    q9, #8192
@@ -280,7 +280,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_16x32_neon
+function PFX(filterPixelToShort_16x32_neon)
     add         r3, r3
     vmov.u16    q8, #64
     vmov.u16    q9, #8192
@@ -298,7 +298,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_16x64_neon
+function PFX(filterPixelToShort_16x64_neon)
     add         r3, r3
     vmov.u16    q8, #64
     vmov.u16    q9, #8192
@@ -316,7 +316,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_24x32_neon
+function PFX(filterPixelToShort_24x32_neon)
     add         r3, r3
     sub         r3, #32
     vmov.u16    q0, #64
@@ -339,7 +339,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_32x8_neon
+function PFX(filterPixelToShort_32x8_neon)
     add         r3, r3
     sub         r3, #32
     vmov.u16    q0, #64
@@ -365,7 +365,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_32x16_neon
+function PFX(filterPixelToShort_32x16_neon)
     add         r3, r3
     sub         r3, #32
     vmov.u16    q0, #64
@@ -395,7 +395,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_32x24_neon
+function PFX(filterPixelToShort_32x24_neon)
     add         r3, r3
     sub         r3, #32
     vmov.u16    q0, #64
@@ -425,7 +425,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_32x32_neon
+function PFX(filterPixelToShort_32x32_neon)
     add         r3, r3
     sub         r3, #32
     vmov.u16    q0, #64
@@ -455,7 +455,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_32x64_neon
+function PFX(filterPixelToShort_32x64_neon)
     add         r3, r3
     sub         r3, #32
     vmov.u16    q0, #64
@@ -485,7 +485,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_64x16_neon
+function PFX(filterPixelToShort_64x16_neon)
     add         r3, r3
     sub         r1, #32
     sub         r3, #96
@@ -532,7 +532,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_64x32_neon
+function PFX(filterPixelToShort_64x32_neon)
     add         r3, r3
     sub         r1, #32
     sub         r3, #96
@@ -579,7 +579,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_64x48_neon
+function PFX(filterPixelToShort_64x48_neon)
     add         r3, r3
     sub         r1, #32
     sub         r3, #96
@@ -626,7 +626,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_64x64_neon
+function PFX(filterPixelToShort_64x64_neon)
     add         r3, r3
     sub         r1, #32
     sub         r3, #96
@@ -673,7 +673,7 @@
     bx          lr
 endfunc
 
-function x265_filterPixelToShort_48x64_neon
+function PFX(filterPixelToShort_48x64_neon)
     add         r3, r3
     sub         r1, #32
     sub         r3, #64
@@ -723,7 +723,7 @@
 .hword   0, 1,  -5, 17, 58, -10, 4, -1
 
 .macro LUMA_VPP_4xN h
-function x265_interp_8tap_vert_pp_4x\h\()_neon
+function PFX(interp_8tap_vert_pp_4x)\h\()_neon
     ldr         r12, [sp]
     push        {lr}
     adr         lr, g_luma_s16
@@ -998,7 +998,7 @@
 .endm 
 
 .macro LUMA_VPP  w h
-function x265_interp_8tap_vert_pp_\w\()x\h\()_neon
+function PFX(interp_8tap_vert_pp_)\w\()x\h\()_neon
 
     push            {r4, r5, r6, r7, r8}
     ldr             r5, [sp, #4 * 5]
@@ -1055,7 +1055,7 @@
 LUMA_VPP 24 32
 LUMA_VPP 48 64
 
-function x265_interp_8tap_vert_pp_12x16_neon
+function PFX(interp_8tap_vert_pp_12x16_neon)
     push            {r4, r5, r6, r7}
     ldr             r5, [sp, #4 * 4]
     mov             r4, r1, lsl #2
@@ -1180,7 +1180,7 @@
 endfunc
 //**************luma_vsp************
 .macro LUMA_VSP_4xN h
-function x265_interp_8tap_vert_sp_4x\h\()_neon
+function PFX(interp_8tap_vert_sp_4x)\h\()_neon
     push            {r4, r5, r6}
     ldr             r4, [sp, #4 * 3]
     mov             r5, r4, lsl #6
@@ -1429,7 +1429,7 @@
 .endm 
 
 .macro LUMA_VSP  w h
-function x265_interp_8tap_vert_sp_\w\()x\h\()_neon
+function PFX(interp_8tap_vert_sp_)\w\()x\h\()_neon
 
     push            {r4, r5, r6, r7, r8}
     ldr             r5, [sp, #4 * 5]
@@ -1488,7 +1488,7 @@
 LUMA_VSP 24 32
 LUMA_VSP 48 64
 
-function x265_interp_8tap_vert_sp_12x16_neon
+function PFX(interp_8tap_vert_sp_12x16_neon)
     push            {r4, r5, r6, r7}
     ldr             r5, [sp, #4 * 4]
     lsl             r1, #1
@@ -1619,7 +1619,7 @@
 endfunc
 //**************luma_vps*****************
 .macro LUMA_VPS_4xN h
-function x265_interp_8tap_vert_ps_4x\h\()_neon
+function PFX(interp_8tap_vert_ps_4x)\h\()_neon
     push           {r4, r5, r6}
     ldr             r4, [sp, #4 * 3]
     lsl             r3, #1
@@ -1769,7 +1769,7 @@
 .endm 
 
 .macro LUMA_VPS  w h
-function x265_interp_8tap_vert_ps_\w\()x\h\()_neon
+function PFX(interp_8tap_vert_ps_)\w\()x\h\()_neon
 
     push            {r4, r5, r6, r7, r8}
     ldr             r5, [sp, #4 * 5]
@@ -1827,7 +1827,7 @@
 LUMA_VPS 24 32
 LUMA_VPS 48 64
 
-function x265_interp_8tap_vert_ps_12x16_neon
+function PFX(interp_8tap_vert_ps_12x16_neon)
     push            {r4, r5, r6, r7}
     lsl             r3, #1
     ldr             r5, [sp, #4 * 4]
@@ -2131,7 +2131,7 @@
 .endm 
 
 .macro CHROMA_VPP  w h
-function x265_interp_4tap_vert_pp_\w\()x\h\()_neon
+function PFX(interp_4tap_vert_pp_)\w\()x\h\()_neon
 
     push            {r4, r5, r6, r7, r8}
     ldr             r5, [sp, #4 * 5]
@@ -2266,7 +2266,7 @@
 .endm 
 
 .macro CHROMA_VPS  w h
-function x265_interp_4tap_vert_ps_\w\()x\h\()_neon
+function PFX(interp_4tap_vert_ps_)\w\()x\h\()_neon
 
     push            {r4, r5, r6, r7, r8}
     ldr             r5, [sp, #4 * 5]
@@ -2402,7 +2402,7 @@
 .endm 
 
 .macro CHROMA_VSP  w h
-function x265_interp_4tap_vert_sp_\w\()x\h\()_neon
+function PFX(interp_4tap_vert_sp_)\w\()x\h\()_neon
 
     push            {r4, r5, r6, r7, r8}
     ldr             r5, [sp, #4 * 5]
@@ -2591,7 +2591,7 @@
 .endm
 
 .macro LUMA_HPP w h
-function x265_interp_horiz_pp_\w\()x\h\()_neon
+function PFX(interp_horiz_pp_)\w\()x\h\()_neon
     push            {r4, r5, r6, r7, r8}
     ldr             r4, [sp, #20]
     cmp             r4, #0
@@ -2815,7 +2815,7 @@
 .endm
 
 .macro LUMA_HPS w h
-function x265_interp_horiz_ps_\w\()x\h\()_neon
+function PFX(interp_horiz_ps_)\w\()x\h\()_neon
     push            {r4, r5, r6, r7, r8, r9, r10}
     ldr             r4, [sp, #28]
     ldr             r9, [sp, #32]
@@ -2991,7 +2991,7 @@
 .endm
 
 .macro CHROMA_HPP  w h
-function x265_interp_4tap_horiz_pp_\w\()x\h\()_neon
+function PFX(interp_4tap_horiz_pp_)\w\()x\h\()_neon
 
     push            {r4, r5, r6, r7, r8}
     ldr             r4, [sp, #4 * 5]
@@ -3248,7 +3248,7 @@
 .endm
 
 .macro CHROMA_HPS w h
-function x265_interp_4tap_horiz_ps_\w\()x\h\()_neon
+function PFX(interp_4tap_horiz_ps_)\w\()x\h\()_neon
     push            {r4, r5, r6, r7, r8, r9, r10}
     ldr             r4, [sp, #28]
     ldr             r9, [sp, #32]
diff -ruN A/source/common/arm/mc-a.S B/source/common/arm/mc-a.S
--- A/source/common/arm/mc-a.S	2026-11-25 22:33:26.875793438 -0600
+++ B/source/common/arm/mc-a.S	2026-11-25 17:21:40.000000000 -0600
@@ -36,7 +36,7 @@
  * r1   - dstStride
  * r2   - src
  * r3   - srcStride */
-function x265_blockcopy_pp_16x16_neon
+function PFX(blockcopy_pp_16x16_neon)
 .rept 16
     vld1.8          {q0}, [r2]
     vst1.8          {q0}, [r0]
@@ -47,7 +47,7 @@
 endfunc
 
 .macro blockcopy_pp_4xN_neon h
-function x265_blockcopy_pp_4x\h\()_neon
+function PFX(blockcopy_pp_4x)\h\()_neon
 .rept \h
     ldr             r12, [r2], r3
     str             r12, [r0], r1
@@ -63,7 +63,7 @@
 blockcopy_pp_4xN_neon 32
 
 .macro blockcopy_pp_16xN_neon h
-function x265_blockcopy_pp_16x\h\()_neon
+function PFX(blockcopy_pp_16x)\h\()_neon
 .rept \h    
     vld1.8          {q0}, [r2], r3
     vst1.8          {q0}, [r0], r1
@@ -78,7 +78,7 @@
 blockcopy_pp_16xN_neon 24
 
 .macro blockcopy_pp_16xN1_neon h i
-function x265_blockcopy_pp_16x\h\()_neon
+function PFX(blockcopy_pp_16x)\h\()_neon
     mov             r12, #\i
 loop_16x\h\():
 .rept 8
@@ -95,7 +95,7 @@
 blockcopy_pp_16xN1_neon 64 8
 
 .macro blockcopy_pp_8xN_neon h
-function x265_blockcopy_pp_8x\h\()_neon
+function PFX(blockcopy_pp_8x)\h\()_neon
 .rept \h    
     vld1.8          {d0}, [r2], r3
     vst1.8          {d0}, [r0], r1
@@ -112,7 +112,7 @@
 blockcopy_pp_8xN_neon 6
 blockcopy_pp_8xN_neon 12
 
-function x265_blockcopy_pp_12x16_neon
+function PFX(blockcopy_pp_12x16_neon)
     sub             r3, #8
     sub             r1, #8
 .rept 16
@@ -124,7 +124,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_pp_24x32_neon
+function PFX(blockcopy_pp_24x32_neon)
     mov             r12, #4
 loop_24x32:
 .rept 8
@@ -136,7 +136,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_pp_32x8_neon
+function PFX(blockcopy_pp_32x8_neon)
 .rept 8
     vld1.8          {q0, q1}, [r2], r3
     vst1.8          {q0, q1}, [r0], r1
@@ -145,7 +145,7 @@
 endfunc
 
 .macro blockcopy_pp_32xN_neon h i
-function x265_blockcopy_pp_32x\h\()_neon
+function PFX(blockcopy_pp_32x)\h\()_neon
     mov             r12, #\i
 loop_32x\h\():
 .rept 8
@@ -164,7 +164,7 @@
 blockcopy_pp_32xN_neon 64 8
 blockcopy_pp_32xN_neon 48 6
 
-function x265_blockcopy_pp_48x64_neon
+function PFX(blockcopy_pp_48x64_neon)
     mov             r12, #8
     sub             r3, #32
     sub             r1, #32
@@ -181,7 +181,7 @@
 endfunc
 
 .macro blockcopy_pp_64xN_neon h i
-function x265_blockcopy_pp_64x\h\()_neon
+function PFX(blockcopy_pp_64x)\h\()_neon
     mov             r12, #\i
     sub             r3, #32
     sub             r1, #32
@@ -204,7 +204,7 @@
 blockcopy_pp_64xN_neon 64 16
 
 .macro blockcopy_pp_2xN_neon h
-function x265_blockcopy_pp_2x\h\()_neon
+function PFX(blockcopy_pp_2x)\h\()_neon
 .rept \h
     ldrh            r12, [r2], r3
     strh            r12, [r0], r1
@@ -218,7 +218,7 @@
 blockcopy_pp_2xN_neon 16
 
 .macro blockcopy_pp_6xN_neon h i
-function x265_blockcopy_pp_6x\h\()_neon
+function PFX(blockcopy_pp_6x)\h\()_neon
     sub             r1, #4
 .rept \i
     vld1.8          {d0}, [r2], r3
@@ -234,7 +234,7 @@
 blockcopy_pp_6xN_neon 8 4
 blockcopy_pp_6xN_neon 16 8
 
-function x265_blockcopy_pp_8x64_neon
+function PFX(blockcopy_pp_8x64_neon)
     mov             r12, #4
 loop_pp_8x64:
     subs            r12, #1
@@ -246,7 +246,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_pp_12x32_neon
+function PFX(blockcopy_pp_12x32_neon)
     push            {r4}
     sub             r3, #8
     sub             r1, #8
@@ -264,7 +264,7 @@
     bx              lr
 endfunc
 
-function x265_blockcopy_pp_24x64_neon
+function PFX(blockcopy_pp_24x64_neon)
     mov             r12, #4
 loop_24x64:
 .rept 16
@@ -278,7 +278,7 @@
 
 // void pixelavg_pp(pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int)
 .macro pixel_avg_pp_4xN_neon h
-function x265_pixel_avg_pp_4x\h\()_neon
+function PFX(pixel_avg_pp_4x)\h\()_neon
     push            {r4}
     ldr             r4, [sp, #4]
     ldr             r12, [sp, #8]
@@ -298,7 +298,7 @@
 pixel_avg_pp_4xN_neon 16
 
 .macro pixel_avg_pp_8xN_neon h
-function x265_pixel_avg_pp_8x\h\()_neon
+function PFX(pixel_avg_pp_8x)\h\()_neon
     push            {r4}
     ldr             r4, [sp, #4]
     ldr             r12, [sp, #8]
@@ -318,7 +318,7 @@
 pixel_avg_pp_8xN_neon 16
 pixel_avg_pp_8xN_neon 32
 
-function x265_pixel_avg_pp_12x16_neon
+function PFX(pixel_avg_pp_12x16_neon)
     push            {r4, r6}
     mov             r6, #8
     ldr             r4, [sp, #8]
@@ -341,7 +341,7 @@
 endfunc
 
 .macro pixel_avg_pp_16xN_neon h
-function x265_pixel_avg_pp_16x\h\()_neon
+function PFX(pixel_avg_pp_16x)\h\()_neon
     push            {r4}
     ldr             r4, [sp, #4]
     ldr             r12, [sp, #8]
@@ -362,7 +362,7 @@
 pixel_avg_pp_16xN_neon 16
 pixel_avg_pp_16xN_neon 32
 
-function x265_pixel_avg_pp_16x64_neon
+function PFX(pixel_avg_pp_16x64_neon)
     push            {r4, r6}
     ldr             r4, [sp, #8]
     ldr             r12, [sp, #12]
@@ -380,7 +380,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_avg_pp_24x32_neon
+function PFX(pixel_avg_pp_24x32_neon)
     push            {r4, r6}
     ldr             r4, [sp, #8]
     ldr             r12, [sp, #12]
@@ -401,7 +401,7 @@
 endfunc
 
 .macro pixel_avg_pp_32xN_neon h
-function x265_pixel_avg_pp_32x\h\()_neon
+function PFX(pixel_avg_pp_32x)\h\()_neon
     push            {r4}
     ldr             r4, [sp, #4]
     ldr             r12, [sp, #8]
@@ -422,7 +422,7 @@
 pixel_avg_pp_32xN_neon 24
 
 .macro pixel_avg_pp_32xN1_neon h i
-function x265_pixel_avg_pp_32x\h\()_neon
+function PFX(pixel_avg_pp_32x)\h\()_neon
     push            {r4, r6}
     ldr             r4, [sp, #8]
     ldr             r12, [sp, #12]
@@ -445,7 +445,7 @@
 pixel_avg_pp_32xN1_neon 32 4 
 pixel_avg_pp_32xN1_neon 64 8
 
-function x265_pixel_avg_pp_48x64_neon
+function PFX(pixel_avg_pp_48x64_neon)
     push            {r4, r6, r7}
     ldr             r4, [sp, #12]
     ldr             r12, [sp, #16]
@@ -473,7 +473,7 @@
 endfunc
 
 .macro pixel_avg_pp_64xN_neon h i
-function x265_pixel_avg_pp_64x\h\()_neon
+function PFX(pixel_avg_pp_64x)\h\()_neon
     push            {r4, r6, r7}
     ldr             r4, [sp, #12]
     ldr             r12, [sp, #16]
@@ -508,7 +508,7 @@
 pixel_avg_pp_64xN_neon 64 16
 
 // void x265_cpy2Dto1D_shr_4x4_neon(int16_t* dst, const int16_t* src, intptr_t srcStride, int shift)
-function x265_cpy2Dto1D_shr_4x4_neon
+function PFX(cpy2Dto1D_shr_4x4_neon)
     add             r2, r2
     vdup.16         q0, r3
     vceq.s16        q1, q1
@@ -527,7 +527,7 @@
     bx              lr
 endfunc
 
-function x265_cpy2Dto1D_shr_8x8_neon
+function PFX(cpy2Dto1D_shr_8x8_neon)
     add             r2, r2
     vdup.16         q0, r3
     vceq.s16        q1, q1
@@ -546,7 +546,7 @@
     bx              lr
 endfunc
 
-function x265_cpy2Dto1D_shr_16x16_neon
+function PFX(cpy2Dto1D_shr_16x16_neon)
     add             r2, r2
     vdup.16         q0, r3
     vceq.s16        q1, q1
@@ -568,7 +568,7 @@
     bx              lr
 endfunc
 
-function x265_cpy2Dto1D_shr_32x32_neon
+function PFX(cpy2Dto1D_shr_32x32_neon)
     add             r2, r2
     sub             r2, #32
     vdup.16         q0, r3
@@ -599,7 +599,7 @@
 
 // void addAvg(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride)
 .macro addAvg_8xN h i
-function x265_addAvg_8x\h\()_neon
+function PFX(addAvg_8x)\h\()_neon
     push            {r4, r5, r6}
     ldr             r4, [sp, #12]
     ldr             r5, [sp, #16]
@@ -647,7 +647,7 @@
 addAvg_8xN 12 6
 addAvg_8xN 64 32
 
-function x265_addAvg_4x4_neon
+function PFX(addAvg_4x4_neon)
     push            {r4, r5, r6}
     ldr             r4, [sp, #12]
     ldr             r5, [sp, #16]
@@ -677,7 +677,7 @@
 endfunc
 
 .macro addAvg_4xN h i
-function x265_addAvg_4x\h\()_neon
+function PFX(addAvg_4x)\h\()_neon
     push            {r4, r5, r6}
     ldr             r4, [sp, #12]
     ldr             r5, [sp, #16]
@@ -715,7 +715,7 @@
 addAvg_4xN 32 16
 
 .macro addAvg_6xN h i
-function x265_addAvg_6x\h\()_neon
+function PFX(addAvg_6x)\h\()_neon
     push            {r4, r5, r6}
     ldr             r4, [sp, #12]
     ldr             r5, [sp, #16]
@@ -760,7 +760,7 @@
 addAvg_6xN 8 4
 addAvg_6xN 16 8
 
-function x265_addAvg_12x16_neon
+function PFX(addAvg_12x16_neon)
     push            {r4, r5, r6}
     ldr             r4, [sp, #12]
     ldr             r5, [sp, #16]
@@ -796,7 +796,7 @@
     bx              lr
 endfunc
 
-function x265_addAvg_12x32_neon
+function PFX(addAvg_12x32_neon)
     push            {r4, r5, r6}
     ldr             r4, [sp, #12]
     ldr             r5, [sp, #16]
@@ -833,7 +833,7 @@
 endfunc
 
 .macro addAvg_16xN h
-function x265_addAvg_16x\h\()_neon
+function PFX(addAvg_16x)\h\()_neon
     push            {r4, r5, r6}
     ldr             r4, [sp, #12]
     ldr             r5, [sp, #16]
@@ -877,7 +877,7 @@
 addAvg_16xN 64
 addAvg_16xN 24
 
-function x265_addAvg_24x32_neon
+function PFX(addAvg_24x32_neon)
     push            {r4, r5, r6}
     ldr             r4, [sp, #12]
     ldr             r5, [sp, #16]
@@ -922,7 +922,7 @@
     bx              lr
 endfunc
 
-function x265_addAvg_24x64_neon
+function PFX(addAvg_24x64_neon)
     push            {r4, r5, r6}
     ldr             r4, [sp, #12]
     ldr             r5, [sp, #16]
@@ -1008,7 +1008,7 @@
 .endm
 
 .macro addAvg_32xN h
-function x265_addAvg_32x\h\()_neon
+function PFX(addAvg_32x)\h\()_neon
     push            {r4, r5, r6}
     ldr             r4, [sp, #12]
     ldr             r5, [sp, #16]
@@ -1031,7 +1031,7 @@
 addAvg_32xN 64
 addAvg_32xN 48
 
-function x265_addAvg_48x64_neon
+function PFX(addAvg_48x64_neon)
     push            {r4, r5, r6, r7, r8}
     ldr             r4, [sp, #20]
     ldr             r5, [sp, #24]
@@ -1078,7 +1078,7 @@
     bx              lr
 endfunc
 
-function x265_addAvg_64x16_neon
+function PFX(addAvg_64x16_neon)
     push            {r4, r5, r6, r7, r8}
     ldr             r4, [sp, #20]
     ldr             r5, [sp, #24]
@@ -1101,7 +1101,7 @@
     bx              lr
 endfunc
 
-function x265_addAvg_64x32_neon
+function PFX(addAvg_64x32_neon)
     push            {r4, r5, r6, r7, r8}
     ldr             r4, [sp, #20]
     ldr             r5, [sp, #24]
@@ -1124,7 +1124,7 @@
     bx              lr
 endfunc
 
-function x265_addAvg_64x48_neon
+function PFX(addAvg_64x48_neon)
     push            {r4, r5, r6, r7, r8}
     ldr             r4, [sp, #20]
     ldr             r5, [sp, #24]
@@ -1148,7 +1148,7 @@
     bx              lr
 endfunc
 
-function x265_addAvg_64x64_neon
+function PFX(addAvg_64x64_neon)
     push            {r4, r5, r6, r7, r8}
     ldr             r4, [sp, #20]
     ldr             r5, [sp, #24]
diff -ruN A/source/common/arm/pixel.h B/source/common/arm/pixel.h
--- A/source/common/arm/pixel.h	2026-11-25 22:33:26.875938082 -0600
+++ B/source/common/arm/pixel.h	2026-11-25 18:31:27.000000000 -0600
@@ -30,186 +30,186 @@
 #ifndef X265_I386_PIXEL_ARM_H
 #define X265_I386_PIXEL_ARM_H
 
-int x265_pixel_sad_4x4_armv6(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_4x8_armv6(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_4x16_armv6(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_8x4_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_8x8_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_8x16_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_8x32_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_16x4_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_16x8_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_16x16_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_16x12_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_16x32_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_16x64_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_32x8_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_32x16_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_32x32_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_32x64_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_32x24_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_64x16_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_64x32_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_64x64_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_64x48_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_12x16_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_24x32_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-int x265_pixel_sad_48x64_neon(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
-
-void x265_pixel_avg_pp_4x4_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_4x8_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_4x16_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_8x4_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_8x8_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_8x16_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_8x32_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_12x16_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_16x4_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_16x8_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_16x12_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_16x16_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_16x32_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_16x64_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_24x32_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_32x8_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_32x16_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_32x24_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_32x32_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_32x64_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_48x64_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_64x16_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_64x32_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_64x48_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-void x265_pixel_avg_pp_64x64_neon (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
-
-void x265_sad_x3_4x4_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_4x8_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_4x16_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_8x4_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_8x8_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_8x16_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_8x32_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_12x16_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_16x4_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_16x8_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_16x12_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_16x16_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_16x32_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_16x64_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_24x32_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_32x8_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_32x16_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_32x24_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_32x32_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_32x64_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_48x64_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_64x16_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_64x32_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_64x48_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-void x265_sad_x3_64x64_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
-
-void x265_sad_x4_4x4_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_4x8_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_4x16_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_8x4_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_8x8_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_8x16_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_8x32_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_12x16_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_16x4_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_16x8_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_16x12_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_16x16_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_16x32_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_16x64_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_24x32_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_32x8_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_32x16_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_32x24_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_32x32_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_32x64_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_48x64_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_64x16_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_64x32_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_64x48_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-void x265_sad_x4_64x64_neon(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
-
-sse_t x265_pixel_sse_pp_4x4_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-sse_t x265_pixel_sse_pp_8x8_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-sse_t x265_pixel_sse_pp_16x16_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-sse_t x265_pixel_sse_pp_32x32_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-sse_t x265_pixel_sse_pp_64x64_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-
-sse_t x265_pixel_sse_ss_4x4_neon(const int16_t* pix1, intptr_t stride_pix1, const int16_t* pix2, intptr_t stride_pix2);
-sse_t x265_pixel_sse_ss_8x8_neon(const int16_t* pix1, intptr_t stride_pix1, const int16_t* pix2, intptr_t stride_pix2);
-sse_t x265_pixel_sse_ss_16x16_neon(const int16_t* pix1, intptr_t stride_pix1, const int16_t* pix2, intptr_t stride_pix2);
-sse_t x265_pixel_sse_ss_32x32_neon(const int16_t* pix1, intptr_t stride_pix1, const int16_t* pix2, intptr_t stride_pix2);
-sse_t x265_pixel_sse_ss_64x64_neon(const int16_t* pix1, intptr_t stride_pix1, const int16_t* pix2, intptr_t stride_pix2);
-
-sse_t x265_pixel_ssd_s_4x4_neon(const int16_t* a, intptr_t dstride);
-sse_t x265_pixel_ssd_s_8x8_neon(const int16_t* a, intptr_t dstride);
-sse_t x265_pixel_ssd_s_16x16_neon(const int16_t* a, intptr_t dstride);
-sse_t x265_pixel_ssd_s_32x32_neon(const int16_t* a, intptr_t dstride);
-sse_t x265_pixel_ssd_s_64x64_neon(const int16_t* a, intptr_t dstride);
-
-void x265_pixel_sub_ps_4x4_neon(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_sub_ps_8x8_neon(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_sub_ps_16x16_neon(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_sub_ps_32x32_neon(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_sub_ps_64x64_neon(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_sub_ps_4x8_neon(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_sub_ps_8x16_neon(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_sub_ps_16x32_neon(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_sub_ps_32x64_neon(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
-
-void x265_pixel_add_ps_4x4_neon(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_add_ps_8x8_neon(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_add_ps_16x16_neon(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_add_ps_32x32_neon(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_add_ps_64x64_neon(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_add_ps_4x8_neon(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_add_ps_8x16_neon(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_add_ps_16x32_neon(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
-void x265_pixel_add_ps_32x64_neon(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
-
-void x265_pixel_planecopy_cp_neon(const uint8_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int width, int height, int shift);
-
-void x265_addAvg_4x4_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_4x8_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_4x16_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_8x4_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_8x8_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_8x16_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_8x32_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_12x16_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_16x4_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_16x8_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_16x12_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_16x16_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_16x32_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_16x64_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_24x32_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_32x8_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_32x16_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_32x24_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_32x32_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_32x64_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_48x64_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_64x16_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_64x32_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_64x48_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_64x64_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-
-void x265_addAvg_4x2_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_4x32_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_6x8_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_6x16_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_8x2_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_8x6_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_8x12_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_8x64_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_12x32_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_16x24_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_24x64_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
-void x265_addAvg_32x48_neon(const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+int PFX(pixel_sad_4x4_armv6)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_4x8_armv6)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_4x16_armv6)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_8x4_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_8x8_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_8x16_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_8x32_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_16x4_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_16x8_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_16x16_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_16x12_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_16x32_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_16x64_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_32x8_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_32x16_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_32x32_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_32x64_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_32x24_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_64x16_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_64x32_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_64x64_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_64x48_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_12x16_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_24x32_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+int PFX(pixel_sad_48x64_neon)(const pixel* dst, intptr_t dstStride, const pixel* src, intptr_t srcStride);
+
+void PFX(pixel_avg_pp_4x4_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_4x8_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_4x16_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_8x4_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_8x8_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_8x16_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_8x32_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_12x16_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_16x4_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_16x8_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_16x12_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_16x16_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_16x32_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_16x64_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_24x32_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_32x8_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_32x16_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_32x24_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_32x32_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_32x64_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_48x64_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_64x16_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_64x32_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_64x48_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+void PFX(pixel_avg_pp_64x64_neon) (pixel* dst, intptr_t dstride, const pixel* src0, intptr_t sstride0, const pixel* src1, intptr_t sstride1, int);
+
+void PFX(sad_x3_4x4_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_4x8_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_4x16_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_8x4_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_8x8_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_8x16_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_8x32_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_12x16_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_16x4_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_16x8_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_16x12_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_16x16_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_16x32_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_16x64_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_24x32_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_32x8_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_32x16_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_32x24_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_32x32_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_32x64_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_48x64_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_64x16_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_64x32_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_64x48_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+void PFX(sad_x3_64x64_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, intptr_t frefstride, int32_t* res);
+
+void PFX(sad_x4_4x4_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_4x8_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_4x16_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_8x4_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_8x8_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_8x16_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_8x32_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_12x16_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_16x4_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_16x8_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_16x12_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_16x16_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_16x32_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_16x64_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_24x32_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_32x8_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_32x16_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_32x24_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_32x32_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_32x64_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_48x64_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_64x16_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_64x32_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_64x48_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+void PFX(sad_x4_64x64_neon)(const pixel* fenc, const pixel* fref0, const pixel* fref1, const pixel* fref2, const pixel* fref3, intptr_t frefstride, int32_t* res);
+
+sse_t PFX(pixel_sse_pp_4x4_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+sse_t PFX(pixel_sse_pp_8x8_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+sse_t PFX(pixel_sse_pp_16x16_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+sse_t PFX(pixel_sse_pp_32x32_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+sse_t PFX(pixel_sse_pp_64x64_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+
+sse_t PFX(pixel_sse_ss_4x4_neon)(const int16_t* pix1, intptr_t stride_pix1, const int16_t* pix2, intptr_t stride_pix2);
+sse_t PFX(pixel_sse_ss_8x8_neon)(const int16_t* pix1, intptr_t stride_pix1, const int16_t* pix2, intptr_t stride_pix2);
+sse_t PFX(pixel_sse_ss_16x16_neon)(const int16_t* pix1, intptr_t stride_pix1, const int16_t* pix2, intptr_t stride_pix2);
+sse_t PFX(pixel_sse_ss_32x32_neon)(const int16_t* pix1, intptr_t stride_pix1, const int16_t* pix2, intptr_t stride_pix2);
+sse_t PFX(pixel_sse_ss_64x64_neon)(const int16_t* pix1, intptr_t stride_pix1, const int16_t* pix2, intptr_t stride_pix2);
+
+sse_t PFX(pixel_ssd_s_4x4_neon)(const int16_t* a, intptr_t dstride);
+sse_t PFX(pixel_ssd_s_8x8_neon)(const int16_t* a, intptr_t dstride);
+sse_t PFX(pixel_ssd_s_16x16_neon)(const int16_t* a, intptr_t dstride);
+sse_t PFX(pixel_ssd_s_32x32_neon)(const int16_t* a, intptr_t dstride);
+sse_t PFX(pixel_ssd_s_64x64_neon)(const int16_t* a, intptr_t dstride);
+
+void PFX(pixel_sub_ps_4x4_neon)(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_sub_ps_8x8_neon)(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_sub_ps_16x16_neon)(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_sub_ps_32x32_neon)(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_sub_ps_64x64_neon)(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_sub_ps_4x8_neon)(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_sub_ps_8x16_neon)(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_sub_ps_16x32_neon)(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_sub_ps_32x64_neon)(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1);
+
+void PFX(pixel_add_ps_4x4_neon)(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_add_ps_8x8_neon)(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_add_ps_16x16_neon)(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_add_ps_32x32_neon)(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_add_ps_64x64_neon)(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_add_ps_4x8_neon)(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_add_ps_8x16_neon)(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_add_ps_16x32_neon)(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
+void PFX(pixel_add_ps_32x64_neon)(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
+
+void PFX(pixel_planecopy_cp_neon)(const uint8_t* src, intptr_t srcStride, pixel* dst, intptr_t dstStride, int width, int height, int shift);
+
+void PFX(addAvg_4x4_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_4x8_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_4x16_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_8x4_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_8x8_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_8x16_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_8x32_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_12x16_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_16x4_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_16x8_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_16x12_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_16x16_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_16x32_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_16x64_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_24x32_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_32x8_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_32x16_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_32x24_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_32x32_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_32x64_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_48x64_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_64x16_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_64x32_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_64x48_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_64x64_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+
+void PFX(addAvg_4x2_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_4x32_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_6x8_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_6x16_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_8x2_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_8x6_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_8x12_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_8x64_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_12x32_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_16x24_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_24x64_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
+void PFX(addAvg_32x48_neon) (const int16_t* src0, const int16_t* src1, pixel* dst, intptr_t src0Stride, intptr_t src1Stride, intptr_t dstStride);
 #endif // ifndef X265_I386_PIXEL_ARM_H
diff -ruN A/source/common/arm/pixel-util.h B/source/common/arm/pixel-util.h
--- A/source/common/arm/pixel-util.h	2026-11-25 22:33:26.875912780 -0600
+++ B/source/common/arm/pixel-util.h	2026-11-25 18:31:27.000000000 -0600
@@ -25,67 +25,67 @@
 #ifndef X265_PIXEL_UTIL_ARM_H
 #define X265_PIXEL_UTIL_ARM_H
 
-uint64_t x265_pixel_var_8x8_neon(const pixel* pix, intptr_t stride);
-uint64_t x265_pixel_var_16x16_neon(const pixel* pix, intptr_t stride);
-uint64_t x265_pixel_var_32x32_neon(const pixel* pix, intptr_t stride);
-uint64_t x265_pixel_var_64x64_neon(const pixel* pix, intptr_t stride);
-
-void x265_getResidual4_neon(const pixel* fenc, const pixel* pred, int16_t* residual, intptr_t stride);
-void x265_getResidual8_neon(const pixel* fenc, const pixel* pred, int16_t* residual, intptr_t stride);
-void x265_getResidual16_neon(const pixel* fenc, const pixel* pred, int16_t* residual, intptr_t stride);
-void x265_getResidual32_neon(const pixel* fenc, const pixel* pred, int16_t* residual, intptr_t stride);
-
-void x265_scale1D_128to64_neon(pixel *dst, const pixel *src);
-void x265_scale2D_64to32_neon(pixel* dst, const pixel* src, intptr_t stride);
-
-int x265_pixel_satd_4x4_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_4x8_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_4x16_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_4x32_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_8x4_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_8x8_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_8x12_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_8x16_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_8x32_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_8x64_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_12x16_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_12x32_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_16x4_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_16x8_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_16x12_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_16x16_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_16x24_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_16x32_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_16x64_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_24x32_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_24x64_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_32x8_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_32x16_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_32x24_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_32x32_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_32x48_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_32x64_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_48x64_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_64x16_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_64x32_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_64x48_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-int x265_pixel_satd_64x64_neon(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
-
-int x265_pixel_sa8d_8x8_neon(const pixel* pix1, intptr_t i_pix1, const pixel* pix2, intptr_t i_pix2);
-int x265_pixel_sa8d_8x16_neon(const pixel* pix1, intptr_t i_pix1, const pixel* pix2, intptr_t i_pix2);
-int x265_pixel_sa8d_16x16_neon(const pixel* pix1, intptr_t i_pix1, const pixel* pix2, intptr_t i_pix2);
-int x265_pixel_sa8d_16x32_neon(const pixel* pix1, intptr_t i_pix1, const pixel* pix2, intptr_t i_pix2);
-int x265_pixel_sa8d_32x32_neon(const pixel* pix1, intptr_t i_pix1, const pixel* pix2, intptr_t i_pix2);
-int x265_pixel_sa8d_32x64_neon(const pixel* pix1, intptr_t i_pix1, const pixel* pix2, intptr_t i_pix2);
-int x265_pixel_sa8d_64x64_neon(const pixel* pix1, intptr_t i_pix1, const pixel* pix2, intptr_t i_pix2);
+uint64_t PFX(pixel_var_8x8_neon)(const pixel* pix, intptr_t stride);
+uint64_t PFX(pixel_var_16x16_neon)(const pixel* pix, intptr_t stride);
+uint64_t PFX(pixel_var_32x32_neon)(const pixel* pix, intptr_t stride);
+uint64_t PFX(pixel_var_64x64_neon)(const pixel* pix, intptr_t stride);
+
+void PFX(getResidual4_neon) (const pixel* fenc, const pixel* pred, int16_t* residual, intptr_t stride);
+void PFX(getResidual8_neon) (const pixel* fenc, const pixel* pred, int16_t* residual, intptr_t stride);
+void PFX(getResidual16_neon) (const pixel* fenc, const pixel* pred, int16_t* residual, intptr_t stride);
+void PFX(getResidual32_neon) (const pixel* fenc, const pixel* pred, int16_t* residual, intptr_t stride);
+
+void PFX(scale1D_128to64_neon) (pixel *dst, const pixel *src);
+void PFX(scale2D_64to32_neon) (pixel* dst, const pixel* src, intptr_t stride);
+
+int PFX(pixel_satd_4x4_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_4x8_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_4x16_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_4x32_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_8x4_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_8x8_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_8x12_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_8x16_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_8x32_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_8x64_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_12x16_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_12x32_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_16x4_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_16x8_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_16x12_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_16x16_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_16x24_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_16x32_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_16x64_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_24x32_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_24x64_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_32x8_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_32x16_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_32x24_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_32x32_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_32x48_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_32x64_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_48x64_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_64x16_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_64x32_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_64x48_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+int PFX(pixel_satd_64x64_neon)(const pixel* pix1, intptr_t stride_pix1, const pixel* pix2, intptr_t stride_pix2);
+
+int PFX(pixel_sa8d_8x8_neon)(const pixel* pix1, intptr_t i_pix1, const pixel* pix2, intptr_t i_pix2);
+int PFX(pixel_sa8d_8x16_neon)(const pixel* pix1, intptr_t i_pix1, const pixel* pix2, intptr_t i_pix2);
+int PFX(pixel_sa8d_16x16_neon)(const pixel* pix1, intptr_t i_pix1, const pixel* pix2, intptr_t i_pix2);
+int PFX(pixel_sa8d_16x32_neon)(const pixel* pix1, intptr_t i_pix1, const pixel* pix2, intptr_t i_pix2);
+int PFX(pixel_sa8d_32x32_neon)(const pixel* pix1, intptr_t i_pix1, const pixel* pix2, intptr_t i_pix2);
+int PFX(pixel_sa8d_32x64_neon)(const pixel* pix1, intptr_t i_pix1, const pixel* pix2, intptr_t i_pix2);
+int PFX(pixel_sa8d_64x64_neon)(const pixel* pix1, intptr_t i_pix1, const pixel* pix2, intptr_t i_pix2);
 
-uint32_t x265_quant_neon(const int16_t* coef, const int32_t* quantCoeff, int32_t* deltaU, int16_t* qCoef, int qBits, int add, int numCoeff);
-uint32_t x265_nquant_neon(const int16_t* coef, const int32_t* quantCoeff, int16_t* qCoef, int qBits, int add, int numCoeff);
+uint32_t PFX(quant_neon)(const int16_t* coef, const int32_t* quantCoeff, int32_t* deltaU, int16_t* qCoef, int qBits, int add, int numCoeff);
+uint32_t PFX(nquant_neon)(const int16_t* coef, const int32_t* quantCoeff, int16_t* qCoef, int qBits, int add, int numCoeff);
 
-void x265_dequant_scaling_neon(const int16_t* quantCoef, const int32_t* deQuantCoef, int16_t* coef, int num, int per, int shift);
-void x265_dequant_normal_neon(const int16_t* quantCoef, int16_t* coef, int num, int scale, int shift);
+void PFX(dequant_scaling_neon)(const int16_t* quantCoef, const int32_t* deQuantCoef, int16_t* coef, int num, int per, int shift);
+void PFX(dequant_normal_neon)(const int16_t* quantCoef, int16_t* coef, int num, int scale, int shift);
 
-void x265_ssim_4x4x2_core_neon(const pixel* pix1, intptr_t stride1, const pixel* pix2, intptr_t stride2, int sums[2][4]);
+void PFX(ssim_4x4x2_core_neon)(const pixel* pix1, intptr_t stride1, const pixel* pix2, intptr_t stride2, int sums[2][4]);
 
 int PFX(psyCost_4x4_neon)(const pixel* source, intptr_t sstride, const pixel* recon, intptr_t rstride);
 int PFX(psyCost_8x8_neon)(const pixel* source, intptr_t sstride, const pixel* recon, intptr_t rstride);
diff -ruN A/source/common/arm/pixel-util.S B/source/common/arm/pixel-util.S
--- A/source/common/arm/pixel-util.S	2026-11-25 22:33:26.875849612 -0600
+++ B/source/common/arm/pixel-util.S	2026-11-25 21:29:47.000000000 -0600
@@ -38,7 +38,7 @@
     \vpadal         \qsqr_sum, \qsqr_last
 .endm
 
-function x265_pixel_var_8x8_neon
+function PFX(pixel_var_8x8_neon)
     vld1.u8         {d16}, [r0], r1
     vmull.u8        q1, d16, d16
     vmovl.u8        q0, d16
@@ -74,7 +74,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_var_16x16_neon
+function PFX(pixel_var_16x16_neon)
     veor.u8         q0, q0
     veor.u8         q1, q1
     veor.u8         q2, q2
@@ -115,7 +115,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_var_32x32_neon
+function PFX(pixel_var_32x32_neon)
     veor.u8         q0, q0
     veor.u8         q1, q1
     veor.u8         q2, q2
@@ -164,7 +164,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_var_64x64_neon
+function PFX(pixel_var_64x64_neon)
     sub             r1, #32
     veor.u8         q0, q0
     veor.u8         q1, q1
@@ -249,7 +249,7 @@
  * r1   - pred
  * r2   - residual
  * r3   - Stride */
-function x265_getResidual4_neon
+function PFX(getResidual4_neon)
     lsl             r12, r3, #1
 .rept 2
     vld1.u8         {d0}, [r0], r3
@@ -264,7 +264,7 @@
     bx              lr
 endfunc
 
-function x265_getResidual8_neon
+function PFX(getResidual8_neon)
     lsl             r12, r3, #1
 .rept 4
     vld1.u8         {d0}, [r0], r3
@@ -279,7 +279,7 @@
     bx              lr
 endfunc
 
-function x265_getResidual16_neon
+function PFX(getResidual16_neon)
     lsl             r12, r3, #1
 .rept 8
     vld1.u8         {d0, d1}, [r0], r3
@@ -296,7 +296,7 @@
     bx              lr
 endfunc
 
-function x265_getResidual32_neon
+function PFX(getResidual32_neon)
     push            {r4}
     lsl             r12, r3, #1
     sub             r12, #32
@@ -319,7 +319,7 @@
 endfunc
 
 // void pixel_sub_ps_neon(int16_t* a, intptr_t dstride, const pixel* b0, const pixel* b1, intptr_t sstride0, intptr_t sstride1)
-function x265_pixel_sub_ps_4x4_neon
+function PFX(pixel_sub_ps_4x4_neon)
     push            {r4}
     lsl             r1, r1, #1
     ldr             r4, [sp, #4]
@@ -338,7 +338,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_sub_ps_8x8_neon
+function PFX(pixel_sub_ps_8x8_neon)
     push            {r4}
     lsl             r1, r1, #1
     ldr             r4, [sp, #4]
@@ -357,7 +357,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_sub_ps_16x16_neon
+function PFX(pixel_sub_ps_16x16_neon)
     push            {r4, r5}
     lsl             r1, r1, #1
     ldr             r4, [sp, #8]
@@ -382,7 +382,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_sub_ps_32x32_neon
+function PFX(pixel_sub_ps_32x32_neon)
     push            {r4, r5}
     lsl             r1, r1, #1
     ldr             r4, [sp, #8]
@@ -406,7 +406,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_sub_ps_64x64_neon
+function PFX(pixel_sub_ps_64x64_neon)
     push            {r4, r5}
     lsl             r1, r1, #1
     ldr             r4, [sp, #8]
@@ -441,7 +441,7 @@
 endfunc
 
 // chroma sub_ps
-function x265_pixel_sub_ps_4x8_neon
+function PFX(pixel_sub_ps_4x8_neon)
     push            {r4}
     lsl             r1, r1, #1
     ldr             r4, [sp, #4]
@@ -460,7 +460,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_sub_ps_8x16_neon
+function PFX(pixel_sub_ps_8x16_neon)
     push            {r4}
     lsl             r1, r1, #1
     ldr             r4, [sp, #4]
@@ -479,7 +479,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_sub_ps_16x32_neon
+function PFX(pixel_sub_ps_16x32_neon)
     push            {r4, r5}
     lsl             r1, r1, #1
     ldr             r4, [sp, #8]
@@ -504,7 +504,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_sub_ps_32x64_neon
+function PFX(pixel_sub_ps_32x64_neon)
     push            {r4, r5}
     lsl             r1, r1, #1
     ldr             r4, [sp, #8]
@@ -529,7 +529,7 @@
 endfunc
 
 // void x265_pixel_add_ps_neon(pixel* a, intptr_t dstride, const pixel* b0, const int16_t* b1, intptr_t sstride0, intptr_t sstride1);
-function x265_pixel_add_ps_4x4_neon
+function PFX(pixel_add_ps_4x4_neon)
     push            {r4}
     ldr             r4, [sp, #4]
     ldr             r12, [sp, #8]
@@ -556,7 +556,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_add_ps_8x8_neon
+function PFX(pixel_add_ps_8x8_neon)
     push            {r4}
     ldr             r4, [sp, #4]
     ldr             r12, [sp, #8]
@@ -582,7 +582,7 @@
 endfunc
 
 .macro pixel_add_ps_16xN_neon h i
-function x265_pixel_add_ps_16x\h\()_neon
+function PFX(pixel_add_ps_16x)\h\()_neon
     push            {r4, r5}
     ldr             r4, [sp, #8]
     ldr             r12, [sp, #12]
@@ -625,7 +625,7 @@
 pixel_add_ps_16xN_neon 32 4
 
 .macro pixel_add_ps_32xN_neon h i
- function x265_pixel_add_ps_32x\h\()_neon
+ function PFX(pixel_add_ps_32x)\h\()_neon
     push            {r4, r5}
     ldr             r4, [sp, #8]
     ldr             r12, [sp, #12]
@@ -666,7 +666,7 @@
 pixel_add_ps_32xN_neon 32 8
 pixel_add_ps_32xN_neon 64 16
 
-function x265_pixel_add_ps_64x64_neon
+function PFX(pixel_add_ps_64x64_neon)
     push            {r4, r5}
     vpush           {q4, q5, q6, q7}
     ldr             r4, [sp, #72]
@@ -727,7 +727,7 @@
 endfunc
 
 // Chroma add_ps
-function x265_pixel_add_ps_4x8_neon
+function PFX(pixel_add_ps_4x8_neon)
     push            {r4}
     ldr             r4, [sp, #4]
     ldr             r12, [sp, #8]
@@ -754,7 +754,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_add_ps_8x16_neon
+function PFX(pixel_add_ps_8x16_neon)
     push            {r4, r5}
     ldr             r4, [sp, #8]
     ldr             r12, [sp, #12]
@@ -784,7 +784,7 @@
 endfunc
 
 // void scale1D_128to64(pixel *dst, const pixel *src)
-function x265_scale1D_128to64_neon 
+function PFX(scale1D_128to64_neon) 
     mov             r12, #32
 .rept 2
     vld2.u8         {q8, q9}, [r1]!
@@ -804,7 +804,7 @@
 endfunc
 
 // void scale2D_64to32(pixel* dst, const pixel* src, intptr_t stride)
-function x265_scale2D_64to32_neon
+function PFX(scale2D_64to32_neon)
     sub             r2, #32
     mov             r3, #16
 loop_scale2D:
@@ -840,7 +840,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_planecopy_cp_neon
+function PFX(pixel_planecopy_cp_neon)
     push            {r4, r5, r6, r7}
     ldr             r4, [sp, #4 * 4]
     ldr             r5, [sp, #4 * 4 + 4]
@@ -910,7 +910,7 @@
     HORIZ_ADD       d0, d0, d1
 .endm
 
-function x265_pixel_satd_4x4_neon
+function PFX(pixel_satd_4x4_neon)
     satd_4x4_neon
     vmov.32         r0, d0[0]
     bx              lr
@@ -982,13 +982,13 @@
     x265_satd_4x8_8x4_end_neon
 .endm
 
-function x265_pixel_satd_4x8_neon
+function PFX(pixel_satd_4x8_neon)
     pixel_satd_4x8_neon
     vmov.32         r0, d0[0]
     bx              lr
 endfunc
 
-function x265_pixel_satd_4x16_neon
+function PFX(pixel_satd_4x16_neon)
     push            {r4, r5}
     eor             r4, r4
     pixel_satd_4x8_neon
@@ -1001,7 +1001,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_4x32_neon
+function PFX(pixel_satd_4x32_neon)
     push            {r4, r5}
     eor             r4, r4
 .rept 4
@@ -1014,7 +1014,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_12x16_neon
+function PFX(pixel_satd_12x16_neon)
     push            {r4, r5, r6, r7}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1051,7 +1051,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_12x32_neon
+function PFX(pixel_satd_12x32_neon)
     push            {r4, r5, r6, r7}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1087,7 +1087,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_8x4_neon
+function PFX(pixel_satd_8x4_neon)
     push            {r4, r5, r6}
     mov             r4, r0
     mov             r5, r2
@@ -1102,7 +1102,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_8x8_neon
+function PFX(pixel_satd_8x8_neon)
     mov             ip, lr
     push            {r4, r5, r6, r7}
     eor             r4, r4
@@ -1121,7 +1121,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_8x12_neon
+function PFX(pixel_satd_8x12_neon)
     push            {r4, r5, r6, r7}
     mov             r4, r0
     mov             r5, r2
@@ -1153,14 +1153,14 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_8x16_neon
+function PFX(pixel_satd_8x16_neon)
     vpush           {d8-d11}
     mov             ip, lr
-    bl              x265_satd_8x8_neon
+    bl PFX(satd_8x8_neon)
     vadd.u16        q4, q12, q13
     vadd.u16        q5, q14, q15
 
-    bl              x265_satd_8x8_neon
+    bl PFX(satd_8x8_neon)
     vadd.u16        q4, q4, q12
     vadd.u16        q5, q5, q13
     vadd.u16        q4, q4, q14
@@ -1174,14 +1174,14 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_8x32_neon
+function PFX(pixel_satd_8x32_neon)
     vpush           {d8-d11}
     mov             ip, lr
-    bl              x265_satd_8x8_neon
+    bl PFX(satd_8x8_neon)
     vadd.u16        q4, q12, q13
     vadd.u16        q5, q14, q15
 .rept 3
-    bl              x265_satd_8x8_neon
+    bl PFX(satd_8x8_neon)
     vadd.u16        q4, q4, q12
     vadd.u16        q5, q5, q13
     vadd.u16        q4, q4, q14
@@ -1195,14 +1195,14 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_8x64_neon
+function PFX(pixel_satd_8x64_neon)
     vpush           {d8-d11}
     mov             ip, lr
-    bl              x265_satd_8x8_neon
+    bl PFX(satd_8x8_neon)
     vadd.u16        q4, q12, q13
     vadd.u16        q5, q14, q15
 .rept 7
-    bl              x265_satd_8x8_neon
+    bl PFX(satd_8x8_neon)
     vadd.u16        q4, q4, q12
     vadd.u16        q5, q5, q13
     vadd.u16        q4, q4, q14
@@ -1216,7 +1216,7 @@
     bx              lr
 endfunc
 
-function x265_satd_8x8_neon
+function PFX(satd_8x8_neon)
     LOAD_DIFF_8x4_1   q8, q9, q10, q11
     vld1.64         {d7}, [r2], r3
     vld1.64         {d6}, [r0,:64], r1
@@ -1240,7 +1240,7 @@
 endfunc
 
 // one vertical hadamard pass and two horizontal
-function x265_satd_8x4v_8x8h_neon, export=0
+function PFX(satd_8x4v_8x8h_neon), export=0
     SUMSUB_ABCD     q0, q1, q2, q3, q12, q13, q14, q15
     SUMSUB_AB       q12, q14, q0, q2
     SUMSUB_AB       q13, q15, q1, q3
@@ -1271,7 +1271,7 @@
     bx              lr
 endfunc
 
-function x265_satd_16x4_neon, export=0
+function PFX(satd_16x4_neon), export=0
     vld1.64         {d2-d3}, [r2], r3
     vld1.64         {d0-d1}, [r0,:128], r1
     vsubl.u8        q8, d0, d2
@@ -1296,13 +1296,13 @@
     vsub.s16        q1, q8, q9
     SUMSUB_AB       q2, q3, q10, q11
     SUMSUB_ABCD     q8, q10, q9, q11, q0, q2, q1, q3
-    b               x265_satd_8x4v_8x8h_neon
+    b               PFX(satd_8x4v_8x8h_neon)
 endfunc
 
-function x265_pixel_satd_16x4_neon
+function PFX(pixel_satd_16x4_neon)
     vpush           {d8-d11}
     mov             ip, lr
-    bl              x265_satd_16x4_neon
+    bl PFX(satd_16x4_neon)
     vadd.u16        q4, q12, q13
     vadd.u16        q5, q14, q15
     vadd.u16        q0, q4, q5
@@ -1313,14 +1313,14 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_16x8_neon
+function PFX(pixel_satd_16x8_neon)
     vpush           {d8-d11}
     mov             ip, lr
-    bl              x265_satd_16x4_neon
+    bl PFX(satd_16x4_neon)
     vadd.u16        q4, q12, q13
     vadd.u16        q5, q14, q15
 
-    bl              x265_satd_16x4_neon
+    bl PFX(satd_16x4_neon)
     vadd.u16        q4, q4, q12
     vadd.u16        q5, q5, q13
     vadd.u16        q4, q4, q14
@@ -1334,14 +1334,14 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_16x12_neon
+function PFX(pixel_satd_16x12_neon)
     vpush           {d8-d11}
     mov             ip, lr
-    bl              x265_satd_16x4_neon
+    bl PFX(satd_16x4_neon)
     vadd.u16        q4, q12, q13
     vadd.u16        q5, q14, q15
 .rept 2
-    bl              x265_satd_16x4_neon
+    bl PFX(satd_16x4_neon)
     vadd.u16        q4, q4, q12
     vadd.u16        q5, q5, q13
     vadd.u16        q4, q4, q14
@@ -1355,14 +1355,14 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_16x16_neon
+function PFX(pixel_satd_16x16_neon)
     vpush           {d8-d11}
     mov             ip, lr
-    bl              x265_satd_16x4_neon
+    bl PFX(satd_16x4_neon)
     vadd.u16        q4, q12, q13
     vadd.u16        q5, q14, q15
 .rept 3
-    bl              x265_satd_16x4_neon
+    bl PFX(satd_16x4_neon)
     vadd.u16        q4, q4, q12
     vadd.u16        q5, q5, q13
     vadd.u16        q4, q4, q14
@@ -1376,14 +1376,14 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_16x24_neon
+function PFX(pixel_satd_16x24_neon)
     vpush           {d8-d11}
     mov             ip, lr
-    bl              x265_satd_16x4_neon
+    bl PFX(satd_16x4_neon)
     vadd.u16        q4, q12, q13
     vadd.u16        q5, q14, q15
 .rept 5
-    bl              x265_satd_16x4_neon
+    bl PFX(satd_16x4_neon)
     vadd.u16        q4, q4, q12
     vadd.u16        q5, q5, q13
     vadd.u16        q4, q4, q14
@@ -1398,11 +1398,11 @@
 endfunc
 
 .macro pixel_satd_16x32_neon
-    bl              x265_satd_16x4_neon
+    bl PFX(satd_16x4_neon)
     vadd.u16        q4, q12, q13
     vadd.u16        q5, q14, q15
 .rept 7
-    bl              x265_satd_16x4_neon
+    bl PFX(satd_16x4_neon)
     vadd.u16        q4, q4, q12
     vadd.u16        q5, q5, q13
     vadd.u16        q4, q4, q14
@@ -1410,7 +1410,7 @@
 .endr
 .endm
 
-function x265_pixel_satd_16x32_neon
+function PFX(pixel_satd_16x32_neon)
     vpush           {d8-d11}
     mov             ip, lr
     pixel_satd_16x32_neon
@@ -1422,7 +1422,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_16x64_neon
+function PFX(pixel_satd_16x64_neon)
     push            {r6, r7}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1446,7 +1446,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_24x32_neon
+function PFX(pixel_satd_24x32_neon)
     push            {r4, r5, r6, r7}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1457,7 +1457,7 @@
     veor            q4, q4
     veor            q5, q5
 .rept 4
-    bl              x265_satd_8x8_neon
+    bl PFX(satd_8x8_neon)
     vadd.u16        q4, q4, q12
     vadd.u16        q5, q5, q13
     vadd.u16        q4, q4, q14
@@ -1479,7 +1479,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_24x64_neon
+function PFX(pixel_satd_24x64_neon)
     push            {r4, r5, r6, r7}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1490,7 +1490,7 @@
     veor            q4, q4
     veor            q5, q5
 .rept 4
-    bl              x265_satd_8x8_neon
+    bl PFX(satd_8x8_neon)
     vadd.u16        q4, q4, q12
     vadd.u16        q5, q5, q13
     vadd.u16        q4, q4, q14
@@ -1516,7 +1516,7 @@
     veor            q4, q4
     veor            q5, q5
 .rept 4
-    bl              x265_satd_8x8_neon
+    bl PFX(satd_8x8_neon)
     vadd.u16        q4, q4, q12
     vadd.u16        q5, q5, q13
     vadd.u16        q4, q4, q14
@@ -1541,13 +1541,13 @@
 .macro pixel_satd_32x8
     mov             r4, r0
     mov             r5, r2
-    bl              x265_satd_16x4_neon
+    bl PFX(satd_16x4_neon)
     vadd.u16        q4, q4, q12
     vadd.u16        q5, q5, q13
     vadd.u16        q4, q4, q14
     vadd.u16        q5, q5, q15
 
-    bl              x265_satd_16x4_neon
+    bl PFX(satd_16x4_neon)
     vadd.u16        q4, q4, q12
     vadd.u16        q5, q5, q13
     vadd.u16        q4, q4, q14
@@ -1555,20 +1555,20 @@
 
     add             r0, r4, #16
     add             r2, r5, #16
-    bl              x265_satd_16x4_neon
+    bl PFX(satd_16x4_neon)
     vadd.u16        q4, q4, q12
     vadd.u16        q5, q5, q13
     vadd.u16        q4, q4, q14
     vadd.u16        q5, q5, q15
 
-    bl              x265_satd_16x4_neon
+    bl PFX(satd_16x4_neon)
     vadd.u16        q4, q4, q12
     vadd.u16        q5, q5, q13
     vadd.u16        q4, q4, q14
     vadd.u16        q5, q5, q15
 .endm
 
-function x265_pixel_satd_32x8_neon
+function PFX(pixel_satd_32x8_neon)
     push            {r4, r5}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1596,7 +1596,7 @@
     vmov.32         r6, d0[0]
 .endm
 
-function x265_pixel_satd_32x16_neon
+function PFX(pixel_satd_32x16_neon)
     push            {r4, r5, r6}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1608,7 +1608,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_32x24_neon
+function PFX(pixel_satd_32x24_neon)
     push            {r4, r5, r6}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1628,7 +1628,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_32x32_neon
+function PFX(pixel_satd_32x32_neon)
     push            {r4, r5, r6, r7}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1645,7 +1645,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_32x48_neon
+function PFX(pixel_satd_32x48_neon)
     push            {r4, r5, r6, r7}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1664,7 +1664,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_32x64_neon
+function PFX(pixel_satd_32x64_neon)
     push            {r4, r5, r6, r7}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1694,7 +1694,7 @@
     add             r7, r6
 .endm
 
-function x265_pixel_satd_64x16_neon
+function PFX(pixel_satd_64x16_neon)
     push            {r4, r5, r6, r7, r8, r9}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1707,7 +1707,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_64x32_neon
+function PFX(pixel_satd_64x32_neon)
     push            {r4, r5, r6, r7, r8, r9}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1723,7 +1723,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_64x48_neon
+function PFX(pixel_satd_64x48_neon)
     push            {r4, r5, r6, r7, r8, r9}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1742,7 +1742,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_64x64_neon
+function PFX(pixel_satd_64x64_neon)
     push            {r4, r5, r6, r7, r8, r9}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1764,7 +1764,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_satd_48x64_neon
+function PFX(pixel_satd_48x64_neon)
     push            {r4, r5, r6, r7, r8, r9}
     vpush           {d8-d11}
     mov             ip, lr
@@ -1823,7 +1823,7 @@
 .endm
 
 .macro sa8d_satd_8x8 satd=
-function x265_sa8d_\satd\()8x8_neon, export=0
+function PFX(sa8d_)\satd\()8x8_neon, export=0
     LOAD_DIFF_8x4   q8,  q9,  q10, q11
     vld1.64         {d7}, [r2], r3
     SUMSUB_AB       q0,  q1,  q8,  q9
@@ -1886,9 +1886,9 @@
 
 sa8d_satd_8x8
 
-function x265_pixel_sa8d_8x8_neon
+function PFX(pixel_sa8d_8x8_neon)
     mov             ip,  lr
-    bl              x265_sa8d_8x8_neon
+    bl PFX(sa8d_8x8_neon)
     vadd.u16        q0,  q8,  q9
     HORIZ_ADD       d0,  d0,  d1
     mov             lr,  ip
@@ -1898,16 +1898,16 @@
     bx              lr
 endfunc
 
-function x265_pixel_sa8d_8x16_neon
+function PFX(pixel_sa8d_8x16_neon)
     push            {r4, r5}
     mov             ip,  lr
-    bl              x265_sa8d_8x8_neon
+    bl PFX(sa8d_8x8_neon)
     vadd.u16        q0,  q8,  q9
     HORIZ_ADD       d0,  d0,  d1
     vmov.32         r5, d0[0]
     add             r5,  r5,  #1
     lsr             r5,  r5,  #1
-    bl              x265_sa8d_8x8_neon
+    bl PFX(sa8d_8x8_neon)
     vadd.u16        q0,  q8,  q9
     HORIZ_ADD       d0,  d0,  d1
     vmov.32         r4, d0[0]
@@ -1919,23 +1919,23 @@
     bx              lr
 endfunc
 
-function x265_pixel_sa8d_16x16_neon
+function PFX(pixel_sa8d_16x16_neon)
     vpush           {d8 - d11}
     mov             ip,  lr
-    bl              x265_sa8d_8x8_neon
+    bl PFX(sa8d_8x8_neon)
     vpaddl.u16      q4,  q8
     vpaddl.u16      q5,  q9
-    bl              x265_sa8d_8x8_neon
+    bl PFX(sa8d_8x8_neon)
     vpadal.u16      q4,  q8
     vpadal.u16      q5,  q9
     sub             r0,  r0,  r1,  lsl #4
     sub             r2,  r2,  r3,  lsl #4
     add             r0,  r0,  #8
     add             r2,  r2,  #8
-    bl              x265_sa8d_8x8_neon
+    bl PFX(sa8d_8x8_neon)
     vpadal.u16      q4,  q8
     vpadal.u16      q5,  q9
-    bl              x265_sa8d_8x8_neon
+    bl PFX(sa8d_8x8_neon)
     vpaddl.u16      q8,  q8
     vpaddl.u16      q9,  q9
     vadd.u32        q0,  q4,  q8
@@ -1951,7 +1951,7 @@
     bx              lr
 endfunc
 
-function x265_quant_neon
+function PFX(quant_neon)
     push            {r4-r6}
     ldr             r4, [sp, #3* 4]
     mov             r12, #1
@@ -2010,7 +2010,7 @@
     bx              lr
 endfunc
 
-function x265_nquant_neon
+function PFX(nquant_neon)
     push            {r4}
     neg             r12, r3
     vdup.s32        q0, r12                 // q0= -qbits
@@ -2060,20 +2060,20 @@
     bx              lr
 endfunc
 .macro sa8d_16x16 reg
-    bl              x265_sa8d_8x8_neon
+    bl PFX(sa8d_8x8_neon)
     vpaddl.u16      q4,  q8
     vpaddl.u16      q5,  q9
-    bl              x265_sa8d_8x8_neon
+    bl PFX(sa8d_8x8_neon)
     vpadal.u16      q4,  q8
     vpadal.u16      q5,  q9
     sub             r0,  r0,  r1,  lsl #4
     sub             r2,  r2,  r3,  lsl #4
     add             r0,  r0,  #8
     add             r2,  r2,  #8
-    bl              x265_sa8d_8x8_neon
+    bl PFX(sa8d_8x8_neon)
     vpadal.u16      q4,  q8
     vpadal.u16      q5,  q9
-    bl              x265_sa8d_8x8_neon
+    bl PFX(sa8d_8x8_neon)
     vpaddl.u16      q8,  q8
     vpaddl.u16      q9,  q9
     vadd.u32        q0,  q4,  q8
@@ -2086,7 +2086,7 @@
     lsr             \reg,  \reg,  #1
 .endm
 
-function x265_pixel_sa8d_16x32_neon
+function PFX(pixel_sa8d_16x32_neon)
     push            {r4, r5}
     vpush           {d8 - d11}
     mov             ip,  lr
@@ -2105,7 +2105,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_sa8d_32x32_neon
+function PFX(pixel_sa8d_32x32_neon)
     push            {r4 - r7}
     vpush           {d8 - d11}
     mov             ip,  lr
@@ -2140,7 +2140,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_sa8d_32x64_neon
+function PFX(pixel_sa8d_32x64_neon)
     push            {r4 - r10}
     vpush           {d8 - d11}
     mov             ip,  lr
@@ -2175,7 +2175,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_sa8d_64x64_neon
+function PFX(pixel_sa8d_64x64_neon)
     push            {r4-r10}
     vpush           {d8-d11}
     mov             ip,  lr
@@ -2228,7 +2228,7 @@
 
 /***** dequant_scaling*****/
 // void dequant_scaling_c(const int16_t* quantCoef, const int32_t* deQuantCoef, int16_t* coef, int num, int per, int shift)
-function x265_dequant_scaling_neon
+function PFX(dequant_scaling_neon)
     push            {r4, r5, r6, r7}
     ldr             r4, [sp, #16]       // per
     ldr             r5, [sp, #20]       //.shift
@@ -2292,7 +2292,7 @@
 endfunc
 
 // void dequant_normal_c(const int16_t* quantCoef, int16_t* coef, int num, int scale, int shift)
-function x265_dequant_normal_neon
+function PFX(dequant_normal_neon)
     ldr             r12, [sp]            // shift
 #if HIGH_BIT_DEPTH  // NEVER TEST path
     cmp             r3, #32768
@@ -2330,7 +2330,7 @@
 
 /********* ssim ***********/
 // void x265_ssim_4x4x2_core_neon(const pixel* pix1, intptr_t stride1, const pixel* pix2, intptr_t stride2, int sums[2][4]);
-function x265_ssim_4x4x2_core_neon
+function PFX(ssim_4x4x2_core_neon)
     ldr             r12, [sp]
 
     vld1.64         {d0}, [r0], r1
@@ -2386,7 +2386,7 @@
 endfunc
 
 // int psyCost_pp(const pixel* source, intptr_t sstride, const pixel* recon, intptr_t rstride)
-function x265_psyCost_4x4_neon
+function PFX(psyCost_4x4_neon)
     vld1.32         {d16[]}, [r0,:32], r1                   // d16 = [A03 A02 A01 A00 A03 A02 A01 A00]
     vld1.32         {d17[]}, [r0,:32], r1                   // d17 = [A13 A12 A11 A10 A13 A12 A11 A10]
     vld1.32         {d16[1]}, [r0,:32], r1                  // d16 = [A23 A22 A21 A20 A03 A02 A01 A00]
@@ -2449,7 +2449,7 @@
     bx              lr
 endfunc
 
-function x265_psyCost_8x8_neon
+function PFX(psyCost_8x8_neon)
 
     vpush           {q4-q7}
 
diff -ruN A/source/common/arm/sad-a.S B/source/common/arm/sad-a.S
--- A/source/common/arm/sad-a.S	2026-11-25 22:33:26.875971365 -0600
+++ B/source/common/arm/sad-a.S	2026-11-25 17:21:40.000000000 -0600
@@ -41,7 +41,7 @@
  * r3   - srcStride */
 
 .macro SAD4_ARMV6 h
-function x265_pixel_sad_4x\h\()_armv6
+function PFX(pixel_sad_4x)\h\()_armv6
     push        {r4-r6,lr}
     ldr         r4, [r2], r3
     ldr         r5, [r0], r1
@@ -66,7 +66,7 @@
 SAD4_ARMV6 16
 
 .macro SAD8_NEON h
-function x265_pixel_sad_8x\h\()_neon
+function PFX(pixel_sad_8x)\h\()_neon
     vld1.8          d0, [r0], r1        // row 0
     vld1.8          d1, [r2], r3        // row 1
     vabdl.u8        q1, d0, d1
@@ -91,7 +91,7 @@
 SAD8_NEON 32
 
 .macro SAD16_NEON h
-function x265_pixel_sad_16x\h\()_neon
+function PFX(pixel_sad_16x)\h\()_neon
     vld1.8          {q0}, [r0], r1      // row 0
     vld1.8          {q1}, [r2], r3
     vld1.8          {q2}, [r0], r1      // row 1
@@ -140,7 +140,7 @@
 SAD16_NEON 64
 
 .macro SAD32_NEON h
-function x265_pixel_sad_32x\h\()_neon
+function PFX(pixel_sad_32x)\h\()_neon
     veor.u8         q8, q8
     veor.u8         q9, q9
     veor.u8         q10, q10
@@ -203,7 +203,7 @@
 SAD32_NEON 64
 
 .macro SAD64_NEON h
-function x265_pixel_sad_64x\h\()_neon
+function PFX(pixel_sad_64x)\h\()_neon
     veor.u8         q8, q8
     veor.u8         q9, q9
     veor.u8         q10, q10
@@ -271,7 +271,7 @@
 SAD64_NEON 48
 SAD64_NEON 64
 
-function x265_pixel_sad_24x32_neon
+function PFX(pixel_sad_24x32_neon)
     veor.u8         q0, q0
     veor.u8         q1, q1
     veor.u8         q2, q2
@@ -310,7 +310,7 @@
     bx              lr
 endfunc
 
-function x265_pixel_sad_48x64_neon
+function PFX(pixel_sad_48x64_neon)
     veor.u8         q3, q3
     veor.u8         q11, q11
     veor.u8         q12, q12
@@ -395,7 +395,7 @@
 .endm
 
 .macro SAD_X_4xN x, h
-function x265_sad_x\x\()_4x\h\()_neon
+function PFX(sad_x)\x\()_4x\h\()_neon
     push            {r4, r5, lr}
 .if \x == 3
     ldrd            r4, r5, [sp, #12]
@@ -464,7 +464,7 @@
 .endm
 
 .macro SAD_X_8xN x, h
-function x265_sad_x\x\()_8x\h\()_neon
+function PFX(sad_x)\x\()_8x\h\()_neon
     push            {r4, r5, lr}
 .if \x == 3
     ldrd            r4, r5, [sp, #12]
@@ -543,7 +543,7 @@
 .endm
 
 .macro SAD_X_16xN x, h
-function x265_sad_x\x\()_16x\h\()_neon
+function PFX(sad_x)\x\()_16x\h\()_neon
     push            {r4, r5, lr}
 .if \x == 3
     ldrd            r4, r5, [sp, #12]
@@ -614,7 +614,7 @@
 SAD_X_16xN 4 12
 
 .macro SAD_X_16xN_LOOP x, h
-function x265_sad_x\x\()_16x\h\()_neon
+function PFX(sad_x)\x\()_16x\h\()_neon
     push            {r4-r6, lr}
 .if \x == 3
     ldrd            r4, r5, [sp, #16]
@@ -737,7 +737,7 @@
 .endm
 
 .macro SAD_X_32xN x, h
-function x265_sad_x\x\()_32x\h\()_neon
+function PFX(sad_x)\x\()_32x\h\()_neon
     push            {r4-r6, lr}
 .if \x == 3
     ldrd            r4, r5, [sp, #16]
@@ -907,7 +907,7 @@
 .endm
 
 .macro SAD_X_64xN x, h
-function x265_sad_x\x\()_64x\h\()_neon
+function PFX(sad_x)\x\()_64x\h\()_neon
     push            {r4-r6, lr}
 .if \x == 3
     ldrd            r4, r5, [sp, #16]
@@ -1048,7 +1048,7 @@
 .endm
 
 .macro SAD_X_48x64 x
-function x265_sad_x\x\()_48x64_neon
+function PFX(sad_x)\x\()_48x64_neon
     push            {r4-r6, lr}
 .if \x == 3
     ldrd            r4, r5, [sp, #16]
@@ -1156,7 +1156,7 @@
 .endm
 
 .macro SAD_X_24x32 x
-function x265_sad_x\x\()_24x32_neon
+function PFX(sad_x)\x\()_24x32_neon
      push           {r4-r6, lr}
 .if \x == 3
     ldrd            r4, r5, [sp, #16]
@@ -1280,7 +1280,7 @@
 .endm
 
 .macro SAD_X_12x16 x
-function x265_sad_x\x\()_12x16_neon
+function PFX(sad_x)\x\()_12x16_neon
     push            {r4-r5, lr}
     vpush           {q5}
 .if \x == 3
@@ -1327,7 +1327,7 @@
 SAD_X_12x16 3
 SAD_X_12x16 4
 
-function x265_pixel_sad_12x16_neon
+function PFX(pixel_sad_12x16_neon)
     veor.u8         q8, q8
     veor.u8         q9, q9
     movrel          r12, sad12_mask
diff -ruN A/source/common/arm/ssd-a.S B/source/common/arm/ssd-a.S
--- A/source/common/arm/ssd-a.S	2026-11-25 22:33:26.876005778 -0600
+++ B/source/common/arm/ssd-a.S	2026-11-25 17:21:40.000000000 -0600
@@ -31,7 +31,7 @@
 .text
 
 
-function x265_pixel_sse_pp_4x4_neon
+function PFX(pixel_sse_pp_4x4_neon)
     vld1.32     {d16[]}, [r0], r1
     vld1.32     {d17[]}, [r2], r3
     vsubl.u8    q2, d16, d17
@@ -57,7 +57,7 @@
     bx          lr
 endfunc
 
-function x265_pixel_sse_pp_8x8_neon
+function PFX(pixel_sse_pp_8x8_neon)
     vld1.64     {d16}, [r0], r1
     vld1.64     {d17}, [r2], r3
     vsubl.u8    q2, d16, d17
@@ -82,7 +82,7 @@
     bx          lr
 endfunc
 
-function x265_pixel_sse_pp_16x16_neon
+function PFX(pixel_sse_pp_16x16_neon)
     vld1.64     {d16-d17}, [r0], r1
     vld1.64     {d18-d19}, [r2], r3
     vsubl.u8    q2, d16, d18
@@ -116,7 +116,7 @@
     bx          lr
 endfunc
 
-function x265_pixel_sse_pp_32x32_neon
+function PFX(pixel_sse_pp_32x32_neon)
     mov         r12, #8
     veor.u8     q0, q0
     veor.u8     q1, q1
@@ -147,7 +147,7 @@
     bx          lr
 endfunc
 
-function x265_pixel_sse_pp_64x64_neon
+function PFX(pixel_sse_pp_64x64_neon)
     sub         r1, #32
     sub         r3, #32
     mov         r12, #16
@@ -195,7 +195,7 @@
     bx          lr
 endfunc
 
-function x265_pixel_sse_ss_4x4_neon
+function PFX(pixel_sse_ss_4x4_neon)
     add         r1, r1
     add         r3, r3
 
@@ -225,7 +225,7 @@
     bx          lr
 endfunc
 
-function x265_pixel_sse_ss_8x8_neon
+function PFX(pixel_sse_ss_8x8_neon)
     add         r1, r1
     add         r3, r3
 
@@ -249,7 +249,7 @@
     bx          lr
 endfunc
 
-function x265_pixel_sse_ss_16x16_neon
+function PFX(pixel_sse_ss_16x16_neon)
     add         r1, r1
     add         r3, r3
 
@@ -277,7 +277,7 @@
     bx          lr
 endfunc
 
-function x265_pixel_sse_ss_32x32_neon
+function PFX(pixel_sse_ss_32x32_neon)
     add         r1, r1
     add         r3, r3
     sub         r1, #32
@@ -315,7 +315,7 @@
     bx          lr
 endfunc
 
-function x265_pixel_sse_ss_64x64_neon
+function PFX(pixel_sse_ss_64x64_neon)
     add         r1, r1
     add         r3, r3
     sub         r1, #96
@@ -371,7 +371,7 @@
     bx          lr
 endfunc
 
-function x265_pixel_ssd_s_4x4_neon
+function PFX(pixel_ssd_s_4x4_neon)
     add         r1, r1
     vld1.s16    {d4}, [r0], r1
     vld1.s16    {d5}, [r0], r1
@@ -388,7 +388,7 @@
     bx          lr
 endfunc
 
-function x265_pixel_ssd_s_8x8_neon
+function PFX(pixel_ssd_s_8x8_neon)
     add         r1, r1
     vld1.s16    {q8}, [r0], r1
     vld1.s16    {q9}, [r0], r1
@@ -411,7 +411,7 @@
     bx          lr
 endfunc
 
-function x265_pixel_ssd_s_16x16_neon
+function PFX(pixel_ssd_s_16x16_neon)
     add         r1, r1
     mov         r12, #4
     veor.u8     q0, q0
@@ -439,7 +439,7 @@
     bx          lr
 endfunc
 
-function x265_pixel_ssd_s_32x32_neon
+function PFX(pixel_ssd_s_32x32_neon)
     add         r1, r1
     sub         r1, #32
     mov         r12, #8
X265_ARM_PATCH_EOF

if [ ! -d "$X265_DIR" ]; then
  # Re-run safety: a previously killed/failed run can leave partial contrib
  # installs (stamps missing) that break non-idempotent install targets — e.g.
  # ffmpeg's doc/examples `install` fails with "File exists". Wipe contribs;
  # they are re-fetched/rebuilt from scratch (no-op on fresh trees).
  [ -d "$SRC/build/contrib" ] && rm -rf "$SRC/build/contrib" || true
  log "x265 not extracted yet — warmup make to fetch/extract contribs (may fail at x265 ARM compile; that is expected)"
  ( cd "$SRC/build" && make build ) > $TDIR/hb-make-warm.log 2>&1 || true
  [ -d "$X265_DIR" ] || { tail -40 "$TDIR/hb-make-warm.log" >&2; die "warmup make did not extract x265 (see $TDIR/hb-make-warm.log)"; }
fi

# CMakeLists.txt: proven edits from probe17 state
CM="$X265_DIR/source/CMakeLists.txt"
if grep -qF 'set(CMAKE_ASM_FLAGS "${ARM_ARGS}' "$CM"; then
  sed -i '/set(CMAKE_ASM_FLAGS "${ARM_ARGS} -DX265_NS=${X265_NS}")/d' "$CM" || die "CMakeLists ASM-FLAGS delete failed"
fi
if ! grep -qF 'ARGS ${ARM_ARGS} -DX265_NS=${X265_NS} -c' "$CM"; then
  sed -i 's|ARGS ${ARM_ARGS} -c ${ASM_SRC}|ARGS ${ARM_ARGS} -DX265_NS=${X265_NS} -c ${ASM_SRC}|' "$CM" \
    || die "CMakeLists ARGS edit failed"
fi

# ARM .S tree: verified combined patch (byte-for-byte proven against probe builds)
if ( cd "$X265_DIR" && patch --dry-run -p1 < "$WORK/x265-arm.patch" ) >/dev/null 2>&1; then
  ( cd "$X265_DIR" && patch -p1 < "$WORK/x265-arm.patch" ) > "$TDIR/hb-x265-patch.log" 2>&1 \
    || { tail -30 "$TDIR/hb-x265-patch.log" >&2; die "x265 ARM patch failed"; }
elif ( cd "$X265_DIR" && patch --dry-run -R -p1 < "$WORK/x265-arm.patch" ) >/dev/null 2>&1; then
  log "ARM patch already applied (reverse dry-run clean — verified, skipping)"
else
  log "WARN: ARM patch neither applies nor reverses cleanly — tree state unexpected; build may still succeed (assembly is OFF). Check $TDIR/hb-make-warm.log if make later fails."
fi

# Build fix run-4 (link stage): with ARM assembly OFF, cpu.cpp still references
# cpu_neon_test / cpu_fast_neon_mrc_test; the pure-C stubs in primitives.cpp were
# excluded by '#if X265_ARCH_ARM == 0' -> undefined references at final link. Open
# the guard so the C stubs also compile when assembly is off (ENABLE_ASSEMBLY then
# undefined). One shared source file: covers all three bit-depth variants; make
# rebuilds primitives.cpp.o per variant and relinks. Idempotent via marker grep.
PRIM="$X265_DIR/source/common/primitives.cpp"
if grep -qF '|| !ENABLE_ASSEMBLY' "$PRIM"; then
  log "primitives.cpp NEON-stub guard already opened (idempotent)"
elif sed -i 's/^#if X265_ARCH_ARM == 0$/#if X265_ARCH_ARM == 0 || !ENABLE_ASSEMBLY/' "$PRIM" && grep -qF '|| !ENABLE_ASSEMBLY' "$PRIM"; then
  log "primitives.cpp: NEON test stubs now compiled when assembly is OFF (fixes undefined *_cpu_fast_neon_mrc_test)"
else
  die "primitives.cpp guard edit failed"
fi

# HB's contrib system tracks x265 with .stamp files that do NOT track source mtime —
# run-5 failure mode: after our edits, plain `make build` treats the variants as done
# and relinks against stale archives (same undefined references). Clear the per-variant
# + shared build/install stamps so step 7 re-runs each x265 variant's build target: cmake
# incremental recompiles primitives.cpp.o, relinks libx265.a, reinstalls into contrib/lib.
# Configure/extract stamps stay -> no reconfigure (flags preserved), source dir intact.
STAMPDIR="$SRC/build/contrib/x265"
rm -f "$STAMPDIR/.stamp.x265.build" "$STAMPDIR/.stamp.x265.install" \
      "$STAMPDIR/.stamp.x265_8.build"  "$STAMPDIR/.stamp.x265_8.install" \
      "$STAMPDIR/.stamp.x265_10.build" "$STAMPDIR/.stamp.x265_10.install" \
      "$STAMPDIR/.stamp.x265_12.build" "$STAMPDIR/.stamp.x265_12.install" || true
log "x265 build/install stamps cleared — step 7 will rebuild x265 variants incrementally"

# --- Step 7: make build ----------------------------------------------------
log "Step 7/8: make build (-j4) — the long step"
( cd "$SRC/build" && make -j4 build ) > $TDIR/hb-make.log 2>&1 \
  || { tail -60 "$TDIR/hb-make.log" >&2; die "make failed (see $TDIR/hb-make.log)"; }
[ -x "$SRC/build/HandBrakeCLI" ] || die "HandBrakeCLI binary not produced by make build"

# --- Step 8: install -------------------------------------------------------
log "Step 8/8: install into $PREFIX/bin"
mkdir -p "$PREFIX/bin"
install -c "$SRC/build/HandBrakeCLI" "$PREFIX/bin/HandBrakeCLI" || die "install failed"

# --- Post-install smoke test (NOT part of install → no rollback on failure) --
V="$WORK/verify"
smoke() {
  rm -rf "$V"; mkdir -p "$V"
  ffmpeg -hide_banner -f lavfi -i "testsrc=s=640x360:r=25" -t 10 -y "$V/src.mp4" \
    > $TDIR/hb-smoke-src.log 2>&1 || { tail -20 "$TDIR/hb-smoke-src.log" >&2; return 1; }
  # --crop 0:0:0:0 is REQUIRED: default auto-crop trims the lavfi testsrc to
  # ~58x32, below x265's minimum CTU -> "Picture size must be at least one CTU"
  # (work result=3) on every run. 250 frames also cover the original crash zone
  # (frames 94-103). Expect a few minutes on armhf (pure-C x265) — that is normal.
  if ! "$PREFIX/bin/HandBrakeCLI" --input "$V/src.mp4" --output "$V/out.mkv" \
    --format mkv --encoder "H.265 (x265)" -q 18 --crop 0:0:0:0 > $TDIR/hb-smoke.log 2>&1; then
    tail -30 "$TDIR/hb-smoke.log" >&2
    return 1
  fi
  [ -s "$V/out.mkv" ] || { tail -30 "$TDIR/hb-smoke.log" >&2; return 1; }
}

# --- Post-install verification -------------------------------------------------
log "Post-install: smoke test — real HEVC encode via installed CLI (no rollback on failure)"
SMOKE_OK=1
if smoke; then
  rm -f "$MANIFEST"
else
  # Install is kept. If the binary really is broken, roll back manually (needs permission).
  SMOKE_OK=0
  log "WARN: INSTALL KEPT, smoke encode FAILED — see $TDIR/hb-smoke.log + $TDIR/hb-smoke-src.log"
  if [ -f "$MANIFEST" ]; then PKGS=$(cat "$MANIFEST"); else PKGS="(none)"; fi
  log "Manual rollback commands (run only with permission):"
  log "  $SUDO rm -rf \"$PREFIX\" && $SUDO apt-get remove -y $PKGS && $SUDO rm -rf \"$WORK\""
fi

# --- Final summary ----------------------------------------------------------
cat <<EOF
============================================================
HB-INSTALL DONE — HandBrakeCLI $HB_TAG is installed at:

    $PREFIX/bin/HandBrakeCLI
$( [ "$SMOKE_OK" = 1 ] && echo "Smoke encode: OK ($V/out.mkv)" || echo "Smoke encode: FAILED (see warnings above)" )

To put it on your PATH, move the binary into /usr/bin — run this yourself:

    sudo cp "$PREFIX/bin/HandBrakeCLI" /usr/bin/ && sudo chmod 755 /usr/bin/HandBrakeCLI

then verify with:

    HandBrakeCLI --version
============================================================
EOF
