//! icon.zig — Subscription icon lookup, validation, SVG letter-tile fallback, and storage.
//!
//! Zero third-party dependencies (`std` only). No hidden global or mutable module state.
//!
//! Lookup tiers in `fetchIcon` (simple-icons is intentionally omitted):
//!   1. `site`   — Normalize explicit `-domain` (or guess `<slug>.com` candidates from
//!                 `name`/`id`), fetch `https://<domain>/`, extract `<link>` icon tags,
//!                 append direct favicon/apple-touch probes, check up to 8 deduplicated URLs.
//!   2. `google` — Fetch Google's generic-globe baseline hash, then query Google S2 favicons
//!                 (`sz=256`) for each candidate domain; accept PNGs > 16x16 whose SHA-256
//!                 differs from the generic globe.
//!   3. `letter` — Always succeeds. Renders a 64x64 rounded SVG tile using `color_override`
//!                 or the deterministic 12-color palette hash of `name`.
//!
//! Usage & honest limits:
//!   - Pass a valid `std.Io` (e.g. `init.io`). `fetchIcon` allocates `result.data`; caller
//!     must call `result.deinit(allocator)`.
//!   - HTTP timeout: Zig 0.17.1 `std.http.Client` has no native timeout option (and
//!     `ConnectTcpOptions.timeout` is currently unimplemented in `Io.Threaded`). Each HTTP
//!     request races `std.http.Client` against `std.Io.sleep(timeout_ms)` using `Io.Select`,
//!     then cancels the loser and drains any completed result to avoid leaks. On Linux with
//!     `std.Io.Threaded` (without `link_libc`), `connect()`, `recvmsg()`, and native DNS
//!     syscalls are interrupted via `SIG.IO` cancellation. If `ConcurrencyUnavailable`
//!     occurs, the request falls back to running synchronously without timeout enforcement.
//!     If linked against glibc, `getaddrinfo()` cannot be canceled mid-call.
//!   - `saveIconFile` writes via a sibling exclusive temp file (`O_EXCL`) and atomic rename
//!     without `fsync` (matching the reference implementation; icons are regenerable cache).
//!   - `removeIconFile` is best-effort: returns `false` on `FileNotFound`, invalid path, or
//!     directory/delete I/O errors so callers can proceed cleanly.
//!   - `inspectImageBuffer` validates magic bytes, size bounds (16 B .. 5 MiB), HTML rejection,
//!     and PNG IHDR dimensions (1..4096), not full image decoding.
//!   - `extractIconCandidates` uses a straightforward case-insensitive tag scanner rather
//!     than a full HTML5 parser (sufficient for `<link>` tags in `<head>`).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

const min_image_bytes: usize = 16;
const max_image_bytes: usize = 5 * 1024 * 1024;
const max_html_bytes: usize = 2 * 1024 * 1024;
const max_png_dim: u32 = 4096;
const max_site_probes: usize = 8;
const user_agent = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";
const globe_probe_url = "https://www.google.com/s2/favicons?domain=nonexistent-invalid-domain-9f8e7d6c.invalid&sz=256";
const icon_exts = [_][]const u8{ "svg", "png", "jpg", "webp", "ico" };

const fallback_palette = [_][]const u8{
    "#0071E3",
    "#5856D6",
    "#AF52DE",
    "#FF2D55",
    "#FF3B30",
    "#FF9500",
    "#34C759",
    "#00A896",
    "#0A84FF",
    "#32ADE6",
    "#5E5CE6",
    "#BF5AF2",
};

const tier_suffixes = [_][]const u8{
    "game pass",
    "gamepass",
    "membership",
    "subscription",
    "individual",
    "enterprise",
    "unlimited",
    "standard",
    "personal",
    "business",
    "premium",
    "student",
    "family",
    "basic",
    "ultra",
    "plus",
    "pass",
    "plan",
    "team",
    "pro",
    "max",
};

const direct_probes = [_][]const u8{
    "/apple-touch-icon.png",
    "/apple-touch-icon-precomposed.png",
    "/favicon.svg",
    "/favicon.png",
    "/favicon.ico",
};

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

const ImageFormat = enum {
    svg,
    png,
    jpg,
    webp,
    ico,

    pub fn ext(self: ImageFormat) []const u8 {
        return switch (self) {
            .svg => "svg",
            .png => "png",
            .jpg => "jpg",
            .webp => "webp",
            .ico => "ico",
        };
    }

    pub fn mimeType(self: ImageFormat) []const u8 {
        return switch (self) {
            .svg => "image/svg+xml",
            .png => "image/png",
            .jpg => "image/jpeg",
            .webp => "image/webp",
            .ico => "image/x-icon",
        };
    }
};

