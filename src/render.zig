//! Static self-contained HTML renderer and headless Chromium screenshot capture.
//!
//! Usage notes:
//! - Generates a single HTML5 document with `styles.css` inlined via `@embedFile`,
//!   local icons inlined as `data:<mime>;base64,...` URIs, and zero `<script>` tags.
//! - Uses `std` plus `recurrence.zig` and `icon.zig`; no hidden global mutable state.
//! - `renderHtml`, `defaultShotPath`, and `captureScreenshot` return
//!   allocator-owned slices that the caller must free.
//! - On errors accepting `diag: *Diagnostic`, one clear message is written to `diag`.
//!
//! Honest limits:
//! - Requires a local Chrome/Chromium binary (via `-browser`, `SUBWATCH_BROWSER`, or
//!   `PATH`) to capture PNG screenshots.
//! - Passes `--incognito` and `--hide-scrollbars` to `/usr/bin/google-chrome` 157:
//!   without `--incognito`, policy-installed extensions hang headless exit; without
//!   `--hide-scrollbars`, tall pages shift horizontally by a 15px scrollbar gutter.
//! - Chrome `--screenshot` does not auto-expand height to `scrollHeight`; viewport
//!   height is estimated from calendar week count and list row counts (floor 800px,
//!   rendered at 2x DPR so width is always 2560px). Very long wrapping subscription
//!   names or unusual font metrics could slightly affect the estimate.
//! - Icon paths must stay inside `opts.icons_dir`; missing, invalid, or oversized
//!   (> 5 MiB) icon files silently fall back to colored letter tiles matching `app.js`.
//! - Static HTML controls use non-interactive `<span>` elements (no JS, no `disabled`
//!   attribute) so they match the Node interactive UI visually.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const recurrence = @import("recurrence.zig");
const icon = @import("icon.zig");

const Diagnostic = recurrence.Diagnostic;
const Date = recurrence.Date;
const YearMonth = recurrence.YearMonth;
const Subscription = recurrence.Subscription;
const Occurrence = recurrence.Occurrence;
const ListReport = recurrence.ListReport;

const styles_css = @embedFile("styles.css");

const spiral_count: usize = 12;
const viewport_width: u32 = 1280;
const min_viewport_height: u32 = 800;
const max_icon_bytes: usize = 5 * 1024 * 1024;
const max_browser_output_bytes: usize = 256 * 1024;
const browser_timeout_sec: i64 = 30;
const default_fallback_bg = "#6e6e73";

const account_dot_vars = [_][]const u8{
    "var(--acct-dot-0)",
    "var(--acct-dot-1)",
    "var(--acct-dot-2)",
    "var(--acct-dot-3)",
};

const browser_candidates = [_][]const u8{
    "google-chrome",
    "google-chrome-stable",
    "chromium",
    "chromium-browser",
    "chrome",
};

const weekday_labels = [_][]const u8{
    "Sun",
    "Mon",
    "Tue",
    "Wed",
    "Thu",
    "Fri",
    "Sat",
};

pub const RenderOptions = struct {
    month: YearMonth,
    today: Date,
    account_filter: ?[]const u8,
    highlight_id: ?[]const u8,
    default_currency: []const u8,
    icons_dir: []const u8,
    static_mode: bool,
};

const IconCache = struct {
    allocator: Allocator,
    io: Io,
    icons_dir: []const u8,
    map: std.StringHashMapUnmanaged(?[]u8) = .empty,

    fn deinit(self: *IconCache) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.*) |uri| {
                self.allocator.free(uri);
            }
        }
        self.map.deinit(self.allocator);
    }

    fn getDataUri(self: *IconCache, raw_path: ?[]const u8) !?[]const u8 {
        const clean_rel = cleanIconRelPath(raw_path) orelse return null;
        if (self.map.get(clean_rel)) |cached| {
            return cached;
        }

        const key_copy = try self.allocator.dupe(u8, clean_rel);
        errdefer self.allocator.free(key_copy);

        const uri = try loadIconDataUri(self.allocator, self.io, self.icons_dir, clean_rel);
        errdefer if (uri) |u| self.allocator.free(u);

        try self.map.put(self.allocator, key_copy, uri);
        return uri;
    }
};

// ============================================================================
// Public API
// ============================================================================

/// Render a self-contained static HTML5 document for the given subscriptions and view options.
pub fn renderHtml(
    allocator: Allocator,
    io: Io,
    subs: []const Subscription,
    opts: RenderOptions,
) ![]u8 {
    const accounts = try recurrence.orderedAccounts(allocator, subs);
    defer allocator.free(accounts);

    var report = try recurrence.buildListReport(
        allocator,
        subs,
        opts.month,
        opts.today,
        opts.account_filter,
        opts.default_currency,
    );
    defer report.deinit(allocator);

    var icon_cache: IconCache = .{
        .allocator = allocator,
        .io = io,
        .icons_dir = opts.icons_dir,
    };
    defer icon_cache.deinit();

    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    try w.writeAll("<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n");
    try w.writeAll("  <meta charset=\"UTF-8\" />\n");
    try w.writeAll("  <meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0\" />\n");
    try w.writeAll("  <title>Subscriptions</title>\n");
    try w.writeAll("  <style>\n");
    try w.writeAll(styles_css);
    if (styles_css.len == 0 or styles_css[styles_css.len - 1] != '\n') {
        try w.writeByte('\n');
    }
    try w.writeAll("  </style>\n</head>\n");
    if (opts.static_mode) {
        try w.writeAll("<body class=\"is-static\">\n");
    } else {
        try w.writeAll("<body>\n");
    }

    try w.writeAll("  <div class=\"page\">\n");
    try writeTopBar(w, accounts, report.account);

    try w.writeAll("    <main class=\"layout\" id=\"app\">\n");
    try writeLeftColumn(allocator, w, subs, accounts, &report, opts.highlight_id, &icon_cache);
    try writeRightColumn(allocator, w, accounts, &report, opts.highlight_id, &icon_cache);
    try w.writeAll("    </main>\n");
    try w.writeAll("  </div>\n</body>\n</html>\n");

    return out.toOwnedSlice();
}

