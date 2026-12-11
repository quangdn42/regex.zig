//! PikeVm engine implementation for Thompson-style NFA programs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const Program = @import("../Program.zig");
const CaptureInfo = @import("../CaptureInfo.zig");
const StateId = Program.StateId;
const Offset = Program.Offset;
const types = @import("../types.zig");
const assertion = @import("assertion.zig");
const GenerationSet = @import("generation_set.zig").GenerationSet;
const SearchMode = @import("../Engine.zig").SearchMode;
const Input = types.Input;

const Vm = @This();

prog: *const Program,
current_states: ThreadList,
next_states: ThreadList,
visited_epsilons: GenerationSet(u32),
scratch_slots: []?Offset,
stack: EpsilonStack,
/// The one allocation holding every buffer above, carved by a `FixedBufferAllocator`.
buffer: []align(@alignOf(StateId)) u8,
gpa: Allocator,

pub fn init(gpa: Allocator, prog: *const Program) error{ OutOfMemory, ProgramTooLarge }!Vm {
    const state_count: u32 = @intCast(prog.states.len);
    const slot_count: u32 = @as(u32, prog.capture_info.count) * 2;

    // Every buffer holds items aligned like `StateId`, so they pack without padding and
    // this sum is exactly what the inits below take. Counts fit u32, slots fit u17 and
    // items take at most 2^4 bytes, so the sum stays below 2^55.
    comptime {
        assert(@bitSizeOf(@FieldType(CaptureInfo, "count")) <= 16);
        for ([_]type{ StateId, ?Offset, u32, EpsilonStack.Frame }) |T| {
            assert(@alignOf(T) == @alignOf(StateId));
            assert(@sizeOf(T) <= 1 << 4);
        }
    }
    const bytes = bytes: {
        const states: u64 = state_count;
        const matchers: u64 = prog.matcher_count;
        const slots: u64 = slot_count;
        const thread_list = matchers * @sizeOf(StateId) +
            matchers * slots * @sizeOf(?Offset);
        break :bytes 2 * thread_list +
            states * (@sizeOf(u32) + @sizeOf(EpsilonStack.Frame)) +
            slots * @sizeOf(?Offset);
    };
    // Need to be small enough for 32-bit targets.
    if (bytes > std.math.maxInt(u32)) return error.ProgramTooLarge;

    const buffer = try gpa.alignedAlloc(u8, .of(StateId), @intCast(bytes));
    // The buffer fits exactly what the inits take, so an allocation failing from it is a
    // bug in `bytes`, not a lack of memory.
    errdefer unreachable;
    var fba: std.heap.FixedBufferAllocator = .init(buffer);
    const a = fba.allocator();

    const vm: Vm = .{
        .prog = prog,
        .current_states = try .init(a, prog.matcher_count, slot_count),
        .next_states = try .init(a, prog.matcher_count, slot_count),
        .visited_epsilons = try .init(a, state_count),
        .stack = try .init(a, state_count),
        .scratch_slots = try initSlots(a, slot_count),
        .buffer = buffer,
        .gpa = gpa,
    };
    assert(fba.end_index == buffer.len);
    return vm;
}

pub fn deinit(vm: *Vm) void {
    vm.gpa.free(vm.buffer);
}

/// The main matching loop.
/// Performs capture slot work according to the given `mode` and returns the
/// according value for the left-most match.
pub fn search(vm: *Vm, comptime mode: SearchMode, input: Input) ?mode.Result() {
    vm.current_states.clear();
    vm.next_states.clear();
    vm.visited_epsilons.clear();
    @memset(vm.scratchSlots(mode), null);

    const prefix = vm.prog.prefix;
    // The last offset to seed a thread at. Assertions see the whole haystack, so an
    // anchored program matches only at offset 0, even in a window.
    var last_seed = if (prefix.anchored) 0 else if (input.anchored) input.start else input.end;

    var match_result: ?mode.Result() = null;
    var at = input.start;
    while (true) : (at += 1) {
        assert(at <= input.end);
        if (vm.next_states.len == 0) {
            // No thread is alive, so the next match begins at a seed offset, one holding
            // the prefix byte if there is one.
            if (at > last_seed) break;
            if (prefix.byte) |byte| {
                const seeds = input.haystack[at..@min(last_seed + 1, input.end)];
                at += std.mem.findScalar(u8, seeds, byte) orelse break;
                // The visits were made at an earlier offset, where assertions may differ,
                // and reached no matcher.
                vm.visited_epsilons.clear();
            }
        }
        if (at <= last_seed) {
            assert(match_result == null);
            vm.seedStartState(mode, @intCast(at), input);
        }
        if (at == input.end) break;

        // The step and the seed after it share one visited set, in priority order.
        vm.visited_epsilons.clear();
        // A seed can fail its assertions and leave no thread to step.
        if (vm.next_states.len == 0) continue;
        if (vm.step(mode, input.haystack[at], @intCast(at), input)) |slots| {
            match_result = vm.matchValue(mode, input, slots);
            if (mode == .presence) return match_result;
            // Threads seeded later have lower priority, so only running threads can
            // replace this match.
            last_seed = at;
        }
    }
    if (vm.hasMatch(mode)) |slots| {
        match_result = vm.matchValue(mode, input, slots);
    }

    return match_result;
}

