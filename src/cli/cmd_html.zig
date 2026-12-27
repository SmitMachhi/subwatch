//! Handler and atomic output file writer for the `-html` CLI action.

const std = @import("std");
const rec = @import("../recurrence.zig");
const data = @import("../data.zig");
const render = @import("../render.zig");
const spec = @import("spec.zig");
const validate = @import("validate.zig");
const query = @import("query.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Diagnostic = rec.Diagnostic;
const Date = rec.Date;
const YearMonth = rec.YearMonth;
const ParsedArgs = spec.ParsedArgs;

const HtmlArgs = struct {
    out_path: ?[]const u8,
    month: ?YearMonth,
    today: ?Date,
};

fn parseHtmlArgs(tmp: Allocator, io: Io, parsed: *const ParsedArgs, diag: *Diagnostic) !HtmlArgs {
    return .{
        .out_path = if (parsed.get(.o)) |raw| try validate.resolveOutputPath(tmp, tmp, io, raw, diag) else null,
        .month = if (parsed.get(.month)) |m| try validate.parseMonthFlag(tmp, m, diag) else null,
        .today = if (parsed.get(.today)) |t| try validate.parseDateFlag(tmp, "-today", t, diag) else null,
    };
}

fn writeOutputFileAtomic(
    allocator: Allocator,
    io: Io,
    abs_path: []const u8,
    bytes: []const u8,
    diag: *Diagnostic,
) !void {
    const parent = std.fs.path.dirname(abs_path) orelse ".";
    const base = std.fs.path.basename(abs_path);

    if (!std.mem.eql(u8, parent, ".")) {
        Io.Dir.cwd().createDirPath(io, parent) catch |err| {
            diag.set(allocator, "Failed to create directory {s}: {s}", .{ parent, @errorName(err) });
            return error.CliError;
        };
    }

    var dir = Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch |err| {
        diag.set(allocator, "Failed to open directory {s}: {s}", .{ parent, @errorName(err) });
        return error.CliError;
    };
    defer dir.close(io);

    var atomic = dir.createFileAtomic(io, base, .{ .replace = true }) catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ abs_path, @errorName(err) });
        return error.CliError;
    };
    defer atomic.deinit(io);

    atomic.file.writeStreamingAll(io, bytes) catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ abs_path, @errorName(err) });
        return error.CliError;
    };
    atomic.file.sync(io) catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ abs_path, @errorName(err) });
        return error.CliError;
    };
    atomic.replace(io) catch |err| {
        diag.set(allocator, "Failed to save {s}: {s}", .{ abs_path, @errorName(err) });
        return error.CliError;
    };
}

pub fn handle(
    tmp: Allocator,
    io: Io,
    parsed: *const ParsedArgs,
    env_map: *const std.process.Environ.Map,
    now_sec: i64,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    diag: *Diagnostic,
) !void {
    const args = try parseHtmlArgs(tmp, io, parsed, diag);
    const data_path = try data.resolveDataPath(tmp, io, parsed.get(.data), env_map, diag);
    const icons_dir = try data.iconsDir(tmp, data_path);
    var cfg = try data.loadConfig(tmp, io, data_path, diag);
    defer cfg.deinit(tmp);
    const subs = try data.loadSubscriptions(tmp, io, data_path, diag);

    const resolved_account = try query.resolveAccountFilter(tmp, tmp, subs, parsed.get(.account), diag);
    const highlight_id = try query.validateHighlight(tmp, subs, parsed.get(.highlight), resolved_account, diag);

    const today = args.today orelse try query.resolveTodayFromConfig(tmp, io, &cfg, env_map, now_sec, stderr);
    const ym: YearMonth = args.month orelse .{ .year = today.year, .month = today.month };
    const default_currency = cfg.currency orelse query.default_currency_fallback;

    const html_bytes = render.renderHtml(tmp, io, subs, .{
        .month = ym,
        .today = today,
        .account_filter = resolved_account,
        .highlight_id = highlight_id,
        .default_currency = default_currency,
        .icons_dir = icons_dir,
        .static_mode = false,
    }) catch |err| {
        diag.set(tmp, "Failed to render HTML: {s}", .{@errorName(err)});
        return error.CliError;
    };

    if (args.out_path) |abs_path| {
        try writeOutputFileAtomic(tmp, io, abs_path, html_bytes, diag);
        try stdout.print("{s}\n", .{abs_path});
    } else {
        try stdout.writeAll(html_bytes);
    }
}