const ImageInfo = struct {
    format: ImageFormat,
    width: ?u32 = null,
    height: ?u32 = null,
    svg_color: ?[7]u8 = null,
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

// ============================================================================
// Color & SVG letter tile
// ============================================================================

/// Returns a deterministic color from the 12-color fallback palette using `sha256(lowercase(name))[0] % 12`.
pub fn fallbackColorForName(name: []const u8) []const u8 {
    var hasher = Sha256.init(.{});
    var buf: [64]u8 = undefined;
    var i: usize = 0;
    while (i < name.len) {
        const n = @min(buf.len, name.len - i);
        for (0..n) |j| {
            buf[j] = std.ascii.toLower(name[i + j]);
        }
        hasher.update(buf[0..n]);
        i += n;
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return fallback_palette[digest[0] % fallback_palette.len];
}

/// Returns true if `hex` (`#RGB` or `#RRGGBB`) has relative luminance strictly above `threshold`.
pub fn isLightHexColor(hex: []const u8, threshold: f64) bool {
    const rgb = parseHexRgb(hex) orelse return false;
    const lum = (0.299 * @as(f64, @floatFromInt(rgb[0])) +
        0.587 * @as(f64, @floatFromInt(rgb[1])) +
        0.114 * @as(f64, @floatFromInt(rgb[2]))) / 255.0;
    return lum > threshold;
}

/// Renders a 64x64 rounded SVG letter tile for `name` using background `color`.
fn renderLetterTileSvg(allocator: Allocator, name: []const u8, color: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    var glyph_buf: [4]u8 = undefined;
    const glyph: []const u8 = firstUpperGlyph(trimmed, &glyph_buf);
    const fg: []const u8 = if (isLightHexColor(color, 0.7)) "#1D1D1F" else "#FFFFFF";

    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    try w.writeAll("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 64 64\" width=\"64\" height=\"64\">");
    try w.writeAll("<rect width=\"64\" height=\"64\" rx=\"14\" fill=\"");
    try writeXmlEscaped(w, color);
    try w.writeAll("\"/>");
    try w.writeAll("<text x=\"32\" y=\"33\" text-anchor=\"middle\" dominant-baseline=\"central\" ");
    try w.writeAll("font-family=\"-apple-system, BlinkMacSystemFont, 'SF Pro Display', 'Segoe UI', Inter, Roboto, sans-serif\" ");
    try w.writeAll("font-size=\"30\" font-weight=\"600\" fill=\"");
    try w.writeAll(fg);
    try w.writeAll("\">");
    try writeXmlEscaped(w, glyph);
    try w.writeAll("</text></svg>\n");
    return out.toOwnedSlice();
}

// ============================================================================
// Image inspection & MIME helpers
// ============================================================================

/// Returns the MIME type for a known icon file extension (case-insensitive), or null.
pub fn mimeTypeForExt(ext: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(ext, "svg")) return ImageFormat.svg.mimeType();
    if (std.ascii.eqlIgnoreCase(ext, "png")) return ImageFormat.png.mimeType();
    if (std.ascii.eqlIgnoreCase(ext, "jpg")) return ImageFormat.jpg.mimeType();
    if (std.ascii.eqlIgnoreCase(ext, "jpeg")) return ImageFormat.jpg.mimeType();
    if (std.ascii.eqlIgnoreCase(ext, "webp")) return ImageFormat.webp.mimeType();
    if (std.ascii.eqlIgnoreCase(ext, "ico")) return ImageFormat.ico.mimeType();
    return null;
}

/// Validates magic bytes, size bounds (16 B .. 5 MiB), and basic format metadata.
/// Rejects HTML bodies and out-of-range PNG dimensions (outside 1..4096).
fn inspectImageBuffer(data: []const u8, content_type: ?[]const u8) ?ImageInfo {
    if (data.len < min_image_bytes or data.len > max_image_bytes) return null;

    if (content_type) |ct| {
        if (containsIgnoreCase(ct, "text/html")) return null;
    }

    const trimmed = trimLeadingAsciiWhitespace(data);
    if (startsWithIgnoreCase(trimmed, "<!doctype") or
        startsWithIgnoreCase(trimmed, "<html") or
        startsWithIgnoreCase(trimmed, "<head"))
    {
        return null;
    }

    // PNG: 8-byte signature + IHDR chunk (width/height big-endian u32)
    if (data.len >= 24 and std.mem.eql(u8, data[0..8], "\x89PNG\r\n\x1a\n")) {
        if (!std.mem.eql(u8, data[12..16], "IHDR")) return null;
        const w = std.mem.readInt(u32, data[16..20], .big);
        const h = std.mem.readInt(u32, data[20..24], .big);
        if (w < 1 or w > max_png_dim or h < 1 or h > max_png_dim) return null;
        return .{ .format = .png, .width = w, .height = h };
    }

    // JPEG: FF D8 FF
    if (data.len >= 3 and data[0] == 0xFF and data[1] == 0xD8 and data[2] == 0xFF) {
        return .{ .format = .jpg };
    }

    // WebP: RIFF....WEBP
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) {
        return .{ .format = .webp };
    }

    // ICO: 00 00 01 00
    if (data.len >= 4 and data[0] == 0x00 and data[1] == 0x00 and data[2] == 0x01 and data[3] == 0x00) {
        return .{ .format = .ico };
    }

    // SVG: starts with `<svg` or `<?xml` containing `<svg`, and contains `</svg>`
    const looks_svg = startsWithIgnoreCase(trimmed, "<svg") or
        (startsWithIgnoreCase(trimmed, "<?xml") and containsIgnoreCase(trimmed, "<svg"));
    if (looks_svg and containsIgnoreCase(trimmed, "</svg>")) {
        return .{ .format = .svg, .svg_color = extractSvgFillColor(trimmed) };
    }

    return null;
}

// ============================================================================
// Icon fetching (3-tier lookup with bounded HTTP timeouts)
// ============================================================================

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
    try buildCandidateDomains(allocator, &domains, id, name, domain);

    if (domains.items.len > 0) {
        var client: std.http.Client = .{ .allocator = allocator, .io = io };
        defer client.deinit();

        // Tier 1: Official site (<link> tags + direct favicon probes)
        if (try fetchFromSiteTier(allocator, io, &client, domains.items, effective_timeout)) |res| {
            return res;
        }

        // Tier 2: Google S2 favicons (filtered against generic-globe baseline hash)
        if (try fetchFromGoogleTier(allocator, io, &client, domains.items, effective_timeout)) |res| {
            return res;
        }
    }

    // Tier 3: Deterministic SVG letter tile
    const override_trimmed: ?[]const u8 = if (color_override) |c| blk: {
        const t = std.mem.trim(u8, c, " \t\r\n");
        break :blk if (t.len > 0) t else null;
    } else null;
    const tile_color = override_trimmed orelse fallbackColorForName(name);
    const svg = try renderLetterTileSvg(allocator, name, tile_color);
    return .{
        .ext = ImageFormat.svg.ext(),
        .data = svg,
        .color = normalizeHex7(tile_color),
        .source = .letter,
    };
}

const HttpResponse = struct {
    status: std.http.Status,
    body: []u8,
    content_type: ?[]u8,

    fn deinit(self: *HttpResponse, allocator: Allocator) void {
        allocator.free(self.body);
        if (self.content_type) |ct| allocator.free(ct);
        self.body = &.{};
        self.content_type = null;
    }
};

const HttpOutcome = union(enum) {
    fetch: ?HttpResponse,
    timer: void,
};

fn fetchTask(
    client: *std.http.Client,
    allocator: Allocator,
    url: []const u8,
    max_bytes: usize,
) ?HttpResponse {
    return httpGetOnce(client, allocator, url, max_bytes) catch null;
}

fn sleepTask(io: Io, timeout_ms: u64) void {
    const ms: i64 = if (timeout_ms > std.math.maxInt(i64)) std.math.maxInt(i64) else @intCast(timeout_ms);
    Io.sleep(io, .fromMilliseconds(ms), .awake) catch {};
}

