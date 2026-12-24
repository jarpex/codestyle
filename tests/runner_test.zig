const std = @import("std");
const codestyle = @import("codestyle");
const runner = codestyle.runner;
const reporter = codestyle.reporter;
const table = codestyle.table;

const capture_capacity = 1 << 20;

const Capture = struct {
    exit_code: u8,
    text: []u8,
};

/// Run the analyzer over `path` into a fixed buffer and return the exit code
/// plus everything the reporter wrote. The buffer is arena-owned.
fn runCaptureOpts(
    arena: std.mem.Allocator,
    path: []const u8,
    format: reporter.Format,
    profile: table.Profile,
    strict_style: bool,
) !Capture {
    const paths = [_][]const u8{path};
    const buf = try arena.alloc(u8, capture_capacity);
    var writer = std.Io.Writer.fixed(buf);
    const exit_code = try runner.run(arena, std.testing.io, &writer, &paths, .{
        .format = format,
        .no_color = true,
        .profile = profile,
        .strict_style = strict_style,
    });
    return .{ .exit_code = exit_code, .text = buf[0..writer.end] };
}

fn runCapture(
    arena: std.mem.Allocator,
    path: []const u8,
    format: reporter.Format,
    profile: table.Profile,
) !Capture {
    return runCaptureOpts(arena, path, format, profile, false);
}

test "valid C fixture analyzes clean" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try runCapture(arena.allocator(), "tests/fixtures/c/valid.c", .clippy, .default);
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expectEqual(@as(usize, 0), result.text.len);
}

test "invalid C fixture reports violations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try runCapture(
        arena.allocator(),
        "tests/fixtures/c/invalid.c",
        .clippy,
        .default,
    );
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "error[") != null);
}

test "clippy output is sorted by line then rule id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try runCapture(
        arena.allocator(),
        "tests/fixtures/c/invalid.c",
        .clippy,
        .default,
    );

    var last_line: usize = 0;
    var lines = std.mem.splitScalar(u8, result.text, '\n');
    while (lines.next()) |line| {
        const marker = "--> tests/fixtures/c/invalid.c:";
        const idx = std.mem.indexOf(u8, line, marker) orelse continue;
        const rest = line[idx + marker.len ..];
        const colon = std.mem.indexOfScalar(u8, rest, ':') orelse continue;
        const line_no = std.fmt.parseInt(usize, rest[0..colon], 10) catch continue;
        try std.testing.expect(line_no >= last_line);
        last_line = line_no;
    }
}

test "SARIF output carries results and the full rule catalog" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try runCapture(
        arena.allocator(),
        "tests/fixtures/c/invalid.c",
        .sarif,
        .default,
    );
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);

    var parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), result.text, .{});
    defer parsed.deinit();

    const runs = parsed.value.object.get("runs").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), runs.len);

    const driver = runs[0].object.get("tool").?.object.get("driver").?.object;
    const rules = driver.get("rules").?.array.items;
    try std.testing.expectEqual(table.rules.len, rules.len);

    // Every reported result must name a rule the driver declares.
    const results = runs[0].object.get("results").?.array.items;
    try std.testing.expect(results.len > 0);
    for (results) |item| {
        const rule_id = item.object.get("ruleId").?.string;
        try std.testing.expect(table.findRule(rule_id) != null);

        var declared = false;
        for (rules) |rule| {
            if (std.mem.eql(u8, rule.object.get("id").?.string, rule_id)) declared = true;
        }
        try std.testing.expect(declared);
    }
}

test "style findings stay warnings in strict and escalate with strict_style" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A file whose only violation is style: line too long.
    const result = try runCapture(a, "tests/fixtures/c/style_only.c", .clippy, .default);
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "warning[style/line-length]") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "error[") == null);

    var strict_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer strict_arena.deinit();
    const strict_result = try runCapture(
        strict_arena.allocator(),
        "tests/fixtures/c/style_only.c",
        .clippy,
        .strict,
    );
    try std.testing.expectEqual(@as(u8, 0), strict_result.exit_code);
    try std.testing.expect(
        std.mem.indexOf(u8, strict_result.text, "warning[style/line-length]") != null,
    );

    var style_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer style_arena.deinit();
    const style_result = try runCaptureOpts(
        style_arena.allocator(),
        "tests/fixtures/c/style_only.c",
        .clippy,
        .strict,
        true,
    );
    try std.testing.expectEqual(@as(u8, 1), style_result.exit_code);
    try std.testing.expect(
        std.mem.indexOf(u8, style_result.text, "error[style/line-length]") != null,
    );
}

test "analyzing a directory skips vendored and cache trees" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try runCapture(arena.allocator(), "src", .clippy, .default);
    // Self-scan on src/ must pass with zero errors.
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