/// Locate a local Chromium/Chrome executable.
/// Priority: explicit `override_path` -> `SUBWATCH_BROWSER` env var -> `PATH` candidates.
fn findBrowser(
    allocator: Allocator,
    io: Io,
    override_path: ?[]const u8,
    env_map: *const std.process.Environ.Map,
    diag: *Diagnostic,
) ![]u8 {
    if (override_path) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) {
            diag.set(allocator, "Flag -browser requires a non-empty executable path.", .{});
            return error.BrowserNotFound;
        }
        const resolved = try resolveCandidatePath(allocator, io, trimmed);
        errdefer allocator.free(resolved);
        if (!isExecutableFile(io, resolved)) {
            diag.set(allocator, "Browser executable not found or not executable: {s}", .{trimmed});
            return error.BrowserNotFound;
        }
        return resolved;
    }

    if (env_map.get("SUBWATCH_BROWSER")) |env_raw| {
        const trimmed = std.mem.trim(u8, env_raw, " \t\r\n");
        if (trimmed.len > 0) {
            const resolved = try resolveCandidatePath(allocator, io, trimmed);
            errdefer allocator.free(resolved);
            if (!isExecutableFile(io, resolved)) {
                diag.set(allocator, "SUBWATCH_BROWSER is not an executable file: {s}", .{trimmed});
                return error.BrowserNotFound;
            }
            return resolved;
        }
    }

    if (env_map.get("PATH")) |path_env| {
        for (browser_candidates) |name| {
            var it = std.mem.splitScalar(u8, path_env, ':');
            while (it.next()) |dir_raw| {
                const dir = std.mem.trim(u8, dir_raw, " \t\r\n");
                if (dir.len == 0) continue;
                const full = try std.fs.path.join(allocator, &.{ dir, name });
                if (isExecutableFile(io, full)) {
                    return full;
                }
                allocator.free(full);
            }
        }
    }

    diag.set(
        allocator,
        "No Chrome/Chromium browser found. Install google-chrome or chromium, pass -browser <path>, or set SUBWATCH_BROWSER.",
        .{},
    );
    return error.BrowserNotFound;
}

/// Build the default screenshot output path matching the Node CLI naming convention:
/// `<shots_dir>/<YYYY-MM-DD>[-<accountLocalSlug>][-<highlight>].png`.
pub fn defaultShotPath(
    allocator: Allocator,
    shots_dir: []const u8,
    today: Date,
    resolved_account: ?[]const u8,
    highlight_id: ?[]const u8,
) ![]u8 {
    var name_buf: std.ArrayList(u8) = .empty;
    defer name_buf.deinit(allocator);

    const iso = recurrence.formatIsoDate(today);
    try name_buf.appendSlice(allocator, &iso);

    if (resolved_account) |acct| {
        const local = recurrence.accountLocalPart(acct);
        const slug = try slugifyAccountLocal(allocator, local);
        defer allocator.free(slug);
        if (slug.len > 0) {
            try name_buf.append(allocator, '-');
            try name_buf.appendSlice(allocator, slug);
        }
    }

    if (highlight_id) |hl| {
        const trimmed = std.mem.trim(u8, hl, " \t\r\n");
        if (trimmed.len > 0) {
            try name_buf.append(allocator, '-');
            try name_buf.appendSlice(allocator, trimmed);
        }
    }

    try name_buf.appendSlice(allocator, ".png");
    return std.fs.path.join(allocator, &.{ shots_dir, name_buf.items });
}

/// Render `subs` as static HTML to a temporary directory and capture a 2x retina PNG at `out_path`.
/// Returns the owned absolute output path on success.
pub fn captureScreenshot(
    allocator: Allocator,
    io: Io,
    subs: []const Subscription,
    opts: RenderOptions,
    out_path: []const u8,
    browser_override: ?[]const u8,
    env_map: *const std.process.Environ.Map,
    diag: *Diagnostic,
) ![]u8 {
    const trimmed_out = std.mem.trim(u8, out_path, " \t\r\n");
    if (trimmed_out.len == 0) {
        diag.set(allocator, "Flag -o requires a non-empty file path.", .{});
        return error.InvalidOutputPath;
    }

    const browser_path = try findBrowser(allocator, io, browser_override, env_map, diag);
    defer allocator.free(browser_path);

    const abs_out = try resolveCandidatePath(allocator, io, trimmed_out);
    errdefer allocator.free(abs_out);

    if (std.fs.path.dirname(abs_out)) |parent| {
        Io.Dir.cwd().createDirPath(io, parent) catch |err| {
            diag.set(allocator, "Failed to create output directory {s}: {s}", .{ parent, @errorName(err) });
            return err;
        };
    }

    var report = try recurrence.buildListReport(
        allocator,
        subs,
        opts.month,
        opts.today,
        opts.account_filter,
        opts.default_currency,
    );
    defer report.deinit(allocator);
    const viewport_height = estimateViewportHeight(&report);

    var static_opts = opts;
    static_opts.static_mode = true;
    const html = try renderHtml(allocator, io, subs, static_opts);
    defer allocator.free(html);

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const pid = std.os.linux.getpid();
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/subwatch-shot-{d}-{s}", .{ pid, rand_hex });
    defer allocator.free(tmp_dir);

    const profile_dir = try std.fs.path.join(allocator, &.{ tmp_dir, "chrome-profile" });
    defer allocator.free(profile_dir);
    const html_path = try std.fs.path.join(allocator, &.{ tmp_dir, "page.html" });
    defer allocator.free(html_path);

    Io.Dir.cwd().createDirPath(io, profile_dir) catch |err| {
        diag.set(allocator, "Failed to create temp directory {s}: {s}", .{ tmp_dir, @errorName(err) });
        return err;
    };
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    Io.Dir.cwd().writeFile(io, .{ .sub_path = html_path, .data = html }) catch |err| {
        diag.set(allocator, "Failed to write temporary HTML {s}: {s}", .{ html_path, @errorName(err) });
        return err;
    };

    const window_size_arg = try std.fmt.allocPrint(allocator, "--window-size={d},{d}", .{ viewport_width, viewport_height });
    defer allocator.free(window_size_arg);
    const user_data_arg = try std.fmt.allocPrint(allocator, "--user-data-dir={s}", .{profile_dir});
    defer allocator.free(user_data_arg);
    const screenshot_arg = try std.fmt.allocPrint(allocator, "--screenshot={s}", .{abs_out});
    defer allocator.free(screenshot_arg);
    const file_url = try makeFileUrl(allocator, html_path);
    defer allocator.free(file_url);

    const argv = [_][]const u8{
        browser_path,
        "--headless=new",
        "--incognito",
        "--no-sandbox",
        "--disable-gpu",
        "--hide-scrollbars",
        "--disable-dev-shm-usage",
        "--no-first-run",
        "--disable-extensions",
        "--disable-background-networking",
        "--disable-sync",
        "--mute-audio",
        "--force-prefers-reduced-motion",
        "--force-device-scale-factor=2",
        window_size_arg,
        user_data_arg,
        screenshot_arg,
        file_url,
    };

    const res = std.process.run(allocator, io, .{
        .argv = &argv,
        .stdout_limit = .limited(max_browser_output_bytes),
        .stderr_limit = .limited(max_browser_output_bytes),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(browser_timeout_sec), .clock = .awake } },
    }) catch |err| {
        diag.set(allocator, "Failed to run browser {s}: {s}", .{ browser_path, @errorName(err) });
        return err;
    };
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    if (!res.term.success()) {
        const snippet = singleLineSnippet(res.stderr, 200);
        switch (res.term) {
            .exited => |code| {
                if (snippet.len > 0) {
                    diag.set(allocator, "Browser exited with code {d}: {s}", .{ code, snippet });
                } else {
                    diag.set(allocator, "Browser exited with code {d}.", .{code});
                }
            },
            .signal => |sig| {
                diag.set(allocator, "Browser terminated by signal {s}.", .{@tagName(sig)});
            },
            .stopped => |sig| {
                diag.set(allocator, "Browser stopped by signal {s}.", .{@tagName(sig)});
            },
            .unknown => |val| {
                diag.set(allocator, "Browser exited abnormally (status {d}).", .{val});
            },
        }
        return error.ScreenshotFailed;
    }

    const st = Io.Dir.cwd().statFile(io, abs_out, .{}) catch |err| {
        diag.set(allocator, "Screenshot was not written to {s}: {s}", .{ abs_out, @errorName(err) });
        return error.ScreenshotFailed;
    };
    if (st.size == 0) {
        diag.set(allocator, "Screenshot output file is empty: {s}", .{abs_out});
        return error.ScreenshotFailed;
    }

    return abs_out;
}

