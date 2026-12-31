//! Splits SQL text into tokens, by PostgreSQL's rules.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Diagnostics = @import("diag.zig").Diagnostics;
const SqlError = @import("diag.zig").Error;
const SqlState = @import("diag.zig").SqlState;
const keywords = @import("keywords.zig");

/// Longer names are cut.
pub const max_name_len = 63;

pub const Kind = enum {
    eof,
    /// A name in double quotes, or a word that is no keyword.
    name,
    keyword,
    /// `$1`; the text is the number.
    parameter,
    /// Decimal digits, of any length. Hex, octal, and binary numbers are converted.
    integer,
    /// A number with a point or an exponent.
    decimal,
    string,
    /// The digits of `b'...'` and `x'...'`.
    bit_string,
    hex_string,
    operator,
    typecast,
    colon_equals,
    equals_greater,
    dot_dot,
    dot,
    comma,
    semicolon,
    colon,
    left_paren,
    right_paren,
    left_bracket,
    right_bracket,
};

pub const Token = struct {
    kind: Kind,
    /// Byte offsets in the source.
    start: u32,
    end: u32,
    /// What the token means: names in lower case unless quoted, strings without quotes and escapes.
    text: []const u8,

    pub fn isKeyword(token: Token, word: []const u8) bool {
        return token.kind == .keyword and std.mem.eql(u8, token.text, word);
    }

    pub fn isOperator(token: Token, text: []const u8) bool {
        return token.kind == .operator and std.mem.eql(u8, token.text, text);
    }
};

/// Error positions count characters from 1, not bytes.
pub fn characterPosition(source: []const u8, offset: usize) u32 {
    var position: u32 = 1;
    for (source[0..@min(offset, source.len)]) |c| {
        if (c & 0xc0 != 0x80) position += 1;
    }
    return position;
}

