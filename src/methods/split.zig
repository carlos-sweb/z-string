const units = @import("../core/units.zig");
const std = @import("std");
const utf16 = @import("../core/utf16.zig");
const Allocator = std.mem.Allocator;

/// String.prototype.split(separator, limit)
/// Spec: https://tc39.es/ecma262/#sec-string.prototype.split
///
/// Splits a String object into an array of strings by separating the string
/// into substrings, using a specified separator string to determine where
/// to make each split.
///
/// Examples:
///   split("a,b,c", ",", null) -> ["a", "b", "c"]
///   split("hello", "", null) -> ["h", "e", "l", "l", "o"]
///   split("a,b,c", ",", 2) -> ["a", "b"]
///   split("test", null, null) -> ["test"]
///
/// Returns an array of strings. The caller is responsible for freeing both
/// the array itself and each individual string in the array.
pub fn split(allocator: Allocator, str: []const u8, separator: ?[]const u8, limit: ?usize) ![][]u8 {
    var result: std.ArrayList([]u8) = .empty;
    errdefer {
        for (result.items) |item| {
            allocator.free(item);
        }
        result.deinit(allocator);
    }

    if (limit != null and limit.? == 0) return result.toOwnedSlice(allocator);

    // If separator is null, return array with whole string
    if (separator == null) {
        const copy = try allocator.dupe(u8, str);
        try appendAllocated(&result, allocator, copy);
        return result.toOwnedSlice(allocator);
    }

    const sep = separator.?;

    // If string is empty
    if (str.len == 0) {
        if (sep.len == 0) {
            // "".split("") -> []
            return result.toOwnedSlice(allocator);
        } else {
            // "".split("x") -> [""]
            const empty = try allocator.alloc(u8, 0);
            try appendAllocated(&result, allocator, empty);
            return result.toOwnedSlice(allocator);
        }
    }

    // If separator is empty, split into individual UTF-16 code units
    if (sep.len == 0) {
        var i: usize = 0;
        while (i < str.len) {
            if (limit) |lim| {
                if (result.items.len >= lim) break;
            }

            const cp_len = std.unicode.utf8ByteSequenceLength(str[i]) catch {
                // Invalid lead byte: matches lengthUtf16's fallback of
                // treating it as its own single-byte unit and continuing,
                // instead of dropping the rest of the string.
                const char = try allocator.dupe(u8, str[i .. i + 1]);
                try appendAllocated(&result, allocator, char);
                i += 1;
                continue;
            };

            if (i + cp_len > str.len) {
                // Incomplete sequence at the end: lengthUtf16 counts the
                // whole trailing run as one unit, so emit it as a single
                // final part instead of silently dropping it.
                const char = try allocator.dupe(u8, str[i..str.len]);
                try appendAllocated(&result, allocator, char);
                break;
            }

            if (cp_len == 1) {
                const char = try allocator.dupe(u8, str[i .. i + 1]);
                try appendAllocated(&result, allocator, char);
                i += 1;
                continue;
            }

            if (cp_len == 4) {
                // A 4-byte UTF-8 sequence always decodes to an astral
                // codepoint -- split(""), unlike everything else in
                // this file, works per UTF-16 code UNIT, so an astral
                // character is TWO parts here, not one (confirmed
                // against Node: `"😀".split("")` is `["\ud83d",
                // "\ude00"]`, length 2). A malformed continuation byte
                // emits a single byte, matching lengthUtf16/units.Cursor.
                if (std.unicode.utf8Decode(str[i .. i + 4])) |codepoint| {
                    const adjusted = codepoint - 0x10000;
                    const high: u16 = 0xD800 + @as(u16, @intCast((adjusted >> 10) & 0x3FF));
                    const low: u16 = 0xDC00 + @as(u16, @intCast(adjusted & 0x3FF));
                    var buf: [3]u8 = undefined;
                    utf16.encodeSurrogateWtf8(&buf, high);
                    try appendAllocated(&result, allocator, try allocator.dupe(u8, &buf));
                    if (limit == null or result.items.len < limit.?) {
                        utf16.encodeSurrogateWtf8(&buf, low);
                        try appendAllocated(&result, allocator, try allocator.dupe(u8, &buf));
                    }
                    i += 4;
                    continue;
                } else |_| {
                    const char = try allocator.dupe(u8, str[i .. i + 1]);
                    try appendAllocated(&result, allocator, char);
                    i += 1;
                    continue;
                }
            }

            // 2- or 3-byte sequence: validate UTF-8 (or 3-byte WTF-8 lone surrogate);
            // malformed continuation bytes emit 1 byte to match lengthUtf16/units.Cursor.
            const valid_seq = if (std.unicode.utf8Decode(str[i .. i + cp_len])) |_|
                true
            else |_|
                (cp_len == 3 and utf16.decodeSurrogateWtf8(str[i .. i + 3]) != null);
            const emit_len: usize = if (valid_seq) cp_len else 1;
            const char = try allocator.dupe(u8, str[i .. i + emit_len]);
            try appendAllocated(&result, allocator, char);

            i += emit_len;
        }
        return result.toOwnedSlice(allocator);
    }

    const both_valid_utf8 = (units.isAscii(str) or std.unicode.utf8ValidateSlice(str)) and
        (units.isAscii(sep) or std.unicode.utf8ValidateSlice(sep));
    if (!both_valid_utf8) {
        const sep_len = utf16.lengthUtf16(sep);
        var cursor: units.Cursor = .{ .data = str };
        var part: units.Builder = .{ .allocator = allocator };
        defer part.deinit();
        while (cursor.offset < str.len or cursor.pending != null) {
            if (units.matches(cursor, sep)) {
                try appendAllocated(&result, allocator, try part.finish());
                if (limit) |lim| if (result.items.len >= lim) return result.toOwnedSlice(allocator);
                cursor.skip(sep_len);
            } else try part.appendUnit(cursor.next().?);
        }
        try appendAllocated(&result, allocator, try part.finish());
        return result.toOwnedSlice(allocator);
    }

    // Regular split with separator over valid UTF-8 using indexOfPos
    var search_pos: usize = 0;
    while (true) {
        if (limit) |lim| {
            if (result.items.len >= lim) break;
        }
        if (std.mem.indexOfPos(u8, str, search_pos, sep)) |found| {
            const substring = try allocator.dupe(u8, str[search_pos..found]);
            try appendAllocated(&result, allocator, substring);
            search_pos = found + sep.len;
        } else {
            const substring = try allocator.dupe(u8, str[search_pos..]);
            try appendAllocated(&result, allocator, substring);
            break;
        }
    }

    return result.toOwnedSlice(allocator);
}

