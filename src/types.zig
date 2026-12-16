const std = @import("std");
const assert = std.debug.assert;

const Diagnostics = @import("errors.zig").Diagnostics;
const CaptureInfo = @import("CaptureInfo.zig");
const Slot = @import("Program.zig").Slot;

/// Options that control regex parsing and compilation.
///
/// These options affect the compiled program itself and are independent of any
/// particular haystack search.
pub const CompileOptions = struct {
    syntax: Syntax = .{},
    limits: Limits = .{},
    diag: ?*Diagnostics = null,
    // meta: Meta,

    /// Initial syntax flags for the regex. Equivalent to leading flags e.g. `(?imsU)`.
    /// Inline flags override these defaults.
    pub const Syntax = struct {
        /// `i`: match case-insensitively. Uses ASCII folding unless `u` is enabled.
        case_insensitive: bool = false,
        /// `m`: make `^` and `$` match line boundaries as well as text boundaries.
        multi_line: bool = false,
        /// `s`: make `.` match `\n`.
        dot_matches_new_line: bool = false,
        /// `U`: invert the default greediness of repetition operators.
        swap_greed: bool = false,
        /// `u`: enable Unicode scalar semantics.
        unicode: bool = false,
    };

    /// Limits used to guard compilation work and program size.
    pub const Limits = struct {
        /// Maximum decimal repetition value accepted by the parser, to avoid pathological
        /// NFA growth. Default is 1000.
        max_repeat: u16 = 1000,

        /// Maximum depth of nested groups, capturing or not: `(a)` has depth 1 and
        /// `((a)|b)*` depth 2. Repetitions, alternations and classes add none. Deeper
        /// patterns fail with `nest_depth_exceeded`. Compiling recurses at most
        /// 4 * (max_nest_depth + 1) calls deep, so its stack use grows linearly with this
        /// limit: raise it only on threads with stack to spare. Default is 64.
        max_nest_depth: u32 = 64,

        /// Maximum number of NFA states produced by the compiler.
        /// `null` means "use compiler intrinsic limit".
        max_states: ?usize = null,
    };
};

/// `Input` is for searches that need more control than `find(haystack)`.
/// It lets you restrict the search to a window of the haystack and optionally
/// require the match to begin at a specific position.
///
/// `start` and `end` define the search window as `[start, end)`. A match may
/// begin at `start` and must end no later than `end`. A search window is not
/// the same as slicing the haystack, as assertions still inspect bytes outside
/// the window.
///
/// ```zig
/// const haystack = "a123";
/// const input = Regex.Input.init(haystack, .{ .start = 1, .end = 4 });
/// const found = re.findIn(input);
/// // Pattern `\b123\b` does not match here, because the byte before `start`
/// // is still `a`. In contrast, `re.find(haystack[1..4])` does return a match.
/// ```
///
/// When `anchored` is true, the match must begin exactly at `start`.
/// while `^` requires the match to be at offset 0 of the haystack (on start of
/// line in multi-line mode).
///
/// ```zig
/// const input = Regex.Input.init("zab", .{ .start = 1, .anchored = true });
/// // Pattern `ab` may match.
/// // Pattern `^ab` still does not match, because index 1 is not the start of
/// // the haystack or the start of a line.
/// ```
pub const Input = struct {
    /// The full haystack being searched.
    haystack: []const u8,
    /// Inclusive start index of the search window.
    start: usize,
    /// Exclusive end index of the search window.
    end: usize,
    /// Require any match to begin at `start`.
    anchored: bool,

    /// Asserts that the window lies within `haystack`. Panics if its end is `maxInt(usize)`.
    pub fn init(haystack: []const u8, opts: Options) Input {
        const end = opts.end orelse haystack.len;
        assert(opts.start <= end);
        assert(end <= haystack.len);
        // Reserve the last offset for `Slot.none` and leave room for `end + 1`.
        if (end == std.math.maxInt(usize)) @panic("search window end cannot be maxInt(usize)");
        return .{
            .haystack = haystack,
            .start = opts.start,
            .end = end,
            .anchored = opts.anchored,
        };
    }

    /// Configuration options for constructing an `Input`.
    ///
    /// `Input` is for searches that need more control than `find(haystack)`.
    /// It lets you restrict the search to a window of the haystack and optionally
    /// require the match to begin at a specific position.
    ///
    /// `start` and `end` define the search window as `[start, end)`. A match may
    /// begin at `start` and must end no later than `end`. A search window is not
    /// the same as slicing the haystack, as assertions still inspect bytes outside
    /// the window.
    ///
    /// ```zig
    /// const haystack = "a123";
    /// const input = Regex.Input.init(haystack, .{ .start = 1, .end = 4 });
    /// const found = re.findIn(input);
    /// // Pattern `\b123\b` does not match here, because the byte before `start`
    /// // is still `a`. In contrast, `re.find(haystack[1..4])` does return a match.
    /// ```
    ///
    /// When `anchored` is true, the match must begin exactly at `start`.
    /// while `^` requires the match to be at offset 0 of the haystack (on start of
    /// line in multi-line mode).
    ///
    /// ```zig
    /// const input = Regex.Input.init("zab", .{ .start = 1, .anchored = true });
    /// // Pattern `ab` may match.
    /// // Pattern `^ab` still does not match, because index 1 is not the start of
    /// // the haystack or the start of a line.
    /// ```
    pub const Options = struct {
        /// Inclusive start index of the search window.
        start: usize = 0,
        /// Exclusive end index of the search window. Defaults to `haystack.len`.
        end: ?usize = null,
        /// Require any match to begin at `start`.
        anchored: bool = false,
    };
};