pub const Lexer = struct {
    /// Valid UTF-8.
    source: []const u8,
    /// Holds token texts that differ from the source.
    arena: Allocator,
    diag: *Diagnostics,
    pos: usize = 0,

    pub fn next(l: *Lexer) SqlError!Token {
        try l.skipSpace();
        const start = l.pos;
        const c = l.peek(0);
        switch (c) {
            0 => {
                if (l.pos < l.source.len) return l.fail(start, "syntax error at or near a zero byte", .{});
                return l.token(.eof, start, "");
            },
            '\'' => return l.finishString(start, .plain),
            '"' => {
                l.pos += 1;
                const name = try l.quoted('"', start, "unterminated quoted identifier");
                if (name.len == 0) return l.fail(start, "zero-length delimited identifier", .{});
                return l.token(.name, start, truncateName(name));
            },
            '$' => return l.dollar(),
            '0'...'9' => return l.number(),
            '.' => {
                if (isDigit(l.peek(1))) return l.number();
                if (l.peek(1) == '.') return l.fixed(.dot_dot, 2);
                return l.fixed(.dot, 1);
            },
            ':' => {
                if (l.peek(1) == ':') return l.fixed(.typecast, 2);
                if (l.peek(1) == '=') return l.fixed(.colon_equals, 2);
                return l.fixed(.colon, 1);
            },
            ',' => return l.fixed(.comma, 1),
            ';' => return l.fixed(.semicolon, 1),
            '(' => return l.fixed(.left_paren, 1),
            ')' => return l.fixed(.right_paren, 1),
            '[' => return l.fixed(.left_bracket, 1),
            ']' => return l.fixed(.right_bracket, 1),
            else => {},
        }
        if (isNameStart(c)) return l.word();
        if (isOperatorChar(c)) return l.operator();
        return l.fail(start, "syntax error at or near \"{s}\"", .{l.source[start..][0..1]});
    }

    fn peek(l: *const Lexer, ahead: usize) u8 {
        const at = l.pos + ahead;
        return if (at < l.source.len) l.source[at] else 0;
    }

    fn token(l: *const Lexer, kind: Kind, start: usize, text: []const u8) Token {
        return .{ .kind = kind, .start = @intCast(start), .end = @intCast(l.pos), .text = text };
    }

    fn fixed(l: *Lexer, kind: Kind, len: usize) Token {
        const start = l.pos;
        l.pos += len;
        return l.token(kind, start, l.source[start..l.pos]);
    }

    fn fail(l: *Lexer, at: usize, comptime fmt: []const u8, args: anytype) SqlError {
        return l.failState(.syntax_error, at, fmt, args);
    }

    fn failState(l: *Lexer, state: SqlState, at: usize, comptime fmt: []const u8, args: anytype) SqlError {
        return l.diag.failAt(state, characterPosition(l.source, at), fmt, args);
    }

    fn skipSpace(l: *Lexer) SqlError!void {
        while (true) {
            switch (l.peek(0)) {
                ' ', '\t', '\n', '\r', 11, 12 => l.pos += 1,
                '-' => {
                    if (l.peek(1) != '-') return;
                    l.pos = std.mem.indexOfAnyPos(u8, l.source, l.pos, "\r\n") orelse l.source.len;
                },
                '/' => {
                    if (l.peek(1) != '*') return;
                    try l.skipComment();
                },
                else => return,
            }
        }
    }

    fn skipComment(l: *Lexer) SqlError!void {
        const start = l.pos;
        var depth: usize = 0;
        while (l.pos < l.source.len) {
            if (l.peek(0) == '/' and l.peek(1) == '*') {
                depth += 1;
                l.pos += 2;
            } else if (l.peek(0) == '*' and l.peek(1) == '/') {
                depth -= 1;
                l.pos += 2;
                if (depth == 0) return;
            } else l.pos += 1;
        }
        return l.fail(start, "unterminated /* comment", .{});
    }

    fn word(l: *Lexer) SqlError!Token {
        const start = l.pos;
        if (l.peek(1) == '\'') switch (l.peek(0)) {
            'e', 'E' => return l.prefixedString(start, 1, .escaped),
            'n', 'N' => return l.prefixedString(start, 1, .plain),
            'b', 'B' => return l.bits(start, .bit_string, "01", "binary"),
            'x', 'X' => return l.bits(start, .hex_string, "0123456789abcdefABCDEF", "hexadecimal"),
            else => {},
        };
        if ((l.peek(0) | 0x20) == 'u' and l.peek(1) == '&') {
            if (l.peek(2) == '\'') return l.prefixedString(start, 2, .unicode);
            if (l.peek(2) == '"') {
                l.pos += 3;
                const raw = try l.quoted('"', start, "unterminated quoted identifier");
                const name = try l.decodeUnicode(raw, start, try l.unicodeEscape());
                if (name.len == 0) return l.fail(start, "zero-length delimited identifier", .{});
                return l.token(.name, start, truncateName(name));
            }
        }

        while (isNameChar(l.peek(0))) l.pos += 1;
        const raw = l.source[start..l.pos];
        const text = for (raw) |c| {
            if (std.ascii.isUpper(c)) break l.lower(raw) catch return l.diag.outOfMemory();
        } else raw;
        if (keywords.classOf(text) != null) return l.token(.keyword, start, text);
        return l.token(.name, start, truncateName(text));
    }

    fn lower(l: *Lexer, text: []const u8) Allocator.Error![]const u8 {
        return std.ascii.allocLowerString(l.arena, text);
    }

    /// Reads to the closing quote; two quotes in a row stand for one. The opening one is gone.
    fn quoted(l: *Lexer, quote: u8, start: usize, comptime unterminated: []const u8) SqlError![]const u8 {
        const from = l.pos;
        var doubled: usize = 0;
        while (true) : (l.pos += 1) {
            l.pos = std.mem.indexOfScalarPos(u8, l.source, l.pos, quote) orelse {
                l.pos = l.source.len;
                return l.fail(start, unterminated, .{});
            };
            if (l.peek(1) != quote) break;
            doubled += 1;
            l.pos += 1;
        }
        const raw = l.source[from..l.pos];
        l.pos += 1;
        if (doubled == 0) return raw;

        const text = l.arena.alloc(u8, raw.len - doubled) catch return l.diag.outOfMemory();
        var i: usize = 0;
        for (text) |*c| {
            c.* = raw[i];
            i += if (raw[i] == quote) 2 else 1;
        }
        return text;
    }

    const StringStyle = enum { plain, escaped, unicode };

    fn prefixedString(l: *Lexer, start: usize, prefix_len: usize, style: StringStyle) SqlError!Token {
        l.pos += prefix_len;
        return l.finishString(start, style);
    }

    /// Strings on separate lines are one string, so this reads as many as follow.
    fn finishString(l: *Lexer, start: usize, style: StringStyle) SqlError!Token {
        const unterminated = "unterminated quoted string";
        l.pos += 1;
        var text = if (style == .escaped) try l.escaped(start) else try l.quoted('\'', start, unterminated);
        while (try l.continues()) {
            l.pos += 1;
            const more = if (style == .escaped) try l.escaped(start) else try l.quoted('\'', start, unterminated);
            text = std.mem.concat(l.arena, u8, &.{ text, more }) catch return l.diag.outOfMemory();
        }
        if (style == .unicode) text = try l.decodeUnicode(text, start, try l.unicodeEscape());
        return l.token(.string, start, text);
    }

    /// Moves to the opening quote of the next part, if there is one after a line break.
    fn continues(l: *Lexer) SqlError!bool {
        const saved = l.pos;
        var line_break = false;
        while (true) switch (l.peek(0)) {
            '\n', '\r' => {
                line_break = true;
                l.pos += 1;
            },
            ' ', '\t', 11, 12 => l.pos += 1,
            '-' => {
                if (l.peek(1) != '-') break;
                l.pos = std.mem.indexOfAnyPos(u8, l.source, l.pos, "\r\n") orelse l.source.len;
            },
            else => break,
        };
        if (line_break and l.peek(0) == '\'') return true;
        l.pos = saved;
        return false;
    }

    /// The rest of an `E'...'` string.
    fn escaped(l: *Lexer, start: usize) SqlError![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        var high_surrogate: ?u16 = null;
        while (true) {
            const at = l.pos;
            if (at >= l.source.len) return l.fail(start, "unterminated quoted string", .{});
            const c = l.source[at];
            l.pos += 1;
            if (high_surrogate != null and !(c == '\\' and (l.peek(0) | 0x20) == 'u')) {
                return l.fail(at, "invalid Unicode surrogate pair", .{});
            }
            if (c == '\'') {
                if (l.peek(0) != '\'') break;
                l.pos += 1;
                text.append(l.arena, '\'') catch return l.diag.outOfMemory();
                continue;
            }
            if (c != '\\') {
                text.append(l.arena, c) catch return l.diag.outOfMemory();
                continue;
            }
            const escape = l.peek(0);
            l.pos += 1;
            const byte: u8 = switch (escape) {
                0 => return l.fail(start, "unterminated quoted string", .{}),
                'b' => 8,
                'f' => 12,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'v' => 11,
                '0'...'7' => octal: {
                    var value: u32 = escape - '0';
                    for (0..2) |_| {
                        if (l.peek(0) < '0' or l.peek(0) > '7') break;
                        value = value * 8 + l.peek(0) - '0';
                        l.pos += 1;
                    }
                    break :octal @truncate(value);
                },
                'x' => hex: {
                    var value: u8 = std.fmt.charToDigit(l.peek(0), 16) catch break :hex 'x';
                    l.pos += 1;
                    if (std.fmt.charToDigit(l.peek(0), 16)) |digit| {
                        value = value * 16 + digit;
                        l.pos += 1;
                    } else |_| {}
                    break :hex value;
                },
                'u', 'U' => {
                    const len: usize = if (escape == 'u') 4 else 8;
                    const value = l.hexNumber(l.source, l.pos, len) orelse
                        return l.failState(.invalid_escape_sequence, at, "invalid Unicode escape", .{});
                    l.pos += len;
                    try l.appendUnicode(&text, value, &high_surrogate, at);
                    continue;
                },
                else => escape,
            };
            text.append(l.arena, byte) catch return l.diag.outOfMemory();
        }
        if (std.mem.indexOfScalar(u8, text.items, 0) != null or !std.unicode.utf8ValidateSlice(text.items)) {
            return l.failState(.character_not_in_repertoire, start, "invalid byte sequence for encoding \"UTF8\"", .{});
        }
        return text.items;
    }

    fn hexNumber(_: *Lexer, text: []const u8, at: usize, len: usize) ?u32 {
        if (at + len > text.len) return null;
        for (text[at..][0..len]) |c| if (!std.ascii.isHex(c)) return null;
        return std.fmt.parseInt(u32, text[at..][0..len], 16) catch null;
    }

    fn appendUnicode(l: *Lexer, text: *std.ArrayList(u8), value: u32, high: *?u16, at: usize) SqlError!void {
        const is_low = value >= 0xdc00 and value <= 0xdfff;
        if (is_low != (high.* != null)) return l.fail(at, "invalid Unicode surrogate pair", .{});
        if (value >= 0xd800 and value <= 0xdbff) {
            high.* = @intCast(value);
            return;
        }
        const full = if (high.*) |h| 0x10000 + ((@as(u32, h) - 0xd800) << 10) + (value - 0xdc00) else value;
        high.* = null;
        if (full == 0 or full > 0x10ffff) return l.fail(at, "invalid Unicode escape value", .{});
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(@intCast(full), &buffer) catch
            return l.fail(at, "invalid Unicode escape value", .{});
        text.appendSlice(l.arena, buffer[0..len]) catch return l.diag.outOfMemory();
    }

    /// The character after `UESCAPE`, or a backslash if that does not follow.
    fn unicodeEscape(l: *Lexer) SqlError!u8 {
        const saved = l.pos;
        try l.skipSpace();
        const word_start = l.pos;
        while (isNameChar(l.peek(0))) l.pos += 1;
        if (!std.ascii.eqlIgnoreCase(l.source[word_start..l.pos], "uescape")) {
            l.pos = saved;
            return '\\';
        }
        try l.skipSpace();
        const at = l.pos;
        const c = l.peek(1);
        const invalid = std.ascii.isHex(c) or c == '+' or c == '\'' or c == '"' or std.ascii.isWhitespace(c) or c >= 0x80;
        if (l.peek(0) != '\'' or l.peek(2) != '\'' or invalid) return l.fail(at, "invalid Unicode escape character", .{});
        l.pos += 3;
        return c;
    }

    fn decodeUnicode(l: *Lexer, raw: []const u8, start: usize, escape: u8) SqlError![]const u8 {
        if (std.mem.indexOfScalar(u8, raw, escape) == null) return raw;
        var text: std.ArrayList(u8) = .empty;
        var high_surrogate: ?u16 = null;
        var i: usize = 0;
        while (i < raw.len) {
            const is_escape = raw[i] == escape;
            const is_double = is_escape and i + 1 < raw.len and raw[i + 1] == escape;
            if (!is_escape or is_double) {
                if (high_surrogate != null) return l.fail(start, "invalid Unicode surrogate pair", .{});
                text.append(l.arena, raw[i]) catch return l.diag.outOfMemory();
                i += if (is_double) 2 else 1;
                continue;
            }
            i += 1;
            const long = i < raw.len and raw[i] == '+';
            if (long) i += 1;
            const len: usize = if (long) 6 else 4;
            const value = l.hexNumber(raw, i, len) orelse return l.fail(start, "invalid Unicode escape", .{});
            i += len;
            try l.appendUnicode(&text, value, &high_surrogate, start);
        }
        if (high_surrogate != null) return l.fail(start, "invalid Unicode surrogate pair", .{});
        return text.items;
    }

    fn bits(l: *Lexer, start: usize, kind: Kind, comptime allowed: []const u8, comptime name: []const u8) SqlError!Token {
        l.pos += 2;
        const text = try l.quoted('\'', start, "unterminated bit string literal");
        if (std.mem.indexOfNone(u8, text, allowed)) |at| {
            return l.failState(.invalid_text_representation, start, "\"{s}\" is not a valid " ++ name ++ " digit", .{text[at..][0..1]});
        }
        return l.token(kind, start, text);
    }

    fn dollar(l: *Lexer) SqlError!Token {
        const start = l.pos;
        l.pos += 1;
        if (isDigit(l.peek(0))) {
            while (isDigit(l.peek(0))) l.pos += 1;
            if (isNameChar(l.peek(0))) return l.junk(start, "trailing junk after parameter");
            return l.token(.parameter, start, l.source[start + 1 .. l.pos]);
        }
        if (isNameStart(l.peek(0))) {
            while (isNameChar(l.peek(0)) and l.peek(0) != '$') l.pos += 1;
        }
        if (l.peek(0) != '$') return l.fail(start, "syntax error at or near \"$\"", .{});
        l.pos += 1;
        const delimiter = l.source[start..l.pos];
        const end = std.mem.indexOfPos(u8, l.source, l.pos, delimiter) orelse
            return l.fail(start, "unterminated dollar-quoted string", .{});
        const text = l.source[l.pos..end];
        l.pos = end + delimiter.len;
        return l.token(.string, start, text);
    }

    fn junk(l: *Lexer, start: usize, comptime message: []const u8) SqlError {
        while (isNameChar(l.peek(0))) l.pos += 1;
        return l.fail(start, message ++ " at or near \"{s}\"", .{l.source[start..l.pos]});
    }

    fn number(l: *Lexer) SqlError!Token {
        const start = l.pos;
        if (l.peek(0) == '0') {
            const base: u8 = switch (l.peek(1) | 0x20) {
                'x' => 16,
                'o' => 8,
                'b' => 2,
                else => 10,
            };
            if (base != 10) return l.basedNumber(start, base);
        }
        var kind: Kind = .integer;
        l.digits();
        if (l.peek(0) == '.' and l.peek(1) != '.') {
            kind = .decimal;
            l.pos += 1;
            if (isDigit(l.peek(0))) l.digits();
        }
        if ((l.peek(0) | 0x20) == 'e') {
            const sign: usize = if (l.peek(1) == '+' or l.peek(1) == '-') 1 else 0;
            if (!isDigit(l.peek(1 + sign))) return l.junk(start, "trailing junk after numeric literal");
            kind = .decimal;
            l.pos += 1 + sign;
            l.digits();
        }
        if (isNameChar(l.peek(0)) and l.peek(0) != '$') return l.junk(start, "trailing junk after numeric literal");
        return l.token(kind, start, try l.withoutUnderscores(l.source[start..l.pos]));
    }

    /// Digits with single underscores between them.
    fn digits(l: *Lexer) void {
        while (isDigit(l.peek(0)) or (l.peek(0) == '_' and isDigit(l.peek(1)))) l.pos += 1;
    }

    fn withoutUnderscores(l: *Lexer, raw: []const u8) SqlError![]const u8 {
        const count = std.mem.count(u8, raw, "_");
        if (count == 0) return raw;
        const text = l.arena.alloc(u8, raw.len - count) catch return l.diag.outOfMemory();
        _ = std.mem.replace(u8, raw, "_", "", text);
        return text;
    }

    fn basedNumber(l: *Lexer, start: usize, base: u8) SqlError!Token {
        l.pos += 2;
        const from = l.pos;
        while (isNameChar(l.peek(0)) and l.peek(0) != '$') l.pos += 1;
        const text = l.source[from..l.pos];
        const well_formed = text.len > 0 and text[text.len - 1] != '_' and std.mem.indexOf(u8, text, "__") == null;
        const digits_text = if (text.len > 0 and text[0] == '_') text[1..] else text;
        const value = (if (well_formed) std.fmt.parseInt(u128, digits_text, base) else error.InvalidCharacter) catch |err| {
            if (err == error.Overflow) return l.failState(.numeric_value_out_of_range, start, "number is too large", .{});
            const name = switch (base) {
                16 => "hexadecimal",
                8 => "octal",
                else => "binary",
            };
            return l.fail(start, "invalid {s} integer at or near \"{s}\"", .{ name, l.source[start..l.pos] });
        };
        const decimal = std.fmt.allocPrint(l.arena, "{d}", .{value}) catch return l.diag.outOfMemory();
        return l.token(.integer, start, decimal);
    }

    fn operator(l: *Lexer) SqlError!Token {
        const start = l.pos;
        var end = start;
        while (end < l.source.len and isOperatorChar(l.source[end])) : (end += 1) {
            const rest = l.source[end..];
            if (end > start and (std.mem.startsWith(u8, rest, "--") or std.mem.startsWith(u8, rest, "/*"))) break;
        }
        // So that `a=-1` works: an operator ends in + or - only if it has an unusual character.
        if (std.mem.indexOfAny(u8, l.source[start..end], "~!@#^&|`?%") == null) {
            while (end > start + 1 and (l.source[end - 1] == '+' or l.source[end - 1] == '-')) end -= 1;
        }
        l.pos = end;
        const text = l.source[start..end];
        if (text.len >= max_name_len + 1) return l.fail(start, "operator too long", .{});
        if (std.mem.eql(u8, text, "=>")) return l.token(.equals_greater, start, text);
        return l.token(.operator, start, if (std.mem.eql(u8, text, "!=")) "<>" else text);
    }
};

