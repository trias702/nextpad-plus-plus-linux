#!/bin/bash
# setup-local.sh — rebuild the locally customised Nextpad++ and the patched
# ComparePlus plugin on a fresh Debian/Ubuntu machine. See LOCAL-SETUP.md.
#
#   curl -fsSLO https://raw.githubusercontent.com/trias702/nextpad-plus-plus-linux/local/main-lastfocus/tools/setup-local.sh
#   bash setup-local.sh [options]
#
# What it does, in order:
#   1. checks the build tools and libraries; if any are missing it prints the
#      one `sudo apt install ...` line to run and stops;
#   2. clones (or fast-forwards) the two forks into --dir (default ~/github);
#   3. downloads the official 1.1.2.1 .deb for this CPU and checks it against
#      the release's SHA256SUMS;
#   4. clones the public Scintilla source (headers only) at a pinned commit;
#   5. builds the static libxml2 and the Nextpad++ .deb (tools/make-local-deb.sh,
#      which runs its own sandboxed smoke tests);
#   6. builds the patched ComparePlus and checks the built Nextpad++ loads it
#      (in a sandbox; your real settings are not touched);
#   7. only with --install-plugin: installs that plugin into your Nextpad++
#      plugins folder (the existing one is backed up first);
#   8. only with --mime: makes Nextpad++ the default app for text, JSON, YAML
#      and XML (~/.config/mimeapps.list is backed up first).
#
# It never uses sudo and never installs the .deb itself: it prints the
# command for that. Without --install-plugin / --mime it writes nothing
# outside --dir, ~/.cache/npp-libxml2-static and its own temp dirs.
set -euo pipefail
export LC_ALL=C

NPP_REPO=${NPP_REPO:-https://github.com/trias702/nextpad-plus-plus-linux.git}
NPP_BRANCH=${NPP_BRANCH:-local/main-lastfocus}
CP_REPO=${CP_REPO:-https://github.com/trias702/ComparePlus.linux.git}
CP_BRANCH=${CP_BRANCH:-fix/clear-on-files-match}
SCI_REPO=https://github.com/bugaevc/scintilla.git
SCI_COMMIT=3ba9b8f09851b60180ce57ee908c6eb57c751368   # gtk4 branch, 2025-11-14
OFFICIAL_TAG=v1.1.2.1
OFFICIAL_URL=https://github.com/nextpad-plus-plus/nextpad-plus-plus-linux/releases/download/$OFFICIAL_TAG

DIR=$HOME/github
SUFFIX=local
INSTALL_PLUGIN=0
SET_MIME=0
usage() {
    sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'
    cat <<EOF
Options:
  --dir DIR          where the repositories go (default: ~/github)
  --suffix NAME      package version suffix: 1.1.2.1+NAME (default: local)
  --install-plugin   install the patched ComparePlus into your plugins folder
  --mime             make Nextpad++ the default for text/JSON/YAML/XML files
  -h, --help         this text
EOF
}
while [ $# -gt 0 ]; do
    case $1 in
        --dir) DIR=${2:?}; shift 2 ;;
        --suffix) SUFFIX=${2:?}; shift 2 ;;
        --install-plugin) INSTALL_PLUGIN=1; shift ;;
        --mime) SET_MIME=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
    esac
done

fail() { echo "FAIL: $*" >&2; exit 1; }
step() { echo; echo "=== $*"; }
STAMP=$(date +%Y-%m-%d-%H%M%S)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/npp-setup-XXXXXX")
BWPID=
cleanup() { [ -n "$BWPID" ] && kill "$BWPID" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

# ── 1. prerequisites ────────────────────────────────────────────────────────
step "1/8 checking prerequisites"
command -v dpkg >/dev/null || fail "this script supports Debian/Ubuntu (dpkg) only"
ARCH=$(dpkg --print-architecture)
case $ARCH in amd64|arm64|armhf|i386) ;; *) fail "no official .deb for $ARCH" ;; esac
MISSING=()
need_cmd() { command -v "$1" >/dev/null 2>&1 || MISSING+=("$2"); }
need_pc()  { pkg-config --exists "$1" 2>/dev/null || MISSING+=("$2"); }
need_cmd gcc build-essential;  need_cmd g++ build-essential;  need_cmd make build-essential
need_cmd cmake cmake;          need_cmd pkg-config pkg-config; need_cmd git git
need_cmd curl curl;            need_cmd xz xz-utils;           need_cmd rsync rsync
need_cmd glib-mkenums libglib2.0-dev-bin
need_cmd gtk4-broadwayd libgtk-4-bin
need_cmd dbus-run-session dbus-daemon
need_cmd gdbus libglib2.0-bin
[ -x /usr/bin/python3 ] || MISSING+=(python3)
if command -v pkg-config >/dev/null; then
    need_pc gtk4 libgtk-4-dev;          need_pc uchardet libuchardet-dev
    need_pc x11 libx11-dev;             need_pc json-glib-1.0 libjson-glib-dev
