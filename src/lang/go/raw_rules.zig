const std = @import("std");
const interface = @import("../interface.zig");
const Context = interface.Context;
const diagnostic = @import("../../core/diagnostic.zig");
const suppression = @import("../../core/suppression.zig");
const text_rules = @import("../../core/text_rules.zig");

pub fn isGoMod(path: []const u8) bool {
    return std.mem.eql(u8, std.Io.Dir.path.basename(path), "go.mod");
}

fn lineColAt(source: []const u8, offset: usize) struct { line: usize, col: usize } {
    var line: usize = 1;
    var col: usize = 1;
    var i: usize = 0;
    while (i < offset and i < source.len) : (i += 1) {
        if (source[i] == '\n') {
            line += 1;
            col = 1;
        } else {
            col += 1;
        }
    }
    return .{ .line = line, .col = col };
}

/// Fuse: embedded NUL byte aborts analysis before suppression parsing and
/// text rules. Cannot be suppressed by any directive.
pub fn checkNulByteFuse(ctx: *Context) interface.CheckError!bool {
    const idx = std.mem.indexOfScalar(u8, ctx.source, 0) orelse return false;
    const pos = lineColAt(ctx.source, idx);
    try ctx.report(
        "go/invalid-nul-byte",
        .{
            .start_byte = idx,
            .end_byte = idx + 1,
            .start_line = pos.line,
            .start_col = pos.col,
            .end_line = pos.line,
            .end_col = pos.col + 1,
        },
        "Source file contains an embedded NUL byte (0x00)",
        "Remove NUL bytes from the source text",
    );
    ctx.aborted = true;
    return true;
}

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn checkGoModText(ctx: *Context) interface.CheckError!void {
    var lines = std.mem.splitScalar(u8, ctx.source, '\n');
    var line_no: usize = 1;
    var offset: usize = 0;

    while (lines.next()) |raw_line| : (line_no += 1) {
        const line_len = raw_line.len;
        defer offset += line_len + 1;

        if (line_len > 0 and raw_line[line_len - 1] == '\r') {
            try ctx.report(
                "style/line-endings",
                .{
                    .start_byte = offset + line_len - 1,
                    .end_byte = offset + line_len,
                    .start_line = line_no,
                    .start_col = line_len,
                    .end_line = line_no,
                    .end_col = line_len + 1,
                },
                "CRLF line endings detected",
                "Convert CRLF line terminators to standard LF (\\n)",
            );
        }

        const line = if (line_len > 0 and raw_line[line_len - 1] == '\r')
            raw_line[0 .. line_len - 1]
        else
            raw_line;

        if (line.len == 0 or !isBlank(line[line.len - 1])) continue;
        var start = line.len - 1;
        while (start > 0 and isBlank(line[start - 1])) : (start -= 1) {}
        try ctx.report(
            "style/trailing-whitespace",
            .{
                .start_byte = offset + start,
                .end_byte = offset + line.len,
                .start_line = line_no,
                .start_col = start + 1,
                .end_line = line_no,
                .end_col = line.len + 1,
            },
            "Line contains trailing whitespace before newline",
            "Remove trailing whitespace characters from line end",
        );
    }
}

fn osSuffix(path: []const u8) ?[]const u8 {
    const base = std.Io.Dir.path.basename(path);
    if (std.mem.endsWith(u8, base, "_linux.go")) return "linux";
    if (std.mem.endsWith(u8, base, "_darwin.go")) return "darwin";
    if (std.mem.endsWith(u8, base, "_windows.go")) return "windows";
    return null;
}

fn checkBuildTagLine(
    ctx: *Context,
    comment_body: []const u8,
    line_start: usize,
    line_end: usize,
    line_no: usize,
) interface.CheckError!void {
    const trimmed = std.mem.trim(u8, comment_body, " \t");
    if (std.mem.startsWith(u8, trimmed, "+build")) {
        try ctx.report(
            "go/no-build-tag-drift",
            .{
                .start_byte = line_start,
                .end_byte = line_end,
                .start_line = line_no,
                .start_col = 1,
                .end_line = line_no,
                .end_col = @max(1, line_end - line_start + 1),
            },
            "Legacy '// +build' directive is forbidden",
            "Replace '// +build' with '//go:build'",
        );
        return;
    }

    if (!std.mem.startsWith(u8, comment_body, "go:build")) return;
    const target_os = osSuffix(ctx.file_path) orelse return;
    const expr = std.mem.trim(u8, comment_body["go:build".len..], " \t");
    if (std.mem.indexOf(u8, expr, target_os) != null) return;

    try ctx.report(
        "go/no-build-tag-drift",
        .{
            .start_byte = line_start,
            .end_byte = line_end,
            .start_line = line_no,
            .start_col = 1,
            .end_line = line_no,
            .end_col = @max(1, line_end - line_start + 1),
        },
        "//go:build constraint does not match OS filename suffix",
        "Align the '//go:build' constraint with the filename suffix",
    );
}

