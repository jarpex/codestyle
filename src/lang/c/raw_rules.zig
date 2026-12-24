const std = @import("std");
const interface = @import("../interface.zig");
const Context = interface.Context;
const diagnostic = @import("../../core/diagnostic.zig");
const text_rules = @import("../../core/text_rules.zig");

const POSIX_DEFINE = "#define _POSIX_C_SOURCE 200809L";

const posix_headers = [_][]const u8{
    "<unistd.h>",
    "<fcntl.h>",
    "<poll.h>",
    "<sys/socket.h>",
    "<sys/stat.h>",
    "<sys/wait.h>",
    "<pthread.h>",
};

fn isIdentChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or c == '_';
}

fn matchHeaderInclude(rest: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, rest, " \t");
    for (posix_headers) |header| {
        if (std.mem.startsWith(u8, trimmed, header)) return true;
    }
    return false;
}

fn isPosixIncludeDirective(after_hash_raw: []const u8) bool {
    const after_hash = std.mem.trimStart(u8, after_hash_raw, " \t");
    if (!std.mem.startsWith(u8, after_hash, "include")) return false;
    const after_kw = after_hash["include".len..];
    if (after_kw.len == 0) return false;
    if (after_kw[0] != ' ' and after_kw[0] != '\t' and after_kw[0] != '<') return false;
    return matchHeaderInclude(after_kw);
}

fn skipQuotedLiteral(source: []const u8, start: usize) usize {
    const quote = source[start];
    var i = start + 1;
    while (i < source.len and source[i] != quote) : (i += 1) {
        if (source[i] == '\\' and i + 1 < source.len) i += 1;
    }
    return if (i < source.len) i + 1 else source.len;
}

const utf8_bom = "\xEF\xBB\xBF";

fn isAtLineStart(source: []const u8, pos: usize) bool {
    var i = pos;
    while (i > 0) {
        i -= 1;
        if (source[i] == '\n') return true;
        if (source[i] != ' ' and source[i] != '\t') return false;
    }
    return true;
}

/// Scans `source` skipping comments, string literals, and char literals.
/// Returns true if a POSIX `#include <...>` at line start or `_POSIX_C_SOURCE`
/// identifier appears in actual code.
fn hasPosixTrigger(source: []const u8) bool {
    var i: usize = 0;
    while (i < source.len) {
        const c = source[i];
        if (c == '/' and i + 1 < source.len and source[i + 1] == '/') {
            i += 2;
            while (i < source.len and source[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '/' and i + 1 < source.len and source[i + 1] == '*') {
            i += 2;
            while (i + 1 < source.len and
                !(source[i] == '*' and source[i + 1] == '/')) : (i += 1)
            {}
            i = if (i + 1 < source.len) i + 2 else source.len;
            continue;
        }
        if (c == '"' or c == '\'') {
            i = skipQuotedLiteral(source, i);
            continue;
        }
        if (c == '#') {
            if (isAtLineStart(source, i) and isPosixIncludeDirective(source[i + 1 ..])) {
                return true;
            }
            i += 1;
            continue;
        }
        if (isIdentChar(c)) {
            const start = i;
            while (i < source.len and isIdentChar(source[i])) : (i += 1) {}
            if (std.mem.eql(u8, source[start..i], "_POSIX_C_SOURCE")) return true;
            continue;
        }
        i += 1;
    }
    return false;
}

const LineInfo = struct {
    text: []const u8,
    start_byte: usize,
    end_byte: usize,
    line_no: usize,
};

fn trimCr(line: []const u8) []const u8 {
    if (line.len > 0 and line[line.len - 1] == '\r') return line[0 .. line.len - 1];
    return line;
}

fn findCodeStart(raw_line: []const u8, in_block_comment: *bool) ?usize {
    var j: usize = 0;
    while (j < raw_line.len) {
        if (in_block_comment.*) {
            if (j + 1 < raw_line.len and raw_line[j] == '*' and raw_line[j + 1] == '/') {
                in_block_comment.* = false;
                j += 2;
                continue;
            }
            j += 1;
            continue;
        }
        if (raw_line[j] == ' ' or raw_line[j] == '\t') {
            j += 1;
            continue;
        }
        if (j + 1 < raw_line.len and raw_line[j] == '/' and raw_line[j + 1] == '/') return null;
        if (j + 1 < raw_line.len and raw_line[j] == '/' and raw_line[j + 1] == '*') {
            in_block_comment.* = true;
            j += 2;
            continue;
        }
        return j;
    }
    return null;
}

fn nextCodeLine(source: []const u8, pos: *usize, line_no: *usize) ?LineInfo {
    var in_block_comment = false;
    while (pos.* < source.len) {
        const line_start = pos.*;
        var line_end = line_start;
        while (line_end < source.len and source[line_end] != '\n') : (line_end += 1) {}
        const cur_line_no = line_no.*;
        pos.* = if (line_end < source.len) line_end + 1 else source.len;
        line_no.* += 1;

        const raw_line = trimCr(source[line_start..line_end]);
        const j = findCodeStart(raw_line, &in_block_comment) orelse continue;
        return .{
            .text = std.mem.trimEnd(u8, raw_line[j..], " \t"),
            .start_byte = line_start + j,
            .end_byte = line_end,
            .line_no = cur_line_no,
        };
    }
    return null;
}

fn parseGuardIfndef(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "#")) return null;
    const after_hash = std.mem.trimStart(u8, line[1..], " \t");
    if (!std.mem.startsWith(u8, after_hash, "ifndef")) return null;
    const rest = after_hash["ifndef".len..];
    if (rest.len == 0 or (rest[0] != ' ' and rest[0] != '\t')) return null;
    const name = std.mem.trim(u8, rest, " \t");
    if (name.len == 0) return null;
    for (name) |c| {
        if (!isIdentChar(c)) return null;
    }
    return name;
}

