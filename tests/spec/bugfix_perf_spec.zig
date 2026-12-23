const std = @import("std");
const testing = std.testing;
const zstring = @import("zstring");
const ZString = zstring.ZString;

test "ZString.lengthConst reuses cached_utf16_length and ZString.bytes exposes slice" {
    var s = ZString.init("hello😀world");
    try testing.expectEqualStrings("hello😀world", s.bytes());
    try testing.expect(s.cached_utf16_length == null);
    try testing.expectEqual(@as(usize, 12), s.lengthConst());

    // Populate cache via length(), then verify lengthConst() reads cache directly
    try testing.expectEqual(@as(usize, 12), s.length());
    try testing.expectEqual(@as(?usize, 12), s.cached_utf16_length);
    try testing.expectEqual(@as(usize, 12), s.lengthConst());

    // Sentinel test: prove lengthConst() actually returns cached_utf16_length when set
    var cached = ZString.init("abc");
    cached.cached_utf16_length = 99;
    try testing.expectEqual(@as(usize, 99), cached.lengthConst());

    // isWellFormed fast-paths (ASCII, valid UTF-8, WTF-8 paired vs lone, invalid UTF-8)
    try testing.expect(ZString.init("plain ascii 1234567890").isWellFormed());
    try testing.expect(ZString.init("café😀你好").isWellFormed());
    try testing.expect(ZString.init("\xED\xA0\xBD\xED\xB8\x80").isWellFormed());
    try testing.expect(!ZString.init("\xED\xA0\xBD").isWellFormed());
    try testing.expect(!ZString.init("\xED\xB8\x80").isWellFormed());
    try testing.expect(!ZString.init("abc\xFF").isWellFormed());
}

test "utf16IndexFromEndToBytePos agrees with lengthUtf16 on truncated trailing UTF-8" {
    const cases = [_][]const u8{
        "aaa\xE0b",
        "a\xF0\xE0b",
        "\xF0\x9F\xE0b",
        "a\xC3",
        "é\xE0b",
        "a😀\xE0b",
        "\xE0\xE0\x80",
    };

    for (cases) |s| {
        const total = zstring.utf16.lengthUtf16(s);
        try testing.expect(total > 0);
        for (0..total) |fwd_idx| {
            const from_end = total - fwd_idx;
            const fwd_pos = try zstring.utf16.utf16IndexToBytePos(s, fwd_idx);
            const rev_pos = try zstring.utf16.utf16IndexFromEndToBytePos(s, from_end);
            try testing.expectEqual(fwd_pos.byte_index, rev_pos.byte_index);
            try testing.expectEqual(fwd_pos.is_low_surrogate, rev_pos.is_low_surrogate);
        }
        try testing.expectError(error.IndexOutOfBounds, zstring.utf16.utf16IndexFromEndToBytePos(s, total + 1));
    }
}

test "trim, trimStart, trimEnd handle invalid UTF-8 and orphan 0x80 continuation bytes" {
    const alloc = testing.allocator;

    // Leading spaces before invalid UTF-8 lead byte must still be trimmed
    {
        const r_trim = try zstring.trimming.trim(alloc, "   \xFFa");
        defer alloc.free(r_trim);
        try testing.expectEqualStrings("\xFFa", r_trim);

        const r_start = try zstring.trimming.trimStart(alloc, "   \xFFa");
        defer alloc.free(r_start);
        try testing.expectEqualStrings("\xFFa", r_start);
    }

    // Trailing spaces after invalid UTF-8 lead byte must still be trimmed
    {
        const r_trim = try zstring.trimming.trim(alloc, "a\xFF   ");
        defer alloc.free(r_trim);
        try testing.expectEqualStrings("a\xFF", r_trim);

        const r_end = try zstring.trimming.trimEnd(alloc, "a\xFF   ");
        defer alloc.free(r_end);
        try testing.expectEqualStrings("a\xFF", r_end);
    }

    // Orphan continuation byte 0x80 must NOT be dropped when trimming trailing whitespace
    {
        const r_trim = try zstring.trimming.trim(alloc, "  a\x80   ");
        defer alloc.free(r_trim);
        try testing.expectEqualStrings("a\x80", r_trim);

        const r_end = try zstring.trimming.trimEnd(alloc, "a\x80   ");
        defer alloc.free(r_end);
        try testing.expectEqualStrings("a\x80", r_end);

        const r_start = try zstring.trimming.trimStart(alloc, "   \x80a");
        defer alloc.free(r_start);
        try testing.expectEqualStrings("\x80a", r_start);
    }

    // Unicode whitespace around invalid bytes
    {
        const r_uni = try zstring.trimming.trim(alloc, "\u{00A0}\u{2003}\xFF\x80\u{3000} ");
        defer alloc.free(r_uni);
        try testing.expectEqualStrings("\xFF\x80", r_uni);
    }
}