// ============================================================================
// HTML sections
// ============================================================================

fn writeTopBar(w: *Io.Writer, accounts: []const []const u8, selected_account: ?[]const u8) !void {
    try w.writeAll("    <header class=\"top-bar\">\n");
    try w.writeAll("      <h1 class=\"brand-title\">Subscriptions</h1>\n");
    try w.writeAll("      <div class=\"account-switcher\" id=\"account-switcher\" role=\"tablist\" aria-label=\"Filter subscriptions by account\">");

    const all_selected = selected_account == null;
    try w.print(
        "<span class=\"account-tab\" role=\"tab\" aria-selected=\"{s}\" title=\"All accounts\"><span>All</span></span>",
        .{if (all_selected) "true" else "false"},
    );

    for (accounts) |acct| {
        const is_selected = if (selected_account) |sel|
            std.ascii.eqlIgnoreCase(acct, sel)
        else
            false;
        const dot_var = accountDotVar(acct, accounts);
        const local = recurrence.accountLocalPart(acct);

        try w.print("<span class=\"account-tab\" role=\"tab\" aria-selected=\"{s}\" title=\"", .{
            if (is_selected) "true" else "false",
        });
        try writeHtmlEscaped(w, acct);
        try w.writeAll("\">");
        try writeAccountDot(w, dot_var);
        try w.writeAll("<span>");
        try writeHtmlEscaped(w, local);
        try w.writeAll("</span></span>");
    }

    try w.writeAll("</div>\n    </header>\n");
}

fn writeLeftColumn(
    allocator: Allocator,
    w: *Io.Writer,
    subs: []const Subscription,
    accounts: []const []const u8,
    report: *const ListReport,
    highlight_id: ?[]const u8,
    icon_cache: *IconCache,
) !void {
    try w.writeAll("      <section class=\"left-column\" aria-label=\"Monthly overview and calendar\">\n");

    // Summary block
    const total_str = try recurrence.formatCurrency(allocator, report.remaining_total, report.currency);
    defer allocator.free(total_str);

    try w.writeAll("        <div class=\"summary reveal\" style=\"--stagger: 0\">\n");
    try w.writeAll("          <div class=\"summary-total\" id=\"remaining-total\">");
    try writeHtmlEscaped(w, total_str);
    try w.writeAll("</div>\n");
    try w.writeAll("          <div class=\"summary-caption\" id=\"remaining-caption\">Remaining this month</div>\n");
    try w.writeAll("          <div class=\"summary-subtotals\" id=\"summary-subtotals\">");

    if (report.account) |selected| {
        const dot_var = accountDotVar(selected, accounts);
        try w.writeAll("<div class=\"summary-account-line\">");
        try writeAccountDot(w, dot_var);
        try w.writeAll("<span>");
        try writeHtmlEscaped(w, selected);
        try w.writeAll("</span></div>");
    } else {
        for (report.subtotals) |st| {
            const dot_var = accountDotVar(st.account, accounts);
            const cur = subtotalCurrency(subs, st.account, report.currency);
            const amt_str = try recurrence.formatCurrency(allocator, st.remaining_total, cur);
            defer allocator.free(amt_str);
            const is_zero = st.remaining_total == 0.0;

            try w.writeAll("<div class=\"subtotal-row\">");
            if (st.account) |acct| {
                try w.writeAll("<span class=\"subtotal-label\" title=\"");
                try writeHtmlEscaped(w, acct);
                try w.writeAll("\">");
                try writeAccountDot(w, dot_var);
                try w.writeAll("<span class=\"subtotal-label-text\">");
                try writeHtmlEscaped(w, recurrence.accountLocalPart(acct));
                try w.writeAll("</span></span>");
            } else {
                try w.writeAll("<span class=\"subtotal-label\">");
                try writeAccountDot(w, dot_var);
                try w.writeAll("<span class=\"subtotal-label-text\">No account</span></span>");
            }
            if (is_zero) {
                try w.writeAll("<span class=\"subtotal-amount is-zero\">");
            } else {
                try w.writeAll("<span class=\"subtotal-amount\">");
            }
            try writeHtmlEscaped(w, amt_str);
            try w.writeAll("</span></div>");
        }
    }

    try w.writeAll("</div>\n        </div>\n");

    // Desk/notepad calendar card
    try w.writeAll("        <div class=\"calendar-card reveal\" style=\"--stagger: 1\">\n");
    try w.writeAll("          <div class=\"spiral-binding\" aria-hidden=\"true\" id=\"spiral-binding\">");
    for (0..spiral_count) |_| {
        try w.writeAll("<span class=\"spiral-ring\"></span>");
    }
    try w.writeAll("</div>\n");

    try w.writeAll("          <div class=\"calendar-header\">\n");
    try w.print(
        "            <h2 class=\"calendar-title\" id=\"calendar-title\"><span class=\"calendar-month\" id=\"calendar-month\">{s}</span> <span class=\"calendar-year\" id=\"calendar-year\">{d}</span></h2>\n",
        .{ recurrence.monthName(report.month.month), report.month.year },
    );
    try w.writeAll("            <div class=\"calendar-nav\" role=\"group\" aria-label=\"Change month\">");
    try w.writeAll("<span class=\"nav-btn\" aria-label=\"Previous month\"><svg width=\"16\" height=\"16\" viewBox=\"0 0 16 16\" fill=\"none\" aria-hidden=\"true\"><path d=\"M9.75 3.5L5.25 8L9.75 12.5\" stroke=\"currentColor\" stroke-width=\"1.65\" stroke-linecap=\"round\" stroke-linejoin=\"round\" /></svg></span>");
    try w.writeAll("<span class=\"nav-btn\" aria-label=\"Next month\"><svg width=\"16\" height=\"16\" viewBox=\"0 0 16 16\" fill=\"none\" aria-hidden=\"true\"><path d=\"M6.25 3.5L10.75 8L6.25 12.5\" stroke=\"currentColor\" stroke-width=\"1.65\" stroke-linecap=\"round\" stroke-linejoin=\"round\" /></svg></span>");
    try w.writeAll("</div>\n          </div>\n");

    try w.writeAll("          <div class=\"weekday-row\" aria-hidden=\"true\">");
    for (weekday_labels) |lbl| {
        try w.print("<span>{s}</span>", .{lbl});
    }
    try w.writeAll("</div>\n");

    try writeCalendarGrid(allocator, w, report, highlight_id, icon_cache);
    try w.writeAll("        </div>\n      </section>\n");
}

