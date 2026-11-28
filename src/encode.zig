//! JSON encoding, specialized at comptime into the type being written.
//!
//! A struct's separator, key, quotes and colon collapse into a single comptime
//! string literal, so writing a field is one `writeAll` of a known constant
//! plus the value - there is no runtime state machine deciding whether a comma
//! is due.

const std = @import("std");
const Writer = std.Io.Writer;
const json = @import("json.zig");
const compat = @import("compat.zig");

pub const EncodeError = Writer.Error || error{NonFiniteFloat};

pub const EncodeOptions = struct {
    /// JSON cannot represent NaN or +/-Infinity. `JSON.stringify` in
    /// JavaScript emits `null` for them, which is the default here.
    non_finite: enum { null_value, fail } = .null_value,
};

/// Thin wrapper handed to a type's custom `jsonWrite` function. It carries the
/// options the encode was started with, so a custom serializer that calls back
/// into `write` honours them rather than silently reverting to the defaults.
pub const Encoder = struct {
    writer: *Writer,
    options: EncodeOptions = .{},

    pub fn write(self: Encoder, value: anytype) EncodeError!void {
        return encodeValue(@TypeOf(value), value, self.writer, self.options);
    }

    /// Starts writing an object, one member at a time. Finish it with
    /// `ObjectWriter.end`.
    pub fn object(self: Encoder) Writer.Error!ObjectWriter {
        try writeByte(self.writer, '{');
        return .{ .encoder = self };
    }

    /// Starts writing an array, one item at a time. Finish it with
    /// `ArrayWriter.end`.
    pub fn array(self: Encoder) Writer.Error!ArrayWriter {
        try writeByte(self.writer, '[');
        return .{ .encoder = self };
    }

    pub fn writeStringValue(self: Encoder, s: []const u8) Writer.Error!void {
        return writeString(s, self.writer);
    }
};

/// Writes an object one member at a time, from `Encoder.object`, with the
/// commas between members put in for you.
pub const ObjectWriter = struct {
    encoder: Encoder,
    empty: bool = true,

    /// Writes a member.
    pub fn field(self: *ObjectWriter, name: []const u8, value: anytype) EncodeError!void {
        try self.key(name);
        try self.encoder.write(value);
    }

    /// Writes a member's key. Write its value with the encoder next, by
    /// `write`, `object` or `array`.
    pub fn key(self: *ObjectWriter, name: []const u8) Writer.Error!void {
        const w = self.encoder.writer;
        if (!self.empty) try writeByte(w, ',');
        self.empty = false;
        try writeString(name, w);
        try writeByte(w, ':');
    }

    pub fn end(self: *ObjectWriter) Writer.Error!void {
        try writeByte(self.encoder.writer, '}');
    }
};

/// Writes an array one item at a time, from `Encoder.array`, with the commas
/// between items put in for you.
pub const ArrayWriter = struct {
    encoder: Encoder,
    empty: bool = true,

    /// Writes an item.
    pub fn item(self: *ArrayWriter, value: anytype) EncodeError!void {
        try self.next();
        try self.encoder.write(value);
    }

    /// Starts an item. Write it with the encoder next, by `write`, `object`
    /// or `array`.
    pub fn next(self: *ArrayWriter) Writer.Error!void {
        if (!self.empty) try writeByte(self.encoder.writer, ',');
        self.empty = false;
    }

    pub fn end(self: *ArrayWriter) Writer.Error!void {
        try writeByte(self.encoder.writer, ']');
    }
};

