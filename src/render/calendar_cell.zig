//! Individual calendar day cell and charge tooltip label HTML renderer.
//!
//! Usage notes:
//! - Empty days render as `.day-cell[.is-outside][.is-today]`.
//! - Charged days select `highlight_id` when present on that date, otherwise
//!   the first charge in `(date asc, name asc)` order, and add a `+N` badge.

const std = @import("std");
const Io = std.Io;

const recurrence = @import("../recurrence.zig");
const markup = @import("markup.zig");
const icons = @import("icons.zig");

const Date = recurrence.Date;
const Occurrence = recurrence.Occurrence;
const IconCache = icons.IconCache;

/// Write a calendar day cell containing one or more subscription charges.
pub fn writeChargedDayCell(
    w: *Io.Writer,
    cell_date: Date,
    day: u8,
    is_today: bool,
    charges: []const Occurrence,
    highlight_id: ?[]const u8,
    icon_cache: *IconCache,
) !void {
    const primary = pickPrimaryCharge(charges, highlight_id);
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

    const icon_class = if (is_hl) "cal-icon is-highlighted" else "cal-icon";
    try icons.writeAppIcon(w, icon_class, primary.name, primary.icon, primary.color, icon_cache);

    if (charges.len > 1) {
        try w.print(
            "<span class=\"cal-more-badge\" aria-hidden=\"true\">+{d}</span>",
            .{charges.len - 1},
        );
    }

    try w.writeAll("</div>");
    if (is_today) {
        try w.print("<span class=\"day-charge-num day-charge-num--today\">{d}</span>", .{day});
    } else {
        try w.print("<span class=\"day-charge-num\">{d}</span>", .{day});
    }
    try w.writeAll("</div></div>");
}

/// Write a calendar day cell with no subscription charges.
pub fn writeEmptyDayCell(w: *Io.Writer, day: u8, is_outside: bool, is_today: bool) !void {
    try w.writeAll("<div class=\"day-cell");
    if (is_outside) try w.writeAll(" is-outside");
    if (is_today) try w.writeAll(" is-today");
    try w.print("\" role=\"gridcell\"><span class=\"day-num\">{d}</span></div>", .{day});
}

fn pickPrimaryCharge(charges: []const Occurrence, highlight_id: ?[]const u8) Occurrence {
    if (highlight_id) |hl| {
        for (charges) |c| {
            if (std.mem.eql(u8, c.id, hl)) return c;
        }
    }
    return charges[0];
}

fn writeDayChargesLabel(w: *Io.Writer, date: Date, charges: []const Occurrence) !void {
    var date_buf: [64]u8 = undefined;
    const date_str = recurrence.formatRowDate(&date_buf, date);
    try markup.writeHtmlEscaped(w, date_str);
    try w.writeAll(": ");
    for (charges, 0..) |c, idx| {
        if (idx > 0) try w.writeAll(", ");
        try markup.writeHtmlEscaped(w, c.name);
    }
}
