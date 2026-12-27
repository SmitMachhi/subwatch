//! Static self-contained HTML5 document assembler.
//!
//! Usage notes:
//! - Caller passes the concatenated CSS text explicitly so this module stays
//!   decoupled from stylesheet file paths.
//! - Zero `<script>` tags; static controls use non-interactive `<span>` elements.
//! - `renderHtml` returns an allocator-owned slice the caller must free.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const recurrence = @import("../recurrence.zig");
const markup = @import("markup.zig");
const icons = @import("icons.zig");
const summary = @import("summary.zig");
const calendar = @import("calendar.zig");
const list = @import("list.zig");

const Date = recurrence.Date;
const YearMonth = recurrence.YearMonth;
const Subscription = recurrence.Subscription;
const ListReport = recurrence.ListReport;
const IconCache = icons.IconCache;

/// Options controlling rendered month, filtering, highlight, icons, and static mode.
pub const RenderOptions = struct {
    month: YearMonth,
    today: Date,
    account_filter: ?[]const u8,
    highlight_id: ?[]const u8,
    default_currency: []const u8,
    icons_dir: []const u8,
    static_mode: bool,
};

/// Render a self-contained static HTML5 document with `styles_css` inlined.
pub fn renderHtml(
    allocator: Allocator,
    io: Io,
    subs: []const Subscription,
    opts: RenderOptions,
    styles_css: []const u8,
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

    try writeDocumentHead(w, styles_css, opts.static_mode);
    try w.writeAll("  <div class=\"page\">\n");
    try writeTopBar(w, accounts, report.account);
    try w.writeAll("    <main class=\"layout\" id=\"app\">\n");
    try writeLeftColumn(allocator, w, subs, accounts, &report, opts.highlight_id, &icon_cache);
    try list.writeRightColumn(allocator, w, accounts, &report, opts.highlight_id, &icon_cache);
    try w.writeAll("    </main>\n");
    try w.writeAll("  </div>\n</body>\n</html>\n");
    return out.toOwnedSlice();
}

fn writeDocumentHead(w: *Io.Writer, styles_css: []const u8, static_mode: bool) !void {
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
    if (static_mode) {
        try w.writeAll("<body class=\"is-static\">\n");
    } else {
        try w.writeAll("<body>\n");
    }
}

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
        const dot_var = markup.accountDotVar(acct, accounts);
        const local = recurrence.accountLocalPart(acct);

        try w.print("<span class=\"account-tab\" role=\"tab\" aria-selected=\"{s}\" title=\"", .{
            if (is_selected) "true" else "false",
        });
        try markup.writeHtmlEscaped(w, acct);
        try w.writeAll("\">");
        try markup.writeAccountDot(w, dot_var);
        try w.writeAll("<span>");
        try markup.writeHtmlEscaped(w, local);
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
    try summary.writeSummaryBlock(allocator, w, subs, accounts, report);
    try calendar.writeCalendarCard(allocator, w, report, highlight_id, icon_cache);
    try w.writeAll("      </section>\n");
}
