#!/usr/bin/env bash
#
# Download a small, reproducible testset of real images from samplefile.com into
# test/samples/<format>/, verifying each file's SHA256 against the published manifest.
#
# Only formats Grok can actually decode are fetched (TIFF/PNG/JPEG/BMP — not WebP),
# and only samples whose smaller dimension is >= MIN_DIM, so the IIIF profiles'
# 7 resolution levels (-n 7) are valid. Idempotent: a file already present with the
# correct checksum is left untouched.
#
# Usage: ./test/fetch-samples.sh
#
# Requires: curl, jq, sha256sum.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SAMPLES_DIR="$SCRIPT_DIR/samples"
BASE_URL="https://samplefile.com"
FORMATS=(tiff png jpeg bmp)
MIN_DIM=512

for c in curl jq sha256sum; do
  command -v "$c" >/dev/null || { echo "ERROR: $c is required"; exit 1; }
done

total=0
for fmt in "${FORMATS[@]}"; do
  manifest="$(curl -fsSL "$BASE_URL/samples/image/$fmt/manifest.json")" || {
    echo "WARN: no manifest for $fmt, skipping"; continue; }
  mkdir -p "$SAMPLES_DIR/$fmt"

  while IFS=$'\t' read -r name url sha; do
    # Resolution is encoded in the filename, e.g. tiff_2000x1200_sample_file.tiff.
    dims="$(printf '%s' "$name" | grep -oE '[0-9]+x[0-9]+' | head -1 || true)"
    [ -n "$dims" ] || continue           # skip files without a parseable resolution
    w="${dims%x*}"; h="${dims#*x}"
    min=$(( w < h ? w : h ))
    [ "$min" -ge "$MIN_DIM" ] || continue

    out="$SAMPLES_DIR/$fmt/$name"
    if [ -f "$out" ] && [ "$(sha256sum "$out" | cut -d' ' -f1)" = "$sha" ]; then
      echo "cached : $fmt/$name"
      total=$((total + 1)); continue
    fi

    curl -fsSL "$BASE_URL$url" -o "$out"
    got="$(sha256sum "$out" | cut -d' ' -f1)"
    if [ "$got" != "$sha" ]; then
      echo "ERROR: checksum mismatch for $name (want $sha, got $got)"; rm -f "$out"; exit 1
    fi
    echo "fetched: $fmt/$name ($dims)"
    total=$((total + 1))
  done < <(printf '%s' "$manifest" | jq -r '.files[] | [.name, .url, .sha256] | @tsv')
done

echo
echo "Testset ready: $total image(s) under $SAMPLES_DIR"
[ "$total" -gt 0 ] || { echo "ERROR: no samples selected"; exit 1; }