fn httpGetWithTimeout(
    allocator: Allocator,
    io: Io,
    client: *std.http.Client,
    url: []const u8,
    max_bytes: usize,
    timeout_ms: u64,
) ?HttpResponse {
    var select_buf: [2]HttpOutcome = undefined;
    var select = Io.Select(HttpOutcome).init(io, &select_buf);

    select.concurrent(.fetch, fetchTask, .{ client, allocator, url, max_bytes }) catch {
        // Fallback when concurrency backend is unavailable.
        return httpGetOnce(client, allocator, url, max_bytes) catch null;
    };
    select.concurrent(.timer, sleepTask, .{ io, timeout_ms }) catch {
        // Cancel the already-queued fetch task before falling back synchronously.
        while (select.cancel()) |leftover| {
            switch (leftover) {
                .fetch => |maybe_resp| if (maybe_resp) |r| {
                    var copy = r;
                    copy.deinit(allocator);
                },
                .timer => {},
            }
        }
        return httpGetOnce(client, allocator, url, max_bytes) catch null;
    };

    const first = select.await() catch {
        while (select.cancel()) |leftover| {
            switch (leftover) {
                .fetch => |maybe_resp| if (maybe_resp) |r| {
                    var copy = r;
                    copy.deinit(allocator);
                },
                .timer => {},
            }
        }
        return null;
    };

    var winner: ?HttpResponse = switch (first) {
        .fetch => |resp| resp,
        .timer => null,
    };

    // Always cancel & drain the remaining task before returning so the shared
    // `client` and `allocator` are never touched concurrently by a lingering worker.
    while (select.cancel()) |leftover| {
        switch (leftover) {
            .fetch => |maybe_resp| if (maybe_resp) |r| {
                var copy = r;
                if (winner == null) {
                    winner = copy;
                } else {
                    copy.deinit(allocator);
                }
            },
            .timer => {},
        }
    }

    return winner;
}

fn httpGetOnce(
    client: *std.http.Client,
    allocator: Allocator,
    url: []const u8,
    max_bytes: usize,
) !HttpResponse {
    const uri = try std.Uri.parse(url);
    var req = try client.request(.GET, uri, .{
        .redirect_behavior = @fromBackingInt(@intCast(5)),
        .headers = .{
            .user_agent = .{ .override = user_agent },
        },
        .extra_headers = &.{
            .{ .name = "Accept", .value = "image/avif,image/webp,image/png,image/svg+xml,image/*;q=0.8,text/html;q=0.7,*/*;q=0.5" },
        },
    });
    defer req.deinit();

    try req.sendBodiless();

    var redirect_buf: [8 * 1024]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);

    if (response.head.status.class() != .success) {
        return error.HttpStatusNotOk;
    }

    const content_type: ?[]u8 = if (response.head.content_type) |ct|
        try allocator.dupe(u8, ct)
    else
        null;
    errdefer if (content_type) |ct| allocator.free(ct);

    const decompress_buf: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try allocator.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer if (decompress_buf.len > 0) allocator.free(decompress_buf);

    var transfer_buf: [4096]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

    const body = try reader.allocRemaining(allocator, .limited(max_bytes));
    return .{
        .status = response.head.status,
        .body = body,
        .content_type = content_type,
    };
}

const CandidateBest = struct {
    ext: []const u8,
    data: []u8,
    color: ?[7]u8,
    width: u32,
    is_svg: bool,

    fn deinit(self: *CandidateBest, allocator: Allocator) void {
        allocator.free(self.data);
    }
};

fn fetchFromSiteTier(
    allocator: Allocator,
    io: Io,
    client: *std.http.Client,
    domains: []const []u8,
    timeout_ms: u64,
) !?FetchResult {
    for (domains) |domain| {
        const home_url = try std.fmt.allocPrint(allocator, "https://{s}/", .{domain});
        defer allocator.free(home_url);

        var candidates: std.ArrayList([]u8) = .empty;
        defer {
            for (candidates.items) |u| allocator.free(u);
            candidates.deinit(allocator);
        }

        if (httpGetWithTimeout(allocator, io, client, home_url, max_html_bytes, timeout_ms)) |resp_val| {
            var resp = resp_val;
            defer resp.deinit(allocator);
            if (resp.body.len > 0) {
                try extractIconCandidates(allocator, &candidates, resp.body, domain, home_url);
            }
        }

        // Append direct probes (deduplicated)
        for (direct_probes) |probe| {
            const url = try std.fmt.allocPrint(allocator, "https://{s}{s}", .{ domain, probe });
            if (containsExact(candidates.items, url)) {
                allocator.free(url);
            } else {
                try candidates.append(allocator, url);
            }
        }

        const probe_limit = @min(candidates.items.len, max_site_probes);
        var best_png_svg: ?CandidateBest = null;
        var best_other: ?CandidateBest = null;
        errdefer {
            if (best_png_svg) |*b| b.deinit(allocator);
            if (best_other) |*b| b.deinit(allocator);
        }

        for (candidates.items[0..probe_limit]) |url| {
            var resp = httpGetWithTimeout(allocator, io, client, url, max_image_bytes, timeout_ms) orelse continue;
            const info = inspectImageBuffer(resp.body, resp.content_type) orelse {
                resp.deinit(allocator);
                continue;
            };
            if (resp.content_type) |ct| {
                allocator.free(ct);
                resp.content_type = null;
            }
            const width = info.width orelse 0;

            // Preferred immediate match: SVG or PNG with width >= 32.
            if (info.format == .svg or (info.format == .png and width >= 32)) {
                if (best_png_svg) |*b| b.deinit(allocator);
                if (best_other) |*b| b.deinit(allocator);
                return .{
                    .ext = info.format.ext(),
                    .data = resp.body,
                    .color = info.svg_color,
                    .source = .site,
                };
            }

            if (info.format == .png) {
                if (best_png_svg == null or width > best_png_svg.?.width) {
                    if (best_png_svg) |*b| b.deinit(allocator);
                    best_png_svg = .{
                        .ext = info.format.ext(),
                        .data = resp.body,
                        .color = null,
                        .width = width,
                        .is_svg = false,
                    };
                } else {
                    allocator.free(resp.body);
                }
            } else if (info.format != .ico and width >= 48) {
                if (best_other == null or width > best_other.?.width) {
                    if (best_other) |*b| b.deinit(allocator);
                    best_other = .{
                        .ext = info.format.ext(),
                        .data = resp.body,
                        .color = null,
                        .width = width,
                        .is_svg = false,
                    };
                } else {
                    allocator.free(resp.body);
                }
            } else {
                allocator.free(resp.body);
            }
        }

        if (best_png_svg) |b| {
            if (best_other) |*o| o.deinit(allocator);
            return .{
                .ext = b.ext,
                .data = b.data,
                .color = b.color,
                .source = .site,
            };
        }
        if (best_other) |b| {
            return .{
                .ext = b.ext,
                .data = b.data,
                .color = b.color,
                .source = .site,
            };
        }
    }
    return null;
}

fn fetchFromGoogleTier(
    allocator: Allocator,
    io: Io,
    client: *std.http.Client,
    domains: []const []u8,
    timeout_ms: u64,
) !?FetchResult {
    // Capture the generic globe baseline hash; if unavailable, skip Tier 2 rather than
    // risking saving a generic globe icon.
    var globe_resp = httpGetWithTimeout(allocator, io, client, globe_probe_url, max_image_bytes, timeout_ms) orelse return null;
    var globe_hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(globe_resp.body, &globe_hash, .{});
    globe_resp.deinit(allocator);

    for (domains) |domain| {
        const url = try std.fmt.allocPrint(allocator, "https://www.google.com/s2/favicons?domain={s}&sz=256", .{domain});
        defer allocator.free(url);

        var resp = httpGetWithTimeout(allocator, io, client, url, max_image_bytes, timeout_ms) orelse continue;
        const info = inspectImageBuffer(resp.body, resp.content_type) orelse {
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
            .ext = ImageFormat.png.ext(),
            .data = resp.body,
            .color = null,
            .source = .google,
        };
    }
    return null;
}

