//! Static self-contained HTML renderer and headless Chromium screenshot capture.
//!
//! Usage notes:
//! - Generates a single HTML5 document with `styles.css` inlined via `@embedFile`,
//!   local icons inlined as `data:<mime>;base64,...` URIs, and zero `<script>` tags.
//! - Uses `std` plus `recurrence.zig` and `icon.zig`; zero external dependencies
//!   and no hidden global mutable state.
//! - `renderHtml`, `defaultShotPath`, and `captureScreenshot` return
//!   allocator-owned slices that the caller must free.
//! - On errors accepting `diag: *Diagnostic`, one clear message is written to `diag`.
//! - Screenshot capture spawns a local Chrome/Chromium binary over
//!   `--remote-debugging-port=0`, connects over loopback TCP using a minimal
//!   RFC 6455 WebSocket client, sets a 1280x800 @ 2x DPR viewport via CDP
//!   `Emulation.setDeviceMetricsOverride`, loads the HTML with
//!   `Page.setDocumentContent`, waits for fonts/images/rAF, captures the full page
//!   with `Page.captureScreenshot` (`captureBeyondViewport: true`), validates PNG
//!   magic bytes, and writes `out_path` atomically.
//! - Browser discovery order: `-browser` flag -> `SUBWATCH_BROWSER` env var ->
//!   `PATH` (`google-chrome`, `google-chrome-stable`, `chromium`,
//!   `chromium-browser`, `chrome`).
//! - Screenshot capture enforces a 30s timeout by racing the CDP session against
//!   `Io.sleep` with `Io.Select` (cancels blocking reads on Linux `std.Io.Threaded`;
//!   falls back to running without timeout enforcement if concurrency is unavailable).
//!
//! Honest limits:
//! - Requires a local Chrome/Chromium binary to capture PNG screenshots.
//! - Passes `--incognito` and `--hide-scrollbars` so policy-installed extensions
//!   do not hang exit and tall pages do not shift by a scrollbar gutter.
//! - Does not pass `--force-device-scale-factor=2` (causes 1-2 CSS px layout shift)
//!   or `--disable-font-subpixel-positioning` (breaks Chromium 161).
//! - Chrome 157 and Chromium 161 may differ slightly in default subpixel glyph
//!   positioning while matching exact layout (`dx=0, dy=0`).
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
const viewport_height: u32 = 800;
const device_scale_factor: u32 = 2;
const max_icon_bytes: usize = 5 * 1024 * 1024;
const max_browser_output_bytes: usize = 256 * 1024;
const max_ws_header_bytes: usize = 16 * 1024;
const max_ws_message_bytes: usize = 64 * 1024 * 1024;
const max_ws_control_bytes: usize = 125;
const browser_timeout_sec: i64 = 30;
const browser_timeout_ms: u64 = @intCast(browser_timeout_sec * 1000);
const default_fallback_bg = "#6e6e73";
const ws_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const png_magic = "\x89PNG\r\n\x1a\n";
const devtools_prefix = "DevTools listening on ";
const wait_ready_expr =
    "(async () => { await document.fonts.ready; " ++
    "await Promise.all(Array.from(document.images).map(img => " ++
    "img.complete ? (img.decode ? img.decode().catch(() => {}) : Promise.resolve()) " ++
    ": new Promise(r => { img.onload = r; img.onerror = r; }))); " ++
    "await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))); " ++
    "return true; })()";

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

