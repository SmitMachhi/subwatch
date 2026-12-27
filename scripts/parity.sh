#!/usr/bin/env bash
set -euo pipefail

# Differential parity suite comparing Node and Zig subwatch JSON output across
# 1096 dates (-due), 36 months (-list), and synthetic edge-case fixtures.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

NODE_BIN="${NODE_BIN:-/workspace/subwatch/bin/subwatch}"
ZIG_BIN="${ZIG_BIN:-$REPO_ROOT/zig-out/bin/subwatch}"
DATA_SRC="$REPO_ROOT/examples/subscriptions.example.json"
WORKERS="${PARITY_WORKERS:-$(nproc 2>/dev/null || echo 4)}"
ZIG_TZ="${ZIG_TZ:-}"

print_usage() {
  cat <<'EOF'
Usage: scripts/parity.sh [options] [data-file]

Options:
  --real-data <path>  Path to subscriptions.json to compare (copied to /tmp).
  --node <path>       Node subwatch binary (default: /workspace/subwatch/bin/subwatch).
  --zig <path>        Zig subwatch binary (default: ./zig-out/bin/subwatch).
  --workers <n>       Parallel worker count (default: nproc).
  --tz <iana>         Optional TZ env override passed to Zig binary.
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --real-data)
        if [[ $# -lt 2 ]]; then
          echo "Error: --real-data requires a file path." >&2
          exit 1
        fi
        DATA_SRC="$2"
        shift 2
        ;;
      --node) NODE_BIN="$2"; shift 2 ;;
      --zig) ZIG_BIN="$2"; shift 2 ;;
      --workers) WORKERS="$2"; shift 2 ;;
      --tz) ZIG_TZ="$2"; shift 2 ;;
      -h|--help) print_usage; exit 0 ;;
      *) DATA_SRC="$1"; shift ;;
    esac
  done
}

preflight_checks() {
  if [[ ! -x "$NODE_BIN" ]]; then
    echo "Error: Node binary not executable: $NODE_BIN" >&2
    exit 1
  fi
  if [[ ! -x "$ZIG_BIN" ]]; then
    echo "Error: Zig binary not executable: $ZIG_BIN" >&2
    exit 1
  fi
  if [[ ! -f "$DATA_SRC" ]]; then
    echo "Error: Data file not found: $DATA_SRC" >&2
    exit 1
  fi
}

parse_args "$@"
preflight_checks

TMPDIR_ROOT="$(mktemp -d /tmp/subwatch-parity.XXXXXX)"
cleanup() {
  rm -rf "$TMPDIR_ROOT"
}
trap cleanup EXIT

cp "$DATA_SRC" "$TMPDIR_ROOT/subscriptions.json"
SRC_DIR="$(cd "$(dirname "$DATA_SRC")" && pwd)"
if [[ -d "$SRC_DIR/icons" ]]; then
  cp -r "$SRC_DIR/icons" "$TMPDIR_ROOT/icons"
fi
cp "$SCRIPT_DIR/parity/edge.json" "$TMPDIR_ROOT/edge.json"

python3 -B "$SCRIPT_DIR/parity/run.py" \
  "$NODE_BIN" "$ZIG_BIN" \
  "$TMPDIR_ROOT/subscriptions.json" "$TMPDIR_ROOT/edge.json" \
  "$WORKERS" "$ZIG_TZ"
