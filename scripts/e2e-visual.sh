#!/usr/bin/env bash
set -euo pipefail

# Visual parity E2E suite: compares `subwatch -shot` output against a baseline
# directory of Node PNG screenshots using ImageMagick `compare -metric AE` and
# `compare -fuzz 25% -metric AE`.
#
# No account names, emails, or subscription IDs are hardcoded here. Baseline
# cases are discovered dynamically from `*.png` filenames in BASELINE_DIR:
#   default.png            -> -today <baseline-today>
#   month-YYYY-MM.png      -> -month YYYY-MM -today <baseline-today>
#   today-YYYY-MM-DD.png   -> -today YYYY-MM-DD
#   hl-<id>.png            -> -highlight <id> -today <baseline-today>
#   acct-<name>.png        -> -account <name> -today <baseline-today>
#
# Thresholds:
#   SUBWATCH_MAX_AE (default 50000): <1.25% of 4,096,000 pixels (1280x800 @ 2x).
#     Catches any 1 CSS px layout shift (>73,000 AE) while allowing minor
#     horizontal subpixel glyph positioning diffs (~34k-45k) between Chrome 157
#     and Chromium 161.
#   SUBWATCH_MAX_FUZZ25_AE (default 5000): `compare -fuzz 25% -metric AE`.
#     Catches any 1 CSS px layout shift (17k-53k fuzz25 AE) while cross-version
#     subpixel AA stays well below 3,000.
#   For strict same-version Chromium parity, pass:
#     SUBWATCH_MAX_AE=0 SUBWATCH_MAX_FUZZ25_AE=0
#
# Frozen baseline date:
#   SUBWATCH_BASELINE_TODAY (default 2026-12-27): passed as `-today` for all
#   cases except `today-YYYY-MM-DD.png` so baseline comparisons stay stable
#   regardless of the current wall-clock date. Set empty to use system date.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

ZIG_BIN="${ZIG_BIN:-$REPO_ROOT/zig-out/bin/subwatch}"
BASELINE_DIR="${SUBWATCH_BASELINE_DIR:-/workspace/subwatch-zig-baseline/node}"
DATA_SRC="${SUBWATCH_BASELINE_DATA:-}"
MAX_AE="${SUBWATCH_MAX_AE:-50000}"
MAX_FUZZ25_AE="${SUBWATCH_MAX_FUZZ25_AE:-5000}"
BASELINE_TODAY="${SUBWATCH_BASELINE_TODAY-2026-12-27}"
DIFF_DIR="${SUBWATCH_DIFF_DIR:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --zig)
      ZIG_BIN="$2"
      shift 2
      ;;
    --baseline)
      BASELINE_DIR="$2"
      shift 2
      ;;
    --data)
      DATA_SRC="$2"
      shift 2
      ;;
    --today)
      BASELINE_TODAY="$2"
      shift 2
      ;;
    --max-ae)
      MAX_AE="$2"
      shift 2
      ;;
    --max-fuzz25-ae)
      MAX_FUZZ25_AE="$2"
      shift 2
      ;;
    --diff-dir)
      DIFF_DIR="$2"
      shift 2
      ;;
    -h|--help)
      cat <<'EOF'
Usage: scripts/e2e-visual.sh [options]

Options:
  --zig <path>           Zig subwatch binary (default: ./zig-out/bin/subwatch).
  --baseline <dir>       Baseline PNG dir (default: $SUBWATCH_BASELINE_DIR or /workspace/subwatch-zig-baseline/node).
  --data <path>          Read-only source subscriptions.json (copied to temp dir; default: $SUBWATCH_BASELINE_DATA).
  --today <YYYY-MM-DD>   Frozen date passed as -today for non-today-* cases (default: $SUBWATCH_BASELINE_TODAY or 2026-12-27).
  --max-ae <int>         Max allowed Absolute Error pixels (default: $SUBWATCH_MAX_AE or 50000).
  --max-fuzz25-ae <int>  Max allowed -fuzz 25% AE pixels (default: $SUBWATCH_MAX_FUZZ25_AE or 5000).
  --diff-dir <dir>       Optional directory to persist diff PNGs on mismatch.