/// Render `subs` as static HTML and capture a 2x retina PNG at `out_path` via CDP.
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

    var static_opts = opts;
    static_opts.static_mode = true;
    const html = try renderHtml(allocator, io, subs, static_opts);
    defer allocator.free(html);

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const profile_dir = try std.fmt.allocPrint(allocator, "/tmp/subwatch-shot-{s}", .{rand_hex});
    defer allocator.free(profile_dir);

    Io.Dir.cwd().createDirPath(io, profile_dir) catch |err| {
        diag.set(allocator, "Failed to create temp directory {s}: {s}", .{ profile_dir, @errorName(err) });
        return err;
    };
    defer Io.Dir.cwd().deleteTree(io, profile_dir) catch {};

    const user_data_arg = try std.fmt.allocPrint(allocator, "--user-data-dir={s}", .{profile_dir});
    defer allocator.free(user_data_arg);

    const argv = [_][]const u8{
        browser_path,
        "--headless",
        "--remote-debugging-port=0",
        user_data_arg,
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
        "about:blank",
    };

    var child = std.process.spawn(io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    }) catch |err| {
        diag.set(allocator, "Failed to start browser {s}: {s}", .{ browser_path, @errorName(err) });
        return err;
    };
    defer child.kill(io);

    var job: CdpJob = .{
        .allocator = allocator,
        .io = io,
        .child = &child,
        .html = html,
    };
    defer {
        if (job.png_bytes) |png| allocator.free(png);
        if (job.err_msg) |msg| allocator.free(msg);
    }

    const timed_out = runCdpWithTimeout(io, &job, browser_timeout_ms);
    if (timed_out and job.png_bytes == null) {
        diag.set(allocator, "Timed out capturing screenshot after {d}s.", .{browser_timeout_sec});
        return error.ScreenshotTimeout;
    }
    if (job.err_code) |err| {
        if (job.err_msg) |msg| {
            diag.set(allocator, "{s}", .{msg});
        } else {
            diag.set(allocator, "Screenshot capture failed: {s}", .{@errorName(err)});
        }
        return err;
    }
    const png_bytes = job.png_bytes orelse {
        diag.set(allocator, "Screenshot capture produced no PNG data.", .{});
        return error.ScreenshotFailed;
    };

    try writeFileAtomic(allocator, io, abs_out, png_bytes, diag);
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

// ============================================================================
// CDP WebSocket capture
// ============================================================================

const CdpJob = struct {
    allocator: Allocator,
    io: Io,
    child: *std.process.Child,
    html: []const u8,
    png_bytes: ?[]u8 = null,
    err_msg: ?[]u8 = null,
    err_code: ?anyerror = null,

    fn setError(self: *CdpJob, err: anyerror, comptime fmt: []const u8, args: anytype) void {
        if (self.err_msg) |old| self.allocator.free(old);
        self.err_msg = std.fmt.allocPrint(self.allocator, fmt, args) catch null;
        self.err_code = err;
    }
};

const CaptureOutcome = union(enum) {
    cdp: void,
    timer: void,
};

fn cdpTask(job: *CdpJob) void {
    captureViaCdp(job) catch |err| {
        if (job.err_code == null) {
            job.setError(err, "Screenshot capture failed: {s}", .{@errorName(err)});
        }
    };
}

fn sleepTask(io: Io, timeout_ms: u64) void {
    const ms: i64 = if (timeout_ms > std.math.maxInt(i64)) std.math.maxInt(i64) else @intCast(timeout_ms);
    Io.sleep(io, .fromMilliseconds(ms), .awake) catch {};
}

fn runCdpWithTimeout(io: Io, job: *CdpJob, timeout_ms: u64) bool {
    var select_buf: [2]CaptureOutcome = undefined;
    var select = Io.Select(CaptureOutcome).init(io, &select_buf);

    select.concurrent(.cdp, cdpTask, .{job}) catch {
        cdpTask(job);
        return false;
    };
    select.concurrent(.timer, sleepTask, .{ io, timeout_ms }) catch {
        while (select.cancel()) |_| {}
        cdpTask(job);
        return false;
    };

    const first = select.await() catch {
        while (select.cancel()) |_| {}
        return true;
    };
    while (select.cancel()) |_| {}
    return first == .timer;
}

const WsEndpoint = struct {
    addr: Io.net.IpAddress,
    host_header: []u8,
    path: []u8,

    fn deinit(self: *WsEndpoint, allocator: Allocator) void {
        allocator.free(self.host_header);
        allocator.free(self.path);
    }
};

