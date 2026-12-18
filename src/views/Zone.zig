//! A time zone: the changes of offset from UTC that a place's clocks have
//! made, as a TZif file lists them (RFC 8536, which `std.Tz` reads), and
//! the rule of the file's footer, a POSIX TZ string, which holds after the
//! last change. std reads the footer and does not apply it, so a "slim"
//! file, whose changes for New York end in 2007, would leave every later
//! time at the offset of that last change; `Rule` applies it.
//!
//! `load` finds the zone of the environment as the C library does: `TZ`
//! names a file, a zone under the zoneinfo directory, or a rule of its own,
//! and without it the zone is `/etc/localtime`.

const Zone = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const epoch = std.time.epoch;
const s_per_hour = std.time.s_per_hour;
const s_per_day = std.time.s_per_day;

const log = std.log.scoped(.zone);

/// The changes the file lists, or null for a zone that a rule alone gives.
tz: ?std.Tz,
/// The rule after the last change, or null for a file without one.
rule: ?Rule,

/// Coordinated Universal Time, the zone of a program that finds none.
pub const utc: Zone = .{ .tz = null, .rule = null };

/// A TZif file is far smaller; New York's, with changes to 2037, is 3.5 KiB.
const max_file_bytes = 64 * 1024;

/// Reads a TZif file, as `std.Tz.parse` does, with the rule of its footer.
pub fn parse(gpa: Allocator, reader: *Io.Reader) !Zone {
    var tz: std.Tz = try .parse(gpa, reader);
    errdefer tz.deinit();
    const rule: ?Rule = if (tz.footer) |footer| Rule.parse(footer) catch null else null;
    return .{ .tz = tz, .rule = rule };
}

/// The zone that `environ` names, or UTC when it names none that reads,
/// which it logs: a clock in UTC is better than none.
pub fn load(gpa: Allocator, io: Io, environ: *const std.process.Environ.Map) Zone {
    const value = environ.get("TZ") orelse return read(gpa, io, "/etc/localtime") catch |err| {
        log.warn("times show in UTC, since /etc/localtime does not read: {t}", .{err});
        return utc;
    };
    if (value.len == 0) return utc;
    const name = if (value[0] == ':') value[1..] else value;
    if (name.len != 0 and name[0] == '/') return read(gpa, io, name) catch |err| {
        log.warn("times show in UTC, since the file that TZ names does not read: {t}", .{err});
        return utc;
    };
    // A zone of the zoneinfo directory goes before a rule, as in the C
    // library, where "EST5EDT" is both.
    if (name.len != 0 and std.mem.find(u8, name, "..") == null) {
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const directory = environ.get("TZDIR") orelse "/usr/share/zoneinfo";
        if (std.mem.print(&buffer, "{s}/{s}", .{ directory, name })) |path| {
            if (read(gpa, io, path)) |zone| return zone else |_| {}
        } else |_| {}
    }
    if (Rule.parse(name)) |rule| return .{ .tz = null, .rule = rule } else |_| {}
    log.warn("times show in UTC, since TZ names no zone and holds no rule", .{});
    return utc;
}

fn read(gpa: Allocator, io: Io, path: []const u8) !Zone {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes));
    defer gpa.free(bytes);
    var reader: Io.Reader = .fixed(bytes);
    return parse(gpa, &reader);
}

pub fn deinit(zone: *Zone) void {
    if (zone.tz) |*tz| tz.deinit();
    zone.* = undefined;
}

/// How far the zone's clocks stood ahead of UTC at `seconds` since the
/// epoch, in seconds: negative west of Greenwich.
pub fn offsetAt(zone: *const Zone, seconds: i64) i32 {
    if (zone.tz) |*tz| {
        const changes = tz.transitions;
        const is_past_changes = changes.len == 0 or seconds >= changes[changes.len - 1].ts;
        if (!is_past_changes or zone.rule == null) {
            // Before the first change, the clocks kept the first type (RFC 8536, 3.2).
            if (changes.len == 0 or seconds < changes[0].ts) return tz.timetypes[0].offset;
            const after = std.sort.upperBound(std.tz.Transition, changes, seconds, orderChange);
            return changes[after - 1].timetype.offset;
        }
    }
    const rule = zone.rule orelse return 0;
    return rule.offsetAt(seconds);
}

fn orderChange(seconds: i64, change: std.tz.Transition) std.math.Order {
    return std.math.order(seconds, change.ts);
}