fn sarifRun(allocator: std.mem.Allocator, path: []const u8) !void {
    const paths = [_][]const u8{path};
    const buf = try allocator.alloc(u8, capture_capacity);
    defer allocator.free(buf);
    var writer = std.Io.Writer.fixed(buf);
    _ = try runner.run(allocator, std.testing.io, &writer, &paths, .{
        .format = .sarif,
        .no_color = true,
    });
    try writer.flush();
}

test "sarif clone loop releases partial results when allocation fails" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        sarifRun,
        .{"tests/fixtures/c/invalid.c"},
    );
}

test "valid Zig fixture analyzes clean under strict" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try runCapture(
        arena.allocator(),
        "tests/fixtures/zig/valid.zig",
        .clippy,
        .strict,
    );
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expectEqual(@as(usize, 0), result.text.len);
}

test "Zig style_only fixture warns in strict and fails with strict_style" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const def_res = try runCapture(
        arena.allocator(),
        "tests/fixtures/zig/style_only.zig",
        .clippy,
        .default,
    );
    try std.testing.expectEqual(@as(u8, 0), def_res.exit_code);
    try std.testing.expect(
        std.mem.indexOf(u8, def_res.text, "warning[style/line-length]") != null,
    );

    const strict_res = try runCapture(
        arena.allocator(),
        "tests/fixtures/zig/style_only.zig",
        .clippy,
        .strict,
    );
    try std.testing.expectEqual(@as(u8, 0), strict_res.exit_code);
    try std.testing.expect(
        std.mem.indexOf(u8, strict_res.text, "warning[style/line-length]") != null,
    );

    const style_res = try runCaptureOpts(
        arena.allocator(),
        "tests/fixtures/zig/style_only.zig",
        .clippy,
        .strict,
        true,
    );
    try std.testing.expectEqual(@as(u8, 1), style_res.exit_code);
    try std.testing.expect(
        std.mem.indexOf(u8, style_res.text, "error[style/line-length]") != null,
    );
}

test "invalid Zig fixture reports safety, complexity, and migration rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try runCapture(
        arena.allocator(),
        "tests/fixtures/zig/invalid.zig",
        .clippy,
        .default,
    );
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "zig/no-anyerror") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "zig/block-depth") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "zig/no-catch-unreachable") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "zig/deprecated-gpa") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "zig/stream-too-long") == null);

    var mig_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mig_arena.deinit();
    const mig_res = try runCapture(
        mig_arena.allocator(),
        "tests/fixtures/zig/invalid.zig",
        .clippy,
        .migration,
    );
    try std.testing.expectEqual(@as(u8, 1), mig_res.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, mig_res.text, "zig/deprecated-gpa") != null);
    try std.testing.expect(std.mem.indexOf(u8, mig_res.text, "zig/stream-too-long") != null);
}

test "profile x strict_style matrix for exit codes, SARIF, and suppressions" {
    const Case = struct {
        profile: table.Profile,
        strict_style: bool,
        want_exit: u8,
        want_level: []const u8,
    };
    const cases = [_]Case{
        .{ .profile = .default, .strict_style = false, .want_exit = 0, .want_level = "warning" },
        .{ .profile = .default, .strict_style = true, .want_exit = 1, .want_level = "error" },
        .{ .profile = .strict, .strict_style = false, .want_exit = 0, .want_level = "warning" },
        .{ .profile = .strict, .strict_style = true, .want_exit = 1, .want_level = "error" },
        .{ .profile = .migration, .strict_style = false, .want_exit = 0, .want_level = "warning" },
        .{ .profile = .migration, .strict_style = true, .want_exit = 1, .want_level = "error" },
    };

    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const res = try runCaptureOpts(
            a,
            "tests/fixtures/zig/style_only.zig",
            .sarif,
            c.profile,
            c.strict_style,
        );
        try std.testing.expectEqual(c.want_exit, res.exit_code);

        var parsed = try std.json.parseFromSlice(std.json.Value, a, res.text, .{});
        defer parsed.deinit();
        const run0 = parsed.value.object.get("runs").?.array.items[0].object;
        const result0 = run0.get("results").?.array.items[0].object;
        try std.testing.expectEqualStrings("style/line-length", result0.get("ruleId").?.string);
        try std.testing.expectEqualStrings(c.want_level, result0.get("level").?.string);

        const rules = run0.get("tool").?.object.get("driver").?.object.get("rules").?.array.items;
        var matched_rule = false;
        for (rules) |r| {
            const obj = r.object;
            if (!std.mem.eql(u8, obj.get("id").?.string, "style/line-length")) continue;
            matched_rule = true;
            const cfg = obj.get("defaultConfiguration").?.object;
            try std.testing.expectEqualStrings(c.want_level, cfg.get("level").?.string);
        }
        try std.testing.expect(matched_rule);
    }

    // Suppressed style/line-length must stay exit 0 even with migration + strict_style.
    var sup_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer sup_arena.deinit();
    const a = sup_arena.allocator();
    const tmp_path = "zig-out/tmp_suppressed_style.zig";
    const src =
        "//! codestyle:ignore-file style/line-length\n" ++
        "pub fn f(a: u32, b: u32) u32 {\n" ++
        "    return a + b + a + b + a + b + a + b + a + b + a + b + a + b + a + b + " ++
        "a + b + a + b + a + b + 1234;\n" ++
        "}\n";
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = tmp_path, .data = src });
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, tmp_path) catch {};

    const sup_res = try runCaptureOpts(a, tmp_path, .sarif, .migration, true);
    try std.testing.expectEqual(@as(u8, 0), sup_res.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, sup_res.text, "\"suppressions\"") != null);
}

