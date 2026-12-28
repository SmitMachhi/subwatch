# SubWatch

SubWatch tracks recurring subscriptions in one local JSON file (`subscriptions.json`). It ships as a single Zig binary. Core commands need zero external runtime dependencies. Commands list charges, check due dates, edit rows, render static HTML calendars, and capture PNG screenshots.

![SubWatch monthly calendar view](docs/demo-calendar.png)
*Monthly calendar rendered with `subwatch -shot`.*

![SubWatch alert highlight view](docs/demo-alert.png)
*Highlighted renewal alert rendered with `subwatch -shot -highlight <id>`.*

## Quick start

### Install prebuilt binary (Linux x86_64)

The latest release (`v0.1.0`) ships a ~480 KB static `x86_64` Linux binary (`subwatch-linux-x86_64`) and a checksum file (`SHA256SUMS`).

```bash
curl -fsSL -o subwatch-linux-x86_64 https://github.com/SmitMachhi/subwatch/releases/latest/download/subwatch-linux-x86_64
curl -fsSL -o SHA256SUMS https://github.com/SmitMachhi/subwatch/releases/latest/download/SHA256SUMS
sha256sum -c SHA256SUMS
mkdir -p ~/.local/bin
mv subwatch-linux-x86_64 ~/.local/bin/subwatch
chmod +x ~/.local/bin/subwatch
rm -f SHA256SUMS
```

Make sure `~/.local/bin` is on your `PATH` (for example `export PATH="$HOME/.local/bin:$PATH"`).

### Build from source

Build with Zig 0.17.1:

```bash
zig build
```

Default `zig build` builds `ReleaseSmall` with compile-time symbol stripping (`-Dstrip=true`, no unwind tables).

Build a static Linux binary (`480,016` bytes, ~480 KB, statically linked `x86_64-linux-musl`):

```bash
zig build -Dtarget=x86_64-linux-musl
```

For debug or unstripped builds, pass `-Doptimize=Debug` (unstripped by default) or `-Dstrip=false`.

### Try it

Initialize your data directory and run through the CLI (use `./zig-out/bin/subwatch` if running from a source build):

```bash
subwatch -init
subwatch -add -id netflix -name "Netflix" -price 15.99 -cycle monthly -next 2027-01-15 -account user@example.com -icon ""
subwatch -list
subwatch -due -date 2027-01-14
subwatch -html -o /tmp/subwatch.html
subwatch -shot -o /tmp/subwatch.png
```

## Optional dependencies

Core commands (`-init`, `-list`, `-due`, `-add -icon ...`, `-set`, `-rm`, `-html`) have zero external runtime dependencies.

- `curl` (optional): used only for automatic icon fetching on `-add` without `-icon`, and on `-icon`.
- Headless Chromium or Chrome (optional): used only for `-shot`.

When `curl` is missing:

- `-icon` exits with an error naming `curl`. It explains how to place an image in `icons/` next to `subscriptions.json` and run `-set -id <id> -icon icons/<file>`.
- `-add` (without `-icon`) prints a warning naming `curl` and saves the subscription with an empty `icon` (`iconSource: "none"`).
- Passing `-icon ""` or `-icon icons/<file>` skips `curl` completely.

SubWatch does not copy arbitrary external paths via `-icon`. Place manual icon files in `<data-dir>/icons/` and reference them as `icons/<file>`.

## Data location and config

By default, SubWatch stores data at:

- `$XDG_DATA_HOME/subwatch/subscriptions.json` when `XDG_DATA_HOME` is set
- `$HOME/.local/share/subwatch/subscriptions.json` when `XDG_DATA_HOME` is unset

Pass `-data <path>` on any command except `-h` to use another file. Icons live in `<dirname(data)>/icons/`. Default screenshots save to `<dirname(data)>/shots/`.

An optional `config.json` next to `subscriptions.json` sets defaults:

```json
{
  "timezone": "America/New_York",
  "currency": "USD",
  "remind": [0, 1]
}
```

Timezone resolution checks `config.json`, then `$TZ`, then `/etc/localtime`, and falls back to `UTC` if none resolves. Default currency on `-add` comes from `config.json` (or `USD` if unset).

