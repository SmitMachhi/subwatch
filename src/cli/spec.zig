//! Declarative CLI grammar: actions, flags, parsed state, and allowed-flag matrix.

const std = @import("std");

pub const Action = enum {
    list,
    add,
    set,
    rm,
    due,
    html,
    shot,
    icon,
    init,
    help,

    pub fn flagName(self: Action) []const u8 {
        return switch (self) {
            .list => "-list",
            .add => "-add",
            .set => "-set",
            .rm => "-rm",
            .due => "-due",
            .html => "-html",
            .shot => "-shot",
            .icon => "-icon",
            .init => "-init",
            .help => "-h",
        };
    }

    pub fn fromToken(tok: []const u8) ?Action {
        inline for (@typeInfo(Action).@"enum".field_values) |v| {
            const a: Action = @fromBackingInt(v);
            if (std.mem.eql(u8, tok, a.flagName())) return a;
        }
        return null;
    }
};

pub const Flag = enum {
    json,
    id,
    name,
    price,
    currency,
    cycle,
    every,
    next,
    account,
    domain,
    icon,
    color,
    month,
    date,
    remind,
    today,
    highlight,
    o,
    browser,
    data,

    pub fn flagName(self: Flag) []const u8 {
        return switch (self) {
            .json => "-json",
            .id => "-id",
            .name => "-name",
            .price => "-price",
            .currency => "-currency",
            .cycle => "-cycle",
            .every => "-every",
            .next => "-next",
            .account => "-account",
            .domain => "-domain",
            .icon => "-icon",
            .color => "-color",
            .month => "-month",
            .date => "-date",
            .remind => "-remind",
            .today => "-today",
            .highlight => "-highlight",
            .o => "-o",
            .browser => "-browser",
            .data => "-data",
        };
    }

    pub fn isBool(self: Flag) bool {
        return self == .json;
    }

    pub fn fromToken(tok: []const u8) ?Flag {
        inline for (@typeInfo(Flag).@"enum".field_values) |v| {
            const fl: Flag = @fromBackingInt(v);
            if (std.mem.eql(u8, tok, fl.flagName())) return fl;
        }
        return null;
    }
};

pub const flag_count = @typeInfo(Flag).@"enum".field_names.len;

pub const ParsedArgs = struct {
    action: Action,
    json: bool = false,
    values: [flag_count]?[]const u8 = @splat(null),

    pub fn get(self: *const ParsedArgs, flag: Flag) ?[]const u8 {
        return self.values[@intFromEnum(flag)];
    }

    pub fn setValue(self: *ParsedArgs, flag: Flag, val: []const u8) void {
        self.values[@intFromEnum(flag)] = val;
    }
};

pub fn isAllowedFlag(action: Action, flag: Flag) bool {
    return switch (action) {
        .help => false,
        .init => switch (flag) {
            .data, .json => true,
            else => false,
        },
        .list => switch (flag) {
            .account, .month, .json, .data => true,
            else => false,
        },
        .due => switch (flag) {
            .date, .account, .remind, .json, .data => true,
            else => false,
        },
        .add => switch (flag) {
            .id, .name, .price, .currency, .cycle, .every, .next, .account, .domain, .icon, .color, .json, .data => true,
            else => false,
        },
        .set => switch (flag) {
            .id, .name, .price, .currency, .cycle, .every, .next, .account, .icon, .color, .json, .data => true,
            else => false,
        },
        .rm => switch (flag) {
            .id, .json, .data => true,
            else => false,
        },
        .icon => switch (flag) {
            .id, .name, .domain, .json, .data => true,
            else => false,
        },
        .html => switch (flag) {
            .highlight, .month, .account, .today, .o, .data => true,
            else => false,
        },
        .shot => switch (flag) {
            .highlight, .month, .account, .today, .o, .browser, .data => true,
            else => false,
        },
    };
}

pub fn isKnownToken(tok: []const u8) bool {
    return Action.fromToken(tok) != null or Flag.fromToken(tok) != null;
}
