# Group 5: Icons and self-contained -html rendering checks.

setup_html_fixture() {
  local html_dir="$1"
  mkdir -p "$html_dir/icons"
  printf 'SECRET-CANARY-DO-NOT-LEAK\n' > "$html_dir/secret.txt"
  make_tiny_png "$html_dir/icons/alpha.png"
  cat > "$html_dir/icons/gamma.svg" <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><rect width="16" height="16" fill="#0071e3"/></svg>
EOF
  printf '<html>not an image</html>' > "$html_dir/icons/bad.png"

  cat > "$html_dir/subscriptions.json" <<'EOF'
[
  {"id":"svc-png","name":"Alpha <script>alert(1)</script> & \"Co\" '1'","price":12.50,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-15","icon":"icons/alpha.png","color":"#0071e3","account":"acct-a@example.com"},
  {"id":"svc-light","name":"beta service","price":25.00,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-15","icon":"icons/missing.png","color":"#ffffff","account":"acct-b@example.com"},
  {"id":"svc-svg","name":"Gamma Paid","price":9.99,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-03","icon":"icons/gamma.svg","color":"#34c759","account":"acct-a@example.com"},
  {"id":"svc-trav","name":"Trav Test","price":4.00,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-20","icon":"icons/../secret.txt","color":"","account":"acct-a@example.com"},
  {"id":"svc-abs","name":"Abs Test","price":3.00,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-21","icon":"/etc/passwd","color":"","account":"acct-a@example.com"},
  {"id":"svc-bslash","name":"Slash Test","price":2.00,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-22","icon":"sub\\bad.png","color":"","account":"acct-a@example.com"},
  {"id":"svc-badimg","name":"Bad Img","price":1.00,"currency":"USD","cycle":"monthly","nextCharge":"2026-12-23","icon":"icons/bad.png","color":"","account":"acct-a@example.com"}
]
EOF
}

test_html_self_contained() {
  local html_dir="$1" html_out="$TMPDIR_ROOT/page.html"
  "$ZIG_BIN" -html -month 2026-12 -today 2026-12-10 -highlight svc-light -data "$html_dir/subscriptions.json" -o "$html_out" >/dev/null
  if [[ -f "$html_out" ]]; then
    ok "-html creates output file"
  else
    fail "-html did not create $html_out"
  fi

  python3 - "$html_out" <<'PY' && ok "-html self-contained, zero <script>, icons embedded, escaping, fallback, highlight, +1 badge, 12 spiral rings" || fail "-html assertions failed"
import re, sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    html = f.read()

assert html.startswith("<!DOCTYPE html>"), "missing doctype"
assert "<style>" in html and "--radius-card: 24px;" in html, "missing inlined styles"
assert re.search(r"<script\b", html, re.I) is None, "unexpected <script> tag"
assert '<body>' in html, "missing <body> tag"

assert re.search(r'<link\b[^>]*href=["\']?https?://', html, re.I) is None, "external <link>"
assert re.search(r'<img\b[^>]*src=["\']?https?://', html, re.I) is None, "external <img>"
assert re.search(r'@import\s+(?:url\()?["\']?https?://', html, re.I) is None, "external @import"
assert re.search(r'url\(\s*["\']?https?://', html, re.I) is None, "external css url()"

assert "data:image/png;base64," in html, "missing embedded PNG icon"
assert "data:image/svg+xml;base64," in html, "missing embedded SVG icon"
assert "SECRET-CANARY-DO-NOT-LEAK" not in html, "secret file leaked via path traversal"
assert "root:x:0:0" not in html, "/etc/passwd leaked"
assert "Alpha &lt;script&gt;alert(1)&lt;/script&gt; &amp; &quot;Co&quot; &#39;1&#39;" in html, "name escaping mismatch"
assert "background-color:#ffffff;color:#1d1d1f" in html, "missing light-bg dark-fg fallback"
assert ">B</div>" in html, "missing B letter tile"
assert "background-color:#6e6e73;color:#ffffff" in html, "missing default #6e6e73 fallback"
assert 'class="cal-more-badge" aria-hidden="true">+1</span>' in html, "missing +1 badge"
assert '<div class="cal-icon is-highlighted">' in html, "missing calendar highlight"
assert 'class="sub-row is-highlighted" data-id="svc-light"' in html, "missing row highlight"
assert 'class="sub-row sub-row--paid" data-id="svc-svg"' in html, "missing paid row class"
assert 'class="paid-check"' in html, "missing paid check icon"
assert html.count('<span class="spiral-ring"></span>') == 12, "expected 12 spiral rings"
PY
}

test_html_modes_and_empty() {
  local html_dir="$1" html_out="$TMPDIR_ROOT/page.html"
  local html_stdout html_paid_only zero_data html_zero
  html_stdout="$("$ZIG_BIN" -html -month 2026-12 -today 2026-12-10 -highlight svc-light -data "$html_dir/subscriptions.json")"
  assert_eq "-html stdout matches -o output" "$(cat "$html_out")" "$html_stdout"

  html_paid_only="$("$ZIG_BIN" -html -month 2026-12 -today 2026-12-30 -account acct-b@example.com -data "$html_dir/subscriptions.json")"
  assert_contains "-html paid-only shows No remaining charges this month" "$html_paid_only" "No remaining charges this month"
  assert_contains "-html account filter shows summary-account-line" "$html_paid_only" 'class="summary-account-line"'

  zero_data="$TMPDIR_ROOT/zero-month.json"
  cat > "$zero_data" <<'EOF'
[
  {"id":"yr-only","name":"Annual Only","price":50.00,"currency":"USD","cycle":"yearly","nextCharge":"2026-12-10","account":"acct-y@example.com"}
]
EOF
  html_zero="$("$ZIG_BIN" -html -month 2027-06 -today 2027-06-01 -account acct-y@example.com -data "$zero_data")"
  assert_contains "-html empty month shows No charges this month" "$html_zero" "No charges this month"
  assert_contains "-html empty month names filtered account" "$html_zero" "Nothing scheduled for acct-y@example.com"
}

test_optional_icon_fetch() {
  local html_dir="$1" icon_json
  # Opt-in to avoid network stalls in default runs.
  if [[ "${SUBWATCH_E2E_ICON_FETCH:-0}" != "1" ]]; then
    return
  fi
  icon_json="$("$ZIG_BIN" -icon -id svc-trav -domain nonexistent-test-9f8e7d.invalid -data "$html_dir/subscriptions.json" -json)"
  python3 - "$icon_json" "$html_dir" <<'PY' && ok "Tier 3 -icon offline fallback saves valid SVG letter tile" || fail "Tier 3 -icon fallback failed: $icon_json"
import json, os, sys
d = json.loads(sys.argv[1])
assert d["iconSource"] == "letter", f"expected letter, got {d}"
rel = d["subscription"]["icon"]
with open(os.path.join(sys.argv[2], rel), "r", encoding="utf-8") as f:
    svg = f.read()
assert "<svg" in svg and "</svg>" in svg, "invalid SVG tile"
PY
}

run_html_group() {
  HTML_DIR="$TMPDIR_ROOT/htmltest"
  setup_html_fixture "$HTML_DIR"
  test_html_self_contained "$HTML_DIR"
  test_html_modes_and_empty "$HTML_DIR"
  test_optional_icon_fetch "$HTML_DIR"
}