pub fn encodeValue(
    comptime T: type,
    value: T,
    w: *Writer,
    opts: EncodeOptions,
) EncodeError!void {
    if (comptime std.meta.hasFn(T, "jsonWrite")) {
        return value.jsonWrite(Encoder{ .writer = w, .options = opts });
    }

    switch (@typeInfo(T)) {
        .void, .null => try writeAll(w, "null"),
        .bool => try writeAll(w, if (value) "true" else "false"),
        .int, .comptime_int => try writeInt(T, value, w),
        .float, .comptime_float => try writeFloat(T, value, w, opts),
        .optional => {
            if (value) |payload| return encodeValue(@TypeOf(payload), payload, w, opts);
            try writeAll(w, "null");
        },
        .@"enum" => |info| {
            // A non-exhaustive enum can hold values with no tag, which have no
            // name to write, so those are written as their integer instead.
            // `@tagName` cannot be used at all here, even for named values:
            // Zig 0.16 rejects it at compile time for an enum with no tags,
            // such as `enum(u32) { _ }`.
            if (comptime !compat.isExhaustiveEnum(T)) {
                const name = std.enums.tagName(T, value) orelse
                    return writeInt(info.tag_type, compat.enumToInt(T, value), w);
                return writeString(name, w);
            }
            try writeString(@tagName(value), w);
        },
        .enum_literal => try writeString(@tagName(value), w),
        .@"union" => try encodeUnion(T, value, w, opts),
        .@"struct" => try encodeStruct(T, value, w, opts),
        .array => |arr| {
            if (arr.child == u8) return writeString(&value, w);
            try encodeSlice(arr.child, &value, w, opts);
        },
        .pointer => |ptr| switch (ptr.size) {
            .slice => {
                if (ptr.child == u8) return writeString(value, w);
                try encodeSlice(ptr.child, value, w, opts);
            },
            .one => switch (@typeInfo(ptr.child)) {
                .array => |arr| {
                    if (arr.child == u8) return writeString(value, w);
                    try encodeSlice(arr.child, value, w, opts);
                },
                else => try encodeValue(ptr.child, value.*, w, opts),
            },
            else => @compileError("json: cannot encode " ++ @typeName(T)),
        },
        else => @compileError("json: cannot encode " ++ @typeName(T)),
    }
}

fn encodeSlice(comptime Child: type, items: []const Child, w: *Writer, opts: EncodeOptions) EncodeError!void {
    try writeByte(w, '[');
    for (items, 0..) |item, i| {
        if (i != 0) try writeByte(w, ',');
        try encodeValue(Child, item, w, opts);
    }
    try writeByte(w, ']');
}

fn encodeUnion(comptime T: type, value: T, w: *Writer, opts: EncodeOptions) EncodeError!void {
    const info = @typeInfo(T).@"union";
    if (info.tag_type == null) @compileError("json: cannot encode untagged union " ++ @typeName(T));

    switch (comptime json.unionFormat(T)) {
        .as_object => {
            try writeByte(w, '{');
            switch (value) {
                inline else => |payload, tag| {
                    try writeAll(w, comptime "\"" ++ escapedLiteral(@tagName(tag)) ++ "\":");
                    try encodeValue(@TypeOf(payload), payload, w, opts);
                },
            }
            try writeByte(w, '}');
        },
        .as_tagged => |tagged| {
            switch (value) {
                inline else => |payload, tag| {
                    const Payload = @TypeOf(payload);
                    if (Payload != void and (@typeInfo(Payload) != .@"struct" or @typeInfo(Payload).@"struct".is_tuple)) {
                        @compileError("json: as_tagged needs a non-tuple struct or void payload, but " ++
                            @typeName(T) ++ "." ++ @tagName(tag) ++ " is " ++ @typeName(Payload));
                    }
                    try writeAll(w, comptime "{\"" ++ escapedLiteral(tagged.tag_field) ++
                        "\":\"" ++ escapedLiteral(@tagName(tag)) ++ "\"");
                    // The tag is always present, so every hoisted field is
                    // preceded by a comma - no first-member bookkeeping.
                    if (Payload != void) try encodeStructFieldsAfter(Payload, payload, w, opts);
                    try writeByte(w, '}');
                },
            }
        },
    }
}

/// Writes a struct's members as `,"name":value`, for an object that already
/// has at least one member.
fn encodeStructFieldsAfter(comptime T: type, value: T, w: *Writer, opts: EncodeOptions) EncodeError!void {
    @setEvalBranchQuota(comptime fieldsBranchQuota(T));
    const options = comptime json.structOptions(T);
    inline for (comptime compat.structFields(T)) |f| {
        const omit = options.omit_null_fields and
            @typeInfo(f.type) == .optional and
            @field(value, f.name) == null;
        if (!omit) {
            try writeAll(w, comptime ",\"" ++ escapedLiteral(fieldKey(T, f.name)) ++ "\":");
            try encodeValue(f.type, @field(value, f.name), w, opts);
        }
    }
}

