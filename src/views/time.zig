//! The times the views show: the clock of a message, the day of a
//! separator, the short stamp of the room list, and the length of a video,
//! each written into a buffer the caller owns, as `std.mem.print` writes.
//!
//! Times are in milliseconds since the epoch, as Matrix's
//! `origin_server_ts` is, and they show on the clocks of a `Zone`, the
//! local one in the program. The calendar is std's `std.time.epoch`.

const std = @import("std");
const epoch = std.time.epoch;
pub const Zone = @import("Zone.zig");

const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const day_names = [_][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };

/// A moment split as a calendar shows it.
const Moment = struct {
    /// Days since the epoch, which tell two days apart.
    day: u47,
    year: epoch.Year,
    month: epoch.Month,
    /// The day of the month, from 1.
    month_day: u5,
    /// 0 for Monday.
    week_day: u3,
    hours: u5,
    minutes: u6,

    fn of(ms: i64, zone: *const Zone) Moment {
        const utc = @divFloor(ms, std.time.ms_per_s);
        const seconds: u64 = @intCast(@max(0, utc + zone.offsetAt(utc)));
        const at: epoch.EpochSeconds = .{ .secs = seconds };
        const epoch_day = at.getEpochDay();
        const year_day = epoch_day.calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        const clock_of_day = at.getDaySeconds();
        return .{
            .day = epoch_day.day,
            .year = year_day.year,
            .month = month_day.month,
            .month_day = month_day.day_index + 1,
            // 1 January 1970 was a Thursday.
            .week_day = @intCast((epoch_day.day + 3) % 7),
            .hours = clock_of_day.getHoursIntoDay(),
            .minutes = clock_of_day.getMinutesIntoHour(),
        };
    }

    fn monthName(moment: Moment) []const u8 {
        return month_names[moment.month.numeric() - 1];
    }
};

/// The clock of a message, such as "14:05".
pub fn clock(buffer: []u8, ms: i64, zone: *const Zone) []const u8 {
    const moment: Moment = .of(ms, zone);
    return std.mem.print(buffer, "{d:0>2}:{d:0>2}", .{ moment.hours, moment.minutes }) catch "";
}

/// The day that a separator of the timeline names, from `now_ms`: "Today",
/// "Yesterday", a weekday within the week, or the date.
pub fn day(buffer: []u8, ms: i64, now_ms: i64, zone: *const Zone) []const u8 {
    const moment: Moment = .of(ms, zone);
    const now: Moment = .of(now_ms, zone);
    if (moment.day == now.day) return "Today";
    if (moment.day + 1 == now.day) return "Yesterday";
    if (moment.day + 7 > now.day and moment.day < now.day) return day_names[moment.week_day];
    if (moment.year == now.year) return std.mem.print(buffer, "{s} {d} {s}", .{ day_names[moment.week_day], moment.month_day, moment.monthName() }) catch "";
    return std.mem.print(buffer, "{d} {s} {d}", .{ moment.month_day, moment.monthName(), moment.year }) catch "";
}

/// The short stamp the room list shows beside a room's last message: the
/// clock for today, a weekday's first three letters within the week, and
/// the day and month before that.
pub fn stamp(buffer: []u8, ms: i64, now_ms: i64, zone: *const Zone) []const u8 {
    const moment: Moment = .of(ms, zone);
    const now: Moment = .of(now_ms, zone);
    if (moment.day == now.day) return clock(buffer, ms, zone);
    if (moment.day + 7 > now.day and moment.day < now.day) return day_names[moment.week_day][0..3];
    return std.mem.print(buffer, "{d} {s}", .{ moment.month_day, moment.monthName()[0..3] }) catch "";
}

/// Whether `a` and `b` fall on one day, which a separator of the timeline
/// stands between when they do not.
pub fn isSameDay(a: i64, b: i64, zone: *const Zone) bool {
    return Moment.of(a, zone).day == Moment.of(b, zone).day;
}

/// How long a video or a sound lasts, as zui's player writes its time:
/// "0:16", "12:05", and from an hour "1:02:03".
pub fn length(buffer: []u8, ms: u64) []const u8 {
    const seconds = ms / std.time.ms_per_s;
    const minutes = seconds / 60;
    if (minutes < 60) return std.mem.print(buffer, "{d}:{d:0>2}", .{ minutes, seconds % 60 }) catch "";
    return std.mem.print(buffer, "{d}:{d:0>2}:{d:0>2}", .{ minutes / 60, minutes % 60, seconds % 60 }) catch "";
}

const testing = std.testing;

test "the times of a message, a separator and the room list" {
    // Wednesday 16 December 2026, 14:05 UTC.
    const now: i64 = 1_797_429_900_000;
    var buffer: [32]u8 = undefined;
    const utc = &Zone.utc;
    try testing.expectEqualStrings("14:05", clock(&buffer, now, utc));
    try testing.expectEqualStrings("Today", day(&buffer, now - std.time.ms_per_hour, now, utc));
    try testing.expectEqualStrings("Yesterday", day(&buffer, now - std.time.ms_per_day, now, utc));
    try testing.expectEqualStrings("Sunday", day(&buffer, now - (3 * std.time.ms_per_day), now, utc));
    try testing.expectEqualStrings("Wednesday 2 December", day(&buffer, now - (14 * std.time.ms_per_day), now, utc));
    try testing.expectEqualStrings("16 December 2025", day(&buffer, now - (365 * std.time.ms_per_day), now, utc));
    try testing.expectEqualStrings("Sun", stamp(&buffer, now - (3 * std.time.ms_per_day), now, utc));
    try testing.expectEqualStrings("2 Dec", stamp(&buffer, now - (14 * std.time.ms_per_day), now, utc));
    try testing.expect(isSameDay(now, now - std.time.ms_per_hour, utc));
    try testing.expect(!isSameDay(now, now - std.time.ms_per_day, utc));
}

test "a zone moves the clock, and the day with it" {
    // Friday 18 December 2026, 02:26 UTC, which is 21:26 of the Thursday
    // in New York.
    const now: i64 = 1_797_560_760_000;
    const new_york: Zone = .{ .tz = null, .rule = try .parse("EST5EDT,M3.2.0,M11.1.0") };
    var buffer: [32]u8 = undefined;
    try testing.expectEqualStrings("02:26", clock(&buffer, now, &Zone.utc));
    try testing.expectEqualStrings("21:26", clock(&buffer, now, &new_york));
    // 23:30 of the Thursday in UTC is 18:30 there: the same day as now.
    const evening = now - (3 * std.time.ms_per_hour) + (4 * std.time.ms_per_min);
    try testing.expectEqualStrings("Yesterday", day(&buffer, evening, now, &Zone.utc));
    try testing.expectEqualStrings("Today", day(&buffer, evening, now, &new_york));
    try testing.expect(isSameDay(evening, now, &new_york));
    try testing.expect(!isSameDay(evening, now, &Zone.utc));
}

test length {
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("0:16", length(&buffer, 16_400));
    try testing.expectEqualStrings("12:05", length(&buffer, 725_000));
    try testing.expectEqualStrings("1:02:03", length(&buffer, 3_723_000));
}
