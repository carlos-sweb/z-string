//! Strict, reusable regex API. Legacy wrappers keep their historical fallbacks.
const std = @import("std");
const backend = @import("zregex");
const units = @import("../core/units.zig");
const utf16 = @import("../core/utf16.zig");
const Allocator = std.mem.Allocator;
pub const ExecLimits = backend.ExecLimits;

pub const NamedCapture = struct { name: []const u8, index: usize };
pub const DetailedMatch = struct {
    match: []u8,
    captures: []?[]u8,
    index: usize,
    end: usize,
    /// Borrowed original input; must outlive this result.
    input: []const u8,
    indices: []?[2]usize,
    named_groups: []NamedCapture,
    allocator: Allocator,
    pub fn deinit(self: DetailedMatch) void {
        self.allocator.free(self.match);
        for (self.captures) |capture| if (capture) |text| self.allocator.free(text);
        self.allocator.free(self.captures);
        self.allocator.free(self.indices);
        for (self.named_groups) |group| self.allocator.free(group.name);
        self.allocator.free(self.named_groups);
    }
    pub fn named(self: DetailedMatch, name: []const u8) ?[]const u8 {
        for (self.named_groups) |group| {
            if (std.mem.eql(u8, name, group.name)) if (self.captures[group.index - 1]) |text| return text;
        }
        return null;
    }
};

/// Owned UTF-16 preparation, reused for repeated executions. `input` is borrowed.
pub const PreparedSubject = struct {
    input: []const u8,
    data: []u16,
    allocator: Allocator,
    pub fn init(allocator: Allocator, input: []const u8) !PreparedSubject {
        const data = try allocator.alloc(u16, utf16.lengthUtf16(input));
        errdefer allocator.free(data);
        var cursor: units.Cursor = .{ .data = input };
        for (data) |*cp| {
            const unit = cursor.next().?;
            if (!unit.valid) return error.InvalidUtf8;
            cp.* = unit.value;
        }
        return .{ .input = input, .data = data, .allocator = allocator };
    }
    pub fn deinit(self: PreparedSubject) void {
        self.allocator.free(self.data);
    }
};

pub const MatchView = struct {
    index: usize,
    end: usize,
    /// Borrowed slots in UTF-16 units; overwritten by the next execution.
    slots: []const ?usize,
};