fn scratchSlots(vm: *Vm, comptime mode: SearchMode) []?Offset {
    return switch (mode) {
        .presence => vm.scratch_slots[0..0],
        .span => vm.scratch_slots[0..2],
        .captures => vm.scratch_slots,
    };
}

fn seedStartState(vm: *Vm, comptime mode: SearchMode, at: Offset, input: Input) void {
    vm.epsilonClosure(mode, 0, at, input, vm.scratchSlots(mode), .kept);
}

/// Returns the capture slot row for a match state already present in next_states.
fn hasMatch(vm: *Vm, comptime mode: SearchMode) ?[]const ?Offset {
    for (vm.next_states.slice(), 0..) |id, i| {
        switch (vm.prog.states[id]) {
            .match => return vm.next_states.slotsFor(mode, i),
            else => {},
        }
    }
    return null;
}

fn matchValue(vm: *Vm, comptime mode: SearchMode, input: Input, slots: []const ?Offset) mode.Result() {
    switch (mode) {
        .presence => return,
        .span => {
            assert(slots.len == 2);
            const start = slots[0].?;
            const end = slots[1].?;
            assert(start >= input.start and end <= input.end);
            return .{ .start = start, .end = end };
        },
        .captures => {
            assert(slots.len == vm.scratch_slots.len);
            // A candidate can be kept while higher-priority threads continue.
            // Snapshot it before thread-list slot storage is reused.
            @memcpy(vm.scratch_slots, slots);
            return .{ .slots = vm.scratch_slots, .info = &vm.prog.capture_info };
        },
    }
}

/// Follows epsilon transitions from `start`, writing capture offsets into `slots` and
/// adding each matcher reached to `next_states` with a copy of `slots`.
///
/// A capture write is undone when a pending path needs the old value, and also when the
/// caller's slots are `.kept`, like the scratch row every seed starts from. A step's slots
/// are `.dropped`: nothing reads that row again.
fn epsilonClosure(
    vm: *Vm,
    comptime mode: SearchMode,
    start: StateId,
    at: Offset,
    input: Input,
    slots: []?Offset,
    comptime caller_slots: enum { kept, dropped },
) void {
    assert(vm.stack.isEmpty());
    var id = start;
    next_path: while (true) {
        // Within a step, only explore the first visit to a state.
        while (vm.visited_epsilons.add(id)) {
            switch (vm.prog.states[id]) {
                .fail => break,
                .byte_range, .sparse, .match => {
                    vm.next_states.add(mode, id, slots);
                    break;
                },
                .empty => |s| {
                    id = s.out;
                },
                .assert => |s| {
                    const success = assertion.assert(s.pred, input.haystack, at);
                    if (success) id = s.out else break;
                },
                .capture => |s| {
                    id = s.out;
                    switch (mode) {
                        .presence => {},
                        .span, .captures => {
                            if (mode == .span and s.slot >= 2) continue;
                            if (caller_slots == .kept or !vm.stack.isEmpty()) {
                                vm.stack.push(.{
                                    .restore = .{ .slot = s.slot, .offset = slots[s.slot] },
                                });
                            }
                            slots[s.slot] = at;
                        },
                    }
                },
                .alt2 => |s| {
                    // Push right branch (lower priority), continue with left.
                    vm.stack.push(.{ .explore = s.right });
                    id = s.left;
                },
                .alt => |s| {
                    // Branches (except the first) are pushed in reversed order.
                    const branches = vm.prog.branches[s.start..][0..s.len];
                    assert(branches.len > 2);
                    var i = branches.len;
                    while (i > 1) {
                        i -= 1;
                        vm.stack.push(.{ .explore = branches[i] });
                    }
                    // Continue with first branch.
                    id = branches[0];
                },
            }
        }
        while (!vm.stack.isEmpty()) {
            switch (vm.stack.pop()) {
                .restore => |r| slots[r.slot] = r.offset,
                .explore => |e| {
                    id = e;
                    continue :next_path;
                },
            }
        }
        return;
    }
}

