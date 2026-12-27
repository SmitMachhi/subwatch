//! icon.zig - Subscription icon lookup, validation, SVG letter-tile fallback, and storage.
//!
//! No third-party Zig libraries (uses optional system `curl` for HTTP icon fetching).
//! No hidden global or mutable module state. Thin public facade over `src/icon/*.zig`.
//!
//! Lookup tiers in `fetchIcon` (simple-icons is intentionally omitted):
//!   1. `site`   - Normalize explicit `-domain` (or guess `<slug>.com` candidates from
//!                 `name`/`id`), fetch `https://<domain>/` (preserving `http://` for loopback hosts only),
//!                 extract `<link>` icon tags, append direct favicon/apple-touch probes, and
//!                 check up to 8 deduplicated URLs.
//!   2. `google` - Fetch Google's generic-globe baseline bytes, then query Google S2 favicons
//!                 (`sz=256`) for each candidate domain; accept PNGs > 16x16 whose bytes
//!                 differ from the generic globe (skipped for loopback hosts).
//!   3. `letter` - Always succeeds. Renders a 64x64 rounded SVG tile using `color_override`
//!                 or the deterministic 12-color palette hash of `name`.
//!
//! Usage & honest limits:
//!   - Pass a valid `std.Io` (e.g. `init.io`) and `env_map`. `fetchIcon` allocates
//!     `result.data`; caller must call `result.deinit(allocator)`.
//!   - See `src/icon/curl.zig` for `curl` dependency, `PATH` lookup, and temp-file behavior.
//!   - See `src/icon/store.zig` for atomic temp-file writes (no `fsync`) and best-effort removal.
//!   - See `src/icon/image.zig` for magic-byte validation limits (not full decoding).
//!   - See `src/icon/html.zig` for `<link>` tag scanning limits (not a full HTML5 parser).

const color = @import("icon/color.zig");
const image = @import("icon/image.zig");
const fetch = @import("icon/fetch.zig");
const store = @import("icon/store.zig");

pub const IconSource = fetch.IconSource;
pub const FetchResult = fetch.FetchResult;

pub const fallbackColorForName = color.fallbackColorForName;
pub const isLightHexColor = color.isLightHexColor;
pub const mimeTypeForExt = image.mimeTypeForExt;
pub const fetchIcon = fetch.fetchIcon;
pub const saveIconFile = store.saveIconFile;
pub const cleanupSiblingIcons = store.cleanupSiblingIcons;
pub const removeIconFile = store.removeIconFile;
