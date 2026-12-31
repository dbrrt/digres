//! Messages of the PostgreSQL wire protocol, version 3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Diagnostics = @import("diag.zig").Diagnostics;
const Report = @import("diag.zig").Report;
const SqlError = @import("diag.zig").Error;

/// PostgreSQL's limit for the first packet.
pub const max_startup_len = 10_000;
/// For everything a client sends before it is logged in.
pub const max_login_message_len = 64 * 1024;
pub const max_message_len = (1 << 30) - 1;

const cancel_code = 80877102;
const ssl_code = 80877103;
const gss_code = 80877104;

pub const ReadError = SqlError || Reader.Error;

/// Reads the fields of one message. All numbers are big-endian.
const Fields = struct {
    bytes: []const u8,
    diag: *Diagnostics,

    fn invalid(f: *Fields) SqlError {
        return f.diag.fail(.protocol_violation, "invalid message format", .{});
    }

    fn take(f: *Fields, len: usize) SqlError![]const u8 {
        if (len > f.bytes.len) return f.diag.fail(.protocol_violation, "insufficient data left in message", .{});
        defer f.bytes = f.bytes[len..];
        return f.bytes[0..len];
    }

    fn int(f: *Fields, comptime T: type) SqlError!T {
        return std.mem.readInt(T, (try f.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }

    fn string(f: *Fields) SqlError![]const u8 {
        const end = std.mem.indexOfScalar(u8, f.bytes, 0) orelse
            return f.diag.fail(.protocol_violation, "invalid string in message", .{});
        defer f.bytes = f.bytes[end + 1 ..];
        return f.bytes[0..end];
    }

    /// A length and that many bytes; the length -1 stands for null.
    fn value(f: *Fields) SqlError!?[]const u8 {
        const len = try f.int(i32);
        if (len == -1) return null;
        if (len < 0) return f.invalid();
        return try f.take(@intCast(len));
    }

    /// A count, checked against the bytes left so that it is safe to allocate for.
    fn count(f: *Fields, min_item_len: usize) SqlError!usize {
        const n: usize = try f.int(u16);
        if (n * min_item_len > f.bytes.len) return f.invalid();
        return n;
    }

    fn finish(f: *Fields) SqlError!void {
        if (f.bytes.len != 0) return f.invalid();
    }
};

pub const CancelKey = struct { process_id: u32, secret: u32 };

/// The first packet on a connection. It has no type byte.
pub const Startup = union(enum) {
    ssl_request,
    gss_request,
    cancel: CancelKey,
    start: Start,

    pub const Start = struct {
        minor_version: u16,
        /// Name and value pairs, each ended by a zero byte.
        parameters: []const u8,

        pub const Parameter = struct { name: []const u8, value: []const u8 };

        pub const Iterator = struct {
            rest: []const u8,

            pub fn next(it: *Iterator) ?Parameter {
                if (it.rest.len == 0) return null;
                const name = it.takeString();
                return .{ .name = name, .value = it.takeString() };
            }

            fn takeString(it: *Iterator) []const u8 {
                const end = std.mem.indexOfScalar(u8, it.rest, 0).?;
                defer it.rest = it.rest[end + 1 ..];
                return it.rest[0..end];
            }
        };

        pub fn iterate(start: Start) Iterator {
            return .{ .rest = start.parameters };
        }

        pub fn get(start: Start, name: []const u8) ?[]const u8 {
            var it = start.iterate();
            while (it.next()) |parameter| {
                if (std.mem.eql(u8, parameter.name, name)) return parameter.value;
            }
            return null;
        }
    };
};

/// The result points into `buffer`.
pub fn readStartup(reader: *Reader, diag: *Diagnostics, buffer: *[max_startup_len]u8) ReadError!Startup {
    const len = try reader.takeInt(u32, .big);
    if (len < 8 or len > max_startup_len) {
        return diag.fail(.protocol_violation, "invalid length of startup packet", .{});
    }
    const body = buffer[0 .. len - 4];
    try reader.readSliceAll(body);
    return decodeStartup(diag, body);
}

fn decodeStartup(diag: *Diagnostics, body: []const u8) SqlError!Startup {
    var fields: Fields = .{ .bytes = body, .diag = diag };
    const code = try fields.int(u32);
    switch (code) {
        ssl_code => return .ssl_request,
        gss_code => return .gss_request,
        cancel_code => {
            const process_id = try fields.int(u32);
            const secret = try fields.int(u32);
            try fields.finish();
            return .{ .cancel = .{ .process_id = process_id, .secret = secret } };
        },
        else => {},
    }
    if (code >> 16 != 3) {
        return diag.fail(
            .feature_not_supported,
            "unsupported frontend protocol {d}.{d}: server supports 3.0 to 3.0",
            .{ code >> 16, code & 0xffff },
        );
    }
    const parameters = fields.bytes;
    while (true) {
        const name = try fields.string();
        if (name.len == 0) break;
        _ = try fields.string();
    }
    if (fields.bytes.len != 0) {
        return diag.fail(.protocol_violation, "invalid startup packet layout: expected terminator as last byte", .{});
    }
    return .{ .start = .{
        .minor_version = @truncate(code),
        .parameters = parameters[0 .. parameters.len - 1],
    } };
}

pub const Format = enum(u16) { text, binary, _ };

/// Refers to a prepared statement or a portal.
pub const Target = struct {
    kind: enum { statement, portal },
    name: []const u8,
};

pub const Message = union(enum) {
    query: []const u8,
    parse: struct { name: []const u8, query: []const u8, parameter_types: []const u32 },
    bind: struct {
        portal: []const u8,
        statement: []const u8,
        /// None: all text. One: for all. Otherwise one for each.
        parameter_formats: []const Format,
        parameters: []const ?[]const u8,
        result_formats: []const Format,
    },
    describe: Target,
    /// 0 rows stands for no limit.
    execute: struct { portal: []const u8, max_rows: u32 },
    close: Target,
    sync,
    flush,
    terminate,
    /// A password, or a step of SASL authentication, undecoded.
    password: []const u8,
    copy_data: []const u8,
    copy_done,
    copy_fail: []const u8,
    function_call,
};

/// Reads one message; its parts live in `arena`.
pub fn readMessage(reader: *Reader, diag: *Diagnostics, arena: Allocator, max_len: usize) ReadError!Message {
    const kind = try reader.takeByte();
    const len = try reader.takeInt(u32, .big);
    if (len < 4 or len - 4 > max_len) return diag.fail(.protocol_violation, "invalid message length", .{});

    // Memory grows with what has arrived, so that a false length costs nothing.
    var body: []u8 = &.{};
    var filled: usize = 0;
    while (filled < len - 4) {
        const new_len = @min(len - 4, @max(64 * 1024, body.len * 2));
        body = arena.realloc(body, new_len) catch return diag.outOfMemory();
        try reader.readSliceAll(body[filled..]);
        filled = new_len;
    }
    return decode(diag, arena, kind, body);
}

fn decode(diag: *Diagnostics, arena: Allocator, kind: u8, body: []const u8) SqlError!Message {
    var f: Fields = .{ .bytes = body, .diag = diag };
    const message: Message = switch (kind) {
        'Q' => .{ .query = try f.string() },
        'P' => parse: {
            const name = try f.string();
            const query = try f.string();
            const types = arena.alloc(u32, try f.count(4)) catch return diag.outOfMemory();
            for (types) |*t| t.* = try f.int(u32);
            break :parse .{ .parse = .{ .name = name, .query = query, .parameter_types = types } };
        },
        'B' => bind: {
            const portal = try f.string();
            const statement = try f.string();
            const parameter_formats = try decodeFormats(&f, arena);
            const parameters = arena.alloc(?[]const u8, try f.count(4)) catch return diag.outOfMemory();
            for (parameters) |*p| p.* = try f.value();
            if (parameter_formats.len > 1 and parameter_formats.len != parameters.len) {
                return diag.fail(
                    .protocol_violation,
                    "bind message has {d} parameter formats but {d} parameters",
                    .{ parameter_formats.len, parameters.len },
                );
            }
            break :bind .{ .bind = .{
                .portal = portal,
                .statement = statement,
                .parameter_formats = parameter_formats,
                .parameters = parameters,
                .result_formats = try decodeFormats(&f, arena),
            } };
        },
        'D' => .{ .describe = try decodeTarget(&f) },
        'C' => .{ .close = try decodeTarget(&f) },
        'E' => execute: {
            const portal = try f.string();
            // PostgreSQL treats a negative limit as none.
            break :execute .{ .execute = .{ .portal = portal, .max_rows = @intCast(@max(0, try f.int(i32))) } };
        },
        'S' => .sync,
        'H' => .flush,
        'X' => .terminate,
        'c' => .copy_done,
        'f' => .{ .copy_fail = try f.string() },
        // The whole body belongs to these.
        'p' => return .{ .password = body },
        'd' => return .{ .copy_data = body },
        'F' => return .function_call,
        else => return diag.fail(.protocol_violation, "invalid frontend message type {d}", .{kind}),
    };
    try f.finish();
    return message;
}

fn decodeFormats(f: *Fields, arena: Allocator) SqlError![]const Format {
    const formats = arena.alloc(Format, try f.count(2)) catch return f.diag.outOfMemory();
    for (formats) |*format| {
        const code = try f.int(u16);
        if (code > 1) return f.diag.fail(.protocol_violation, "unsupported format code: {d}", .{code});
        format.* = @enumFromInt(code);
    }
    return formats;
}

fn decodeTarget(f: *Fields) SqlError!Target {
    const kind = try f.int(u8);
    return .{
        .kind = switch (kind) {
            'S' => .statement,
            'P' => .portal,
            else => return f.invalid(),
        },
        .name = try f.string(),
    };
}

pub const TransactionStatus = enum(u8) { idle = 'I', in_block = 'T', failed = 'E' };

pub const Column = struct {
    name: []const u8,
    table_id: u32 = 0,
    attribute: u16 = 0,
    type_id: u32,
    type_len: i16,
    type_modifier: i32 = -1,
    format: Format = .text,
};

/// Writes messages to a client. The caller flushes.
pub const Backend = struct {
    writer: *Writer,

    const Error = Writer.Error;

    fn begin(b: Backend, kind: u8, body_len: usize) Error!void {
        try b.writer.writeByte(kind);
        try b.int(u32, @intCast(body_len + 4));
    }

    fn int(b: Backend, comptime T: type, value: T) Error!void {
        try b.writer.writeInt(T, value, .big);
    }

    fn string(b: Backend, text: []const u8) Error!void {
        try b.writer.writeAll(text);
        try b.writer.writeByte(0);
    }

    fn empty(b: Backend, kind: u8) Error!void {
        try b.begin(kind, 0);
    }

    pub fn authenticationOk(b: Backend) Error!void {
        try b.begin('R', 4);
        try b.int(u32, 0);
    }

    pub fn authenticationSasl(b: Backend, mechanism: []const u8) Error!void {
        try b.begin('R', 4 + mechanism.len + 2);
        try b.int(u32, 10);
        try b.string(mechanism);
        try b.writer.writeByte(0);
    }

    pub fn authenticationSaslContinue(b: Backend, data: []const u8) Error!void {
        try b.begin('R', 4 + data.len);
        try b.int(u32, 11);
        try b.writer.writeAll(data);
    }

    pub fn authenticationSaslFinal(b: Backend, data: []const u8) Error!void {
        try b.begin('R', 4 + data.len);
        try b.int(u32, 12);
        try b.writer.writeAll(data);
    }

    /// Tells a client that asked for more that only 3.0 is spoken here.
    pub fn negotiateVersion(b: Backend, start: Startup.Start) Error!void {
        var len: usize = 8;
        var count: u32 = 0;
        var it = start.iterate();
        while (it.next()) |p| if (std.mem.startsWith(u8, p.name, "_pq_.")) {
            len += p.name.len + 1;
            count += 1;
        };
        try b.begin('v', len);
        try b.int(u32, 3 << 16);
        try b.int(u32, count);
        it = start.iterate();
        while (it.next()) |p| if (std.mem.startsWith(u8, p.name, "_pq_.")) try b.string(p.name);
    }

    pub fn keyData(b: Backend, key: CancelKey) Error!void {
        try b.begin('K', 8);
        try b.int(u32, key.process_id);
        try b.int(u32, key.secret);
    }

    pub fn parameterStatus(b: Backend, name: []const u8, value: []const u8) Error!void {
        try b.begin('S', name.len + value.len + 2);
        try b.string(name);
        try b.string(value);
    }

    pub fn readyForQuery(b: Backend, status: TransactionStatus) Error!void {
        try b.begin('Z', 1);
        try b.writer.writeByte(@intFromEnum(status));
    }

    pub fn rowDescription(b: Backend, columns: []const Column) Error!void {
        var len: usize = 2;
        for (columns) |c| len += c.name.len + 1 + 18;
        try b.begin('T', len);
        try b.int(u16, @intCast(columns.len));
        for (columns) |c| {
            try b.string(c.name);
            try b.int(u32, c.table_id);
            try b.int(u16, c.attribute);
            try b.int(u32, c.type_id);
            try b.int(i16, c.type_len);
            try b.int(i32, c.type_modifier);
            try b.int(u16, @intFromEnum(c.format));
        }
    }

    pub fn dataRow(b: Backend, values: []const ?[]const u8) Error!void {
        var len: usize = 2;
        for (values) |v| len += 4 + if (v) |bytes| bytes.len else 0;
        try b.begin('D', len);
        try b.int(u16, @intCast(values.len));
        for (values) |v| {
            const bytes = v orelse {
                try b.int(i32, -1);
                continue;
            };
            try b.int(i32, @intCast(bytes.len));
            try b.writer.writeAll(bytes);
        }
    }

    pub fn commandComplete(b: Backend, tag: []const u8) Error!void {
        try b.begin('C', tag.len + 1);
        try b.string(tag);
    }

    pub fn emptyQuery(b: Backend) Error!void {
        try b.empty('I');
    }

    pub fn parseComplete(b: Backend) Error!void {
        try b.empty('1');
    }

    pub fn bindComplete(b: Backend) Error!void {
        try b.empty('2');
    }

    pub fn closeComplete(b: Backend) Error!void {
        try b.empty('3');
    }

    pub fn noData(b: Backend) Error!void {
        try b.empty('n');
    }

    pub fn portalSuspended(b: Backend) Error!void {
        try b.empty('s');
    }

    pub fn parameterDescription(b: Backend, types: []const u32) Error!void {
        try b.begin('t', 2 + 4 * types.len);
        try b.int(u16, @intCast(types.len));
        for (types) |t| try b.int(u32, t);
    }

    pub const CopyDirection = enum(u8) { in = 'G', out = 'H' };

    pub fn copyResponse(b: Backend, direction: CopyDirection, format: Format, columns: u16) Error!void {
        try b.begin(@intFromEnum(direction), 3 + 2 * @as(usize, columns));
        try b.writer.writeByte(@intCast(@intFromEnum(format)));
        try b.int(u16, columns);
        for (0..columns) |_| try b.int(u16, @intFromEnum(format));
    }

    pub fn copyData(b: Backend, data: []const u8) Error!void {
        try b.begin('d', data.len);
        try b.writer.writeAll(data);
    }

    pub fn copyDone(b: Backend) Error!void {
        try b.empty('c');
    }

    pub fn notification(b: Backend, process_id: u32, channel: []const u8, payload: []const u8) Error!void {
        try b.begin('A', 4 + channel.len + payload.len + 2);
        try b.int(u32, process_id);
        try b.string(channel);
        try b.string(payload);
    }

    /// Sends an error or, for lower severities, a notice.
    pub fn report(b: Backend, r: Report) Error!void {
        var position_buffer: [10]u8 = undefined;
        const position: ?[]const u8 = if (r.position) |p|
            std.fmt.bufPrint(&position_buffer, "{d}", .{p}) catch unreachable
        else
            null;
        const parts = [_]struct { u8, ?[]const u8 }{
            .{ 'S', r.severity.text() }, .{ 'V', r.severity.text() }, .{ 'C', r.state.code() },
            .{ 'M', r.message },         .{ 'D', r.detail },          .{ 'H', r.hint },
            .{ 'P', position },
        };
        var len: usize = 1;
        for (parts) |part| if (part[1]) |text| {
            len += text.len + 2;
        };
        const is_error = @intFromEnum(r.severity) >= @intFromEnum(@TypeOf(r.severity).err);
        try b.begin(if (is_error) 'E' else 'N', len);
        for (parts) |part| if (part[1]) |text| {
            try b.writer.writeByte(part[0]);
            try b.string(text);
        };
        try b.writer.writeByte(0);
    }
};

const testing = std.testing;

fn testRead(arena: Allocator, diag: *Diagnostics, bytes: []const u8) ReadError!Message {
    var reader: Reader = .fixed(bytes);
    return readMessage(&reader, diag, arena, 1 << 20);
}

test "startup packets" {
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    var buffer: [max_startup_len]u8 = undefined;

    const start_packet = "\x00\x00\x00\x20\x00\x03\x00\x00user\x00me\x00database\x00db\x00\x00";
    var fixed = start_packet.*;
    fixed[3] = start_packet.len;
    var reader: Reader = .fixed(&fixed);
    const start = (try readStartup(&reader, &diag, &buffer)).start;
    try testing.expectEqualStrings("me", start.get("user").?);
    try testing.expectEqualStrings("db", start.get("database").?);
    try testing.expectEqual(null, start.get("options"));

    reader = .fixed("\x00\x00\x00\x08\x04\xd2\x16\x2f");
    try testing.expectEqual(.ssl_request, try readStartup(&reader, &diag, &buffer));
    reader = .fixed("\x00\x00\x00\x10\x04\xd2\x16\x2e\x00\x00\x00\x05\x00\x00\x00\x06");
    try testing.expectEqual(CancelKey{ .process_id = 5, .secret = 6 }, (try readStartup(&reader, &diag, &buffer)).cancel);

    for ([_][]const u8{
        "\x00\x00\x00\x07\x00\x03\x00",
        "\x00\x01\x00\x00\x00\x03\x00\x00",
        "\x00\x00\x00\x08\x00\x02\x00\x00",
        "\x00\x00\x00\x08\x00\x03\x00\x00",
        "\x00\x00\x00\x0b\x00\x03\x00\x00a\x00\x00",
        "\x00\x00\x00\x0a\x00\x03\x00\x00\x00a",
    }) |bytes| {
        reader = .fixed(bytes);
        try testing.expectError(error.SqlError, readStartup(&reader, &diag, &buffer));
    }
}

test "messages decode" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();

    const query = try testRead(a, &diag, "Q\x00\x00\x00\x0dSELECT 1\x00");
    try testing.expectEqualStrings("SELECT 1", query.query);

    const bind = (try testRead(a, &diag, "B\x00\x00\x00\x19p\x00s\x00\x00\x01\x00\x01\x00\x02" ++
        "\xff\xff\xff\xff\x00\x00\x00\x01x\x00\x00")).bind;
    try testing.expectEqualStrings("s", bind.statement);
    try testing.expectEqual(null, bind.parameters[0]);
    try testing.expectEqualStrings("x", bind.parameters[1].?);
    try testing.expectEqual(Format.binary, bind.parameter_formats[0]);

    try testing.expectError(error.EndOfStream, testRead(a, &diag, "Q\x00\x00\x00\x0dSEL"));
    try testing.expectError(error.EndOfStream, testRead(a, &diag, "Q\x00\x00"));
    for ([_][]const u8{
        "Q\x00\x00\x00\x03",
        "Q\x7f\xff\xff\xff",
        "Q\x00\x00\x00\x06ab",
        "Q\x00\x00\x00\x07a\x00b",
        "Y\x00\x00\x00\x04",
        "S\x00\x00\x00\x05a",
        "D\x00\x00\x00\x06X\x00",
        "P\x00\x00\x00\x08\x00\x00\xff\xff",
    }) |bytes| {
        try testing.expectError(error.SqlError, testRead(a, &diag, bytes));
        try testing.expectEqualStrings("08P01", diag.report.?.state.code());
    }
}

test "random messages are decoded or refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    var prng: std.Random.DefaultPrng = .init(21);
    const random = prng.random();
    var buffer: [64]u8 = undefined;
    for (0..50_000) |_| {
        _ = arena.reset(.retain_capacity);
        const body = buffer[0..random.uintLessThan(usize, buffer.len)];
        for (body) |*c| c.* = if (random.boolean()) random.uintLessThan(u8, 3) else random.int(u8);
        const kind = "QPBDECSHXcfpdF"[random.uintLessThan(usize, 14)];
        _ = decode(&diag, arena.allocator(), kind, body) catch {};
        _ = decodeStartup(&diag, body) catch {};
        if (body.len >= 4) {
            body[0..4].* = .{ 0, 3, 0, 0 };
            _ = decodeStartup(&diag, body) catch {};
        }
    }
}

test "replies have the documented layout" {
    var buffer: [256]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    const b: Backend = .{ .writer = &writer };
    try b.authenticationSasl("X");
    try b.readyForQuery(.idle);
    try b.dataRow(&.{ "ab", null });
    try b.rowDescription(&.{.{ .name = "n", .type_id = 23, .type_len = 4 }});
    try b.report(.{ .severity = .err, .state = .syntax_error, .message = "m", .position = 12 });
    try testing.expectEqualStrings(
        "R\x00\x00\x00\x0b\x00\x00\x00\x0aX\x00\x00" ++
            "Z\x00\x00\x00\x05I" ++
            "D\x00\x00\x00\x10\x00\x02\x00\x00\x00\x02ab\xff\xff\xff\xff" ++
            "T\x00\x00\x00\x1a\x00\x01n\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x17\x00\x04\xff\xff\xff\xff\x00\x00" ++
            "E\x00\x00\x00\x21SERROR\x00VERROR\x00C42601\x00Mm\x00P12\x00\x00",
        writer.buffered(),
    );
}