The `remind` field lists whole days before a charge that trigger alerts (`0` = day of charge, max `365`). When absent or `null`, it defaults to `[0, 1]`. Values sort ascending and deduplicate (for example `[7, 1, 7]` becomes `[1, 7]`). An empty array `[]` disables alerts (`"alerts": []`). Non-arrays, non-integers, floats, negatives, and values above `365` fail with an error. Pass `-remind <days>` on `-due` to override `config.json` for one run. SubWatch is a stateless CLI, so `config.json` omits any schedule time (no `remindAt` field). The daily run time lives in the caller's scheduler.

## For agents

### First principles

- One JSON array holds every subscription.
- Zero third-party runtime libraries. Core commands need no external tools.
- Optional external tools: `curl` (icon fetch only) and Chromium/Chrome (`-shot` only).
- All flags use a single dash and space-separated values (`-month 2027-02`, not `--month=2027-02`).
- Default output is plain text. Pass `-json` for machine-readable output (not valid on `-shot` or `-h`).
- Accounts are derived from `subscriptions.json`. No emails are hardcoded in the binary.

### Mental model

- Each row defines a `cycle` (`monthly`, `yearly`, `weekly`, or `days` with `intervalDays`) and a `nextCharge` anchor (`YYYY-MM-DD`).
- Recurrence projects forward and backward from `nextCharge`.
- In any month, charges with `date < today` count as Paid. Charges with `date >= today` count as Upcoming.
- Remaining this month is the sum of Upcoming charges in that month.

### Commands

Pass one action flag per call.

#### Initialize (`-init`)

Create an empty `subscriptions.json` (`[]`) and a sibling `icons/` directory. Leaves existing files untouched.

```bash
subwatch -init
subwatch -init -data /tmp/subwatch-demo/subscriptions.json -json
```

#### List a month (`-list`)

Show Upcoming and Paid charges, remaining total, per-account subtotals, and month total. Optional flags: `-account <email|local|all>`, `-month YYYY-MM`, `-json`, `-data <path>`.

```bash
subwatch -list
subwatch -list -account user -month 2027-02 -json
```

#### Check due dates (`-due`)

Show charges matching the configured reminder days from a target date. Optional flags: `-date YYYY-MM-DD`, `-account <email|local|all>`, `-remind <days>`, `-json`, `-data <path>`. `-remind 0,1,7` overrides `config.json` `"remind"` for one run (`-remind ""` disables alerts for that run). `-account` filters matching alerts. Alerts sort by date ascending, then name, then id.

Plain output prints one tab-separated line per alert:

```text
<id>	<name> charges <price> <when> (<Weekday> <Mon> <day>) on <account>
```

Lines omit ` on <account>` when a row has no account. Example:

```text
music-cloud	Music Cloud charges $12.99 tomorrow (Fri Jan 15) on user@example.com
```

Relative phrasing uses `today`, `tomorrow`, or `in N days` (for example `in 7 days`). Prices show 2 decimals with the same currency symbols used in `-list`, `-html`, and `-shot` (`$` for dollar currencies such as USD and CAD, `€`, `£`, `¥`, `₹`, `₩`, `CHF `, or `CODE ` for other codes). Plain `-due` prints nothing and exits `0` when no alerts match or reminders are disabled.

With `-json`, output keeps raw ISO currency codes and uses `date`, `remind`, and `alerts`:

```json
{
  "date": "2027-01-14",
  "remind": [0, 1],
  "alerts": [
    {
      "id": "music-cloud",
      "name": "Music Cloud",
      "price": 12.99,
      "currency": "USD",
      "date": "2027-01-15",
      "daysUntil": 1,
      "account": "user@example.com"
    }
  ]
}
```

```bash
subwatch -due
subwatch -due -date 2027-01-14 -account user -json
subwatch -due -remind 0,1,7 -json
```

#### Add a subscription (`-add`)

Append a row and fetch a local icon with `curl` unless `-icon` is supplied. Required flags: `-id`, `-name`, `-price`, `-cycle`, `-next`, `-account`, plus `-every <int>` when `-cycle` is `days`. Optional flags: `-currency`, `-domain <host>`, `-icon <path>`, `-color <#hex>`, `-json`, `-data <path>`.