fn isValidNolint(body: []const u8) bool {
    // Expect `nolint:<rule-id> ... reason=<non-empty>`.
    if (!std.mem.startsWith(u8, body, "nolint:")) return false;
    var rest = std.mem.trim(u8, body["nolint:".len..], " \t");
    if (rest.len == 0) return false;

    const reason_idx = std.mem.indexOf(u8, rest, "reason=") orelse return false;
    const after_first = rest[reason_idx + "reason=".len ..];
    if (std.mem.indexOf(u8, after_first, "reason=") != null) return false;
    if (!suppression.hasNonEmptyReason(after_first)) return false;

    rest = std.mem.trim(u8, rest[0..reason_idx], " \t,");
    if (rest.len == 0 or std.mem.eql(u8, rest, "all")) return false;
    return true;
}

fn checkNolintLine(
    ctx: *Context,
    comment_body: []const u8,
    line_start: usize,
    line_end: usize,
    line_no: usize,
) interface.CheckError!void {
    if (!std.mem.startsWith(u8, comment_body, "nolint")) return;
    const after = comment_body["nolint".len..];
    if (after.len > 0 and after[0] != ':' and after[0] != ' ' and after[0] != '\t') return;
    if (isValidNolint(comment_body)) return;

    try ctx.report(
        "go/no-ignored-nolint",
        .{
            .start_byte = line_start,
            .end_byte = line_end,
            .start_line = line_no,
            .start_col = 1,
            .end_line = line_no,
            .end_col = @max(1, line_end - line_start + 1),
        },
        "Directive //nolint lacks rule ID or non-empty reason=",
        "Specify '//nolint:<rule> reason=...' with a reviewable reason",
    );
}

const ScanState = struct {
    in_block_comment: bool = false,
    in_raw_string: bool = false,
};

fn skipDoubleOrChar(line: []const u8, start: usize) usize {
    const quote = line[start];
    var i = start + 1;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) {
            i += 1;
            continue;
        }
        if (line[i] == quote) return i;
    }
    return line.len - 1;
}

/// Find the first `//` comment outside string literals, raw strings (backticks
/// without backslash escaping), and block comments.
fn findLineComment(line: []const u8, state: *ScanState) ?usize {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (state.in_raw_string) {
            if (line[i] == '`') state.in_raw_string = false;
            continue;
        }
        if (state.in_block_comment) {
            if (i + 1 < line.len and line[i] == '*' and line[i + 1] == '/') {
                state.in_block_comment = false;
                i += 1;
            }
            continue;
        }
        if (line[i] == '`') {
            state.in_raw_string = true;
            continue;
        }
        if (line[i] == '"' or line[i] == '\'') {
            i = skipDoubleOrChar(line, i);
            continue;
        }
        if (i + 1 < line.len and line[i] == '/' and line[i + 1] == '*') {
            state.in_block_comment = true;
            i += 1;
            continue;
        }
        if (i + 1 < line.len and line[i] == '/' and line[i + 1] == '/') return i;
    }
    return null;
}

fn scanGoDirectives(ctx: *Context) interface.CheckError!void {
    var state = ScanState{};
    var lines = std.mem.splitScalar(u8, ctx.source, '\n');
    var line_no: usize = 1;
    var offset: usize = 0;

    while (lines.next()) |raw_line| : (line_no += 1) {
        const line_len = raw_line.len;
        defer offset += line_len + 1;

        const line = if (line_len > 0 and raw_line[line_len - 1] == '\r')
            raw_line[0 .. line_len - 1]
        else
            raw_line;

        const cidx = findLineComment(line, &state) orelse continue;
        const body = line[cidx + 2 ..];
        try checkBuildTagLine(ctx, body, offset, offset + line.len, line_no);
        try checkNolintLine(ctx, body, offset, offset + line.len, line_no);
    }
}

