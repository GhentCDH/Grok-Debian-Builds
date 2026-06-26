#!/usr/bin/env bash
#
# Local build driver. Builds Grok binaries for every distro in distros.json
# using the shared Dockerfile, dropping tarballs into ./dist.
#
# Usage:
#   ./build.sh [GROK_REF] [LABEL_FILTER]
#
#   GROK_REF       Grok git tag to build (default: latest GitHub release).
#   LABEL_FILTER   Build only the distro whose label matches (e.g. debian-bookworm).
#
# Examples:
#   ./build.sh                         # latest release, all distros
#   ./build.sh v20.3.5                 # specific tag, all distros
#   ./build.sh v20.3.5 debian-bookworm # specific tag, one distro (handy for testing)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

GROK_REF="${1:-}"
FILTER="${2:-}"

command -v jq >/dev/null    || { echo "ERROR: jq is required"; exit 1; }
command -v docker >/dev/null || { echo "ERROR: docker is required"; exit 1; }

if [ -z "$GROK_REF" ]; then
  echo "Resolving latest Grok release tag..."
  GROK_REF="$(curl -fsSL https://api.github.com/repos/GrokImageCompression/grok/releases/latest \
    | jq -r '.tag_name')"
fi
[ -n "$GROK_REF" ] && [ "$GROK_REF" != "null" ] || { echo "ERROR: could not determine Grok ref"; exit 1; }
echo "Building Grok ${GROK_REF}"

mkdir -p dist

count="$(jq 'length' distros.json)"
built=0
for i in $(seq 0 $((count - 1))); do
  label="$(jq -r ".[$i].label" distros.json)"
  [ -z "$FILTER" ] || [ "$FILTER" = "$label" ] || continue

  base="$(jq -r ".[$i].base" distros.json)"
  cc="$(jq -r ".[$i].cc" distros.json)"
  cxx="$(jq -r ".[$i].cxx" distros.json)"
  extra="$(jq -r ".[$i].extra_pkgs" distros.json)"

  echo
  echo "=== Building ${label} (${base}) ==="
  docker buildx build \
    --output type=local,dest=./dist \
    --build-arg BASE_IMAGE="$base" \
    --build-arg GROK_REF="$GROK_REF" \
    --build-arg CC="$cc" \
    --build-arg CXX="$cxx" \
    --build-arg EXTRA_PKGS="$extra" \
    --build-arg DIST_LABEL="$label" \
    .
  built=$((built + 1))
done

[ "$built" -gt 0 ] || { echo "ERROR: no distro matched filter '${FILTER}'"; exit 1; }

echo
echo "Done. Artifacts in ./dist:"
ls -la dist/*.tar.gz
