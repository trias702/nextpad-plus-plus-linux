#!/bin/bash
# make-local-deb.sh — build a local Nextpad++ .deb that swaps ONLY the app
# binary into the official release package, with every check that past
# surprises call for. Run from the source tree's root:
#
#   tools/make-local-deb.sh <official.deb> <version-suffix>
#   e.g. tools/make-local-deb.sh ../Nextpad++v1.1.2.1_arm64.deb lastfocus5
#
# Why each step exists (2026-12-01/02 incidents):
# - The public source tags lag the releases; build from the source that
#   matches the official package (see NOTES at the end).
# - scintilla/ is the public bugaevc/scintilla clone, used for HEADERS ONLY;
#   the official patched libscintilla.so is linked and shipped. Its headers
#   must agree with the patched lib: KEYWORDSET_MAX 30 (patch 0007; 8 made
#   every User Defined Language segfault) and the patch-0018 export
#   scintilla_view_command_for_key must be declared (an undeclared function
#   is a silent int-return guess on aarch64).
# - The binary must come from `cmake --install` (DESTDIR), never from the
#   build tree: the build-tree binary's RUNPATH points into this checkout
#   plus an empty (= current directory) entry.
# - Build with the compiler's default diagnostics: no -Wno-error relaxations,
#   so implicit declarations / int-conversion / incompatible pointers fail.
set -euo pipefail
export LC_ALL=C   # one collation for every sort/comm below

OFFICIAL_DEB=$(realpath "${1:?official .deb}")
SUFFIX=${2:?version suffix, e.g. lastfocus5}
SRC=$(pwd)
[ -f "$SRC/CMakeLists.txt" ] && [ -d "$SRC/src" ] || { echo "run from the source root" >&2; exit 1; }
LIBXML_PC=${LIBXML_PC:-$HOME/.cache/npp-libxml2-static/2.12.10-$(uname -m)/lib/pkgconfig}
MULTIARCH=$(gcc -print-multiarch)   # aarch64-linux-gnu, x86_64-linux-gnu, ...
JOBS=${NPP_JOBS:-$(( $(nproc) > 12 ? 12 : $(nproc) ))}
fail() { echo "FAIL: $*" >&2; exit 1; }
step() { echo "── $*"; }

WORK=$(mktemp -d /tmp/npp-localdeb-XXXXXX)
trap 'rm -rf "$WORK"' EXIT
step "work dir $WORK"

# 1. Official package: its lib must be the one we link against.
dpkg-deb -x "$OFFICIAL_DEB" "$WORK/official"
dpkg-deb -e "$OFFICIAL_DEB" "$WORK/official/DEBIAN"
OFF_LIB="$WORK/official/usr/lib/nextpad-plus-plus/libscintilla.so"
[ -f "$OFF_LIB" ] || fail "official .deb has no libscintilla.so"
mkdir -p "$SRC/scintilla/bin"
if ! cmp -s "$OFF_LIB" "$SRC/scintilla/bin/libscintilla.so"; then
    step "copying the official libscintilla.so into scintilla/bin"
    cp "$OFF_LIB" "$SRC/scintilla/bin/libscintilla.so"
fi

# 2. Public Scintilla headers -> patched-lib reality (idempotent).
SCI_H="$SRC/scintilla/include/Scintilla.h"
VIEW_H="$SRC/scintilla/gtk4/ScintillaView.h"
sed -i 's/^#define KEYWORDSET_MAX 8$/#define KEYWORDSET_MAX 30/' "$SCI_H"
grep -q '^#define KEYWORDSET_MAX 30$' "$SCI_H" || fail "KEYWORDSET_MAX is not 30 in $SCI_H"
if ! grep -q 'scintilla_view_command_for_key' "$VIEW_H"; then
    sed -i 's|^G_END_DECLS|/* Exported by the official patched libscintilla.so (gtk4 patch 0018);\n * absent from the public header. Signature verified by disassembly. */\nint scintilla_view_command_for_key(ScintillaView *view, guint keyval, GdkModifierType state) SCINTILLA_NOEXCEPT;\n\nG_END_DECLS|' "$VIEW_H"
