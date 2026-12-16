const Parser = @This();

offset: usize,
// Not owned by parser
pattern: []const u8,

nodes: ArrayList(Node) = .empty,
indices: ArrayList(Node.Index) = .empty,
class_items: ArrayList(Class.Item) = .empty,
capture_info: CaptureInfo.Builder,
gpa: Allocator,
/// Backs every list above; see `reserve`.
buffer: []align(@alignOf(Node)) u8 = &.{},

/// Stack-shaped scratch pool for concat builders. Each active concat is the tail
/// slice starting at a saved index. When a concat is finalized, its content at
/// the tail of this pool is moved to `Parser.indices`.
concat: ArrayList(Node.Index) = .empty,
/// Stack-shaped scratch pool for alternation builders. Each active alternation
/// is the tail slice starting at a saved index, and each item in that slice is a
/// finalized branch node waiting to become part of an `.alternation` node.
alt: ArrayList(Node.Index) = .empty,
/// Parser stack for nested patterns. A `.concat` frame stashes the parent
/// concat while parsing a group; a `.alt` frame tracks the current alternation
/// for `|`, `)` or end of input to finalize the alternation node.
stack: ArrayList(Frame) = .empty,
/// The groups opened and not yet closed, one per `.concat` frame on `stack`.
nest_depth: u32 = 0,

options: Options,

pub const Error = error{Parse} || Allocator.Error;

/// Holds `u32` offsets rather than `usize` and `Span`, so it is 4-aligned like every other
/// list in the parse buffer. `Ast` can then type the buffer by Node's alignment and the
/// buffer needs no padding between lists.
const Frame = union(enum) {
    /// When a group is encountered, the parent concat's start index is pushed to the stack,
    /// and a new concat is marked to parse the group. When the group concat is finished,
    /// the parent concat is resumed and receives the group concat as child.
    concat: struct {
        /// The start index of this concat in the `Parser.concat` pool.
        start: u32,
        /// The kind of group being parsed. Even though it is not metadata of the parent
        /// concat, this is a natural place to store it.
        group_kind: Ast.Group.Kind,
        /// Offset of the opening `(`, for unclosed-group diagnostics.
        opener: u32,
    },
    /// When a `|` is encountered, the in-progress concat is finalized as a branch of the
    /// current alternation if one exists on top of the stack; otherwise, a new alternation
    /// is marked and pushed to the stack.
    alt: u32,
};

pub const Options = struct {
    diag: ?*Diagnostics = null,
    max_repeat: u16 = 1000,
    max_nest_depth: u32 = 64,
};

/// The longest pattern the parser accepts. 4 MiB should hold any realistic pattern,
/// such as a whole dictionary as one alternation (about 2.4 MB).
///
/// A pattern of n bytes parses to at most 2n + 1 nodes, 2n + 1 pooled indices and
/// 2n + 1 class items. Keeping 2n + 1 fit within u32 means every such count or
/// index, and every pattern offset, can be safely casted from `usize` to u32.
pub const max_pattern_len: usize = 1 << 22;

comptime {
    assert(2 * max_pattern_len + 1 <= std.math.maxInt(Node.Index));
}

pub fn init(gpa: Allocator, pattern: []const u8, options: Options) Parser {
    return .{
        .pattern = pattern,
        .offset = 0,
        .gpa = gpa,
        .capture_info = .init(gpa),
        .options = options,
    };
}

/// Parser entry method. Returns an `Ast` which owns all allocated resources.
pub fn parse(p: *Parser) Error!Ast {
    if (p.pattern.len > max_pattern_len) {
        const excess: Span = .{ .start = max_pattern_len, .end = p.pattern.len };
        return p.errAt(.pattern_length_exceeded, excess);
    }
    errdefer {
        p.capture_info.deinit();
        p.gpa.free(p.buffer);
    }
    const capacity: Capacity = .init(p.pattern, p.options.max_nest_depth);
    try p.reserve(capacity);

    var concat = p.newConcat();
    while (p.eat()) |c| {
        switch (c) {
            '(' => concat = try p.pushGroup(concat),
            ')' => concat = try p.popGroup(concat),
            '|' => concat = p.pushAlt(concat),
            '*' => try p.parseRepetition(concat, .star),
            '+' => try p.parseRepetition(concat, .plus),
            '?' => try p.parseRepetition(concat, .question),
            '{' => try p.parseRepetition(concat, .range),
            '[' => p.appendLeaf(try p.parseClass()),
            '\\' => p.appendLeaf(try p.parseEscape()),
            '.' => p.appendLeaf(.dot),
            '^' => p.appendLeaf(.{ .assertion = .start_line_or_text }),
            '$' => p.appendLeaf(.{ .assertion = .end_line_or_text }),
            else => p.appendLeaf(.{ .literal = try p.parseLiteral(c) }),
        }
    } else try p.popGroupAtEnd(concat);

    p.assertReserved(capacity);
    assert(p.stack.items.len == 0);
    assert(p.concat.items.len == 0);
    assert(p.alt.items.len == 0);
    assert(p.indices.items.len < p.nodes.items.len);
    assert(p.nest_depth == 0);

    // The buffer owns the lists, so the AST takes their items as they are.
    return .{
        .nodes = p.nodes.items,
        .indices = p.indices.items,
        .class_items = p.class_items.items,
        .capture_info = try p.capture_info.finalize(),
        .buffer = p.buffer,
        .gpa = p.gpa,
    };
}

