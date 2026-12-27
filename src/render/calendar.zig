//! Desk/notepad calendar card and 7-column charge grid HTML renderer.
//!
//! Usage notes:
//! - Emits spiral binding rings, month header with static nav chevrons, weekday
//!   labels, and a 7-column grid showing leading, current, and trailing days.
//! - Individual day cell markup is delegated to `calendar_cell.zig`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const recurrence = @import("../recurrence.zig");
const icons = @import("icons.zig");
const cell = @import("calendar_cell.zig");

const Date = recurrence.Date;
const YearMonth = recurrence.YearMonth;
const Occurrence = recurrence.Occurrence;
const ListReport = recurrence.ListReport;
const IconCache = icons.IconCache;

const spiral_count: usize = 12;
const weekday_labels = [_][]const u8{
    "Sun",
    "Mon",
    "Tue",
    "Wed",
    "Thu",
    "Fri",
    "Sat",
};

/// Write the complete `.calendar-card` markup for `report.month`.
pub fn writeCalendarCard(
    allocator: Allocator,
    w: *Io.Writer,
    report: *const ListReport,
    highlight_id: ?[]const u8,
    icon_cache: *IconCache,
) !void {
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
    try w.writeAll("        </div>\n");
}

fn groupChargesByDay(
    allocator: Allocator,
    by_day: *[32]std.ArrayList(Occurrence),
    report: *const ListReport,
) !void {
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
}

fn writeCalendarGrid(
    allocator: Allocator,
    w: *Io.Writer,
    report: *const ListReport,
    highlight_id: ?[]const u8,
    icon_cache: *IconCache,
) !void {
    var by_day: [32]std.ArrayList(Occurrence) = @splat(.empty);
    defer {
        for (&by_day) |*list| list.deinit(allocator);
    }
    try groupChargesByDay(allocator, &by_day, report);

    const ym = report.month;
    const first_dow: usize = recurrence.dayOfWeek(.{ .year = ym.year, .month = ym.month, .day = 1 });
    const total_days: usize = recurrence.daysInMonth(ym.year, ym.month);

    try w.writeAll("          <div class=\"calendar-grid\" id=\"calendar-grid\" role=\"grid\" aria-label=\"Subscription charge calendar\">");
    try writeLeadingDays(w, ym, first_dow, report.today);
    try writeMonthDays(w, ym, total_days, &by_day, report.today, highlight_id, icon_cache);
    const trailing = (7 - ((first_dow + total_days) % 7)) % 7;
    try writeTrailingDays(w, ym, trailing, report.today);
    try w.writeAll("</div>\n");
}

fn writeLeadingDays(w: *Io.Writer, ym: YearMonth, first_dow: usize, today: Date) !void {
    const prev_ym = recurrence.addMonths(ym, -1);
    const prev_days: usize = recurrence.daysInMonth(prev_ym.year, prev_ym.month);
    var i: usize = first_dow;
    while (i > 0) {
        i -= 1;
        const d: u8 = @intCast(prev_days - i);
        const cell_date: Date = .{ .year = prev_ym.year, .month = prev_ym.month, .day = d };
        try cell.writeEmptyDayCell(w, d, true, cell_date.eql(today));
    }
}

fn writeMonthDays(
    w: *Io.Writer,
    ym: YearMonth,
    total_days: usize,
    by_day: *const [32]std.ArrayList(Occurrence),
    today: Date,
    highlight_id: ?[]const u8,
    icon_cache: *IconCache,
) !void {
    var day_num: usize = 1;
    while (day_num <= total_days) : (day_num += 1) {
        const d: u8 = @intCast(day_num);
        const cell_date: Date = .{ .year = ym.year, .month = ym.month, .day = d };
        const is_today = cell_date.eql(today);
        const charges = by_day[day_num].items;
        if (charges.len == 0) {
            try cell.writeEmptyDayCell(w, d, false, is_today);
        } else {
            try cell.writeChargedDayCell(w, cell_date, d, is_today, charges, highlight_id, icon_cache);
        }
    }
}

fn writeTrailingDays(w: *Io.Writer, ym: YearMonth, trailing: usize, today: Date) !void {
    const next_ym = recurrence.addMonths(ym, 1);
    var td: usize = 1;
    while (td <= trailing) : (td += 1) {
        const d: u8 = @intCast(td);
        const cell_date: Date = .{ .year = next_ym.year, .month = next_ym.month, .day = d };
        try cell.writeEmptyDayCell(w, d, true, cell_date.eql(today));
    }
}