/// Escapes a comptime-known string for embedding between quotes. Field names
/// and union tags are written as literals rather than through `writeString`,
/// so they have to be escaped here or a name containing a quote, a backslash
/// or a control character produces invalid JSON. Zig allows any bytes in an
/// identifier via `@"..."`, so this applies to plain field names too, not only
/// custom ones.
pub fn escapedLiteral(comptime s: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (s) |c| {
            out = out ++ switch (c) {
                '"' => "\\\"",
                '\\' => "\\\\",
                0x08 => "\\b",
                0x0c => "\\f",
                '\n' => "\\n",
                '\r' => "\\r",
                '\t' => "\\t",
                0x00...0x07, 0x0b, 0x0e...0x1f => std.fmt.comptimePrint("\\u{x:0>4}", .{c}),
                else => &[_]u8{c},
            };
        }
        return out;
    }
}

/// Inline loops over a struct's fields spend comptime branches on every field
/// (escaping its key, among other things), and all of it counts against the
/// enclosing function's quota. A struct with a few dozen fields runs past the
/// default of 1000, so functions looping over fields raise it to this.
pub fn fieldsBranchQuota(comptime T: type) u32 {
    comptime {
        const fields = compat.structFields(T);
        @setEvalBranchQuota(1000 + 10 * fields.len);
        var n: u32 = 1000;
        for (fields) |f| n += 100 + 10 * @as(u32, @intCast(f.name.len));
        return n;
    }
}

fn fieldKey(comptime T: type, comptime field_name: []const u8) []const u8 {
    const options = comptime json.structOptions(T);
    return switch (options.key) {
        .field_name => field_name,
        .custom => T.jsonFieldName(@field(std.meta.FieldEnum(T), field_name)),
    };
}

/// Whether any field can be left out at runtime. When none can, the commas are
/// comptime-known and the whole object header collapses to string literals.
fn canOmitFields(comptime T: type) bool {
    const options = comptime json.structOptions(T);
    if (!options.omit_null_fields) return false;
    for (compat.structFields(T)) |f| {
        if (@typeInfo(f.type) == .optional) return true;
    }
    return false;
}

/// A tuple is positional, so it is written as an array, every element
/// included: leaving out a null would shift the ones after it.
fn encodeTuple(comptime T: type, value: T, w: *Writer, opts: EncodeOptions) EncodeError!void {
    @setEvalBranchQuota(comptime fieldsBranchQuota(T));
    try writeByte(w, '[');
    inline for (comptime compat.structFields(T), 0..) |f, i| {
        if (i != 0) try writeByte(w, ',');
        try encodeValue(f.type, @field(value, f.name), w, opts);
    }
    try writeByte(w, ']');
}

fn encodeStruct(comptime T: type, value: T, w: *Writer, opts: EncodeOptions) EncodeError!void {
    if (comptime @typeInfo(T).@"struct".is_tuple) return encodeTuple(T, value, w, opts);
    @setEvalBranchQuota(comptime fieldsBranchQuota(T));
    const fields = comptime compat.structFields(T);
    const options = comptime json.structOptions(T);

    try writeByte(w, '{');
    if (comptime !canOmitFields(T)) {
        inline for (fields, 0..) |f, i| {
            const prefix = comptime (if (i == 0) "\"" else ",\"") ++ escapedLiteral(fieldKey(T, f.name)) ++ "\":";
            try writeAll(w, prefix);
            try encodeValue(f.type, @field(value, f.name), w, opts);
        }
    } else {
        var first = true;
        inline for (fields) |f| {
            const omit = options.omit_null_fields and
                @typeInfo(f.type) == .optional and
                @field(value, f.name) == null;
            if (!omit) {
                if (!first) try writeByte(w, ',');
                first = false;
                try writeAll(w, comptime "\"" ++ escapedLiteral(fieldKey(T, f.name)) ++ "\":");
                try encodeValue(f.type, @field(value, f.name), w, opts);
            }
        }
    }
    try writeByte(w, '}');
}