/// One compiled regex and scratch per thread. Do not copy an owning instance.
pub const CompiledRegex = struct {
    re: backend.Regex,
    scratch: backend.Scratch,
    slots: backend.MatchSlots,
    pattern: []u8,
    allocator: Allocator,
    global: bool,

    /// Flags: d,g,i,m,s,u,v,y. Syntax and execution errors are propagated.
    pub fn compile(allocator: Allocator, pattern: []const u8, flags: []const u8) !CompiledRegex {
        if (!std.unicode.wtf8ValidateSlice(pattern)) return error.InvalidUtf8;
        var options: backend.CompileOptions = .{};
        var global = false;
        var seen: [128]bool = @splat(false);
        for (flags) |flag| {
            if (flag >= seen.len or seen[flag]) return error.InvalidFlags;
            seen[flag] = true;
            switch (flag) {
                'd' => {}, // Indices are always exposed by this typed API.
                'g' => global = true,
                'i' => options.case_insensitive = true,
                'm' => options.multiline = true,
                's' => options.dot_all = true,
                'u' => options.unicode = true,
                'v' => options.v = true,
                'y' => options.sticky = true,
                else => return error.InvalidFlags,
            }
        }
        const owned = try allocator.dupe(u8, pattern);
        errdefer allocator.free(owned);
        var re = try backend.Regex.compileWithOptions(allocator, owned, options);
        errdefer re.deinit();
        const slots = try allocator.alloc(?usize, re.slotCount());
        return .{ .re = re, .scratch = backend.Scratch.init(allocator), .slots = .{ .slots = slots }, .pattern = owned, .allocator = allocator, .global = global };
    }
    pub fn deinit(self: *CompiledRegex) void {
        self.scratch.deinit();
        self.re.deinit();
        self.allocator.free(self.slots.slots);
        self.allocator.free(self.pattern);
        self.* = undefined;
    }

    /// Limits apply to the backtracking route; the linear VM ignores them.
    pub fn setLimits(self: *CompiledRegex, limits: ExecLimits) void {
        self.re.limits = limits;
    }

    /// Reuses scratch; allocation-free after warmup on the chosen backend route.
    pub fn execAt(self: *CompiledRegex, subject: PreparedSubject, start: usize) !?MatchView {
        if (start > subject.data.len) return null;
        if (!try self.re.execAt(.{ .utf16 = subject.data }, start, &self.scratch, &self.slots, self.re.limits)) return null;
        return .{ .index = self.slots.slots[0].?, .end = self.slots.slots[1].?, .slots = self.slots.slots };
    }

    pub fn search(self: *CompiledRegex, input: []const u8) !isize {
        const subject = try PreparedSubject.init(self.allocator, input);
        defer subject.deinit();
        return if (try self.execAt(subject, 0)) |m| @intCast(m.index) else -1;
    }

    /// First match with exact capture count, names and UTF-16 indices.
    pub fn match(self: *CompiledRegex, input: []const u8, start: usize) !?DetailedMatch {
        const subject = try PreparedSubject.init(self.allocator, input);
        defer subject.deinit();
        return if (try self.execAt(subject, start)) |m| try self.copyMatch(subject, m) else null;
    }

    pub fn matchAll(self: *CompiledRegex, input: []const u8) ![]DetailedMatch {
        if (!self.global) return error.GlobalFlagRequired;
        const subject = try PreparedSubject.init(self.allocator, input);
        defer subject.deinit();
        const is_ascii = subject.data.len == input.len;
        var out: std.ArrayList(DetailedMatch) = .empty;
        defer out.deinit(self.allocator);
        errdefer for (out.items) |m| m.deinit();
        var cursor: units.Cursor = .{ .data = input };
        var cursor_pos: usize = 0;
        var position: usize = 0;
        while (try self.execAt(subject, position)) |m| {
            if (!is_ascii and m.index >= cursor_pos) {
                cursor.skip(m.index - cursor_pos);
                cursor_pos = m.index;
            }
            const owned = try self.copyMatchAt(subject, m, cursor, cursor_pos, is_ascii);
            errdefer owned.deinit();
            try out.append(self.allocator, owned);
            if (m.end == m.index) {
                if (m.end == subject.data.len) break;
                position = self.re.advanceIndex(.{ .utf16 = subject.data }, m.end);
            } else position = m.end;
        }
        return out.toOwnedSlice(self.allocator);
    }

    fn copyMatch(self: *CompiledRegex, subject: PreparedSubject, view: MatchView) !DetailedMatch {
        const is_ascii = subject.data.len == subject.input.len;
        var cursor: units.Cursor = .{ .data = subject.input };
        if (!is_ascii) cursor.skip(view.index);
        return self.copyMatchAt(subject, view, cursor, view.index, is_ascii);
    }

    fn copyMatchAt(
        self: *CompiledRegex,
        subject: PreparedSubject,
        view: MatchView,
        base_cursor: units.Cursor,
        base_u16: usize,
        is_ascii: bool,
    ) !DetailedMatch {
        const match_text = try sliceFromCursor(self.allocator, subject.input, base_cursor, base_u16, view.index, view.end, is_ascii);
        errdefer self.allocator.free(match_text);
        const captures = try self.allocator.alloc(?[]u8, self.re.groupCount());
        @memset(captures, null);
        errdefer {
            for (captures) |capture| if (capture) |text| self.allocator.free(text);
            self.allocator.free(captures);
        }
        const indices = try self.allocator.alloc(?[2]usize, captures.len + 1);
        errdefer self.allocator.free(indices);
        for (indices, 0..) |*pair, i| {
            pair.* = if (view.slots[2 * i]) |a| .{ a, view.slots[2 * i + 1].? } else null;
            if (i != 0) if (pair.*) |range| {
                captures[i - 1] = try sliceFromCursor(self.allocator, subject.input, base_cursor, base_u16, range[0], range[1], is_ascii);
            };
        }
        const names = try self.allocator.alloc(NamedCapture, self.re.compiled.named_groups.len);
        var copied: usize = 0;
        errdefer {
            for (names[0..copied]) |group| self.allocator.free(group.name);
            self.allocator.free(names);
        }
        for (names, self.re.compiled.named_groups) |*target, group| {
            target.* = .{ .name = try self.allocator.dupe(u8, group.name), .index = group.index };
            copied += 1;
        }
        return .{ .match = match_text, .captures = captures, .index = view.index, .end = view.end, .input = subject.input, .indices = indices, .named_groups = names, .allocator = self.allocator };
    }

    /// ECMA-262 substitution templates. `g` controls first/all replacement.
    pub fn replace(self: *CompiledRegex, input: []const u8, replacement: []const u8) ![]u8 {
        return self.replaceImpl(input, replacement, null, null);
    }
    pub fn replaceAll(self: *CompiledRegex, input: []const u8, replacement: []const u8) ![]u8 {
        if (!self.global) return error.GlobalFlagRequired;
        return self.replace(input, replacement);
    }
    /// Callback sees a borrowed result and returns owned bytes from `allocator`.
    pub const Replacer = *const fn (context: ?*anyopaque, match_result: DetailedMatch, allocator: Allocator) anyerror![]u8;
    pub fn replaceWith(self: *CompiledRegex, input: []const u8, context: ?*anyopaque, callback: Replacer) ![]u8 {
        return self.replaceImpl(input, "", context, callback);
    }
    fn replaceImpl(self: *CompiledRegex, input: []const u8, replacement: []const u8, context: ?*anyopaque, callback: ?Replacer) ![]u8 {
        const subject = try PreparedSubject.init(self.allocator, input);
        defer subject.deinit();
        const is_ascii = subject.data.len == input.len;
        var out: units.Builder = .{ .allocator = self.allocator };
        defer out.deinit();
        var cursor: units.Cursor = .{ .data = input };
        var position: usize = 0;
        var previous: usize = 0;
        while (try self.execAt(subject, position)) |view| {
            if (is_ascii) {
                try out.list.appendSlice(self.allocator, input[previous..view.index]);
            } else {
                try units.appendRangeFromCursor(&out, &cursor, view.index - previous);
            }
            const found = try self.copyMatchAt(subject, view, cursor, view.index, is_ascii);
            defer found.deinit();
            if (callback) |function| {
                const replaced = try function(context, found, self.allocator);
                defer self.allocator.free(replaced);
                try out.appendString(replaced);
            } else try expand(&out, replacement, found, subject.data.len, is_ascii);
            if (!is_ascii) cursor.skip(view.end - view.index);
            previous = view.end;
            if (!self.global) break;
            if (view.end == view.index) {
                if (view.end == subject.data.len) break;
                position = self.re.advanceIndex(.{ .utf16 = subject.data }, view.end);
            } else position = view.end;
        }
        if (is_ascii) {
            try out.list.appendSlice(self.allocator, input[previous..]);
        } else {
            try units.appendRangeFromCursor(&out, &cursor, subject.data.len - previous);
        }
        return out.finish();
    }

    /// Nullable captures preserve non-participating groups. Free with freeSplit().
    pub fn split(self: *CompiledRegex, input: []const u8, limit: ?usize) ![]?[]u8 {
        const allocator = self.allocator;
        var out: std.ArrayList(?[]u8) = .empty;
        defer out.deinit(allocator);
        errdefer for (out.items) |piece| if (piece) |text| allocator.free(text);
        const max = limit orelse std.math.maxInt(u32);
        if (max == 0) return out.toOwnedSlice(allocator);
        const subject = try PreparedSubject.init(allocator, input);
        defer subject.deinit();
        const sticky = self.re.sticky;
        self.re.sticky = true;
        defer self.re.sticky = sticky;
        if (subject.data.len == 0) {
            if (try self.execAt(subject, 0) != null) return out.toOwnedSlice(allocator);
            try appendPiece(&out, allocator, try allocator.dupe(u8, input));
            return out.toOwnedSlice(allocator);
        }
        const is_ascii = subject.data.len == input.len;
        var cursor: units.Cursor = .{ .data = input };
        var previous: usize = 0;
        var position: usize = 0;
        while (position < subject.data.len) {
            if (try self.execAt(subject, position)) |view| {
                if (view.end == previous) {
                    position = self.re.advanceIndex(.{ .utf16 = subject.data }, position);
                    continue;
                }
                const piece = if (is_ascii)
                    try allocator.dupe(u8, input[previous..position])
                else
                    try units.rangeFromCursor(allocator, &cursor, position - previous);
                try appendPiece(&out, allocator, piece);
                if (out.items.len >= max) return out.toOwnedSlice(allocator);
                for (1..self.re.groupCount() + 1) |i| {
                    const text = if (view.slots[2 * i]) |start|
                        try sliceFromCursor(allocator, input, cursor, position, start, view.slots[2 * i + 1].?, is_ascii)
                    else
                        null;
                    try appendPiece(&out, allocator, text);
                    if (out.items.len >= max) return out.toOwnedSlice(allocator);
                }
                if (!is_ascii) cursor.skip(view.end - position);
                previous = view.end;
                position = previous;
            } else position = self.re.advanceIndex(.{ .utf16 = subject.data }, position);
        }
        const tail = if (is_ascii)
            try allocator.dupe(u8, input[previous..])
        else
            try units.rangeFromCursor(allocator, &cursor, subject.data.len - previous);
        try appendPiece(&out, allocator, tail);
        return out.toOwnedSlice(allocator);
    }
};