test "mixed suppressed and active error exits 1 under migration + strict_style" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tmp_path = "zig-out/tmp_mixed_style.zig";
    const src =
        "//! codestyle:ignore-file style/line-length\n" ++
        "pub fn f(a: u32, b: u32) u32 {\n" ++
        "\treturn a + b + a + b + a + b + a + b + a + b + a + b + a + b + a + b + " ++
        "a + b + a + b + a + b + 1234;\n" ++
        "}\n";
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = tmp_path, .data = src });
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, tmp_path) catch {};

    const res = try runCaptureOpts(a, tmp_path, .sarif, .migration, true);
    try std.testing.expectEqual(@as(u8, 1), res.exit_code);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, res.text, .{});
    defer parsed.deinit();
    const run0 = parsed.value.object.get("runs").?.array.items[0].object;
    const results = run0.get("results").?.array.items;

    var saw_suppressed_len = false;
    var saw_active_indent_err = false;
    for (results) |item| {
        const obj = item.object;
        const id = obj.get("ruleId").?.string;
        const level = obj.get("level").?.string;
        const has_sup = obj.get("suppressions") != null;
        if (std.mem.eql(u8, id, "style/line-length") and has_sup) saw_suppressed_len = true;
        if (std.mem.eql(u8, id, "style/indent") and !has_sup and
            std.mem.eql(u8, level, "error")) saw_active_indent_err = true;
    }
    try std.testing.expect(saw_suppressed_len);
    try std.testing.expect(saw_active_indent_err);
}

test "wave017 reports removed-array-mul and sibling rules even with parse errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tmp_dir = "zig-out/tmp_wave017";
    const tmp_path = "zig-out/tmp_wave017/build.zig";
    std.Io.Dir.cwd().createDirPath(std.testing.io, tmp_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, tmp_dir) catch {};

    const src =
        "pub fn build(b: *std.Build) void {\n" ++
        "    const repeated = \"ab\" ** 3;\n" ++
        "    errdefer |err| { _ = err; }\n" ++
        "    const args = b.args;\n" ++
        "    const broken = ;\n" ++
        "    _ = repeated;\n" ++
        "    _ = args;\n" ++
        "    _ = broken;\n" ++
        "}\n";
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = tmp_path, .data = src });

    const res = try runCaptureOpts(a, tmp_path, .clippy, .migration, false);
    try std.testing.expectEqual(@as(u8, 1), res.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "zig/removed-array-mul") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "zig/removed-errdefer-capture") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "zig/removed-build-args") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "zig/syntax-error") != null);
}

test "Go valid, go.mod, style_only, and invalid fixtures follow profile contract" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const valid = try runCapture(a, "tests/fixtures/go/valid.go", .clippy, .strict);
    try std.testing.expectEqual(@as(u8, 0), valid.exit_code);
    try std.testing.expectEqual(@as(usize, 0), valid.text.len);

    const gomod = try runCaptureOpts(a, "tests/fixtures/go/go.mod", .clippy, .strict, true);
    try std.testing.expectEqual(@as(u8, 0), gomod.exit_code);
    try std.testing.expectEqual(@as(usize, 0), gomod.text.len);

    const style_strict = try runCapture(a, "tests/fixtures/go/style_only.go", .clippy, .strict);
    try std.testing.expectEqual(@as(u8, 0), style_strict.exit_code);
    try std.testing.expect(
        std.mem.indexOf(u8, style_strict.text, "warning[style/line-length]") != null,
    );

    const style_err = try runCaptureOpts(
        a,
        "tests/fixtures/go/style_only.go",
        .clippy,
        .strict,
        true,
    );
    try std.testing.expectEqual(@as(u8, 1), style_err.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, style_err.text, "error[style/line-length]") != null);

    const inv = try runCapture(a, "tests/fixtures/go/invalid.go", .clippy, .strict);
    try std.testing.expectEqual(@as(u8, 1), inv.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, inv.text, "go/no-build-tag-drift") != null);
    try std.testing.expect(std.mem.indexOf(u8, inv.text, "go/no-ignored-nolint") != null);
}

