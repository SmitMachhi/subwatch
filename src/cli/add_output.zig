//! JSON and text output formatting for the `-add` CLI action.

const std = @import("std");
const rec = @import("../recurrence.zig");
const format = @import("format.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Subscription = rec.Subscription;

pub const AddResult = struct {
    added: Subscription,
    icon_path: []const u8,
    icon_source: []const u8,
    warnings: []const []const u8,
};

pub fn writeJson(w: *Io.Writer, res: *const AddResult) !void {
    try w.writeAll("{\n  \"action\": \"add\",\n  \"subscription\": ");
    try format.writeJsonSubscription(w, res.added, "  ");
    try w.writeAll(",\n  \"iconSource\": ");
    try format.writeJsonStr(w, res.icon_source);
    if (res.warnings.len == 1) {
        try w.writeAll(",\n  \"warning\": ");
        try format.writeJsonStr(w, res.warnings[0]);
    } else if (res.warnings.len > 1) {
        try w.writeAll(",\n  \"warnings\": [\n");
        for (res.warnings, 0..) |warn, idx| {
            try w.writeAll("    ");
            try format.writeJsonStr(w, warn);
            try w.writeAll(if (idx + 1 < res.warnings.len) ",\n" else "\n");
        }
        try w.writeAll("  ]");
    }
    try w.writeAll("\n}\n");
}

pub fn writeText(tmp: Allocator, w: *Io.Writer, account: []const u8, res: *const AddResult) !void {
    var cycle_buf: [64]u8 = undefined;
    const cycle_text = rec.formatCycleLabel(&cycle_buf, res.added.cycle, res.added.interval_days);
    const price_str = try rec.formatCurrency(tmp, res.added.price, res.added.currency);
    if (res.icon_path.len > 0) {
        try w.print(
            "Added {s} ({s}) \u{2014} {s} {s}, next {s} [{s}] (icon: {s} ({s}))\n",
            .{ res.added.id, res.added.name, price_str, cycle_text, res.added.next_charge, account, res.icon_path, res.icon_source },
        );
    } else {
        try w.print(
            "Added {s} ({s}) \u{2014} {s} {s}, next {s} [{s}] (icon: none)\n",
            .{ res.added.id, res.added.name, price_str, cycle_text, res.added.next_charge, account },
        );
    }
}