// ============================================================================
// Domain normalization & candidate generation
// ============================================================================

fn normalizeDomain(allocator: Allocator, raw: []const u8) !?[]u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;

    if (startsWithIgnoreCase(s, "https://")) {
        s = s[8..];
    } else if (startsWithIgnoreCase(s, "http://")) {
        s = s[7..];
    }

    // Strip path, query, fragment.
    if (std.mem.findAny(u8, s, "/?#")) |idx| {
        s = s[0..idx];
    }

    // Strip port if present (skip bracketed IPv6).
    if (s.len > 0 and s[0] != '[') {
        if (std.mem.findScalar(u8, s, ':')) |colon| {
            s = s[0..colon];
        }
    }

    // Strip trailing dots and whitespace.
    s = std.mem.trimEnd(u8, std.mem.trim(u8, s, " \t\r\n"), ".");
    if (s.len == 0) return null;

    // Basic host sanity check.
    if (std.mem.findAny(u8, s, " \t\r\n\\@") != null) return null;
    for (s) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '.' or c == '-';
        if (!ok) return null;
    }

    const out = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| {
        out[i] = std.ascii.toLower(c);
    }
    return out;
}

fn buildCandidateDomains(
    allocator: Allocator,
    out: *std.ArrayList([]u8),
    id: []const u8,
    name: []const u8,
    domain: ?[]const u8,
) !void {
    if (domain) |raw_dom| {
        if (try normalizeDomain(allocator, raw_dom)) |norm| {
            try appendUniqueOwned(allocator, out, norm);
            return;
        }
    }

    // Derive guessed `<slug>.com` candidates from name and id.
    const sources = [_][]const u8{ name, id };
    for (sources) |src| {
        const stripped = try stripTierSuffixes(allocator, src);
        defer allocator.free(stripped);
        try appendSlugDomain(allocator, out, stripped);
    }
    for (sources) |src| {
        try appendSlugDomain(allocator, out, src);
    }
    for (sources) |src| {
        if (firstWordSlug(src)) |word| {
            if (word.len >= 3) {
                try appendSlugDomain(allocator, out, word);
            }
        }
    }
}

fn stripTierSuffixes(allocator: Allocator, input: []const u8) ![]u8 {
    // Normalize delimiters (`-`, `_`) to spaces and collapse whitespace for matching.
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    var prev_space = true;
    for (input) |c| {
        if (c == '+' ) {
            try buf.appendSlice(allocator, "plus");
            prev_space = false;
        } else if (c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == '-' or c == '_') {
            if (!prev_space) {
                try buf.append(allocator, ' ');
                prev_space = true;
            }
        } else {
            try buf.append(allocator, std.ascii.toLower(c));
            prev_space = false;
        }
    }
    var cur = std.mem.trimEnd(u8, buf.items, " ");
    var changed = true;
    while (changed) {
        changed = false;
        for (tier_suffixes) |suffix| {
            if (cur.len > suffix.len and
                std.mem.endsWith(u8, cur, suffix) and
                cur[cur.len - suffix.len - 1] == ' ')
            {
                cur = std.mem.trimEnd(u8, cur[0 .. cur.len - suffix.len], " ");
                changed = true;
                break;
            }
        }
    }
    const result = try allocator.dupe(u8, cur);
    buf.deinit(allocator);
    return result;
}

fn appendSlugDomain(allocator: Allocator, out: *std.ArrayList([]u8), raw: []const u8) !void {
    var slug: std.ArrayList(u8) = .empty;
    defer slug.deinit(allocator);

    for (raw) |c| {
        if (c == '+') {
            try slug.appendSlice(allocator, "plus");
        } else if (std.ascii.isAlphanumeric(c)) {
            try slug.append(allocator, std.ascii.toLower(c));
        }
    }
    if (slug.items.len == 0) return;

    const candidate = try std.fmt.allocPrint(allocator, "{s}.com", .{slug.items});
    try appendUniqueOwned(allocator, out, candidate);
}

fn firstWordSlug(raw: []const u8) ?[]const u8 {
    var start: ?usize = null;
    for (raw, 0..) |c, i| {
        if (std.ascii.isAlphanumeric(c)) {
            if (start == null) start = i;
        } else if (start != null) {
            return raw[start.?..i];
        }
    }
    if (start) |s| return raw[s..];
    return null;
}

fn appendUniqueOwned(allocator: Allocator, list: *std.ArrayList([]u8), item: []u8) !void {
    if (containsExact(list.items, item)) {
        allocator.free(item);
        return;
    }
    errdefer allocator.free(item);
    try list.append(allocator, item);
}

// ============================================================================
// HTML <link> extraction & relative URL resolution
// ============================================================================

const RankedUrl = struct {
    url: []u8,
    score: i32,
};

fn extractIconCandidates(
    allocator: Allocator,
    out: *std.ArrayList([]u8),
    html: []const u8,
    domain: []const u8,
    base_url: []const u8,
) !void {
    var ranked: std.ArrayList(RankedUrl) = .empty;
    defer {
        for (ranked.items) |item| allocator.free(item.url);
        ranked.deinit(allocator);
    }

    var pos: usize = 0;
    while (pos < html.len) {
        const lt = std.mem.findScalarPos(u8, html, pos, '<') orelse break;
        // Skip HTML comments <!-- ... -->
        if (std.mem.startsWith(u8, html[lt..], "<!--")) {
            const end_comment = std.mem.findPos(u8, html, lt + 4, "-->") orelse break;
            pos = end_comment + 3;
            continue;
        }
        // Match `<link` followed by ASCII whitespace or `/` or `>`.
        if (lt + 5 <= html.len and std.ascii.eqlIgnoreCase(html[lt .. lt + 5], "<link")) {
            const after = if (lt + 5 < html.len) html[lt + 5] else 0;
            if (isAsciiWhitespace(after) or after == '/' or after == '>') {
                const gt = findTagEnd(html, lt + 5) orelse break;
                const attrs = html[lt + 5 .. gt];
                pos = gt + 1;

                const rel = getHtmlAttr(attrs, "rel") orelse continue;
                const raw_href = getHtmlAttr(attrs, "href") orelse continue;
                const sizes = getHtmlAttr(attrs, "sizes") orelse "";
                const mime = getHtmlAttr(attrs, "type") orelse "";

                const rel_kind = classifyRel(rel) orelse continue;
                const href_decoded = try decodeBasicEntities(allocator, std.mem.trim(u8, raw_href, " \t\r\n"));
                defer allocator.free(href_decoded);
                if (href_decoded.len == 0) continue;
                if (startsWithIgnoreCase(href_decoded, "data:") or startsWithIgnoreCase(href_decoded, "javascript:")) {
                    continue;
                }

                const resolved = try resolveUrl(allocator, domain, base_url, href_decoded);
                const score = scoreIconCandidate(rel_kind, resolved, mime, sizes);
                try ranked.append(allocator, .{ .url = resolved, .score = score });
                continue;
            }
        }
        pos = lt + 1;
    }

    // Stable descending sort by score.
    std.mem.sort(RankedUrl, ranked.items, {}, struct {
        fn lessThan(_: void, a: RankedUrl, b: RankedUrl) bool {
            return a.score > b.score;
        }
    }.lessThan);

    for (ranked.items) |item| {
        if (!containsExact(out.items, item.url)) {
            const dup = try allocator.dupe(u8, item.url);
            errdefer allocator.free(dup);
            try out.append(allocator, dup);
        }
    }
}

