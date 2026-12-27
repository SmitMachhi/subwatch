//! fetch.zig - 3-tier subscription icon lookup (`site` -> `google` -> `letter`).
//!
//! Tier 1 and Tier 2 failures fall through cleanly. Tier 3 always succeeds unless
//! allocation fails. Caller owns `result.data` and must call `result.deinit(allocator)`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ascii = @import("ascii.zig");
const domain_mod = @import("domain.zig");
const site = @import("site.zig");
const curl = @import("curl.zig");
const image = @import("image.zig");
const color = @import("color.zig");
const letter = @import("letter.zig");

const globe_probe_url = "https://www.google.com/s2/favicons?domain=nonexistent-invalid-domain-9f8e7d6c.invalid&sz=256";

pub const IconSource = enum {
    site,
    google,
    letter,

    pub fn toString(self: IconSource) []const u8 {
        return switch (self) {
            .site => "site",
            .google => "google",
            .letter => "letter",
        };
    }
};

pub const FetchResult = struct {
    ext: []const u8,
    data: []u8,
    color: ?[7]u8 = null,
    source: IconSource,

    pub fn deinit(self: *FetchResult, allocator: Allocator) void {
        allocator.free(self.data);
        self.data = &.{};
    }
};

/// Fetches a subscription icon using the 3-tier lookup (`site` -> `google` -> `letter`).
/// Tier 1 and Tier 2 failures fall through; `error.CurlNotFound` propagates immediately.
/// Tier 3 always succeeds unless allocation fails.
pub fn fetchIcon(
    allocator: Allocator,
    io: Io,
    env_map: *const std.process.Environ.Map,
    id: []const u8,
    name: []const u8,
    domain: ?[]const u8,
    color_override: ?[]const u8,
    timeout_ms: u64,
) !FetchResult {
    const effective_timeout: u64 = if (timeout_ms == 0) 7000 else timeout_ms;

    var domains: std.ArrayList([]u8) = .empty;
    defer {
        for (domains.items) |d| allocator.free(d);
        domains.deinit(allocator);
    }
    try domain_mod.buildCandidateDomains(allocator, &domains, id, name, domain);

    if (domains.items.len > 0) {
        if (try site.fetchFromSiteTier(allocator, io, env_map, domains.items, effective_timeout)) |hit| {
            return .{
                .ext = hit.ext,
                .data = hit.data,
                .color = hit.color,
                .source = .site,
            };
        }

        if (try fetchFromGoogleTier(allocator, io, env_map, domains.items, effective_timeout)) |res| {
            return res;
        }
    }

    return buildLetterResult(allocator, name, color_override);
}

fn fetchFromGoogleTier(
    allocator: Allocator,
    io: Io,
    env_map: *const std.process.Environ.Map,
    domains: []const []u8,
    timeout_ms: u64,
) !?FetchResult {
    for (domains) |d| {
        if (isLocalOrHttpDomain(d)) return null;
    }

    var globe_resp = (try curl.get(allocator, io, env_map, globe_probe_url, image.max_image_bytes, timeout_ms)) orelse return null;
    defer globe_resp.deinit(allocator);

    for (domains) |domain| {
        const url = try std.fmt.allocPrint(allocator, "https://www.google.com/s2/favicons?domain={s}&sz=256", .{domain});
        defer allocator.free(url);

        var resp = (try curl.get(allocator, io, env_map, url, image.max_image_bytes, timeout_ms)) orelse continue;
        const info = image.inspectImageBuffer(resp.body, resp.content_type) orelse {
            resp.deinit(allocator);
            continue;
        };
        if (info.format != .png or (info.width orelse 0) <= 16 or (info.height orelse 0) <= 16) {
            resp.deinit(allocator);
            continue;
        }
        if (std.mem.eql(u8, resp.body, globe_resp.body)) {
            resp.deinit(allocator);
            continue;
        }
        if (resp.content_type) |ct| allocator.free(ct);
        return .{
            .ext = image.ImageFormat.png.ext(),
            .data = resp.body,
            .color = null,
            .source = .google,
        };
    }
    return null;
}

fn isLocalOrHttpDomain(d: []const u8) bool {
    if (ascii.startsWithIgnoreCase(d, "http://")) return true;
    var host = if (ascii.startsWithIgnoreCase(d, "https://")) d[8..] else d;
    if (std.mem.findScalar(u8, host, ':')) |colon| host = host[0..colon];
    return std.ascii.eqlIgnoreCase(host, "127.0.0.1") or std.ascii.eqlIgnoreCase(host, "localhost");
}

fn buildLetterResult(allocator: Allocator, name: []const u8, color_override: ?[]const u8) !FetchResult {
    const override_trimmed: ?[]const u8 = if (color_override) |c| blk: {
        const t = std.mem.trim(u8, c, " \t\r\n");
        break :blk if (t.len > 0) t else null;
    } else null;
    const tile_color = override_trimmed orelse color.fallbackColorForName(name);
    const svg = try letter.renderLetterTileSvg(allocator, name, tile_color);
    return .{
        .ext = image.ImageFormat.svg.ext(),
        .data = svg,
        .color = color.normalizeHex7(tile_color),
        .source = .letter,
    };
}
