//! Month recurrence projection and shared report-scoping helpers.
//!
//! Honest limits:
//! - `datesInMonth` returns an empty non-allocated slice for invalid months,
//!   unparseable `next_charge` anchors, yearly month mismatches, or `days`
//!   cycles with missing/zero `interval_days`.
//! - Monthly and yearly projections clamp `anchor.day` to the target month's
//!   length.

const std = @import("std");
const types = @import("types.zig");
const calendar = @import("calendar.zig");
const account = @import("account.zig");

const Cycle = types.Cycle;
const Date = types.Date;
const Subscription = types.Subscription;

/// Pure zero-allocation predicate matching `datesInMonth` semantics.
pub fn occursOnDay(
    cycle: Cycle,
    interval_days: ?u32,
    anchor: Date,
    anchor_day: i64,
    cand: Date,
    cand_day: i64,
) bool {
    return switch (cycle) {
        .monthly => cand.day == @min(anchor.day, calendar.daysInMonth(cand.year, cand.month)),
        .yearly => cand.month == anchor.month and cand.day == @min(anchor.day, calendar.daysInMonth(cand.year, cand.month)),
        .weekly => @mod(cand_day - anchor_day, 7) == 0,
        .days => blk: {
            const step = interval_days orelse break :blk false;
            if (step < 1) break :blk false;
            break :blk @mod(cand_day - anchor_day, @as(i64, step)) == 0;
        },
    };
}

fn fixedIntervalDatesInMonth(
    allocator: std.mem.Allocator,
    anchor: Date,
    year: i32,
    month: u8,
    max_day: u8,
    interval_days: u32,
) ![]Date {
    const anchor_day = calendar.dateToEpochDays(anchor);
    const start_day = calendar.dateToEpochDays(.{ .year = year, .month = month, .day = 1 });
    const end_day = calendar.dateToEpochDays(.{ .year = year, .month = month, .day = max_day });
    const step: i64 = interval_days;
    const rem = @mod(start_day - anchor_day, step);
    const offset: i64 = if (rem == 0) 0 else step - rem;

    var list: std.ArrayList(Date) = .empty;
    errdefer list.deinit(allocator);

    var day_num = start_day + offset;
    while (day_num <= end_day) : (day_num += step) {
        try list.append(allocator, calendar.epochDaysToDate(day_num));
    }
    return list.toOwnedSlice(allocator);
}

pub fn datesInMonth(
    allocator: std.mem.Allocator,
    sub: Subscription,
    year: i32,
    month: u8,
) ![]Date {
    if (month < 1 or month > 12) return &.{};
    const anchor = calendar.parseIsoDate(sub.next_charge) orelse return &.{};
    const max_day = calendar.daysInMonth(year, month);

    return switch (sub.cycle) {
        .monthly => blk: {
            const out = try allocator.alloc(Date, 1);
            out[0] = .{
                .year = year,
                .month = month,
                .day = @min(anchor.day, max_day),
            };
            break :blk out;
        },
        .yearly => blk: {
            if (anchor.month != month) return &.{};
            const out = try allocator.alloc(Date, 1);
            out[0] = .{
                .year = year,
                .month = month,
                .day = @min(anchor.day, max_day),
            };
            break :blk out;
        },
        .weekly => fixedIntervalDatesInMonth(allocator, anchor, year, month, max_day, 7),
        .days => blk: {
            const interval = sub.interval_days orelse return &.{};
            if (interval < 1) return &.{};
            break :blk fixedIntervalDatesInMonth(allocator, anchor, year, month, max_day, interval);
        },
    };
}

/// Resolves `account_filter` against `accounts`, returning the canonical slice
/// borrowing from `subs` on a case-insensitive match or the trimmed filter.
pub fn resolveFilterAccount(accounts: []const []const u8, account_filter: ?[]const u8) ?[]const u8 {
    const filter_norm = account.normalizeAccount(account_filter);
    if (filter_norm.len == 0) return null;
    for (accounts) |acct| {
        if (std.ascii.eqlIgnoreCase(acct, filter_norm)) {
            return acct;
        }
    }
    return filter_norm;
}

pub fn primaryCurrency(subs: []const Subscription, filter: ?[]const u8, default_currency: []const u8) []const u8 {
    if (filter) |f| {
        for (subs) |sub| {
            if (std.ascii.eqlIgnoreCase(account.normalizeAccount(sub.account), f) and sub.currency.len > 0) {
                return sub.currency;
            }
        }
    }
    if (subs.len > 0 and subs[0].currency.len > 0) return subs[0].currency;
    return default_currency;
}
