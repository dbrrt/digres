//! SCRAM-SHA-256 login (RFC 5802 and 7677), server side, and stored password verifiers.
//!
//! Passwords are used as they are. PostgreSQL applies SASLprep first, which changes only some
//! passwords with characters outside ASCII.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const Sha256 = std.crypto.hash.sha2.Sha256;
const base64 = std.base64.standard;
const Diagnostics = @import("diag.zig").Diagnostics;
const SqlError = @import("diag.zig").Error;

pub const mechanism = "SCRAM-SHA-256";

const Key = [32]u8;
const default_iterations = 4096;
const salt_len = 16;
const nonce_len = 18;
const prefix = mechanism ++ "$";

/// What the server keeps in place of a password, in PostgreSQL's text form.
pub const Verifier = struct {
    iterations: u32,
    salt: []const u8,
    stored_key: Key,
    server_key: Key,

    pub fn create(io: Io, arena: Allocator, password: []const u8) Allocator.Error!Verifier {
        const salt = try arena.alloc(u8, salt_len);
        io.random(salt);
        return derive(password, salt, default_iterations);
    }

    fn derive(password: []const u8, salt: []const u8, iterations: u32) Verifier {
        var salted: Key = undefined;
        std.crypto.pwhash.pbkdf2(&salted, password, salt, iterations, HmacSha256) catch unreachable;
        var client_key: Key = undefined;
        HmacSha256.create(&client_key, "Client Key", &salted);
        var verifier: Verifier = .{ .iterations = iterations, .salt = salt, .stored_key = undefined, .server_key = undefined };
        Sha256.hash(&client_key, &verifier.stored_key, .{});
        HmacSha256.create(&verifier.server_key, "Server Key", &salted);
        return verifier;
    }

    /// For a user that does not exist: looks real, always the same for a name, never matches.
    pub fn mock(arena: Allocator, server_secret: *const Key, user: []const u8) Allocator.Error!Verifier {
        var digest: Key = undefined;
        HmacSha256.create(&digest, user, server_secret);
        return .{
            .iterations = default_iterations,
            .salt = try arena.dupe(u8, digest[0..salt_len]),
            .stored_key = @splat(0),
            .server_key = @splat(0),
        };
    }

    pub fn toText(verifier: Verifier, arena: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, prefix ++ "{d}:{b64}${b64}:{b64}", .{
            verifier.iterations, verifier.salt, &verifier.stored_key, &verifier.server_key,
        });
    }

    /// Null if the text is no verifier.
    pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!?Verifier {
        if (!std.mem.startsWith(u8, text, prefix)) return null;
        var parts = std.mem.splitAny(u8, text[prefix.len..], ":$");
        const iterations = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
        if (iterations == 0) return null;
        const salt = try decodeBase64(arena, parts.next() orelse return null) orelse return null;
        const stored_key = try decodeBase64(arena, parts.next() orelse return null) orelse return null;
        const server_key = try decodeBase64(arena, parts.next() orelse return null) orelse return null;
        if (parts.next() != null or stored_key.len != 32 or server_key.len != 32) return null;
        return .{
            .iterations = iterations,
            .salt = salt,
            .stored_key = stored_key[0..32].*,
            .server_key = server_key[0..32].*,
        };
    }
};

fn decodeBase64(arena: Allocator, text: []const u8) Allocator.Error!?[]u8 {
    const len = base64.Decoder.calcSizeForSlice(text) catch return null;
    const bytes = try arena.alloc(u8, len);
    base64.Decoder.decode(bytes, text) catch return null;
    return bytes;
}