fn readDevToolsEndpoint(job: *CdpJob) !WsEndpoint {
    const stderr_file = job.child.stderr orelse {
        job.setError(error.ScreenshotFailed, "Browser stderr pipe is unavailable.", .{});
        return error.ScreenshotFailed;
    };

    var read_buf: [4096]u8 = undefined;
    var file_reader = stderr_file.readerStreaming(job.io, &read_buf);
    var err_acc: std.ArrayList(u8) = .empty;
    defer err_acc.deinit(job.allocator);
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(job.allocator);

    var total_read: usize = 0;
    var chunk: [1024]u8 = undefined;
    while (total_read < max_browser_output_bytes) {
        const n = file_reader.interface.readSliceShort(&chunk) catch |err| {
            const real_err = file_reader.err orelse err;
            if (real_err == error.Canceled) return error.Canceled;
            const snippet = singleLineSnippet(err_acc.items, 200);
            if (snippet.len > 0) {
                job.setError(error.ScreenshotFailed, "Failed reading browser stderr: {s} ({s})", .{ @errorName(real_err), snippet });
            } else {
                job.setError(error.ScreenshotFailed, "Failed reading browser stderr: {s}", .{@errorName(real_err)});
            }
            return error.ScreenshotFailed;
        };
        if (n == 0) break;
        total_read += n;

        const slice = chunk[0..n];
        if (err_acc.items.len < 4096) {
            const take = @min(slice.len, 4096 - err_acc.items.len);
            try err_acc.appendSlice(job.allocator, slice[0..take]);
        }

        var pos: usize = 0;
        while (pos < slice.len) {
            const nl = std.mem.indexOfScalarPos(u8, slice, pos, '\n');
            const seg = if (nl) |idx| slice[pos..idx] else slice[pos..];
            try line_buf.appendSlice(job.allocator, seg);
            if (nl) |idx| {
                if (try parseDevToolsLine(job.allocator, line_buf.items)) |ep| {
                    return ep;
                }
                line_buf.clearRetainingCapacity();
                pos = idx + 1;
            } else {
                break;
            }
        }
    }

    if (line_buf.items.len > 0) {
        if (try parseDevToolsLine(job.allocator, line_buf.items)) |ep| {
            return ep;
        }
    }

    const snippet = singleLineSnippet(err_acc.items, 200);
    if (snippet.len > 0) {
        job.setError(error.ScreenshotFailed, "Browser exited before DevTools was ready: {s}", .{snippet});
    } else {
        job.setError(error.ScreenshotFailed, "Browser exited before printing DevTools WebSocket URL.", .{});
    }
    return error.ScreenshotFailed;
}

fn parseDevToolsLine(allocator: Allocator, raw_line: []const u8) !?WsEndpoint {
    const marker = std.mem.indexOf(u8, raw_line, devtools_prefix) orelse return null;
    const after = raw_line[marker + devtools_prefix.len ..];
    const url_end = std.mem.indexOfAny(u8, after, " \t\r\n") orelse after.len;
    const url = after[0..url_end];
    if (!std.mem.startsWith(u8, url, "ws://")) return null;

    const rest = url["ws://".len..];
    const slash_idx = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash_idx];
    const path = if (slash_idx < rest.len) rest[slash_idx..] else "/";

    const parsed_addr = parseLoopbackAuthority(authority) orelse return null;
    const host_header = try allocator.dupe(u8, parsed_addr.host_header);
    errdefer allocator.free(host_header);
    const path_copy = try allocator.dupe(u8, path);
    return .{
        .addr = parsed_addr.addr,
        .host_header = host_header,
        .path = path_copy,
    };
}

const ParsedAuthority = struct {
    addr: Io.net.IpAddress,
    host_header: []const u8,
};

fn parseLoopbackAuthority(authority: []const u8) ?ParsedAuthority {
    if (authority.len == 0) return null;
    if (authority[0] == '[') {
        const close_bracket = std.mem.indexOfScalar(u8, authority, ']') orelse return null;
        if (close_bracket + 2 > authority.len or authority[close_bracket + 1] != ':') return null;
        const host = authority[1..close_bracket];
        const port_str = authority[close_bracket + 2 ..];
        const port = std.fmt.parseInt(u16, port_str, 10) catch return null;
        if (port == 0) return null;
        const addr = Io.net.IpAddress.parseIp6(host, port) catch return null;
        return .{ .addr = addr, .host_header = authority[0 .. close_bracket + 1] };
    }
    const colon = std.mem.lastIndexOfScalar(u8, authority, ':') orelse return null;
    const host = authority[0..colon];
    const port_str = authority[colon + 1 ..];
    const port = std.fmt.parseInt(u16, port_str, 10) catch return null;
    if (port == 0) return null;
    const addr = Io.net.IpAddress.parseIp4(host, port) catch return null;
    return .{ .addr = addr, .host_header = authority };
}

