#!/usr/bin/env bash
#
# install.sh - install Grok JPEG 2000 binaries for the current distro via symlinks.
#
# Detects the running distribution, fetches the matching release tarball (or uses an
# already-built one from ./dist), unpacks it, and symlinks the grk_* tools onto PATH.
#
# The shared libraries are NOT installed separately. The binaries carry an RPATH of
# $ORIGIN/../lib, and Linux resolves $ORIGIN from the *real* binary path (symlinks
# followed), so a symlink -> <tree>/bin/grk_compress still finds <tree>/lib. We only
# symlink the binaries; lib/ just stays in the unpacked tree.
#
# Usage:
#   ./install.sh [options]
#
# Options:
#   --global         System-wide: unpack to /opt/grok/<version>, symlink into
#                    /usr/local/bin (uses sudo). Default: per-user install into
#                    ./dist + ~/.local/bin (no sudo).
#   --from-dist      Install an already-built tarball from ./dist (offline / dev)
#                    instead of downloading.
#   --version <tag>  Install a specific version (e.g. v20.3.5 or grok-v20.3.5).
#                    Default: the latest release.
#   --bindir <dir>   Override the symlink target directory.
#   --label <label>  Override distro detection. One of:
#                    debian-bookworm debian-trixie ubuntu-24.04 ubuntu-26.04
#   --uninstall      Remove the grk_* symlinks and the unpacked tree.
#   -h, --help       Show this help.
#
# Release source: $GROK_RELEASE_REPO (default: GhentCDH/Grok-Debian-Builds).
# Requires: curl, tar (jq is used only if present).

set -euo pipefail

DEFAULT_REPO="GhentCDH/Grok-Debian-Builds"
REPO="${GROK_RELEASE_REPO:-$DEFAULT_REPO}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Supported distro labels. Keep in sync with distros.json.
VALID_LABELS="debian-bookworm debian-trixie ubuntu-24.04 ubuntu-26.04"

usage() { sed -n '3,33p' "$0" | sed 's/^# \{0,1\}//'; }

# --- args ---
GLOBAL=0; FROM_DIST=0; UNINSTALL=0; VERSION=""; BINDIR=""; LABEL=""
while [ $# -gt 0 ]; do
  case "$1" in
    --global)      GLOBAL=1 ;;
    --from-dist)   FROM_DIST=1 ;;
    --uninstall)   UNINSTALL=1 ;;
    --version)     VERSION="${2:?--version needs a value}"; shift ;;
    --version=*)   VERSION="${1#*=}" ;;
    --bindir)      BINDIR="${2:?--bindir needs a value}"; shift ;;
    --bindir=*)    BINDIR="${1#*=}" ;;
    --label)       LABEL="${2:?--label needs a value}"; shift ;;
    --label=*)     LABEL="${1#*=}" ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
  shift
done

command -v tar >/dev/null || { echo "ERROR: tar is required"; exit 1; }
# curl is only needed for the download path (checked below, not for --from-dist).

# --- distro detection ---
osr() { [ -r /etc/os-release ] && grep -E "^$1=" /etc/os-release | head -1 | cut -d= -f2- | tr -d '"'; }
detect_label() {
  local id vid code
  id="$(osr ID)"; vid="$(osr VERSION_ID)"; code="$(osr VERSION_CODENAME)"
  case "$id" in
    debian) case "${code:-$vid}" in bookworm|12) echo debian-bookworm;; trixie|13) echo debian-trixie;; esac ;;
    ubuntu) case "$vid" in 24.04) echo ubuntu-24.04;; 26.04) echo ubuntu-26.04;; esac ;;
  esac
}

[ -n "$LABEL" ] || LABEL="$(detect_label || true)"
if [ -z "$LABEL" ]; then
  echo "ERROR: could not map this system to a supported distro." >&2
  echo "Supported labels: $VALID_LABELS" >&2
  echo "Override with: --label <label>" >&2
  exit 1
fi
case " $VALID_LABELS " in *" $LABEL "*) ;; *) echo "ERROR: unknown label '$LABEL'. Supported: $VALID_LABELS" >&2; exit 1 ;; esac

# --- target locations ---
if [ "$GLOBAL" -eq 1 ]; then
  TREE_PARENT="/opt/grok"
  DEFAULT_BINDIR="/usr/local/bin"
  SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"
else
  TREE_PARENT="$SCRIPT_DIR/dist"
  DEFAULT_BINDIR="$HOME/.local/bin"
  SUDO=""
fi
BINDIR="${BINDIR:-$DEFAULT_BINDIR}"