/// Upper bounds on each list while parsing `pattern`. The goal is for `parse` to reserve
/// them up front, and append to with `appendAssumeCapacity` to avoid allocation mid-parse.
///
/// Count leaves L, repetitions R, flag groups F (`(?i)`), groups G, `|` operators B
/// and alternation nodes A. Leaves, repetitions and `|` take at least one byte each,
/// groups two and flag groups four, so L + R + 4F + 2G + B <= len. The `opens` and
/// `bars` byte counts bound G and B.
const Capacity = struct {
    /// L + R + F + G, plus a concat per `|`, `)` and the end (B + G + 1), plus A, where
    /// A <= min(bars, opens + 1): at most len + 1 + A. Reached by `(|)(|)...(|)|`.
    nodes: usize,
    /// Each node but the root is a child once, and groups and repetitions hold theirs
    /// directly: nodes - 1 - G - R <= len + 1. Reached by `|`.
    indices: usize,
    /// Each pending item has a byte of its own: len. Reached by `aaa`.
    concat: usize,
    /// Each pending branch ends at its own `|`, plus the last one: bars + 1.
    alt: usize,
    /// A frame per open group, of which there are at most `opens` and at most
    /// `max_nest_depth`, plus at most one alternation frame above each and one at the
    /// bottom: groups + min(bars, groups + 1). Reached by `|(|(`.
    stack: usize,
    /// Each class item takes a byte of its own after its class's `[`, so after the first
    /// `[`: len - first `[` - 1, or 0 without one. Reached by `[aaa` before its error.
    class_items: usize,

    /// Every bound is at most 2 * pattern.len + 1, which fits in `usize` because of
    /// `max_pattern_len`.
    fn init(pattern: []const u8, max_nest_depth: u32) Capacity {
        assert(pattern.len <= max_pattern_len);
        var opens: usize = 0;
        var bars: usize = 0;
        for (pattern) |c| {
            opens += if (c == '(') 1 else 0;
            bars += if (c == '|') 1 else 0;
        }

        const alts = @min(bars, opens + 1);
        const groups = @min(opens, max_nest_depth);
        const len = pattern.len;
        const capacity: Capacity = .{
            .nodes = len + 1 + alts,
            .indices = len + 1,
            .concat = len,
            .alt = bars + 1,
            .stack = groups + @min(bars, groups + 1),
            .class_items = if (std.mem.findScalar(u8, pattern, '[')) |open| len - open - 1 else 0,
        };
        assert(capacity.indices <= capacity.nodes);
        assert(capacity.alt <= capacity.indices);
        assert(capacity.stack <= capacity.concat);
        assert(capacity.class_items < capacity.indices);
        return capacity;
    }

    /// The size of the buffer that `capacity` requires.
    fn bufferSize(capacity: Capacity) usize {
        // Per len + 1 pattern bytes, the bounds allow at most one frame, two nodes, one
        // class item and one entry in each of the three index lists. So the buffer is at
        // most `per_byte * (len + 1)` bytes, and `max_pattern_len` keeps that in `u32`.
        const per_byte = @sizeOf(Frame) +
            2 * @sizeOf(Node) +
            @sizeOf(Class.Item) +
            3 * @sizeOf(Node.Index);
        comptime assert((max_pattern_len + 1) * per_byte <= std.math.maxInt(u32));

        const index_count = capacity.indices + capacity.concat + capacity.alt;
        return capacity.stack * @sizeOf(Frame) +
            capacity.nodes * @sizeOf(Node) +
            capacity.class_items * @sizeOf(Class.Item) +
            index_count * @sizeOf(Node.Index);
    }
};

/// Reserves every list in `capacity` in one allocation. Every list is 4-aligned, so
/// they pack in any order without padding.
fn reserve(p: *Parser, capacity: Capacity) Allocator.Error!void {
    comptime {
        for ([_]type{ Frame, Node, Class.Item, Node.Index }) |T| assert(@alignOf(T) == @alignOf(Node));
    }

    p.buffer = try p.gpa.alignedAlloc(u8, .of(Node), capacity.bufferSize());

    var rest: []u8 = p.buffer;
    p.stack = .initBuffer(carve(Frame, &rest, capacity.stack));
    p.nodes = .initBuffer(carve(Node, &rest, capacity.nodes));
    p.class_items = .initBuffer(carve(Class.Item, &rest, capacity.class_items));
    p.indices = .initBuffer(carve(Node.Index, &rest, capacity.indices));
    p.concat = .initBuffer(carve(Node.Index, &rest, capacity.concat));
    p.alt = .initBuffer(carve(Node.Index, &rest, capacity.alt));
    assert(rest.len == 0);
    p.assertReserved(capacity);
}

/// Asserts that every list has exactly the capacity that `reserve` gave it.
/// At the end of a parse, this shows that no code grew lists out of their bounds.
fn assertReserved(p: *const Parser, capacity: Capacity) void {
    assert(p.stack.capacity == capacity.stack);
    assert(p.nodes.capacity == capacity.nodes);
    assert(p.class_items.capacity == capacity.class_items);
    assert(p.indices.capacity == capacity.indices);
    assert(p.concat.capacity == capacity.concat);
    assert(p.alt.capacity == capacity.alt);
}

/// Splits the first `count` items of type `T` off the front of `rest`.
fn carve(comptime T: type, rest: *[]u8, count: usize) []T {
    const bytes = rest.*[0 .. count * @sizeOf(T)];
    rest.* = rest.*[bytes.len..];
    return @alignCast(std.mem.bytesAsSlice(T, bytes));
}

// --- parser state manipulations ---

fn addNode(p: *Parser, node: Node) Node.Index {
    p.nodes.appendAssumeCapacity(node);
    return @intCast(p.nodes.items.len - 1);
}

/// Adds a node that has no children to the current concat.
fn appendLeaf(p: *Parser, node: Node) void {
    p.concat.appendAssumeCapacity(p.addNode(node));
}

fn newConcat(p: *Parser) u32 {
    return @intCast(p.concat.items.len);
}

fn newAlt(p: *Parser) u32 {
    return @intCast(p.alt.items.len);
}

fn finishConcat(p: *Parser, start: u32) Node.Index {
    const concat_items = p.concat.items[start..];
    const concat_node: Node = .{ .concat = .{
        .start = @intCast(p.indices.items.len),
        .len = @intCast(concat_items.len),
    } };
    p.indices.appendSliceAssumeCapacity(concat_items);
    p.concat.shrinkRetainingCapacity(start);
    return p.addNode(concat_node);
}

fn finishAlt(p: *Parser, start: u32) Node.Index {
    const alt_items = p.alt.items[start..];
    const alt_node: Node = .{ .alternation = .{
        .start = @intCast(p.indices.items.len),
        .len = @intCast(alt_items.len),
    } };
    p.indices.appendSliceAssumeCapacity(alt_items);
    p.alt.shrinkRetainingCapacity(start);
    return p.addNode(alt_node);
}

fn pushAlt(p: *Parser, cur_concat: u32) u32 {
    assert(p.prev() == '|');

    const concat_index = p.finishConcat(cur_concat);

    const need_alt_builder = p.stack.items.len == 0 or
        switch (p.stack.items[p.stack.items.len - 1]) {
            .alt => false,
            .concat => true,
        };
    // stack is empty or stack top is not an alternation builder, so add a new one
    if (need_alt_builder) p.stack.appendAssumeCapacity(.{ .alt = p.newAlt() });

    p.alt.appendAssumeCapacity(concat_index);
    return p.newConcat();
}

fn pushGroup(p: *Parser, cur_concat: u32) !u32 {
    assert(p.prev() == '(');
    const opener_span = p.prevSpan();
    const group_kind = try p.parseGroupKind(opener_span);
    switch (group_kind) {
        .flags_only => |flags| {
            // This is a SetFlags node, add it to cur_concat and continue
            const flags_index = p.addNode(.{ .set_flags = flags });
            p.concat.appendAssumeCapacity(flags_index);
            return cur_concat;
        },
        .group => |kind| {
            assert(p.nest_depth <= p.options.max_nest_depth);
            if (p.nest_depth == p.options.max_nest_depth) {
                return p.errAt(.nest_depth_exceeded, opener_span);
            }
            // shelf cur_concat and create new concat to parse group
            p.stack.appendAssumeCapacity(.{ .concat = .{
                .start = cur_concat,
                .opener = @intCast(opener_span.start),
                .group_kind = kind,
            } });
            p.nest_depth += 1;
            return p.newConcat();
        },
    }
}