Pass `-icon ""` or `-icon icons/<file>` to skip `curl` completely. SubWatch does not copy arbitrary external paths via `-icon`; place manual files in `<data-dir>/icons/` first. If `curl` is missing and `-icon` is omitted, `-add` warns naming `curl` and saves the row with an empty `icon` (`iconSource: "none"`).

```bash
subwatch -add -id netflix -name "Netflix" -price 15.99 -cycle monthly -next 2027-01-15 -account user@example.com -domain netflix.com
subwatch -add -id gym-pass -name "Gym Pass" -price 25.00 -cycle days -every 30 -next 2027-01-20 -account user@example.com -icon ""
```

#### Update a subscription (`-set`)

Modify one or more fields on an existing `-id`. Accepts `-name`, `-price`, `-currency`, `-cycle`, `-every`, `-next`, `-account`, `-icon`, `-color`, `-json`, `-data`. Pass at least one field flag.

```bash
subwatch -set -id netflix -price 17.49 -json
```

#### Refresh an icon (`-icon`)

Fetch a new local icon for an existing `-id` using `curl` and update the row. Optional flags: `-domain <host>`, `-name <name>`, `-json`, `-data <path>`.

If `curl` is missing, `-icon` exits `1` with an error naming `curl` and explaining how to put an image in `icons/` next to `subscriptions.json` and pass `-set -id <id> -icon icons/<file>`. SubWatch does not copy arbitrary external paths via `-icon`.

```bash
subwatch -icon -id netflix -domain netflix.com
```

#### Remove a subscription (`-rm`)

Delete a row by `-id`. Removes its local icon file when no remaining row references that path. Optional flags: `-json`, `-data <path>`.

```bash
subwatch -rm -id netflix
```

#### Render static HTML (`-html`)

Write one self-contained HTML page with inlined CSS and data-URI icons, and zero JavaScript. Writes to stdout when `-o` is omitted. Optional flags: `-month YYYY-MM`, `-today YYYY-MM-DD`, `-account <email|local|all>`, `-highlight <id>`, `-o <out.html>`, `-data <path>`.

```bash
subwatch -html -o /tmp/subwatch.html
subwatch -html -month 2027-01 -today 2027-01-14 -account user -highlight netflix -o /tmp/netflix.html
```

#### Capture a screenshot (`-shot`)

Render the static HTML page in headless Chrome or Chromium over the local Chrome DevTools Protocol (CDP). SubWatch starts the browser with `--remote-debugging-port=0` on loopback. It captures 1280x800 CSS pixels at 2x device scale factor using `captureBeyondViewport` for full-page height. The CDP client uses only the Zig standard library. Prints the output path on stdout.

Browser discovery checks `-browser <path>`, then `SUBWATCH_BROWSER`, then `PATH` (`google-chrome`, `google-chrome-stable`, `chromium`, `chromium-browser`, `chrome`). If none is found, `-shot` prints one error line and exits `1`.

Optional flags: `-highlight <id>`, `-month YYYY-MM`, `-account <email|local|all>`, `-today YYYY-MM-DD`, `-o <out.png>`, `-browser <path>`, `-data <path>`.

```bash
subwatch -shot
subwatch -shot -highlight netflix -month 2027-01 -today 2027-01-14 -o /tmp/netflix.png
```

#### Show help (`-h`)

Print usage, flags, and limits.

```bash
subwatch -h
```

### Common tasks

Try commands against the bundled sample file by copying it to `/tmp` first:

```bash
mkdir -p /tmp/subwatch-demo
cp examples/subscriptions.example.json /tmp/subwatch-demo/subscriptions.json
subwatch -list -data /tmp/subwatch-demo/subscriptions.json
subwatch -due -date 2027-01-14 -json -data /tmp/subwatch-demo/subscriptions.json
subwatch -due -date 2027-01-14 -remind 0,1,7 -data /tmp/subwatch-demo/subscriptions.json
subwatch -set -id spotify -price 12.49 -data /tmp/subwatch-demo/subscriptions.json
subwatch -shot -highlight netflix -month 2027-01 -today 2027-01-14 -o /tmp/subwatch-demo/netflix.png -data /tmp/subwatch-demo/subscriptions.json
```

