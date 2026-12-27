#!/usr/bin/env bash
set -euo pipefail

# End-to-end verification suite for subwatch (CLI, recurrence, validation,
# locking, self-contained HTML, headless screenshot, and size checks).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ZIG_BIN="${ZIG_BIN:-$REPO_ROOT/zig-out/bin/subwatch}"

if [[ ! -x "$ZIG_BIN" ]]; then
  echo "Error: Zig binary not executable: $ZIG_BIN" >&2
  exit 1
fi

TMPDIR_ROOT="$(mktemp -d /tmp/subwatch-e2e.XXXXXX)"
SLEEPER_PID=""
cleanup() {
  if [[ -n "$SLEEPER_PID" ]]; then
    kill "$SLEEPER_PID" 2>/dev/null || true
    wait "$SLEEPER_PID" 2>/dev/null || true
  fi
  if declare -F cleanup_icon_servers >/dev/null 2>&1; then
    cleanup_icon_servers
  fi
  rm -rf "$TMPDIR_ROOT"
}
trap cleanup EXIT

export XDG_DATA_HOME="$TMPDIR_ROOT/xdg"
DATA_DIR="$XDG_DATA_HOME/subwatch"
DATA_FILE="$DATA_DIR/subscriptions.json"
CONFIG_FILE="$DATA_DIR/config.json"
ICONS_DIR="$DATA_DIR/icons"
PASS=0
FAIL=0

source "$SCRIPT_DIR/e2e/assert.sh"
source "$SCRIPT_DIR/e2e/png.sh"
source "$SCRIPT_DIR/e2e/lifecycle.sh"
source "$SCRIPT_DIR/e2e/crud.sh"
source "$SCRIPT_DIR/e2e/due.sh"
source "$SCRIPT_DIR/e2e/due_text.sh"
source "$SCRIPT_DIR/e2e/recurrence.sh"
source "$SCRIPT_DIR/e2e/report.sh"
source "$SCRIPT_DIR/e2e/timezone.sh"
source "$SCRIPT_DIR/e2e/validation.sh"
source "$SCRIPT_DIR/e2e/locking.sh"
source "$SCRIPT_DIR/e2e/html.sh"
source "$SCRIPT_DIR/e2e/icon.sh"
source "$SCRIPT_DIR/e2e/icon_hardening.sh"
source "$SCRIPT_DIR/e2e/icon_argv.sh"
source "$SCRIPT_DIR/e2e/shot.sh"

run_size_check() {
  if bash "$SCRIPT_DIR/check-size.sh" "$REPO_ROOT"; then
    ok "check-size.sh passes (files <= 200L, fns <= 50L, no Zig test blocks)"
  else
    fail "check-size.sh reported violations"
  fi
}

# Group order matters: lifecycle creates $DATA_FILE used by crud, validation dup-check, and locking storm.
run_lifecycle_group
run_crud_group
run_due_group
run_due_text_group
run_recurrence_group
run_report_group
run_timezone_group
run_validation_group
run_locking_group
run_html_group
run_icon_group
run_icon_hardening_group
run_icon_argv_group
run_shot_group "$HTML_DIR"
run_size_check

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
if [[ "$FAIL" -ne 0 ]]; then
  exit 1
fi