/// Helper function to free the result of split()
pub fn freeSplitResult(allocator: Allocator, result: [][]u8) void {
    for (result) |item| {
        allocator.free(item);
    }
    allocator.free(result);
}

// ============================================================================
// Tests
// ============================================================================

test "split - basic functionality" {
    const allocator = std.testing.allocator;

    // "a,b,c".split(",") -> ["a", "b", "c"]
    const result1 = try split(allocator, "a,b,c", ",", null);
    defer freeSplitResult(allocator, result1);
    try std.testing.expectEqual(@as(usize, 3), result1.len);
    try std.testing.expectEqualStrings("a", result1[0]);
    try std.testing.expectEqualStrings("b", result1[1]);
    try std.testing.expectEqualStrings("c", result1[2]);

    // "hello world".split(" ") -> ["hello", "world"]
    const result2 = try split(allocator, "hello world", " ", null);
    defer freeSplitResult(allocator, result2);
    try std.testing.expectEqual(@as(usize, 2), result2.len);
    try std.testing.expectEqualStrings("hello", result2[0]);
    try std.testing.expectEqualStrings("world", result2[1]);
}

test "split - empty separator" {
    const allocator = std.testing.allocator;

    // "hello".split("") -> ["h", "e", "l", "l", "o"]
    const result = try split(allocator, "hello", "", null);
    defer freeSplitResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 5), result.len);
    try std.testing.expectEqualStrings("h", result[0]);
    try std.testing.expectEqualStrings("e", result[1]);
    try std.testing.expectEqualStrings("l", result[2]);
    try std.testing.expectEqualStrings("l", result[3]);
    try std.testing.expectEqualStrings("o", result[4]);
}

test "split - null separator" {
    const allocator = std.testing.allocator;

    // "hello".split(undefined) -> ["hello"]
    const result = try split(allocator, "hello", null, null);
    defer freeSplitResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqualStrings("hello", result[0]);
}

test "split - with limit" {
    const allocator = std.testing.allocator;

    // "a,b,c,d".split(",", 2) -> ["a", "b"]
    const result1 = try split(allocator, "a,b,c,d", ",", 2);
    defer freeSplitResult(allocator, result1);
    try std.testing.expectEqual(@as(usize, 2), result1.len);
    try std.testing.expectEqualStrings("a", result1[0]);
    try std.testing.expectEqualStrings("b", result1[1]);

    // "hello".split("", 3) -> ["h", "e", "l"]
    const result2 = try split(allocator, "hello", "", 3);
    defer freeSplitResult(allocator, result2);
    try std.testing.expectEqual(@as(usize, 3), result2.len);
    try std.testing.expectEqualStrings("h", result2[0]);
    try std.testing.expectEqualStrings("e", result2[1]);
    try std.testing.expectEqualStrings("l", result2[2]);
}

test "split - limit zero" {
    const allocator = std.testing.allocator;

    // "a,b,c".split(",", 0) -> []
    const result = try split(allocator, "a,b,c", ",", 0);
    defer freeSplitResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 0), result.len);
}

test "split - separator not found" {
    const allocator = std.testing.allocator;

    // "hello".split(",") -> ["hello"]
    const result = try split(allocator, "hello", ",", null);
    defer freeSplitResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqualStrings("hello", result[0]);
}