In `-due -json`, each match appears under `alerts` with `daysUntil` and `currency`. In plain text, `-due` prints one `<id><TAB><message>` line per alert (or nothing with exit `0` when none match).

### Schema and recurrence

`subscriptions.json` contains a JSON array validated on every read and write.

| Field | Type | Required | Rules |
| --- | --- | --- | --- |
| `id` | string | yes | Matches `^[a-z0-9][a-z0-9_-]*$` (case-insensitive), unique case-insensitively. Lookups match exact case. |
| `name` | string | yes | Non-empty string after trim. |
| `price` | number | yes | Finite number `>= 0`. |
| `currency` | string | yes | Three uppercase ASCII letters, like `USD` or `CAD`. |
| `cycle` | string | yes | One of `monthly`, `yearly`, `weekly`, `days`. |
| `intervalDays` | integer | if `cycle` is `days` | Integer `>= 1`. Absent for other cycles. |
| `nextCharge` | string | yes | Valid calendar date `YYYY-MM-DD`. |
| `icon` | string | no | Relative path like `icons/netflix.png`, or empty string. |
| `color` | string | no | Hex color (`#RGB` or `#RRGGBB`), or empty string. |
| `account` | string | no | Email-shaped (`local@domain`) when non-empty. Required by `-add`. |

Recurrence rules:

- `monthly` charges on the anchor day of month, clamped to the last day of shorter months.
- `yearly` charges in the anchor month on the same day. Feb 29 clamps to Feb 28 in non-leap years.
- `weekly` charges every 7 UTC days forward and backward from `nextCharge`.
- `days` charges every `intervalDays` UTC days forward and backward from `nextCharge`.
- Charges before today are Paid. Charges on or after today are Upcoming.

### Exit codes and errors

- Exit `0`: success (warnings print as `Warning: ...` on stderr).
- Exit `1`: error. Prints one `Error: ...` line on stderr with no stack trace.

Common errors:

- Zero actions or multiple actions.
- Unknown flag, duplicate flag, missing flag value, or flag invalid for the chosen action.
- Invalid `-remind` flag or invalid `config.json` `"remind"` value (non-array, non-integer, float, negative, or above `365`).
- Invalid date, month, price, currency, cycle, id, color, or account email.
- Unknown or ambiguous `-account` on `-list`, `-due`, `-html`, or `-shot`.
- Unknown `-highlight` id, or an id outside the selected `-account`.
- Unknown `-id` on `-set`, `-rm`, or `-icon`.
- Duplicate `-id` on `-add`.
- Missing `-every` with `-cycle days`, or `-every` paired with another cycle.
- Missing data file, invalid JSON, or schema violation.
- Lock wait timeout after about 5 seconds.
- Missing `curl` on `-icon`.
- Missing Chromium binary or screenshot capture failure.

### Honest limits

- Write locking uses `O_CREAT | O_EXCL` on `<data>.lock`. That is atomic on local filesystems (ext4, tmpfs, APFS), not on older NFS. Stale lock recovery checks if the recorded PID is alive on the same host. OS PID reuse can make an abandoned lock look live. Corrupt or unreadable locks wait 10 seconds (mtime) before removal.
- Atomic saves write a sibling temp file, call `fsync`, rename over `subscriptions.json`, and call `fsync` on the parent directory. Special filesystems that reject `fsync` ignore that error. Icon files write to a sibling temp file and rename without `fsync`.
- Generated HTML from `-html` contains zero JavaScript. It is a static snapshot for the chosen month, date, account, and highlight. Interactive switching requires running the CLI again.
- `-shot` drives headless Chrome or Chromium over local CDP (`--remote-debugging-port=0` on loopback) with only the Zig standard library. It renders 1280x800 CSS pixels at 2x device scale factor and sets `captureBeyondViewport` for full-page height.
- Layout matches across Chromium versions. Minor subpixel font rendering differences can appear between Chrome or Chromium builds.
- Because the HTML has zero JavaScript, `-shot` does not run browser `pageerror`, `console.error`, or horizontal overflow checks.
- Timezone resolution checks `config.json`, `$TZ`, and `/etc/localtime`. When a timezone file cannot be read or parsed, SubWatch falls back to `UTC`.
- Totals sum raw numeric prices with no FX conversion. Mixed-currency files format totals with the first matching row's currency.
- Icon lookups check the target site (`<link>` tags, `/apple-touch-icon.png`, `/favicon.*`), then Google favicon (`sz=256`, skipping 16x16 globes), then a local 64x64 letter-tile SVG. There is no bundled `simple-icons` database. Network requests use optional `curl`, time out, and can fail offline. If `curl` is missing, `-add` without `-icon` warns naming `curl` and saves the row with `icon: ""` (`iconSource: "none"`), while `-icon` exits with an error naming `curl`. Other failed fetches on `-add` save the row with `icon: ""` and print a warning.
- SubWatch does not copy arbitrary external paths via `-icon`. Manual icons must live in `<data-dir>/icons/` and be referenced as `icons/<file>`.

