const Ast = @import("../Ast.zig");
const ranges = @import("ranges.zig");
const ByteRange = ranges.ByteRange;

pub fn getPerlRanges(kind: Ast.Class.Perl.Kind) []const ByteRange {
    return switch (kind) {
        .digit => digit,
        .word => word,
        .space => space,
    };
}

pub fn getPosixRanges(kind: Ast.Class.Ascii.Kind) []const ByteRange {
    return switch (kind) {
        .alnum => &.{
            .{ .from = '0', .to = '9' },
            .{ .from = 'A', .to = 'Z' },
            .{ .from = 'a', .to = 'z' },
        },
        .alpha => &.{
            .{ .from = 'A', .to = 'Z' },
            .{ .from = 'a', .to = 'z' },
        },
        .ascii => &.{.{ .from = 0x00, .to = 0x7F }},
        .blank => &.{
            .{ .from = '\t', .to = '\t' },
            .{ .from = ' ', .to = ' ' },
        },
        .cntrl => &.{
            .{ .from = 0x00, .to = 0x1F },
            .{ .from = 0x7F, .to = 0x7F },
        },
        .digit => digit,
        .graph => &.{.{ .from = '!', .to = '~' }},
        .lower => &.{.{ .from = 'a', .to = 'z' }},
        .print => &.{.{ .from = ' ', .to = '~' }},
        .punct => &.{
            .{ .from = '!', .to = '/' },
            .{ .from = ':', .to = '@' },
            .{ .from = '[', .to = '`' },
            .{ .from = '{', .to = '~' },
        },
        .space => space,
        .upper => &.{.{ .from = 'A', .to = 'Z' }},
        .word => word,
        .xdigit => &.{
            .{ .from = '0', .to = '9' },
            .{ .from = 'A', .to = 'F' },
            .{ .from = 'a', .to = 'f' },
        },
    };
}

const digit: []const ByteRange = &.{.{ .from = '0', .to = '9' }};
const word: []const ByteRange = &.{
    .{ .from = '0', .to = '9' },
    .{ .from = 'A', .to = 'Z' },
    .{ .from = '_', .to = '_' },
    .{ .from = 'a', .to = 'z' },
};
const space: []const ByteRange = &.{
    .{ .from = '\t', .to = '\r' },
    .{ .from = ' ', .to = ' ' },
};