/// A half-open [start, end) byte offset range into a byte slice.
pub const Span = struct {
    start: usize,
    end: usize,

    /// Return the portion of `input` covered by this span.
    pub fn bytes(s: Span, input: []const u8) []const u8 {
        return input[s.start..s.end];
    }

    /// Return the length of the span.
    pub fn len(s: Span) usize {
        return s.end - s.start;
    }

    pub fn isValidFor(self: Span, input_len: usize) bool {
        return self.start <= self.end and self.end <= input_len;
    }
};

/// `Match` contains the half-open [start, end) byte offset range of the match in haystack.
/// It represents the boundary of a capture group in the haystack for `Captures`. It is
/// also the returned type of `Regex.find()`.
pub const Match = struct {
    start: usize,
    end: usize,

    /// Return the matched portion of `haystack`.
    pub fn bytes(m: Match, haystack: []const u8) []const u8 {
        return haystack[m.start..m.end];
    }

    /// Return the length of the match.
    pub fn len(m: Match) usize {
        return m.end - m.start;
    }
};

/// `Captures` provides access to the capture data produced by the most recent search.
/// The first capture group is always the span of the whole match in haystack.
///
/// The returned capture data becomes invalid after the next search on this same `Regex`,
/// including advancing to the next match when using `findAllCaptures`.
/// To preserve capture data across later searches, use `copy(dest)`.
/// `Captures` must not outlive the `Regex` instance where it came from.
pub const Captures = struct {
    slots: []const Slot,
    info: *const CaptureInfo,

    fn decode(self: Captures, index: usize) ?Match {
        const start = self.slots[index * 2].offset() orelse return null;
        const end = self.slots[index * 2 + 1].offset() orelse return null;
        return .{ .start = start, .end = end };
    }

    /// Return the number of capture groups, including group 0 for the full match.
    pub fn len(self: Captures) usize {
        return self.info.count;
    }

    /// Return the span of the full match.
    pub fn span(self: Captures) Match {
        return self.decode(0).?;
    }

    /// Return the matched bytes for the full match.
    pub fn bytes(self: Captures, haystack: []const u8) []const u8 {
        return self.span().bytes(haystack);
    }

    /// Copies the groups into `dest` so they outlive later searches, and returns
    /// `dest[0..len()]`. Returns `error.BufferTooSmall`, writing nothing, if `dest`
    /// is shorter than `len()`.
    pub fn copy(self: Captures, dest: []?Match) error{BufferTooSmall}![]?Match {
        const capture_count = self.len();
        if (dest.len < capture_count) return error.BufferTooSmall;
        for (dest[0..capture_count], 0..) |*group, i| group.* = self.decode(i);
        return dest[0..capture_count];
    }

    /// Return the capture group at `index`, or `null` if `index` is out of bounds.
    pub fn get(self: Captures, index: usize) ?Match {
        if (index >= self.len()) return null;
        return self.decode(index);
    }

    /// Return the capture group with the given name, or `null` if the name does not
    /// exist or the group did not participate in the match.
    pub fn name(self: Captures, capture_name: []const u8) ?Match {
        const index = self.info.indexOf(capture_name) orelse return null;
        return self.get(index);
    }

    pub const expand = @import("replace.zig").expand;
};