/// Cuts a name to the longest allowed, without splitting a character.
pub fn truncateName(name: []const u8) []const u8 {
    if (name.len <= max_name_len) return name;
    var len: usize = max_name_len;
    while (name[len] & 0xc0 == 0x80) len -= 1;
    return name[0..len];
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80;
}

fn isNameChar(c: u8) bool {
    return isNameStart(c) or isDigit(c) or c == '$';
}

fn isOperatorChar(c: u8) bool {
    return std.mem.indexOfScalar(u8, "~!@#^&|`?+-*/%<>=", c) != null;
}

const testing = std.testing;

fn expectTokens(source: []const u8, expected: []const struct { Kind, []const u8 }) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    var lexer: Lexer = .{ .source = source, .arena = arena.allocator(), .diag = &diag };
    errdefer std.debug.print("source: {s}\n", .{source});
    for (expected) |e| {
        const token = lexer.next() catch |err| {
            std.debug.print("{s}\n", .{diag.report.?.message});
            return err;
        };
        try testing.expectEqual(e[0], token.kind);
        try testing.expectEqualStrings(e[1], token.text);
    }
    try testing.expectEqual(.eof, (try lexer.next()).kind);
}

fn expectFailure(source: []const u8, code: []const u8, position: u32, message: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    var lexer: Lexer = .{ .source = source, .arena = arena.allocator(), .diag = &diag };
    errdefer std.debug.print("source: {s}\n", .{source});
    while (lexer.next()) |token| {
        if (token.kind == .eof) return error.TestExpectedError;
    } else |_| {}
    const report = diag.report.?;
    try testing.expectEqualStrings(message, report.message);
    try testing.expectEqualStrings(code, report.state.code());
    try testing.expectEqual(position, report.position.?);
}

