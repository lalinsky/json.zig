//! A JSON value of any shape, for documents or parts of documents that have
//! no fixed type. Shaped like `std.json.Value`.

const std = @import("std");
const decode_mod = @import("decode.zig");
const encode_mod = @import("encode.zig");

const Decoder = decode_mod.Decoder;
const DecodeError = decode_mod.DecodeError;
const Encoder = encode_mod.Encoder;
const EncodeError = encode_mod.EncodeError;

pub const ObjectMap = std.StringArrayHashMapUnmanaged(Value);
pub const Array = std.ArrayList(Value);

/// Any JSON value. Decoding one allocates everything it points at with the
/// decoder's allocator and frees none of it on its own, so decode it with
/// `decode` or into an arena.
///
/// It can be decoded on its own, or be the type of one field of a struct
/// whose other fields are fixed.
pub const Value = union(enum) {
    null,
    bool: bool,
    /// A number written without a fraction or exponent that fits an `i64`.
    integer: i64,
    /// A number with a fraction or exponent. It may be an approximation of
    /// the number written.
    float: f64,
    /// A number neither of the above holds: an integer outside `i64`, or a
    /// number too large for `f64`. Kept as written, and written back as is.
    number_string: []const u8,
    string: []const u8,
    array: Array,
    /// Members in the order they appeared. When a key appears more than once,
    /// its last value wins, as with `JSON.parse` in JavaScript.
    object: ObjectMap,

    pub fn jsonRead(d: *Decoder) DecodeError!Value {
        switch (try d.peek()) {
            .null => {
                try d.value(void);
                return .null;
            },
            .bool => return .{ .bool = try d.value(bool) },
            .number => return readNumber(d),
            .string => return .{ .string = try d.value([]const u8) },
            .array => {
                var array: Array = .empty;
                var items = try d.array();
                while (try items.next()) {
                    try array.append(d.gpa, try d.value(Value));
                }
                return .{ .array = array };
            },
            .object => {
                var map: ObjectMap = .empty;
                var members = try d.object();
                while (try members.next()) |key| {
                    const member = try d.value(Value);
                    try map.put(d.gpa, key, member);
                }
                return .{ .object = map };
            },
        }
    }

    /// Kept out of `jsonRead` so its number buffer is not part of every
    /// recursion frame.
    fn readNumber(d: *Decoder) DecodeError!Value {
        var buf: [decode_mod.max_number_len]u8 = undefined;
        const text = try d.number(&buf);
        // `-0` is a float, as in std.json, since only a float keeps the sign.
        if (looksLikeInteger(text) and !std.mem.eql(u8, text, "-0")) {
            if (std.fmt.parseInt(i64, text, 10)) |int| {
                return .{ .integer = int };
            } else |_| {}
        } else {
            const float = std.fmt.parseFloat(f64, text) catch return error.InvalidNumber;
            if (std.math.isFinite(float)) return .{ .float = float };
        }
        return .{ .number_string = try d.gpa.dupe(u8, text) };
    }

    /// No fraction and no exponent, which is what decodes as `.integer`.
    fn looksLikeInteger(text: []const u8) bool {
        for (text) |c| switch (c) {
            '.', 'e', 'E' => return false,
            else => {},
        };
        return true;
    }

    /// Writes a float so that it decodes as `.float` again: one that would
    /// read as an integer gets a `.0`, or an exponent when its digits run
    /// long, as for `1e20`.
    fn writeFloat(f: f64, encoder: Encoder) EncodeError!void {
        if (!std.math.isFinite(f)) return encoder.write(f);
        var buf: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
        const decimal = std.fmt.float.render(&buf, f, .{ .mode = .decimal }) catch unreachable;
        if (!looksLikeInteger(decimal)) return encoder.writer.writeAll(decimal);
        if (decimal.len <= 17) {
            try encoder.writer.writeAll(decimal);
            return encoder.writer.writeAll(".0");
        }
        const scientific = std.fmt.float.render(&buf, f, .{ .mode = .scientific }) catch unreachable;
        return encoder.writer.writeAll(scientific);
    }

    pub fn jsonWrite(self: Value, encoder: Encoder) EncodeError!void {
        switch (self) {
            .null => try encoder.write(null),
            .bool => |b| try encoder.write(b),
            .integer => |i| try encoder.write(i),
            .float => |f| try writeFloat(f, encoder),
            .number_string => |s| try encoder.writer.writeAll(s),
            .string => |s| try encoder.write(s),
            .array => |array| {
                var items = try encoder.array();
                for (array.items) |item| try items.item(item);
                try items.end();
            },
            .object => |map| {
                var members = try encoder.object();
                var it = map.iterator();
                while (it.next()) |entry| {
                    try members.field(entry.key_ptr.*, entry.value_ptr.*);
                }
                try members.end();
            },
        }
    }
};