fn popGroup(p: *Parser, cur_concat: u32) !u32 {
    assert(p.prev() == ')');
    const stack_top = p.stack.pop() orelse return p.err(.group_close_unexpected);
    switch (stack_top) {
        .concat => |concat| {
            p.nest_depth -= 1;
            // cur_concat contains the content of a Group node
            const concat_index = p.finishConcat(cur_concat);
            const group_index = p.addNode(.{
                .group = .{ .node = concat_index, .kind = concat.group_kind },
            });
            p.concat.appendAssumeCapacity(group_index);
            return concat.start;
        },
        .alt => |cur_alt| {
            // cur_concat is the else branch of last alternation, pop stack once more to find
            // the parent concat
            p.alt.appendAssumeCapacity(p.finishConcat(cur_concat));
            const next_top = p.stack.pop() orelse return p.err(.group_close_unexpected);
            switch (next_top) {
                .concat => |concat| {
                    p.nest_depth -= 1;
                    const alt_index = p.finishAlt(cur_alt);
                    p.concat.appendAssumeCapacity(p.addNode(.{
                        .group = .{ .node = alt_index, .kind = concat.group_kind },
                    }));
                    return concat.start;
                },
                .alt => {
                    // we never push alternation builder twice
                    panic("back to back `alt` builders on group_stack", .{});
                },
            }
        },
    }
}

/// This is called when the parser has reached the end. There are only two valid scenarios:
/// either the stack is empty or there is only one alternation builder on the stack.
/// Otherwise an error is returned.
fn popGroupAtEnd(p: *Parser, cur_concat: u32) !void {
    if (p.stack.items.len > 1) {
        return p.errAt(.group_not_closed, p.unclosedGroupSpan());
    }

    const stack_top = p.stack.pop() orelse {
        // valid state: nothing on the stack, simply wrap up the current concat node as root
        _ = p.finishConcat(cur_concat);
        return;
    };

    switch (stack_top) {
        .concat => |concat| return p.errAt(.group_not_closed, openerSpan(concat.opener)),
        .alt => |cur_alt| {
            // valid state: current concat is a branch of alternation
            const concat_index = p.finishConcat(cur_concat);
            p.alt.appendAssumeCapacity(concat_index);
            _ = p.finishAlt(cur_alt);
        },
    }

    assert(p.stack.items.len == 0);
}

// --- parser funcs ---

const GroupKind = union(enum) {
    flags_only: Ast.Flags,
    group: Ast.Group.Kind,
};

fn parseGroupKind(p: *Parser, open_paren: Span) !GroupKind {
    assert(p.prev() == '(');
    if (!p.eatIf('?')) {
        if (p.capture_info.count == CaptureInfo.max_count) {
            return p.errAt(.group_count_exceeded, open_paren);
        }
        return .{ .group = .{ .numbered = try p.capture_info.addUnnamedCapture() } };
    }

    const quest_span = p.prevSpan();

    if (p.atEnd()) return p.errAt(.group_not_closed, open_paren);
    switch (p.peek().?) {
        'P' => {
            _ = p.eat();
            const c = p.peek() orelse return p.errAt(.group_not_closed, open_paren);
            // unsupported:
            // (?P=name) named backreference
            // (?P>name) recursive call to named group
            if (c != '<') return p.errCurrent(.unsupported_feature);
            _ = p.eat();
            return p.parseNamedGroup(open_paren, true);
        },
        '<' => {
            _ = p.eat();
            const c = p.peek() orelse return p.errAt(.group_not_closed, open_paren);
            // unsupported lookbehind:
            // (?<=re) after text matching re
            // (?<!re) after text not matching
            if (c == '=' or c == '!') return p.errCurrent(.unsupported_feature);
            return p.parseNamedGroup(open_paren, false);
        },
        // unsupported (?'name') named capturing
        '\'' => return p.errCurrent(.unsupported_feature),
        // unsupported lookahead:
        // (?=re) before text matching re
        // (?!re) before text not matching
        '=', '!' => return p.errCurrent(.unsupported_feature),
        // and a bunch other
        '#', '|', '>', '&', '(', 'C', 'R', '0', '+' => return p.errCurrent(.unsupported_feature),
        else => {
            const flags = try p.parseFlags();
            const flag_suffix = p.eat() orelse return p.errAt(.group_not_closed, open_paren);
            if (flag_suffix == ':') return .{ .group = .{ .non_capturing = flags } };
            assert(flag_suffix == ')');
            if (flags.isEmpty()) {
                // We don't allow empty flags, e.g., `(?)`. We instead interpret
                // it as a repetition operator missing its argument like Rust.
                return p.errAt(.repeat_argument_missing, quest_span);
            }
            return .{ .flags_only = flags };
        },
    }
}

fn parseNamedGroup(p: *Parser, open_paren: Span, p_prefix: bool) !GroupKind {
    assert(p.prev() == '<');
    const name_start = p.offset;
    const name_end = b: while (p.eat()) |c| {
        switch (c) {
            '0'...'9', 'a'...'z', 'A'...'Z', '_' => continue,
            '>' => break :b p.offset - 1,
            else => return p.errAt(.group_name_invalid, p.spanFrom(name_start - 1)),
        }
    } else return p.errAt(.group_name_not_closed, p.spanFrom(name_start - 1));
    if ((name_end - name_start) == 0) {
        return p.errAt(.group_name_invalid, p.spanFrom(name_start - 1));
    }

    const capture_name = p.pattern[name_start..name_end];
    const name_span: Span = .{ .start = name_start, .end = name_end };
    if (p.capture_info.count == CaptureInfo.max_count) {
        return p.errAt(.group_count_exceeded, open_paren);
    }
    const result = try p.capture_info.addNamedCapture(capture_name, name_span);
    switch (result) {
        .added => |index| {
            return .{ .group = .{ .named = .{
                .index = index,
                .p_prefix = p_prefix,
            } } };
        },
        .duplicate => |og_span| return p.errWithAuxAt(.group_name_duplicated, name_span, og_span),
    }
}