fi
grep -q 'int scintilla_view_command_for_key(ScintillaView' "$VIEW_H" || fail "command_for_key not declared"
# ScintillaView.h includes generated headers that only the Scintilla makefile
# writes (a fresh clone lacks them; the official lib is used, so `make shared`
# never runs).
make -s -C "$SRC/scintilla/gtk4" ScintillaEnums.h scintilla-marshal.h > /dev/null \
    || fail "could not generate the Scintilla GObject headers"
# Any other symbol the official app imports from the lib must be declared too.
for sym in $(nm -D --undefined-only "$WORK/official/usr/bin/Nextpad++" | awk '{print $2}' | sed 's/@.*//' | sort -u); do
    if nm -D --defined-only "$OFF_LIB" | awk '{print $3}' | grep -qx "$sym"; then
        grep -rqw "$sym" "$SRC/scintilla/include" "$SRC/scintilla/gtk4"/*.h "$SRC/src" \
            || echo "   note: official app uses lib export '$sym' that nothing here declares"
    fi
done

# 3. Fresh configure + build with default (strict) diagnostics.
step "configure + build (-j$JOBS)"
PKG_CONFIG_PATH="$LIBXML_PC" cmake -B "$WORK/build" -S "$SRC" \
    -DCMAKE_BUILD_TYPE=Release \
    -DNPP_RES_DIR=/usr/share/nextpad-plus-plus \
    -DCMAKE_INSTALL_PREFIX=/usr > "$WORK/configure.log"
cmake --build "$WORK/build" -j"$JOBS" > "$WORK/build.log" 2>&1 \
    || { grep -E 'error' "$WORK/build.log" | head -20; fail "build failed (log kept? no: see errors above)"; }
grep -v 'Wdeprecated-declarations' "$WORK/build.log" | grep -E 'warning:' | sort -u | head -20 \
    | sed 's/^/   warning: /' || true

# 4. Stage via cmake --install (rewrites RUNPATH to $ORIGIN/../lib/...).
DESTDIR="$WORK/stage" cmake --install "$WORK/build" > /dev/null
BIN="$WORK/stage/usr/bin/Nextpad++"
RP=$(readelf -d "$BIN" | sed -n 's/.*(RUNPATH).*\[\(.*\)\]/\1/p')
[ "$RP" = '$ORIGIN/../lib/nextpad-plus-plus' ] || fail "RUNPATH is '$RP'"
cmp -s "$WORK/stage/usr/lib/nextpad-plus-plus/libscintilla.so" "$OFF_LIB" || fail "staged lib is not the official one"

readelf -d "$BIN" | grep -q 'NEEDED.*\[libX11\.so' \
    || fail "binary does not link libX11 (install libx11-dev: X11 features were compiled out)"

# 5. Every undefined symbol must be defined by a NEEDED library.
step "checking symbol resolution"
DEFS="$WORK/defs.txt"; : > "$DEFS"
for lib in $(readelf -d "$BIN" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'); do
    p=$OFF_LIB
    [ "$lib" = libscintilla.so ] || p=$(/usr/bin/python3 -I -c 'import ctypes.util,sys,glob
n,m=sys.argv[1],sys.argv[2]; c=glob.glob("/usr/lib/"+m+"/"+n)+glob.glob("/lib/"+m+"/"+n)
print(c[0] if c else "")' "$lib" "$MULTIARCH")
    [ -n "$p" ] || fail "cannot locate NEEDED $lib"
    nm -D --defined-only "$p" | awk '{print $3}' | sed 's/@.*//' >> "$DEFS"
done
sort -u "$DEFS" -o "$DEFS"
MISSING=$(nm -D --undefined-only "$BIN" | awk '$1=="U"{print $2}' | sed 's/@.*//' | sort -u | LC_ALL=C comm -23 - <(LC_ALL=C sort -u "$DEFS") || true)
[ -z "$MISSING" ] || fail "unresolved symbols: $MISSING"