/// A POSIX TZ string, as a TZif footer or `TZ` holds it, such as
/// "EST5EDT,M3.2.0,M11.1.0": the standard offset, and for a zone that
/// keeps daylight time, its offset and the days it starts and ends.
pub const Rule = struct {
    /// Seconds ahead of UTC.
    standard: i32,
    daylight: ?Daylight,

    pub const Daylight = struct {
        /// Seconds ahead of UTC.
        offset: i32,
        start: Change,
        end: Change,
    };

    /// When the clocks change: a day, and the time of that day as the
    /// clocks before the change show it, in seconds after midnight.
    pub const Change = struct {
        date: Date,
        time: i32,

        /// The change of `year`, in seconds since the epoch of the clocks
        /// before it.
        fn localAt(change: Change, year: epoch.Year) i64 {
            return change.date.day(year) * s_per_day + change.time;
        }
    };

    pub const Date = union(enum) {
        /// "Jn": the nth day of the year, from 1, where 29 February never
        /// counts.
        julian: u9,
        /// "n": the nth day of the year, from 0, where 29 February counts.
        year_day: u9,
        /// "Mm.w.d": weekday d, from 0 for Sunday, of week w of month m,
        /// where week 5 is the last.
        month_week: struct { month: epoch.Month, week: u3, week_day: u3 },

        /// The date in `year`, in days since the epoch.
        fn day(date: Date, year: epoch.Year) i64 {
            switch (date) {
                .julian => |n| return yearStart(year) + n - 1 + @intFromBool(epoch.isLeapYear(year) and n >= 60),
                .year_day => |n| return yearStart(year) + n,
                .month_week => |m| {
                    const first = monthStart(year, m.month);
                    // 1 January 1970 was a Thursday, weekday 4.
                    const first_week_day = @mod(first + 4, 7);
                    var result = first + @mod(@as(i64, m.week_day) - first_week_day, 7) + (@as(i64, m.week) - 1) * 7;
                    const end = first + epoch.getDaysInMonth(year, m.month);
                    while (result >= end) result -= 7;
                    return result;
                },
            }
        }
    };

    /// Reads the rule `text` holds, which a zone whose name the rule
    /// gives and nothing else may hold too.
    pub fn parse(text: []const u8) error{InvalidRule}!Rule {
        var scanner: Scanner = .{ .text = text };
        try scanner.name();
        // POSIX counts an offset west of Greenwich as positive, the
        // opposite of TZif and of this type.
        const standard = -try scanner.duration(24);
        if (scanner.isDone()) return .{ .standard = standard, .daylight = null };
        try scanner.name();
        const offset = if (scanner.peek() == ',') standard + s_per_hour else -try scanner.duration(24);
        // Without the days, the C library guesses the United States'
        // rule; a TZif footer always gives them.
        if (!scanner.eat(',')) return error.InvalidRule;
        const start = try scanner.change();
        if (!scanner.eat(',')) return error.InvalidRule;
        const end = try scanner.change();
        if (!scanner.isDone()) return error.InvalidRule;
        return .{ .standard = standard, .daylight = .{ .offset = offset, .start = start, .end = end } };
    }

    /// How far the clocks stand ahead of UTC at `seconds` since the epoch.
    pub fn offsetAt(rule: Rule, seconds: i64) i32 {
        const daylight = rule.daylight orelse return rule.standard;
        const year = yearOf(seconds + rule.standard);
        const start = daylight.start.localAt(year) - rule.standard;
        const end = daylight.end.localAt(year) - daylight.offset;
        // South of the equator, daylight time runs over the new year.
        const is_daylight = if (start <= end)
            start <= seconds and seconds < end
        else
            seconds < end or seconds >= start;
        return if (is_daylight) daylight.offset else rule.standard;
    }
};