fn writeCalendarGrid(
    allocator: Allocator,
    w: *Io.Writer,
    report: *const ListReport,
    highlight_id: ?[]const u8,
    icon_cache: *IconCache,
) !void {
    // Group in-month occurrences by day (1..31), preserving (date asc, name asc) order.
    var by_day: [32]std.ArrayList(Occurrence) = @splat(.empty);
    defer {
        for (&by_day) |*list| {
            list.deinit(allocator);
        }
    }
    for (report.paid) |occ| {
        if (occ.date.day >= 1 and occ.date.day <= 31) {
            try by_day[occ.date.day].append(allocator, occ);
        }
    }
    for (report.upcoming) |occ| {
        if (occ.date.day >= 1 and occ.date.day <= 31) {
            try by_day[occ.date.day].append(allocator, occ);
        }
    }

    const ym = report.month;
    const first_dow: usize = recurrence.dayOfWeek(.{ .year = ym.year, .month = ym.month, .day = 1 });
    const total_days: usize = recurrence.daysInMonth(ym.year, ym.month);
    const prev_ym = recurrence.addMonths(ym, -1);
    const prev_days: usize = recurrence.daysInMonth(prev_ym.year, prev_ym.month);
    const next_ym = recurrence.addMonths(ym, 1);

    try w.writeAll("          <div class=\"calendar-grid\" id=\"calendar-grid\" role=\"grid\" aria-label=\"Subscription charge calendar\">");

    var cell_count: usize = 0;

    // Leading outside days from previous month
    var i: usize = first_dow;
    while (i > 0) {
        i -= 1;
        const d: u8 = @intCast(prev_days - i);
        const cell_date: Date = .{ .year = prev_ym.year, .month = prev_ym.month, .day = d };
        try writeEmptyDayCell(w, d, true, cell_date.eql(report.today));
        cell_count += 1;
    }

    // Current month days
    var day_num: usize = 1;
    while (day_num <= total_days) : (day_num += 1) {
        const d: u8 = @intCast(day_num);
        const cell_date: Date = .{ .year = ym.year, .month = ym.month, .day = d };
        const is_today = cell_date.eql(report.today);
        const charges = by_day[day_num].items;

        if (charges.len == 0) {
            try writeEmptyDayCell(w, d, false, is_today);
        } else {
            var primary = charges[0];
            if (highlight_id) |hl| {
                for (charges) |c| {
                    if (std.mem.eql(u8, c.id, hl)) {
                        primary = c;
                        break;
                    }
                }
            }
            const is_hl = if (highlight_id) |hl| std.mem.eql(u8, primary.id, hl) else false;

            try w.writeAll("<div class=\"day-cell");
            if (is_today) try w.writeAll(" is-today");
            try w.writeAll(" has-charges");
            if (charges.len > 1) try w.writeAll(" has-multi");
            try w.writeAll("\" role=\"gridcell\" title=\"");
            try writeDayChargesLabel(w, cell_date, charges);
            try w.writeAll("\" aria-label=\"");
            try writeDayChargesLabel(w, cell_date, charges);
            try w.writeAll("\"><div class=\"day-charge-stack\"><div class=\"day-icon-slot\">");

            if (is_hl) {
                try writeAppIcon(w, "cal-icon is-highlighted", primary.name, primary.icon, primary.color, icon_cache);
            } else {
                try writeAppIcon(w, "cal-icon", primary.name, primary.icon, primary.color, icon_cache);
            }

            if (charges.len > 1) {
                try w.print(
                    "<span class=\"cal-more-badge\" aria-hidden=\"true\">+{d}</span>",
                    .{charges.len - 1},
                );
            }

            try w.writeAll("</div>");
            if (is_today) {
                try w.print("<span class=\"day-charge-num day-charge-num--today\">{d}</span>", .{d});
            } else {
                try w.print("<span class=\"day-charge-num\">{d}</span>", .{d});
            }
            try w.writeAll("</div></div>");
        }
        cell_count += 1;
    }

    // Trailing outside days from next month
    const trailing = (7 - (cell_count % 7)) % 7;
    var td: usize = 1;
    while (td <= trailing) : (td += 1) {
        const d: u8 = @intCast(td);
        const cell_date: Date = .{ .year = next_ym.year, .month = next_ym.month, .day = d };
        try writeEmptyDayCell(w, d, true, cell_date.eql(report.today));
    }

    try w.writeAll("</div>\n");
}

fn writeEmptyDayCell(w: *Io.Writer, day: u8, is_outside: bool, is_today: bool) !void {
    try w.writeAll("<div class=\"day-cell");
    if (is_outside) try w.writeAll(" is-outside");
    if (is_today) try w.writeAll(" is-today");
    try w.print("\" role=\"gridcell\"><span class=\"day-num\">{d}</span></div>", .{day});
}