fi
if [ ${#MISSING[@]} -gt 0 ]; then
    echo "Missing build dependencies. Run this, then rerun the script:"
    echo
    echo "    sudo apt install $(printf '%s\n' "${MISSING[@]}" | sort -u | tr '\n' ' ')"
    exit 1
fi
echo "all present (arch $ARCH)"

# ── 2. repositories ─────────────────────────────────────────────────────────
# Existing clones are only fast-forwarded, and never if they have local edits.
sync_repo() {  # url branch dest
    local url=$1 br=$2 dest=$3
    if [ -d "$dest/.git" ]; then
        git -C "$dest" diff --quiet && git -C "$dest" diff --cached --quiet \
            || fail "$dest has uncommitted changes; commit or stash them first"
        git -C "$dest" fetch -q "$url" "$br"
        if [ "$(git -C "$dest" rev-parse --abbrev-ref HEAD)" != "$br" ]; then
            git -C "$dest" rev-parse -q --verify "refs/heads/$br" >/dev/null \
                && git -C "$dest" switch -q "$br" \
                || git -C "$dest" switch -q -c "$br" FETCH_HEAD
        fi
        git -C "$dest" merge -q --ff-only FETCH_HEAD \
            || fail "$dest: $br has diverged from $url; sort it out by hand"
    elif [ -e "$dest" ]; then
        fail "$dest exists but is not a git clone"
    else
        git clone -q -b "$br" "$url" "$dest"
    fi
    echo "$(basename "$dest"): $br @ $(git -C "$dest" rev-parse --short HEAD)"
}
step "2/8 repositories in $DIR"
mkdir -p "$DIR"
NPP=$DIR/nextpad-plus-plus-linux
CP=$DIR/ComparePlus.linux
sync_repo "$NPP_REPO" "$NPP_BRANCH" "$NPP"
sync_repo "$CP_REPO" "$CP_BRANCH" "$CP"

# ── 3. official package ─────────────────────────────────────────────────────
step "3/8 official Nextpad++ ${OFFICIAL_TAG#v} package"
DEB_NAME="Nextpad++${OFFICIAL_TAG}_${ARCH}.deb"
OFFICIAL_DEB=$NPP/$DEB_NAME
curl -fsSL "$OFFICIAL_URL/SHA256SUMS" -o "$TMP/SHA256SUMS"
WANT=$(awk -v f="$DEB_NAME" '$2==f {print $1}' "$TMP/SHA256SUMS")
[ -n "$WANT" ] || fail "$DEB_NAME is not listed in the release's SHA256SUMS"
if [ ! -f "$OFFICIAL_DEB" ] || [ "$(sha256sum < "$OFFICIAL_DEB" | cut -d' ' -f1)" != "$WANT" ]; then
    curl -fL# "$OFFICIAL_URL/$DEB_NAME" -o "$TMP/$DEB_NAME"
    [ "$(sha256sum < "$TMP/$DEB_NAME" | cut -d' ' -f1)" = "$WANT" ] || fail "checksum mismatch for $DEB_NAME"
    mv "$TMP/$DEB_NAME" "$OFFICIAL_DEB"
fi
echo "$DEB_NAME verified"

# ── 4. Scintilla headers ────────────────────────────────────────────────────
step "4/8 Scintilla source (headers only)"
if [ ! -d "$NPP/scintilla/.git" ]; then
    git clone -q "$SCI_REPO" "$NPP/scintilla"
    git -C "$NPP/scintilla" checkout -q "$SCI_COMMIT"
fi
HEAD_SCI=$(git -C "$NPP/scintilla" rev-parse HEAD)
[ "$HEAD_SCI" = "$SCI_COMMIT" ] || echo "note: scintilla/ is at $HEAD_SCI, not the tested $SCI_COMMIT"
echo "scintilla @ ${HEAD_SCI:0:7}"

# ── 5. Nextpad++ package ────────────────────────────────────────────────────
step "5/8 building Nextpad++ (several minutes)"
LIBXML_PREFIX=$("$NPP/tools/build-libxml2-static.sh")
( cd "$NPP" && LIBXML_PC="$LIBXML_PREFIX/lib/pkgconfig" tools/make-local-deb.sh "$OFFICIAL_DEB" "$SUFFIX" )
VERSION=$(dpkg-deb -f "$OFFICIAL_DEB" Version)+$SUFFIX
OUT_DEB="$NPP/Nextpad++v${VERSION}_${ARCH}.deb"
[ -f "$OUT_DEB" ] || fail "expected $OUT_DEB"

# ── 6. ComparePlus ──────────────────────────────────────────────────────────
step "6/8 building ComparePlus"
# Its CMakeLists expects the Nextpad++ source at ../../nextpad-plus-plus-gtk4,
# and its install target writes straight into ~/.local/share, so build a copy
# in a private layout and install into a staging folder only.
mkdir -p "$TMP/cp/a/b"
rsync -a --exclude .git "$CP/" "$TMP/cp/a/b/ComparePlus.linux/"
ln -s "$NPP" "$TMP/cp/a/nextpad-plus-plus-gtk4"
cmake -S "$TMP/cp/a/b/ComparePlus.linux" -B "$TMP/cp/build" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_SKIP_RPATH=ON -DCOMPAREPLUS_INSTALL_DIR="$TMP/cp/stage/ComparePlus" > "$TMP/cp/configure.log" \
    || { tail -20 "$TMP/cp/configure.log"; fail "ComparePlus configure failed"; }
cmake --build "$TMP/cp/build" -j"$(nproc)" > "$TMP/cp/build.log" 2>&1 \
    || { grep -E 'error' "$TMP/cp/build.log" | head -20; fail "ComparePlus build failed"; }
cmake --install "$TMP/cp/build" > /dev/null
SO="$TMP/cp/stage/ComparePlus/ComparePlus.so"
[ -f "$SO" ] || fail "ComparePlus.so was not staged"
! readelf -d "$SO" | grep -qE 'RPATH|RUNPATH' || fail "ComparePlus.so has an RPATH/RUNPATH"
for sym in getName getFuncsArray beNotified messageProc isUnicode setInfo; do
    nm -D --defined-only "$SO" | awk '{print $3}' | grep -qx "$sym" || fail "ComparePlus.so lacks export $sym"
done
PLUGIN_OUT="$CP/dist-local/ComparePlus"
rm -rf "$PLUGIN_OUT.new"; mkdir -p "$(dirname "$PLUGIN_OUT")"
cp -a "$TMP/cp/stage/ComparePlus" "$PLUGIN_OUT.new"
rm -rf "$PLUGIN_OUT"; mv "$PLUGIN_OUT.new" "$PLUGIN_OUT"
grep -qxF 'dist-local/' "$CP/.git/info/exclude" 2>/dev/null || echo 'dist-local/' >> "$CP/.git/info/exclude"

# Load test: the new Nextpad++ + the new plugin, in a throwaway home.
SB="$TMP/sandbox"; mkdir -p "$SB/home/.local/share/nextpad++/plugins" "$SB/run" "$SB/pkg"; chmod 700 "$SB/run"
dpkg-deb -x "$OUT_DEB" "$SB/pkg"
cp -a "$PLUGIN_OUT" "$SB/home/.local/share/nextpad++/plugins/"
printf 'same\n' > "$SB/a.txt"
SBENV=(env -i PATH=/usr/bin:/bin HOME="$SB/home" XDG_RUNTIME_DIR="$SB/run"
       XDG_CONFIG_HOME="$SB/home/.config" XDG_DATA_HOME="$SB/home/.local/share"
       XDG_CACHE_HOME="$SB/home/.cache")
DISP=:$(( 60 + RANDOM % 30 ))
"${SBENV[@]}" gtk4-broadwayd "$DISP" > /dev/null 2>&1 & BWPID=$!
sleep 1
set +e
"${SBENV[@]}" GDK_BACKEND=broadway BROADWAY_DISPLAY="$DISP" \
    dbus-run-session -- timeout 10 "$SB/pkg/usr/bin/Nextpad++" -multiInst -nosession "$SB/a.txt" > "$SB/log" 2>&1
rc=$?
set -e
kill "$BWPID" 2>/dev/null; wait "$BWPID" 2>/dev/null || true; BWPID=
[ $rc -eq 124 ] || { tail -20 "$SB/log"; fail "Nextpad++ with the plugin exited early (rc $rc)"; }
grep -q "plugin: loaded 'ComparePlus'" "$SB/log" || { grep -i plugin "$SB/log"; fail "Nextpad++ did not load the built ComparePlus"; }
echo "ComparePlus built and loads: $PLUGIN_OUT"

# ── 7. plugin install (opt-in) ──────────────────────────────────────────────
step "7/8 ComparePlus install"
NPP_DATA="${XDG_DATA_HOME:-$HOME/.local/share}/nextpad++"
DEST="$NPP_DATA/plugins/ComparePlus"
if [ $INSTALL_PLUGIN = 1 ]; then
    pgrep -x 'Nextpad++' > /dev/null && fail "close Nextpad++ first, then rerun with --install-plugin"
    mkdir -p "$NPP_DATA/plugins"
    if [ -e "$DEST" ]; then
        # Outside plugins/, so Nextpad++ never loads the backup as a plugin.
        cp -a "$DEST" "$NPP_DATA/ComparePlus.plugin.bak-$STAMP"
        echo "backed up the existing plugin to $NPP_DATA/ComparePlus.plugin.bak-$STAMP"
    fi
    cp -a "$PLUGIN_OUT" "$DEST.new"
    rm -rf "$DEST"; mv "$DEST.new" "$DEST"
    echo "installed into $DEST (settings in plugins/Config are untouched)"
else
    echo "skipped (use --install-plugin); built plugin is in $PLUGIN_OUT"
fi

# ── 8. default apps (opt-in) ────────────────────────────────────────────────
step "8/8 default applications"
if [ $SET_MIME = 1 ]; then
    MIMEAPPS="${XDG_CONFIG_HOME:-$HOME/.config}/mimeapps.list"
    mkdir -p "$(dirname "$MIMEAPPS")"
    [ -f "$MIMEAPPS" ] && cp -p "$MIMEAPPS" "$MIMEAPPS.bak-$STAMP" && echo "backed up $MIMEAPPS"
    /usr/bin/python3 -I - "$MIMEAPPS" <<'PY'
import configparser, sys
path = sys.argv[1]
app = "org.nextpad.NextpadPP.desktop"
types = ["text/plain", "application/json", "application/schema+json",
         "application/yaml", "application/x-yaml", "text/yaml", "text/x-yaml",
         "application/xml", "text/xml"]
cp = configparser.ConfigParser(interpolation=None, delimiters=("=",))
cp.optionxform = str
cp.read(path)
if not cp.has_section("Default Applications"):
    cp.add_section("Default Applications")
for t in types:
    cp.set("Default Applications", t, app)
with open(path, "w") as f:
    cp.write(f, space_around_delimiters=False)
print("Nextpad++ is now the default for: " + ", ".join(types))
PY
else
    echo "skipped (use --mime)"
fi

echo
echo "=== done"
echo "Install Nextpad++ with:"
echo
echo "    sudo apt install --allow-downgrades '$OUT_DEB'"
echo
echo "To carry your settings over, copy ~/.local/share/nextpad++ from the old"
echo "machine BEFORE the first launch (see LOCAL-SETUP.md)."