/// Parses inline flags after `(?`.
/// On success, the next byte must be `:` or `)`.
/// Duplicate flags are rejected, including across `-`.
fn parseFlags(p: *Parser) !Ast.Flags {
    assert(p.prev() == '?');
    var flags: Ast.Flags = .{};
    var flag_spans: [@typeInfo(Ast.Flags.Item).@"enum".field_names.len]?Span = @splat(null);
    var disable_op_last = false;

    while (p.peek()) |c| {
        switch (c) {
            'i', 'm', 's', 'U', 'u', '-' => {
                _ = p.eat();
                const flag = parseFlag(c);
                const i = @backingInt(flag);
                if (flag_spans[i]) |span| {
                    if (flag == .disable_op) {
                        return p.errWithAuxAt(.flag_disable_op_duplicated, p.prevSpan(), span);
                    }
                    return p.errWithAuxAt(.flag_duplicated, p.prevSpan(), span);
                }
                flag_spans[i] = p.prevSpan();
                flags.push(flag);
                disable_op_last = flag == .disable_op;
            },
            ':', ')' => {
                if (disable_op_last) return p.err(.flag_disable_op_dangling);
                break;
            },
            else => return p.errCurrent(.flag_unsupported),
        }
    }
    return flags;
}

fn parseFlag(c: u8) Ast.Flags.Item {
    return switch (c) {
        'i' => .case_insensitive,
        'm' => .multi_line,
        's' => .dot_matches_new_line,
        'U' => .swap_greed,
        'u' => .unicode,
        '-' => .disable_op,
        else => unreachable,
    };
}

fn parseRepetition(
    p: *Parser,
    cur_concat: u32,
    kind: enum { star, plus, question, range },
) !void {
    assert(p.prev() == '*' or p.prev() == '+' or p.prev() == '?' or p.prev() == '{');

    if (p.concat.items[cur_concat..].len == 0) return p.err(.repeat_argument_missing);
    const last_concat_node = &p.concat.items[p.concat.items.len - 1];
    const op_start = p.offset - 1;

    const rep_kind: Ast.Repetition.Kind =
        switch (kind) {
            .question => .zero_or_one,
            .star => .zero_or_more,
            .plus => .one_or_more,
            .range => b: {
                const span_start = p.offset - 1; // asserted to be valid at top of function
                // If a `}` is found, every error below is about the count's format.
                if (std.mem.findScalarPos(u8, p.pattern, p.offset, '}') == null) {
                    const span: Span = .{ .start = span_start, .end = p.pattern.len };
                    return p.errAt(.repeat_count_not_closed, span);
                }
                const min = try p.parseDecimal();
                if (p.eatIf('}')) break :b .{ .exactly = min.value };
                if (!p.eatIf(',')) return p.errAt(.repeat_count_format_invalid, p.spanFrom(span_start));
                if (p.eatIf('}')) break :b .{ .at_least = min.value };
                const max = try p.parseDecimal();
                if (max.value < min.value) return p.errWithAuxAt(.repeat_size_invalid, max.span, min.span);
                if (!p.eatIf('}')) return p.errAt(.repeat_count_format_invalid, p.spanFrom(span_start));
                break :b .{ .between = .{ .min = min.value, .max = max.value } };
            },
        };
    const has_lazy_suffix = p.eatIf('?');
    // A repetition of repetition, as in `a**`, is rejected; use groups to nest repetitions.
    // A repeated flags group, as in `(?i)*`, does nothing.
    switch (p.nodes.items[last_concat_node.*]) {
        .repetition, .set_flags => return p.errAt(.repeat_argument_invalid, p.spanFrom(op_start)),
        else => {},
    }
    const repeat_node = p.addNode(.{
        .repetition = .{
            .kind = rep_kind,
            .lazy_suffix = has_lazy_suffix,
            .node = last_concat_node.*,
        },
    });
    last_concat_node.* = repeat_node;
}

fn parseDecimal(p: *Parser) !struct { value: u16, span: Span } {
    var pos = p.offset;
    while (pos < p.pattern.len) : (pos += 1) {
        const ch = p.pattern[pos];
        if (ch < '0' or ch > '9') break;
    }
    if (pos == p.offset) return p.errCurrent(.repeat_count_empty);

    // `val` is at most `max_repeat` (a u16) before each digit, and `val * 10 + c`
    // can exceed maxInt(u16) before the check below.
    var val: u32 = 0;
    for (p.pattern[p.offset..pos]) |c| {
        val = val * 10 + c - '0';
        if (val > p.options.max_repeat) {
            return p.errAt(.repeat_size_invalid, .{ .start = p.offset, .end = pos });
        }
    }
    const span: Span = .{ .start = p.offset, .end = pos };
    p.offset = pos;
    return .{ .value = @intCast(val), .span = span };
}

fn parseClassItem(p: *Parser, c: u8) !Class.Item {
    return switch (c) {
        '\\' => try p.parseEscapeInClass(),
        else => .{ .literal = try p.parseLiteral(c) },
    };
}

fn unwrapItemToLiteral(p: *Parser, item: Class.Item, span: Span) !Ast.Literal {
    return switch (item) {
        .literal => |lit| lit,
        else => p.errAt(.class_range_invalid, span),
    };
}

fn parseClass(p: *Parser) !Node {
    assert(p.prev() == '[');
    const class_start = p.class_items.items.len;
    var last_item_span: Span = undefined;
    const cls_span_start = p.offset - 1; // asserted p.prev() == '['
    const cls_negated = p.eatIf('^');
    while (p.eat()) |c| {
        const class_len = p.class_items.items[class_start..].len;
        if (c == ']' and class_len > 0) break;
        var item_span_start = p.offset - 1;
        const item: Class.Item = item: {
            if (c == '-') {
                // Range item, unless `-` is first, last, or follows a range as in `[a-c-e]`.
                if (class_len == 0 or p.peek() == null or p.peek().? == ']' or
                    p.class_items.getLast() == .range)
                {
                    break :item .{ .literal = .verbatim('-') };
                }
                const top = p.class_items.pop().?;
                const from_lit = try p.unwrapItemToLiteral(top, last_item_span);
                const to_char = p.eat() orelse return p.errAt(.class_not_closed, p.spanFrom(cls_span_start));
                const to_item_span_start = p.offset - 1;
                const to_item = try p.parseClassItem(to_char);
                const to_item_span = p.spanFrom(to_item_span_start);
                const to_lit = try p.unwrapItemToLiteral(to_item, to_item_span);
                if (from_lit.char > to_lit.char) return p.errWithAuxAt(.class_range_invalid, to_item_span, last_item_span);
                item_span_start = last_item_span.start; // set `item_span_start` to start of `from_lit`
                break :item .{ .range = .{ .from = from_lit, .to = to_lit } };
            } else if (c == '[' and p.eatIf(':')) {
                // ASCII class (POSIX class) item
                const negated = p.eatIf('^');
                const start = p.offset;
                const end = while (p.eat()) |cur| {
                    if (cur == ':') break p.offset - 1;
                } else return p.errAt(.class_not_closed, p.spanFrom(cls_span_start));
                if (!p.eatIf(']')) return p.errAt(.class_ascii_invalid, p.spanFrom(item_span_start));
                const name = p.pattern[start..end];
                const kind = Class.Ascii.Kind.fromName(name) orelse
                    return p.errAt(.class_ascii_invalid, p.spanFrom(item_span_start));
                break :item .{ .ascii = .{ .kind = kind, .negated = negated } };
            } else {
                break :item try p.parseClassItem(c);
            }
        };

        p.class_items.appendAssumeCapacity(item);
        last_item_span = .{ .start = item_span_start, .end = p.offset };
    } else return p.errAt(.class_not_closed, p.spanFrom(cls_span_start));

    return .{ .class = .{
        .start = @intCast(class_start),
        .len = @intCast(p.class_items.items.len - class_start),
        .negated = cls_negated,
    } };
}

