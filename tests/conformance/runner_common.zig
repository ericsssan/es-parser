//! Helpers shared by the conformance runners.
//!
//! Every runner walks a fixture corpus and prints pass/fail counts. Two things
//! made them silently check nothing on Linux (issue #74):
//!
//!   * `openDir(..., .{})` opens a non-iterable handle. On Linux that is an
//!     `O_PATH` fd, so `iterate().next()` fails. Directories a runner iterates
//!     must be opened with `.iterate = true` (`openIterable`).
//!   * `while (iter.next(io) catch null)` turned that failure into "no
//!     entries". Use `nextEntry`, which treats a read error as fatal.
//!
//! As a backstop, each runner calls `requireFiles` after collecting its
//! inputs. It exits non-zero when nothing was found, or fewer files than the
//! `--min-files=N` floor that `build.zig` passes for the default corpus.

const std = @import("std");
const Io = std.Io;

/// Print `error: <msg>` to stderr and exit 1.
pub fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("error: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

/// Open `sub_path` (relative to `parent`) so it can be iterated.
pub fn openIterable(io: Io, parent: Io.Dir, sub_path: []const u8) Io.Dir.OpenError!Io.Dir {
    return parent.openDir(io, sub_path, .{ .iterate = true });
}

/// Like `openIterable`, but a failure is fatal. Use for subdirectories found
/// while walking a corpus: skipping one would silently drop its tests.
pub fn openIterableOrDie(io: Io, parent: Io.Dir, sub_path: []const u8, display_path: []const u8) Io.Dir {
    return openIterable(io, parent, sub_path) catch |e|
        fatal("cannot open directory {s}: {s}", .{ display_path, @errorName(e) });
}

/// Next directory entry, or null at the end. A read error is fatal rather than
/// being mistaken for the end of the directory.
pub fn nextEntry(iter: *Io.Dir.Iterator, io: Io, display_path: []const u8) ?Io.Dir.Entry {
    return iter.next(io) catch |e|
        fatal("cannot read directory {s}: {s}", .{ display_path, @errorName(e) });
}

/// True if `flag` appears among the arguments after the program name.
pub fn hasFlag(args: []const [:0]const u8, flag: []const u8) bool {
    if (args.len < 2) return false;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, flag)) return true;
    }
    return false;
}

/// Value of `--min-files=N`, or 1 when absent. A runner never accepts 0 files.
pub fn minFiles(args: []const [:0]const u8) u32 {
    const prefix = "--min-files=";
    if (args.len < 2) return 1;
    for (args[1..]) |a| {
        if (std.mem.startsWith(u8, a, prefix)) {
            const n = std.fmt.parseInt(u32, a[prefix.len..], 10) catch
                fatal("invalid {s}", .{a});
            return @max(n, 1);
        }
    }
    return 1;
}

/// Exit non-zero if a runner found fewer than `min` input files under `path`.
pub fn requireFiles(runner: []const u8, path: []const u8, found: usize, min: u32) void {
    if (found >= min) return;
    if (found == 0) {
        fatal("{s}: found no input files under {s}. Is the submodule checked out?", .{ runner, path });
    }
    fatal("{s}: found {d} input files under {s}, expected at least {d}", .{ runner, found, path, min });
}
