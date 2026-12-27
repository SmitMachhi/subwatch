//! Public facade for calendar math, recurrence projection, timezone lookup,
//! money formatting, account resolution, and list/due report building.
//!
//! Usage notes:
//! - Pure module with zero global mutable state; only `std` is imported.
//! - Callers pass an explicit `Allocator` and `std.Io` where needed.
//! - `ListReport`, `DueReport`, and `orderedAccounts` return owned slices
//!   whose inner string fields borrow from input `subs` or `default_currency`.
//!   Keep inputs alive until reports are freed via `deinit`.
//! - Implementation lives in `src/recurrence/*.zig`.

const types = @import("recurrence/types.zig");
const calendar = @import("recurrence/calendar.zig");
const format = @import("recurrence/format.zig");
const tz = @import("recurrence/tz.zig");
const account = @import("recurrence/account.zig");
const list_report = @import("recurrence/list_report.zig");
const due_report = @import("recurrence/due_report.zig");

// Domain types
pub const Diagnostic = types.Diagnostic;
pub const Cycle = types.Cycle;
pub const Date = types.Date;
pub const YearMonth = types.YearMonth;
pub const Subscription = types.Subscription;
pub const Occurrence = types.Occurrence;
pub const AccountSubtotal = types.AccountSubtotal;
pub const ListReport = types.ListReport;
pub const DueItem = types.DueItem;
pub const DueReport = types.DueReport;
pub const max_remind_days = types.max_remind_days;
pub const default_remind_days = types.default_remind_days;
pub const AccountResolution = account.AccountResolution;
pub const TodayResult = tz.TodayResult;

// Calendar arithmetic and date formatting
pub const daysInMonth = calendar.daysInMonth;
pub const parseIsoDate = calendar.parseIsoDate;
pub const parseYearMonth = calendar.parseYearMonth;
pub const formatIsoDate = calendar.formatIsoDate;
pub const formatYearMonth = calendar.formatYearMonth;
pub const addMonths = calendar.addMonths;
pub const dayOfWeek = calendar.dayOfWeek;
pub const monthName = calendar.monthName;
pub const formatRowDate = calendar.formatRowDate;
pub const formatShortDate = calendar.formatShortDate;

// Cycle, currency, and JSON number formatting
pub const formatCycleLabel = format.formatCycleLabel;
pub const formatCurrency = format.formatCurrency;
pub const formatJsonNumber = format.formatJsonNumber;

// Timezone resolution and TZif lookup
pub const resolveTimezone = tz.resolveTimezone;
pub const todayInTimezone = tz.todayInTimezone;

// Accounts and sorting
pub const normalizeAccount = account.normalizeAccount;
pub const accountLocalPart = account.accountLocalPart;
pub const orderedAccounts = account.orderedAccounts;
pub const resolveAccountQuery = account.resolveAccountQuery;
pub const accountColorIndex = account.accountColorIndex;

// Report builders
pub const sortAndDedupeRemind = due_report.sortAndDedupeRemind;
pub const buildListReport = list_report.buildListReport;
pub const buildDueReport = due_report.buildDueReport;
