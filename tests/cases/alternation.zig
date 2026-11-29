const harness = @import("../harness.zig");

pub const suite: harness.Suite = .{
    .name = "alternation",
    .cases = &cases,
};

const cases = [_]harness.Case{
    // Added for Zig regex: an alternation of three branches or more nested in the first
    // branch of another keeps its own branch list.
    .{
        .name = "nested-in-first-branch",
        .pattern = "(?:x|y|z)|b|c",
        .haystack = "b",
        .expected = .one(.{ 0, 1 }),
    },
};