fn writeDayChargesLabel(w: *Io.Writer, date: Date, charges: []const Occurrence) !void {
    var date_buf: [64]u8 = undefined;
    const date_str = recurrence.formatRowDate(&date_buf, date);
    try writeHtmlEscaped(w, date_str);
    try w.writeAll(": ");
    for (charges, 0..) |c, idx| {
        if (idx > 0) try w.writeAll(", ");
        try writeHtmlEscaped(w, c.name);
    }
}

fn writeRightColumn(
    allocator: Allocator,
    w: *Io.Writer,
    accounts: []const []const u8,
    report: *const ListReport,
    highlight_id: ?[]const u8,
    icon_cache: *IconCache,
) !void {
    try w.writeAll("      <section class=\"right-column\" aria-label=\"Subscription charges list\">\n");

    // Upcoming section
    try w.writeAll("        <div class=\"list-section reveal\" id=\"upcoming-section\" style=\"--stagger: 1\">\n");
    try w.writeAll("          <div class=\"section-header\">\n");
    try w.writeAll("            <h2 class=\"section-title\">Upcoming</h2>\n");
    if (report.upcoming.len > 0) {
        try w.writeAll("            <span class=\"sort-pill\" aria-label=\"Sort upcoming subscriptions\"><span>By date</span><svg width=\"12\" height=\"12\" viewBox=\"0 0 12 12\" fill=\"none\" aria-hidden=\"true\"><path d=\"M3 4.5L6 7.5L9 4.5\" stroke=\"currentColor\" stroke-width=\"1.4\" stroke-linecap=\"round\" stroke-linejoin=\"round\" /></svg></span>\n");
    }
    try w.writeAll("          </div>\n");
    try w.writeAll("          <ul class=\"sub-list\" id=\"upcoming-list\">");

    if (report.upcoming.len == 0) {
        if (report.paid.len == 0) {
            try w.writeAll("<li class=\"empty-state\"><div class=\"empty-state-title\">No charges this month</div>");
            if (report.account) |acct| {
                try w.writeAll("<div class=\"empty-state-detail\">Nothing scheduled for ");
                try writeHtmlEscaped(w, acct);
                try w.writeAll("</div>");
            }
            try w.writeAll("</li>");
        } else {
            try w.writeAll("<li class=\"empty-note\">No remaining charges this month</li>");
        }
    } else {
        for (report.upcoming, 0..) |occ, idx| {
            try writeSubscriptionRow(allocator, w, accounts, occ, false, idx, highlight_id, icon_cache);
        }
    }
    try w.writeAll("</ul>\n        </div>\n");

    // Paid section (omitted when empty)
    if (report.paid.len > 0) {
        try w.writeAll("        <div class=\"list-section paid-section reveal\" id=\"paid-section\" style=\"--stagger: 2\">\n");
        try w.writeAll("          <div class=\"section-header\">\n");
        try w.writeAll("            <h2 class=\"section-title section-title--muted\">Paid</h2>\n");
        try w.writeAll("          </div>\n");
        try w.writeAll("          <ul class=\"sub-list\" id=\"paid-list\">");
        for (report.paid, 0..) |occ, idx| {
            try writeSubscriptionRow(allocator, w, accounts, occ, true, report.upcoming.len + idx, highlight_id, icon_cache);
        }
        try w.writeAll("</ul>\n        </div>\n");
    }

    try w.writeAll("      </section>\n");
}

fn writeSubscriptionRow(
    allocator: Allocator,
    w: *Io.Writer,
    accounts: []const []const u8,
    occ: Occurrence,
    is_paid: bool,
    row_index: usize,
    highlight_id: ?[]const u8,
    icon_cache: *IconCache,
) !void {
    const is_hl = if (highlight_id) |hl| std.mem.eql(u8, occ.id, hl) else false;
    const price_str = try recurrence.formatCurrency(allocator, occ.price, occ.currency);
    defer allocator.free(price_str);

    var date_buf: [64]u8 = undefined;
    const date_str = recurrence.formatRowDate(&date_buf, occ.date);
    var cycle_buf: [64]u8 = undefined;
    const cycle_str = recurrence.formatCycleLabel(&cycle_buf, occ.cycle, occ.interval_days);

    try w.writeAll("<li class=\"sub-row");
    if (is_paid) try w.writeAll(" sub-row--paid");
    if (is_hl) try w.writeAll(" is-highlighted");
    try w.writeAll("\" data-id=\"");
    try writeHtmlEscaped(w, occ.id);
    try w.print("\" style=\"--row-index: {d}\"", .{row_index});

    if (cycle_str.len > 0) {
        try w.writeAll(" title=\"");
        try writeHtmlEscaped(w, occ.name);
        try w.writeAll(" \xe2\x80\x94 ");
        try writeHtmlEscaped(w, price_str);
        try w.writeAll(" (");
        try writeHtmlEscaped(w, cycle_str);
        try w.writeAll(")\" aria-label=\"");
        try writeHtmlEscaped(w, occ.name);
        try w.writeAll(", ");
        if (is_paid) try w.writeAll("Paid ");
        try writeHtmlEscaped(w, date_str);
        try w.writeAll(", ");
        try writeHtmlEscaped(w, price_str);
        try w.writeAll(", ");
        try writeHtmlEscaped(w, cycle_str);
        if (occ.account) |acct| {
            try w.writeAll(", ");
            try writeHtmlEscaped(w, acct);
        }
        try w.writeByte('"');
    }

    try w.writeByte('>');
    try writeAppIcon(w, "sub-icon", occ.name, occ.icon, occ.color, icon_cache);

    try w.writeAll("<div class=\"sub-info\"><div class=\"sub-name\">");
    try writeHtmlEscaped(w, occ.name);
    try w.writeAll("</div><div class=\"sub-meta\"><div class=\"sub-date\">");
    if (is_paid) {
        try w.writeAll("<svg viewBox=\"0 0 12 12\" fill=\"none\" aria-hidden=\"true\" class=\"paid-check\"><path d=\"M2.25 6.3L4.75 8.8L9.75 3.4\" stroke=\"currentColor\" stroke-width=\"1.75\" stroke-linecap=\"round\" stroke-linejoin=\"round\" /></svg>");
    }
    try w.writeAll("<span>");
    try writeHtmlEscaped(w, date_str);
    try w.writeAll("</span></div>");

    const acct_label = occ.account orelse "No account";
    const dot_var = accountDotVar(occ.account, accounts);
    try w.writeAll("<span class=\"account-pill\" title=\"");
    try writeHtmlEscaped(w, acct_label);
    try w.writeAll("\">");
    try writeAccountDot(w, dot_var);
    try w.writeAll("<span class=\"account-pill-text\">");
    try writeHtmlEscaped(w, acct_label);
    try w.writeAll("</span></span></div></div>");

    try w.writeAll("<div class=\"sub-price\">");
    try writeHtmlEscaped(w, price_str);
    try w.writeAll("</div></li>");
}