# --- uninstall ---
if [ "$UNINSTALL" -eq 1 ]; then
  removed=0
  shopt -s nullglob
  for l in "$BINDIR"/grk_*; do
    [ -L "$l" ] || continue
    tgt="$(readlink -f "$l" 2>/dev/null || true)"
    case "$tgt" in "$TREE_PARENT"/*) $SUDO rm -f "$l"; echo "removed symlink: $l"; removed=1 ;; esac
  done
  for d in "$TREE_PARENT"/grok-*-"$LABEL"-amd64; do
    [ -d "$d" ] && { $SUDO rm -rf "$d"; echo "removed tree:    $d"; removed=1; }
  done
  shopt -u nullglob
  [ "$removed" -eq 1 ] && echo "Uninstalled ($LABEL)." || echo "Nothing to uninstall for $LABEL in $BINDIR / $TREE_PARENT."
  exit 0
fi

# --- resolve tag / locate tarball ---
normalize_tag() { case "$1" in grok-*) echo "$1";; v*) echo "grok-$1";; *) echo "grok-v$1";; esac; }

latest_tag() {
  local json; json="$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest")" || return 1
  if command -v jq >/dev/null; then printf '%s' "$json" | jq -r '.tag_name'
  else printf '%s' "$json" | grep -m1 '"tag_name"' | sed -E 's/.*"tag_name": *"([^"]+)".*/\1/'; fi
}

TMPDIR=""; cleanup() { [ -n "$TMPDIR" ] && rm -rf "$TMPDIR"; }; trap cleanup EXIT

if [ "$FROM_DIST" -eq 1 ]; then
  if [ -n "$VERSION" ]; then
    tag="$(normalize_tag "$VERSION")"; TARBALL="$SCRIPT_DIR/dist/${tag}-${LABEL}-amd64.tar.gz"
    [ -f "$TARBALL" ] || { echo "ERROR: $TARBALL not found (build it: ./build.sh ${VERSION} ${LABEL})"; exit 1; }
  else
    TARBALL="$(ls -t "$SCRIPT_DIR"/dist/grok-*-"$LABEL"-amd64.tar.gz 2>/dev/null | head -1 || true)"
    [ -n "$TARBALL" ] || { echo "ERROR: no dist/grok-*-${LABEL}-amd64.tar.gz (run ./build.sh)"; exit 1; }
  fi
  echo "Using local tarball: $TARBALL"
else
  command -v curl >/dev/null || { echo "ERROR: curl is required to download (use --from-dist for an offline install)"; exit 1; }
  if [ -n "$VERSION" ]; then tag="$(normalize_tag "$VERSION")"; else
    tag="$(latest_tag)" || { echo "ERROR: could not fetch latest release tag from $REPO"; exit 1; }
  fi
  [ -n "$tag" ] || { echo "ERROR: empty release tag"; exit 1; }
  asset="${tag}-${LABEL}-amd64.tar.gz"
  url="https://github.com/$REPO/releases/download/$tag/$asset"
  TMPDIR="$(mktemp -d)"; TARBALL="$TMPDIR/$asset"
  echo "Downloading $url"
  curl -fL --retry 3 -o "$TARBALL" "$url" || { echo "ERROR: download failed: $url"; exit 1; }
fi

STEM="$(basename "$TARBALL" .tar.gz)"
TREE="$TREE_PARENT/$STEM"

# --- unpack ---
echo "Unpacking to $TREE"
$SUDO mkdir -p "$TREE_PARENT"
$SUDO rm -rf "$TREE"
$SUDO mkdir -p "$TREE"
$SUDO tar -C "$TREE" -xzf "$TARBALL"
[ -x "$TREE/bin/grk_compress" ] || { echo "ERROR: extracted tree has no bin/grk_compress"; exit 1; }

# --- symlink binaries ---
$SUDO mkdir -p "$BINDIR"
for b in "$TREE"/bin/grk_*; do
  [ -e "$b" ] || continue
  $SUDO ln -sfn "$b" "$BINDIR/$(basename "$b")"
  echo "linked: $BINDIR/$(basename "$b") -> $b"
done

# --- verify ---
# Note: ldd the REAL binary path, not the symlink. `ldd <symlink>` computes $ORIGIN
# from the symlink's own directory and is misleading; actual execution (and ldd of the
# resolved path) uses the real binary dir, where $ORIGIN/../lib points at the bundled libs.
echo "Verifying..."
real_bin="$(readlink -f "$BINDIR/grk_compress")"
if command -v ldd >/dev/null && ldd "$real_bin" 2>/dev/null | grep -q "not found"; then
  echo "ERROR: unresolved shared libraries:" >&2
  ldd "$real_bin" | grep "not found" >&2
  exit 1
fi
# The real test: execute through the symlink (the kernel resolves it; $ORIGIN -> real dir).
if "$BINDIR/grk_compress" -h 2>&1 | grep -qi "grk_compress"; then
  echo "OK: grk_compress runs via the symlink and loads its bundled libraries."
else
  echo "WARN: grk_compress did not produce expected --help output." >&2
fi

# --- PATH advice for per-user installs ---
if [ "$GLOBAL" -eq 0 ]; then
  case ":$PATH:" in
    *":$BINDIR:"*) ;;
    *) echo; echo "NOTE: $BINDIR is not on your PATH. Add it with:";
       echo "  echo 'export PATH=\"$BINDIR:\$PATH\"' >> ~/.bashrc && . ~/.bashrc" ;;
  esac
fi

echo
echo "Installed Grok ($STEM)"
echo "  tree:     $TREE"
echo "  binaries: $BINDIR/grk_*"
uninstall_hint="--uninstall"; [ "$GLOBAL" -eq 1 ] && uninstall_hint="--global --uninstall"
echo "Uninstall with: $0 $uninstall_hint"