/// Formats at the value's own precision. Widening to f64 first would lose
/// digits for f80/f128, and would turn a finite value that exceeds f64's range
/// into an infinity - reported as `null` or an error for a number that is
/// perfectly representable in its own type.
fn writeFloat(comptime T: type, value: T, noalias w: *Writer, opts: EncodeOptions) EncodeError!void {
    const Float = if (T == comptime_float) f64 else T;
    const v: Float = value;
    if (!std.math.isFinite(v)) {
        switch (opts.non_finite) {
            .null_value => return writeAll(w, "null"),
            .fail => return error.NonFiniteFloat,
        }
    }
    // Shortest representation that round-trips, via std's Ryu implementation.
    //
    // This calls the renderer directly rather than going through
    // `w.print("{}")`, which reaches `Writer.printFloat` - and that sizes its
    // scratch buffer for f64 no matter what type it was handed, so a wide
    // f80/f128 value silently renders as the literal text "(float)". Sizing
    // the buffer for the actual type is what makes those types work at all.
    // For f32 and f64 the bytes are identical either way.
    var buf: [std.fmt.float.bufferSize(.decimal, Float)]u8 = undefined;
    const rendered = std.fmt.float.render(&buf, v, .{ .mode = .decimal }) catch |err| switch (err) {
        // `bufferSize` is defined as the capacity this mode and type need.
        error.BufferTooSmall => unreachable,
    };
    try writeAll(w, rendered);
}

/// Like `Writer.writeByte`, but with the drain moved out of line, which keeps
/// the function small enough to inline into every caller.
fn writeByte(noalias w: *Writer, byte: u8) Writer.Error!void {
    if (w.end < w.buffer.len) {
        @branchHint(.likely);
        w.buffer[w.end] = byte;
        w.end += 1;
        return;
    }
    return writeAllSlow(w, &.{byte});
}

/// Copies `bytes` into the writer's buffer when they fit, and falls back to
/// `Writer.writeAll` otherwise. `Writer.writeAll` loops over `write`, so the
/// copy goes through an out-of-line `memcpy` even for a few bytes; checking for
/// room first lets the copy inline.
///
/// The writer is `noalias`, here and in `writeByte`. Without it, the compiler
/// has to assume that a byte stored into the buffer may have changed the
/// writer's own fields, and reloads `end` and the buffer after every write,
/// which turns a run of small writes into a chain of dependent loads and
/// stores. Nothing may change the writer through another pointer during the
/// call.
fn writeAll(noalias w: *Writer, bytes: []const u8) Writer.Error!void {
    if (w.end + bytes.len <= w.buffer.len) {
        @branchHint(.likely);
        @memcpy(w.buffer[w.end..][0..bytes.len], bytes);
        w.end += bytes.len;
        return;
    }
    return writeAllSlow(w, bytes);
}

/// The fallback of the helpers above, for when the bytes do not fit the
/// buffer. Kept out of line so the fast paths stay small enough to inline.
noinline fn writeAllSlow(w: *Writer, bytes: []const u8) Writer.Error!void {
    @branchHint(.cold);
    return w.writeAll(bytes);
}

const digits2: [200]u8 = blk: {
    var t: [200]u8 = undefined;
    for (0..100) |n| {
        t[n * 2] = '0' + n / 10;
        t[n * 2 + 1] = '0' + n % 10;
    }
    break :blk t;
};

