//! JSON decoding, specialized at comptime into the destination type.
//!
//! There is no tokenizer and no `Token` values: the function that parses a
//! struct is generated from that struct's fields, and bytes go straight into
//! the result.
//!
//! Reading goes through `std.Io.Reader`, so a document can arrive in pieces.
//! Since JSON has no length prefixes, every scan works over whatever the
//! reader currently has buffered, consumes it, and asks for more - which means
//! a value may be far larger than the reader's buffer.

const std = @import("std");
const Reader = std.Io.Reader;
const Allocator = std.mem.Allocator;
const json = @import("json.zig");
const compat = @import("compat.zig");
const escapedLiteral = @import("encode.zig").escapedLiteral;
const fieldsBranchQuota = @import("encode.zig").fieldsBranchQuota;

/// What decoding from a slice can fail with.
pub const SliceDecodeError = error{
    /// The input is not well-formed JSON: a byte that cannot start a value,
    /// a missing `:`, `,`, `]` or `}`, or a misspelled literal.
    SyntaxError,
    /// The input is JSON, but the value is the wrong kind for the destination
    /// type: a string where a number belongs, `null` for a non-optional, an
    /// array of the wrong length, and so on. When the first byte of a value
    /// already shows its kind, the rest of it is not checked.
    UnexpectedToken,
    /// The document ended in the middle of a value.
    UnexpectedEndOfInput,
    /// Trailing content after the top-level value.
    TrailingData,
    InvalidNumber,
    /// The number is well-formed but does not fit the destination type.
    Overflow,
    /// A number longer than `max_number_len` bytes.
    NumberTooLong,
    InvalidEscape,
    /// A byte below 0x20 appeared inside a string without being escaped, which
    /// RFC 8259 forbids.
    UnescapedControlCharacter,
    /// A string contained bytes that are not valid UTF-8.
    InvalidUtf8,
    /// A `\uD800`-`\uDBFF` escape not followed by a low surrogate, or a lone
    /// low surrogate.
    InvalidSurrogatePair,
    /// An object key that matches no field, when neither the type nor the
    /// decode opted into `skip_unknown_fields`.
    UnknownField,
    /// A field with no default and no optional type was absent.
    MissingField,
    /// The same field appeared twice in one object.
    DuplicateField,
    /// A string did not have exactly as many bytes as the fixed-size array it
    /// was being decoded into.
    LengthMismatch,
    /// Nesting deeper than `max_depth`.
    DepthLimitExceeded,
    /// A string did not name any tag of the destination enum.
    InvalidEnumTag,
    /// An object did not name any variant of the destination union.
    UnknownUnionVariant,
    /// An `as_tagged` union object did not start with its tag field.
    MissingUnionTag,
    OutOfMemory,
};

/// What decoding from a reader can fail with: everything decoding from a
/// slice can, and the reader failing.
pub const DecodeError = SliceDecodeError || error{
    /// The reader failed, and its own error says why.
    ReadFailed,
};

/// Widest mantissa and decimal exponent for which Clinger's exact path holds:
/// both the mantissa and 10^|exp| must be exactly representable, so the single
/// multiply (or divide) rounds once and is therefore correctly rounded.
/// Types not listed here always take the `std.fmt.parseFloat` path.
const ClingerLimits = struct { max_mantissa: u64, max_exp: i32 };

fn clingerLimits(comptime T: type) ?ClingerLimits {
    return switch (T) {
        f64 => .{ .max_mantissa = 1 << 53, .max_exp = 22 },
        f32 => .{ .max_mantissa = 1 << 24, .max_exp = 10 },
        else => null,
    };
}

const pow10_f64 = [23]f64{
    1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,  1e8,  1e9,  1e10, 1e11,
    1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
};
const pow10_f32 = [11]f32{ 1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10 };

/// Parses a float out of `window` in a single pass, collecting the mantissa and
/// decimal exponent as it finds the end of the number.
///
/// Returns null - having consumed nothing - when the number runs to the end of
/// the window, since it may continue in the next fill; the caller then takes
/// the general path, which is what makes this safe to be approximate about.
///
/// When the number is complete but outside the range where one rounding is
/// provably enough - digits dropped, or mantissa/exponent too large - `value`
/// is null and `len` still reports its extent, so the caller can convert it
/// exactly without rescanning.
fn fastFloat(comptime T: type, window: []const u8) ?struct { value: ?T, len: usize, invalid: bool = false } {
    const limits = comptime clingerLimits(T).?;
    const table = comptime switch (T) {
        f64 => &pow10_f64,
        f32 => &pow10_f32,
        else => unreachable,
    };

    var i: usize = 0;
    const neg = window.len > 0 and window[0] == '-';
    if (neg) i = 1;

    var mantissa: u64 = 0;
    var ndigits: u32 = 0;
    var exp10: i32 = 0;
    var truncated = false;

    const int_start = i;
    while (i < window.len) : (i += 1) {
        const digit = window[i] -% '0';
        if (digit > 9) break;
        if (ndigits < 19) {
            mantissa = mantissa * 10 + digit;
            ndigits += 1;
        } else {
            exp10 += 1;
            truncated = true;
        }
    }
    const int_digits = i - int_start;
    var any_digits = int_digits > 0;
    // Leading zeros are not legal JSON, and neither is a leading `+`.
    if ((int_digits > 1 and window[int_start] == '0') or
        (window.len > 0 and window[0] == '+'))
    {
        return .{ .value = null, .len = i, .invalid = true };
    }

    if (i < window.len and window[i] == '.') {
        i += 1;
        const frac_start = i;
        while (i < window.len) : (i += 1) {
            const digit = window[i] -% '0';
            if (digit > 9) break;
            if (ndigits < 19) {
                mantissa = mantissa * 10 + digit;
                ndigits += 1;
                exp10 -= 1;
            } else truncated = true;
        }
        // A fraction must have at least one digit - but running out of window
        // is not the same as running out of digits. Declining lets the general
        // path see the rest of the number after the next fill.
        if (i == frac_start) {
            if (i >= window.len) return null;
            return .{ .value = null, .len = i, .invalid = true };
        }
        // Fraction digits alone do not make a number: JSON requires an integer
        // part, so `.5` is malformed however many digits follow the dot.
        if (int_digits == 0) return .{ .value = null, .len = i, .invalid = true };
        any_digits = true;
    }
    if (!any_digits) return null;

    if (i < window.len and (window[i] == 'e' or window[i] == 'E')) {
        i += 1;
        var exp_neg = false;
        if (i < window.len and (window[i] == '-' or window[i] == '+')) {
            exp_neg = window[i] == '-';
            i += 1;
        }
        const exp_start = i;
        var e: i32 = 0;
        while (i < window.len) : (i += 1) {
            const digit = window[i] -% '0';
            if (digit > 9) break;
            if (e < 100_000) e = e * 10 + digit;
        }
        if (i == exp_start) {
            if (i >= window.len) return null;
            return .{ .value = null, .len = i, .invalid = true };
        }
        exp10 += if (exp_neg) -e else e;
    }

    // Reaching the end of the window means the number might not be over.
    if (i >= window.len) return null;

    if (truncated or
        mantissa > limits.max_mantissa or
        exp10 < -limits.max_exp or
        exp10 > limits.max_exp)
    {
        return .{ .value = null, .len = i };
    }

    const m: T = @floatFromInt(mantissa);
    const value = if (exp10 >= 0)
        m * table[@intCast(exp10)]
    else
        m / table[@intCast(-exp10)];
    return .{ .value = if (neg) -value else value, .len = i };
}

