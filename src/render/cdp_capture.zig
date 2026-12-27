//! 10-step headless Chromium CDP screenshot capture sequence.
//!
//! Usage notes:
//! - Sets a 1280x800 @ 2x DPR viewport, forces `prefers-reduced-motion: reduce`,
//!   injects HTML via `Page.setDocumentContent`, waits for fonts, images, and
//!   two animation frames, then captures with `captureBeyondViewport: true`.
//! - Best-effort `Browser.close` errors are ignored; caller kills the child.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const devtools = @import("devtools.zig");
const ws_mod = @import("ws.zig");
const cdp = @import("cdp.zig");

const WsClient = ws_mod.WsClient;
const CdpJob = cdp.CdpJob;

const viewport_width: u32 = 1280;
const viewport_height: u32 = 800;
const device_scale_factor: u32 = 2;
const max_ws_header_bytes: usize = 16 * 1024;
const wait_ready_expr =
    "(async () => { await document.fonts.ready; " ++
    "await Promise.all(Array.from(document.images).map(img => " ++
    "img.complete ? (img.decode ? img.decode().catch(() => {}) : Promise.resolve()) " ++
    ": new Promise(r => { img.onload = r; img.onerror = r; }))); " ++
    "await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))); " ++
    "return true; })()";

/// Connect to DevTools, load `job.html`, and populate `job.png_bytes`.
pub fn captureViaCdp(job: *CdpJob) !void {
    const allocator = job.allocator;

    var ep = try devtools.readDevToolsEndpoint(job);
    defer ep.deinit(allocator);

    var stream = ep.addr.connect(job.io, .{ .mode = .stream }) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        job.setError(error.ScreenshotFailed, "Failed to connect to DevTools WebSocket: {s}", .{@errorName(err)});
        return error.ScreenshotFailed;
    };
    defer stream.close(job.io);

    var read_buf: [max_ws_header_bytes]u8 = undefined;
    var write_buf: [4096]u8 = undefined;
    var ws = initClient(allocator, job.io, stream, &read_buf, &write_buf);

    ws.handshake(ep.host_header, ep.path) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        job.setError(error.ScreenshotFailed, "DevTools WebSocket handshake failed: {s}", .{@errorName(err)});
        return error.ScreenshotFailed;
    };

    const session_id = try openBlankSession(allocator, &ws, job);
    defer allocator.free(session_id);

    try configureViewport(allocator, &ws, job, session_id);
    try loadAndWaitReady(allocator, &ws, job, session_id);
    job.png_bytes = try captureAndDecodePng(allocator, &ws, job, session_id);

    _ = cdp.call(&ws, job, "Browser.close", null, null, &.{}, false) catch {};
    job.clearError();
}

fn initClient(
    allocator: Allocator,
    io: Io,
    stream: Io.net.Stream,
    read_buf: []u8,
    write_buf: []u8,
) WsClient {
    return .{
        .allocator = allocator,
        .io = io,
        .stream = stream,
        .reader = stream.reader(io, read_buf),
        .writer = stream.writer(io, write_buf),
    };
}

fn openBlankSession(allocator: Allocator, ws: *WsClient, job: *CdpJob) ![]u8 {
    const target_id = (try cdp.call(
        ws,
        job,
        "Target.createTarget",
        null,
        "{\"url\":\"about:blank\"}",
        &.{"targetId"},
        false,
    )) orelse return error.ScreenshotFailed;
    defer allocator.free(target_id);

    var attach_params: Io.Writer.Allocating = .init(allocator);
    defer attach_params.deinit();
    try attach_params.writer.writeAll("{\"targetId\":");
    try std.json.Stringify.encodeJsonString(target_id, .{}, &attach_params.writer);
    try attach_params.writer.writeAll(",\"flatten\":true}");

    return (try cdp.call(
        ws,
        job,
        "Target.attachToTarget",
        null,
        attach_params.written(),
        &.{"sessionId"},
        false,
    )) orelse return error.ScreenshotFailed;
}

fn configureViewport(
    allocator: Allocator,
    ws: *WsClient,
    job: *CdpJob,
    session_id: []const u8,
) !void {
    const metrics_params = try std.fmt.allocPrint(
        allocator,
        "{{\"width\":{d},\"height\":{d},\"deviceScaleFactor\":{d},\"mobile\":false}}",
        .{ viewport_width, viewport_height, device_scale_factor },
    );
    defer allocator.free(metrics_params);
    _ = try cdp.call(ws, job, "Emulation.setDeviceMetricsOverride", session_id, metrics_params, &.{}, false);
    _ = try cdp.call(
        ws,
        job,
        "Emulation.setEmulatedMedia",
        session_id,
        "{\"features\":[{\"name\":\"prefers-reduced-motion\",\"value\":\"reduce\"}]}",
        &.{},
        false,
    );
}

fn loadAndWaitReady(
    allocator: Allocator,
    ws: *WsClient,
    job: *CdpJob,
    session_id: []const u8,
) !void {
    const frame_id = (try cdp.call(
        ws,
        job,
        "Page.getFrameTree",
        session_id,
        null,
        &.{ "frameTree", "frame", "id" },
        false,
    )) orelse return error.ScreenshotFailed;
    defer allocator.free(frame_id);

    var content_params: Io.Writer.Allocating = .init(allocator);
    defer content_params.deinit();
    try content_params.writer.writeAll("{\"frameId\":");
    try std.json.Stringify.encodeJsonString(frame_id, .{}, &content_params.writer);
    try content_params.writer.writeAll(",\"html\":");
    try std.json.Stringify.encodeJsonString(job.html, .{}, &content_params.writer);
    try content_params.writer.writeByte('}');
    _ = try cdp.call(ws, job, "Page.setDocumentContent", session_id, content_params.written(), &.{}, false);

    var eval_params: Io.Writer.Allocating = .init(allocator);
    defer eval_params.deinit();
    try eval_params.writer.writeAll("{\"expression\":");
    try std.json.Stringify.encodeJsonString(wait_ready_expr, .{}, &eval_params.writer);
    try eval_params.writer.writeAll(",\"awaitPromise\":true}");
    _ = try cdp.call(ws, job, "Runtime.evaluate", session_id, eval_params.written(), &.{}, true);
}

fn captureAndDecodePng(
    allocator: Allocator,
    ws: *WsClient,
    job: *CdpJob,
    session_id: []const u8,
) ![]u8 {
    const b64_png = (try cdp.call(
        ws,
        job,
        "Page.captureScreenshot",
        session_id,
        "{\"format\":\"png\",\"captureBeyondViewport\":true}",
        &.{"data"},
        false,
    )) orelse return error.ScreenshotFailed;
    defer allocator.free(b64_png);
    return cdp.decodeAndValidatePng(allocator, job, b64_png);
}