test "split - empty string" {
    const allocator = std.testing.allocator;

    // "".split(",") -> [""]
    const result1 = try split(allocator, "", ",", null);
    defer freeSplitResult(allocator, result1);
    try std.testing.expectEqual(@as(usize, 1), result1.len);
    try std.testing.expectEqualStrings("", result1[0]);

    // "".split("") -> []
    const result2 = try split(allocator, "", "", null);
    defer freeSplitResult(allocator, result2);
    try std.testing.expectEqual(@as(usize, 0), result2.len);
}

test "split - separator at start" {
    const allocator = std.testing.allocator;

    // ",a,b".split(",") -> ["", "a", "b"]
    const result = try split(allocator, ",a,b", ",", null);
    defer freeSplitResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 3), result.len);
    try std.testing.expectEqualStrings("", result[0]);
    try std.testing.expectEqualStrings("a", result[1]);
    try std.testing.expectEqualStrings("b", result[2]);
}

test "split - separator at end" {
    const allocator = std.testing.allocator;

    // "a,b,".split(",") -> ["a", "b", ""]
    const result = try split(allocator, "a,b,", ",", null);
    defer freeSplitResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 3), result.len);
    try std.testing.expectEqualStrings("a", result[0]);
    try std.testing.expectEqualStrings("b", result[1]);
    try std.testing.expectEqualStrings("", result[2]);
}

test "split - consecutive separators" {
    const allocator = std.testing.allocator;

    // "a,,b".split(",") -> ["a", "", "b"]
    const result = try split(allocator, "a,,b", ",", null);
    defer freeSplitResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 3), result.len);
    try std.testing.expectEqualStrings("a", result[0]);
    try std.testing.expectEqualStrings("", result[1]);
    try std.testing.expectEqualStrings("b", result[2]);
}

test "split - multi-character separator" {
    const allocator = std.testing.allocator;

    // "a::b::c".split("::") -> ["a", "b", "c"]
    const result = try split(allocator, "a::b::c", "::", null);
    defer freeSplitResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 3), result.len);
    try std.testing.expectEqualStrings("a", result[0]);
    try std.testing.expectEqualStrings("b", result[1]);
    try std.testing.expectEqualStrings("c", result[2]);
}

test "split - Unicode characters" {
    const allocator = std.testing.allocator;

    // "café,thé".split(",") -> ["café", "thé"]
    const result = try split(allocator, "café,thé", ",", null);
    defer freeSplitResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 2), result.len);
    try std.testing.expectEqualStrings("café", result[0]);
    try std.testing.expectEqualStrings("thé", result[1]);
}

test "split - Emoji with empty separator" {
    const allocator = std.testing.allocator;

    // split("") works per UTF-16 code unit, not per Unicode codepoint
    // -- "a😀b".split("") is ["a", "\ud83d", "\ude00", "b"] (4 parts,
    // the emoji's own two surrogate halves separately), confirmed
    // against real Node (z-string-surrogate-charat.md).
    const result = try split(allocator, "a😀b", "", null);
    defer freeSplitResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 4), result.len);
    try std.testing.expectEqualStrings("a", result[0]);
    try std.testing.expectEqualStrings("\xED\xA0\xBD", result[1]);
    try std.testing.expectEqualStrings("\xED\xB8\x80", result[2]);
    try std.testing.expectEqualStrings("b", result[3]);
}

test "split - empty separator with an invalid lead byte mid-string doesn't drop the rest" {
    const allocator = std.testing.allocator;

    // Previously, an invalid lead byte (0xFF is never valid in UTF-8)
    // anywhere in the string caused the whole loop to `break`, silently
    // dropping everything after it. It should instead become its own
    // single-byte part and splitting should continue, matching
    // lengthUtf16's per-byte fallback for invalid lead bytes.
    const str = "ab\xFFcd";
    const result = try split(allocator, str, "", null);
    defer freeSplitResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 5), result.len);
    try std.testing.expectEqualStrings("a", result[0]);
    try std.testing.expectEqualStrings("b", result[1]);
    try std.testing.expectEqualStrings("\xFF", result[2]);
    try std.testing.expectEqualStrings("c", result[3]);
    try std.testing.expectEqualStrings("d", result[4]);
}

test "split - empty separator with a truncated trailing sequence emits it as one part" {
    const allocator = std.testing.allocator;

    // 'a' followed by a 2-byte lead (0xC3) with no continuation byte.
    // lengthUtf16 counts the incomplete tail as its own single unit, so
    // split("") should emit it as one final part instead of dropping it.
    const str = "a\xC3";
    const result = try split(allocator, str, "", null);
    defer freeSplitResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 2), result.len);
    try std.testing.expectEqualStrings("a", result[0]);
    try std.testing.expectEqualStrings("\xC3", result[1]);
}

fn appendAllocated(result: *std.ArrayList([]u8), allocator: Allocator, data: []u8) !void {
    errdefer allocator.free(data);
    try result.append(allocator, data);
}
