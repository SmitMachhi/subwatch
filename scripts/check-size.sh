#!/usr/bin/env bash
set -euo pipefail

# Enforce repository file-length (<= 200 lines) and function-length (<= 50 lines)
# limits plus forbidden Zig test-block checks across build.zig, src/, and scripts/.
#
# Usage: scripts/check-size.sh [repo-root]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! command -v python3 >/dev/null 2>&1; then
  echo "Error: python3 is required by scripts/check-size.sh." >&2
  exit 1
fi

exec python3 -B "$SCRIPT_DIR/check-size/run.py" "$@"