const WsClient = struct {
    allocator: Allocator,
    io: Io,
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    next_id: u64 = 1,

    fn handshake(self: *WsClient, host_header: []const u8, path: []const u8) !void {
        var key_raw: [16]u8 = undefined;
        self.io.random(&key_raw);
        var key_buf: [std.base64.standard.Encoder.calcSize(key_raw.len)]u8 = undefined;
        const key_b64 = std.base64.standard.Encoder.encode(&key_buf, &key_raw);

        const w = &self.writer.interface;
        try w.print(
            "GET {s} HTTP/1.1\r\n" ++
                "Host: {s}\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Key: {s}\r\n" ++
                "Sec-WebSocket-Version: 13\r\n\r\n",
            .{ path, host_header, key_b64 },
        );
        try w.flush();

        const r = &self.reader.interface;
        var header_bytes: usize = 0;
        var line_index: usize = 0;
        var status_ok = false;
        var accept_ok = false;

        var sha1 = std.crypto.hash.Sha1.init(.{});
        sha1.update(key_b64);
        sha1.update(ws_guid);
        var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
        sha1.final(&digest);
        var expected_buf: [std.base64.standard.Encoder.calcSize(digest.len)]u8 = undefined;
        const expected_accept = std.base64.standard.Encoder.encode(&expected_buf, &digest);

        while (true) {
            const raw_line = r.takeDelimiterInclusive('\n') catch {
                if (self.reader.err) |e| {
                    if (e == error.Canceled) return error.Canceled;
                }
                return error.WsHandshakeFailed;
            };
            header_bytes += raw_line.len;
            if (header_bytes > max_ws_header_bytes) return error.WsHandshakeFailed;

            const line = std.mem.trimEnd(u8, raw_line, "\r\n");
            if (line.len == 0) break;

            if (line_index == 0) {
                var tok = std.mem.tokenizeScalar(u8, line, ' ');
                const version = tok.next() orelse return error.WsHandshakeFailed;
                const status = tok.next() orelse return error.WsHandshakeFailed;
                if (!std.mem.startsWith(u8, version, "HTTP/1.")) return error.WsHandshakeFailed;
                if (!std.mem.eql(u8, status, "101")) return error.WsHandshakeFailed;
                status_ok = true;
            } else if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
                const name = std.mem.trim(u8, line[0..colon], " \t");
                const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
                if (std.ascii.eqlIgnoreCase(name, "sec-websocket-accept")) {
                    if (!std.mem.eql(u8, value, expected_accept)) {
                        return error.WsHandshakeFailed;
                    }
                    accept_ok = true;
                }
            }
            line_index += 1;
        }

        if (!status_ok or !accept_ok) return error.WsHandshakeFailed;
    }

    fn sendFrame(self: *WsClient, opcode: u8, payload: []const u8) !void {
        var mask: [4]u8 = undefined;
        self.io.random(&mask);

        const w = &self.writer.interface;
        var hdr: [14]u8 = undefined;
        var hdr_len: usize = 2;
        hdr[0] = 0x80 | (opcode & 0x0F);
        if (payload.len < 126) {
            hdr[1] = 0x80 | @as(u8, @intCast(payload.len));
        } else if (payload.len <= std.math.maxInt(u16)) {
            hdr[1] = 0x80 | 126;
            std.mem.writeInt(u16, hdr[2..4], @intCast(payload.len), .big);
            hdr_len = 4;
        } else {
            hdr[1] = 0x80 | 127;
            std.mem.writeInt(u64, hdr[2..10], payload.len, .big);
            hdr_len = 10;
        }
        @memcpy(hdr[hdr_len .. hdr_len + 4], &mask);
        hdr_len += 4;
        try w.writeAll(hdr[0..hdr_len]);

        var masked_buf: [4096]u8 = undefined;
        var offset: usize = 0;
        while (offset < payload.len) {
            const n = @min(masked_buf.len, payload.len - offset);
            for (0..n) |i| {
                masked_buf[i] = payload[offset + i] ^ mask[(offset + i) & 3];
            }
            try w.writeAll(masked_buf[0..n]);
            offset += n;
        }
        try w.flush();
    }

    fn recvTextMessage(self: *WsClient) ![]u8 {
        const r = &self.reader.interface;
        var msg: std.ArrayList(u8) = .empty;
        errdefer msg.deinit(self.allocator);
        var started = false;

        while (true) {
            var hdr: [2]u8 = undefined;
            try r.readSliceAll(&hdr);

            const fin = (hdr[0] & 0x80) != 0;
            const rsv = hdr[0] & 0x70;
            const opcode = hdr[0] & 0x0F;
            const masked = (hdr[1] & 0x80) != 0;
            const len_byte = hdr[1] & 0x7F;
            if (rsv != 0) return error.WsProtocolError;

            const payload_len: usize = switch (len_byte) {
                126 => blk: {
                    var ext: [2]u8 = undefined;
                    try r.readSliceAll(&ext);
                    break :blk std.mem.readInt(u16, &ext, .big);
                },
                127 => blk: {
                    var ext: [8]u8 = undefined;
                    try r.readSliceAll(&ext);
                    const full = std.mem.readInt(u64, &ext, .big);
                    if (full > max_ws_message_bytes) return error.WsMessageTooLarge;
                    break :blk @intCast(full);
                },
                else => len_byte,
            };
            if (payload_len > max_ws_message_bytes) return error.WsMessageTooLarge;

            var mask: [4]u8 = undefined;
            if (masked) try r.readSliceAll(&mask);

            switch (opcode) {
                0x8 => return error.WsClosed,
                0x9 => {
                    if (payload_len > max_ws_control_bytes) return error.WsProtocolError;
                    var ping_buf: [max_ws_control_bytes]u8 = undefined;
                    const ping_data = ping_buf[0..payload_len];
                    try r.readSliceAll(ping_data);
                    if (masked) unmaskInPlace(ping_data, mask);
                    try self.sendFrame(0xA, ping_data);
                },
                0xA => {
                    var discard: [1024]u8 = undefined;
                    var rem = payload_len;
                    while (rem > 0) {
                        const n = @min(discard.len, rem);
                        try r.readSliceAll(discard[0..n]);
                        rem -= n;
                    }
                },
                0x0, 0x1, 0x2 => {
                    if (opcode == 0x0) {
                        if (!started) return error.WsProtocolError;
                    } else {
                        if (started) return error.WsProtocolError;
                        started = true;
                    }
                    if (payload_len > max_ws_message_bytes - msg.items.len) {
                        return error.WsMessageTooLarge;
                    }
                    const start = msg.items.len;
                    try msg.resize(self.allocator, start + payload_len);
                    const dest = msg.items[start .. start + payload_len];
                    try r.readSliceAll(dest);
                    if (masked) unmaskInPlace(dest, mask);
                    if (fin) return msg.toOwnedSlice(self.allocator);
                },
                else => return error.WsProtocolError,
            }
        }
    }

    fn call(
        self: *WsClient,
        job: *CdpJob,
        method: []const u8,
        session_id: ?[]const u8,
        params_json: ?[]const u8,
        result_path: []const []const u8,
        check_exception_details: bool,
    ) !?[]u8 {
        const cid = self.next_id;
        self.next_id += 1;

        var out: Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        const w = &out.writer;
        try w.print("{{\"id\":{d},\"method\":", .{cid});
        try std.json.Stringify.encodeJsonString(method, .{}, w);
        if (session_id) |sid| {
            try w.writeAll(",\"sessionId\":");
            try std.json.Stringify.encodeJsonString(sid, .{}, w);
        }
        if (params_json) |params| {
            try w.writeAll(",\"params\":");
            try w.writeAll(params);
        }
        try w.writeByte('}');

        try self.sendFrame(0x1, out.written());

        while (true) {
            const raw = try self.recvTextMessage();
            defer self.allocator.free(raw);

            var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{}) catch {
                job.setError(error.ScreenshotFailed, "Invalid JSON from CDP during {s}.", .{method});
                return error.ScreenshotFailed;
            };
            defer parsed.deinit();

            if (parsed.value != .object) continue;
            const obj = parsed.value.object;
            const id_val = obj.get("id") orelse continue;
            if (id_val != .integer or id_val.integer != @as(i64, @intCast(cid))) continue;

            if (obj.get("error")) |err_val| {
                const err_msg = if (err_val == .object)
                    if (err_val.object.get("message")) |m|
                        if (m == .string) m.string else "unknown error"
                    else
                        "unknown error"
                else
                    "unknown error";
                job.setError(error.ScreenshotFailed, "CDP error in {s}: {s}", .{ method, err_msg });
                return error.ScreenshotFailed;
            }

            const result_val = obj.get("result") orelse {
                if (result_path.len == 0) return null;
                job.setError(error.ScreenshotFailed, "CDP response for {s} is missing result.", .{method});
                return error.ScreenshotFailed;
            };

            if (check_exception_details and result_val == .object) {
                if (result_val.object.get("exceptionDetails") != null) {
                    job.setError(error.ScreenshotFailed, "Page evaluation failed during {s}.", .{method});
                    return error.ScreenshotFailed;
                }
            }

            if (result_path.len == 0) return null;
            var cur = result_val;
            for (result_path) |key| {
                if (cur != .object) {
                    job.setError(error.ScreenshotFailed, "CDP response for {s} is missing field {s}.", .{ method, key });
                    return error.ScreenshotFailed;
                }
                cur = cur.object.get(key) orelse {
                    job.setError(error.ScreenshotFailed, "CDP response for {s} is missing field {s}.", .{ method, key });
                    return error.ScreenshotFailed;
                };
            }
            if (cur != .string) {
                job.setError(error.ScreenshotFailed, "CDP response for {s} had non-string result field.", .{method});
                return error.ScreenshotFailed;
            }
            return try self.allocator.dupe(u8, cur.string);
        }
    }
};