/// Advances all active threads by one byte.
/// Returns the capture slot row when a match state is reached.
fn step(vm: *Vm, comptime mode: SearchMode, target: u8, at: Offset, input: Input) ?[]const ?Offset {
    vm.current_states.clear();
    const next = vm.next_states;
    vm.next_states = vm.current_states;
    vm.current_states = next;

    for (vm.current_states.slice(), 0..) |id, i| {
        const slots = vm.current_states.slotsFor(mode, i);
        switch (vm.prog.states[id]) {
            .byte_range => |s| if (s.contains(target)) {
                vm.epsilonClosure(mode, s.out, at + 1, input, slots, .dropped);
            },
            .sparse => |s| {
                const ranges = vm.prog.transitions[s.start..][0..s.len];
                for (ranges) |r| {
                    if (r.contains(target)) {
                        vm.epsilonClosure(mode, r.out, at + 1, input, slots, .dropped);
                        // The ranges are disjoint, so at most one can match.
                        break;
                    }
                }
            },
            .empty, .capture, .assert, .alt, .alt2, .fail => {
                // Only matcher states survive epsilon closure.
                unreachable;
            },
            .match => {
                // There is a match at the previous character. The other lower
                // priority threads in the list are discarded.
                //
                // If this occurs at the first character of the input, there is
                // an empty match.
                return slots;
            },
        }
    }
    return null;
}

const EpsilonStack = struct {
    value: []Frame,
    top: usize,

    const Frame = union(enum) {
        explore: StateId,
        restore: struct { slot: u32, offset: ?Offset },
    };

    fn init(gpa: Allocator, state_count: u32) !EpsilonStack {
        return .{ .value = try gpa.alloc(Frame, state_count), .top = 0 };
    }

    fn push(s: *EpsilonStack, frame: Frame) void {
        assert(s.top < s.value.len);
        s.value[s.top] = frame;
        s.top += 1;
    }

    fn pop(s: *EpsilonStack) Frame {
        assert(s.top > 0);
        s.top -= 1;
        return s.value[s.top];
    }

    fn isEmpty(s: *EpsilonStack) bool {
        return s.top == 0;
    }
};

/// The matcher threads of one step, in priority order. The thread at position `i` keeps
/// its capture slots in row `i` of `slots`, `slot_count` offsets wide.
const ThreadList = struct {
    ids: []StateId,
    len: Count,
    slots: []?Offset,
    slot_count: Count,

    const Count = u32;

    /// `Vm.init` guarantees that `2 * matcher_count * slot_count * 8 byte` is below
    /// 2^32 bytes, so `matcher_count * slot_count` stays below 2^28.
    fn init(gpa: Allocator, matcher_count: Count, slot_count: Count) !ThreadList {
        return .{
            .ids = try gpa.alloc(StateId, matcher_count),
            .len = 0,
            .slots = try initSlots(gpa, matcher_count * slot_count),
            .slot_count = slot_count,
        };
    }

    fn add(l: *ThreadList, comptime mode: SearchMode, id: StateId, slots: []const ?Offset) void {
        // `search` clears the visited set before it fills a list from empty, and
        // `epsilonClosure` adds a state only on its first visit, so no id is added twice
        // and the distinct matcher ids fit in `ids`.
        assert(l.len < l.ids.len);
        const index = l.len;
        l.ids[index] = id;
        l.len += 1;
        @memcpy(l.slotsFor(mode, index), slots);
    }

    /// Returns the capture slots of the thread at `index`, for the caller to modify.
    fn slotsFor(l: *ThreadList, comptime mode: SearchMode, index: usize) []?Offset {
        assert(index < l.len);
        const slot_count = switch (mode) {
            .presence => 0,
            .span => 2,
            .captures => l.slot_count,
        };
        // Rows can be packed at the mode's width.
        return l.slots[index * slot_count ..][0..slot_count];
    }

    fn slice(l: *ThreadList) []StateId {
        return l.ids[0..l.len];
    }

    fn clear(l: *ThreadList) void {
        l.len = 0;
    }
};

/// Leaves the slots undefined. The users of these slots fills only the portion its search mode
/// uses before anything reads it.
/// - `search` nulls the scratch row before use
/// - `add` writes a thread's row
fn initSlots(gpa: Allocator, size: u32) ![]?Offset {
    return gpa.alloc(?Offset, size);
}