# 6. Smoke test in an isolated sandbox (private bus + broadway, throwaway HOME).
step "smoke tests"
SB="$WORK/sandbox"; mkdir -p "$SB/home" "$SB/run"; chmod 700 "$SB/run"
printf '# Title\n\nSome *markdown* with `code`.\n\n- a\n- b\n' > "$SB/t.md"
printf 'plain text line\nsecond line\n' > "$SB/t.txt"
printf 'def f(x):\n    return x * 2\n' > "$SB/t.py"
printf '{ "a": [1, 2, 3] }\n' > "$SB/t.json"
printf '<root><a b="1"/></root>\n' > "$SB/t.xml"
DISP=:$(( 40 + RANDOM % 20 ))
run_app() {  # $1 = file
    env -i PATH=/usr/bin:/bin HOME="$SB/home" XDG_RUNTIME_DIR="$SB/run" \
        XDG_CONFIG_HOME="$SB/home/.config" XDG_DATA_HOME="$SB/home/.local/share" \
        XDG_CACHE_HOME="$SB/home/.cache" GDK_BACKEND=broadway BROADWAY_DISPLAY=$DISP \
        NPP_PREFS_DEBUG=1 LD_LIBRARY_PATH="$WORK/stage/usr/lib/nextpad-plus-plus" \
        dbus-run-session -- timeout 8 "$BIN" -multiInst -nosession "$1" > "$SB/log" 2>&1
}
env -i PATH=/usr/bin:/bin HOME="$SB/home" XDG_RUNTIME_DIR="$SB/run" \
    gtk4-broadwayd $DISP > /dev/null 2>&1 & BWPID=$!   # socket lives in XDG_RUNTIME_DIR
sleep 1
for f in t.md t.txt t.py t.json t.xml; do
    set +e; run_app "$SB/$f"; rc=$?; set -e
    [ $rc -eq 124 ] || { kill $BWPID 2>/dev/null; tail -20 "$SB/log"; fail "$f: exit $rc (expected to keep running until the 8 s timeout)"; }
    grep -q 'vspace=1 ' "$SB/log" || { kill $BWPID 2>/dev/null; grep '\[prefs\]' "$SB/log" | head -3; fail "$f: virtual space is not rect-only (vspace=1) by default"; }
    if grep -E 'CRITICAL|Segmentation' "$SB/log" | grep -q .; then
        echo "   note: $f logged:"; grep -E 'CRITICAL|Segmentation' "$SB/log" | sort -u | head -5 | sed 's/^/     /'
    fi
    echo "   $f ok"
done
kill $BWPID 2>/dev/null; wait $BWPID 2>/dev/null || true

# 7. Repack the official .deb: swap only the binary and the .desktop file.
step "repacking"
PKG="$WORK/official"
install -m755 "$BIN" "$PKG/usr/bin/Nextpad++"
install -m644 "$SRC/packaging/nextpad-plus-plus.desktop" "$PKG/usr/share/applications/org.nextpad.NextpadPP.desktop"
OFF_VER=$(sed -n 's/^Version: //p' "$PKG/DEBIAN/control")
VER="${OFF_VER}+${SUFFIX}"
sed -i "s/^Version: .*/Version: $VER/" "$PKG/DEBIAN/control"
( cd "$PKG" && find . -path ./DEBIAN -prune -o -type f -print0 | sort -z | xargs -0 md5sum | sed 's#  \./#  #' > DEBIAN/md5sums )
ARCH=$(sed -n 's/^Architecture: //p' "$PKG/DEBIAN/control")
OUT="$SRC/Nextpad++v${VER}_${ARCH}.deb"
dpkg-deb --root-owner-group -Zxz --build "$PKG" "$OUT" > /dev/null
dpkg-deb -c "$OUT" > "$WORK/contents.txt"
grep -q './usr/bin/Nextpad++$' "$WORK/contents.txt" || fail "package lacks the binary"
mkdir "$WORK/verify" && dpkg-deb -x "$OUT" "$WORK/verify"
cmp -s "$WORK/verify/usr/bin/Nextpad++" "$BIN" || fail "packaged binary differs from the tested one"
[ "$(readelf -d "$WORK/verify/usr/bin/Nextpad++" | sed -n 's/.*(RUNPATH).*\[\(.*\)\]/\1/p')" = '$ORIGIN/../lib/nextpad-plus-plus' ] \
    || fail "packaged binary RUNPATH wrong"
step "built $OUT"
echo "   source: $(git -C "$SRC" describe --always --dirty) on $(git -C "$SRC" rev-parse --abbrev-ref HEAD)"