fn unmaskInPlace(buf: []u8, mask: [4]u8) void {
    for (buf, 0..) |*b, i| {
        b.* ^= mask[i & 3];
    }
}

fn captureViaCdp(job: *CdpJob) !void {
    const allocator = job.allocator;

    var ep = try readDevToolsEndpoint(job);
    defer ep.deinit(allocator);

    var stream = ep.addr.connect(job.io, .{ .mode = .stream }) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        job.setError(error.ScreenshotFailed, "Failed to connect to DevTools WebSocket: {s}", .{@errorName(err)});
        return error.ScreenshotFailed;
    };
    defer stream.close(job.io);

    var read_buf: [max_ws_header_bytes]u8 = undefined;
    var write_buf: [4096]u8 = undefined;
    var ws: WsClient = .{
        .allocator = allocator,
        .io = job.io,
        .stream = stream,
        .reader = stream.reader(job.io, &read_buf),
        .writer = stream.writer(job.io, &write_buf),
    };

    ws.handshake(ep.host_header, ep.path) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        job.setError(error.ScreenshotFailed, "DevTools WebSocket handshake failed: {s}", .{@errorName(err)});
        return error.ScreenshotFailed;
    };

    // 1. Target.createTarget
    const target_id = (try ws.call(
        job,
        "Target.createTarget",
        null,
        "{\"url\":\"about:blank\"}",
        &.{"targetId"},
        false,
    )) orelse return error.ScreenshotFailed;
    defer allocator.free(target_id);

    // 2. Target.attachToTarget
    var attach_params: Io.Writer.Allocating = .init(allocator);
    defer attach_params.deinit();
    try attach_params.writer.writeAll("{\"targetId\":");
    try std.json.Stringify.encodeJsonString(target_id, .{}, &attach_params.writer);
    try attach_params.writer.writeAll(",\"flatten\":true}");

    const session_id = (try ws.call(
        job,
        "Target.attachToTarget",
        null,
        attach_params.written(),
        &.{"sessionId"},
        false,
    )) orelse return error.ScreenshotFailed;
    defer allocator.free(session_id);

    // 3. Emulation.setDeviceMetricsOverride
    const metrics_params = try std.fmt.allocPrint(
        allocator,
        "{{\"width\":{d},\"height\":{d},\"deviceScaleFactor\":{d},\"mobile\":false}}",
        .{ viewport_width, viewport_height, device_scale_factor },
    );
    defer allocator.free(metrics_params);
    _ = try ws.call(job, "Emulation.setDeviceMetricsOverride", session_id, metrics_params, &.{}, false);

    // 4. Emulation.setEmulatedMedia
    _ = try ws.call(
        job,
        "Emulation.setEmulatedMedia",
        session_id,
        "{\"features\":[{\"name\":\"prefers-reduced-motion\",\"value\":\"reduce\"}]}",
        &.{},
        false,
    );

    // 5. Page.getFrameTree
    const frame_id = (try ws.call(
        job,
        "Page.getFrameTree",
        session_id,
        null,
        &.{ "frameTree", "frame", "id" },
        false,
    )) orelse return error.ScreenshotFailed;
    defer allocator.free(frame_id);

    // 6. Page.setDocumentContent
    var content_params: Io.Writer.Allocating = .init(allocator);
    defer content_params.deinit();
    try content_params.writer.writeAll("{\"frameId\":");
    try std.json.Stringify.encodeJsonString(frame_id, .{}, &content_params.writer);
    try content_params.writer.writeAll(",\"html\":");
    try std.json.Stringify.encodeJsonString(job.html, .{}, &content_params.writer);
    try content_params.writer.writeByte('}');
    _ = try ws.call(job, "Page.setDocumentContent", session_id, content_params.written(), &.{}, false);

    // 7. Runtime.evaluate (wait for fonts, images, and two animation frames)
    var eval_params: Io.Writer.Allocating = .init(allocator);
    defer eval_params.deinit();
    try eval_params.writer.writeAll("{\"expression\":");
    try std.json.Stringify.encodeJsonString(wait_ready_expr, .{}, &eval_params.writer);
    try eval_params.writer.writeAll(",\"awaitPromise\":true}");
    _ = try ws.call(job, "Runtime.evaluate", session_id, eval_params.written(), &.{}, true);

    // 8. Page.captureScreenshot
    const b64_png = (try ws.call(
        job,
        "Page.captureScreenshot",
        session_id,
        "{\"format\":\"png\",\"captureBeyondViewport\":true}",
        &.{"data"},
        false,
    )) orelse return error.ScreenshotFailed;
    defer allocator.free(b64_png);

    // 9. Decode and validate PNG magic bytes
    const png_len = std.base64.standard.Decoder.calcSizeForSlice(b64_png) catch {
        job.setError(error.ScreenshotFailed, "Browser returned invalid base64 PNG data.", .{});
        return error.ScreenshotFailed;
    };
    const png_bytes = try allocator.alloc(u8, png_len);
    errdefer allocator.free(png_bytes);
    std.base64.standard.Decoder.decode(png_bytes, b64_png) catch {
        job.setError(error.ScreenshotFailed, "Browser returned invalid base64 PNG data.", .{});
        return error.ScreenshotFailed;
    };
    if (png_bytes.len < png_magic.len or !std.mem.eql(u8, png_bytes[0..png_magic.len], png_magic)) {
        job.setError(error.ScreenshotFailed, "Browser returned data without valid PNG signature.", .{});
        return error.ScreenshotFailed;
    }

    job.png_bytes = png_bytes;

    // 10. Best-effort graceful browser shutdown (errors intentionally ignored; defer kills child).
    _ = ws.call(job, "Browser.close", null, null, &.{}, false) catch {};
    job.err_code = null;
    if (job.err_msg) |msg| {
        allocator.free(msg);
        job.err_msg = null;
    }
}

