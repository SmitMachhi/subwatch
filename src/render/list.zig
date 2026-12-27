//! Right-column Upcoming and Paid subscription list HTML renderer.
//!
//! Usage notes:
//! - Omits the Paid section when `report.paid.len == 0`.
//! - Row `title` attribute preserves the UTF-8 em-dash separator verbatim to
//!   match the existing rendered HTML output byte-for-byte.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const recurrence = @import("../recurrence.zig");
const markup = @import("markup.zig");
const icons = @import("icons.zig");

const Occurrence = recurrence.Occurrence;
const ListReport = recurrence.ListReport;
const IconCache = icons.IconCache;

/// Write the `.right-column` containing Upcoming and optional Paid lists.
pub fn writeRightColumn(
    allocator: Allocator,
    w: *Io.Writer,
    accounts: []const []const u8,
    report: *const ListReport,
    highlight_id: ?[]const u8,
    icon_cache: *IconCache,
) !void {
    try w.writeAll("      <section class=\"right-column\" aria-label=\"Subscription charges list\">\n");
    try writeUpcomingSection(allocator, w, accounts, report, highlight_id, icon_cache);
    if (report.paid.len > 0) {
        try writePaidSection(allocator, w, accounts, report, highlight_id, icon_cache);
    }
    try w.writeAll("      </section>\n");
}

fn writeUpcomingSection(
    allocator: Allocator,
    w: *Io.Writer,
    accounts: []const []const u8,
    report: *const ListReport,
    highlight_id: ?[]const u8,
    icon_cache: *IconCache,
) !void {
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
                try markup.writeHtmlEscaped(w, acct);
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
}

fn writePaidSection(
    allocator: Allocator,
    w: *Io.Writer,
    accounts: []const []const u8,
    report: *const ListReport,
    highlight_id: ?[]const u8,
    icon_cache: *IconCache,
) !void {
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
    try markup.writeHtmlEscaped(w, occ.id);
    try w.print("\" style=\"--row-index: {d}\"", .{row_index});
    if (cycle_str.len > 0) {
        try writeRowAccessibilityAttrs(w, occ, is_paid, date_str, price_str, cycle_str);
    }
    try w.writeByte('>');
    try icons.writeAppIcon(w, "sub-icon", occ.name, occ.icon, occ.color, icon_cache);

    try w.writeAll("<div class=\"sub-info\"><div class=\"sub-name\">");
    try markup.writeHtmlEscaped(w, occ.name);
    try w.writeAll("</div><div class=\"sub-meta\"><div class=\"sub-date\">");
    if (is_paid) {
        try w.writeAll("<svg viewBox=\"0 0 12 12\" fill=\"none\" aria-hidden=\"true\" class=\"paid-check\"><path d=\"M2.25 6.3L4.75 8.8L9.75 3.4\" stroke=\"currentColor\" stroke-width=\"1.75\" stroke-linecap=\"round\" stroke-linejoin=\"round\" /></svg>");
    }
    try w.writeAll("<span>");
    try markup.writeHtmlEscaped(w, date_str);
    try w.writeAll("</span></div>");
    try writeRowAccountPill(w, accounts, occ.account);
    try w.writeAll("</div></div>");

    try w.writeAll("<div class=\"sub-price\">");
    try markup.writeHtmlEscaped(w, price_str);
    try w.writeAll("</div></li>");
}

fn writeRowAccountPill(
    w: *Io.Writer,
    accounts: []const []const u8,
    occ_account: ?[]const u8,
) !void {
    const acct_label = occ_account orelse "No account";
    const dot_var = markup.accountDotVar(occ_account, accounts);
    try w.writeAll("<span class=\"account-pill\" title=\"");
    try markup.writeHtmlEscaped(w, acct_label);
    try w.writeAll("\">");
    try markup.writeAccountDot(w, dot_var);
    try w.writeAll("<span class=\"account-pill-text\">");
    try markup.writeHtmlEscaped(w, acct_label);
    try w.writeAll("</span></span>");
}

fn writeRowAccessibilityAttrs(
    w: *Io.Writer,
    occ: Occurrence,
    is_paid: bool,
    date_str: []const u8,
    price_str: []const u8,
    cycle_str: []const u8,
) !void {
    try w.writeAll(" title=\"");
    try markup.writeHtmlEscaped(w, occ.name);
    try w.writeAll(" \xe2\x80\x94 ");
    try markup.writeHtmlEscaped(w, price_str);
    try w.writeAll(" (");
    try markup.writeHtmlEscaped(w, cycle_str);
    try w.writeAll(")\" aria-label=\"");
    try markup.writeHtmlEscaped(w, occ.name);
    try w.writeAll(", ");
    if (is_paid) try w.writeAll("Paid ");
    try markup.writeHtmlEscaped(w, date_str);
    try w.writeAll(", ");
    try markup.writeHtmlEscaped(w, price_str);
    try w.writeAll(", ");
    try markup.writeHtmlEscaped(w, cycle_str);
    if (occ.account) |acct| {
        try w.writeAll(", ");
        try markup.writeHtmlEscaped(w, acct);
    }
    try w.writeByte('"');
}