test "names and keywords" {
    try expectTokens("SELECT Foo \"Foo\"\"Bar\" été _a$1", &.{
        .{ .keyword, "select" }, .{ .name, "foo" }, .{ .name, "Foo\"Bar" },
        .{ .name, "été" },
        .{ .name, "_a$1" },
    });
    try expectTokens("U&\"d\\0061t\\+000061\" u&\"d!0061t\" UESCAPE '!'", &.{ .{ .name, "data" }, .{ .name, "dat" } });
    try expectTokens("a" ** 80, &.{.{ .name, "a" ** 63 }});
}

test "strings" {
    try expectTokens("'a''b' '' N'x'", &.{ .{ .string, "a'b" }, .{ .string, "" }, .{ .string, "x" } });
    try expectTokens("'foo' \n 'bar'", &.{.{ .string, "foobar" }});
    try expectTokens("'foo' 'bar'", &.{ .{ .string, "foo" }, .{ .string, "bar" } });
    try expectTokens("E'a\\n\\'\\x41\\101\\u00e9\\\\' 'a\\n'", &.{ .{ .string, "a\n'AAé\\" }, .{ .string, "a\\n" } });
    try expectTokens("E'\\uD83D\\uDE00' U&'\\D83D\\DE00'", &.{ .{ .string, "😀" }, .{ .string, "😀" } });
    try expectTokens("$$a'b$$ $x$ $$ $x$ $1", &.{ .{ .string, "a'b" }, .{ .string, " $$ " }, .{ .parameter, "1" } });
    try expectTokens("b'01' X'1F'", &.{ .{ .bit_string, "01" }, .{ .hex_string, "1F" } });
}