fn isGuardDefine(line: []const u8, guard_name: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "#")) return false;
    const after_hash = std.mem.trimStart(u8, line[1..], " \t");
    if (!std.mem.startsWith(u8, after_hash, "define")) return false;
    const rest = after_hash["define".len..];
    if (rest.len == 0 or (rest[0] != ' ' and rest[0] != '\t')) return false;
    return std.mem.eql(u8, std.mem.trim(u8, rest, " \t"), guard_name);
}

fn isPragmaOnce(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "#")) return false;
    const after_hash = std.mem.trimStart(u8, line[1..], " \t");
    if (!std.mem.startsWith(u8, after_hash, "pragma")) return false;
    const rest = after_hash["pragma".len..];
    if (rest.len == 0 or (rest[0] != ' ' and rest[0] != '\t')) return false;
    return std.mem.eql(u8, std.mem.trim(u8, rest, " \t"), "once");
}

fn firstEffectiveDirective(source: []const u8) ?LineInfo {
    var pos: usize = if (std.mem.startsWith(u8, source, utf8_bom)) utf8_bom.len else 0;
    var line_no: usize = 1;
    const first = nextCodeLine(source, &pos, &line_no) orelse return null;
    if (isPragmaOnce(first.text)) return nextCodeLine(source, &pos, &line_no);
    const guard_name = parseGuardIfndef(first.text) orelse return first;
    const second = nextCodeLine(source, &pos, &line_no) orelse return first;
    if (!isGuardDefine(second.text, guard_name)) return first;
    return nextCodeLine(source, &pos, &line_no);
}

pub fn run(ctx: *Context) interface.CheckError!void {
    const source = ctx.source;
    if (source.len == 0) return;

    if (hasPosixTrigger(source)) {
        const target = firstEffectiveDirective(source) orelse return;
        if (!std.mem.eql(u8, target.text, POSIX_DEFINE)) {
            try ctx.report(
                "c/posix-source-first-line",
                .{
                    .start_byte = target.start_byte,
                    .end_byte = target.end_byte,
                    .start_line = target.line_no,
                    .start_col = 1,
                    .end_line = target.line_no,
                    .end_col = @max(1, target.text.len + 1),
                },
                "POSIX feature test macro must be defined on the first line",
                "Add '#define _POSIX_C_SOURCE 200809L' before any includes",
            );
        }
    }

    try text_rules.run(ctx, .{
        .indent = .tabs,
        .max_line_len = 80,
        .line_len_message = "Line exceeds 80 columns",
    });
}

test "c/posix-source-first-line success" {
    const valid_src =
        "#define _POSIX_C_SOURCE 200809L\n" ++
        "#include <unistd.h>\n" ++
        "int main(void) { return 0; }\n";
    var diags = std.ArrayList(diagnostic.Diagnostic).empty;
    var ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "test.c",
        .source = valid_src,
        .diagnostics = &diags,
    };
    try run(&ctx);
    defer diags.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
}

test "c/posix-source-first-line failure" {
    const invalid_src =
        "#include <unistd.h>\n" ++
        "#define _POSIX_C_SOURCE 200809L\n" ++
        "int main(void) { return 0; }\n";
    var diags = std.ArrayList(diagnostic.Diagnostic).empty;
    var ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "test.c",
        .source = invalid_src,
        .diagnostics = &diags,
    };
    try run(&ctx);
    defer diags.deinit(std.testing.allocator);
    try std.testing.expect(diags.items.len > 0);
    try std.testing.expectEqualStrings("c/posix-source-first-line", diags.items[0].rule_id);
    try std.testing.expectEqual(@as(usize, 1), diags.items[0].span.start_line);
}

