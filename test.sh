#!/usr/bin/env bash
#
# Validate the built Grok tarballs against real sample images, per distro.
#
# For each built dist/grok-*-<label>-amd64.tar.gz, this runs test/validate.sh inside
# the matching distro container (same base image used to build it), converting the
# samplefile.com testset through the IIIF profiles and checking each output with
# jpylyzer + a grk_decompress roundtrip.
#
# Usage:
#   ./test.sh [LABEL_FILTER]
#
#   LABEL_FILTER   Validate only this distro (e.g. debian-bookworm).
#
# Run ./build.sh first so the tarballs exist in ./dist.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
FILTER="${1:-}"

command -v jq >/dev/null     || { echo "ERROR: jq is required"; exit 1; }
command -v docker >/dev/null || { echo "ERROR: docker is required"; exit 1; }

# Ensure the testset is present (idempotent).
"$SCRIPT_DIR/test/fetch-samples.sh"

overall=0
matched=0
count="$(jq 'length' distros.json)"
for i in $(seq 0 $((count - 1))); do
  label="$(jq -r ".[$i].label" distros.json)"
  base="$(jq -r ".[$i].base" distros.json)"
  [ -z "$FILTER" ] || [ "$FILTER" = "$label" ] || continue
  matched=$((matched + 1))

  tarball="$(ls -t dist/grok-*-"${label}"-amd64.tar.gz 2>/dev/null | head -1 || true)"  # newest build
  if [ -z "$tarball" ]; then
    echo "SKIP ${label}: no tarball in ./dist (run ./build.sh <ref> ${label})"; overall=1; continue
  fi

  echo
  echo "############ validating ${label} (${base}) -- ${tarball} ############"
  if ! docker run --rm \
        -v "$SCRIPT_DIR/$tarball:/in/tarball.tar.gz:ro" \
        -v "$SCRIPT_DIR/test/samples:/in/samples:ro" \
        -v "$SCRIPT_DIR/test/validate.sh:/in/validate.sh:ro" \
        "$base" bash /in/validate.sh /in/tarball.tar.gz /in/samples /out; then
    echo "RESULT ${label}: FAIL"; overall=1
  else
    echo "RESULT ${label}: PASS"
  fi
done

[ "$matched" -gt 0 ] || { echo "ERROR: no distro matched filter '${FILTER}'"; exit 1; }
echo
[ "$overall" -eq 0 ] && echo "ALL VALIDATIONS PASSED" || echo "SOME VALIDATIONS FAILED"
exit $overall
