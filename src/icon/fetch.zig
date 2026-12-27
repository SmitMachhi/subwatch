//! fetch.zig - 3-tier subscription icon lookup (`site` -> `google` -> `letter`).
//!
//! Tier 1 and Tier 2 failures fall through cleanly. Tier 3 always succeeds unless
//! allocation fails. Caller owns `result.data` and must call `result.deinit(allocator)`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const domain_mod = @import("domain.zig");
const site = @import("site.zig");
const http = @import("http.zig");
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
/// Tier 1 and Tier 2 failures fall through; Tier 3 always succeeds unless allocation fails.
pub fn fetchIcon(
    allocator: Allocator,
    io: Io,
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
        var client: std.http.Client = .{ .allocator = allocator, .io = io };
        defer client.deinit();

        if (try site.fetchFromSiteTier(allocator, io, &client, domains.items, effective_timeout)) |hit| {
            return .{
                .ext = hit.ext,
                .data = hit.data,
                .color = hit.color,
                .source = .site,
            };
        }

        if (try fetchFromGoogleTier(allocator, io, &client, domains.items, effective_timeout)) |res| {
            return res;
        }
    }

    return buildLetterResult(allocator, name, color_override);
}

fn fetchFromGoogleTier(
    allocator: Allocator,
    io: Io,
    client: *std.http.Client,
    domains: []const []u8,
    timeout_ms: u64,
) !?FetchResult {
    var globe_resp = http.getWithTimeout(allocator, io, client, globe_probe_url, image.max_image_bytes, timeout_ms) orelse return null;
    var globe_hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(globe_resp.body, &globe_hash, .{});
    globe_resp.deinit(allocator);

    for (domains) |domain| {
        const url = try std.fmt.allocPrint(allocator, "https://www.google.com/s2/favicons?domain={s}&sz=256", .{domain});
        defer allocator.free(url);

        var resp = http.getWithTimeout(allocator, io, client, url, image.max_image_bytes, timeout_ms) orelse continue;
        const info = image.inspectImageBuffer(resp.body, resp.content_type) orelse {
            resp.deinit(allocator);
            continue;
        };
        if (info.format != .png or (info.width orelse 0) <= 16 or (info.height orelse 0) <= 16) {
            resp.deinit(allocator);
            continue;
        }
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(resp.body, &digest, .{});
        if (std.mem.eql(u8, &digest, &globe_hash)) {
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
