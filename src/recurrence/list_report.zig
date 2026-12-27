//! Monthly `ListReport` builder with paid/upcoming split and account subtotals.
//!
//! Usage notes:
//! - Returned `ListReport` owns its slices while inner strings borrow from
//!   `subs` or `default_currency`. Keep inputs alive until `deinit`.

const std = @import("std");
const types = @import("types.zig");
const format = @import("format.zig");
const account = @import("account.zig");
const schedule = @import("schedule.zig");

const Date = types.Date;
const YearMonth = types.YearMonth;
const Subscription = types.Subscription;
const Occurrence = types.Occurrence;
const AccountSubtotal = types.AccountSubtotal;
const ListReport = types.ListReport;

const ListAccum = struct {
    paid: std.ArrayList(Occurrence) = .empty,
    upcoming: std.ArrayList(Occurrence) = .empty,
    paid_raw: f64 = 0.0,
    remaining_raw: f64 = 0.0,
    has_unassigned: bool = false,

    fn deinit(self: *ListAccum, allocator: std.mem.Allocator) void {
        self.paid.deinit(allocator);
        self.upcoming.deinit(allocator);
    }
};

fn occurrenceLessThan(_: void, a: Occurrence, b: Occurrence) bool {
    const d_ord = a.date.order(b.date);
    if (d_ord != .eq) return d_ord == .lt;
    return account.compareNames(a.name, b.name) == .lt;
}

fn appendSubOccurrences(
    allocator: std.mem.Allocator,
    accum: *ListAccum,
    sub: Subscription,
    sub_index: usize,
    ym: YearMonth,
    today: Date,
    occ_acct: ?[]const u8,
) !void {
    const dates = try schedule.datesInMonth(allocator, sub, ym.year, ym.month);
    defer allocator.free(dates);

    for (dates) |d| {
        const is_paid = d.order(today) == .lt;
        const occ: Occurrence = .{
            .sub_index = sub_index,
            .id = sub.id,
            .name = sub.name,
            .price = sub.price,
            .currency = sub.currency,
            .cycle = sub.cycle,
            .interval_days = sub.interval_days,
            .date = d,
            .account = occ_acct,
            .icon = sub.icon,
            .color = sub.color,
            .is_paid = is_paid,
            .is_today = d.eql(today),
        };
        if (is_paid) {
            accum.paid_raw += sub.price;
            try accum.paid.append(allocator, occ);
        } else {
            accum.remaining_raw += sub.price;
            try accum.upcoming.append(allocator, occ);
        }
    }
}

fn collectAllOccurrences(
    allocator: std.mem.Allocator,
    accum: *ListAccum,
    subs: []const Subscription,
    ym: YearMonth,
    today: Date,
    resolved_account: ?[]const u8,
) !void {
    for (subs, 0..) |sub, idx| {
        const acct_norm = account.normalizeAccount(sub.account);
        if (acct_norm.len == 0) accum.has_unassigned = true;
        if (resolved_account) |rf| {
            if (!std.ascii.eqlIgnoreCase(acct_norm, rf)) continue;
        }
        const occ_acct: ?[]const u8 = if (acct_norm.len == 0) null else acct_norm;
        try appendSubOccurrences(allocator, accum, sub, idx, ym, today, occ_acct);
    }
    std.mem.sort(Occurrence, accum.upcoming.items, {}, occurrenceLessThan);
    std.mem.sort(Occurrence, accum.paid.items, {}, occurrenceLessThan);
}

fn accountMatches(occ_acct: ?[]const u8, target: ?[]const u8) bool {
    if (target) |t| {
        const oa = occ_acct orelse return false;
        return std.ascii.eqlIgnoreCase(oa, t);
    }
    return occ_acct == null;
}

fn sumAccountSubtotal(paid: []const Occurrence, upcoming: []const Occurrence, target: ?[]const u8) AccountSubtotal {
    var p_raw: f64 = 0.0;
    var r_raw: f64 = 0.0;
    for (paid) |occ| {
        if (accountMatches(occ.account, target)) p_raw += occ.price;
    }
    for (upcoming) |occ| {
        if (accountMatches(occ.account, target)) r_raw += occ.price;
    }
    const p = format.roundMoney(p_raw);
    const r = format.roundMoney(r_raw);
    return .{
        .account = target,
        .remaining_total = r,
        .total = format.roundMoney(p + r),
    };
}

fn buildAccountSubtotals(
    allocator: std.mem.Allocator,
    accounts: []const []const u8,
    accum: *const ListAccum,
) ![]AccountSubtotal {
    var list: std.ArrayList(AccountSubtotal) = .empty;
    errdefer list.deinit(allocator);

    for (accounts) |acct| {
        try list.append(allocator, sumAccountSubtotal(accum.paid.items, accum.upcoming.items, acct));
    }
    if (accum.has_unassigned) {
        try list.append(allocator, sumAccountSubtotal(accum.paid.items, accum.upcoming.items, null));
    }
    return list.toOwnedSlice(allocator);
}

pub fn buildListReport(
    allocator: std.mem.Allocator,
    subs: []const Subscription,
    ym: YearMonth,
    today: Date,
    account_filter: ?[]const u8,
    default_currency: []const u8,
) !ListReport {
    const accounts = try account.orderedAccounts(allocator, subs);
    defer allocator.free(accounts);

    const resolved_account = schedule.resolveFilterAccount(accounts, account_filter);
    const currency = schedule.primaryCurrency(subs, resolved_account, default_currency);

    var accum: ListAccum = .{};
    errdefer accum.deinit(allocator);
    try collectAllOccurrences(allocator, &accum, subs, ym, today, resolved_account);

    const subtotals = if (resolved_account == null)
        try buildAccountSubtotals(allocator, accounts, &accum)
    else
        try allocator.alloc(AccountSubtotal, 0);
    errdefer allocator.free(subtotals);

    const paid_total = format.roundMoney(accum.paid_raw);
    const remaining_total = format.roundMoney(accum.remaining_raw);
    const upcoming = try accum.upcoming.toOwnedSlice(allocator);
    errdefer allocator.free(upcoming);
    const paid = try accum.paid.toOwnedSlice(allocator);

    return .{
        .month = ym,
        .today = today,
        .account = resolved_account,
        .currency = currency,
        .remaining_total = remaining_total,
        .paid_total = paid_total,
        .total = format.roundMoney(paid_total + remaining_total),
        .subtotals = subtotals,
        .upcoming = upcoming,
        .paid = paid,
    };
}