const Scanner = struct {
    text: []const u8,
    index: usize = 0,

    fn peek(scanner: *const Scanner) ?u8 {
        return if (scanner.index < scanner.text.len) scanner.text[scanner.index] else null;
    }

    fn isDone(scanner: *const Scanner) bool {
        return scanner.index == scanner.text.len;
    }

    fn eat(scanner: *Scanner, c: u8) bool {
        if (scanner.peek() != c) return false;
        scanner.index += 1;
        return true;
    }

    /// A zone's abbreviation, which the rule does not need: three letters
    /// or more, or anything but '>' between '<' and '>', as "<+03>".
    fn name(scanner: *Scanner) error{InvalidRule}!void {
        if (scanner.eat('<')) {
            const end = std.mem.findScalarPos(u8, scanner.text, scanner.index, '>') orelse return error.InvalidRule;
            if (end == scanner.index) return error.InvalidRule;
            scanner.index = end + 1;
            return;
        }
        const start = scanner.index;
        while (scanner.peek()) |c| : (scanner.index += 1) {
            if (!std.ascii.isAlphabetic(c)) break;
        }
        if (scanner.index - start < 3) return error.InvalidRule;
    }

    /// "[+-]hh[:mm[:ss]]", of at most `max_hours` hours, in seconds.
    fn duration(scanner: *Scanner, max_hours: u16) error{InvalidRule}!i32 {
        const sign: i32 = if (scanner.eat('-')) -1 else if (scanner.eat('+')) 1 else 1;
        var seconds: i32 = @as(i32, try scanner.number(0, max_hours)) * s_per_hour;
        if (scanner.eat(':')) {
            seconds += @as(i32, try scanner.number(0, 59)) * std.time.s_per_min;
            if (scanner.eat(':')) seconds += try scanner.number(0, 59);
        }
        return sign * seconds;
    }

    /// When the clocks change: "Jn", "n" or "Mm.w.d", and "/time", 02:00
    /// when it is left out, of up to 167 hours either way (RFC 8536, 3.3.1).
    fn change(scanner: *Scanner) error{InvalidRule}!Rule.Change {
        const date: Rule.Date = if (scanner.eat('J'))
            .{ .julian = @intCast(try scanner.number(1, 365)) }
        else if (scanner.eat('M')) date: {
            const month = try scanner.number(1, 12);
            if (!scanner.eat('.')) return error.InvalidRule;
            const week = try scanner.number(1, 5);
            if (!scanner.eat('.')) return error.InvalidRule;
            const week_day = try scanner.number(0, 6);
            break :date .{ .month_week = .{ .month = @fromBackingInt(@intCast(month)), .week = @intCast(week), .week_day = @intCast(week_day) } };
        } else .{ .year_day = @intCast(try scanner.number(0, 365)) };
        const time = if (scanner.eat('/')) try scanner.duration(167) else 2 * s_per_hour;
        return .{ .date = date, .time = time };
    }

    fn number(scanner: *Scanner, min: u16, max: u16) error{InvalidRule}!u16 {
        const start = scanner.index;
        while (scanner.peek()) |c| : (scanner.index += 1) {
            if (!std.ascii.isDigit(c)) break;
        }
        const value = std.fmt.parseInt(u16, scanner.text[start..scanner.index], 10) catch return error.InvalidRule;
        if (value < min or value > max) return error.InvalidRule;
        return value;
    }
};

/// The year of `seconds` since the epoch; 1970 for any time before it.
fn yearOf(seconds: i64) epoch.Year {
    const days: u47 = @intCast(@max(0, @divFloor(seconds, s_per_day)));
    const epoch_day: epoch.EpochDay = .{ .day = days };
    return epoch_day.calculateYearDay().year;
}

/// The first day of `year`, in days since the epoch.
fn yearStart(year: epoch.Year) i64 {
    // 365 days a year, and one for each 29 February between: the leap
    // years before `year`, less the 477 before 1970.
    const before: i64 = @as(i64, year) - 1;
    const leap_days = @divFloor(before, 4) - @divFloor(before, 100) + @divFloor(before, 400) - 477;
    return (@as(i64, year) - epoch.epoch_year) * 365 + leap_days;
}

/// The first day of `month` in `year`, in days since the epoch.
fn monthStart(year: epoch.Year, month: epoch.Month) i64 {
    var result = yearStart(year);
    for (1..month.numeric()) |m| result += epoch.getDaysInMonth(year, @fromBackingInt(@intCast(m)));
    return result;
}

const testing = std.testing;

