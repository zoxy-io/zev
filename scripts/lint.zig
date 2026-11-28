//! `zig build lint`: the rules docs/TIGER_STYLE.md makes CI-enforceable.
//!
//!   - a function has at most 70 code lines (comments and blank lines do
//!     not count; functions returning `type` are containers, not bodies);
//!   - every `while (true)` carries `lint:unbounded-ok — <why>` on its line
//!     or the line above, or its body starts with an asserted counter;
//!   - under `src/`, only `src/backend/` imports an OS interface
//!     (`std.os`, `std.posix`, `std.c`, `@cImport`);
//!   - no public function in `src/` takes `anytype`.
//!
//! Usage: lint <directory>... — every `.zig` file below each directory.

const std = @import("std");

const assert = std.debug.assert;

const function_code_lines_max: u32 = 70;
const file_bytes_max: usize = 4 * 1024 * 1024;
const files_max: u32 = 4096;
const unbounded_marker = "lint:unbounded-ok";
const line_bytes_max: usize = 1024;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        std.debug.print("usage: lint <directory>...\n", .{});
        return 2;
    }
    var violations: u32 = 0;
    var files: u32 = 0;
    for (args[1..]) |directory| {
        var root = try std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true });
        defer root.close(io);
        var walker = try root.walk(arena);
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
            files += 1;
            assert(files <= files_max);
            const contents = try root.readFileAlloc(io, entry.path, arena, .limited(file_bytes_max));
            const path = try std.fs.path.join(arena, &.{ directory, entry.path });
            violations += lintFile(path, contents);
        }
    }
    if (violations != 0) {
        std.debug.print("lint: {d} violation(s) in {d} files\n", .{ violations, files });
        return 1;
    }
    return 0;
}

fn lintFile(path: []const u8, contents: []const u8) u32 {
    const in_library = std.mem.startsWith(u8, path, "src/") or std.mem.startsWith(u8, path, "src" ++ std.fs.path.sep_str);
    const in_backend = std.mem.indexOf(u8, path, "backend") != null;
    var violations: u32 = 0;
    var previous: []const u8 = "";
    var lines = std.mem.splitScalar(u8, contents, '\n');
    var number: u32 = 0;
    var blanked: [line_bytes_max]u8 = undefined;
    while (lines.next()) |line| {
        number += 1;
        const code = blankStrings(stripComment(line), &blanked);
        if (std.mem.indexOf(u8, code, "while (true)") != null) {
            const marked = std.mem.indexOf(u8, line, unbounded_marker) != null or
                std.mem.indexOf(u8, previous, unbounded_marker) != null;
            const counted = std.mem.indexOf(u8, code, ": (") != null;
            if (!marked and !counted) violations += report(path, number, "`while (true)` without a bound: assert a counter or mark it `lint:unbounded-ok — <why>`");
        }
        if (in_library and !in_backend and importsOs(code)) {
            violations += report(path, number, "OS interface outside src/backend/ (docs/TIGER_STYLE.md, Backends)");
        }
        if (in_library and std.mem.indexOf(u8, code, "pub fn ") != null and std.mem.indexOf(u8, code, "anytype") != null) {
            violations += report(path, number, "`anytype` in a public signature (docs/TIGER_STYLE.md, Comptime)");
        }
        previous = line;
    }
    return violations + lintFunctionLengths(path, contents);
}

fn importsOs(code: []const u8) bool {
    for ([_][]const u8{ "std.os.", "std.os;", "std.posix", "std.c.", "std.c;", "@cImport" }) |needle| {
        if (std.mem.indexOf(u8, code, needle) != null) return true;
    }
    return false;
}

/// The line without its `//` comment, unless the slashes sit in a string.
fn stripComment(line: []const u8) []const u8 {
    var in_string = false;
    var index: usize = 0;
    while (index < line.len) : (index += 1) {
        const byte = line[index];
        if (byte == '\\' and in_string) {
            index += 1;
            continue;
        }
        if (byte == '"') in_string = !in_string;
        if (!in_string and byte == '/' and index + 1 < line.len and line[index + 1] == '/') return line[0..index];
    }
    return line;
}