EOF
      exit 0
      ;;
    *)
      echo "Error: Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

if [[ ! -d "$BASELINE_DIR" ]]; then
  echo "SKIP: baseline directory not found: $BASELINE_DIR"
  exit 0
fi

if [[ -z "$DATA_SRC" ]]; then
  echo "SKIP: SUBWATCH_BASELINE_DATA (or --data) not set; refusing to assume personal data path."
  exit 0
fi

if [[ ! -f "$DATA_SRC" ]]; then
  echo "Error: data file not found: $DATA_SRC" >&2
  exit 1
fi

if [[ ! -x "$ZIG_BIN" ]]; then
  echo "Error: Zig binary not executable: $ZIG_BIN" >&2
  exit 1
fi

if ! command -v compare >/dev/null 2>&1; then
  echo "Error: ImageMagick 'compare' not found on PATH." >&2
  exit 1
fi

TMPDIR_ROOT="$(mktemp -d /tmp/subwatch-visual.XXXXXX)"
cleanup() {
  rm -rf "$TMPDIR_ROOT"
}
trap cleanup EXIT

cp "$DATA_SRC" "$TMPDIR_ROOT/subscriptions.json"
SRC_DIR="$(cd "$(dirname "$DATA_SRC")" && pwd)"
if [[ -d "$SRC_DIR/icons" ]]; then
  cp -r "$SRC_DIR/icons" "$TMPDIR_ROOT/icons"
fi
if [[ -f "$SRC_DIR/config.json" ]]; then
  cp "$SRC_DIR/config.json" "$TMPDIR_ROOT/config.json"
fi

if [[ -n "$DIFF_DIR" ]]; then
  mkdir -p "$DIFF_DIR"
fi