pub fn run(ctx: *Context) interface.CheckError!void {
    if (ctx.source.len == 0) return;

    if (isGoMod(ctx.file_path)) {
        try checkGoModText(ctx);
        return;
    }

    try text_rules.run(ctx, .{
        .indent = .tabs,
        .max_line_len = 100,
        .line_len_message = "Line exceeds 100 columns",
        .skip_url_comments = true,
        .skip_go_generate = true,
    });

    try scanGoDirectives(ctx);
}

test "go/invalid-nul-byte aborts raw pass" {
    var diags = std.ArrayList(diagnostic.Diagnostic).empty;
    defer diags.deinit(std.testing.allocator);
    var ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "a.go",
        .source = "package main\x00\n",
        .diagnostics = &diags,
    };
    try std.testing.expect(try checkNulByteFuse(&ctx));
    try std.testing.expect(ctx.aborted);
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqualStrings("go/invalid-nul-byte", diags.items[0].rule_id);
}

test "go.mod skips style/line-length for long require lines" {
    const src =
        "module example.com/app\n\n" ++
        "require github.com/very-long-org/very-long-repository-name/" ++
        "subpackage/v2 v2.12.345 // indirect\n";
    var diags = std.ArrayList(diagnostic.Diagnostic).empty;
    defer diags.deinit(std.testing.allocator);
    var ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "go.mod",
        .source = src,
        .diagnostics = &diags,
    };
    try run(&ctx);
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
}

test "raw strings ignore // +build and //nolint text" {
    const src =
        "package main\n" ++
        "const doc = `\n" ++
        "// +build linux\n" ++
        "//nolint\n" ++
        "\\\\`\n";
    var diags = std.ArrayList(diagnostic.Diagnostic).empty;
    defer diags.deinit(std.testing.allocator);
    var ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "doc.go",
        .source = src,
        .diagnostics = &diags,
    };
    try run(&ctx);
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
}

test "go/no-build-tag-drift detects legacy +build and OS mismatch" {
    const legacy = "// +build linux\npackage main\n";
    var d1 = std.ArrayList(diagnostic.Diagnostic).empty;
    defer d1.deinit(std.testing.allocator);
    var c1 = Context{
        .allocator = std.testing.allocator,
        .file_path = "a_linux.go",
        .source = legacy,
        .diagnostics = &d1,
    };
    try run(&c1);
    try std.testing.expectEqual(@as(usize, 1), d1.items.len);
    try std.testing.expectEqualStrings("go/no-build-tag-drift", d1.items[0].rule_id);

    const mismatch = "//go:build darwin\npackage main\n";
    var d2 = std.ArrayList(diagnostic.Diagnostic).empty;
    defer d2.deinit(std.testing.allocator);
    var c2 = Context{
        .allocator = std.testing.allocator,
        .file_path = "a_linux.go",
        .source = mismatch,
        .diagnostics = &d2,
    };
    try run(&c2);
    try std.testing.expectEqual(@as(usize, 1), d2.items.len);
    try std.testing.expectEqualStrings("go/no-build-tag-drift", d2.items[0].rule_id);
}

test "go/no-ignored-nolint requires rule ID and non-empty reason" {
    const src =
        "package main\n" ++
        "//nolint\n" ++
        "//nolint:errcheck\n" ++
        "//nolint:errcheck reason=\"\"\n" ++
        "//nolint:all reason=blanket ignore\n" ++
        "//nolint:errcheck //nolint\n" ++
        "//nolint:errcheck reason=ignored intentionally\n";
    var diags = std.ArrayList(diagnostic.Diagnostic).empty;
    defer diags.deinit(std.testing.allocator);
    var ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "a.go",
        .source = src,
        .diagnostics = &diags,
    };
    try run(&ctx);
    try std.testing.expectEqual(@as(usize, 5), diags.items.len);
    try std.testing.expectEqual(@as(usize, 2), diags.items[0].span.start_line);
    try std.testing.expectEqual(@as(usize, 3), diags.items[1].span.start_line);
    try std.testing.expectEqual(@as(usize, 4), diags.items[2].span.start_line);
    try std.testing.expectEqual(@as(usize, 5), diags.items[3].span.start_line);
    try std.testing.expectEqual(@as(usize, 6), diags.items[4].span.start_line);
}
