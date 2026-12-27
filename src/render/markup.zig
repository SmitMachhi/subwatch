//! Shared HTML escaping and account color dot markup primitives.
//!
//! Usage notes:
//! - Used by HTML section renderers (`html.zig`, `summary.zig`, `icons.zig`,
//!   `calendar.zig`, `list.zig`) to keep escaping and account dots consistent.
//! - Uses `std` and `recurrence.zig`; zero allocations and zero global state.

const std = @import("std");
const Io = std.Io;

const recurrence = @import("../recurrence.zig");

const account_dot_vars = [_][]const u8{
    "var(--acct-dot-0)",
    "var(--acct-dot-1)",
    "var(--acct-dot-2)",
    "var(--acct-dot-3)",
};

/// Map an account label to its CSS custom property color variable.
pub fn accountDotVar(acct: ?[]const u8, accounts: []const []const u8) []const u8 {
    const idx = recurrence.accountColorIndex(acct, accounts) orelse return "var(--acct-dot-none)";
    return account_dot_vars[idx % account_dot_vars.len];
}

/// Write an account dot `<span>` using the supplied CSS custom property value.
pub fn writeAccountDot(w: *Io.Writer, dot_var: []const u8) !void {
    try w.print("<span class=\"account-dot\" aria-hidden=\"true\" style=\"--acct-dot: {s}\"></span>", .{dot_var});
}

/// Write `s` with HTML special characters escaped for element text and attributes.
pub fn writeHtmlEscaped(w: *Io.Writer, s: []const u8) !void {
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