/// Checks `text` against RFC 8259's number grammar:
///
///     number = [ "-" ] int [ frac ] [ exp ]
///     int    = "0" / ( digit1-9 *DIGIT )
///     frac   = "." 1*DIGIT
///     exp    = ("e" / "E") [ "-" / "+" ] 1*DIGIT
///
/// `std.fmt.parseFloat` is more permissive than this - it takes a leading `+`,
/// a bare leading `.`, leading zeros - so the grammar has to be checked
/// separately rather than inferred from a successful parse.
fn validNumber(text: []const u8) bool {
    var i: usize = 0;
    if (i < text.len and text[i] == '-') i += 1;

    // int: a single zero, or a nonzero digit followed by any digits.
    if (i >= text.len) return false;
    if (text[i] == '0') {
        i += 1;
    } else if (text[i] >= '1' and text[i] <= '9') {
        while (i < text.len and text[i] >= '0' and text[i] <= '9') i += 1;
    } else return false;

    if (i < text.len and text[i] == '.') {
        i += 1;
        const start = i;
        while (i < text.len and text[i] >= '0' and text[i] <= '9') i += 1;
        if (i == start) return false;
    }

    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        i += 1;
        if (i < text.len and (text[i] == '-' or text[i] == '+')) i += 1;
        const start = i;
        while (i < text.len and text[i] >= '0' and text[i] <= '9') i += 1;
        if (i == start) return false;
    }

    return i == text.len;
}

/// JSON numbers are unbounded in the grammar; this is the longest run of
/// number bytes accepted, which is far past any value a f64 or i128 can hold.
pub const max_number_len = 512;

/// The deepest nesting of arrays and objects accepted, in a decoded value or a
/// skipped one; deeper input fails with `error.DepthLimitExceeded`. A decoded
/// value can only get this deep through a recursive type.
pub const max_depth = 256;

/// Options for one whole decode, as opposed to the `StructOptions` a single
/// type declares for itself. Where both speak, the looser of the two wins.
pub const DecodeOptions = struct {
    /// Step over object members whose key matches no field, instead of failing
    /// with `error.UnknownField`. What `StructOptions.skip_unknown_fields`
    /// does for one type, for every type reached by this decode - which is how
    /// a type you do not own, and so cannot give a `jsonFormat`, reads a
    /// document that carries extra members.
    skip_unknown_fields: bool = false,
    /// Stop after the value instead of failing with `error.TrailingData` when
    /// anything but whitespace follows it. The reader is left right after the
    /// value, so the next decode from it reads the next one, which is how a
    /// stream of documents such as NDJSON is read.
    allow_trailing_data: bool = false,
};