/// One login: `first` answers the client's first message, `final` its second one.
pub const Exchange = struct {
    arena: Allocator,
    diag: *Diagnostics,
    verifier: Verifier,
    client_first_bare: []const u8 = "",
    channel_binding: []const u8 = "",
    nonce: []const u8 = "",
    server_first: []const u8 = "",

    fn malformed(e: *Exchange) SqlError {
        return e.diag.fail(.protocol_violation, "malformed SCRAM message", .{});
    }

    /// `message` is the body of SASLInitialResponse.
    pub fn first(e: *Exchange, io: Io, message: []const u8) SqlError![]const u8 {
        const name_end = std.mem.indexOfScalar(u8, message, 0) orelse return e.malformed();
        if (!std.mem.eql(u8, message[0..name_end], mechanism)) {
            return e.diag.fail(.protocol_violation, "client selected an invalid SASL authentication mechanism", .{});
        }
        const rest = message[name_end + 1 ..];
        if (rest.len < 4 or std.mem.readInt(u32, rest[0..4], .big) != rest.len - 4) return e.malformed();
        const client_first = rest[4..];

        // Channel binding flag, optional other user name, then the part that is signed.
        const flag_end = std.mem.indexOfScalar(u8, client_first, ',') orelse return e.malformed();
        const flag = client_first[0..flag_end];
        if (std.mem.startsWith(u8, flag, "p=")) {
            return e.diag.fail(.protocol_violation, "channel binding is not supported", .{});
        }
        if (!std.mem.eql(u8, flag, "n") and !std.mem.eql(u8, flag, "y")) return e.malformed();
        const authzid_end = std.mem.indexOfScalarPos(u8, client_first, flag_end + 1, ',') orelse return e.malformed();
        if (authzid_end != flag_end + 1) {
            return e.diag.fail(.feature_not_supported, "client uses authorization identity, but it is not supported", .{});
        }
        e.channel_binding = client_first[0 .. authzid_end + 1];
        e.client_first_bare = e.arena.dupe(u8, client_first[authzid_end + 1 ..]) catch return e.diag.outOfMemory();
        e.channel_binding = e.arena.dupe(u8, e.channel_binding) catch return e.diag.outOfMemory();

        var attributes = std.mem.splitScalar(u8, e.client_first_bare, ',');
        // The name is ignored, as in PostgreSQL: the startup packet has it.
        _ = attribute(attributes.next(), 'n') orelse return e.malformed();
        const client_nonce = attribute(attributes.next(), 'r') orelse return e.malformed();
        if (client_nonce.len == 0) return e.malformed();
        for (client_nonce) |c| if (c < 0x21 or c > 0x7e) return e.malformed();

        var random: [nonce_len]u8 = undefined;
        io.random(&random);
        return e.firstWithNonce(client_nonce, &random) catch return e.diag.outOfMemory();
    }

    fn firstWithNonce(e: *Exchange, client_nonce: []const u8, random: []const u8) Allocator.Error![]const u8 {
        e.nonce = try std.fmt.allocPrint(e.arena, "{s}{b64}", .{ client_nonce, random });
        e.server_first = try std.fmt.allocPrint(e.arena, "r={s},s={b64},i={d}", .{ e.nonce, e.verifier.salt, e.verifier.iterations });
        return e.server_first;
    }

    /// Returns the server's proof, or null if the password is wrong.
    pub fn final(e: *Exchange, message: []const u8) SqlError!?[]const u8 {
        const proof_start = std.mem.lastIndexOf(u8, message, ",p=") orelse return e.malformed();
        const without_proof = message[0..proof_start];
        const proof_bytes = (decodeBase64(e.arena, message[proof_start + 3 ..]) catch return e.diag.outOfMemory()) orelse
            return e.malformed();
        if (proof_bytes.len != 32) return e.malformed();

        var attributes = std.mem.splitScalar(u8, without_proof, ',');
        const binding_text = attribute(attributes.next(), 'c') orelse return e.malformed();
        const binding = (decodeBase64(e.arena, binding_text) catch return e.diag.outOfMemory()) orelse return e.malformed();
        const nonce = attribute(attributes.next(), 'r') orelse return e.malformed();
        if (!std.mem.eql(u8, binding, e.channel_binding) or !std.mem.eql(u8, nonce, e.nonce)) return e.malformed();

        const signed = std.mem.join(e.arena, ",", &.{ e.client_first_bare, e.server_first, without_proof }) catch
            return e.diag.outOfMemory();
        var signature: Key = undefined;
        HmacSha256.create(&signature, signed, &e.verifier.stored_key);
        var client_key: Key = undefined;
        for (&client_key, proof_bytes, signature) |*k, p, s| k.* = p ^ s;
        var stored_key: Key = undefined;
        Sha256.hash(&client_key, &stored_key, .{});
        if (!std.crypto.timing_safe.eql(Key, stored_key, e.verifier.stored_key)) return null;

        HmacSha256.create(&signature, signed, &e.verifier.server_key);
        return std.fmt.allocPrint(e.arena, "v={b64}", .{&signature}) catch e.diag.outOfMemory();
    }
};

