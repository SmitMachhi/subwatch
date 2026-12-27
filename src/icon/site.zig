//! site.zig - Tier 1 official-site icon lookup (`<link>` tags + direct probes).
//!
//! Fetches `https://<domain>/` (or `<domain>/` when explicit `http://`/`https://`),
//! parses `<link>` icon candidates, appends direct favicon/apple-touch probes,
//! and checks up to 8 deduplicated URLs per domain.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ascii = @import("ascii.zig");
const curl = @import("curl.zig");
const html = @import("html.zig");
const image = @import("image.zig");

const max_html_bytes: usize = 2 * 1024 * 1024;
const max_site_probes: usize = 8;

const direct_probes = [_][]const u8{
    "/apple-touch-icon.png",
    "/apple-touch-icon-precomposed.png",
    "/favicon.svg",
    "/favicon.png",
    "/favicon.ico",
};

pub const SiteIcon = struct {
    ext: []const u8,
    data: []u8,
    color: ?[7]u8,
};

const CandidateBest = struct {
    ext: []const u8,
    data: []u8,
    color: ?[7]u8,
    width: u32,

    fn deinit(self: *CandidateBest, allocator: Allocator) void {
        allocator.free(self.data);
    }
};

const SiteSelection = struct {
    best_png_svg: ?CandidateBest = null,
    best_other: ?CandidateBest = null,

    fn deinit(self: *SiteSelection, allocator: Allocator) void {
        if (self.best_png_svg) |*b| b.deinit(allocator);
        if (self.best_other) |*b| b.deinit(allocator);
        self.best_png_svg = null;
        self.best_other = null;
    }

    fn updateBest(allocator: Allocator, slot: *?CandidateBest, ext: []const u8, data: []u8, width: u32) void {
        if (slot.* == null or width > slot.*.?.width) {
            if (slot.*) |*b| b.deinit(allocator);
            slot.* = .{ .ext = ext, .data = data, .color = null, .width = width };
        } else {
            allocator.free(data);
        }
    }

    fn takeBest(self: *SiteSelection, allocator: Allocator) ?SiteIcon {
        if (self.best_png_svg) |b| {
            self.best_png_svg = null;
            if (self.best_other) |*o| o.deinit(allocator);
            self.best_other = null;
            return .{ .ext = b.ext, .data = b.data, .color = b.color };
        }
        if (self.best_other) |b| {
            self.best_other = null;
            return .{ .ext = b.ext, .data = b.data, .color = b.color };
        }
        return null;
    }
};

/// Probes candidate domains in order and returns the first accepted site icon, or null.
pub fn fetchFromSiteTier(
    allocator: Allocator,
    io: Io,
    env_map: *const std.process.Environ.Map,
    domains: []const []u8,
    timeout_ms: u64,
) curl.Error!?SiteIcon {
    for (domains) |domain| {
        if (try fetchSiteDomain(allocator, io, env_map, domain, timeout_ms)) |hit| {
            return hit;
        }
    }
    return null;
}

fn fetchSiteDomain(
    allocator: Allocator,
    io: Io,
    env_map: *const std.process.Environ.Map,
    domain: []const u8,
    timeout_ms: u64,
) curl.Error!?SiteIcon {
    var candidates = try collectSiteCandidates(allocator, io, env_map, domain, timeout_ms);
    defer {
        for (candidates.items) |u| allocator.free(u);
        candidates.deinit(allocator);
    }

    const probe_limit = @min(candidates.items.len, max_site_probes);
    var sel: SiteSelection = .{};
    defer sel.deinit(allocator);

    for (candidates.items[0..probe_limit]) |url| {
        if (try probeCandidate(allocator, io, env_map, url, timeout_ms, &sel)) |hit| {
            return hit;
        }
    }
    return sel.takeBest(allocator);
}

fn collectSiteCandidates(
    allocator: Allocator,
    io: Io,
    env_map: *const std.process.Environ.Map,
    domain: []const u8,
    timeout_ms: u64,
) curl.Error!std.ArrayList([]u8) {
    const origin = try formatOrigin(allocator, domain);
    defer allocator.free(origin);
    const home_url = try std.fmt.allocPrint(allocator, "{s}/", .{origin});
    defer allocator.free(home_url);

    var candidates: std.ArrayList([]u8) = .empty;
    errdefer {
        for (candidates.items) |u| allocator.free(u);
        candidates.deinit(allocator);
    }

    if (try curl.get(allocator, io, env_map, home_url, max_html_bytes, timeout_ms)) |resp_val| {
        var resp = resp_val;
        defer resp.deinit(allocator);
        if (resp.body.len > 0) {
            try html.extractIconCandidates(allocator, &candidates, resp.body, domain, home_url);
        }
    }

    for (direct_probes) |probe| {
        const url = try std.fmt.allocPrint(allocator, "{s}{s}", .{ origin, probe });
        if (containsExact(candidates.items, url)) {
            allocator.free(url);
        } else {
            try candidates.append(allocator, url);
        }
    }
    return candidates;
}

fn formatOrigin(allocator: Allocator, domain: []const u8) error{OutOfMemory}![]u8 {
    if (ascii.startsWithIgnoreCase(domain, "http://") or ascii.startsWithIgnoreCase(domain, "https://")) {
        return allocator.dupe(u8, domain);
    }
    return std.fmt.allocPrint(allocator, "https://{s}", .{domain});
}

fn probeCandidate(
    allocator: Allocator,
    io: Io,
    env_map: *const std.process.Environ.Map,
    url: []const u8,
    timeout_ms: u64,
    sel: *SiteSelection,
) curl.Error!?SiteIcon {
    var resp = (try curl.get(allocator, io, env_map, url, image.max_image_bytes, timeout_ms)) orelse return null;
    const info = image.inspectImageBuffer(resp.body, resp.content_type) orelse {
        resp.deinit(allocator);
        return null;
    };
    if (resp.content_type) |ct| {
        allocator.free(ct);
        resp.content_type = null;
    }
    const width = info.width orelse 0;

    if (info.format == .svg or (info.format == .png and width >= 32)) {
        return .{ .ext = info.format.ext(), .data = resp.body, .color = info.svg_color };
    }
    if (info.format == .png) {
        SiteSelection.updateBest(allocator, &sel.best_png_svg, info.format.ext(), resp.body, width);
    } else if (info.format != .ico and width >= 48) {
        SiteSelection.updateBest(allocator, &sel.best_other, info.format.ext(), resp.body, width);
    } else {
        allocator.free(resp.body);
    }
    return null;
}

fn containsExact(items: []const []u8, needle: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}