/// The line with every string literal's contents blanked, so a rule never
/// matches text a string merely mentions.
fn blankStrings(code: []const u8, buffer: *[line_bytes_max]u8) []const u8 {
    if (code.len > buffer.len) return code;
    var in_string = false;
    var index: usize = 0;
    while (index < code.len) : (index += 1) {
        const byte = code[index];
        buffer[index] = if (in_string and byte != '"') ' ' else byte;
        if (byte == '\\' and in_string and index + 1 < code.len) {
            index += 1;
            buffer[index] = ' ';
            continue;
        }
        if (byte == '"') in_string = !in_string;
    }
    return buffer[0..code.len];
}

/// Count each function's code lines by brace depth from its header.
fn lintFunctionLengths(path: []const u8, contents: []const u8) u32 {
    var violations: u32 = 0;
    var lines = std.mem.splitScalar(u8, contents, '\n');
    var number: u32 = 0;
    var depth: i32 = 0;
    var open_at: ?i32 = null;
    var header_line: u32 = 0;
    var code_lines: u32 = 0;
    var pending_header = false;
    while (lines.next()) |line| {
        number += 1;
        const code = std.mem.trim(u8, stripComment(line), " \t\r");
        if (open_at == null and !pending_header and isFunctionHeader(code)) {
            pending_header = true;
            header_line = number;
            code_lines = 0;
        }
        if (pending_header and std.mem.indexOf(u8, code, "{") != null) {
            pending_header = false;
            // A function returning `type` is a container, not a body.
            if (std.mem.indexOf(u8, code, ") type {") == null) open_at = depth;
        }
        depth += braceDelta(code);
        if (open_at) |start| {
            if (code.len != 0) code_lines += 1;
            if (depth <= start) {
                // The header and closing brace lines are not body lines.
                const body = code_lines -| 2;
                if (body > function_code_lines_max) {
                    violations += report(path, header_line, "function longer than 70 code lines (docs/TIGER_STYLE.md)");
                }
                open_at = null;
            }
        }
    }
    return violations;
}

fn isFunctionHeader(code: []const u8) bool {
    if (std.mem.startsWith(u8, code, "fn ")) return true;
    for ([_][]const u8{ "pub fn ", "inline fn ", "pub inline fn ", "export fn " }) |prefix| {
        if (std.mem.startsWith(u8, code, prefix)) return true;
    }
    return false;
}

fn braceDelta(code: []const u8) i32 {
    var delta: i32 = 0;
    var in_string = false;
    var in_char = false;
    var index: usize = 0;
    while (index < code.len) : (index += 1) {
        const byte = code[index];
        if (byte == '\\' and (in_string or in_char)) {
            index += 1;
            continue;
        }
        if (byte == '"' and !in_char) in_string = !in_string;
        if (byte == '\'' and !in_string) in_char = !in_char;
        if (in_string or in_char) continue;
        if (byte == '{') delta += 1;
        if (byte == '}') delta -= 1;
    }
    return delta;
}

fn report(path: []const u8, line: u32, message: []const u8) u32 {
    std.debug.print("{s}:{d}: {s}\n", .{ path, line, message });
    return 1;
}

test "lint: a comment is stripped, a string is not" {
    try std.testing.expectEqualStrings("const a = 1; ", stripComment("const a = 1; // note"));
    try std.testing.expectEqualStrings("const s = \"//\";", stripComment("const s = \"//\";"));
    try std.testing.expectEqual(@as(i32, 0), braceDelta("const s = \"{\"; const c = '}';"));
    try std.testing.expect(importsOs("const linux = std.os.linux;"));
    try std.testing.expect(!importsOs("const types = @import(\"types.zig\");"));
    var buffer: [line_bytes_max]u8 = undefined;
    try std.testing.expectEqualStrings("find(\"            \")", blankStrings("find(\"while (true)\")", &buffer));
}
