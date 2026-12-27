//! Two-day `DueReport` builder for charges due today and tomorrow.
//!
//! Usage notes:
//! - Returned `DueReport` owns its slices while inner strings borrow from
//!   `subs` or `default_currency`. Keep inputs alive until `deinit`.

const std = @import("std");
const types = @import("types.zig");
const calendar = @import("calendar.zig");
const account = @import("account.zig");
const schedule = @import("schedule.zig");

const Date = types.Date;
const Subscription = types.Subscription;
const DueItem = types.DueItem;
const DueReport = types.DueReport;

const DueAccum = struct {
    today: std.ArrayList(DueItem) = .empty,
    tomorrow: std.ArrayList(DueItem) = .empty,

    fn deinit(self: *DueAccum, allocator: std.mem.Allocator) void {
        self.today.deinit(allocator);
        self.tomorrow.deinit(allocator);
    }
};

fn dueItemLessThan(_: void, a: DueItem, b: DueItem) bool {
    return account.compareNames(a.name, b.name) == .lt;
}

fn appendMatchingDueItems(
    allocator: std.mem.Allocator,
    accum: *DueAccum,
    sub: Subscription,
    item_acct: ?[]const u8,
    year: i32,
    month: u8,
    target_date: ?Date,
    tomorrow: ?Date,
) !void {
    const dates = try schedule.datesInMonth(allocator, sub, year, month);
    defer allocator.free(dates);

    for (dates) |d| {
        const item: DueItem = .{
            .id = sub.id,
            .name = sub.name,
            .price = sub.price,
            .date = d,
            .account = item_acct,
        };
        if (target_date) |td| {
            if (d.eql(td)) {
                try accum.today.append(allocator, item);
                continue;
            }
        }
        if (tomorrow) |tmr| {
            if (d.eql(tmr)) try accum.tomorrow.append(allocator, item);
        }
    }
}

fn collectDueItems(
    allocator: std.mem.Allocator,
    accum: *DueAccum,
    subs: []const Subscription,
    target_date: Date,
    tomorrow: Date,
    resolved_account: ?[]const u8,
) !void {
    const same_month = (tomorrow.year == target_date.year and tomorrow.month == target_date.month);
    const tmr_same: ?Date = if (same_month) tomorrow else null;

    for (subs) |sub| {
        const acct_norm = account.normalizeAccount(sub.account);
        if (resolved_account) |rf| {
            if (!std.ascii.eqlIgnoreCase(acct_norm, rf)) continue;
        }
        const item_acct: ?[]const u8 = if (acct_norm.len == 0) null else acct_norm;
        try appendMatchingDueItems(allocator, accum, sub, item_acct, target_date.year, target_date.month, target_date, tmr_same);
        if (!same_month) {
            try appendMatchingDueItems(allocator, accum, sub, item_acct, tomorrow.year, tomorrow.month, null, tomorrow);
        }
    }
    std.mem.sort(DueItem, accum.today.items, {}, dueItemLessThan);
    std.mem.sort(DueItem, accum.tomorrow.items, {}, dueItemLessThan);
}

pub fn buildDueReport(
    allocator: std.mem.Allocator,
    subs: []const Subscription,
    target_date: Date,
    account_filter: ?[]const u8,
    default_currency: []const u8,
) !DueReport {
    const accounts = try account.orderedAccounts(allocator, subs);
    defer allocator.free(accounts);

    const resolved_account = schedule.resolveFilterAccount(accounts, account_filter);
    const tomorrow = calendar.addDays(target_date, 1);
    const currency = schedule.primaryCurrency(subs, resolved_account, default_currency);

    var accum: DueAccum = .{};
    errdefer accum.deinit(allocator);
    try collectDueItems(allocator, &accum, subs, target_date, tomorrow, resolved_account);

    const today_items = try accum.today.toOwnedSlice(allocator);
    errdefer allocator.free(today_items);
    const tomorrow_items = try accum.tomorrow.toOwnedSlice(allocator);

    return .{
        .date = target_date,
        .tomorrow = tomorrow,
        .account = resolved_account,
        .currency = currency,
        .today = today_items,
        .tomorrow_items = tomorrow_items,
    };
}