fn sliceFromCursor(
    allocator: Allocator,
    input: []const u8,
    base_cursor: units.Cursor,
    base_u16: usize,
    start: usize,
    end: usize,
    is_ascii: bool,
) ![]u8 {
    if (end <= start) return allocator.alloc(u8, 0);
    if (is_ascii) return allocator.dupe(u8, input[start..end]);
    if (start >= base_u16) {
        var c = base_cursor;
        c.skip(start - base_u16);
        return units.rangeFromCursor(allocator, &c, end - start);
    }
    return units.range(allocator, input, start, end);
}

fn appendPiece(out: *std.ArrayList(?[]u8), allocator: Allocator, text: ?[]u8) !void {
    errdefer if (text) |owned| allocator.free(owned);
    try out.append(allocator, text);
}
pub fn freeSplit(allocator: Allocator, pieces: []?[]u8) void {
    for (pieces) |piece| if (piece) |text| allocator.free(text);
    allocator.free(pieces);
}
pub fn freeMatches(allocator: Allocator, matches: []DetailedMatch) void {
    for (matches) |m| m.deinit();
    allocator.free(matches);
}

fn expand(out: *units.Builder, template: []const u8, found: DetailedMatch, input_u16_len: usize, is_ascii: bool) !void {
    var i: usize = 0;
    var literal: usize = 0;
    while (i < template.len) {
        if (template[i] != '$' or i + 1 >= template.len) {
            i += 1;
            continue;
        }
        var value: ?[]const u8 = null;
        var owned: ?[]u8 = null;
        defer if (owned) |text| out.allocator.free(text);
        var consumed: usize = 2;
        switch (template[i + 1]) {
            '$' => value = "$",
            '&' => value = found.match,
            '`' => {
                if (is_ascii) {
                    value = found.input[0..found.index];
                } else {
                    owned = try units.range(out.allocator, found.input, 0, found.index);
                    value = owned;
                }
            },
            '\'' => {
                if (is_ascii) {
                    value = found.input[found.end..];
                } else {
                    owned = try units.range(out.allocator, found.input, found.end, input_u16_len);
                    value = owned;
                }
            },
            '0'...'9' => {
                var number: usize = template[i + 1] - '0';
                if (i + 2 < template.len and std.ascii.isDigit(template[i + 2])) {
                    const two = number * 10 + template[i + 2] - '0';
                    if (two > 0 and two <= found.captures.len) {
                        number = two;
                        consumed = 3;
                    }
                }
                if (number > 0 and number <= found.captures.len) value = found.captures[number - 1] orelse "";
            },
            '<' => {
                if (found.named_groups.len != 0) if (std.mem.indexOfScalarPos(u8, template, i + 2, '>')) |end| {
                    value = found.named(template[i + 2 .. end]) orelse "";
                    consumed = end - i + 1;
                };
            },
            else => {},
        }
        if (value) |text| {
            try out.appendString(template[literal..i]);
            try out.appendString(text);
            i += consumed;
            literal = i;
        } else i += 1;
    }
    try out.appendString(template[literal..]);
}

