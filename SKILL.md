---
name: subwatch
description: Track recurring subscriptions, check upcoming charges, and generate calendar screenshots from a local JSON file using the subwatch CLI. Use when a user asks to track, add, update, remove, list, or check due dates for recurring subscriptions, or to set up billing alerts.
---

# SubWatch

SubWatch tracks recurring subscriptions in one local JSON file. It projects billing dates, lists upcoming and paid charges, builds a static HTML calendar, and takes PNG screenshots with a headless Chromium binary.

## Install

Build from source with Zig 0.17.1:

```bash
zig build -Doptimize=ReleaseSafe
```

Install the binary on `PATH`, or call `./zig-out/bin/subwatch` from the repo root. For a static Linux binary:

```bash
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe
```

To use `-shot`, install Chrome or Chromium. Discovery checks `-browser <path>`, then `SUBWATCH_BROWSER`, then `PATH` (`google-chrome`, `google-chrome-stable`, `chromium`, `chromium-browser`, `chrome`). If none is found, `-shot` prints one error line and exits `1`. All other commands need no browser.

## Mental model

- Subscriptions live in `$XDG_DATA_HOME/subwatch/subscriptions.json`, or `$HOME/.local/share/subwatch/subscriptions.json` when `XDG_DATA_HOME` is unset. Pass `-data <path>` to target another file.
- An optional `config.json` sits next to `subscriptions.json` and sets default `timezone` (for example `"America/New_York"`) and `currency` (for example `"USD"`).
- Each row has a `cycle` (`monthly`, `yearly`, `weekly`, or `days` with `intervalDays`) and a `nextCharge` anchor date (`YYYY-MM-DD`).
- Recurrence projects forward and backward from `nextCharge`.
- Inside a month, charges before today count as Paid. Charges on or after today count as Upcoming.
- Remaining this month is the sum of Upcoming charges in that month.
- Accounts come from the rows in `subscriptions.json`. Nothing is hardcoded.

## Commands

Use one action flag per call. Flags use a single dash and a space-separated value (`-month 2027-02`). Add `-json` for machine-readable output (not valid on `-shot` or `-h`).

### Initialize data (`-init`)

Create a starter `subscriptions.json` (`[]`) and a sibling `icons/` directory. A second call leaves an existing file alone.

```bash
subwatch -init
subwatch -init -data /tmp/demo/subscriptions.json -json
```

### List a month (`-list`)

Show Upcoming and Paid charges, remaining total, per-account subtotals, and month total.

```bash
subwatch -list
subwatch -list -account user -month 2027-02 -json
```

### Check charges due today and tomorrow (`-due`)

Show charges falling on a target date and the next day. With `-json`, output is `{"today": [...], "tomorrow": [...]}`.

```bash
subwatch -due
subwatch -due -date 2027-01-14 -account user -json
```

### Add a subscription (`-add`)

Add one row and fetch a local icon unless you pass `-icon`. Required flags: `-id`, `-name`, `-price`, `-cycle`, `-next`, `-account`, plus `-every <int>` when `-cycle` is `days`.

```bash
subwatch -add -id netflix -name "Netflix" -price 15.99 -cycle monthly -next 2027-01-15 -account user@example.com -domain netflix.com
subwatch -add -id gym-pass -name "Gym Pass" -price 25.00 -cycle days -every 30 -next 2027-01-20 -account user@example.com -icon ""
```

### Update a subscription (`-set`)

Change one or more fields on an existing `-id`. Pass at least one field flag (`-name`, `-price`, `-currency`, `-cycle`, `-every`, `-next`, `-account`, `-icon`, `-color`).

```bash
subwatch -set -id netflix -price 17.49 -json
```

### Remove a subscription (`-rm`)

Delete a row by `-id`. Removes its local icon file when no remaining row points to it.

```bash
subwatch -rm -id netflix -json
```

### Render static HTML (`-html`)

Write one self-contained HTML page with inlined CSS and icons, and zero JavaScript.

```bash
subwatch -html -o /tmp/subwatch.html
subwatch -html -month 2027-01 -today 2027-01-14 -account user -highlight netflix -o /tmp/netflix.html
```

### Take a screenshot (`-shot`)

Render the calendar in headless Chrome or Chromium over the local Chrome DevTools Protocol (`--remote-debugging-port=0` on loopback). Captures 1280x800 CSS pixels at 2x device scale factor using `captureBeyondViewport` for full-page height. Uses only the Zig standard library. Prints the output path on stdout.

Layout matches across Chromium versions. Minor subpixel font rendering differences can appear between builds.

```bash
subwatch -shot
subwatch -shot -highlight netflix -month 2027-01 -today 2027-01-14 -o /tmp/netflix.png
```

### Refresh an icon (`-icon`)

Fetch a new local icon for an existing `-id` and update the row.

```bash
subwatch -icon -id netflix -domain netflix.com
```

### Show help (`-h`)

Print usage, flags, and limits.

```bash
subwatch -h
```

## How to add subscriptions

- Pick a short lowercase `-id` with letters, numbers, hyphens, or underscores (for example `cloud-storage`).
- Pass `-currency` if the charge differs from your configured default currency.
- Pass `-domain <host>` to guide icon lookup. Pass `-icon ""` to skip network lookup.
- For `-cycle days`, pass `-every <int>` with the day interval (for example `-every 30`). Do not pass `-every` for `monthly`, `yearly`, or `weekly`.
- Pass a full email address for `-account`. New account emails print a warning to stderr and exit 0.

## First-run setup

1. Install the `subwatch` binary on `PATH` (or build it from source).
2. Run `subwatch -init`.
3. Ask the user for their preferred `timezone` and `currency`, then write `config.json` next to `subscriptions.json`.
4. Ask the user which subscriptions they pay for, or (with permission) scan their email for recent receipts and invoices to suggest rows.
5. Show the user every candidate row (name, price, currency, cycle, next charge date, account) and get confirmation before running `-add`.
6. Never guess a price, currency, or billing date. Leave unknown rows out until the user confirms them.

## Alert rules

- Run `subwatch -due -json` once per day.
- Send a message if `today` or `tomorrow` has one or more charges.
- Stay silent when both arrays are empty.
- Send one short line per due charge, plus a screenshot generated with `subwatch -shot -highlight <id>`.
- Report charges due today and charges due tomorrow. Do not send alerts for later dates.

## Daily routine setup

Schedule one daily cron job or agent routine in the user's morning (for example 9:00 AM local time):

```bash
#!/usr/bin/env bash
set -euo pipefail
DUE="$(subwatch -due -json)"
# Parse "today" and "tomorrow" with jq or Python.
# If both arrays are empty, exit 0 and send nothing.
# For each item, run:
#   subwatch -shot -highlight "<id>" -o "/tmp/subwatch-<id>.png"
# Send one line (for example: "Netflix ($15.99) charges tomorrow, 2027-01-15.") plus the PNG.
```

## Privacy

All subscription data, icons, and config stay on disk under the data directory. SubWatch sends no telemetry. Network requests run during `-add` (unless `-icon` is passed) and `-icon` to fetch brand icons. If you scan email during first-run setup, read receipts and invoices to propose rows for confirmation. Store only the confirmed subscription fields.