const RelKind = enum {
    apple_touch,
    icon,
};

fn classifyRel(rel: []const u8) ?RelKind {
    var has_icon = false;
    var it = std.mem.tokenizeAny(u8, rel, " \t\r\n");
    while (it.next()) |tok| {
        if (std.ascii.eqlIgnoreCase(tok, "apple-touch-icon") or
            std.ascii.eqlIgnoreCase(tok, "apple-touch-icon-precomposed"))
        {
            return .apple_touch;
        }
        if (std.ascii.eqlIgnoreCase(tok, "icon")) {
            has_icon = true;
        }
    }
    return if (has_icon) .icon else null;
}

fn scoreIconCandidate(rel_kind: RelKind, url: []const u8, mime: []const u8, sizes: []const u8) i32 {
    const base_score: i32 = if (rel_kind == .apple_touch)
        3000
    else if (containsIgnoreCase(mime, "svg") or pathEndsWithIgnoreCase(url, ".svg"))
        2500
    else if (containsIgnoreCase(mime, "png") or pathEndsWithIgnoreCase(url, ".png"))
        2000
    else
        1000;

    return base_score + parseMaxIconSize(sizes);
}

fn parseMaxIconSize(sizes: []const u8) i32 {
    var best: i32 = 0;
    var it = std.mem.tokenizeAny(u8, sizes, " \t\r\n");
    while (it.next()) |tok| {
        if (std.ascii.eqlIgnoreCase(tok, "any")) {
            if (512 > best) best = 512;
            continue;
        }
        if (std.mem.findAny(u8, tok, "xX")) |x_idx| {
            const w = std.fmt.parseInt(i32, tok[0..x_idx], 10) catch 0;
            if (w > best and w <= 4096) best = w;
        }
    }
    return best;
}

fn findTagEnd(html: []const u8, start: usize) ?usize {
    var i = start;
    var quote: u8 = 0;
    while (i < html.len) : (i += 1) {
        const c = html[i];
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '>') {
            return i;
        }
    }
    return null;
}

fn getHtmlAttr(attrs: []const u8, target: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < attrs.len) {
        while (i < attrs.len and (isAsciiWhitespace(attrs[i]) or attrs[i] == '/')) : (i += 1) {}
        if (i >= attrs.len) break;

        const name_start = i;
        while (i < attrs.len and !isAsciiWhitespace(attrs[i]) and attrs[i] != '=' and attrs[i] != '/') : (i += 1) {}
        const name = attrs[name_start..i];

        while (i < attrs.len and isAsciiWhitespace(attrs[i])) : (i += 1) {}
        if (i >= attrs.len or attrs[i] != '=') {
            if (std.ascii.eqlIgnoreCase(name, target)) return "";
            continue;
        }
        i += 1; // skip '='
        while (i < attrs.len and isAsciiWhitespace(attrs[i])) : (i += 1) {}
        if (i >= attrs.len) break;

        var val: []const u8 = undefined;
        if (attrs[i] == '"' or attrs[i] == '\'') {
            const q = attrs[i];
            i += 1;
            const val_start = i;
            while (i < attrs.len and attrs[i] != q) : (i += 1) {}
            val = attrs[val_start..i];
            if (i < attrs.len) i += 1;
        } else {
            const val_start = i;
            while (i < attrs.len and !isAsciiWhitespace(attrs[i]) and attrs[i] != '>') : (i += 1) {}
            val = attrs[val_start..i];
        }

        if (std.ascii.eqlIgnoreCase(name, target)) return val;
    }
    return null;
}

fn resolveUrl(allocator: Allocator, domain: []const u8, base_url: []const u8, href: []const u8) ![]u8 {
    if (startsWithIgnoreCase(href, "https://") or startsWithIgnoreCase(href, "http://")) {
        return allocator.dupe(u8, href);
    }
    if (std.mem.startsWith(u8, href, "//")) {
        return std.fmt.allocPrint(allocator, "https:{s}", .{href});
    }
    if (std.mem.startsWith(u8, href, "/")) {
        return std.fmt.allocPrint(allocator, "https://{s}{s}", .{ domain, href });
    }
    var rel = href;
    while (std.mem.startsWith(u8, rel, "./")) {
        rel = rel[2..];
    }
    // Strip filename from base_url after scheme://host.
    const scheme_end = std.mem.findPos(u8, base_url, 0, "://") orelse 0;
    const after_scheme = if (scheme_end > 0) scheme_end + 3 else 0;
    const slash = std.mem.findScalarLast(u8, base_url[after_scheme..], '/');
    const dir = if (slash) |s| base_url[0 .. after_scheme + s + 1] else base_url;
    if (std.mem.endsWith(u8, dir, "/")) {
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ dir, rel });
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, rel });
}

