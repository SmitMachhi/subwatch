//! Flag-based CLI parser and command dispatcher for SubWatch v2.
//!
//! Usage notes:
//! - Depends only on `std` and the internal modules (`recurrence.zig`,
//!   `data.zig`, `icon.zig`, `render.zig`).
//! - Zero global mutable state. Call `run` with an explicit allocator,
//!   `std.Io`, argument slice (excluding `argv[0]`), environment map, and
//!   stdout/stderr writers. The caller flushes stdout/stderr if desired;
//!   `run` flushes writers before returning so errors and output appear promptly.
//! - Returns `0` on success (including warnings written to stderr) and `1` on
//!   any CLI, validation, data, lock, icon, HTML, or screenshot error.
//!
//! Honest limits:
//! - Accepts single-dash flags only (`-list`, `-month 2027-02`); `--flag` and
//!   `--flag=value` are rejected as unknown flags.
//! - `-icon` is dual-purpose: treated as a value flag whenever `-add` or `-set`
//!   appears anywhere in `args`, and as an action otherwise.
//! - Non-interactive; does not prompt on stdin.
//! - Totals sum raw numeric prices without FX conversion when currencies mix.
//! - Write locking (`data.zig`) relies on `O_EXCL` on local filesystems,
//!   single-host PID liveness checks, and a 10s stale threshold for corrupt
//!   lock files.
//! - Icon lookup runs `site -> google -> letter` outside the data lock.
//! - Unknown or missing timezone data falls back to UTC with a warning on
//!   stderr when the current date must be derived from the clock.

