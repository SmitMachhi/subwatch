# ImageMagick visual comparison runner for scripts/e2e-visual.sh.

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

# Sets global CASE_ARGS array for a baseline PNG stem; returns 1 if unrecognized.
resolve_case_args() {
  local stem="$1"
  CASE_ARGS=()
  if [[ "$stem" == "default" ]]; then
    if [[ -n "$BASELINE_TODAY" ]]; then
      CASE_ARGS=(-today "$BASELINE_TODAY")
    fi
  elif [[ "$stem" =~ ^month-([0-9]{4}-[0-9]{2})$ ]]; then
    CASE_ARGS=(-month "${BASH_REMATCH[1]}")
    if [[ -n "$BASELINE_TODAY" ]]; then
      CASE_ARGS+=(-today "$BASELINE_TODAY")
    fi
  elif [[ "$stem" =~ ^today-([0-9]{4}-[0-9]{2}-[0-9]{2})$ ]]; then
    CASE_ARGS=(-today "${BASH_REMATCH[1]}")
  elif [[ "$stem" =~ ^hl-(.+)$ ]]; then
    CASE_ARGS=(-highlight "${BASH_REMATCH[1]}")
    if [[ -n "$BASELINE_TODAY" ]]; then
      CASE_ARGS+=(-today "$BASELINE_TODAY")
    fi
  elif [[ "$stem" =~ ^acct-(.+)$ ]]; then
    CASE_ARGS=(-account "${BASH_REMATCH[1]}")
    if [[ -n "$BASELINE_TODAY" ]]; then
      CASE_ARGS+=(-today "$BASELINE_TODAY")
    fi
  else
    return 1
  fi
  return 0
}

run_metric_compare() {
  local base_png="$1" zig_png="$2" diff_out="$3" metric_label="$4"
  shift 4
  local raw rc
  # ImageMagick compare exits 1 when images differ and writes metric to stderr.
  set +e
  raw="$(compare "$@" -metric AE "$base_png" "$zig_png" "$diff_out" 2>&1)"
  rc=$?
  set -e
  if [[ $rc -gt 1 ]]; then
    CMP_ERROR="${metric_label} rc=$rc: $raw"
    return 1
  fi
  # Strip optional scientific/decimal formatting from ImageMagick AE output.
  CMP_VALUE="$(printf '%s' "$raw" | awk '{printf "%.0f", $1}')"
  return 0
}

report_case_result() {
  local name="$1" base_dims="$2" zig_dims="$3" ae_num="$4" fuzz_num="$5"
  local fail_reasons=() reason_str
  if (( ae_num <= MAX_AE && fuzz_num <= MAX_FUZZ25_AE )); then
    printf '%-30s %-11s %-11s %-10s %-10s %s\n' "$name" "$base_dims" "$zig_dims" "$ae_num" "$fuzz_num" "PASS"
    PASS=$((PASS + 1))
    return
  fi
  if (( ae_num > MAX_AE )); then
    fail_reasons+=("AE>${MAX_AE}")
  fi
  if (( fuzz_num > MAX_FUZZ25_AE )); then
    fail_reasons+=("FUZZ25>${MAX_FUZZ25_AE}")
  fi
  reason_str="$(IFS=,; echo "${fail_reasons[*]}")"
  printf '%-30s %-11s %-11s %-10s %-10s %s\n' "$name" "$base_dims" "$zig_dims" "$ae_num" "$fuzz_num" "FAIL (${reason_str})"
  FAIL=$((FAIL + 1))
}

compare_case() {
  local base_png="$1"
  local name stem zig_png diff_out base_dims zig_dims ae_num fuzz_num
  name="$(basename "$base_png")"
  stem="${name%.png}"
  if ! resolve_case_args "$stem"; then
    printf '%-30s %-11s %-11s %-10s %-10s %s\n' "$name" "-" "-" "-" "-" "SKIP (unrecognized pattern)"
    SKIP=$((SKIP + 1))
    return
  fi

  zig_png="$TMPDIR_ROOT/zig-$name"
  diff_out="${DIFF_DIR:-$TMPDIR_ROOT}/diff-$name"
  if ! "$ZIG_BIN" -shot -data "$TMPDIR_ROOT/subscriptions.json" "${CASE_ARGS[@]}" -o "$zig_png" >/dev/null; then
    printf '%-30s %-11s %-11s %-10s %-10s %s\n' "$name" "-" "-" "-" "-" "FAIL (render error)"
    FAIL=$((FAIL + 1))
    return
  fi

  base_dims="$(read_dims "$base_png")"
  zig_dims="$(read_dims "$zig_png")"
  if [[ "$base_dims" != "$zig_dims" ]]; then
    printf '%-30s %-11s %-11s %-10s %-10s %s\n' "$name" "$base_dims" "$zig_dims" "-" "-" "FAIL (size mismatch)"
    FAIL=$((FAIL + 1))
    return
  fi

  if ! run_metric_compare "$base_png" "$zig_png" "$diff_out" "compare"; then
    printf '%-30s %-11s %-11s %-10s %-10s %s\n' "$name" "$base_dims" "$zig_dims" "-" "-" "FAIL ($CMP_ERROR)"
    FAIL=$((FAIL + 1))
    return
  fi
  ae_num="$CMP_VALUE"
  if ! run_metric_compare "$base_png" "$zig_png" /dev/null "fuzz compare" -fuzz 25%; then
    printf '%-30s %-11s %-11s %-10s %-10s %s\n' "$name" "$base_dims" "$zig_dims" "-" "-" "FAIL ($CMP_ERROR)"
    FAIL=$((FAIL + 1))
    return
  fi
  fuzz_num="$CMP_VALUE"

  report_case_result "$name" "$base_dims" "$zig_dims" "$ae_num" "$fuzz_num"
}

run_visual_suite() {
  local base_png
  PASS=0
  FAIL=0
  SKIP=0
  printf '%-30s %-11s %-11s %-10s %-10s %s\n' "CASE" "BASELINE" "ZIG" "AE" "FUZZ25" "STATUS"
  printf '%-30s %-11s %-11s %-10s %-10s %s\n' "------------------------------" "-----------" "-----------" "----------" "----------" "------"
  for base_png in "${BASELINES[@]}"; do
    compare_case "$base_png"
  done
  printf '\nVisual Parity Summary: %d passed, %d failed, %d skipped (MAX_AE=%s, MAX_FUZZ25_AE=%s, TODAY=%s)\n' \
    "$PASS" "$FAIL" "$SKIP" "$MAX_AE" "$MAX_FUZZ25_AE" "${BASELINE_TODAY:-system}"
  if [[ "$FAIL" -ne 0 ]]; then
    exit 1
  fi
}