fn attribute(part: ?[]const u8, name: u8) ?[]const u8 {
    const text = part orelse return null;
    if (text.len < 2 or text[0] != name or text[1] != '=') return null;
    return text[2..];
}

/// The client's side, for tests.
pub const TestClient = struct {
    arena: Allocator,
    password: []const u8,
    const nonce = "rOprNGfwEbeRWgbNEkqO";

    pub fn first(c: TestClient) ![]const u8 {
        const text = "n,,n=user,r=" ++ nonce;
        return std.mem.concat(c.arena, u8, &.{ mechanism, "\x00\x00\x00\x00", &.{text.len}, text });
    }

    pub fn final(c: TestClient, server_first: []const u8) ![]const u8 {
        var parts = std.mem.splitScalar(u8, server_first, ',');
        const full_nonce = attribute(parts.next(), 'r').?;
        const salt = (try decodeBase64(c.arena, attribute(parts.next(), 's').?)).?;
        const iterations = try std.fmt.parseInt(u32, attribute(parts.next(), 'i').?, 10);
        var salted: Key = undefined;
        try std.crypto.pwhash.pbkdf2(&salted, c.password, salt, iterations, HmacSha256);
        var client_key: Key = undefined;
        HmacSha256.create(&client_key, "Client Key", &salted);
        var stored_key: Key = undefined;
        Sha256.hash(&client_key, &stored_key, .{});
        const without_proof = try std.fmt.allocPrint(c.arena, "c=biws,r={s}", .{full_nonce});
        const signed = try std.mem.join(c.arena, ",", &.{ "n=user,r=" ++ nonce, server_first, without_proof });
        var proof: Key = undefined;
        HmacSha256.create(&proof, signed, &stored_key);
        for (&proof, client_key) |*p, k| p.* ^= k;
        return std.fmt.allocPrint(c.arena, "{s},p={b64}", .{ without_proof, &proof });
    }
};

const testing = std.testing;

test "the example of RFC 7677" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();

    const salt = (try decodeBase64(a, "W22ZaJ0SNY7soEsUEjb6gQ==")).?;
    var exchange: Exchange = .{
        .arena = a,
        .diag = &diag,
        .verifier = .derive("pencil", salt, 4096),
        .client_first_bare = "n=user,r=rOprNGfwEbeRWgbNEkqO",
        .channel_binding = "n,,",
        .nonce = "rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0",
        .server_first = "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096",
    };
    const reply = try exchange.final("c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0," ++
        "p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=");
    try testing.expectEqualStrings("v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=", reply.?);
}

test "only the right password logs in" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();

    const text = try (try Verifier.create(testing.io, a, "secret")).toText(a);
    const verifier = (try Verifier.parse(a, text)).?;
    for ([_][]const u8{ "secret", "Secret" }, [_]bool{ true, false }) |password, ok| {
        const client: TestClient = .{ .arena = a, .password = password };
        var exchange: Exchange = .{ .arena = a, .diag = &diag, .verifier = verifier };
        const server_first = try exchange.first(testing.io, try client.first());
        const reply = try exchange.final(try client.final(server_first));
        try testing.expectEqual(ok, reply != null);
    }
    try testing.expectEqual(null, try Verifier.parse(a, "md5abc"));
    try testing.expectEqual(null, try Verifier.parse(a, "SCRAM-SHA-256$4096:AAAA$AAAA:AAAA"));
}

test "malformed messages are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    var exchange: Exchange = .{ .arena = a, .diag = &diag, .verifier = try .mock(a, &@splat(1), "nobody") };
    for ([_][]const u8{ "", "SCRAM-SHA-256", "SCRAM-SHA-256\x00\x00\x00\x00\x05n,,", "OTHER\x00\x00\x00\x00\x00", "SCRAM-SHA-256\x00\x00\x00\x00\x06n,,r=a" }) |m| {
        try testing.expectError(error.SqlError, exchange.first(testing.io, m));
    }
    for ([_][]const u8{ "", "c=biws,r=x,p=AA==", ",p=", "p=AAAA" }) |m| {
        try testing.expectError(error.SqlError, exchange.final(m));
    }
}
