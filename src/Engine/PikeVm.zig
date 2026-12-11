//! PikeVm engine implementation for Thompson-style NFA programs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const Program = @import("../Program.zig");
const CaptureInfo = @import("../CaptureInfo.zig");
const StateId = Program.StateId;
const Slot = Program.Slot;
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
scratch_slots: []Slot,
stack: EpsilonStack,
/// The one allocation holding every buffer above, carved by a `FixedBufferAllocator`.
buffer: []align(@alignOf(Slot)) u8,
gpa: Allocator,

pub fn init(gpa: Allocator, prog: *const Program) error{ OutOfMemory, ProgramTooLarge }!Vm {
    const state_count: u32 = @intCast(prog.states.len);
    const slot_count: u32 = @as(u32, prog.capture_info.count) * 2;

    const buffer_size = try bufferSize(prog);
    const buffer = try gpa.alignedAlloc(u8, .of(Slot), buffer_size);
    // The buffer fits exactly what the inits take, so an allocation failing from it is a
    // bug in `bytes`, not a lack of memory.
    errdefer unreachable;
    var fba: std.heap.FixedBufferAllocator = .init(buffer);
    const a = fba.allocator();

    // Carve every slot array before the 4-aligned ones.
    // `bufferSize` keeps `2 * matcher_count * slot_count` slots of at least 4 bytes
    // below 2^32 bytes, so the product stays below 2^29.
    const row_slots = prog.matcher_count * slot_count;
    const current_slots = try initSlots(a, row_slots);
    const next_slots = try initSlots(a, row_slots);
    const scratch_slots = try initSlots(a, slot_count);
    const vm: Vm = .{
        .prog = prog,
        .current_states = try .init(a, prog.matcher_count, slot_count, current_slots),
        .next_states = try .init(a, prog.matcher_count, slot_count, next_slots),
        .visited_epsilons = try .init(a, state_count),
        .stack = try .init(a, state_count),
        .scratch_slots = scratch_slots,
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
    @memset(vm.scratchSlots(mode), .none);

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
            vm.seedStartState(mode, at, input);
        }
        if (at == input.end) break;

        // The step and the seed after it share one visited set, in priority order.
        vm.visited_epsilons.clear();
        // A seed can fail its assertions and leave no thread to step.
        if (vm.next_states.len == 0) continue;
        if (vm.step(mode, input.haystack[at], at, input)) |slots| {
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

fn scratchSlots(vm: *Vm, comptime mode: SearchMode) []Slot {
    return switch (mode) {
        .presence => vm.scratch_slots[0..0],
        .span => vm.scratch_slots[0..2],
        .captures => vm.scratch_slots,
    };
}

fn seedStartState(vm: *Vm, comptime mode: SearchMode, at: usize, input: Input) void {
    vm.epsilonClosure(mode, 0, at, input, vm.scratchSlots(mode), .kept);
}

/// Returns the capture slot row for a match state already present in next_states.
fn hasMatch(vm: *Vm, comptime mode: SearchMode) ?[]const Slot {
    for (vm.next_states.slice(), 0..) |id, i| {
        switch (vm.prog.states[id]) {
            .match => return vm.next_states.slotsFor(mode, i),
            else => {},
        }
    }
    return null;
}

fn matchValue(vm: *Vm, comptime mode: SearchMode, input: Input, slots: []const Slot) mode.Result() {
    switch (mode) {
        .presence => return,
        .span => {
            assert(slots.len == 2);
            const start = slots[0].offset().?;
            const end = slots[1].offset().?;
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
    at: usize,
    input: Input,
    slots: []Slot,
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
                            slots[s.slot] = .init(at);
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
fn step(vm: *Vm, comptime mode: SearchMode, target: u8, at: usize, input: Input) ?[]const Slot {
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
        // A natural 8-byte `usize` offset would pad a frame to 24 bytes and align it to 8,
        // ahead of the 4-aligned arrays `init` carves it among. Aligning it like `slot`
        // keeps a frame at 16 bytes and 4-aligned; an unaligned load costs the same on
        // common targets.
        restore: struct { slot: u32, offset: Slot align(@alignOf(u32)) },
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
    len: u32,
    slots: []Slot,
    slot_count: u32,

    /// Takes the rows already carved, so `Vm.init` can place every slot first.
    fn init(gpa: Allocator, matcher_count: u32, slot_count: u32, slots: []Slot) !ThreadList {
        assert(slots.len == matcher_count * slot_count);
        return .{
            .ids = try gpa.alloc(StateId, matcher_count),
            .len = 0,
            .slots = slots,
            .slot_count = slot_count,
        };
    }

    fn add(l: *ThreadList, comptime mode: SearchMode, id: StateId, slots: []const Slot) void {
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
    fn slotsFor(l: *ThreadList, comptime mode: SearchMode, index: usize) []Slot {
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

/// Returns the exact size of the buffer `init` carves: thread ids and slot rows for both
/// lists, the scratch row, and one visited word and stack frame per state.
///
/// Fails when the buffer would need 4 GiB or more with slots and frames at their 64-bit
/// sizes. Counting those sizes on every target makes every target with the same
/// `wide_slots` accept the same programs, and keeps the buffer addressable on 32-bit.
fn bufferSize(prog: *const Program) error{ProgramTooLarge}!u32 {
    const max_slot_size = if (Program.wide_slots) 8 else 4;
    // A frame's tag and slot index, plus the slot it restores.
    const max_frame_size = 8 + max_slot_size;
    comptime {
        assert(@bitSizeOf(@FieldType(CaptureInfo, "count")) <= 16);
        assert(@sizeOf(StateId) == @sizeOf(u32));
        assert(@sizeOf(Slot) <= max_slot_size);
        assert(@sizeOf(EpsilonStack.Frame) <= max_frame_size);
        // `init` carves slots first, then the 4-aligned items, and each size is a
        // multiple of its alignment, so nothing pads.
        assert(@alignOf(Slot) >= @alignOf(u32));
        assert(@alignOf(EpsilonStack.Frame) == @alignOf(u32));
    }

    // Counts fit u32 and slots fit u17, so the byte sums below stay under 2^55.
    const states: u64 = prog.states.len;
    const matchers: u64 = prog.matcher_count;
    const slot_count: u64 = 2 * @as(u64, prog.capture_info.count);
    // Thread ids in both lists, and the visited set.
    const words = 2 * matchers + states;
    // Rows in both lists, and the scratch row.
    const slots = (2 * matchers + 1) * slot_count;
    const frames = states;

    const limit = words * @sizeOf(u32) + slots * max_slot_size + frames * max_frame_size;
    if (limit > std.math.maxInt(u32)) return error.ProgramTooLarge;
    // At most `limit`, by the size asserts above.
    return @intCast(words * @sizeOf(u32) + slots * @sizeOf(Slot) +
        frames * @sizeOf(EpsilonStack.Frame));
}

/// Leaves the slots undefined. The users of these slots fills only the portion its search mode
/// uses before anything reads it.
/// - `search` sets the scratch row to `none` before use
/// - `add` writes a thread's row
fn initSlots(gpa: Allocator, size: u32) ![]Slot {
    return gpa.alloc(Slot, size);
}