test "a rule of New York keeps daylight time from the second Sunday of March to the first of November" {
    const rule: Rule = try .parse("EST5EDT,M3.2.0,M11.1.0");
    try testing.expectEqual(-5 * s_per_hour, rule.standard);
    try testing.expectEqual(-4 * s_per_hour, rule.daylight.?.offset);
    // 2026-03-08 07:00 UTC is 02:00 EST, when the clocks go forward.
    try testing.expectEqual(-5 * s_per_hour, rule.offsetAt(1772953200 - 1));
    try testing.expectEqual(-4 * s_per_hour, rule.offsetAt(1772953200));
    // 2026-11-01 06:00 UTC is 02:00 EDT, when they go back.
    try testing.expectEqual(-4 * s_per_hour, rule.offsetAt(1793512800 - 1));
    try testing.expectEqual(-5 * s_per_hour, rule.offsetAt(1793512800));
    // 2040-01-15 and 2040-07-01, past any list of changes.
    try testing.expectEqual(-5 * s_per_hour, rule.offsetAt(2210241600));
    try testing.expectEqual(-4 * s_per_hour, rule.offsetAt(2224756800));
}

test "a rule of Sydney keeps daylight time over the new year" {
    const rule: Rule = try .parse("AEST-10AEDT,M10.1.0,M4.1.0/3");
    // 2026-01-15 and 2026-07-15 at noon UTC.
    try testing.expectEqual(11 * s_per_hour, rule.offsetAt(1768478400));
    try testing.expectEqual(10 * s_per_hour, rule.offsetAt(1784116800));
}

test "a rule may name its zone in angle brackets, keep one offset, or keep daylight time all year" {
    const moscow: Rule = try .parse("<+03>-3");
    try testing.expectEqual(3 * s_per_hour, moscow.offsetAt(1784116800));
    try testing.expect(moscow.daylight == null);
    // From 00:00 of 1 January to 25:00 of 31 December, by standard and daylight time.
    const always: Rule = try .parse("<-03>3<-02>,J1/0,J365/25");
    try testing.expectEqual(-2 * s_per_hour, always.offsetAt(1768478400));
    try testing.expectEqual(-2 * s_per_hour, always.offsetAt(1784116800));
    const half: Rule = try .parse("<+0530>-5:30");
    try testing.expectEqual(5 * s_per_hour + 30 * std.time.s_per_min, half.standard);
}

test "a rule that breaks the grammar does not read" {
    for ([_][]const u8{ "", "EST", "ES5", "5", "EST5EDT", "EST5EDT,M13.1.0,M11.1.0", "EST5EDT,M3.2.0", "EST5EDT,M3.2.0,M11.1.0x", "<>5" }) |text| {
        try testing.expectError(error.InvalidRule, Rule.parse(text));
    }
}

test "a zone takes the offset of the last change before a time, and its rule after the last" {
    var types = [_]std.tz.Timetype{
        .{ .offset = -17762, .flags = 0, .name_data = "LMT\x00\x00\x00".* },
        .{ .offset = -4 * s_per_hour, .flags = 1, .name_data = "EDT\x00\x00\x00".* },
        .{ .offset = -5 * s_per_hour, .flags = 0, .name_data = "EST\x00\x00\x00".* },
    };
    const changes = [_]std.tz.Transition{
        .{ .ts = 1000, .timetype = &types[2] },
        .{ .ts = 2000, .timetype = &types[1] },
        .{ .ts = 3000, .timetype = &types[2] },
    };
    var zone: Zone = .{
        .tz = .{ .allocator = testing.allocator, .transitions = &changes, .timetypes = &types, .leapseconds = &.{}, .footer = null },
        .rule = null,
    };
    try testing.expectEqual(-17762, zone.offsetAt(999));
    try testing.expectEqual(-5 * s_per_hour, zone.offsetAt(1000));
    try testing.expectEqual(-4 * s_per_hour, zone.offsetAt(2999));
    try testing.expectEqual(-5 * s_per_hour, zone.offsetAt(2224756800));
    zone.rule = try .parse("EST5EDT,M3.2.0,M11.1.0");
    try testing.expectEqual(-4 * s_per_hour, zone.offsetAt(2999));
    try testing.expectEqual(-4 * s_per_hour, zone.offsetAt(2224756800));
    try testing.expectEqual(0, Zone.utc.offsetAt(2224756800));
}

test "the first day of a year and of a month count the leap days before them" {
    try testing.expectEqual(0, yearStart(1970));
    try testing.expectEqual(1096, yearStart(1973));
    // 2026-03-01 is day 20513 since the epoch.
    try testing.expectEqual(20513, monthStart(2026, .mar));
    try testing.expectEqual(2026, yearOf(1797560760));
}