fn writeAccountDot(w: *Io.Writer, dot_var: []const u8) !void {
    try w.print("<span class=\"account-dot\" aria-hidden=\"true\" style=\"--acct-dot: {s}\"></span>", .{dot_var});
}

fn writeAppIcon(
    w: *Io.Writer,
    wrapper_class: []const u8,
    name: []const u8,
    icon_path: ?[]const u8,
    color: ?[]const u8,
    icon_cache: *IconCache,
) !void {
    try w.print("<div class=\"{s}\">", .{wrapper_class});
    if (try icon_cache.getDataUri(icon_path)) |uri| {
        try w.writeAll("<img class=\"app-icon-img\" alt=\"\" src=\"");
        try w.writeAll(uri);
        try w.writeAll("\" />");
    } else {
        const bg = blk: {
            if (color) |c| {
                const trimmed = std.mem.trim(u8, c, " \t\r\n");
                if (trimmed.len > 0) break :blk trimmed;
            }
            break :blk default_fallback_bg;
        };
        const fg: []const u8 = if (icon.isLightHexColor(bg, 0.65)) "#1d1d1f" else "#ffffff";
        var glyph_buf: [4]u8 = undefined;
        const glyph = firstUpperChar(name, &glyph_buf);

        try w.writeAll("<div class=\"app-icon-letter\" style=\"background-color:");
        try writeHtmlEscaped(w, bg);
        try w.writeAll(";color:");
        try w.writeAll(fg);
        try w.writeAll("\">");
        try writeHtmlEscaped(w, glyph);
        try w.writeAll("</div>");
    }
    try w.writeAll("</div>");
}

// ============================================================================
// Helpers
// ============================================================================

fn accountDotVar(acct: ?[]const u8, accounts: []const []const u8) []const u8 {
    const idx = recurrence.accountColorIndex(acct, accounts) orelse return "var(--acct-dot-none)";
    return account_dot_vars[idx % account_dot_vars.len];
}

fn subtotalCurrency(subs: []const Subscription, acct: ?[]const u8, fallback: []const u8) []const u8 {
    if (acct) |target| {
        for (subs) |sub| {
            const norm = recurrence.normalizeAccount(sub.account);
            if (std.ascii.eqlIgnoreCase(norm, target)) {
                return sub.currency;
            }
        }
    } else {
        for (subs) |sub| {
            if (recurrence.normalizeAccount(sub.account).len == 0) {
                return sub.currency;
            }
        }
    }
    return fallback;
}

fn firstUpperChar(name: []const u8, buf: *[4]u8) []const u8 {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (trimmed.len == 0) return "?";
    const seq_len = std.unicode.utf8ByteSequenceLength(trimmed[0]) catch return "?";
    if (seq_len == 1) {
        buf[0] = std.ascii.toUpper(trimmed[0]);
        return buf[0..1];
    }
    if (seq_len <= trimmed.len and seq_len <= buf.len) {
        @memcpy(buf[0..seq_len], trimmed[0..seq_len]);
        return buf[0..seq_len];
    }
    return "?";
}

fn writeHtmlEscaped(w: *Io.Writer, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\'' => try w.writeAll("&#39;"),
            else => try w.writeByte(c),
        }
    }
}

fn cleanIconRelPath(raw_opt: ?[]const u8) ?[]const u8 {
    const raw = raw_opt orelse return null;
    var rel = std.mem.trim(u8, raw, " \t\r\n");
    if (rel.len == 0) return null;

    if (std.mem.startsWith(u8, rel, "icons/") or std.mem.startsWith(u8, rel, "icons\\")) {
        rel = rel["icons/".len..];
    }
    if (rel.len == 0) return null;
    if (rel[0] == '/' or rel[0] == '\\') return null;

    var seg_it = std.mem.splitScalar(u8, rel, '/');
    while (seg_it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            return null;
        }
        if (std.mem.indexOfScalar(u8, seg, '\\') != null) return null;
        if (std.mem.indexOfScalar(u8, seg, 0) != null) return null;
    }

    return rel;
}

fn extWithoutDot(path: []const u8) ?[]const u8 {
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return null;
    if (dot + 1 >= base.len) return null;
    return base[dot + 1 ..];
}

fn loadIconDataUri(allocator: Allocator, io: Io, icons_dir: []const u8, rel: []const u8) !?[]u8 {
    if (icons_dir.len == 0) return null;
    const ext = extWithoutDot(rel) orelse return null;
    const mime = icon.mimeTypeForExt(ext) orelse return null;

    var dir = Io.Dir.cwd().openDir(io, icons_dir, .{}) catch return null;
    defer dir.close(io);

    const bytes = dir.readFileAlloc(io, rel, allocator, .limited(max_icon_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer allocator.free(bytes);
    if (bytes.len == 0) return null;

    const b64_len = std.base64.standard.Encoder.calcSize(bytes.len);
    var out: Io.Writer.Allocating = try .initCapacity(allocator, 5 + mime.len + 8 + b64_len);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("data:{s};base64,", .{mime});
    try std.base64.standard.Encoder.encodeWriter(w, bytes);
    return try out.toOwnedSlice();
}

fn slugifyAccountLocal(allocator: Allocator, local: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    var pending_dash = false;
    for (local) |c_raw| {
        const c = std.ascii.toLower(c_raw);
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') {
            if (pending_dash and out.items.len > 0) {
                try out.append(allocator, '-');
            }
            pending_dash = false;
            try out.append(allocator, c);
        } else {
            pending_dash = true;
        }
    }

    var start: usize = 0;
    while (start < out.items.len and out.items[start] == '-') start += 1;
    var end: usize = out.items.len;
    while (end > start and out.items[end - 1] == '-') end -= 1;
    return allocator.dupe(u8, out.items[start..end]);
}

fn estimateViewportHeight(report: *const ListReport) u32 {
    const page_pad: usize = 80; // 28px top + 52px bottom
    const top_bar: usize = 60; // 36px switcher + 24px margin

    const subtotal_rows: usize = if (report.account == null) report.subtotals.len else 0;
    const subtotals_h: usize = 12 + @max(@as(usize, 40), subtotal_rows * 22);
    const summary_h: usize = 61 + 25 + subtotals_h + 26;

    const first_dow: usize = recurrence.dayOfWeek(.{ .year = report.month.year, .month = report.month.month, .day = 1 });
    const total_days: usize = recurrence.daysInMonth(report.month.year, report.month.month);
    const weeks: usize = (first_dow + total_days + 6) / 7;
    const grid_h: usize = weeks * 54 + (if (weeks > 0) (weeks - 1) * 4 else 0);
    const cal_card_h: usize = 8 + 56 + 40 + 21 + grid_h;
    const left_col_h: usize = 8 + summary_h + cal_card_h;

    const row_h: usize = 58;
    const upcoming_h: usize = 36 + (if (report.upcoming.len > 0) report.upcoming.len * row_h else 64);
    const paid_h: usize = if (report.paid.len > 0) 46 + report.paid.len * row_h else 0;
    const right_col_h: usize = 14 + upcoming_h + paid_h;

    const total: usize = page_pad + top_bar + @max(left_col_h, right_col_h);
    return @intCast(@max(min_viewport_height, total));
}

fn resolveCandidatePath(allocator: Allocator, io: Io, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) {
        return allocator.dupe(u8, path);
    }
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    return std.fs.path.join(allocator, &.{ cwd, path });
}