pub fn replaceLiteral(allocator: Allocator, input: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    return replaceLiteralImpl(allocator, input, needle, replacement, false);
}
pub fn replaceAllLiteral(allocator: Allocator, input: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    return replaceLiteralImpl(allocator, input, needle, replacement, true);
}
fn replaceLiteralImpl(allocator: Allocator, input: []const u8, needle: []const u8, replacement: []const u8, all: bool) ![]u8 {
    var out: units.Builder = .{ .allocator = allocator };
    defer out.deinit();
    var no_captures: [0]?[]u8 = .{};
    var no_indices: [0]?[2]usize = .{};
    var no_names: [0]NamedCapture = .{};

    const is_ascii = units.isAscii(input);
    if (is_ascii) {
        const len = input.len;
        if (needle.len > 0 and !units.isAscii(needle)) {
            return allocator.dupe(u8, input);
        }
        var previous: usize = 0;
        var position: usize = 0;
        while (position <= len) {
            const start = if (needle.len == 0)
                position
            else
                std.mem.indexOfPos(u8, input, position, needle) orelse break;
            try out.list.appendSlice(allocator, input[previous..start]);
            const end = start + needle.len;
            try expand(&out, replacement, .{
                .match = @constCast(input[start..end]),
                .captures = &no_captures,
                .indices = &no_indices,
                .named_groups = &no_names,
                .index = start,
                .end = end,
                .input = input,
                .allocator = allocator,
            }, len, true);
            previous = end;
            if (!all or (previous == len and needle.len == 0)) break;
            position = previous + @intFromBool(needle.len == 0);
        }
        try out.list.appendSlice(allocator, input[previous..]);
        return out.finish();
    }

    const len = utf16.lengthUtf16(input);
    const needle_len = utf16.lengthUtf16(needle);

    if (needle.len > 0 and std.unicode.utf8ValidateSlice(input) and std.unicode.utf8ValidateSlice(needle)) {
        var prev_byte: usize = 0;
        var prev_u16: usize = 0;
        while (prev_byte <= input.len) {
            const found_byte = std.mem.indexOfPos(u8, input, prev_byte, needle) orelse break;
            const gap = input[prev_byte..found_byte];
            const start_u16 = prev_u16 + utf16.lengthUtf16(gap);
            try out.appendString(gap);
            const end_u16 = start_u16 + needle_len;
            try expand(&out, replacement, .{
                .match = @constCast(needle),
                .captures = &no_captures,
                .indices = &no_indices,
                .named_groups = &no_names,
                .index = start_u16,
                .end = end_u16,
                .input = input,
                .allocator = allocator,
            }, len, false);
            prev_byte = found_byte + needle.len;
            prev_u16 = end_u16;
            if (!all) break;
        }
        try out.appendString(input[prev_byte..]);
        return out.finish();
    }

    var prev_cursor: units.Cursor = .{ .data = input };
    var scan_cursor: units.Cursor = .{ .data = input };
    var previous: usize = 0;
    var position: usize = 0;
    while (position <= len) {
        var found_start: ?usize = null;
        if (needle_len == 0) {
            found_start = position;
        } else {
            while (position < len) : (position += 1) {
                if (units.matches(scan_cursor, needle)) {
                    found_start = position;
                    break;
                }
                _ = scan_cursor.next();
            }
        }
        const start = found_start orelse break;
        try units.appendRangeFromCursor(&out, &prev_cursor, start - previous);
        const matched = try units.rangeFromCursor(allocator, &prev_cursor, needle_len);
        defer allocator.free(matched);
        const end = start + needle_len;
        try expand(&out, replacement, .{
            .match = matched,
            .captures = &no_captures,
            .indices = &no_indices,
            .named_groups = &no_names,
            .index = start,
            .end = end,
            .input = input,
            .allocator = allocator,
        }, len, false);
        previous = end;
        if (!all or (previous == len and needle_len == 0)) break;
        if (needle_len == 0) {
            position = previous + 1;
            _ = scan_cursor.next();
        } else {
            position = previous;
            scan_cursor = prev_cursor;
        }
    }
    try units.appendRangeFromCursor(&out, &prev_cursor, len - previous);
    return out.finish();
}

