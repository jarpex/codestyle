const std = @import("std");
const Language = @import("interface.zig").Language;
const c_language = @import("c/index.zig").c_language;
const zig_language = @import("zig/index.zig").zig_language;
const go_language = @import("go/index.zig").go_language;

pub const languages = [_]Language{
    c_language,
    zig_language,
    go_language,
};

pub fn findByPath(file_path: []const u8) ?Language {
    const base = std.Io.Dir.path.basename(file_path);
    for (languages) |lang| {
        for (lang.filenames) |candidate| {
            if (std.mem.eql(u8, base, candidate)) {
                return lang;
            }
        }
    }
    return findByExtension(std.Io.Dir.path.extension(file_path));
}

pub fn findByExtension(ext: []const u8) ?Language {
    for (languages) |lang| {
        for (lang.extensions) |candidate| {
            if (std.mem.eql(u8, ext, candidate)) {
                return lang;
            }
        }
    }
    return null;
}

test "registry finds c language by extension" {
    const lang_c = findByExtension(".c");
    try std.testing.expect(lang_c != null);
    try std.testing.expectEqualStrings("c", lang_c.?.id);

    const lang_h = findByExtension(".h");
    try std.testing.expect(lang_h != null);
    try std.testing.expectEqualStrings("c", lang_h.?.id);

    const lang_unknown = findByExtension(".rs");
    try std.testing.expect(lang_unknown == null);
}

test "registry finds zig language by extension" {
    const lang_zig = findByExtension(".zig");
    try std.testing.expect(lang_zig != null);
    try std.testing.expectEqualStrings("zig", lang_zig.?.id);

    const lang_zon = findByExtension(".zon");
    try std.testing.expect(lang_zon != null);
    try std.testing.expectEqualStrings("zig", lang_zon.?.id);
}

test "findByPath resolves basename before extension" {
    const lang_c = findByPath("src/foo.c");
    try std.testing.expect(lang_c != null);
    try std.testing.expectEqualStrings("c", lang_c.?.id);

    const lang_zig = findByPath("src/main.zig");
    try std.testing.expect(lang_zig != null);
    try std.testing.expectEqualStrings("zig", lang_zig.?.id);

    const lang_go = findByPath("cmd/app/main.go");
    try std.testing.expect(lang_go != null);
    try std.testing.expectEqualStrings("go", lang_go.?.id);

    const lang_gomod = findByPath("cmd/app/go.mod");
    try std.testing.expect(lang_gomod != null);
    try std.testing.expectEqualStrings("go", lang_gomod.?.id);

    try std.testing.expect(findByPath("other.mod") == null);
}

test "only c and go frontends need a tree-sitter grammar" {
    for (languages) |lang| {
        const needs_ts = std.mem.eql(u8, lang.id, "c") or std.mem.eql(u8, lang.id, "go");
        try std.testing.expectEqual(needs_ts, lang.get_grammar != null);
    }
}

test {
    _ = go_language;
}