fn parseEscape(p: *Parser) !Node {
    assert(p.prev() == '\\');
    const c = p.eat() orelse return p.err(.escape_at_eof);
    if (parseClassPerl(c)) |perl| return .{ .class_perl = perl };
    if (parseAssertion(c)) |asrt| return .{ .assertion = asrt };
    if (try p.parseEscapeLiteral(c)) |lit| return .{ .literal = lit };
    return p.err(.escape_invalid);
}

fn parseEscapeInClass(p: *Parser) !Class.Item {
    assert(p.prev() == '\\');
    const c = p.eat() orelse return p.err(.escape_at_eof);
    if (parseClassPerl(c)) |perl| return .{ .perl = perl };
    if (try p.parseEscapeLiteral(c)) |lit| return .{ .literal = lit };
    return p.err(.escape_invalid);
}

fn parseCStyleEscape(c: u8) u8 {
    return switch (c) {
        'a' => '\x07',
        'f' => '\x0C',
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'v' => '\x0B',
        else => unreachable,
    };
}

fn parseHex(p: *Parser) !Ast.Literal {
    assert(p.prev() == 'x');
    const c = p.peek() orelse return p.err(.escape_at_eof);
    if (c == '{') {
        _ = p.eat();
        const end = std.mem.findScalarPos(u8, p.pattern, p.offset, '}') orelse
            return p.errCurrent(.escape_hex_brace_not_closed);
        const value = try p.parseHexValue(end);
        p.offset += 1; // consume '}'
        return .{ .char = value, .spelling = .hex_brace };
    } else {
        const end = p.offset + 2;
        if (end > p.pattern.len)
            return p.errAt(.escape_hex_value_invalid, .{ .start = p.offset, .end = p.pattern.len });
        const value = try p.parseHexValue(end);
        assert(value <= 0xFF);
        return .{ .char = value, .spelling = .hex };
    }
}

/// Parses hex digits from the current cursor up to `end_pos`.
/// On success, the cursor is advanced to `end_pos`.
fn parseHexValue(p: *Parser, end_pos: usize) !u21 {
    const span: Span = .{ .start = p.offset, .end = end_pos };
    if (span.start == span.end) return p.errAt(.escape_hex_value_invalid, span);
    // value is at most 0x10FFFF before each digit, so `value * 16 + 15` fits into u32.
    var value: u32 = 0;
    for (p.pattern[p.offset..end_pos]) |c| {
        p.offset += 1;
        const d = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return p.err(.escape_hex_digit_invalid),
        };
        value = value * 16 + d;
        if (value > 0x10FFFF) return p.errAt(.escape_hex_value_invalid, span);
    }
    const scalar: u21 = @intCast(value);
    if (!std_unicode.utf8ValidCodepoint(scalar)) return p.errAt(.escape_hex_value_invalid, span);
    return scalar;
}

fn parseEscapeLiteral(p: *Parser, c: u8) !?Ast.Literal {
    return switch (c) {
        'a', 'f', 'n', 'r', 't', 'v' => .{ .char = parseCStyleEscape(c), .spelling = .c_style },
        'x' => try p.parseHex(),
        // `\<` and `\>` stay reserved for word boundary assertions.
        '<', '>' => null,
        else => if (std.ascii.isAscii(c) and !std.ascii.isAlphanumeric(c))
            .{ .char = c, .spelling = .escaped }
        else
            null,
    };
}

fn parseAssertion(c: u8) ?Ast.Assertion {
    return switch (c) {
        'A' => .start_text,
        'z' => .end_text,
        'b' => .word_boundary,
        'B' => .not_word_boundary,
        else => null,
    };
}

fn parseClassPerl(c: u8) ?Class.Perl {
    return switch (c) {
        'd' => .{ .kind = .digit, .negated = false },
        'D' => .{ .kind = .digit, .negated = true },
        'w' => .{ .kind = .word, .negated = false },
        'W' => .{ .kind = .word, .negated = true },
        's' => .{ .kind = .space, .negated = false },
        'S' => .{ .kind = .space, .negated = true },
        else => null,
    };
}

fn parseLiteral(p: *Parser, first_byte: u8) !Ast.Literal {
    // Most pattern bytes are ASCII, which needs no UTF-8 decoding.
    if (std.ascii.isAscii(first_byte)) return .verbatim(first_byte);
    const len = std_unicode.utf8ByteSequenceLength(first_byte) catch
        return p.err(.utf8_codepoint_invalid);
    assert(len > 1);

    const start = p.offset - 1;
    const end = start + len;
    if (end > p.pattern.len) {
        return p.errAt(.utf8_codepoint_invalid, .{ .start = start, .end = p.pattern.len });
    }

    const bytes = p.pattern[start..end];
    const decoded = (switch (len) {
        2 => std_unicode.utf8Decode2(bytes[0..2].*),
        3 => std_unicode.utf8Decode3(bytes[0..3].*),
        4 => std_unicode.utf8Decode4(bytes[0..4].*),
        else => unreachable,
    }) catch return p.errAt(.utf8_codepoint_invalid, .{ .start = start, .end = end });
    p.offset = end;
    return .verbatim(decoded);
}

// --- errors ---

fn errAt(p: *Parser, tag: Diagnostics.ParseError, span: Span) error{Parse} {
    return p.errWithAuxAt(tag, span, null);
}

fn errWithAuxAt(p: *Parser, tag: Diagnostics.ParseError, span: Span, aux_span: ?Span) error{Parse} {
    assert(span.isValidFor(p.pattern.len));
    if (aux_span) |as| assert(as.isValidFor(p.pattern.len));
    if (p.options.diag) |diagnostics| {
        diagnostics.* = Diagnostics.fromParse(tag, span, aux_span);
    }
    return error.Parse;
}

fn err(p: *Parser, tag: Diagnostics.ParseError) error{Parse} {
    return p.errAt(tag, p.prevSpan());
}