fn decodeBasicEntities(allocator: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            if (startsWithIgnoreCase(s[i..], "&amp;")) {
                try out.append(allocator, '&');
                i += 5;
                continue;
            }
            if (startsWithIgnoreCase(s[i..], "&quot;")) {
                try out.append(allocator, '"');
                i += 6;
                continue;
            }
            if (startsWithIgnoreCase(s[i..], "&#39;") or startsWithIgnoreCase(s[i..], "&apos;")) {
                try out.append(allocator, '\'');
                i += if (s[i + 1] == '#') 5 else 6;
                continue;
            }
        }
        try out.append(allocator, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

// ============================================================================
// File storage & cleanup
// ============================================================================

/// Writes `data` to `<icons_dir>/<id>.<ext>` via a sibling exclusive temp file + rename.
/// Returns an owned relative path `"icons/<id>.<ext>"`.
pub fn saveIconFile(
    allocator: Allocator,
    io: Io,
    icons_dir: []const u8,
    id: []const u8,
    ext: []const u8,
    data: []const u8,
) ![]u8 {
    if (!isSafeIconComponent(id) or !isSafeIconComponent(ext)) {
        return error.InvalidIconFilename;
    }
    const filename = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ id, ext });
    defer allocator.free(filename);
    if (!isSafeIconFilename(filename)) {
        return error.InvalidIconFilename;
    }

    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, icons_dir);

    var dir = try cwd.openDir(io, icons_dir, .{});
    defer dir.close(io);

    var rand_bytes: [3]u8 = undefined;
    io.random(&rand_bytes);
    const pid = std.os.linux.getpid();
    const tmp_name = try std.fmt.allocPrint(
        allocator,
        ".{s}.{d}.{x:0>2}{x:0>2}{x:0>2}.tmp",
        .{ filename, pid, rand_bytes[0], rand_bytes[1], rand_bytes[2] },
    );
    defer allocator.free(tmp_name);

    {
        var tmp_file = try dir.createFile(io, tmp_name, .{
            .exclusive = true,
            .truncate = true,
        });
        errdefer {
            tmp_file.close(io);
            dir.deleteFile(io, tmp_name) catch {};
        }
        try tmp_file.writeStreamingAll(io, data);
        tmp_file.close(io);
    }

    errdefer dir.deleteFile(io, tmp_name) catch {};
    try dir.rename(tmp_name, dir, filename, io);

    return std.fmt.allocPrint(allocator, "icons/{s}", .{filename});
}

/// Removes sibling `<id>.{svg,png,jpg,webp,ico}` files from `icons_dir` unless matching
/// `keep_rel` or present in `referenced`. Errors on missing directory/files are ignored.
pub fn cleanupSiblingIcons(
    allocator: Allocator,
    io: Io,
    icons_dir: []const u8,
    id: []const u8,
    keep_rel: []const u8,
    referenced: []const []const u8,
) void {
    if (!isSafeIconComponent(id)) return;
    const keep_name = stripIconsPrefix(keep_rel);

    var dir = Io.Dir.cwd().openDir(io, icons_dir, .{}) catch return;
    defer dir.close(io);

    for (icon_exts) |ext| {
        const filename = std.fmt.allocPrint(allocator, "{s}.{s}", .{ id, ext }) catch continue;
        defer allocator.free(filename);
        if (std.mem.eql(u8, filename, keep_name)) continue;

        var is_referenced = false;
        for (referenced) |ref| {
            if (std.mem.eql(u8, stripIconsPrefix(ref), filename)) {
                is_referenced = true;
                break;
            }
        }
        if (is_referenced) continue;

        dir.deleteFile(io, filename) catch {};
    }
}

/// Deletes `rel_path` (with optional leading `icons/` or `icons\`) inside `icons_dir`.
/// Rejects path traversal and returns `true` only if the file existed and was deleted.
/// Best-effort: returns `false` on `FileNotFound`, invalid path, or I/O errors.
pub fn removeIconFile(
    io: Io,
    icons_dir: []const u8,
    rel_path: []const u8,
) bool {
    const filename = stripIconsPrefix(rel_path);
    if (!isSafeIconFilename(filename)) return false;

    var dir = Io.Dir.cwd().openDir(io, icons_dir, .{}) catch return false;
    defer dir.close(io);

    dir.deleteFile(io, filename) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return false,
    };
    return true;
}

// ============================================================================
// Internal helpers
// ============================================================================

fn stripIconsPrefix(rel_path: []const u8) []const u8 {
    if (std.mem.startsWith(u8, rel_path, "icons/") or std.mem.startsWith(u8, rel_path, "icons\\")) {
        return rel_path[6..];
    }
    return rel_path;
}

fn isSafeIconComponent(s: []const u8) bool {
    if (s.len == 0) return false;
    if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    if (std.mem.findPos(u8, s, 0, "..") != null) return false;
    if (std.mem.findAny(u8, s, "/\\\x00") != null) return false;
    return true;
}

fn isSafeIconFilename(filename: []const u8) bool {
    return isSafeIconComponent(filename);
}

fn parseHexRgb(hex: []const u8) ?[3]u8 {
    if (hex.len == 4 and hex[0] == '#') {
        const r = hexDigit(hex[1]) orelse return null;
        const g = hexDigit(hex[2]) orelse return null;
        const b = hexDigit(hex[3]) orelse return null;
        return .{ r * 17, g * 17, b * 17 };
    }
    if (hex.len == 7 and hex[0] == '#') {
        const r = std.fmt.parseInt(u8, hex[1..3], 16) catch return null;
        const g = std.fmt.parseInt(u8, hex[3..5], 16) catch return null;
        const b = std.fmt.parseInt(u8, hex[5..7], 16) catch return null;
        return .{ r, g, b };
    }
    return null;
}

fn normalizeHex7(hex: []const u8) ?[7]u8 {
    const rgb = parseHexRgb(hex) orelse return null;
    var buf: [7]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "#{X:0>2}{X:0>2}{X:0>2}", .{ rgb[0], rgb[1], rgb[2] }) catch return null;
    return buf;
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn extractSvgFillColor(svg: []const u8) ?[7]u8 {
    var pos: usize = 0;
    while (pos < svg.len) {
        const idx = findPosIgnoreCase(svg, pos, "fill=") orelse return null;
        if (idx > 0 and (std.ascii.isAlphanumeric(svg[idx - 1]) or svg[idx - 1] == '-')) {
            pos = idx + 5;
            continue;
        }
        var v_start = idx + 5;
        if (v_start >= svg.len) return null;
        const quote = svg[v_start];
        if (quote != '"' and quote != '\'') {
            pos = v_start;
            continue;
        }
        v_start += 1;
        const v_end = std.mem.findScalarPos(u8, svg, v_start, quote) orelse return null;
        const val = std.mem.trim(u8, svg[v_start..v_end], " \t\r\n");
        if (val.len == 7 and val[0] == '#') {
            if (parseHexRgb(val) != null) {
                const is_excluded = std.ascii.eqlIgnoreCase(val, "#ffffff") or
                    std.ascii.eqlIgnoreCase(val, "#000000") or
                    std.ascii.eqlIgnoreCase(val, "#fefefe");
                if (!is_excluded) {
                    return normalizeHex7(val);
                }
            }
        }
        pos = v_end + 1;
    }
    return null;
}

