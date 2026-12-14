# Optimizations

The followings are optimizations that were naturally adopted on the first-pass implementation, or are part of the core
algorithm that enables linear time matching guarantee.

## Compile Time

- Counted repetition lowering: `{n,m}` compiles to a required prefix, plus nested optional suffix to reduce equivalent epsilon paths.
- Character class normalization: class ranges are sorted and merged before codegen finishes.
- ASCII case-fold expansion: case-insensitive ASCII matching is compiled into matcher ranges instead of extra runtime branching.
- Unicode class ASCII lowering: in `u` mode, the ASCII part of a class compiles to one `sparse` state, as in byte mode, instead of one branch per range. `(?u)\w+` and `(?iu)hello` search as fast as their byte-mode forms, about 35% and 15% faster than with one branch per range.
- Parser list reservation: `parse` reserves every parser list from exact bounds on the pattern (`Capacity` in `src/Parser.zig`) in one allocation, so that the per-byte loop appends without allocation. This cuts the allocated memory in half compared with reserving each list, and makes patterns of a few dozen bytes parse about 30% faster. Class items are bounded by the bytes after the first `[`.

## Runtime

- Prefix skip: the compiler records whether every match begins at offset 0 (`^`) and with which byte. It reads only the states before the first branch, so `^a|^b` gets neither. A `^` program seeds threads only at offset 0, and whenever no thread is alive, a search skips to the next offset that holds the byte and can still be seeded.
- Query-cost specialization: `match()` does no capture work, `find()` tracks only group 0, `findCaptures()` tracks all capture slots.
- Reused thread lists: `Regex.compile` allocates storage for two lists. Each search rotates
  pointers to the lists so the VM doesn't copy both list headers on every input step.
- Generation-based epsilon visitation: epsilon-closure clears are usually O(1), with full reset only on generation wraparound.

## Future explorations

- Parsing: Instead of keeping track span for error reporting in the main path, re parse to report errors.