fn prevSpan(p: *Parser) Span {
    const end = p.offset;
    const start = if (end == 0) 0 else end - 1;
    return .{ .start = start, .end = end };
}

fn errCurrent(p: *Parser, tag: Diagnostics.ParseError) error{Parse} {
    const start = p.offset;
    const end = if (start < p.pattern.len) start + 1 else start;
    return p.errAt(tag, .{ .start = start, .end = end });
}

fn spanFrom(p: *Parser, start: usize) Span {
    return .{ .start = start, .end = p.offset };
}

fn openerSpan(opener: u32) Span {
    return .{ .start = opener, .end = opener + 1 };
}

fn unclosedGroupSpan(p: *Parser) Span {
    var i = p.stack.items.len;
    while (i > 0) {
        i -= 1;
        switch (p.stack.items[i]) {
            .concat => |concat| return openerSpan(concat.opener),
            .alt => {},
        }
    }
    panic("unclosedGroupSpan: missing concat frame on parser stack", .{});
}

// --- string iteration helpers ---

fn atEnd(p: *Parser) bool {
    return p.offset >= p.pattern.len;
}

fn peek(p: *Parser) ?u8 {
    if (p.atEnd()) return null;
    return p.pattern[p.offset];
}

fn eat(p: *Parser) ?u8 {
    if (p.atEnd()) return null;
    const c = p.pattern[p.offset];
    p.offset += 1;
    return c;
}

fn eatIf(p: *Parser, target: u8) bool {
    const c = p.peek() orelse return false;
    if (c == target) {
        p.offset += 1;
        return true;
    }
    return false;
}

/// Only used for internal invariants.
fn prev(p: *Parser) u8 {
    return p.pattern[p.offset - 1];
}

const testing = std.testing;

fn expectParseOk(gpa: Allocator, pattern: []const u8, expected: []const u8) !void {
    var diagnostics: Diagnostics = undefined;
    var saw_parse_error = false;
    var actual: ?[]const u8 = null;
    errdefer {
        std.debug.print(
            "\npattern: {s}\nexpected: {any}\n",
            .{ pattern, expected },
        );
        if (actual) |value| {
            std.debug.print("actual:   {any}\n", .{value});
        }
        if (saw_parse_error) {
            std.debug.print("diagnostic: {any}\n", .{diagnostics});
        }
    }

    var parser: Parser = .init(gpa, pattern, .{ .diag = &diagnostics });
    var ast = parser.parse() catch |parse_err| {
        saw_parse_error = true;
        return parse_err;
    };
    defer ast.deinit();
    var buffer: [256]u8 = undefined;
    actual = try std.fmt.bufPrint(&buffer, "{f}", .{ast});
    try testing.expectEqualStrings(expected, actual.?);
}

fn expectParseError(
    gpa: Allocator,
    pattern: []const u8,
    expected: struct {
        err: Diagnostics.ParseError,
        span: Span,
        aux_span: ?Span = null,
    },
) !void {
    var diagnostics: Diagnostics = undefined;
    var saw_parse_error = false;
    errdefer {
        std.debug.print(
            "\npattern: {s}\nexpected: err={s} span={any} aux={any}\n",
            .{ pattern, @tagName(expected.err), expected.span, expected.aux_span },
        );
        if (saw_parse_error) {
            std.debug.print("actual:   {any}\n", .{diagnostics});
        } else {
            std.debug.print("actual:   parse did not return error.Parse\n", .{});
        }
    }

    var parser: Parser = .init(gpa, pattern, .{ .diag = &diagnostics });
    var mb_ast = parser.parse() catch |parse_err| switch (parse_err) {
        error.Parse => b: {
            saw_parse_error = true;
            break :b null;
        },
        error.OutOfMemory => |oom| return oom,
    };
    if (mb_ast) |*ast| {
        ast.deinit();
        return error.TestExpectedError;
    }
    switch (diagnostics) {
        .parse => |diag| {
            try testing.expect(diag.span.isValidFor(pattern.len));
            if (diag.aux_span) |aux_span| {
                try testing.expect(aux_span.isValidFor(pattern.len));
            }
            try testing.expectEqual(expected.err, diag.err);
            try testing.expectEqual(expected.span, diag.span);
            try testing.expectEqual(expected.aux_span, diag.aux_span);
        },
        .compile => return error.TestUnexpectedResult,
    }
}

test "parse to string round trip" {
    const gpa = testing.allocator;

    const patterns = &[_][]const u8{
        // empty pattern
        "",

        // group & alternation
        "a(b|c|\\d)",
        "a(?:b|c)",
        "a(?iU-sm:b|c)",
        "a(?iu:b|c)",
        "a(bc(?U-sm)de)",
        "(?P<name>a)",
        "(?<name>a)",
        "a(?P<first>b|c)(?<second>\\d)",
        "\\d|a|\\s",
        "a|", // empty alt
        "|a",

        // atom & concat
        "ab.\\d\\D\\w\\W\\s\\S", // perl class
        "[abc][a-z][^a-z][a\\-z][\\d\\D\\w\\W\\s\\S]",
        "a[\\]]b",
        "a[^\\]b]c",
        "\\\\\\.\\[\\]\\.\\+\\*\\?\\(\\)\\{\\}\\^\\$\\^\\&\\-\\~", // meta
        "\\|\\/\\:\\@\\!\\;\\ \\_", // other ASCII non-alphanumerics
        "\\x41\\x0a", // hex literal
        "\\x{1f600}", // hex literal with brace
        "aはb", // unicode literal

        // character class
        "a[]]b_&&_a[\\]]b",
        "a[-]b_&&_a[c-]_&&_[-c]_&&_a[\\-]b_&&_a[^-]",
        "[a-c-e]",
        "a[^]b]c_&_a[^\\]b]c",
        "a[[:alpha:]]",
        "b[[:^alnum:]]",

        // repetition
        "(a|b)?c*d+",
        "(a|b)??c*?d+?",
        "(a|b|c){5}|(a|b|c){5}?",
        "(a|b|c){5,}|(a|b|c){5,}",
        "(a|b|c){5,10}|(a|b|c){5,10}",

        // assertions
        "^re$",
        "\\A\\z",
        "\\b\\B",
    };

    for (patterns) |pattern| {
        try expectParseOk(gpa, pattern, pattern);
    }
    // Any number of digits, as in Go and Rust.
    try expectParseOk(gpa, "\\x{000000041}", "\\x{41}");
}

test "parse to []byte round trip" {
    const gpa = testing.allocator;

    const cases = &[_]struct {
        pattern: []const u8,
        expected: []const u8,
    }{
        .{
            .pattern = "\\a\\f\\t\\n\\r\\v",
            .expected = &[_]u8{ '\x07', '\x0C', '\t', '\n', '\r', '\x0B' },
        },
    };
    for (cases) |tc| {
        try expectParseOk(gpa, tc.pattern, tc.expected);
    }
}