test "extractCodeUnit and split(\"\") align with lengthUtf16 on malformed 2-, 3-, and 4-byte UTF-8" {
    const alloc = testing.allocator;

    const malformed_cases = [_]struct {
        input: []const u8,
        expected: []const []const u8,
    }{
        .{ .input = "\xC3a", .expected = &.{ "\xC3", "a" } },
        .{ .input = "\xE0aa", .expected = &.{ "\xE0", "a", "a" } },
        .{ .input = "\xF0aaa", .expected = &.{ "\xF0", "a", "a", "a" } },
        // Valid 3-byte WTF-8 lone surrogate remains 1 unit of 3 bytes
        .{ .input = "x\xED\xA0\xBDy", .expected = &.{ "x", "\xED\xA0\xBD", "y" } },
    };

    for (malformed_cases) |tc| {
        try testing.expectEqual(tc.expected.len, zstring.utf16.lengthUtf16(tc.input));

        // Verify charAt / extractCodeUnit at every UTF-16 index
        for (tc.expected, 0..) |exp, idx| {
            const ch = try zstring.access.charAt(alloc, tc.input, @intCast(idx));
            defer alloc.free(ch);
            try testing.expectEqualStrings(exp, ch);
        }

        // Verify split("") produces identical parts
        const parts = try zstring.split.split(alloc, tc.input, "", null);
        defer zstring.split.freeSplitResult(alloc, parts);
        try testing.expectEqual(tc.expected.len, parts.len);
        for (tc.expected, parts) |exp, actual| {
            try testing.expectEqualStrings(exp, actual);
        }
    }
}

test "lastIndexOf ASCII and UTF-8 fast-paths including surrogate boundaries" {
    // ASCII
    try testing.expectEqual(@as(isize, 12), zstring.search.lastIndexOf("hello world hello", "hello", null));
    try testing.expectEqual(@as(isize, 12), zstring.search.lastIndexOf("hello world hello", "hello", 12));
    try testing.expectEqual(@as(isize, 0), zstring.search.lastIndexOf("hello world hello", "hello", 11));
    try testing.expectEqual(@as(isize, 0), zstring.search.lastIndexOf("hello world hello", "hello", 0));
    try testing.expectEqual(@as(isize, -1), zstring.search.lastIndexOf("hello", "world", null));
    try testing.expectEqual(@as(isize, -1), zstring.search.lastIndexOf("hello", "hello!", null));

    // UTF-8 with BMP and astral emoji (surrogate pairs)
    const u = "a😀b😀c"; // a=0, 😀=1..2, b=3, 😀=4..5, c=6
    try testing.expectEqual(@as(isize, 4), zstring.search.lastIndexOf(u, "😀", null));
    try testing.expectEqual(@as(isize, 4), zstring.search.lastIndexOf(u, "😀", 5)); // low half of 2nd emoji
    try testing.expectEqual(@as(isize, 4), zstring.search.lastIndexOf(u, "😀", 4)); // high half of 2nd emoji
    try testing.expectEqual(@as(isize, 1), zstring.search.lastIndexOf(u, "😀", 3)); // at 'b'
    try testing.expectEqual(@as(isize, 1), zstring.search.lastIndexOf(u, "😀", 2)); // low half of 1st emoji
    try testing.expectEqual(@as(isize, 1), zstring.search.lastIndexOf(u, "😀", 1)); // high half of 1st emoji
    try testing.expectEqual(@as(isize, -1), zstring.search.lastIndexOf(u, "😀", 0));
    try testing.expectEqual(@as(isize, 3), zstring.search.lastIndexOf(u, "b", 6));
    try testing.expectEqual(@as(isize, -1), zstring.search.lastIndexOf(u, "b", 2));
}

