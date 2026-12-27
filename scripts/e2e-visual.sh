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

print_usage() {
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
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --zig) ZIG_BIN="$2"; shift 2 ;;
      --baseline) BASELINE_DIR="$2"; shift 2 ;;
      --data) DATA_SRC="$2"; shift 2 ;;
      --today) BASELINE_TODAY="$2"; shift 2 ;;
      --max-ae) MAX_AE="$2"; shift 2 ;;
      --max-fuzz25-ae) MAX_FUZZ25_AE="$2"; shift 2 ;;
      --diff-dir) DIFF_DIR="$2"; shift 2 ;;
      -h|--help) print_usage; exit 0 ;;
      *) echo "Error: Unknown argument: $1" >&2; exit 1 ;;
    esac
  done
}

preflight_checks() {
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
}

parse_args "$@"
preflight_checks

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

source "$SCRIPT_DIR/visual/compare.sh"
run_visual_suite