test "numbers" {
    try expectTokens("1 1.5 .5 1. 1e10 1.5E-3 1_000 0x1F 0b11 0o17", &.{
        .{ .integer, "1" },    .{ .decimal, "1.5" },    .{ .decimal, ".5" },   .{ .decimal, "1." },
        .{ .decimal, "1e10" }, .{ .decimal, "1.5E-3" }, .{ .integer, "1000" }, .{ .integer, "31" },
        .{ .integer, "3" },    .{ .integer, "15" },
    });
    try expectTokens("1..2", &.{ .{ .integer, "1" }, .{ .dot_dot, ".." }, .{ .integer, "2" } });
}

test "operators and punctuation" {
    try expectTokens("a=-1 b!=c @- <= x::int => := a[1:2]", &.{
        .{ .name, "a" },            .{ .operator, "=" },      .{ .operator, "-" },  .{ .integer, "1" },
        .{ .name, "b" },            .{ .operator, "<>" },     .{ .name, "c" },      .{ .operator, "@-" },
        .{ .operator, "<=" },       .{ .name, "x" },          .{ .typecast, "::" }, .{ .keyword, "int" },
        .{ .equals_greater, "=>" }, .{ .colon_equals, ":=" }, .{ .name, "a" },      .{ .left_bracket, "[" },
        .{ .integer, "1" },         .{ .colon, ":" },         .{ .integer, "2" },   .{ .right_bracket, "]" },
    });
    try expectTokens("1 -- x\n+/* a /* b */ c */2 */*c*/3", &.{
        .{ .integer, "1" }, .{ .operator, "+" }, .{ .integer, "2" }, .{ .operator, "*" }, .{ .integer, "3" },
    });
}

