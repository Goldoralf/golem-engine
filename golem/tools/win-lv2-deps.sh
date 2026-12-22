#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# The engine's LV2 plugins for WINDOWS, into .deps/lv2 (golem/tools/windows/README.md says what each one is, where it
# comes from and why it is patched). golem's own installer already places AVL Drumkits and sfizz in Common Files\LV2
# for REAPER; the engine ships its own sfizz anyway: the installer's copy lacks controllers.ttl and does not
# instantiate. bundle.py copies .deps/lv2 into the package's lib/lv2; run.py puts that folder first in LV2_PATH.
#     golem/tools/win-lv2-deps.sh        # → .deps/lv2/{neural_amp_modeler,zeroconvo,sfizz,b_synth}.lv2
set -euo pipefail
[ "${MSYSTEM:-}" = UCRT64 ] || { echo "run this in an MSYS2 UCRT64 shell (MSYSTEM=UCRT64)" >&2; exit 2; }
test -f gtk2_ardour/wscript || { echo "run this at the root of the golem-engine repository" >&2; exit 2; }
ROOT=$(pwd)
OUT="$ROOT/.deps/lv2"
SRC="$ROOT/.deps/src/lv2"
HERE="$ROOT/golem/tools/windows"
NAM_GIT=https://github.com/mikeoliphant/neural-amp-modeler-lv2.git
NAM_REV=27eabc746112d6d02fc2413ea3bd7ae3768dba0d      # tag v0.2.4
ZC_GIT=https://github.com/x42/zconvo.lv2.git
ZC_REV=05405cb508ec19ab725081e12dbf9979c6e95ae5       # v0.7.2 + "Work around double restore" (x42/zconvo.lv2#12)
SFIZZ_URL=https://github.com/sfztools/sfizz-ui/releases/download/1.2.3/sfizz-1.2.3-win64.exe
SFIZZ_SHA=56f57dfe443018e947b82b8e2bf4c9d824a9c961ff2b8eb6c5e929030b71b937
SETBFREE_GIT=https://github.com/pantherb/setBfree.git
SETBFREE_REV=2f41983
fetch() {   # url sha file : downloaded once, checked every time
  [ -f "$3" ] || { curl -fsSL -o "$3.part" "$1" && mv "$3.part" "$3"; }
  echo "$2  $3" | sha256sum -c --quiet - || { echo "$3: sha256 mismatch — not used" >&2; rm -f "$3"; exit 1; }
}
pacman -S --needed --noconfirm p7zip mingw-w64-ucrt-x86_64-innoextract mingw-w64-ucrt-x86_64-lv2 mingw-w64-ucrt-x86_64-python mingw-w64-ucrt-x86_64-toolchain mingw-w64-ucrt-x86_64-pkgconf mingw-w64-ucrt-x86_64-cmake mingw-w64-ucrt-x86_64-ninja mingw-w64-ucrt-x86_64-libsndfile mingw-w64-ucrt-x86_64-libsamplerate mingw-w64-ucrt-x86_64-fftw unzip make git >/dev/null
mkdir -p "$SRC" "$OUT"
cd "$SRC"

# NAM LV2 : rebuilt from v0.2.4 with golem's thread-safe worker patch. The official Windows build (and every release up
# to 0.2.4) crashes the engine on quick patch changes: its worker queue races between restore() and the audio thread
# (golem docs/audit-2026-10-14-crash-nam.md; the same patch golem's provision/install-nam.sh applies on Linux)
[ -d nam/.git ] || git clone -q "$NAM_GIT" nam
git -C nam fetch -q origin && git -C nam checkout -q -f "$NAM_REV" && git -C nam clean -qfdx
git -C nam submodule update -q --init --recursive
git -C nam apply "$HERE/nam-thread-safe-worker.patch"
cmake -S nam -B nam/build -G Ninja -DCMAKE_BUILD_TYPE=Release -DUSE_NATIVE_ARCH=OFF \
  -DCMAKE_C_COMPILER=gcc -DCMAKE_CXX_COMPILER=g++ -DCMAKE_CXX_FLAGS=-D_USE_MATH_DEFINES \
  "-DCMAKE_SHARED_LINKER_FLAGS=-static-libgcc -static-libstdc++ -static" >/dev/null