test "group count" {
    const gpa = testing.allocator;

    var parser: Parser = .init(gpa, "(?:a)(b)(?P<c>d)(?<e>f)", .{});
    var ast = try parser.parse();
    defer ast.deinit();

    try testing.expectEqual(@as(u16, 4), ast.capture_info.count);
}

test "parsing stays within the reserved list capacity" {
    // `appendAssumeCapacity` asserts on overflow, so a change that adds list items
    // without updating `Capacity` fails here. Repeated, these shapes reach the bounds:
    // `(|)` with a trailing `|` for nodes, `|` for indices and alt, `|(` for stack, and
    // `a` for concat, and `[a` before its error for class items.
    const gpa = testing.allocator;
    const shapes = [_][]const u8{
        "(|)",  "|",      "|(", "a",    "a*",           "()",
        "(?i)", "(?:a|)", "[a", "[\\]", "[[:alpha:]a]", "\\d",
    };
    const suffixes = [_][]const u8{ "", "|" };
    const depths = [_]u32{ (Options{}).max_nest_depth, 3 };
    var pattern: std.ArrayList(u8) = .empty;
    defer pattern.deinit(gpa);
    for (shapes) |shape| {
        for (suffixes) |suffix| {
            pattern.clearRetainingCapacity();
            for (0..20) |_| try pattern.appendSlice(gpa, shape);
            try pattern.appendSlice(gpa, suffix);
            for (depths) |depth| {
                var parser: Parser = .init(gpa, pattern.items, .{ .max_nest_depth = depth });
                var ast = parser.parse() catch |e| {
                    try testing.expectEqual(error.Parse, e);
                    continue;
                };
                ast.deinit();
            }
        }
    }
}

test "patterns longer than max_pattern_len are rejected before they are read" {
    // Only the length is checked, so a slice longer than its memory stands in for a
    // pattern of 4 MiB.
    const byte: u8 = 'a';
    const pattern = @as([*]const u8, @ptrCast(&byte))[0 .. max_pattern_len + 1];
    var diagnostics: Diagnostics = undefined;
    var parser: Parser = .init(testing.allocator, pattern, .{ .diag = &diagnostics });
    try testing.expectError(error.Parse, parser.parse());
    try testing.expectEqual(.pattern_length_exceeded, diagnostics.parse.err);
    const excess: Span = .{ .start = max_pattern_len, .end = max_pattern_len + 1 };
    try testing.expectEqual(excess, diagnostics.parse.span);
}

test "parse errors" {
    const gpa = testing.allocator;

    const test_cases = &[_]struct {
        pattern: []const u8,
        tag: Diagnostics.ParseError,
        start: usize,
        end: usize,
        aux_span: ?Span = null,
    }{
        .{
            .pattern = "a|b\\", // trailing backslash
            .tag = .escape_at_eof,
            .start = 3,
            .end = 4,
        },
        .{
            .pattern = "*",
            .tag = .repeat_argument_missing,
            .start = 0,
            .end = 1,
        },
        .{
            .pattern = "a*{2}?",
            .tag = .repeat_argument_invalid,
            .start = 2,
            .end = 6,
        },
        .{
            .pattern = "a(?i)*",
            .tag = .repeat_argument_invalid,
            .start = 5,
            .end = 6,
        },
        .{
            .pattern = "a{,}",
            .tag = .repeat_count_empty,
            .start = 2,
            .end = 3,
        },
        .{
            .pattern = "a{",
            .tag = .repeat_count_not_closed,
            .start = 1,
            .end = 2,
        },
        .{
            .pattern = "a{5",
            .tag = .repeat_count_not_closed,
            .start = 1,
            .end = 3,
        },
        .{
            .pattern = "a{5,",
            .tag = .repeat_count_not_closed,
            .start = 1,
            .end = 4,
        },
        .{
            .pattern = "a{5.0}",
            .tag = .repeat_count_format_invalid,
            .start = 1,
            .end = 3,
        },
        .{
            .pattern = "a{1001}",
            .tag = .repeat_size_invalid,
            .start = 2,
            .end = 6,
        },
        .{
            .pattern = "a{5,3}",
            .tag = .repeat_size_invalid,
            .start = 4,
            .end = 5,
            .aux_span = .{ .start = 2, .end = 3 },
        },
        .{
            .pattern = "\\Z0B",
            .tag = .escape_invalid,
            .start = 1,
            .end = 2,
        },
        .{
            .pattern = "\\<",
            .tag = .escape_invalid,
            .start = 1,
            .end = 2,
        },
        .{
            .pattern = "\\xZZ",
            .tag = .escape_hex_digit_invalid,
            .start = 2,
            .end = 3,
        },
        .{
            .pattern = "\\x1",
            .tag = .escape_hex_value_invalid,
            .start = 2,
            .end = 3,
        },
        .{
            .pattern = "\\x{1Z}",
            .tag = .escape_hex_digit_invalid,
            .start = 4,
            .end = 5,
        },
        .{
            .pattern = "\\x{}",
            .tag = .escape_hex_value_invalid,
            .start = 3,
            .end = 3,
        },
        .{
            .pattern = "\\x{FFFFFFF}",
            .tag = .escape_hex_value_invalid,
            .start = 3,
            .end = 10,
        },
        .{
            .pattern = "\\x{110000}",
            .tag = .escape_hex_value_invalid,
            .start = 3,
            .end = 9,
        },
        .{
            // Would wrap to `A` in a u21.
            .pattern = "\\x{200041}",
            .tag = .escape_hex_value_invalid,
            .start = 3,
            .end = 9,
        },
        .{
            .pattern = "\\x{D800}",
            .tag = .escape_hex_value_invalid,
            .start = 3,
            .end = 7,
        },
        .{
            .pattern = "\\x{1",
            .tag = .escape_hex_brace_not_closed,
            .start = 3,
            .end = 4,
        },
        .{
            .pattern = "[",
            .tag = .class_not_closed,
            .start = 0,
            .end = 1,
        },
        .{
            .pattern = "[^a",
            .tag = .class_not_closed,
            .start = 0,
            .end = 3,
        },
        .{
            .pattern = "[a-",
            .tag = .class_not_closed,
            .start = 0,
            .end = 3,
        },
        .{
            .pattern = "[[:alpha",
            .tag = .class_not_closed,
            .start = 0,
            .end = 8,
        },
        .{
            .pattern = ")",
            .tag = .group_close_unexpected,
            .start = 0,
            .end = 1,
        },
        .{
            .pattern = "(",
            .tag = .group_not_closed,
            .start = 0,
            .end = 1,
        },
        .{
            .pattern = "(?",
            .tag = .group_not_closed,
            .start = 0,
            .end = 1,
        },
        .{
            .pattern = "(ab",
            .tag = .group_not_closed,
            .start = 0,
            .end = 1,
        },
        .{
            .pattern = "a(b|c",
            .tag = .group_not_closed,
            .start = 1,
            .end = 2,
        },
        .{
            .pattern = "(?:",
            .tag = .group_not_closed,
            .start = 0,
            .end = 1,
        },
        .{
            .pattern = "(?:ab",
            .tag = .group_not_closed,
            .start = 0,
            .end = 1,
        },
        .{
            .pattern = "(?i",
            .tag = .group_not_closed,
            .start = 0,
            .end = 1,
        },
        .{
            .pattern = "(?<first>b|c)and(?P<first>\\d)",
            .tag = .group_name_duplicated,
            .start = 20,
            .end = 25,
            .aux_span = .{ .start = 3, .end = 8 },
        },
        .{
            .pattern = "(?-)",
            .tag = .flag_disable_op_dangling,
            .start = 2,
            .end = 3,
        },
        .{
            .pattern = "(?i-)",
            .tag = .flag_disable_op_dangling,
            .start = 3,
            .end = 4,
        },
        .{
            .pattern = "(?i--s)",
            .tag = .flag_disable_op_duplicated,
            .start = 4,
            .end = 5,
            .aux_span = .{ .start = 3, .end = 4 },
        },
        .{
            .pattern = "(?ii)",
            .tag = .flag_duplicated,
            .start = 3,
            .end = 4,
            .aux_span = .{ .start = 2, .end = 3 },
        },
        .{
            .pattern = "(?i-i)",
            .tag = .flag_duplicated,
            .start = 4,
            .end = 5,
            .aux_span = .{ .start = 2, .end = 3 },
        },
        .{
            .pattern = "(?imx)",
            .tag = .flag_unsupported,
            .start = 4,
            .end = 5,
        },
        .{
            .pattern = "(?-1)",
            .tag = .flag_unsupported,
            .start = 3,
            .end = 4,
        },
        .{
            .pattern = "(?<>)",
            .tag = .group_name_invalid,
            .start = 2,
            .end = 4,
        },
        .{
            .pattern = "(?P<>)",
            .tag = .group_name_invalid,
            .start = 3,
            .end = 5,
        },
        .{
            .pattern = "(?<na-me>)",
            .tag = .group_name_invalid,
            .start = 2,
            .end = 6,
        },
        .{
            .pattern = "(?P<na-me>)",
            .tag = .group_name_invalid,
            .start = 3,
            .end = 7,
        },
        .{
            .pattern = "(?<name",
            .tag = .group_name_not_closed,
            .start = 2,
            .end = 7,
        },
        .{
            .pattern = "(?P<name",
            .tag = .group_name_not_closed,
            .start = 3,
            .end = 8,
        },
        .{
            .pattern = "[z-a]",
            .tag = .class_range_invalid,
            .start = 3,
            .end = 4,
            .aux_span = .{ .start = 1, .end = 2 },
        },
        .{
            .pattern = "[a-\\d]",
            .tag = .class_range_invalid,
            .start = 3,
            .end = 5,
        },
        .{
            .pattern = "[[:alpaca:]]",
            .tag = .class_ascii_invalid,
            .start = 1,
            .end = 11,
        },
        .{
            // compatibility decision: `\b` is assertion-only, not class item.
            .pattern = "[\\b]",
            .tag = .escape_invalid,
            .start = 2,
            .end = 3,
        },
    };

    for (test_cases) |tc| {
        try expectParseError(gpa, tc.pattern, .{
            .err = tc.tag,
            .span = .{ .start = tc.start, .end = tc.end },
            .aux_span = tc.aux_span,
        });
    }
}