/// Two decimal digits per iteration into a stack buffer, written back to
/// front. Same output as `print("{}")` without the formatting machinery.
/// Writes an integer in decimal. When the buffer has room for the longest
/// value of the type, the digits are written straight into it; formatting
/// into a temporary buffer and copying that out is a `memcpy` call per number.
fn writeInt(comptime T: type, value: T, noalias w: *Writer) Writer.Error!void {
    const Int = if (T == comptime_int) i64 else T;
    const info = @typeInfo(Int).int;
    if (info.bits > 64) return w.print("{}", .{value});

    const v: Int = value;
    const neg = v < 0;
    const max_len = comptime countDigits(@abs(std.math.maxInt(Int))) + @intFromBool(info.signedness == .signed);
    if (w.buffer.len - w.end < max_len) {
        @branchHint(.unlikely);
        return w.printInt(v, 10, .lower, .{});
    }

    var x: u64 = @abs(v);
    const len = countDigits(x) + @intFromBool(neg);
    const dest = w.buffer[w.end..][0..len];
    if (neg) dest[0] = '-';
    var i = len;
    while (x >= 100) : (x /= 100) {
        i -= 2;
        dest[i..][0..2].* = digits2[@as(usize, @intCast(x % 100)) * 2 ..][0..2].*;
    }
    if (x < 10) {
        dest[i - 1] = '0' + @as(u8, @intCast(x));
    } else {
        dest[i - 2 ..][0..2].* = digits2[@as(usize, @intCast(x)) * 2 ..][0..2].*;
    }
    w.end += len;
}

fn countDigits(value: u64) usize {
    var count: usize = 1;
    var limit: u64 = 10;
    while (value >= limit) {
        count += 1;
        limit = std.math.mul(u64, limit, 10) catch break;
    }
    return count;
}

/// Escapes `"`, `\` and the C0 control characters; everything else, high bytes
/// included, passes through untouched.
///
/// Strings shorter than a vector never reach the vector loop, and most strings
/// in a document are short, so those are escaped inline. A call costs more
/// than the scan: it sets up the vector constants and makes the writer's state
/// go through memory.
pub inline fn writeString(str: []const u8, noalias w: *Writer) Writer.Error!void {
    if (str.len >= 16) return writeStringLong(str, w);

    try writeByte(w, '"');
    var cursor: usize = 0;
    for (str, 0..) |c, i| {
        if (!needs_escape[c]) continue;
        try writeAll(w, str[cursor..i]);
        try writeEscape(c, w);
        cursor = i + 1;
    }
    try writeAll(w, str[cursor..]);
    try writeByte(w, '"');
}

/// Chunks with nothing to escape are emitted as a single run rather than byte
/// by byte.
noinline fn writeStringLong(str: []const u8, noalias w: *Writer) Writer.Error!void {
    try writeByte(w, '"');

    const V = @Vector(16, u8);
    const quote: V = @splat('"');
    const backslash: V = @splat('\\');
    const space: V = @splat(0x20);

    var cursor: usize = 0;
    var i: usize = 0;
    while (i + 16 <= str.len) {
        const chunk: V = str[i..][0..16].*;
        const hits = compat.vectorMask(16, (chunk == quote) | (chunk == backslash) | (chunk < space));
        if (hits == 0) {
            i += 16;
            continue;
        }
        const at = i + @ctz(hits);
        try writeAll(w, str[cursor..at]);
        try writeEscape(str[at], w);
        cursor = at + 1;
        i = at + 1;
    }
    while (i < str.len) : (i += 1) {
        const c = str[i];
        if (needs_escape[c]) {
            try writeAll(w, str[cursor..i]);
            try writeEscape(c, w);
            cursor = i + 1;
        }
    }
    try writeAll(w, str[cursor..]);
    try writeByte(w, '"');
}

const needs_escape = blk: {
    var table: [256]bool = @splat(false);
    for (0..0x20) |c| table[c] = true;
    table['"'] = true;
    table['\\'] = true;
    break :blk table;
};

fn writeEscape(c: u8, noalias w: *Writer) Writer.Error!void {
    switch (c) {
        '\\' => try writeAll(w, "\\\\"),
        '"' => try writeAll(w, "\\\""),
        0x08 => try writeAll(w, "\\b"),
        0x0c => try writeAll(w, "\\f"),
        '\n' => try writeAll(w, "\\n"),
        '\r' => try writeAll(w, "\\r"),
        '\t' => try writeAll(w, "\\t"),
        else => {
            try writeAll(w, "\\u");
            try w.printInt(c, 16, .lower, .{ .width = 4, .fill = '0' });
        },
    }
}