const std = @import("std");
const rec = @import("recurrence.zig");
const parse = @import("cli/parse.zig");
const cmd_init = @import("cli/cmd_init.zig");
const cmd_list = @import("cli/cmd_list.zig");
const cmd_due = @import("cli/cmd_due.zig");
const cmd_add = @import("cli/cmd_add.zig");
const cmd_set = @import("cli/cmd_set.zig");
const cmd_rm = @import("cli/cmd_rm.zig");
const cmd_icon = @import("cli/cmd_icon.zig");
const cmd_html = @import("cli/cmd_html.zig");
const cmd_shot = @import("cli/cmd_shot.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;

const help_text =
    \\subwatch - flag-based CLI for SubWatch v2
    \\
    \\Usage (choose exactly one action):
    \\  subwatch -list [-account <email|local|all>] [-month YYYY-MM] [-json] [-data <path>]
    \\  subwatch -add -id <slug> -name <name> -price <num> -cycle <monthly|yearly|weekly|days> [-every <int>] -next <YYYY-MM-DD> -account <email> [-currency <code>] [-domain <host>] [-icon <path>] [-color <#hex>] [-json] [-data <path>]
    \\  subwatch -set -id <slug> [-name ...] [-price ...] [-currency ...] [-cycle ...] [-every ...] [-next ...] [-account ...] [-icon ...] [-color ...] [-json] [-data <path>]
    \\  subwatch -rm -id <slug> [-json] [-data <path>]
    \\  subwatch -due [-date YYYY-MM-DD] [-account <email|local|all>] [-remind <days>] [-json] [-data <path>]
    \\  subwatch -html [-highlight <id>] [-month YYYY-MM] [-account <email|local|all>] [-today YYYY-MM-DD] [-o <out.html>] [-data <path>]
    \\  subwatch -shot [-highlight <id>] [-month YYYY-MM] [-account <email|local|all>] [-today YYYY-MM-DD] [-o <out.png>] [-browser <path>] [-data <path>]
    \\  subwatch -icon -id <slug> [-domain <host>] [-name <name>] [-json] [-data <path>]
    \\  subwatch -init [-data <path>] [-json]
    \\  subwatch -h
    \\
    \\Behavior & limits:
    \\  - Default data path: $XDG_DATA_HOME/subwatch/subscriptions.json (fallback ~/.local/share/subwatch/subscriptions.json).
    \\  - Optional config.json next to the data file sets "timezone", "currency", and "remind".
    \\  - Timezone resolution: config.json -> $TZ -> system timezone -> UTC (warns on stderr if falling back to UTC).
    \\  - Default currency when config.json omits "currency": USD.
    \\  - -due checks charges matching configured or overridden lead days.
    \\  - Plain -due prints one <id><TAB><message> line per alert, soonest first, with 2-decimal prices and currency symbols. Prints nothing (exit 0) when no alerts match or reminders are off.
    \\  - -due -json prints JSON with "date", "remind", and "alerts" (raw ISO currency codes).
    \\  - config.json "remind" defaults to [0, 1] (integers 0..365; [] turns off alerts).
    \\  - -remind overrides config.json for one -due run (comma-separated 0..365; "" turns off alerts).
    \\  - -list/-due/-html/-shot fail on unknown -account or -highlight values; -account accepts full email, unambiguous local part (case-insensitive), or "all".
    \\  - -add/-set require an email-shaped -account and warn on stderr if the email is new.
    \\  - -add fetches a local icon outside the lock (site -> google -> letter) using curl; if curl is missing or lookup fails, it warns and saves without an icon. Pass -icon <path> (e.g. icons/<file> or "") to set or skip the icon without curl.
    \\  - -icon refreshes an existing subscription's icon using curl (fails if -id is unknown, curl is missing, or lookup/save fails).
    \\  - Optional dependency: curl is only needed for icon fetching on -add (without -icon) and -icon.
    \\  - -rm deletes the row's icon file only if no remaining subscription references it.
    \\  - -html generates a self-contained static HTML document with no JavaScript (stdout if -o is omitted).
    \\  - -shot renders static HTML in local headless Chromium/Chrome (use -browser <path> or SUBWATCH_BROWSER to override PATH discovery).
    \\  - Writes validate the entire JSON file, perform icon network lookup outside the lock, then hold an exclusive
    \\    sibling lock (<data>.lock, ~5s wait) across re-read -> re-validate -> mutate -> atomic write.
    \\  - Lock limits: O_EXCL atomicity requires a local filesystem (not guaranteed on some network filesystems like NFS),
    \\    stale recovery uses single-host PID checks (PID reuse can look live), and corrupt locks wait 10s before recovery.
    \\  - Default output is human-readable; pass -json for machine-readable JSON where supported.
    \\
;

pub fn run(
    allocator: Allocator,
    io: Io,
    args: []const []const u8,
    env_map: *const std.process.Environ.Map,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) u8 {
    const now_sec: i64 = Io.Clock.real.now(io).toSeconds();
    return runWithNow(allocator, io, args, env_map, now_sec, stdout, stderr);
}

fn runWithNow(
    allocator: Allocator,
    io: Io,
    args: []const []const u8,
    env_map: *const std.process.Environ.Map,
    now_sec: i64,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const tmp = arena.allocator();

    var diag: Diagnostic = .{};
    defer diag.deinit(tmp);

    dispatch(allocator, tmp, io, args, env_map, now_sec, stdout, stderr, &diag) catch |err| {
        const msg = diag.message orelse @errorName(err);
        stderr.print("Error: {s}\n", .{msg}) catch {};
        stderr.flush() catch {};
        return 1;
    };

    stdout.flush() catch |err| {
        stderr.print("Error: Failed to write output: {s}\n", .{@errorName(err)}) catch {};
        stderr.flush() catch {};
        return 1;
    };
    stderr.flush() catch {};
    return 0;
}

fn dispatch(
    fetch_gpa: Allocator,
    tmp: Allocator,
    io: Io,
    args: []const []const u8,
    env_map: *const std.process.Environ.Map,
    now_sec: i64,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const parsed = try parse.parseArgs(tmp, args, diag);

    switch (parsed.action) {
        .help => try stdout.writeAll(help_text),
        .init => try cmd_init.handle(tmp, io, &parsed, env_map, stdout, diag),
        .list => try cmd_list.handle(tmp, io, &parsed, env_map, now_sec, stdout, stderr, diag),
        .due => try cmd_due.handle(tmp, io, &parsed, env_map, now_sec, stdout, stderr, diag),
        .add => try cmd_add.handle(fetch_gpa, tmp, io, &parsed, env_map, stdout, stderr, diag),
        .set => try cmd_set.handle(tmp, io, &parsed, env_map, stdout, stderr, diag),
        .rm => try cmd_rm.handle(tmp, io, &parsed, env_map, stdout, diag),
        .icon => try cmd_icon.handle(fetch_gpa, tmp, io, &parsed, env_map, stdout, diag),
        .html => try cmd_html.handle(tmp, io, &parsed, env_map, now_sec, stdout, stderr, diag),
        .shot => try cmd_shot.handle(tmp, io, &parsed, env_map, now_sec, stdout, stderr, diag),
    }
}