test "errors carry a position in characters" {
    try expectFailure("é 'abc", "42601", 3, "unterminated quoted string");
    try expectFailure("\"\"", "42601", 1, "zero-length delimited identifier");
    try expectFailure("1 /* /* */", "42601", 3, "unterminated /* comment");
    try expectFailure("12ab", "42601", 1, "trailing junk after numeric literal at or near \"12ab\"");
    try expectFailure("b'012'", "22P02", 1, "\"2\" is not a valid binary digit");
    try expectFailure("0x", "42601", 1, "invalid hexadecimal integer at or near \"0x\"");
    try expectFailure("E'\\xff'", "22021", 1, "invalid byte sequence for encoding \"UTF8\"");
    try expectFailure("$a$ x", "42601", 1, "unterminated dollar-quoted string");
    try expectFailure("E'\\uD83D x'", "42601", 9, "invalid Unicode surrogate pair");
}

test "random input never breaks the lexer" {
    var prng: std.Random.DefaultPrng = .init(11);
    const random = prng.random();
    const pieces = [_][]const u8{ "'", "\"", "E'", "\\", "$", "$a$", "/*", "*/", "--", "\n", "1", "e", "u&'", "é", "0x", ".", " ", "a", "+", "\\u", "D83D", "uescape" };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    for (0..20_000) |_| {
        _ = arena.reset(.retain_capacity);
        var source: std.ArrayList(u8) = .empty;
        for (0..random.uintLessThan(usize, 12)) |_| {
            try source.appendSlice(arena.allocator(), pieces[random.uintLessThan(usize, pieces.len)]);
        }
        var lexer: Lexer = .{ .source = source.items, .arena = arena.allocator(), .diag = &diag };
        while (true) {
            const before = lexer.pos;
            const token = lexer.next() catch break;
            if (token.kind == .eof) break;
            try testing.expect(lexer.pos > before);
        }
    }
}
