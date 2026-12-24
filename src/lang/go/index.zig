const std = @import("std");
const ts = @import("../../core/ts.zig");
const table = @import("../../core/table.zig");
const interface = @import("../interface.zig");
const suppression = @import("../../core/suppression.zig");
const diagnostic = @import("../../core/diagnostic.zig");
const Context = interface.Context;
const Language = interface.Language;
pub const raw_rules = @import("raw_rules.zig");
pub const ast_rules = @import("ast_rules.zig");

const raw_rules_embedded = @embedFile("raw_rules.zig");
const ast_rules_embedded = @embedFile("ast_rules.zig");
const index_embedded = @embedFile("index.zig");

fn getGrammar() ?*const ts.c.TSLanguage {
    return ts.tree_sitter_go();
}

fn runRawChecks(ctx: *Context) interface.CheckError!void {
    if (try raw_rules.checkNulByteFuse(ctx)) return;

    var rejected: std.ArrayList(suppression.Rejected) = .empty;
    defer rejected.deinit(ctx.allocator);

    const arena = ctx.allocator;
    const map = try arena.create(suppression.Map);
    map.* = try suppression.parse(ctx.allocator, ctx.source, .{
        .block_open = "/*",
        .block_close = "*/",
    }, &rejected);
    ctx.suppressions = map;

    for (rejected.items) |item| {
        try reportRejection(ctx, item);
    }

    try raw_rules.run(ctx);
}

fn reportRejection(ctx: *Context, item: suppression.Rejected) interface.CheckError!void {
    const span = diagnostic.Span{
        .start_byte = 0,
        .end_byte = 0,
        .start_line = item.line,
        .start_col = 1,
        .end_line = item.line,
        .end_col = 1,
    };
    switch (item.reason) {
        .misplaced_file_directive => try ctx.report(
            "codestyle/misplaced-file-suppression",
            span,
            "File-level suppression directive appears after non-comment code",
            "Move file suppression directives to the top of the file before any code",
        ),
        .unknown_rule_id => try ctx.report(
            "codestyle/invalid-suppression-id",
            span,
            "Suppression directive specifies an unknown rule ID",
            "Verify spelling of the rule ID against the canonical catalog",
        ),
        .heuristic_without_reason => try ctx.report(
            "codestyle/missing-suppression-reason",
            span,
            "Suppression of a heuristic rule lacks a reason",
            "Add 'reason=...' to the directive so the exception is reviewable",
        ),
        .fuse_not_suppressible => try ctx.report(
            "codestyle/invalid-suppression-id",
            span,
            "Input fuses cannot be suppressed by a directive",
            "Remove the directive and fix the input instead",
        ),
    }
}

fn runAstChecks(ctx: *Context, tree: ?*const ts.c.TSTree) interface.CheckError!void {
    if (raw_rules.isGoMod(ctx.file_path)) return;
    const t = tree orelse return;
    const root = ts.c.ts_tree_root_node(t);
    if (ts.hasError(root)) {
        const span = ts.getNodeSpan(root);
        try ctx.report(
            "go/syntax-error",
            .{
                .start_byte = span.start_byte,
                .end_byte = span.end_byte,
                .start_line = 1,
                .start_col = 1,
                .end_line = span.end_line,
                .end_col = span.end_col,
            },
            "Source file does not parse",
            "Fix the syntax error before running the analyzer",
        );
        return;
    }
    try ast_rules.run(ctx, root);
}

pub const go_language = Language{
    .id = "go",
    .extensions = &.{".go"},
    .filenames = &.{"go.mod"},
    .get_grammar = getGrammar,
    .run_raw_checks = runRawChecks,
    .run_ast_checks = runAstChecks,
    .text = .{
        .indent = .tabs,
        .max_line_len = 100,
        .line_len_message = "Line exceeds 100 columns",
        .skip_url_comments = true,
        .skip_go_generate = true,
    },
};

fn isRuleId(candidate: []const u8) bool {
    if (candidate.len == 0) return false;
    var slash: ?usize = null;
    for (candidate, 0..) |ch, i| {
        if (ch == '/') {
            if (slash != null) return false;
            slash = i;
            continue;
        }
        if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\\') return false;
    }
    const split = slash orelse return false;
    if (split == 0 or split + 1 == candidate.len) return false;
    const family = candidate[0..split];
    const known = [_][]const u8{
        "go", "style", "security", "complexity", "migration", "codestyle",
    };
    for (known) |k| {
        if (std.mem.eql(u8, family, k)) return true;
    }
    return false;
}

fn collectSourceRuleIds(
    allocator: std.mem.Allocator,
    src: []const u8,
    ids: *std.ArrayList([]const u8),
) !void {
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        if (src[i] != '"') continue;
        const start = i + 1;
        var end = start;
        while (end < src.len and src[end] != '"') : (end += 1) {}
        if (end >= src.len) break;
        const candidate = src[start..end];
        if (isRuleId(candidate)) {
            try ids.append(allocator, candidate);
        }
        i = end;
    }
}

test "every rule id in the Go rule sources is registered without duplicates" {
    var ids = std.ArrayList([]const u8).empty;
    defer ids.deinit(std.testing.allocator);

    try collectSourceRuleIds(std.testing.allocator, raw_rules_embedded, &ids);
    try collectSourceRuleIds(std.testing.allocator, ast_rules_embedded, &ids);
    try collectSourceRuleIds(std.testing.allocator, index_embedded, &ids);

    try std.testing.expect(ids.items.len > 0);
    for (ids.items) |id| {
        if (table.findRule(id) == null) {
            std.debug.print(
                "rule id '{s}' is emitted by the Go rules but missing from table.zig\n",
                .{id},
            );
            return error.UnregisteredRuleId;
        }
    }

    for (table.rules, 0..) |r, i| {
        for (table.rules[i + 1 ..]) |other| {
            if (std.mem.eql(u8, r.id, other.id)) return error.DuplicateRuleId;
        }
    }
}

test {
    _ = raw_rules;
    _ = ast_rules;
}