test "parse errors for invalid utf8 literals" {
    const gpa = testing.allocator;

    const test_cases = &[_]struct {
        pattern: []const u8,
        start: usize,
        end: usize,
    }{
        .{
            .pattern = &[_]u8{ 0xE2, '(', 0xA1 },
            .start = 0,
            .end = 3,
        },
        .{
            .pattern = &[_]u8{ 0xF0, 0x9F, 0x92 },
            .start = 0,
            .end = 3,
        },
        .{
            .pattern = &[_]u8{ '[', 0xE2, '(', 0xA1, ']' },
            .start = 1,
            .end = 4,
        },
    };

    for (test_cases) |tc| {
        try expectParseError(gpa, tc.pattern, .{
            .err = .utf8_codepoint_invalid,
            .span = .{ .start = tc.start, .end = tc.end },
        });
    }
}

test "parse errors for unsupported group syntax" {
    const gpa = testing.allocator;

    const test_cases = &[_]struct {
        pattern: []const u8,
        start: usize,
        end: usize,
    }{
        .{ .pattern = "(?=a)", .start = 2, .end = 3 },
        .{ .pattern = "(?!a)", .start = 2, .end = 3 },
        .{ .pattern = "(?<=a)", .start = 3, .end = 4 },
        .{ .pattern = "(?<!a)", .start = 3, .end = 4 },
        .{ .pattern = "(?'name'a)", .start = 2, .end = 3 },
        .{ .pattern = "(?#comment)", .start = 2, .end = 3 },
        .{ .pattern = "(?|a|b)", .start = 2, .end = 3 },
        .{ .pattern = "(?>a)", .start = 2, .end = 3 },
        .{ .pattern = "(?R)", .start = 2, .end = 3 },
        .{ .pattern = "(?0)", .start = 2, .end = 3 },
        .{ .pattern = "(?&name)", .start = 2, .end = 3 },
        .{ .pattern = "(?(cond)a|b)", .start = 2, .end = 3 },
        .{ .pattern = "(?C)", .start = 2, .end = 3 },
        .{ .pattern = "(?+1)", .start = 2, .end = 3 },
        .{ .pattern = "(?P=name)", .start = 3, .end = 4 },
        .{ .pattern = "(?P>name)", .start = 3, .end = 4 },
    };

    for (test_cases) |tc| {
        try expectParseError(gpa, tc.pattern, .{
            .err = .unsupported_feature,
            .span = .{ .start = tc.start, .end = tc.end },
        });
    }
}

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const ArrayList = std.ArrayList;
const hash_map = std.hash_map;
const std_unicode = std.unicode;

const Ast = @import("Ast.zig");
const Node = Ast.Node;
const Class = Ast.Class;
const NodeList = ArrayList(Node.Index);
const CaptureInfo = @import("CaptureInfo.zig");
const errors = @import("errors.zig");
const Diagnostics = errors.Diagnostics;
const Span = errors.Span;

const assert = std.debug.assert;
const panic = std.debug.panic;