shopt -s nullglob
BASELINES=("$BASELINE_DIR"/*.png)
shopt -u nullglob

if [[ ${#BASELINES[@]} -eq 0 ]]; then
  echo "SKIP: no *.png files found in $BASELINE_DIR"
  exit 0
fi

read_dims() {
  python3 - "$1" <<'PY'
import struct, sys
with open(sys.argv[1], "rb") as f:
    data = f.read(24)
assert len(data) == 24 and data[:8] == b"\x89PNG\r\n\x1a\n" and data[12:16] == b"IHDR"
w, h = struct.unpack(">II", data[16:24])
print(f"{w}x{h}")
PY
}

PASS=0
FAIL=0
SKIP=0

printf '%-30s %-11s %-11s %-10s %-10s %s\n' "CASE" "BASELINE" "ZIG" "AE" "FUZZ25" "STATUS"
printf '%-30s %-11s %-11s %-10s %-10s %s\n' "------------------------------" "-----------" "-----------" "----------" "----------" "------"

for base_png in "${BASELINES[@]}"; do
  name="$(basename "$base_png")"
  stem="${name%.png}"
  extra_args=()

  if [[ "$stem" == "default" ]]; then
    if [[ -n "$BASELINE_TODAY" ]]; then
      extra_args=(-today "$BASELINE_TODAY")
    fi
  elif [[ "$stem" =~ ^month-([0-9]{4}-[0-9]{2})$ ]]; then
    extra_args=(-month "${BASH_REMATCH[1]}")
    if [[ -n "$BASELINE_TODAY" ]]; then
      extra_args+=(-today "$BASELINE_TODAY")
    fi
  elif [[ "$stem" =~ ^today-([0-9]{4}-[0-9]{2}-[0-9]{2})$ ]]; then
    extra_args=(-today "${BASH_REMATCH[1]}")
  elif [[ "$stem" =~ ^hl-(.+)$ ]]; then
    extra_args=(-highlight "${BASH_REMATCH[1]}")
    if [[ -n "$BASELINE_TODAY" ]]; then
      extra_args+=(-today "$BASELINE_TODAY")
    fi
  elif [[ "$stem" =~ ^acct-(.+)$ ]]; then
    extra_args=(-account "${BASH_REMATCH[1]}")
    if [[ -n "$BASELINE_TODAY" ]]; then
      extra_args+=(-today "$BASELINE_TODAY")
    fi
  else
    printf '%-30s %-11s %-11s %-10s %-10s %s\n' "$name" "-" "-" "-" "-" "SKIP (unrecognized pattern)"
    SKIP=$((SKIP + 1))
    continue
  fi

  zig_png="$TMPDIR_ROOT/zig-$name"
  diff_out="$TMPDIR_ROOT/diff-$name"
  if [[ -n "$DIFF_DIR" ]]; then
    diff_out="$DIFF_DIR/diff-$name"
  fi

  if ! "$ZIG_BIN" -shot -data "$TMPDIR_ROOT/subscriptions.json" "${extra_args[@]}" -o "$zig_png" >/dev/null; then
    printf '%-30s %-11s %-11s %-10s %-10s %s\n' "$name" "-" "-" "-" "-" "FAIL (render error)"
    FAIL=$((FAIL + 1))
    continue
  fi

  base_dims="$(read_dims "$base_png")"
  zig_dims="$(read_dims "$zig_png")"
  if [[ "$base_dims" != "$zig_dims" ]]; then
    printf '%-30s %-11s %-11s %-10s %-10s %s\n' "$name" "$base_dims" "$zig_dims" "-" "-" "FAIL (size mismatch)"
    FAIL=$((FAIL + 1))
    continue
  fi

  # ImageMagick compare exits 1 when images differ and writes metric to stderr.
  set +e
  ae_raw="$(compare -metric AE "$base_png" "$zig_png" "$diff_out" 2>&1)"
  cmp_rc=$?
  set -e
  if [[ $cmp_rc -gt 1 ]]; then
    printf '%-30s %-11s %-11s %-10s %-10s %s\n' "$name" "$base_dims" "$zig_dims" "-" "-" "FAIL (compare rc=$cmp_rc: $ae_raw)"
    FAIL=$((FAIL + 1))
    continue
  fi

  set +e
  fuzz_raw="$(compare -fuzz 25% -metric AE "$base_png" "$zig_png" /dev/null 2>&1)"
  fuzz_rc=$?
  set -e
  if [[ $fuzz_rc -gt 1 ]]; then
    printf '%-30s %-11s %-11s %-10s %-10s %s\n' "$name" "$base_dims" "$zig_dims" "-" "-" "FAIL (fuzz compare rc=$fuzz_rc: $fuzz_raw)"
    FAIL=$((FAIL + 1))
    continue
  fi

  # Strip optional scientific/decimal formatting from ImageMagick AE output.
  ae_num="$(printf '%s' "$ae_raw" | awk '{printf "%.0f", $1}')"
  fuzz_num="$(printf '%s' "$fuzz_raw" | awk '{printf "%.0f", $1}')"
  if (( ae_num <= MAX_AE && fuzz_num <= MAX_FUZZ25_AE )); then
    printf '%-30s %-11s %-11s %-10s %-10s %s\n' "$name" "$base_dims" "$zig_dims" "$ae_num" "$fuzz_num" "PASS"
    PASS=$((PASS + 1))
  else
    fail_reasons=()
    if (( ae_num > MAX_AE )); then
      fail_reasons+=("AE>${MAX_AE}")
    fi
    if (( fuzz_num > MAX_FUZZ25_AE )); then
      fail_reasons+=("FUZZ25>${MAX_FUZZ25_AE}")
    fi
    reason_str="$(IFS=,; echo "${fail_reasons[*]}")"
    printf '%-30s %-11s %-11s %-10s %-10s %s\n' "$name" "$base_dims" "$zig_dims" "$ae_num" "$fuzz_num" "FAIL (${reason_str})"
    FAIL=$((FAIL + 1))
  fi
done

printf '\nVisual Parity Summary: %d passed, %d failed, %d skipped (MAX_AE=%s, MAX_FUZZ25_AE=%s, TODAY=%s)\n' "$PASS" "$FAIL" "$SKIP" "$MAX_AE" "$MAX_FUZZ25_AE" "${BASELINE_TODAY:-system}"
if [[ "$FAIL" -ne 0 ]]; then
  exit 1
fi