fn writeFileAtomic(
    allocator: Allocator,
    io: Io,
    abs_out: []const u8,
    bytes: []const u8,
    diag: *Diagnostic,
) !void {
    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{s}", .{ abs_out, rand_hex });
    defer allocator.free(tmp_path);

    var file = Io.Dir.cwd().createFile(io, tmp_path, .{
        .exclusive = true,
        .truncate = true,
        .permissions = .fromMode(0o644),
    }) catch |err| {
        diag.set(allocator, "Failed to create temporary screenshot file {s}: {s}", .{ tmp_path, @errorName(err) });
        return err;
    };

    var closed = false;
    errdefer {
        if (!closed) file.close(io);
        Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    }

    file.writeStreamingAll(io, bytes) catch |err| {
        diag.set(allocator, "Failed to write screenshot {s}: {s}", .{ abs_out, @errorName(err) });
        return err;
    };
    file.close(io);
    closed = true;

    Io.Dir.renameAbsolute(tmp_path, abs_out, io) catch |err| {
        diag.set(allocator, "Failed to move screenshot into place at {s}: {s}", .{ abs_out, @errorName(err) });
        return err;
    };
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

fn singleLineSnippet(raw: []const u8, max_len: usize) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return "";
    const end = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
    const line = trimmed[0..end];
    return if (line.len > max_len) line[0..max_len] else line;
}
