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
list_a: ThreadList,
list_b: ThreadList,
visited: GenerationSet(u32),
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
    // `search` clears the scratch row and `enqueue` fills each thread's row before use.
    const slots_a = try a.alloc(Slot, row_slots);
    const slots_b = try a.alloc(Slot, row_slots);
    const scratch_slots = try a.alloc(Slot, slot_count);
    const vm: Vm = .{
        .prog = prog,
        .list_a = try .init(a, prog.matcher_count, slot_count, slots_a),
        .list_b = try .init(a, prog.matcher_count, slot_count, slots_b),
        .visited = try .init(a, state_count),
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
    var current = &vm.list_a;
    var next = &vm.list_b;
    current.clear();
    next.clear();
    const scratch = vm.scratchSlots(mode);
    @memset(scratch, .none);

    // Only a fresh seed enters state 0. Each seed overwrites the match start,
    // so we can skip both the visited check and the restore frame for this capture.
    const start_capture = vm.prog.states[0].capture;
    assert(start_capture.slot == 0);

    const prefix = vm.prog.prefix;
    // The last offset to seed a thread at. Assertions see the whole haystack, so an
    // anchored program matches only at offset 0, even in a window.
    const last_seed = if (prefix.anchored) 0 else if (input.anchored) input.start else input.end;

    // The best match so far: a row in `current`, or `scratch` once saved.
    var match: ?[]const Slot = null;
    var at = input.start;
    while (true) : (at += 1) {
        assert(at <= input.end);
        if (current.len == 0) {
            // No thread is alive, so the next match begins at a seed offset, one holding
            // the prefix byte if there is one. A match ends the search before this.
            assert(match == null);
            if (at > last_seed) break;
            if (prefix.byte) |byte| {
                const seeds = input.haystack[at..@min(last_seed + 1, input.end)];
                at += std.mem.findScalar(u8, seeds, byte) orelse break;
            }
        }

        // A match cuts off lower-priority threads, including a fresh seed.
        // Only the successors already in `next` can beat it.
        vm.visited.clear();
        for (current.slice(), 0..) |id, i| {
            const slots = current.slotsFor(mode, i);
            if (vm.stepThread(mode, current, next, id, at, input, slots, .thread)) {
                match = slots;
                break;
            }
        } else if (match == null and at <= last_seed) {
            if (mode != .presence) scratch[0] = .init(at);
            if (vm.stepThread(mode, current, next, start_capture.out, at, input, scratch, .seed)) {
                match = scratch;
            }
        }

        if (at == input.end) break;
        if (match) |slots| {
            if (mode == .presence) break;
            if (next.len == 0) break;
            // Higher-priority threads are still queued, and the next step reuses
            // `current`'s rows. No seed follows a match, so `scratch` can hold it.
            if (slots.ptr != scratch.ptr) {
                @memcpy(scratch, slots);
                match = scratch;
            }
        }

        // Rotate pointers, not list headers. `std.mem.swap` can loop byte by byte
        // even for pointers in ReleaseSmall.
        const done = current;
        current = next;
        next = done;
        next.clear();
    }

    // Returning the final row in place saves a copy when nothing is queued after it.
    const slots = match orelse return null;
    return vm.matchValue(mode, input, slots);
}

fn scratchSlots(vm: *Vm, comptime mode: SearchMode) []Slot {
    return switch (mode) {
        .presence => vm.scratch_slots[0..0],
        .span => vm.scratch_slots[0..2],
        .captures => vm.scratch_slots,
    };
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
            return .{ .slots = slots, .info = &vm.prog.capture_info };
        },
    }
}

/// Which buffer `slots` belongs to during `stepThread`.
const SlotOwner = enum {
    /// `scratch_slots`: reused across seeds, so `stepThread` undoes its writes on backtrack
    /// and the buffer cannot be traded with `next.slots`.
    seed,
    /// `current.slots`: dead after this step, so writes are undone only for pending
    /// branches and a lone thread may trade the buffer with `next.slots`.
    thread,
};

/// Follows epsilon transitions from `start` at `at`, and queues each byte transition
/// that accepts `input.haystack[at]` into `next`. Checking the byte here keeps a failed
/// transition from copying a capture row.
///
/// Returns true on reaching `.match`, leaving its offsets in `slots` and dropping every
/// lower-priority path left on the stack.
fn stepThread(
    vm: *Vm,
    comptime mode: SearchMode,
    current: *ThreadList,
    next: *ThreadList,
    start: StateId,
    at: usize,
    input: Input,
    slots: []Slot,
    comptime owner: SlotOwner,
) bool {
    assert(vm.stack.isEmpty());
    var id = start;
    next_path: while (true) {
        // Within a step, only explore the first visit to a state.
        while (vm.visited.add(id)) {
            switch (vm.prog.states[id]) {
                .fail => break,
                .match => {
                    vm.stack.clear();
                    return true;
                },
                .byte_range => |t| {
                    if (at < input.end and t.contains(input.haystack[at])) {
                        vm.enqueue(mode, current, next, t.out, slots, owner);
                    }
                    break;
                },
                .sparse => |s| {
                    if (at == input.end) break;
                    const byte = input.haystack[at];
                    for (vm.prog.transitions[s.start..][0..s.len]) |t| {
                        if (t.contains(byte)) {
                            vm.enqueue(mode, current, next, t.out, slots, owner);
                            // The ranges are disjoint, so at most one can match.
                            break;
                        }
                    }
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
                        .presence => continue,
                        .span => if (s.slot >= 2) continue,
                        .captures => {},
                    }
                    if (owner == .seed or !vm.stack.isEmpty()) {
                        vm.stack.push(.{
                            .restore = .{ .slot = s.slot, .offset = slots[s.slot] },
                        });
                    }
                    slots[s.slot] = .init(at);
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
        return false;
    }
}

/// Adds `id` to `next` with `slots`, trading slot buffers instead of copying when a
/// lone running thread has no pending branch that will read its row again.
fn enqueue(
    vm: *Vm,
    comptime mode: SearchMode,
    current: *ThreadList,
    next: *ThreadList,
    id: StateId,
    slots: []const Slot,
    comptime owner: SlotOwner,
) void {
    const index = next.append(id);

    // Only capture rows are wide enough for a buffer swap to beat `@memcpy`.
    if (mode == .captures and owner == .thread) {
        // A lone thread with no pending branch is done with row 0, and `index == 0`
        // puts it in row 0 of `next`. Neither list uses any other row, so swap whole
        // buffers instead of copying.
        if (current.len == 1 and index == 0 and vm.stack.isEmpty()) {
            assert(slots.ptr == current.slots.ptr);
            // In ReleaseSmall, `std.mem.swap` can exchange the slice headers byte by byte.
            const spare = next.slots;
            next.slots = current.slots;
            current.slots = spare;
            return;
        }
    }
    @memcpy(next.slotsFor(mode, index), slots);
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

    fn clear(s: *EpsilonStack) void {
        s.top = 0;
    }
};

/// The threads of one step: the targets of the byte transitions taken into it, in
/// priority order. The thread at position `i` keeps its capture slots in row `i` of
/// `slots`, `slot_count` offsets wide.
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

    /// Appends `id` and returns its index; the caller must fill `slotsFor(mode, index)`.
    fn append(l: *ThreadList, id: StateId) u32 {
        // Several transitions may share a target, so ids can repeat. But a step visits
        // each byte matcher at most once and takes at most one of its transitions, so
        // the list holds at most `matcher_count` threads.
        assert(l.len < l.ids.len);
        const index = l.len;
        l.ids[index] = id;
        l.len += 1;
        return index;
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