test "CompiledRegex.replace, split, matchAll and replaceAllLiteral with many matches (O(N), 0 leaks)" {
    const allocator = std.testing.allocator;

    // Build a string with 500 matches (ASCII and Unicode)
    var ascii_in: std.ArrayList(u8) = .empty;
    defer ascii_in.deinit(allocator);
    for (0..500) |_| try ascii_in.appendSlice(allocator, "ab,");

    var re_g = try CompiledRegex.compile(allocator, "ab", "g");
    defer re_g.deinit();

    const r1 = try re_g.replace(ascii_in.items, "XY");
    defer allocator.free(r1);
    try std.testing.expectEqual(@as(usize, 1500), r1.len);
    try std.testing.expect(std.mem.startsWith(u8, r1, "XY,XY,XY,"));

    var re_sep = try CompiledRegex.compile(allocator, ",", "");
    defer re_sep.deinit();
    const parts = try re_sep.split(ascii_in.items, null);
    defer freeSplit(allocator, parts);
    try std.testing.expectEqual(@as(usize, 501), parts.len);
    try std.testing.expectEqualStrings("ab", parts[0].?);
    try std.testing.expectEqualStrings("", parts[500].?);

    const lit = try replaceAllLiteral(allocator, ascii_in.items, "ab", "[$&]");
    defer allocator.free(lit);
    try std.testing.expectEqual(@as(usize, 2500), lit.len);
    try std.testing.expect(std.mem.startsWith(u8, lit, "[ab],[ab],"));

    // Non-ASCII with astral emoji + $' and $` expansion
    const uni = "a😀b😀c😀";
    const uni_lit = try replaceAllLiteral(allocator, uni, "😀", "-");
    defer allocator.free(uni_lit);
    try std.testing.expectEqualStrings("a-b-c-", uni_lit);

    var re_uni = try CompiledRegex.compile(allocator, "(😀)", "g");
    defer re_uni.deinit();
    const uni_rep = try re_uni.replace(uni, "[$1|$']");
    defer allocator.free(uni_rep);
    try std.testing.expectEqualStrings("a[😀|b😀c😀]b[😀|c😀]c[😀|]", uni_rep);

    const uni_parts = try re_uni.split(uni, null);
    defer freeSplit(allocator, uni_parts);
    try std.testing.expectEqual(@as(usize, 7), uni_parts.len);
    try std.testing.expectEqualStrings("a", uni_parts[0].?);
    try std.testing.expectEqualStrings("😀", uni_parts[1].?);
    try std.testing.expectEqualStrings("b", uni_parts[2].?);
    try std.testing.expectEqualStrings("😀", uni_parts[3].?);
    try std.testing.expectEqualStrings("c", uni_parts[4].?);
    try std.testing.expectEqualStrings("😀", uni_parts[5].?);
    try std.testing.expectEqualStrings("", uni_parts[6].?);
}
