//! Shared domain types for calendar dates, subscriptions, and reports.
//!
//! Usage notes:
//! - Pure types with no global state; only `std` is imported.
//! - Report types own their outer slices while inner string fields borrow
//!   from input subscriptions or `default_currency` (for `ListReport`). Keep
//!   inputs alive until `deinit` is called.
//! - `Diagnostic.set` frees any previous message before allocating the new
//!   one; call `Diagnostic.deinit` when done.

const std = @import("std");

pub const Diagnostic = struct {
    message: ?[]u8 = null,

    pub fn set(self: *Diagnostic, allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
        if (self.message) |old| {
            allocator.free(old);
            self.message = null;
        }
        self.message = std.fmt.allocPrint(allocator, fmt, args) catch null;
    }

    pub fn deinit(self: *Diagnostic, allocator: std.mem.Allocator) void {
        if (self.message) |msg| {
            allocator.free(msg);
            self.message = null;
        }
    }
};

pub const Cycle = enum {
    monthly,
    yearly,
    weekly,
    days,

    pub fn toString(self: Cycle) []const u8 {
        return switch (self) {
            .monthly => "monthly",
            .yearly => "yearly",
            .weekly => "weekly",
            .days => "days",
        };
    }

    pub fn parse(s: []const u8) ?Cycle {
        if (std.ascii.eqlIgnoreCase(s, "monthly")) return .monthly;
        if (std.ascii.eqlIgnoreCase(s, "yearly")) return .yearly;
        if (std.ascii.eqlIgnoreCase(s, "weekly")) return .weekly;
        if (std.ascii.eqlIgnoreCase(s, "days")) return .days;
        return null;
    }
};

pub const Date = struct {
    year: i32,
    month: u8, // 1..12
    day: u8, // 1..31

    pub fn order(a: Date, b: Date) std.math.Order {
        const y = std.math.order(a.year, b.year);
        if (y != .eq) return y;
        const m = std.math.order(a.month, b.month);
        if (m != .eq) return m;
        return std.math.order(a.day, b.day);
    }

    pub fn eql(a: Date, b: Date) bool {
        return a.year == b.year and a.month == b.month and a.day == b.day;
    }
};

pub const YearMonth = struct {
    year: i32,
    month: u8, // 1..12
};

pub const Subscription = struct {
    id: []const u8,
    name: []const u8,
    price: f64,
    currency: []const u8,
    cycle: Cycle,
    interval_days: ?u32 = null,
    next_charge: []const u8,
    icon: ?[]const u8 = null,
    color: ?[]const u8 = null,
    account: ?[]const u8 = null,
};

pub const Occurrence = struct {
    sub_index: usize,
    id: []const u8,
    name: []const u8,
    price: f64,
    currency: []const u8,
    cycle: Cycle,
    interval_days: ?u32,
    date: Date,
    account: ?[]const u8,
    icon: ?[]const u8,
    color: ?[]const u8,
    is_paid: bool,
    is_today: bool,
};

pub const AccountSubtotal = struct {
    account: ?[]const u8, // null for "No account"
    remaining_total: f64,
    total: f64,
};

pub const ListReport = struct {
    month: YearMonth,
    today: Date,
    account: ?[]const u8,
    currency: []const u8,
    remaining_total: f64,
    paid_total: f64,
    total: f64,
    subtotals: []AccountSubtotal,
    upcoming: []Occurrence,
    paid: []Occurrence,

    pub fn deinit(self: *ListReport, allocator: std.mem.Allocator) void {
        allocator.free(self.subtotals);
        allocator.free(self.upcoming);
        allocator.free(self.paid);
        self.subtotals = &.{};
        self.upcoming = &.{};
        self.paid = &.{};
    }
};

pub const max_remind_days: u16 = 365;
pub const default_remind_days = [_]u16{ 0, 1 };

pub const DueItem = struct {
    id: []const u8,
    name: []const u8,
    price: f64,
    currency: []const u8,
    date: Date,
    days_until: u16,
    account: ?[]const u8,
};

pub const DueReport = struct {
    date: Date,
    account: ?[]const u8,
    remind: []u16,
    alerts: []DueItem,

    pub fn deinit(self: *DueReport, allocator: std.mem.Allocator) void {
        allocator.free(self.remind);
        allocator.free(self.alerts);
        self.remind = &.{};
        self.alerts = &.{};
    }
};
