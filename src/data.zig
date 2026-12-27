//! Public facade for subscription data loading, validation, config loading,
//! atomic JSON persistence, and exclusive sibling lock-file management.
//!
//! Usage notes:
//! - Depends only on `std` and `recurrence.zig` through `src/data/*.zig`.
//! - Pass an explicit `Allocator`, `std.Io`, and `*Diagnostic` into every
//!   fallible operation; errors leave one human-readable message on `diag`.
//! - Always `defer lock.release(io, allocator);` after `Lock.acquire`.
//!
//! Honest limits:
//! - POSIX `sigaction` signal-cleanup globals are isolated in
//!   `src/data/lock_signal.zig` (see its header for details).

const paths = @import("data/paths.zig");
const schema = @import("data/schema.zig");
const config = @import("data/config.zig");
const store = @import("data/store.zig");
const lock = @import("data/lock.zig");

pub const default_lock_timeout_ms = lock.default_lock_timeout_ms;
pub const default_corrupt_stale_ms = lock.default_corrupt_stale_ms;

pub const Config = config.Config;
pub const InitResult = store.InitResult;
pub const Lock = lock.Lock;

pub const resolveDataPath = paths.resolveDataPath;
pub const iconsDir = paths.iconsDir;
pub const shotsDir = paths.shotsDir;
pub const loadConfig = config.loadConfig;
pub const initDataFile = store.initDataFile;

pub const validateId = schema.validateId;
pub const validateCurrency = schema.validateCurrency;
pub const validateColor = schema.validateColor;
pub const validateEmail = schema.validateEmail;

pub const loadSubscriptions = store.loadSubscriptions;
pub const saveSubscriptions = store.saveSubscriptions;