fn firstUpperGlyph(trimmed: []const u8, buf: *[4]u8) []const u8 {
    if (trimmed.len == 0) return "?";
    const len = std.unicode.utf8ByteSequenceLength(trimmed[0]) catch return "?";
    if (len > trimmed.len) return "?";
    if (len == 1) {
        buf[0] = std.ascii.toUpper(trimmed[0]);
        return buf[0..1];
    }
    @memcpy(buf[0..len], trimmed[0..len]);
    return buf[0..len];
}

fn writeXmlEscaped(w: *Io.Writer, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\'' => try w.writeAll("&#39;"),
            else => try w.writeByte(c),
        }
    }
}

fn isAsciiWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == 0x0C;
}

fn trimLeadingAsciiWhitespace(data: []const u8) []const u8 {
    var i: usize = 0;
    while (i < data.len and isAsciiWhitespace(data[i])) : (i += 1) {}
    return data[i..];
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn findPosIgnoreCase(haystack: []const u8, start: usize, needle: []const u8) ?usize {
    if (needle.len == 0) return start;
    if (haystack.len < needle.len or start > haystack.len - needle.len) return null;
    var i = start;
    const limit = haystack.len - needle.len;
    while (i <= limit) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) {
            return i;
        }
    }
    return null;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return findPosIgnoreCase(haystack, 0, needle) != null;
}

