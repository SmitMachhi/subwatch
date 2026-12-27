//! Static self-contained HTML renderer and headless Chromium screenshot capture.
//!
//! Usage notes:
//! - Public facade over `render/*.zig` and comptime-concatenated `styles/*.css`.
//! - Generates a single HTML5 document with local icons inlined as base64 data
//!   URIs and zero `<script>` tags.
//! - `renderHtml`, `defaultShotPath`, and `captureScreenshot` return
//!   allocator-owned slices that the caller must free.
//! - Browser discovery order: `-browser` -> `SUBWATCH_BROWSER` -> `PATH`
//!   (`google-chrome`, `google-chrome-stable`, `chromium`, `chromium-browser`,
//!   `chrome`).
//!
//! Honest limits:
//! - Screenshot capture requires a local Chrome/Chromium binary and enforces a
//!   30s timeout via `Io.Select` (falls back to untimed capture if concurrency
//!   is unavailable).
//! - Static HTML controls use non-interactive `<span>` elements (no JS, no
//!   `disabled` attribute).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const recurrence = @import("recurrence.zig");
const html_mod = @import("render/html.zig");
const screenshot_mod = @import("render/screenshot.zig");

const Diagnostic = recurrence.Diagnostic;
const Date = recurrence.Date;
const Subscription = recurrence.Subscription;

/// Options controlling rendered month, filtering, highlight, icons, and static mode.
pub const RenderOptions = html_mod.RenderOptions;

const styles_css =
    @embedFile("styles/01-base.css") ++
    @embedFile("styles/02-topbar-layout.css") ++
    @embedFile("styles/03-summary.css") ++
    @embedFile("styles/04-calendar.css") ++
    @embedFile("styles/05-calendar-grid.css") ++
    @embedFile("styles/06-list-rows.css") ++
    @embedFile("styles/07-list-meta-states.css") ++
    @embedFile("styles/08-motion-responsive.css");

/// Render a self-contained static HTML5 document for the given subscriptions and view options.
pub fn renderHtml(
    allocator: Allocator,
    io: Io,
    subs: []const Subscription,
    opts: RenderOptions,
) ![]u8 {
    return html_mod.renderHtml(allocator, io, subs, opts, styles_css);
}

/// Build the default screenshot output path matching the Node CLI naming convention:
/// `<shots_dir>/<YYYY-MM-DD>[-<accountLocalSlug>][-<highlight>].png`.
pub fn defaultShotPath(
    allocator: Allocator,
    shots_dir: []const u8,
    today: Date,
    resolved_account: ?[]const u8,
    highlight_id: ?[]const u8,
) ![]u8 {
    var name_buf: std.ArrayList(u8) = .empty;
    defer name_buf.deinit(allocator);

    const iso = recurrence.formatIsoDate(today);
    try name_buf.appendSlice(allocator, &iso);

    if (resolved_account) |acct| {
        const local = recurrence.accountLocalPart(acct);
        const slug = try slugifyAccountLocal(allocator, local);
        defer allocator.free(slug);
        if (slug.len > 0) {
            try name_buf.append(allocator, '-');
            try name_buf.appendSlice(allocator, slug);
        }
    }

    if (highlight_id) |hl| {
        const trimmed = std.mem.trim(u8, hl, " \t\r\n");
        if (trimmed.len > 0) {
            try name_buf.append(allocator, '-');
            try name_buf.appendSlice(allocator, trimmed);
        }
    }

    try name_buf.appendSlice(allocator, ".png");
    return std.fs.path.join(allocator, &.{ shots_dir, name_buf.items });
}

/// Render `subs` as static HTML and capture a 2x retina PNG at `out_path` via CDP.
/// Returns the owned absolute output path on success.
pub fn captureScreenshot(
    allocator: Allocator,
    io: Io,
    subs: []const Subscription,
    opts: RenderOptions,
    out_path: []const u8,
    browser_override: ?[]const u8,
    env_map: *const std.process.Environ.Map,
    diag: *Diagnostic,
) ![]u8 {
    return screenshot_mod.captureScreenshot(
        allocator,
        io,
        subs,
        opts,
        styles_css,
        out_path,
        browser_override,
        env_map,
        diag,
    );
}

fn slugifyAccountLocal(allocator: Allocator, local: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    var pending_dash = false;
    for (local) |c_raw| {
        const c = std.ascii.toLower(c_raw);
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') {
            if (pending_dash and out.items.len > 0) {
                try out.append(allocator, '-');
            }
            pending_dash = false;
            try out.append(allocator, c);
        } else {
            pending_dash = true;
        }
    }

    var start: usize = 0;
    while (start < out.items.len and out.items[start] == '-') start += 1;
    var end: usize = out.items.len;
    while (end > start and out.items[end - 1] == '-') end -= 1;
    return allocator.dupe(u8, out.items[start..end]);
}