fn isExecutableFile(io: Io, path: []const u8) bool {
    const cwd = Io.Dir.cwd();
    cwd.access(io, path, .{ .execute = true }) catch return false;
    const st = cwd.statFile(io, path, .{}) catch return false;
    return st.kind != .directory;
}

fn makeFileUrl(allocator: Allocator, abs_path: []const u8) ![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("file://");
    for (abs_path) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '/' or c == '-' or c == '_' or c == '.' or c == '~') {
            try w.writeByte(c);
        } else {
            try w.print("%{X:0>2}", .{c});
        }
    }
    return out.toOwnedSlice();
}

fn singleLineSnippet(raw: []const u8, max_len: usize) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return "";
    const end = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
    const line = trimmed[0..end];
    return if (line.len > max_len) line[0..max_len] else line;
}

// ============================================================================
// Tests
// ============================================================================

test "renderHtml emits self-contained static HTML with inline SVG icon, fallback tile, highlight, +1 badge, and escaping" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sample_svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 16 16\"><rect width=\"16\" height=\"16\" fill=\"#0071e3\"/></svg>";
    try tmp.dir.writeFile(io, .{ .sub_path = "svc-alpha.svg", .data = sample_svg });

    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_abs);

    const subs = [_]Subscription{
        .{
            .id = "svc-alpha",
            .name = "Alpha <script>alert(1)</script>",
            .price = 12.50,
            .currency = "CAD",
            .cycle = .monthly,
            .next_charge = "2026-12-15",
            .icon = "icons/svc-alpha.svg",
            .color = "#0071e3",
            .account = "acct-a@example.com",
        },
        .{
            .id = "svc-beta",
            .name = "beta service",
            .price = 25.00,
            .currency = "CAD",
            .cycle = .monthly,
            .next_charge = "2026-12-15",
            .icon = "icons/missing.png",
            .color = "#ffffff",
            .account = "acct-b@example.com",
        },
        .{
            .id = "svc-paid",
            .name = "Gamma Paid",
            .price = 9.99,
            .currency = "CAD",
            .cycle = .monthly,
            .next_charge = "2026-12-03",
            .icon = null,
            .color = null,
            .account = "acct-a@example.com",
        },
    };

    const html = try renderHtml(allocator, io, &subs, .{
        .month = .{ .year = 2026, .month = 12 },
        .today = .{ .year = 2026, .month = 12, .day = 10 },
        .account_filter = null,
        .highlight_id = "svc-beta",
        .default_currency = "CAD",
        .icons_dir = tmp_abs,
        .static_mode = true,
    });
    defer allocator.free(html);

    try std.testing.expect(std.mem.startsWith(u8, html, "<!DOCTYPE html>"));
    try std.testing.expect(std.mem.indexOf(u8, html, "<style>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "--radius-card: 24px;") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<script") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<body class=\"is-static\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "data:image/svg+xml;base64,") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "Alpha &lt;script&gt;alert(1)&lt;/script&gt;") != null);
    // Missing icon falls back to letter tile with light-background dark foreground
    try std.testing.expect(std.mem.indexOf(u8, html, "background-color:#ffffff;color:#1d1d1f") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, ">B</div>") != null);
    // Null icon + null color uses default #6e6e73 with white foreground
    try std.testing.expect(std.mem.indexOf(u8, html, "background-color:#6e6e73;color:#ffffff") != null);
    // Multi-charge day badge and highlight promotion on calendar + row highlight
    try std.testing.expect(std.mem.indexOf(u8, html, "class=\"cal-more-badge\" aria-hidden=\"true\">+1</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<div class=\"cal-icon is-highlighted\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "class=\"sub-row is-highlighted\" data-id=\"svc-beta\"") != null);
    // Paid row has sub-row--paid and green check SVG
    try std.testing.expect(std.mem.indexOf(u8, html, "class=\"sub-row sub-row--paid\" data-id=\"svc-paid\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "class=\"paid-check\"") != null);
    // Exactly 12 spiral rings
    var ring_count: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, html, pos, "<span class=\"spiral-ring\"></span>")) |idx| {
        ring_count += 1;
        pos = idx + 1;
    }
    try std.testing.expectEqual(@as(usize, 12), ring_count);
}