test "regex.match uses exact capture group count (including 0 and >15 groups)" {
    const alloc = testing.allocator;

    // 0 groups
    const m0 = (try zstring.regex.match(alloc, "hello world", "world")).?;
    defer m0.deinit();
    try testing.expectEqual(@as(usize, 0), m0.groups.len);

    // 2 groups
    const m2 = (try zstring.regex.match(alloc, "ab", "(a)(b)")).?;
    defer m2.deinit();
    try testing.expectEqual(@as(usize, 2), m2.groups.len);
    try testing.expectEqualStrings("a", m2.groups[0].?);
    try testing.expectEqualStrings("b", m2.groups[1].?);

    // 16 groups (> old hardcoded limit of 15)
    const pat16 = "(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)(k)(l)(m)(n)(o)(p)";
    const m16 = (try zstring.regex.match(alloc, "abcdefghijklmnop", pat16)).?;
    defer m16.deinit();
    try testing.expectEqual(@as(usize, 16), m16.groups.len);
    try testing.expectEqualStrings("a", m16.groups[0].?);
    try testing.expectEqualStrings("p", m16.groups[15].?);
}

test "transform, padding, and utility fast-paths preserve exact semantics" {
    const alloc = testing.allocator;

    // slice & substring non-ASCII relative end scan
    const s1 = try zstring.transform.slice(alloc, "café😀world", 4, 8);
    defer alloc.free(s1);
    try testing.expectEqualStrings("😀wo", s1);

    const s2 = try zstring.transform.substring(alloc, "café😀world", 8, 4);
    defer alloc.free(s2);
    try testing.expectEqualStrings("😀wo", s2);

    // repeat exponential doubling across odd/even/large counts
    const rep = try zstring.transform.repeat(alloc, "abc", 17);
    defer alloc.free(rep);
    try testing.expectEqual(@as(usize, 51), rep.len);
    try testing.expect(std.mem.startsWith(u8, rep, "abcabcabc"));
    try testing.expect(std.mem.endsWith(u8, rep, "abcabc"));

    // padStart / padEnd ASCII direct fast-path (single-char and multi-char)
    const ps1 = try zstring.padding.padStart(alloc, "42", 8, "0");
    defer alloc.free(ps1);
    try testing.expectEqualStrings("00000042", ps1);

    const ps2 = try zstring.padding.padStart(alloc, "xy", 9, "abc");
    defer alloc.free(ps2);
    try testing.expectEqualStrings("abcabca" ++ "xy", ps2);

    const pe1 = try zstring.padding.padEnd(alloc, "42", 8, ".");
    defer alloc.free(pe1);
    try testing.expectEqualStrings("42......", pe1);

    const pe2 = try zstring.padding.padEnd(alloc, "xy", 9, "abc");
    defer alloc.free(pe2);
    try testing.expectEqualStrings("xyabcabca", pe2);

    // raw pre-reserved capacity
    const raw_out = try zstring.utility.raw(alloc, &.{ "a", "b", "c" }, &.{ "1", "2" });
    defer alloc.free(raw_out);
    try testing.expectEqualStrings("a1b2c", raw_out);
}
