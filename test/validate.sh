#!/usr/bin/env bash
#
# Acceptance test for a built Grok tarball, run INSIDE a distro container.
#
# For every sample image and every IIIF conversion profile it:
#   1. compresses with the tarball's grk_compress,
#   2. validates the output with jpylyzer,
#   3. round-trips it back through grk_decompress.
#
# Result per (image, profile):
#   PASS  - compressed, jpylyzer-valid, and decoded back successfully.
#   SKIP  - grok cannot decode this input format (e.g. YCbCr+PACKBITS TIFF).
#           Not a build defect, so it does not fail the run.
#   FAIL  - a real problem (bad compress, invalid output, or failed roundtrip).
#
# jpylyzer policy:
#   .jp2  - must be fully valid (isValid=True).
#   .jph  - fully valid, OR invalid ONLY on `compatibilityListIsValid` (a known
#           grok v20.x quirk: the ftyp compatibility list omits the 'jph ' brand;
#           the file is otherwise conformant and decodes fine). Any OTHER jpylyzer
#           failure on a .jph is a real FAIL.
#
# Usage (inside container): validate.sh <tarball.tar.gz> <samples_dir> <out_dir>
#
# Profiles mirror image_conversion/grok_j2k_lossy.sh, grok_j2k_lossless.sh and
# grok_htj2k_lossless.sh - keep them in sync.

set -uo pipefail

tarball="${1:?tarball path required}"
samples="${2:?samples dir required}"
outdir="${3:?output dir required}"

export DEBIAN_FRONTEND=noninteractive

echo ">> installing jpylyzer (python venv)"
apt-get update -qq
apt-get install -y -qq --no-install-recommends python3 python3-venv ca-certificates >/dev/null
python3 -m venv /venv
/venv/bin/pip install -q jpylyzer
JPYLYZER=/venv/bin/jpylyzer
PYTHON=/venv/bin/python

# XML parser: prints two lines -> isValid ("True"/"False"), and a comma-separated
# list of failing test names (leaf elements under <tests> whose value is False).
cat > /tmp/jpyl_parse.py <<'PY'
import sys, xml.etree.ElementTree as ET
# jpylyzer output uses a default XML namespace, so match tags with the {*} wildcard.
try:
    root = ET.parse(sys.argv[1]).getroot()
except Exception:
    print(""); print("PARSE_ERROR"); raise SystemExit(0)
local = lambda t: t.rsplit('}', 1)[-1]
f = root.find('{*}file')
isvalid = ''
failing = []
if f is not None:
    iv = f.find('{*}isValid')
    isvalid = (iv.text or '').strip() if iv is not None else ''
    tests = f.find('{*}tests')
    if tests is not None:
        for el in tests.iter():
            if len(list(el)) == 0 and (el.text or '').strip() == 'False':
                failing.append(local(el.tag))
print(isvalid)
print(",".join(sorted(set(failing))))
PY

echo ">> extracting tarball"
work=/work-grok; mkdir -p "$work"; tar -C "$work" -xzf "$tarball"
GRK_C="$work/bin/grk_compress"
GRK_D="$work/bin/grk_decompress"
mkdir -p "$outdir"

# profile = name|ext|flags
profiles=(
  "lossy_jp2|jp2|-r 8 -n 7 -c [256,256] -b 64,64 -p RPCL -S -I --tile-parts R --plt --tlm"
  "lossless_jp2|jp2|-n 7 -c [256,256] -b 64,64 -p RPCL -S --tile-parts R --plt --tlm"
  "htj2k_jph|jph|-n 7 -c [256,256] -b 64,64 -p RPCL -S --tile-parts R --plt --tlm -M 64"
)

pass=0; fail=0; skip=0
printf '\n%-46s %-13s %-6s %s\n' "IMAGE" "PROFILE" "RESULT" "DETAIL"
printf '%s\n' "--------------------------------------------------------------------------------"

row() { printf '%-46s %-13s %-6s %s\n' "$1" "$2" "$3" "$4"; }

# Run a grok step, retrying once on failure. grok is heavily multithreaded and can
# fail transiently under host load; a single retry removes spurious gate failures
# while a real (persistent) failure still fails twice. Sets RETRIED=1 if the first
# attempt failed (so flakiness stays visible in the output, not hidden). Output -> $1.
RETRIED=0
run_step() {
  local log="$1"; shift
  RETRIED=0
  "$@" >"$log" 2>&1 && return 0
  RETRIED=1
  "$@" >"$log" 2>&1 && return 0
  return 1
}

while IFS= read -r img; do
  bn="$(basename "$img")"
  for p in "${profiles[@]}"; do
    pname="${p%%|*}"; rest="${p#*|}"; ext="${rest%%|*}"; flags="${rest#*|}"
    out="$outdir/${bn%.*}__${pname}.${ext}"
    fmtflag="jp2"; [ "$ext" = "jph" ] && fmtflag="jph"

    notes=""

    # 1. compress  (grok logs errors to stdout, so capture both streams)
    if ! run_step "$outdir/_log" "$GRK_C" -i "$img" -o "$out" $flags; then
      if grep -qiE "not supported|Unable to load input file|Unable to open|unsupported" "$outdir/_log"; then
        reason="$(grep -iE 'not supported|Unable to load input file' "$outdir/_log" | head -1 | sed -E 's/.*\] //')"
        skip=$((skip+1)); row "$bn" "$pname" "SKIP" "input not decodable by grok: ${reason}"
      else
        fail=$((fail+1)); row "$bn" "$pname" "FAIL" "compress: $(tail -n1 "$outdir/_log")"
      fi
      continue
    fi
    [ "$RETRIED" = 1 ] && notes="${notes} (compress retried)"

    # 2. jpylyzer
    "$JPYLYZER" --format "$fmtflag" "$out" > "$outdir/_jpyl.xml" 2>/dev/null || true
    mapfile -t jr < <("$PYTHON" /tmp/jpyl_parse.py "$outdir/_jpyl.xml")
    isvalid="${jr[0]:-}"; failing="${jr[1]:-}"
    detail=""
    if [ "$isvalid" = "True" ]; then
      :
    elif [ "$fmtflag" = "jph" ] && [ "$failing" = "compatibilityListIsValid" ]; then
      detail="(tolerated: jph ftyp compat-list)"
    else
      fail=$((fail+1)); row "$bn" "$pname" "FAIL" "jpylyzer invalid: ${failing:-unknown}"; continue
    fi

    # 3. roundtrip decode  (grok logs to stdout, so capture both streams)
    if ! run_step "$outdir/_log" "$GRK_D" -i "$out" -o "$outdir/_roundtrip.tif"; then
      fail=$((fail+1)); row "$bn" "$pname" "FAIL" "decompress: $(tail -n1 "$outdir/_log")"; continue
    fi
    [ "$RETRIED" = 1 ] && notes="${notes} (decompress retried)"

    pass=$((pass+1)); row "$bn" "$pname" "PASS" "${detail}${notes}"
  done
done < <(find "$samples" -type f \
          \( -iname '*.tif' -o -iname '*.tiff' -o -iname '*.png' \
             -o -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.bmp' \) | sort)

echo
echo "TOTAL: $((pass+fail+skip))  PASS: $pass  FAIL: $fail  SKIP: $skip"
[ "$pass" -gt 0 ] || { echo "ERROR: nothing passed (no decodable samples?)"; exit 1; }
[ "$fail" -eq 0 ]