### Verification

Build the binary first (`zig build`), then run the verification scripts:

- `scripts/e2e.sh`: end-to-end suite in temporary directories. Covers CLI lifecycle, recurrence math, validation errors, lock and concurrency cases, icons, `-html`, and `-shot`. Also invokes `scripts/check-size.sh`.
- `scripts/check-size.sh`: enforces `<= 200` lines per file, `<= 50` lines per function, and no Zig `test` blocks across `build.zig`, `src/`, and `scripts/`.
- `scripts/e2e-visual.sh`: visual parity check comparing `-shot` output against reference PNG baselines with ImageMagick `compare -metric AE`. Pass `--baseline <dir>` and `--data <path>`, or set `SUBWATCH_BASELINE_DIR` and `SUBWATCH_BASELINE_DATA`. Defaults use `--max-ae 50000`, `--max-fuzz25-ae 5000`, and `--today 2026-12-27`. Pass `SUBWATCH_MAX_AE=0 SUBWATCH_MAX_FUZZ25_AE=0` for strict same-version Chromium checks. Skips if the baseline directory is missing or the data path is unset.
- `scripts/parity.sh`: optional Node comparison script for CLI JSON output. Maps Zig `alerts` with `daysUntil` `0` and `1` to old Node `today` and `tomorrow` keys. Pass `--real-data <path>`, `--node <path>`, `--zig <path>`, or `--tz <iana>`.

```bash
./scripts/e2e.sh
./scripts/check-size.sh
./scripts/e2e-visual.sh --baseline /path/to/baselines --data /path/to/subscriptions.json
./scripts/parity.sh --real-data examples/subscriptions.example.json
```

### Repo layout

- `build.zig`: Zig 0.17.1 build configuration
- `src/main.zig`: executable entrypoint
- `src/cli.zig` and `src/cli/`: thin facade and focused submodules for flag parsing, validation, help text, and command dispatch (including `src/cli/remind.zig`)
- `src/data.zig` and `src/data/`: thin facade and focused submodules for config load, JSON validation, atomic save, `-init`, and file locking
- `src/recurrence.zig` and `src/recurrence/`: thin facade and focused submodules for date, timezone, account, recurrence math, and report builders
- `src/icon.zig` and `src/icon/`: thin facade and focused submodules for icon lookup, magic-byte inspection, file writes, and cleanup
- `src/render.zig` and `src/render/`: thin facade and focused submodules for static HTML rendering, browser discovery, CDP client, and screenshot capture
- `src/styles/*.css`: 8 CSS section files concatenated and embedded at compile time
- `docs/demo-calendar.png`: monthly calendar demo screenshot
- `docs/demo-alert.png`: alert highlight demo screenshot
- `examples/subscriptions.example.json`: fake sample subscription data
- `scripts/e2e.sh` and `scripts/e2e/`: end-to-end CLI, recurrence, validation, lock, icon, `-html`, and `-shot` suite with modular helpers (including `scripts/e2e/due.sh` and `scripts/e2e/due_text.sh`)
- `scripts/check-size.sh` and `scripts/check-size/`: file length (`<= 200` lines), function length (`<= 50` lines), and Zig `test`-block checker
- `scripts/e2e-visual.sh` and `scripts/visual/`: visual parity check against reference PNG baselines via ImageMagick `compare`
- `scripts/parity.sh` and `scripts/parity/`: optional Node comparison script, runner, `due_norm.py`, and edge fixture
- `SKILL.md`: agent skill instructions
- `LICENSE`: MIT license
