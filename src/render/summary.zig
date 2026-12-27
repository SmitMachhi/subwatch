//! Monthly summary total and per-account subtotal HTML renderer.
//!
//! Usage notes:
//! - Renders the `.summary` block at the top of the left column.
//! - Uses `report.account` to switch between a single-account pill and the
//!   multi-account subtotal breakdown.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const recurrence = @import("../recurrence.zig");
const markup = @import("markup.zig");

const Subscription = recurrence.Subscription;
const ListReport = recurrence.ListReport;

/// Write the `.summary` block showing remaining monthly total and subtotals.
pub fn writeSummaryBlock(
    allocator: Allocator,
    w: *Io.Writer,
    subs: []const Subscription,
    accounts: []const []const u8,
    report: *const ListReport,
) !void {
    const total_str = try recurrence.formatCurrency(allocator, report.remaining_total, report.currency);
    defer allocator.free(total_str);

    try w.writeAll("        <div class=\"summary reveal\" style=\"--stagger: 0\">\n");
    try w.writeAll("          <div class=\"summary-total\" id=\"remaining-total\">");
    try markup.writeHtmlEscaped(w, total_str);
    try w.writeAll("</div>\n");
    try w.writeAll("          <div class=\"summary-caption\" id=\"remaining-caption\">Remaining this month</div>\n");
    try w.writeAll("          <div class=\"summary-subtotals\" id=\"summary-subtotals\">");
    try writeSummarySubtotals(allocator, w, subs, accounts, report);
    try w.writeAll("</div>\n        </div>\n");
}

fn writeSummarySubtotals(
    allocator: Allocator,
    w: *Io.Writer,
    subs: []const Subscription,
    accounts: []const []const u8,
    report: *const ListReport,
) !void {
    if (report.account) |selected| {
        const dot_var = markup.accountDotVar(selected, accounts);
        try w.writeAll("<div class=\"summary-account-line\">");
        try markup.writeAccountDot(w, dot_var);
        try w.writeAll("<span>");
        try markup.writeHtmlEscaped(w, selected);
        try w.writeAll("</span></div>");
        return;
    }

    for (report.subtotals) |st| {
        const dot_var = markup.accountDotVar(st.account, accounts);
        const cur = subtotalCurrency(subs, st.account, report.currency);
        const amt_str = try recurrence.formatCurrency(allocator, st.remaining_total, cur);
        defer allocator.free(amt_str);
        const is_zero = st.remaining_total == 0.0;

        try w.writeAll("<div class=\"subtotal-row\">");
        if (st.account) |acct| {
            try w.writeAll("<span class=\"subtotal-label\" title=\"");
            try markup.writeHtmlEscaped(w, acct);
            try w.writeAll("\">");
            try markup.writeAccountDot(w, dot_var);
            try w.writeAll("<span class=\"subtotal-label-text\">");
            try markup.writeHtmlEscaped(w, recurrence.accountLocalPart(acct));
            try w.writeAll("</span></span>");
        } else {
            try w.writeAll("<span class=\"subtotal-label\">");
            try markup.writeAccountDot(w, dot_var);
            try w.writeAll("<span class=\"subtotal-label-text\">No account</span></span>");
        }
        if (is_zero) {
            try w.writeAll("<span class=\"subtotal-amount is-zero\">");
        } else {
            try w.writeAll("<span class=\"subtotal-amount\">");
        }
        try markup.writeHtmlEscaped(w, amt_str);
        try w.writeAll("</span></div>");
    }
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