test "renderHtml handles non-static mode, account filter, and empty states" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const subs = [_]Subscription{
        .{
            .id = "paid-only",
            .name = "Earlier Charge",
            .price = 10.0,
            .currency = "USD",
            .cycle = .monthly,
            .next_charge = "2026-12-02",
            .account = "acct-a@example.com",
        },
        .{
            .id = "other-acct",
            .name = "Yearly Plan",
            .price = 50.0,
            .currency = "USD",
            .cycle = .yearly,
            .next_charge = "2026-06-02",
            .account = "acct-b@example.com",
        },
    };

    // Case 1: paid > 0, upcoming == 0
    const html_paid_only = try renderHtml(allocator, io, &subs, .{
        .month = .{ .year = 2026, .month = 12 },
        .today = .{ .year = 2026, .month = 12, .day = 20 },
        .account_filter = "acct-a@example.com",
        .highlight_id = null,
        .default_currency = "USD",
        .icons_dir = "",
        .static_mode = false,
    });
    defer allocator.free(html_paid_only);

    try std.testing.expect(std.mem.indexOf(u8, html_paid_only, "<body>\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, html_paid_only, "No remaining charges this month") != null);
    try std.testing.expect(std.mem.indexOf(u8, html_paid_only, "class=\"sort-pill\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, html_paid_only, "class=\"summary-account-line\"") != null);

    // Case 2: zero occurrences in month for filtered account
    const html_empty = try renderHtml(allocator, io, &subs, .{
        .month = .{ .year = 2026, .month = 12 },
        .today = .{ .year = 2026, .month = 12, .day = 20 },
        .account_filter = "acct-b@example.com",
        .highlight_id = null,
        .default_currency = "USD",
        .icons_dir = "",
        .static_mode = true,
    });
    defer allocator.free(html_empty);

    try std.testing.expect(std.mem.indexOf(u8, html_empty, "No charges this month") != null);
    try std.testing.expect(std.mem.indexOf(u8, html_empty, "Nothing scheduled for acct-b@example.com") != null);
    try std.testing.expect(std.mem.indexOf(u8, html_empty, "id=\"paid-section\"") == null);
}

test "defaultShotPath follows Node naming and slug rules" {
    const allocator = std.testing.allocator;
    const today: Date = .{ .year = 2026, .month = 12, .day = 27 };

    const p1 = try defaultShotPath(allocator, "/tmp/shots", today, null, null);
    defer allocator.free(p1);
    try std.testing.expectEqualStrings("/tmp/shots/2026-12-27.png", p1);

    const p2 = try defaultShotPath(allocator, "/tmp/shots", today, "User.Name+Tag@example.com", null);
    defer allocator.free(p2);
    try std.testing.expectEqualStrings("/tmp/shots/2026-12-27-user-name-tag.png", p2);

    const p3 = try defaultShotPath(allocator, "/tmp/shots", today, "acct_1@example.com", "my-svc");
    defer allocator.free(p3);
    try std.testing.expectEqualStrings("/tmp/shots/2026-12-27-acct_1-my-svc.png", p3);

    const p4 = try defaultShotPath(allocator, "/tmp/shots", today, null, "only-hl");
    defer allocator.free(p4);
    try std.testing.expectEqualStrings("/tmp/shots/2026-12-27-only-hl.png", p4);
}

test "findBrowser honors override path errors, SUBWATCH_BROWSER, and PATH priority" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bin_dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(bin_dir);

    // Create dummy executable files for priority test
    const chrome_path = try std.fs.path.join(allocator, &.{ bin_dir, "google-chrome" });
    defer allocator.free(chrome_path);
    const chromium_path = try std.fs.path.join(allocator, &.{ bin_dir, "chromium" });
    defer allocator.free(chromium_path);

    {
        var f1 = try tmp.dir.createFile(io, "chromium", .{ .permissions = .fromMode(0o755) });
        f1.close(io);
        var f2 = try tmp.dir.createFile(io, "google-chrome", .{ .permissions = .fromMode(0o755) });
        f2.close(io);
    }

    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    var diag: Diagnostic = .{};
    defer diag.deinit(allocator);

    // Bad override path
    try std.testing.expectError(
        error.BrowserNotFound,
        findBrowser(allocator, io, "/nonexistent/subwatch-browser-xyz", &env, &diag),
    );
    try std.testing.expect(diag.message != null);

    // Empty PATH returns BrowserNotFound
    try env.put("PATH", "");
    try std.testing.expectError(
        error.BrowserNotFound,
        findBrowser(allocator, io, null, &env, &diag),
    );

    // PATH prefers google-chrome over chromium
    try env.put("PATH", bin_dir);
    const found_path = try findBrowser(allocator, io, null, &env, &diag);
    defer allocator.free(found_path);
    try std.testing.expectEqualStrings(chrome_path, found_path);

    // SUBWATCH_BROWSER takes precedence over PATH
    try env.put("SUBWATCH_BROWSER", chromium_path);
    const found_env = try findBrowser(allocator, io, null, &env, &diag);
    defer allocator.free(found_env);
    try std.testing.expectEqualStrings(chromium_path, found_env);

    // Explicit override takes precedence over SUBWATCH_BROWSER
    const found_override = try findBrowser(allocator, io, chrome_path, &env, &diag);
    defer allocator.free(found_override);
    try std.testing.expectEqualStrings(chrome_path, found_override);
}

test "cleanIconRelPath rejects traversal and absolute paths" {
    try std.testing.expectEqualStrings("foo.png", cleanIconRelPath("icons/foo.png").?);
    try std.testing.expectEqualStrings("foo.png", cleanIconRelPath("foo.png").?);
    try std.testing.expect(cleanIconRelPath(null) == null);
    try std.testing.expect(cleanIconRelPath("") == null);
    try std.testing.expect(cleanIconRelPath("../secret.png") == null);
    try std.testing.expect(cleanIconRelPath("icons/../secret.png") == null);
    try std.testing.expect(cleanIconRelPath("/etc/passwd") == null);
    try std.testing.expect(cleanIconRelPath("sub\\bad.png") == null);
}

test "estimateViewportHeight keeps normal months at 800 and expands tall months" {
    const allocator = std.testing.allocator;
    var empty_subs: [0]Subscription = .{};
    var empty_rep = try recurrence.buildListReport(
        allocator,
        &empty_subs,
        .{ .year = 2026, .month = 12 },
        .{ .year = 2026, .month = 12, .day = 1 },
        null,
        "CAD",
    );
    defer empty_rep.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 800), estimateViewportHeight(&empty_rep));

    var tall_subs: [20]Subscription = undefined;
    for (&tall_subs, 0..) |*s, idx| {
        s.* = .{
            .id = "svc",
            .name = "Service",
            .price = 10.0,
            .currency = "CAD",
            .cycle = .monthly,
            .next_charge = "2026-12-15",
            .account = "a@example.com",
        };
        _ = idx;
    }
    var tall_rep = try recurrence.buildListReport(
        allocator,
        &tall_subs,
        .{ .year = 2026, .month = 12 },
        .{ .year = 2026, .month = 12, .day = 1 },
        null,
        "CAD",
    );
    defer tall_rep.deinit(allocator);
    const h = estimateViewportHeight(&tall_rep);
    try std.testing.expect(h > 1300);
}