cmake --build nam/build -j"$(nproc)" >/dev/null
rm -rf "$OUT/neural_amp_modeler.lv2" && cp -r nam/build/neural_amp_modeler.lv2 "$OUT/"
printf '%s' "mikeoliphant/neural-amp-modeler-lv2 $NAM_REV + nam-thread-safe-worker.patch" > "$OUT/neural_amp_modeler.lv2/golem-build.txt"

# x42 zeroconvolv : rebuilt at upstream 05405cb plus golem's retired-engines patch (the patch file says why 05405cb
# alone still crashes on Windows). The official 0.7.2 installer
# predates it: two state restores ~40 ms apart on a fresh instance destroy the convolution engine being put online,
# and the next run() reads freed memory (0xC0000005 in Convolver::run, measured 2026-12-21). Linked statically like
# the official build: the dll needs only system DLLs
[ -d zconvo/.git ] || git clone -q "$ZC_GIT" zconvo
git -C zconvo fetch -q origin && git -C zconvo checkout -q -f "$ZC_REV" && git -C zconvo clean -qfdx
git -C zconvo apply "$HERE/zconvo-retired-engines.patch"
make -C zconvo -j"$(nproc)" XWIN=x86_64-w64-mingw32 STRIP=strip PKG_CONFIG="pkg-config --static" \
  LV2LDFLAGS="-static -Wl,--as-needed" LDFLAGS=-static >/dev/null
rm -rf "$OUT/zeroconvo.lv2" && cp -r zconvo/build "$OUT/zeroconvo.lv2"
printf '%s' "x42/zconvo.lv2 $ZC_REV + zconvo-retired-engines.patch" > "$OUT/zeroconvo.lv2/golem-build.txt"

# sfizz : the bundle inside the official Inno Setup installer, plus the controllers.ttl its build generates.
# The installer and the folder it is extracted to must not share a stem: MSYS2 (like Cygwin) resolves "sfizz" to
# "sfizz.exe" when no "sfizz" exists, so `rm -rf sfizz` deleted the installer on a clean machine (first CI build,
# 2026-11-29: innoextract "Could not open file").
fetch "$SFIZZ_URL" "$SFIZZ_SHA" sfizz-setup.exe
rm -rf sfizz-x && innoextract -s -d sfizz-x sfizz-setup.exe
b=$(find sfizz-x -type d -name sfizz.lv2 | head -1); [ -n "$b" ] || { echo "sfizz.lv2 not in the installer" >&2; exit 1; }
rm -rf "$OUT/sfizz.lv2" && cp -r "$b" "$OUT/"
python "$HERE/sfizz_controllers_ttl.py" "$OUT/sfizz.lv2/controllers.ttl" >/dev/null

# setBfree : rebuilt from its sources with the state-save fix (the x42 Windows build crashes the engine)
[ -d setBfree/.git ] || git clone -q "$SETBFREE_GIT" setBfree
git -C setBfree fetch -q origin && git -C setBfree checkout -q -f "$SETBFREE_REV" && git -C setBfree clean -qfdx
git -C setBfree apply "$HERE/setbfree-state-nul.patch"
make -C setBfree -j"$(nproc)" MOD=1 XWIN=x86_64-w64-mingw32 >/dev/null
rm -rf "$OUT/b_synth.lv2" && mkdir "$OUT/b_synth.lv2"
cp setBfree/b_synth/{b_synth.dll,b_synth.ttl,manifest.ttl,modgui.ttl} "$OUT/b_synth.lv2/"

for b in neural_amp_modeler zeroconvo sfizz b_synth; do test -f "$OUT/$b.lv2/manifest.ttl" || { echo "$b.lv2 incomplete" >&2; exit 1; }; done
echo "engine LV2 plugins -> $OUT: $(ls "$OUT" | tr '\n' ' ')"