test "style/indent requires tabs and skips comment continuations" {
    const src =
        "int main(void) {\n" ++
        "    int x = 1;\n" ++
        "\tint y = 2;\n" ++
        "/*\n" ++
        " * top-level doc comment\n" ++
        " *\n" ++
        " */\n" ++
        "\t/*\n" ++
        "\t * indented comment continuation\n" ++
        "\t *\n" ++
        "\t */\n" ++
        "\t* another continuation\n" ++
        "\t int z = 3;\n" ++
        "}\n";
    var diags = std.ArrayList(diagnostic.Diagnostic).empty;
    var ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "test.c",
        .source = src,
        .diagnostics = &diags,
    };
    try run(&ctx);
    defer diags.deinit(std.testing.allocator);

    // Line 2 (4 spaces) and Line 8 (tab + space) fail.
    // Lines 5 and 7 (comment continuation with "\t* ") pass.
    var indent_errors: usize = 0;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "style/indent")) {
            indent_errors += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), indent_errors);
}

test "style/line-length failure over 80 columns with tabs" {
    // 20 tabs = 80 cols. One more character 'x' makes it 81 cols.
    const long_line = "\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\tx\n";
    var diags = std.ArrayList(diagnostic.Diagnostic).empty;
    var ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "test.c",
        .source = long_line,
        .diagnostics = &diags,
    };
    try run(&ctx);
    defer diags.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqualStrings("style/line-length", diags.items[0].rule_id);
    try std.testing.expectEqual(@as(usize, 81), diags.items[0].span.start_col);
}

test "c/posix-source-first-line ignores comments and string literals" {
    const src =
        "/*\n" ++
        " * Example: #include <unistd.h>\n" ++
        " * Also mentions _POSIX_C_SOURCE.\n" ++
        " */\n" ++
        "// #include <fcntl.h>\n" ++
        "const char *s = \"<unistd.h> _POSIX_C_SOURCE\";\n" ++
        "int main(void) { return 0; }\n";
    var diags = std.ArrayList(diagnostic.Diagnostic).empty;
    var ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "test.c",
        .source = src,
        .diagnostics = &diags,
    };
    try run(&ctx);
    defer diags.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
}

test "c/posix-source-first-line allows license comment and header guard" {
    const src =
        "/*\n" ++
        " * MIT License\n" ++
        " */\n" ++
        "#ifndef MY_MOD_H\n" ++
        "#define MY_MOD_H\n" ++
        "#define _POSIX_C_SOURCE 200809L\n" ++
        "#include <unistd.h>\n" ++
        "#endif\n";
    var diags = std.ArrayList(diagnostic.Diagnostic).empty;
    var ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "my_mod.h",
        .source = src,
        .diagnostics = &diags,
    };
    try run(&ctx);
    defer diags.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
}

test "c/posix-source-first-line flags missing define inside header guard" {
    const src =
        "/* License */\n" ++
        "#ifndef MY_MOD_H\n" ++
        "#define MY_MOD_H\n" ++
        "#include <unistd.h>\n" ++
        "#endif\n";
    var diags = std.ArrayList(diagnostic.Diagnostic).empty;
    var ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "my_mod.h",
        .source = src,
        .diagnostics = &diags,
    };
    try run(&ctx);
    defer diags.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqualStrings("c/posix-source-first-line", diags.items[0].rule_id);
    try std.testing.expectEqual(@as(usize, 4), diags.items[0].span.start_line);
}

test "c/posix-source-first-line handles BOM, CRLF, pragma once, and macro text" {
    const bom_ok =
        "\xEF\xBB\xBF#define _POSIX_C_SOURCE 200809L\n" ++
        "#include <unistd.h>\n";
    const crlf_ok =
        "#define _POSIX_C_SOURCE 200809L\r\n" ++
        "#include <unistd.h>\r\n";
    const pragma_ok =
        "/*\n" ++
        " * Multi-line license\n" ++
        " */\n" ++
        "#pragma once\n" ++
        "#define _POSIX_C_SOURCE 200809L\n" ++
        "#include <unistd.h>\n";
    const macro_no_trigger =
        "#define NOTE_INC(x) #include <unistd.h>\n" ++
        "int main(void) { return 0; }\n";

    const ok_cases = [_][]const u8{ bom_ok, crlf_ok, pragma_ok, macro_no_trigger };
    for (ok_cases) |src| {
        var diags = std.ArrayList(diagnostic.Diagnostic).empty;
        defer diags.deinit(std.testing.allocator);
        var ctx = Context{
            .allocator = std.testing.allocator,
            .file_path = "edge.h",
            .source = src,
            .diagnostics = &diags,
        };
        try run(&ctx);
        for (diags.items) |d| {
            try std.testing.expect(!std.mem.eql(u8, d.rule_id, "c/posix-source-first-line"));
        }
    }

    const pragma_bad =
        "#pragma once\n" ++
        "#include <unistd.h>\n";
    var bad_diags = std.ArrayList(diagnostic.Diagnostic).empty;
    defer bad_diags.deinit(std.testing.allocator);
    var bad_ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "bad.h",
        .source = pragma_bad,
        .diagnostics = &bad_diags,
    };
    try run(&bad_ctx);
    try std.testing.expectEqual(@as(usize, 1), bad_diags.items.len);
    try std.testing.expectEqualStrings("c/posix-source-first-line", bad_diags.items[0].rule_id);
    try std.testing.expectEqual(@as(usize, 2), bad_diags.items[0].span.start_line);
}
