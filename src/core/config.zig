const std = @import("std");

pub const FnNamingStyle = enum {
    camel_case,
    snake_case,
};

/// Path patterns that opt out of one rule. A pattern matches a file path when
/// it equals the path, ends with the pattern, or contains it.
pub const Allowlists = struct {
    /// Modules that own the C ABI: unchecked casts, `extern "c"`, and
    /// `@cImport` are allowed there and nowhere else.
    unsafe_casts: []const []const u8 = &.{},
    /// Files allowed to use `@"..."` identifiers.
    raw_identifiers: []const []const u8 = &.{},
    /// Files allowed to call `std.posix` and `std.os.linux` directly.
    direct_posix: []const []const u8 = &.{},
    /// Function names exempt from `zig/fn-naming`, on top of `main` and
    /// C-ABI functions. Entries are exact names, not paths.
    fn_naming: []const []const u8 = &.{},
    /// Go files allowed to use `unsafe.Pointer`, `uintptr` arithmetic, and cgo.
    go_ffi: []const []const u8 = &.{},
    /// Naming convention for Zig functions (`camel_case` matches Zig std).
    fn_naming_style: FnNamingStyle = .camel_case,

    pub fn matches(list: []const []const u8, file_path: []const u8) bool {
        for (list) |pattern| {
            if (std.mem.eql(u8, pattern, file_path)) return true;
            if (std.mem.endsWith(u8, file_path, pattern)) return true;
            if (std.mem.find(u8, file_path, pattern) != null) return true;
        }
        return false;
    }

    pub fn allowsFfi(self: Allowlists, file_path: []const u8) bool {
        return matches(self.unsafe_casts, file_path);
    }

    pub fn allowsRawIdentifier(self: Allowlists, file_path: []const u8) bool {
        return matches(self.raw_identifiers, file_path);
    }

    pub fn allowsDirectPosix(self: Allowlists, file_path: []const u8) bool {
        return matches(self.direct_posix, file_path);
    }

    pub fn allowsGoFfi(self: Allowlists, file_path: []const u8) bool {
        return matches(self.go_ffi, file_path);
    }

    /// True when `name` is listed in `fn_naming`. Entries are exact names.
    pub fn allowsFnName(self: Allowlists, name: []const u8) bool {
        for (self.fn_naming) |allowed| {
            if (std.mem.eql(u8, allowed, name)) return true;
        }
        return false;
    }
};

pub const default_allowlists = Allowlists{};

const config_file = ".codestyle.json";

const FileConfig = struct {
    unsafe_casts: ?[][]const u8 = null,
    raw_identifiers: ?[][]const u8 = null,
    direct_posix: ?[][]const u8 = null,
    fn_naming: ?[][]const u8 = null,
    go_ffi: ?[][]const u8 = null,
    fn_naming_style: ?[]const u8 = null,
};

/// Load `.codestyle.json` from the project root. A missing file yields the
/// embedded defaults; a file that does not parse is an error, because a
/// silently ignored config makes the run disagree with the author's intent.
///
/// The returned lists are copied into `allocator`, so they outlive the parsed
/// JSON and the caller owns nothing beyond the run.
pub const LoadError = std.Io.Dir.ReadFileAllocError ||
    std.json.ParseError(std.json.Scanner) ||
    error{InvalidFnNamingStyle};

fn parseFnNamingStyle(raw: ?[]const u8, fallback: FnNamingStyle) LoadError!FnNamingStyle {
    const value = raw orelse return fallback;
    if (std.mem.eql(u8, value, "camel_case")) return .camel_case;
    if (std.mem.eql(u8, value, "snake_case")) return .snake_case;
    return error.InvalidFnNamingStyle;
}

pub fn load(allocator: std.mem.Allocator, io: std.Io, root: []const u8) LoadError!Allowlists {
    var result = default_allowlists;

    const path = try std.Io.Dir.path.join(allocator, &.{ root, config_file });
    defer allocator.free(path);

    const text = std.Io.Dir.cwd()
        .readFileAlloc(io, path, allocator, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return result,
        else => return err,
    };
    defer allocator.free(text);

    const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    var parsed = try std.json.parseFromSlice(FileConfig, allocator, text, parse_options);
    defer parsed.deinit();

    const cfg = parsed.value;
    result.unsafe_casts = try adopt(allocator, cfg.unsafe_casts, result.unsafe_casts);
    result.raw_identifiers = try adopt(allocator, cfg.raw_identifiers, result.raw_identifiers);
    result.direct_posix = try adopt(allocator, cfg.direct_posix, result.direct_posix);
    result.fn_naming = try adopt(allocator, cfg.fn_naming, result.fn_naming);
    result.go_ffi = try adopt(allocator, cfg.go_ffi, result.go_ffi);
    result.fn_naming_style = try parseFnNamingStyle(cfg.fn_naming_style, result.fn_naming_style);

    return result;
}

/// Copy a configured list, or keep `fallback` when the key is absent.
fn adopt(
    allocator: std.mem.Allocator,
    configured: ?[][]const u8,
    fallback: []const []const u8,
) std.mem.Allocator.Error![]const []const u8 {
    const source = configured orelse return fallback;

    const out = try allocator.alloc([]const u8, source.len);
    for (source, 0..) |item, i| out[i] = try allocator.dupe(u8, item);
    return out;
}

test "embedded defaults are empty" {
    const a = default_allowlists;
    try std.testing.expect(!a.allowsFfi("src/core/ts.zig"));
    try std.testing.expect(!a.allowsRawIdentifier("src/core/ts.zig"));
    try std.testing.expect(!a.allowsDirectPosix("src/core/runner.zig"));
    try std.testing.expectEqual(@as(usize, 0), a.fn_naming.len);
}

test "pattern match accepts a full path, a suffix and a substring" {
    const list = [_][]const u8{"src/core/ts.zig"};
    try std.testing.expect(Allowlists.matches(&list, "src/core/ts.zig"));
    try std.testing.expect(Allowlists.matches(&list, "/repo/src/core/ts.zig"));
    try std.testing.expect(!Allowlists.matches(&list, "src/core/other.zig"));
}

test "a missing config yields empty defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const loaded = try load(a, std.testing.io, "/nonexistent-codestyle-root");
    try std.testing.expectEqual(@as(usize, 0), loaded.unsafe_casts.len);
    try std.testing.expectEqual(@as(usize, 0), loaded.raw_identifiers.len);
    try std.testing.expectEqual(@as(usize, 0), loaded.direct_posix.len);
    try std.testing.expectEqual(@as(usize, 0), loaded.fn_naming.len);
    try std.testing.expectEqual(FnNamingStyle.camel_case, loaded.fn_naming_style);
}

test "parseFnNamingStyle accepts camel_case and snake_case only" {
    try std.testing.expectEqual(
        FnNamingStyle.camel_case,
        try parseFnNamingStyle(null, .camel_case),
    );
    try std.testing.expectEqual(
        FnNamingStyle.camel_case,
        try parseFnNamingStyle("camel_case", .snake_case),
    );
    try std.testing.expectEqual(
        FnNamingStyle.snake_case,
        try parseFnNamingStyle("snake_case", .camel_case),
    );
    try std.testing.expectError(
        error.InvalidFnNamingStyle,
        parseFnNamingStyle("PascalCase", .camel_case),
    );
}