fn pathEndsWithIgnoreCase(url: []const u8, suffix: []const u8) bool {
    const end = std.mem.findAny(u8, url, "?#") orelse url.len;
    const path = url[0..end];
    if (path.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(path[path.len - suffix.len ..], suffix);
}

fn containsExact(items: []const []u8, needle: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

// ============================================================================
// Unit tests (offline only — zero network requests)
// ============================================================================

test "fallbackColorForName is deterministic and in palette" {
    const c1 = fallbackColorForName("ExampleApp");
    const c2 = fallbackColorForName("exampleapp");
    try std.testing.expectEqualStrings(c1, c2);

    var found = false;
    for (fallback_palette) |p| {
        if (std.mem.eql(u8, p, c1)) found = true;
    }
    try std.testing.expect(found);

    // Known SHA-256 index check for "acme"
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash("acme", &digest, .{});
    const expected = fallback_palette[digest[0] % fallback_palette.len];
    try std.testing.expectEqualStrings(expected, fallbackColorForName("Acme"));
}

test "isLightHexColor handles 3-digit, 6-digit, and invalid hex" {
    try std.testing.expect(isLightHexColor("#FFFFFF", 0.7));
    try std.testing.expect(isLightHexColor("#fff", 0.7));
    try std.testing.expect(!isLightHexColor("#000000", 0.7));
    try std.testing.expect(!isLightHexColor("#0071E3", 0.7));
    try std.testing.expect(isLightHexColor("#F5F500", 0.7));
    try std.testing.expect(!isLightHexColor("not-a-color", 0.7));
}

test "renderLetterTileSvg escapes XML and selects contrasting text color" {
    const gpa = std.testing.allocator;

    const svg_dark = try renderLetterTileSvg(gpa, "  acme service", "#0071E3");
    defer gpa.free(svg_dark);
    try std.testing.expect(std.mem.findPos(u8, svg_dark, 0, "width=\"64\" height=\"64\"") != null);
    try std.testing.expect(std.mem.findPos(u8, svg_dark, 0, "fill=\"#0071E3\"") != null);
    try std.testing.expect(std.mem.findPos(u8, svg_dark, 0, "fill=\"#FFFFFF\"") != null);
    try std.testing.expect(std.mem.findPos(u8, svg_dark, 0, ">A</text>") != null);

    const svg_light = try renderLetterTileSvg(gpa, "&amp", "#FFFFFF");
    defer gpa.free(svg_light);
    try std.testing.expect(std.mem.findPos(u8, svg_light, 0, "fill=\"#1D1D1F\"") != null);
    try std.testing.expect(std.mem.findPos(u8, svg_light, 0, ">&amp;</text>") != null);

    const svg_empty = try renderLetterTileSvg(gpa, "   ", "#34C759");
    defer gpa.free(svg_empty);
    try std.testing.expect(std.mem.findPos(u8, svg_empty, 0, ">?</text>") != null);
}

test "inspectImageBuffer validates PNG, SVG, JPEG, WebP, ICO, HTML, and size bounds" {
    // Too small
    try std.testing.expect(inspectImageBuffer("tiny", null) == null);

    // Valid PNG 64x48
    var png: [24]u8 = undefined;
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, png[8..12], 13, .big);
    @memcpy(png[12..16], "IHDR");
    std.mem.writeInt(u32, png[16..20], 64, .big);
    std.mem.writeInt(u32, png[20..24], 48, .big);
    const png_info = inspectImageBuffer(&png, "image/png").?;
    try std.testing.expectEqual(ImageFormat.png, png_info.format);
    try std.testing.expectEqual(@as(?u32, 64), png_info.width);
    try std.testing.expectEqual(@as(?u32, 48), png_info.height);

    // Invalid PNG dimension (0 or > 4096)
    std.mem.writeInt(u32, png[16..20], 0, .big);
    try std.testing.expect(inspectImageBuffer(&png, null) == null);
    std.mem.writeInt(u32, png[16..20], 5000, .big);
    try std.testing.expect(inspectImageBuffer(&png, null) == null);

    // Valid SVG with color extraction (skips white/black/#fefefe)
    const svg = "  <?xml version=\"1.0\"?><svg viewBox=\"0 0 10 10\"><rect fill=\"#ffffff\"/><path fill=\"#000000\"/><path fill=\"#fefefe\"/><circle fill=\"#12ab34\"/></svg>";
    const svg_info = inspectImageBuffer(svg, "image/svg+xml").?;
    try std.testing.expectEqual(ImageFormat.svg, svg_info.format);
    try std.testing.expectEqualStrings("#12AB34", &svg_info.svg_color.?);

    // Reject incomplete SVG
    try std.testing.expect(inspectImageBuffer("<svg viewBox=\"0 0 10 10\"><rect/>", null) == null);

    // JPEG
    var jpg: [20]u8 = @splat(0);
    jpg[0] = 0xFF;
    jpg[1] = 0xD8;
    jpg[2] = 0xFF;
    try std.testing.expectEqual(ImageFormat.jpg, inspectImageBuffer(&jpg, "image/jpeg").?.format);

    // WebP
    var webp: [20]u8 = @splat(0);
    @memcpy(webp[0..4], "RIFF");
    @memcpy(webp[8..12], "WEBP");
    try std.testing.expectEqual(ImageFormat.webp, inspectImageBuffer(&webp, "image/webp").?.format);

    // ICO
    var ico: [20]u8 = @splat(0);
    ico[2] = 0x01;
    try std.testing.expectEqual(ImageFormat.ico, inspectImageBuffer(&ico, "image/x-icon").?.format);

    // Reject HTML by body and by content-type
    try std.testing.expect(inspectImageBuffer("<!DOCTYPE html><html><body>hi</body></html>", null) == null);
    try std.testing.expect(inspectImageBuffer("  <html><head></head></html>", null) == null);
    try std.testing.expect(inspectImageBuffer(&jpg, "text/html; charset=utf-8") == null);
}

test "mimeTypeForExt and enum string helpers" {
    try std.testing.expectEqualStrings("image/svg+xml", mimeTypeForExt("svg").?);
    try std.testing.expectEqualStrings("image/png", mimeTypeForExt("PNG").?);
    try std.testing.expectEqualStrings("image/jpeg", mimeTypeForExt("jpg").?);
    try std.testing.expectEqualStrings("image/webp", mimeTypeForExt("webp").?);
    try std.testing.expectEqualStrings("image/x-icon", mimeTypeForExt("ico").?);
    try std.testing.expect(mimeTypeForExt("bmp") == null);

    try std.testing.expectEqualStrings("site", IconSource.site.toString());
    try std.testing.expectEqualStrings("google", IconSource.google.toString());
    try std.testing.expectEqualStrings("letter", IconSource.letter.toString());
}

test "domain normalization and candidate generation" {
    const gpa = std.testing.allocator;

    // Explicit domain normalized
    var explicit: std.ArrayList([]u8) = .empty;
    defer {
        for (explicit.items) |d| gpa.free(d);
        explicit.deinit(gpa);
    }
    try buildCandidateDomains(gpa, &explicit, "my-app", "My App Pro", "  HTTPS://Sub.Example.ORG:8443/pricing?ref=1  ");
    try std.testing.expectEqual(@as(usize, 1), explicit.items.len);
    try std.testing.expectEqualStrings("sub.example.org", explicit.items[0]);

    // Guessed candidates strip tier suffixes and include raw + first word
    var guessed: std.ArrayList([]u8) = .empty;
    defer {
        for (guessed.items) |d| gpa.free(d);
        guessed.deinit(gpa);
    }
    try buildCandidateDomains(gpa, &guessed, "widget-cloud-pro", "Widget Cloud Premium", null);
    try std.testing.expect(containsExact(guessed.items, "widgetcloud.com"));
    try std.testing.expect(containsExact(guessed.items, "widgetcloudpremium.com"));
    try std.testing.expect(containsExact(guessed.items, "widgetcloudpro.com"));
    try std.testing.expect(containsExact(guessed.items, "widget.com"));
}

test "HTML link extraction resolves relative URLs and prioritizes icons" {
    const gpa = std.testing.allocator;
    const html =
        \\<!doctype html><html><head>
        \\<!-- <link rel="icon" href="/ignored-comment.png"> -->
        \\<link rel="shortcut icon" href="/old.ico">
        \\<link rel="icon" type="image/png" sizes="32x32" href="assets/icon-32.png?v=1&amp;x=2">
        \\<link rel="ICON" href="//cdn.example.test/logo.svg">
        \\<LINK rel="apple-touch-icon" sizes="180x180" href="/touch-180.png">
        \\<link rel="icon" href="data:image/png;base64,AAAA">
        \\</head></html>
    ;

    var out: std.ArrayList([]u8) = .empty;
    defer {
        for (out.items) |u| gpa.free(u);
        out.deinit(gpa);
    }
    try extractIconCandidates(gpa, &out, html, "example.test", "https://example.test/");

    try std.testing.expectEqual(@as(usize, 4), out.items.len);
    try std.testing.expectEqualStrings("https://example.test/touch-180.png", out.items[0]);
    try std.testing.expectEqualStrings("https://cdn.example.test/logo.svg", out.items[1]);
    try std.testing.expectEqualStrings("https://example.test/assets/icon-32.png?v=1&x=2", out.items[2]);
    try std.testing.expectEqualStrings("https://example.test/old.ico", out.items[3]);
}

test "saveIconFile, cleanupSiblingIcons, and removeIconFile" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base_path);
    const icons_dir = try std.fmt.allocPrint(gpa, "{s}/icons", .{base_path});
    defer gpa.free(icons_dir);

    const rel_png = try saveIconFile(gpa, io, icons_dir, "demo", "png", "0123456789abcdef");
    defer gpa.free(rel_png);
    try std.testing.expectEqualStrings("icons/demo.png", rel_png);

    const rel_svg = try saveIconFile(gpa, io, icons_dir, "demo", "svg", "<svg></svg><svg></svg>");
    defer gpa.free(rel_svg);
    const rel_ico = try saveIconFile(gpa, io, icons_dir, "demo", "ico", "0000010000000000");
    defer gpa.free(rel_ico);

    // Reject path traversal
    try std.testing.expectError(error.InvalidIconFilename, saveIconFile(gpa, io, icons_dir, "../escape", "png", "0123456789abcdef"));
    try std.testing.expect(!removeIconFile(io, icons_dir, "icons/../escape.png"));
    try std.testing.expect(!removeIconFile(io, icons_dir, "icons/sub/file.png"));

    // Keep demo.png (keep_rel) and demo.svg (referenced), remove demo.ico
    const referenced = [_][]const u8{"icons/demo.svg"};
    cleanupSiblingIcons(gpa, io, icons_dir, "demo", "icons/demo.png", &referenced);

    // Verify demo.png and demo.svg remain, demo.ico is gone
    var dir = try Io.Dir.openDirAbsolute(io, icons_dir, .{});
    defer dir.close(io);
    _ = try dir.statFile(io, "demo.png", .{});
    _ = try dir.statFile(io, "demo.svg", .{});
    try std.testing.expectError(error.FileNotFound, dir.statFile(io, "demo.ico", .{}));

    // removeIconFile deletes existing file and returns false for missing
    try std.testing.expect(removeIconFile(io, icons_dir, "icons/demo.png"));
    try std.testing.expect(!removeIconFile(io, icons_dir, "icons/demo.png"));
    try std.testing.expect(removeIconFile(io, icons_dir, "icons\\demo.svg"));
}

test "fetchIcon falls through to letter tile offline and all decls compile" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Empty id/name/domain skips network tiers completely and verifies Tier 3 end-to-end.
    var res = try fetchIcon(gpa, io, "", "", null, "#0071e3", 1000);
    defer res.deinit(gpa);
    try std.testing.expectEqual(IconSource.letter, res.source);
    try std.testing.expectEqualStrings("svg", res.ext);
    try std.testing.expectEqualStrings("#0071E3", &res.color.?);
    try std.testing.expect(std.mem.findPos(u8, res.data, 0, ">?</text>") != null);

    std.testing.refAllDecls(@This());
    _ = &fetchFromSiteTier;
    _ = &fetchFromGoogleTier;
    _ = &httpGetWithTimeout;
    _ = &httpGetOnce;
}