pub const Decoder = struct {
    reader: *Reader,
    gpa: Allocator,
    options: DecodeOptions = .{},
    depth: u16 = 0,

    // ------------------------------------------------------------ scanning

    /// Errors from the reader, mapped onto our set. `EndOfStream` in the
    /// middle of a value is malformed input, not a read failure.
    inline fn mapRead(err: Reader.Error) DecodeError {
        return switch (err) {
            error.EndOfStream => error.UnexpectedEndOfInput,
            error.ReadFailed => error.ReadFailed,
        };
    }

    /// Consumes whitespace. Hitting end of input is not an error here; the
    /// caller decides whether a value was required.
    fn skipWhitespace(d: *Decoder) DecodeError!void {
        while (true) {
            const window = d.reader.buffered();
            var i: usize = 0;
            while (i < window.len) : (i += 1) {
                switch (window[i]) {
                    ' ', '\t', '\n', '\r' => {},
                    else => {
                        d.reader.toss(i);
                        return;
                    },
                }
            }
            d.reader.toss(i);
            d.reader.fillMore() catch |err| switch (err) {
                error.EndOfStream => return,
                error.ReadFailed => return error.ReadFailed,
            };
        }
    }

    inline fn isWhitespace(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\n' or c == '\r';
    }

    /// One load and a compare when the next byte is already buffered and is
    /// not whitespace, which is every token boundary in minified JSON.
    /// Whitespace and refills go to `peekByteSlow`, which stays a real call so
    /// the inlined fast path remains small.
    inline fn peekByte(d: *Decoder) DecodeError!u8 {
        const r = d.reader;
        if (r.seek < r.end) {
            @branchHint(.likely);
            const c = r.buffer[r.seek];
            if (!isWhitespace(c)) return c;
        }
        return d.peekByteSlow();
    }

    fn peekByteSlow(d: *Decoder) DecodeError!u8 {
        try d.skipWhitespace();
        return d.reader.peekByte() catch |err| return mapRead(err);
    }

    /// Consumes `n` bytes known to be buffered.
    inline fn advance(d: *Decoder, n: usize) void {
        d.reader.seek += n;
    }

    inline fn expectByte(d: *Decoder, comptime c: u8) DecodeError!void {
        const r = d.reader;
        if (r.seek < r.end and r.buffer[r.seek] == c) {
            @branchHint(.likely);
            r.seek += 1;
            return;
        }
        return d.expectByteSlow(c);
    }

    fn expectByteSlow(d: *Decoder, comptime c: u8) DecodeError!void {
        if (try d.peekByteSlow() != c) return error.SyntaxError;
        d.reader.seek += 1;
    }

    /// `expectByte` for the byte that opens a value, where any other byte
    /// is reported by `wrongKind`.
    inline fn expectValueStart(d: *Decoder, comptime c: u8) DecodeError!void {
        const r = d.reader;
        if (r.seek < r.end and r.buffer[r.seek] == c) {
            @branchHint(.likely);
            r.seek += 1;
            return;
        }
        return d.expectValueStartSlow(c);
    }

    fn expectValueStartSlow(d: *Decoder, comptime c: u8) DecodeError!void {
        const b = try d.peekByteSlow();
        if (b != c) return wrongKind(b);
        d.reader.seek += 1;
    }

    /// `UnexpectedToken` when `c` can start a JSON value, so the input may
    /// well be valid, and `SyntaxError` when it cannot.
    fn wrongKind(c: u8) error{ UnexpectedToken, SyntaxError } {
        return switch (c) {
            '{', '[', '"', '-', '0'...'9', 't', 'f', 'n' => error.UnexpectedToken,
            else => error.SyntaxError,
        };
    }

    /// Consumes a bare literal such as `true` or `null`. Assumes leading
    /// whitespace has already been skipped by a `peekByte`.
    inline fn expectLiteral(d: *Decoder, comptime lit: []const u8) DecodeError!bool {
        const r = d.reader;
        if (r.end - r.seek >= lit.len) {
            @branchHint(.likely);
            if (!std.mem.eql(u8, r.buffer[r.seek..][0..lit.len], lit)) return false;
            r.seek += lit.len;
            return true;
        }
        return d.expectLiteralSlow(lit);
    }

    /// Matches a comptime-known token against the buffer, consuming it on
    /// success and leaving the position untouched on failure. Both lengths are
    /// comptime-known, so the compare lowers to one or two word compares
    /// rather than a scan.
    inline fn tryToken(d: *Decoder, comptime lit: []const u8) bool {
        const r = d.reader;
        if (r.end - r.seek >= lit.len) {
            @branchHint(.likely);
            if (std.mem.eql(u8, r.buffer[r.seek..][0..lit.len], lit)) {
                r.seek += lit.len;
                return true;
            }
        }
        return false;
    }

    fn expectLiteralSlow(d: *Decoder, comptime lit: []const u8) DecodeError!bool {
        const window = d.reader.peek(lit.len) catch |err| switch (err) {
            error.EndOfStream => {
                if (std.mem.startsWith(u8, lit, d.reader.buffered())) return error.UnexpectedEndOfInput;
                return false;
            },
            error.ReadFailed => return error.ReadFailed,
        };
        if (!std.mem.eql(u8, window[0..lit.len], lit)) return false;
        d.reader.toss(lit.len);
        return true;
    }

    pub fn endOfDocument(d: *Decoder) DecodeError!void {
        try d.skipWhitespace();
        if (d.reader.bufferedLen() != 0) return error.TrailingData;
        d.reader.fillMore() catch |err| switch (err) {
            error.EndOfStream => return,
            error.ReadFailed => return error.ReadFailed,
        };
        if (d.reader.bufferedLen() != 0) return error.TrailingData;
    }

    // ------------------------------------------------------------ readers

    /// The kind of the next value, from its first byte, without consuming
    /// anything but whitespace. A byte that cannot start a value is
    /// `error.SyntaxError`.
    pub fn peek(d: *Decoder) DecodeError!Kind {
        return switch (try d.peekByte()) {
            '{' => .object,
            '[' => .array,
            '"' => .string,
            '-', '0'...'9' => .number,
            't', 'f' => .bool,
            'n' => .null,
            else => error.SyntaxError,
        };
    }

    /// Starts reading the next value as an object, one member at a time.
    /// Any other kind of value is `error.UnexpectedToken`.
    pub fn object(d: *Decoder) DecodeError!ObjectReader {
        try d.expectValueStart('{');
        try d.pushDepth();
        return .{ .decoder = d, .depth = d.depth };
    }

    /// Starts reading the next value as an array, one item at a time. Any
    /// other kind of value is `error.UnexpectedToken`.
    pub fn array(d: *Decoder) DecodeError!ArrayReader {
        try d.expectValueStart('[');
        try d.pushDepth();
        return .{ .decoder = d, .depth = d.depth };
    }

    /// Right after a `{` or `[`: true when an item follows, false when the
    /// container is empty and its `close` has been consumed.
    inline fn firstItem(d: *Decoder, comptime close: u8) DecodeError!bool {
        if (try d.peekByte() != close) return true;
        d.advance(1);
        return false;
    }

    /// Right after an item: true past the `,` before the next one, false
    /// past the container's `close`.
    inline fn nextItem(d: *Decoder, comptime close: u8) DecodeError!bool {
        switch (try d.peekByte()) {
            ',' => {
                d.advance(1);
                return true;
            },
            close => {
                d.advance(1);
                return false;
            },
            else => return error.SyntaxError,
        }
    }

    // ------------------------------------------------------------- values

    /// Decodes the next value as a `T`, through `T.jsonRead` when it has one.
    /// `error.ReadFailed` from `jsonRead` must mean that `d.reader` failed:
    /// decoding from a slice treats it as impossible.
    pub fn value(d: *Decoder, comptime T: type) DecodeError!T {
        if (comptime std.meta.hasFn(T, "jsonRead")) {
            const depth = d.depth;
            const result = try T.jsonRead(d);
            if (d.depth != depth) @panic("json: " ++ @typeName(T) ++ ".jsonRead returned before reading an object or array it opened to its end");
            return result;
        }

        switch (@typeInfo(T)) {
            .void => {
                const c = try d.peekByte();
                if (c != 'n') return wrongKind(c);
                if (!try d.expectLiteral("null")) return error.SyntaxError;
                return {};
            },
            .bool => return d.boolean(),
            .int => return d.int(T),
            .float => return d.float(T),
            .optional => |o| {
                if (try d.peekByte() == 'n') {
                    if (!try d.expectLiteral("null")) return error.SyntaxError;
                    return null;
                }
                return try d.value(o.child);
            },
            .@"enum" => return d.enumValue(T),
            .@"union" => return d.unionValue(T),
            .@"struct" => |info| {
                if (info.is_tuple) return d.tuple(T);
                return d.structValue(T);
            },
            .array => |arr| {
                // A [N]u8 is encoded as a string, so accept that as well as an
                // array of numbers. std.json accepts both forms too.
                if (arr.child == u8 and try d.peekByte() == '"') {
                    return d.fixedByteArrayFromString(T, arr.len);
                }
                return d.fixedArray(T, arr.child, arr.len);
            },
            .pointer => |ptr| switch (ptr.size) {
                .slice => {
                    if (ptr.child == u8) return d.string(comptime ptr.sentinel());
                    return d.slice(T, ptr.child, comptime ptr.sentinel());
                },
                .one => {
                    const p = try d.gpa.create(ptr.child);
                    errdefer d.gpa.destroy(p);
                    p.* = try d.value(ptr.child);
                    return p;
                },
                else => @compileError("json: cannot decode " ++ @typeName(T)),
            },
            else => @compileError("json: cannot decode " ++ @typeName(T)),
        }
    }

    fn boolean(d: *Decoder) DecodeError!bool {
        switch (try d.peekByte()) {
            't' => {
                if (!try d.expectLiteral("true")) return error.SyntaxError;
                return true;
            },
            'f' => {
                if (!try d.expectLiteral("false")) return error.SyntaxError;
                return false;
            },
            else => |c| return wrongKind(c),
        }
    }

    /// Reads the next value as a number and returns its text, checked to be
    /// a well-formed JSON number, for parsing it some way `value` does not,
    /// such as into an arbitrary-precision type. The text may point into
    /// `buf` or into the reader's buffer, so it is only valid until the
    /// decoder reads again. Text that starts like a number but is not a
    /// valid one, such as `-` or `01`, is `error.InvalidNumber`, and any
    /// other kind of value is `error.UnexpectedToken`.
    pub fn number(d: *Decoder, buf: *[max_number_len]u8) DecodeError![]const u8 {
        const text = try d.numberSpan(buf);
        if (!validNumber(text)) return error.InvalidNumber;
        return text;
    }

    /// Returns the number's bytes as one contiguous span.
    ///
    /// The common case borrows straight out of the reader's buffer; `buf` is
    /// only used when the number straddles a fill. The returned slice stays
    /// valid until the next read, which is enough because every caller parses
    /// it immediately and reads nothing in between.
    fn numberSpan(d: *Decoder, buf: []u8) DecodeError![]const u8 {
        // Past this check the span is never empty.
        switch (try d.peekByte()) {
            '0'...'9', '-', '+', '.', 'e', 'E' => {},
            else => |c| return wrongKind(c),
        }

        const r = d.reader;
        const window = r.buffer[r.seek..r.end];
        if (numberEnd(window, 0)) |end| {
            @branchHint(.likely);
            // The same limit as below, so whether a number fits does not
            // depend on what follows it or on how the reader was filled.
            if (end > buf.len) return error.NumberTooLong;
            r.seek += end;
            return window[0..end];
        }

        var len: usize = 0;
        while (true) {
            const chunk = d.reader.buffered();
            const scanned = numberEnd(chunk, if (len > 0) buf[len - 1] else 0) orelse chunk.len;
            if (len + scanned > buf.len) return error.NumberTooLong;
            @memcpy(buf[len..][0..scanned], chunk[0..scanned]);
            len += scanned;
            d.reader.toss(scanned);
            if (scanned < chunk.len) return buf[0..len];
            d.reader.fillMore() catch |err| switch (err) {
                error.EndOfStream => return buf[0..len],
                error.ReadFailed => return error.ReadFailed,
            };
        }
    }

    /// Index of the first byte in `window` that cannot appear in a JSON
    /// number, or null if the window is all number bytes. `prev` is the byte
    /// before the window that is already part of the number, or 0 when the
    /// window starts it. A sign belongs to the number only at its start or
    /// after the exponent marker, so `1-2` ends before the `-` however the
    /// bytes arrive.
    inline fn numberEnd(window: []const u8, prev: u8) ?usize {
        var last = prev;
        for (window, 0..) |c, i| {
            switch (c) {
                '0'...'9', '.', 'e', 'E' => {},
                '-', '+' => switch (last) {
                    0, 'e', 'E' => {},
                    else => return i,
                },
                else => return i,
            }
            last = c;
        }
        return null;
    }

    fn int(d: *Decoder, comptime T: type) DecodeError!T {
        _ = try d.peekByte();

        // Fast path: accumulate the digits in the same pass that finds the end
        // of the number. Only taken when a terminator turns up inside the
        // buffer, which also proves the number was complete. Nothing is
        // consumed until it succeeds, so falling through stays correct.
        {
            const r = d.reader;
            const window = r.buffer[r.seek..r.end];
            var i: usize = @intFromBool(window.len > 0 and window[0] == '-');
            const neg = i == 1;
            const digits_start = i;
            var acc: u64 = 0;
            while (i < window.len) : (i += 1) {
                const digit = window[i] -% '0';
                if (digit > 9) break;
                // Beyond 19 digits the value cannot fit `acc`, and the length
                // check below hands the number to `intSlow` regardless. Keep
                // scanning for the end, but stop accumulating: continuing
                // would overflow.
                if (i - digits_start < 19) acc = acc * 10 + digit;
            }
            const ndigits = i - digits_start;
            if (i < window.len and ndigits > 0 and ndigits < 19) {
                @branchHint(.likely);
                if (ndigits > 1 and window[digits_start] == '0') return error.InvalidNumber;
                switch (window[i]) {
                    // A number that continues is a float, not an integer.
                    '.', 'e', 'E', '+' => return error.InvalidNumber,
                    else => {},
                }
                r.seek += i;
                if (neg) {
                    if (@typeInfo(T).int.signedness == .unsigned) {
                        // -0 is a valid JSON spelling of zero and fits any
                        // unsigned type; only a real negative does not.
                        if (acc == 0) return 0;
                        return error.Overflow;
                    }
                    return std.math.cast(T, -@as(i64, @intCast(acc))) orelse error.Overflow;
                }
                return std.math.cast(T, acc) orelse error.Overflow;
            }
        }

        return d.intSlow(T);
    }

    fn intSlow(d: *Decoder, comptime T: type) DecodeError!T {
        var buf: [max_number_len]u8 = undefined;
        const text = try d.numberSpan(&buf);
        if (!validNumber(text)) return error.InvalidNumber;

        var i: usize = 0;
        const neg = text[0] == '-';
        if (neg or text[0] == '+') i += 1;
        const digits_start = i;

        var acc: u64 = 0;
        while (i < text.len) : (i += 1) {
            const digit = text[i] -% '0';
            if (digit > 9) break;
            acc = acc *% 10 +% digit;
        }
        const ndigits = i - digits_start;
        if (ndigits == 0) return error.InvalidNumber;
        // A JSON number may legally be `1.0` or `1e2` where an integer is
        // wanted; anything left over is not an integer.
        if (i != text.len) return error.InvalidNumber;

        if (ndigits >= 20) {
            return std.fmt.parseInt(T, text, 10) catch |err| switch (err) {
                error.Overflow => error.Overflow,
                error.InvalidCharacter => error.InvalidNumber,
            };
        }
        if (neg) {
            if (@typeInfo(T).int.signedness == .unsigned) {
                if (acc == 0) return 0;
                return error.Overflow;
            }
            const signed = -@as(i128, acc);
            return std.math.cast(T, signed) orelse error.Overflow;
        }
        return std.math.cast(T, acc) orelse error.Overflow;
    }

    fn float(d: *Decoder, comptime T: type) DecodeError!T {
        _ = try d.peekByte();

        if (comptime clingerLimits(T) != null) {
            const r = d.reader;
            if (fastFloat(T, r.buffer[r.seek..r.end])) |hit| {
                @branchHint(.likely);
                if (hit.invalid) return error.InvalidNumber;
                if (hit.len > max_number_len) return error.NumberTooLong;
                if (hit.value) |v| {
                    r.seek += hit.len;
                    return v;
                }
                // The number is complete but outside the exact range. Its
                // extent is already known, so hand the span straight to std
                // rather than scanning it a third time.
                const text = r.buffer[r.seek..][0..hit.len];
                const parsed = std.fmt.parseFloat(T, text) catch return error.InvalidNumber;
                r.seek += hit.len;
                return parsed;
            }
        }
        return d.floatSlow(T);
    }

    fn floatSlow(d: *Decoder, comptime T: type) DecodeError!T {
        var buf: [max_number_len]u8 = undefined;
        const text = try d.numberSpan(&buf);
        if (!validNumber(text)) return error.InvalidNumber;
        return std.fmt.parseFloat(T, text) catch error.InvalidNumber;
    }

    // ------------------------------------------------------------ strings

    const Scan = struct {
        /// Index of the first byte that ends a run of ordinary string content:
        /// a quote, a backslash, or an unescaped control character.
        end: ?usize,
        /// Whether any byte at or before `end` was non-ASCII. Over-reports at
        /// most one block's worth, which only costs an unnecessary UTF-8 check.
        non_ascii: bool,
    };

    /// Scans 16 bytes at a time. The non-ASCII flag rides along in the same
    /// vector pass, so a pure-ASCII string - the common case - never pays for
    /// UTF-8 validation at all.
    inline fn scanStringEnd(window: []const u8) Scan {
        const V = @Vector(16, u8);
        const quote: V = @splat('"');
        const backslash: V = @splat('\\');
        const space: V = @splat(0x20);
        // Non-ASCII is detected by OR-ing the bytes together and testing the
        // high bit once at the end, rather than comparing each byte. That is
        // branchless and costs one OR per byte or per block, which matters
        // because short strings never reach the vector loop at all.
        var acc: V = @splat(0);
        var i: usize = 0;
        while (i + 16 <= window.len) : (i += 16) {
            const chunk: V = window[i..][0..16].*;
            acc |= chunk;
            const hits = compat.vectorMask(16, (chunk == quote) | (chunk == backslash) | (chunk < space));
            if (hits != 0) return .{ .end = i + @ctz(hits), .non_ascii = @reduce(.Or, acc) >= 0x80 };
        }
        var tail: u8 = @reduce(.Or, acc);
        while (i < window.len) : (i += 1) {
            const c = window[i];
            tail |= c;
            if (c == '"' or c == '\\' or c < 0x20) return .{ .end = i, .non_ascii = tail >= 0x80 };
        }
        return .{ .end = null, .non_ascii = tail >= 0x80 };
    }

    inline fn checkUtf8(bytes: []const u8) DecodeError!void {
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    }

    /// Number of bytes at the end of `bytes` that begin a UTF-8 sequence which
    /// is not finished yet. A string can straddle a reader fill, so those
    /// bytes are left unconsumed rather than being validated as a truncated
    /// sequence and wrongly rejected.
    fn trailingPartial(bytes: []const u8) usize {
        var i: usize = bytes.len;
        var back: usize = 0;
        while (i > 0 and back < 4) {
            i -= 1;
            back += 1;
            const b = bytes[i];
            if (b < 0x80) return 0;
            if (b >= 0xc0) {
                const len = std.unicode.utf8ByteSequenceLength(b) catch return 0;
                return if (back < len) back else 0;
            }
        }
        return 0;
    }

    fn String(comptime sentinel: ?u8) type {
        return if (sentinel) |s| [:s]u8 else []u8;
    }

    /// Decodes a string into memory of its own. With a sentinel, it is
    /// appended past the end, as for any `[:s]u8`.
    fn string(d: *Decoder, comptime sentinel: ?u8) DecodeError!String(sentinel) {
        try d.expectValueStart('"');

        // Fast path: the closing quote is already buffered and there are no
        // escapes, so the length is known and one exact-size allocation does
        // it. The general path below grows an ArrayList, which for a short
        // string costs several allocations.
        const r = d.reader;
        const window = r.buffer[r.seek..r.end];
        const scan = scanStringEnd(window);
        if (scan.end) |hit| {
            if (window[hit] == '"') {
                @branchHint(.likely);
                if (scan.non_ascii) try checkUtf8(window[0..hit]);
                const out = if (sentinel) |s| blk: {
                    const buf = try d.gpa.allocSentinel(u8, hit, s);
                    @memcpy(buf, window[0..hit]);
                    break :blk buf;
                } else try d.gpa.dupe(u8, window[0..hit]);
                r.seek += hit + 1;
                return out;
            }
            if (window[hit] < 0x20) return error.UnescapedControlCharacter;
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(d.gpa);
        try d.stringBody(&out);
        if (sentinel) |s| return out.toOwnedSliceSentinel(d.gpa, s);
        return out.toOwnedSlice(d.gpa);
    }

    /// Consumes a string body up to and including its closing quote. Decoded
    /// content is appended to `out`, or discarded when it is null, which is
    /// what lets `skipValue` step over strings without allocating.
    fn stringBody(d: *Decoder, out: ?*std.ArrayList(u8)) DecodeError!void {
        while (true) {
            const window = d.reader.buffered();
            if (window.len == 0) {
                d.reader.fillMore() catch |err| return mapRead(err);
                continue;
            }
            const scan = scanStringEnd(window);
            const hit = scan.end orelse {
                // No delimiter yet. Consume all of it except a sequence that
                // may continue into the next fill.
                var take = window.len;
                if (scan.non_ascii) {
                    take -= trailingPartial(window);
                    try checkUtf8(window[0..take]);
                    if (take == 0) {
                        d.reader.fillMore() catch |err| return mapRead(err);
                        continue;
                    }
                }
                if (out) |o| try o.appendSlice(d.gpa, window[0..take]);
                d.reader.toss(take);
                d.reader.fillMore() catch |err| return mapRead(err);
                continue;
            };
            const c = window[hit];
            // The run ends at an ASCII byte, so a sequence cannot straddle it:
            // anything unfinished here is genuinely truncated.
            if (scan.non_ascii) try checkUtf8(window[0..hit]);
            if (out) |o| try o.appendSlice(d.gpa, window[0..hit]);
            d.reader.toss(hit + 1);
            if (c == '"') return;
            if (c < 0x20) return error.UnescapedControlCharacter;
            try d.escape(out);
        }
    }

    fn escape(d: *Decoder, out: ?*std.ArrayList(u8)) DecodeError!void {
        const c = d.reader.takeByte() catch |err| return mapRead(err);
        var decoded: [4]u8 = undefined;
        var len: usize = 1;
        switch (c) {
            '"' => decoded[0] = '"',
            '\\' => decoded[0] = '\\',
            '/' => decoded[0] = '/',
            'b' => decoded[0] = 0x08,
            'f' => decoded[0] = 0x0c,
            'n' => decoded[0] = '\n',
            'r' => decoded[0] = '\r',
            't' => decoded[0] = '\t',
            'u' => {
                const first = try d.hex4();
                var code: u21 = first;
                if (first >= 0xd800 and first <= 0xdbff) {
                    const pair = d.reader.peek(2) catch |err| switch (err) {
                        error.EndOfStream => return error.InvalidSurrogatePair,
                        error.ReadFailed => return error.ReadFailed,
                    };
                    if (pair[0] != '\\' or pair[1] != 'u') return error.InvalidSurrogatePair;
                    d.reader.toss(2);
                    const low = try d.hex4();
                    if (low < 0xdc00 or low > 0xdfff) return error.InvalidSurrogatePair;
                    code = 0x10000 +
                        ((@as(u21, first) - 0xd800) << 10) +
                        (@as(u21, low) - 0xdc00);
                } else if (first >= 0xdc00 and first <= 0xdfff) {
                    return error.InvalidSurrogatePair;
                }
                len = std.unicode.utf8Encode(code, &decoded) catch return error.InvalidEscape;
            },
            else => return error.InvalidEscape,
        }
        if (out) |o| try o.appendSlice(d.gpa, decoded[0..len]);
    }

    fn hex4(d: *Decoder) DecodeError!u16 {
        const bytes = d.reader.peek(4) catch |err| return mapRead(err);
        var v: u16 = 0;
        for (bytes[0..4]) |c| {
            const digit: u16 = switch (c) {
                '0'...'9' => c - '0',
                'a'...'f' => c - 'a' + 10,
                'A'...'F' => c - 'A' + 10,
                else => return error.InvalidEscape,
            };
            v = v * 16 + digit;
        }
        d.reader.toss(4);
        return v;
    }

    // ------------------------------------------------------------ compound

    fn slice(d: *Decoder, comptime S: type, comptime Child: type, comptime sentinel: ?Child) DecodeError!S {
        try d.expectValueStart('[');
        try d.pushDepth();
        defer d.depth -= 1;

        if (!try d.firstItem(']')) {
            // An empty sentinel-terminated slice still needs somewhere to keep
            // its terminator. It has to be allocated rather than a static
            // `&[_:s]Child{}`: freeing a sentinel slice frees `len + 1`
            // elements, so the caller would free memory it does not own.
            if (sentinel) |s| return d.gpa.allocSentinel(Child, 0, s);
            return &.{};
        }

        var list: std.ArrayList(Child) = .empty;
        errdefer list.deinit(d.gpa);
        while (true) {
            try list.append(d.gpa, try d.value(Child));
            if (!try d.nextItem(']')) break;
        }
        if (sentinel) |s| return list.toOwnedSliceSentinel(d.gpa, s);
        return list.toOwnedSlice(d.gpa);
    }

    /// Reads a JSON string into a fixed-size byte array. The length has to
    /// match exactly: there is nowhere to put a shorter or longer string.
    fn fixedByteArrayFromString(d: *Decoder, comptime T: type, comptime n: usize) DecodeError!T {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(d.gpa);
        try d.expectByte('"');
        try d.stringBody(&out);
        if (out.items.len != n) return error.LengthMismatch;
        var result: T = undefined;
        @memcpy(result[0..n], out.items);
        if (comptime @typeInfo(T).array.sentinel()) |s| result[n] = s;
        return result;
    }

    fn fixedArray(d: *Decoder, comptime T: type, comptime Child: type, comptime n: usize) DecodeError!T {
        try d.expectValueStart('[');
        try d.pushDepth();
        defer d.depth -= 1;

        var result: T = undefined;
        inline for (0..n) |i| {
            // An array that ends early is a length error, not something for
            // the element's own decoder to misreport, e.g. as a bad number.
            switch (try d.peekByte()) {
                ']' => return error.UnexpectedToken,
                ',' => if (i != 0) d.advance(1) else return error.SyntaxError,
                else => if (i != 0) return error.SyntaxError,
            }
            result[i] = try d.value(Child);
        }
        try d.arrayEnd(n == 0);
        if (comptime @typeInfo(T).array.sentinel()) |s| result[n] = s;
        return result;
    }

    /// A tuple is read from an array with exactly one element per field.
    fn tuple(d: *Decoder, comptime T: type) DecodeError!T {
        @setEvalBranchQuota(comptime fieldsBranchQuota(T));
        try d.expectValueStart('[');
        try d.pushDepth();
        defer d.depth -= 1;

        var result: T = undefined;
        inline for (comptime compat.structFields(T), 0..) |f, i| {
            // An array that ends early is a length error, not something for
            // the element's own decoder to misreport, e.g. as a bad number.
            switch (try d.peekByte()) {
                ']' => return error.UnexpectedToken,
                ',' => if (i != 0) d.advance(1) else return error.SyntaxError,
                else => if (i != 0) return error.SyntaxError,
            }
            @field(result, f.name) = try d.value(f.type);
        }
        try d.arrayEnd(comptime compat.structFields(T).len == 0);
        return result;
    }

    /// The `]` closing a fixed-length array, where another element means the
    /// array is longer than the type. `empty` says no element came before.
    fn arrayEnd(d: *Decoder, comptime empty: bool) DecodeError!void {
        switch (try d.peekByte()) {
            ']' => d.advance(1),
            ',' => {
                if (empty) return error.SyntaxError;
                d.advance(1);
                return wrongKind(try d.peekByte());
            },
            else => |c| return if (empty) wrongKind(c) else error.SyntaxError,
        }
    }

    fn enumValue(d: *Decoder, comptime T: type) DecodeError!T {
        // The encoder writes a value with no tag as its integer, which only
        // a non-exhaustive enum can hold.
        if (comptime !compat.isExhaustiveEnum(T)) {
            switch (try d.peekByte()) {
                '-', '0'...'9' => return compat.enumFromInt(T, try d.int(@typeInfo(T).@"enum".tag_type)),
                else => {},
            }
        }
        var buf: [maxTagLen(T)]u8 = undefined;
        try d.expectValueStart('"');
        const name = (try d.boundedStringBody(&buf)) orelse return error.InvalidEnumTag;
        inline for (comptime std.meta.fieldNames(T)) |tag_name| {
            if (name.len == tag_name.len and std.mem.eql(u8, name, tag_name)) {
                return @field(T, tag_name);
            }
        }
        return error.InvalidEnumTag;
    }

    /// Tagged unions are encoded as a one-member object, `{"tag":payload}`.
    fn unionValue(d: *Decoder, comptime T: type) DecodeError!T {
        const info = @typeInfo(T).@"union";
        if (info.tag_type == null) @compileError("json: cannot decode untagged union " ++ @typeName(T));

        try d.expectValueStart('{');
        try d.pushDepth();
        defer d.depth -= 1;

        switch (comptime json.unionFormat(T)) {
            .as_object => {
                if (try d.peekByte() == '}') return error.UnexpectedToken;
                var buf: [maxTagLen(T)]u8 = undefined;
                const name = (try d.boundedString(&buf)) orelse return error.UnknownUnionVariant;
                try d.expectByte(':');

                var result: ?T = null;
                inline for (comptime compat.unionFields(T)) |f| {
                    if (result == null and name.len == f.name.len and std.mem.eql(u8, name, f.name)) {
                        result = @unionInit(T, f.name, try d.value(f.type));
                    }
                }
                // Report the unknown variant before looking for `}`; nothing
                // consumed the value, so the object is not where `}` would be.
                if (result == null) return error.UnknownUnionVariant;
                switch (try d.peekByte()) {
                    '}' => d.advance(1),
                    ',' => {
                        d.advance(1);
                        if (try d.peekByte() == '"') return error.UnexpectedToken;
                        return error.SyntaxError;
                    },
                    else => return error.SyntaxError,
                }
                return result.?;
            },
            .as_tagged => |tagged| {
                // The tag has to come first; see `UnionFormat.as_tagged`.
                if (try d.peekByte() == '}') return error.MissingUnionTag;
                var key_buf: [tagged.tag_field.len]u8 = undefined;
                const key = (try d.boundedString(&key_buf)) orelse return error.MissingUnionTag;
                if (!std.mem.eql(u8, key, tagged.tag_field)) return error.MissingUnionTag;
                try d.expectByte(':');

                var name_buf: [maxTagLen(T)]u8 = undefined;
                try d.expectValueStart('"');
                const name = (try d.boundedStringBody(&name_buf)) orelse return error.UnknownUnionVariant;

                var result: ?T = null;
                inline for (comptime compat.unionFields(T)) |f| {
                    if (result == null and name.len == f.name.len and std.mem.eql(u8, name, f.name)) {
                        if (f.type == void) {
                            // Nothing to hoist, so run the member loop over an
                            // empty struct: any remaining member is an unknown
                            // field, and honours skip_unknown_fields.
                            const Empty = struct {};
                            const empty_options = comptime blk: {
                                var o = json.default_struct_options;
                                o.skip_unknown_fields = tagged.skip_unknown_fields;
                                break :blk o;
                            };
                            _ = try d.objectMembers(Empty, empty_options, true);
                            result = @unionInit(T, f.name, {});
                        } else if (@typeInfo(f.type) == .@"struct" and !@typeInfo(f.type).@"struct".is_tuple) {
                            // The union's own skip_unknown_fields governs the
                            // flattened object, on top of whatever the payload
                            // struct asks for.
                            const payload_options = comptime blk: {
                                var o = json.structOptions(f.type);
                                o.skip_unknown_fields = o.skip_unknown_fields or tagged.skip_unknown_fields;
                                break :blk o;
                            };
                            result = @unionInit(T, f.name, try d.objectMembers(f.type, payload_options, true));
                        } else {
                            @compileError("json: as_tagged needs a non-tuple struct or void payload, but " ++
                                @typeName(T) ++ "." ++ f.name ++ " is " ++ @typeName(f.type));
                        }
                    }
                }
                return result orelse error.UnknownUnionVariant;
            },
        }
    }

    fn structValue(d: *Decoder, comptime T: type) DecodeError!T {
        try d.expectValueStart('{');
        try d.pushDepth();
        defer d.depth -= 1;
        return d.objectMembers(T, comptime json.structOptions(T), false);
    }

    /// Decodes the remaining members of an object into `T`, through the
    /// closing `}`.
    ///
    /// `continuing` says the caller has already consumed a member of this
    /// object, so a separator has to come first. That is what lets a flattened
    /// tagged union read its tag and then hand the rest of the object here.
    fn objectMembers(
        d: *Decoder,
        comptime T: type,
        comptime options: json.StructOptions,
        comptime continuing: bool,
    ) DecodeError!T {
        @setEvalBranchQuota(comptime fieldsBranchQuota(T));
        const fields = comptime compat.structFields(T);

        var result: T = undefined;
        var seen = std.bit_set.StaticBitSet(fields.len).empty;

        {
            // Producers emit fields in a stable order, so the next member is
            // almost always the next field. Its whole key token - quote, name,
            // quote, colon - is comptime-known, so try matching it outright
            // before falling back to reading the key as a string and searching
            // for it. A miss costs one failed compare and is always correct.
            var next_field: usize = 0;
            var more = if (continuing) try d.nextItem('}') else try d.firstItem('}');
            while (more) : (more = try d.nextItem('}')) {
                var matched = false;

                if (comptime fields.len > 0) {
                    switch (next_field) {
                        inline 0...(fields.len - 1) => |idx| {
                            const token = comptime "\"" ++ escapedLiteral(jsonKey(T, fields[idx].name)) ++ "\":";
                            if (d.tryToken(token)) {
                                if (seen.isSet(idx)) return error.DuplicateField;
                                @field(result, fields[idx].name) = try d.value(fields[idx].type);
                                seen.set(idx);
                                next_field = idx + 1;
                                matched = true;
                            }
                        },
                        else => {},
                    }
                }

                if (!matched) {
                    var buf: [maxKeyLen(T)]u8 = undefined;
                    const key = try d.boundedString(&buf);
                    try d.expectByte(':');

                    if (key) |name| {
                        inline for (fields, 0..) |f, idx| {
                            const key_name = comptime jsonKey(T, f.name);
                            if (!matched and name.len == key_name.len and
                                std.mem.eql(u8, name, key_name))
                            {
                                if (seen.isSet(idx)) return error.DuplicateField;
                                @field(result, f.name) = try d.value(f.type);
                                seen.set(idx);
                                next_field = idx + 1;
                                matched = true;
                            }
                        }
                    }
                    if (!matched) {
                        if (!options.skip_unknown_fields and !d.options.skip_unknown_fields)
                            return error.UnknownField;
                        try d.skipValue();
                    }
                }
            }
        }

        inline for (fields, 0..) |f, idx| {
            if (!seen.isSet(idx)) {
                if (f.defaultValue()) |default| {
                    @field(result, f.name) = default;
                } else if (@typeInfo(f.type) == .optional) {
                    @field(result, f.name) = null;
                } else {
                    return error.MissingField;
                }
            }
        }
        return result;
    }

    /// Reads a string that only needs to be compared, not kept. Returns null
    /// when it cannot possibly match - longer than any candidate - having
    /// consumed it either way, so no allocation is involved on any path.
    fn boundedString(d: *Decoder, buf: []u8) DecodeError!?[]const u8 {
        try d.expectByte('"');
        return d.boundedStringBody(buf);
    }

    /// `boundedString` after its opening quote.
    fn boundedStringBody(d: *Decoder, buf: []u8) DecodeError!?[]const u8 {
        // Fast path: the whole key is buffered and unescaped.
        {
            const r = d.reader;
            const window = r.buffer[r.seek..r.end];
            const scan = scanStringEnd(window);
            if (scan.end) |hit| {
                if (window[hit] == '"') {
                    @branchHint(.likely);
                    if (scan.non_ascii) try checkUtf8(window[0..hit]);
                    r.seek += hit + 1;
                    if (hit > buf.len) return null;
                    @memcpy(buf[0..hit], window[0..hit]);
                    return buf[0..hit];
                }
                if (window[hit] < 0x20) return error.UnescapedControlCharacter;
            }
        }

        var len: usize = 0;
        var overflowed = false;

        while (true) {
            const window = d.reader.buffered();
            if (window.len == 0) {
                d.reader.fillMore() catch |err| return mapRead(err);
                continue;
            }
            const scan = scanStringEnd(window);
            const hit = scan.end orelse {
                var take = window.len;
                if (scan.non_ascii) {
                    take -= trailingPartial(window);
                    try checkUtf8(window[0..take]);
                    if (take == 0) {
                        d.reader.fillMore() catch |err| return mapRead(err);
                        continue;
                    }
                }
                if (len + take <= buf.len) {
                    @memcpy(buf[len..][0..take], window[0..take]);
                    len += take;
                } else overflowed = true;
                d.reader.toss(take);
                d.reader.fillMore() catch |err| return mapRead(err);
                continue;
            };
            const c = window[hit];
            if (scan.non_ascii) try checkUtf8(window[0..hit]);
            if (len + hit <= buf.len) {
                @memcpy(buf[len..][0..hit], window[0..hit]);
                len += hit;
            } else overflowed = true;
            d.reader.toss(hit + 1);
            if (c == '"') return if (overflowed) null else buf[0..len];
            if (c < 0x20) return error.UnescapedControlCharacter;

            // An escape in a key is rare; decode it into the same bounded
            // buffer so that `"id"` still matches the field `id`.
            var scratch: std.ArrayList(u8) = .empty;
            defer scratch.deinit(d.gpa);
            try d.escape(&scratch);
            if (len + scratch.items.len <= buf.len) {
                @memcpy(buf[len..][0..scratch.items.len], scratch.items);
                len += scratch.items.len;
            } else overflowed = true;
        }
    }

    /// Steps over one value of any shape, for unknown object members and for
    /// `json.validate`.
    ///
    /// This validates as it goes rather than counting brackets: a skipped
    /// subtree has to be well-formed JSON, so `{"x":[}]` is rejected instead of
    /// being waved through because the bracket counter happened to balance.
    pub fn skipValue(d: *Decoder) DecodeError!void {
        switch (try d.peekByte()) {
            '{' => {
                try d.pushDepth();
                defer d.depth -= 1;
                d.advance(1);
                var more = try d.firstItem('}');
                while (more) : (more = try d.nextItem('}')) {
                    if (try d.peekByte() != '"') return error.SyntaxError;
                    d.advance(1);
                    try d.stringBody(null);
                    try d.expectByte(':');
                    try d.skipValue();
                }
            },
            '[' => {
                try d.pushDepth();
                defer d.depth -= 1;
                d.advance(1);
                var more = try d.firstItem(']');
                while (more) : (more = try d.nextItem(']')) try d.skipValue();
            },
            '"' => {
                d.advance(1);
                try d.stringBody(null);
            },
            't' => try d.expectLiteralOrFail("true"),
            'f' => try d.expectLiteralOrFail("false"),
            'n' => try d.expectLiteralOrFail("null"),
            '-', '0'...'9' => try d.skipNumber(),
            else => return error.SyntaxError,
        }
    }

    /// Kept out of `skipValue` so its number buffer is not part of every
    /// recursion frame.
    fn skipNumber(d: *Decoder) DecodeError!void {
        var buf: [max_number_len]u8 = undefined;
        const text = try d.numberSpan(&buf);
        if (!validNumber(text)) return error.InvalidNumber;
    }

    fn expectLiteralOrFail(d: *Decoder, comptime lit: []const u8) DecodeError!void {
        if (!try d.expectLiteral(lit)) return error.SyntaxError;
    }

    fn pushDepth(d: *Decoder) DecodeError!void {
        d.depth += 1;
        if (d.depth > max_depth) return error.DepthLimitExceeded;
    }
};

/// What `Decoder.peek` sees coming.
pub const Kind = enum { null, bool, number, string, array, object };

/// Reads an object one member at a time, from `Decoder.object`. After each
/// key, read the member's value with the decoder, by `value`, `skipValue`,
/// `object` or `array`, before asking for the next key. A value read with a
/// reader of its own has to be read to its end first; asking for the next key
/// before that is a bug in the caller, and panics.
pub const ObjectReader = struct {
    decoder: *Decoder,
    /// The decoder's depth inside this object.
    depth: u16,
    state: ReaderState = .first,

    /// The next member's key, with the `:` after it consumed, or null once
    /// the closing `}` is. The key is allocated with the decoder's `gpa` and
    /// belongs to the caller.
    pub fn next(it: *ObjectReader) DecodeError!?[]const u8 {
        if (!try it.nextMember()) return null;
        const d = it.decoder;
        if (try d.peekByte() != '"') return error.SyntaxError;
        const key = try d.string(null);
        try d.expectByte(':');
        return key;
    }

    /// Skips the members not read yet, through the closing `}`. Call it
    /// where `next` would go, to stop reading early.
    pub fn skipRest(it: *ObjectReader) DecodeError!void {
        const d = it.decoder;
        while (try it.nextMember()) {
            if (try d.peekByte() != '"') return error.SyntaxError;
            d.advance(1);
            try d.stringBody(null);
            try d.expectByte(':');
            try d.skipValue();
        }
    }

    fn nextMember(it: *ObjectReader) DecodeError!bool {
        return readerStep(it, '}');
    }
};

/// Reads an array one item at a time, from `Decoder.array`. Each time `next`
/// returns true, read the item with the decoder, by `value`, `skipValue`,
/// `object` or `array`, to its end.
pub const ArrayReader = struct {
    decoder: *Decoder,
    /// The decoder's depth inside this array.
    depth: u16,
    state: ReaderState = .first,

    /// Whether another item follows. False once the closing `]` is consumed.
    pub fn next(it: *ArrayReader) DecodeError!bool {
        return readerStep(it, ']');
    }

    /// Skips the items not read yet, through the closing `]`. Call it where
    /// `next` would go, to stop reading early.
    pub fn skipRest(it: *ArrayReader) DecodeError!void {
        while (try it.next()) try it.decoder.skipValue();
    }
};

const ReaderState = enum { first, more, done };

fn readerStep(it: anytype, comptime close: u8) DecodeError!bool {
    if (it.state == .done) return false;
    const d = it.decoder;
    // A nested reader left unfinished would otherwise have its `close` read
    // as this one's, and the rest of its members as members of this object.
    if (d.depth != it.depth) @panic("json: a reader was asked for more before the value inside it was read to its end");
    const more = switch (it.state) {
        .first => try d.firstItem(close),
        .more => try d.nextItem(close),
        .done => unreachable,
    };
    if (more) {
        it.state = .more;
    } else {
        it.state = .done;
        d.depth -= 1;
    }
    return more;
}

fn jsonKey(comptime T: type, comptime field_name: []const u8) []const u8 {
    const options = comptime json.structOptions(T);
    return switch (options.key) {
        .field_name => field_name,
        .custom => T.jsonFieldName(@field(std.meta.FieldEnum(T), field_name)),
    };
}

fn maxKeyLen(comptime T: type) usize {
    comptime {
        @setEvalBranchQuota(fieldsBranchQuota(T));
        var m: usize = 1;
        for (compat.structFields(T)) |f| m = @max(m, jsonKey(T, f.name).len);
        return m;
    }
}

fn maxTagLen(comptime T: type) usize {
    comptime {
        var m: usize = 1;
        for (std.meta.fieldNames(T)) |name| m = @max(m, name.len);
        return m;
    }
}