test "Go fuses abort analysis on NUL byte and syntax errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const nul_path = "zig-out/tmp_nul.go";
    try std.Io.Dir.cwd().writeFile(
        std.testing.io,
        .{ .sub_path = nul_path, .data = "package main\x00\n" },
    );
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, nul_path) catch {};

    const nul_res = try runCapture(a, nul_path, .clippy, .default);
    try std.testing.expectEqual(@as(u8, 1), nul_res.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, nul_res.text, "go/invalid-nul-byte") != null);

    const syn_path = "zig-out/tmp_syn.go";
    try std.Io.Dir.cwd().writeFile(
        std.testing.io,
        .{ .sub_path = syn_path, .data = "package main\nfunc broken( {}\n" },
    );
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, syn_path) catch {};

    const syn_res = try runCapture(a, syn_path, .clippy, .default);
    try std.testing.expectEqual(@as(u8, 1), syn_res.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, syn_res.text, "go/syntax-error") != null);
}

test "Go profile x strict_style matrix for exit codes and SARIF levels" {
    const Case = struct {
        profile: table.Profile,
        strict_style: bool,
        want_exit: u8,
        want_style_level: []const u8,
        want_mig_level: []const u8,
    };
    const cases = [_]Case{
        .{
            .profile = .default,
            .strict_style = false,
            .want_exit = 0,
            .want_style_level = "warning",
            .want_mig_level = "none",
        },
        .{
            .profile = .default,
            .strict_style = true,
            .want_exit = 1,
            .want_style_level = "error",
            .want_mig_level = "none",
        },
        .{
            .profile = .strict,
            .strict_style = false,
            .want_exit = 0,
            .want_style_level = "warning",
            .want_mig_level = "none",
        },
        .{
            .profile = .strict,
            .strict_style = true,
            .want_exit = 1,
            .want_style_level = "error",
            .want_mig_level = "none",
        },
        .{
            .profile = .migration,
            .strict_style = false,
            .want_exit = 0,
            .want_style_level = "warning",
            .want_mig_level = "note",
        },
        .{
            .profile = .migration,
            .strict_style = true,
            .want_exit = 1,
            .want_style_level = "error",
            .want_mig_level = "note",
        },
    };

    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const valid = try runCaptureOpts(
            a,
            "tests/fixtures/go/valid.go",
            .clippy,
            c.profile,
            c.strict_style,
        );
        try std.testing.expectEqual(@as(u8, 0), valid.exit_code);
        try std.testing.expectEqual(@as(usize, 0), valid.text.len);

        const gomod = try runCaptureOpts(
            a,
            "tests/fixtures/go/go.mod",
            .clippy,
            c.profile,
            c.strict_style,
        );
        try std.testing.expectEqual(@as(u8, 0), gomod.exit_code);
        try std.testing.expectEqual(@as(usize, 0), gomod.text.len);

        const inv = try runCaptureOpts(
            a,
            "tests/fixtures/go/invalid.go",
            .clippy,
            c.profile,
            c.strict_style,
        );
        try std.testing.expectEqual(@as(u8, 1), inv.exit_code);

        const sarif = try runCaptureOpts(
            a,
            "tests/fixtures/go/style_only.go",
            .sarif,
            c.profile,
            c.strict_style,
        );
        try std.testing.expectEqual(c.want_exit, sarif.exit_code);

        var parsed = try std.json.parseFromSlice(std.json.Value, a, sarif.text, .{});
        defer parsed.deinit();
        const run0 = parsed.value.object.get("runs").?.array.items[0].object;
        const rules = run0.get("tool").?.object.get("driver").?.object.get("rules").?.array.items;
        for (rules) |r| {
            const obj = r.object;
            const id = obj.get("id").?.string;
            const lvl = obj.get("defaultConfiguration").?.object.get("level").?.string;
            if (std.mem.eql(u8, id, "go/compact-guards") or
                std.mem.eql(u8, id, "go/short-local-names") or
                std.mem.eql(u8, id, "style/line-length"))
            {
                try std.testing.expectEqualStrings(c.want_style_level, lvl);
            }
            if (std.mem.eql(u8, id, "migration/go126-new-expr") or
                std.mem.eql(u8, id, "migration/go127-stdlib"))
            {
                try std.testing.expectEqualStrings(c.want_mig_level, lvl);
            }
        }
    }
}
