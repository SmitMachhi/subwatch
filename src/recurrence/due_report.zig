//! Configurable `DueReport` builder for charges due on requested day offsets.
//!
//! Usage notes:
//! - Returned `DueReport` owns `remind` and `alerts`; inner strings borrow from
//!   `subs`. Keep inputs alive until `deinit`.
//! - `remind_days` is copied, sorted ascending, and deduplicated. Bounds
//!   validation against `max_remind_days` is the caller's job.

const std = @import("std");
const types = @import("types.zig");
const calendar = @import("calendar.zig");
const account = @import("account.zig");
const schedule = @import("schedule.zig");

const Date = types.Date;
const Subscription = types.Subscription;
const DueItem = types.DueItem;
const DueReport = types.DueReport;

/// Sorts `items` ascending and removes duplicates in place.
pub fn sortAndDedupeRemind(items: []u16) []u16 {
    if (items.len <= 1) return items;
    std.mem.sort(u16, items, {}, std.sort.asc(u16));
    var out_len: usize = 1;
    for (items[1..]) |val| {
        if (val != items[out_len - 1]) {
            items[out_len] = val;
            out_len += 1;
        }
    }
    return items[0..out_len];
}

fn normalizeRemind(allocator: std.mem.Allocator, remind_days: []const u16) ![]u16 {
    if (remind_days.len == 0) return allocator.alloc(u16, 0);
    const scratch = try allocator.dupe(u16, remind_days);
    const unique = sortAndDedupeRemind(scratch);
    if (unique.len == scratch.len) return scratch;
    defer allocator.free(scratch);
    return allocator.dupe(u16, unique);
}

fn dueItemLessThan(_: void, a: DueItem, b: DueItem) bool {
    const date_order = a.date.order(b.date);
    if (date_order != .eq) return date_order == .lt;
    const name_order = account.compareNames(a.name, b.name);
    if (name_order != .eq) return name_order == .lt;
    return account.compareNames(a.id, b.id) == .lt;
}

fn collectDueAlerts(
    allocator: std.mem.Allocator,
    subs: []const Subscription,
    target_date: Date,
    resolved_account: ?[]const u8,
    remind: []const u16,
) ![]DueItem {
    var alerts: std.ArrayList(DueItem) = .empty;
    errdefer alerts.deinit(allocator);

    const target_day = calendar.dateToEpochDays(target_date);
    for (subs) |sub| {
        const acct_norm = account.normalizeAccount(sub.account);
        if (resolved_account) |rf| {
            if (!std.ascii.eqlIgnoreCase(acct_norm, rf)) continue;
        }
        const anchor = calendar.parseIsoDate(sub.next_charge) orelse continue;
        const anchor_day = calendar.dateToEpochDays(anchor);
        const item_acct: ?[]const u8 = if (acct_norm.len == 0) null else acct_norm;

        for (remind) |offset| {
            const cand_day = target_day + @as(i64, offset);
            const cand = calendar.epochDaysToDate(cand_day);
            if (!schedule.occursOnDay(sub.cycle, sub.interval_days, anchor, anchor_day, cand, cand_day)) continue;
            try alerts.append(allocator, .{
                .id = sub.id,
                .name = sub.name,
                .price = sub.price,
                .currency = sub.currency,
                .date = cand,
                .days_until = offset,
                .account = item_acct,
            });
        }
    }

    std.mem.sort(DueItem, alerts.items, {}, dueItemLessThan);
    return alerts.toOwnedSlice(allocator);
}

pub fn buildDueReport(
    allocator: std.mem.Allocator,
    subs: []const Subscription,
    target_date: Date,
    account_filter: ?[]const u8,
    remind_days: []const u16,
) !DueReport {
    const remind = try normalizeRemind(allocator, remind_days);
    errdefer allocator.free(remind);

    const accounts = try account.orderedAccounts(allocator, subs);
    defer allocator.free(accounts);

    const resolved_account = schedule.resolveFilterAccount(accounts, account_filter);
    const alerts = if (remind.len == 0)
        try allocator.alloc(DueItem, 0)
    else
        try collectDueAlerts(allocator, subs, target_date, resolved_account, remind);

    return .{
        .date = target_date,
        .account = resolved_account,
        .remind = remind,
        .alerts = alerts,
    };
}
