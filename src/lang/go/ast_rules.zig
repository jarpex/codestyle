const std = @import("std");
const ts = @import("../../core/ts.zig");
const diagnostic = @import("../../core/diagnostic.zig");
const interface = @import("../interface.zig");
const Context = interface.Context;

fn isType(ntype: []const u8, wanted: []const u8) bool {
    return std.mem.eql(u8, ntype, wanted);
}

fn isFnNode(ntype: []const u8) bool {
    return isType(ntype, "function_declaration") or isType(ntype, "method_declaration");
}

fn isNestingNode(node: ts.c.TSNode, ntype: []const u8) bool {
    if (isType(ntype, "for_statement") or
        isType(ntype, "expression_switch_statement") or
        isType(ntype, "type_switch_statement") or
        isType(ntype, "select_statement"))
    {
        return true;
    }
    if (!isType(ntype, "if_statement")) return false;
    const parent = ts.parent(node) orelse return true;
    return !isType(ts.getNodeType(parent), "if_statement");
}

fn lineSpanOf(node: ts.c.TSNode) usize {
    const start = ts.c.ts_node_start_point(node).row;
    const end = ts.c.ts_node_end_point(node).row;
    return (end - start) + 1;
}

fn subtreeHasText(root: ts.c.TSNode, source: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, ts.getNodeText(root, source), needle) != null;
}

fn isInitFn(node: ts.c.TSNode, source: []const u8) bool {
    if (!isType(ts.getNodeType(node), "function_declaration")) return false;
    const name_node = ts.childByField(node, "name");
    if (ts.isNull(name_node)) return false;
    return std.mem.eql(u8, ts.getNodeText(name_node, source), "init");
}

fn isExportedFn(node: ts.c.TSNode, source: []const u8) bool {
    const name_node = ts.childByField(node, "name");
    if (ts.isNull(name_node)) return false;
    const name = ts.getNodeText(name_node, source);
    return name.len > 0 and name[0] >= 'A' and name[0] <= 'Z';
}

fn paramCount(params: ts.c.TSNode) usize {
    var total: usize = 0;
    const count = ts.namedChildCount(params);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const ch = ts.namedChild(params, i);
        if (!isType(ts.getNodeType(ch), "parameter_declaration")) continue;
        var names: usize = 0;
        const inner_count = ts.namedChildCount(ch);
        var j: u32 = 0;
        while (j < inner_count) : (j += 1) {
            if (isType(ts.getNodeType(ts.namedChild(ch, j)), "identifier")) names += 1;
        }
        total += if (names > 0) names else 1;
    }
    return total;
}

fn isHttpHandlerParams(params: ts.c.TSNode, source: []const u8) bool {
    const txt = ts.getNodeText(params, source);
    return std.mem.indexOf(u8, txt, "ResponseWriter") != null and
        std.mem.indexOf(u8, txt, "http.Request") != null;
}

fn hasNamedReturn(fn_node: ts.c.TSNode) bool {
    const result = ts.childByField(fn_node, "result");
    if (ts.isNull(result) or !isType(ts.getNodeType(result), "parameter_list")) return false;
    const count = ts.namedChildCount(result);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const p = ts.namedChild(result, i);
        if (!isType(ts.getNodeType(p), "parameter_declaration")) continue;
        if (ts.namedChildCount(p) >= 2) return true;
    }
    return false;
}

fn isWideUnsignedTypeName(name: []const u8) bool {
    return std.mem.eql(u8, name, "uint") or
        std.mem.eql(u8, name, "uint32") or
        std.mem.eql(u8, name, "uint64") or
        std.mem.eql(u8, name, "uintptr");
}

fn findLocalDeclType(fn_node: ts.c.TSNode, source: []const u8, wanted: []const u8) ?[]const u8 {
    const params = ts.childByField(fn_node, "parameters");
    if (ts.isNull(params)) return null;
    const count = ts.namedChildCount(params);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const p = ts.namedChild(params, i);
        if (!isType(ts.getNodeType(p), "parameter_declaration")) continue;
        const type_node = ts.childByField(p, "type");
        if (ts.isNull(type_node)) continue;
        const inner_count = ts.namedChildCount(p);
        var j: u32 = 0;
        while (j < inner_count) : (j += 1) {
            const ch = ts.namedChild(p, j);
            if (!isType(ts.getNodeType(ch), "identifier")) continue;
            if (std.mem.eql(u8, ts.getNodeText(ch, source), wanted)) {
                return ts.getNodeText(type_node, source);
            }
        }
    }
    return null;
}

fn isWideUnsignedExpr(
    node: ts.c.TSNode,
    source: []const u8,
    fn_node: ?ts.c.TSNode,
) bool {
    var cur = node;
    while (isType(ts.getNodeType(cur), "parenthesized_expression")) {
        if (ts.namedChildCount(cur) == 0) return false;
        cur = ts.namedChild(cur, 0);
    }
    const nt = ts.getNodeType(cur);
    if (isType(nt, "call_expression")) {
        const callee = ts.childByField(cur, "function");
        if (ts.isNull(callee)) return false;
        return isWideUnsignedTypeName(ts.getNodeText(callee, source));
    }
    if (isType(nt, "identifier")) {
        const def = fn_node orelse return false;
        const type_name = findLocalDeclType(def, source, ts.getNodeText(cur, source)) orelse
            return false;
        return isWideUnsignedTypeName(type_name);
    }
    return false;
}

fn isPowerOfTwo(val: u64) bool {
    return val >= 2 and (val & (val - 1)) == 0;
}

fn checkMaxParams(ctx: *Context, fn_node: ts.c.TSNode) interface.CheckError!void {
    const params = ts.childByField(fn_node, "parameters");
    if (ts.isNull(params)) return;
    if (isHttpHandlerParams(params, ctx.source)) return;
    if (paramCount(params) <= 5) return;
    try ctx.report(
        "go/max-params",
        ts.getNodeSpan(params),
        "Function has more than 5 parameters",
        "Group related parameters into a config or options struct",
    );
}

fn checkContextRequired(ctx: *Context, fn_node: ts.c.TSNode) interface.CheckError!void {
    if (!isExportedFn(fn_node, ctx.source)) return;
    const params = ts.childByField(fn_node, "parameters");
    if (!ts.isNull(params) and subtreeHasText(params, ctx.source, "context.Context")) return;

    const body = ts.childByField(fn_node, "body");
    if (ts.isNull(body)) return;
    const body_txt = ts.getNodeText(body, ctx.source);
    const io_calls = [_][]const u8{
        "http.Get(", "http.Post(", "http.Do(", "net.Dial(",
        "sql.Open(", "exec.Command(", "db.Query(", "db.Exec(",
    };
    var calls_io = false;
    for (io_calls) |needle| {
        if (std.mem.indexOf(u8, body_txt, needle) != null) calls_io = true;
    }
    if (!calls_io) return;

    try ctx.report(
        "go/context-required",
        ts.getNodeSpan(fn_node),
        "Exported I/O or network function lacks a context.Context parameter",
        "Accept 'ctx context.Context' as the first parameter",
    );
}

fn checkInitAbuseCount(ctx: *Context, fn_node: ts.c.TSNode, init_count: *usize) !void {
    if (!isInitFn(fn_node, ctx.source)) return;
    init_count.* += 1;
    if (init_count.* <= 1) return;
    try ctx.report(
        "go/no-init-abuse",
        ts.getNodeSpan(fn_node),
        "Multiple init() functions in a single file",
        "Consolidate initialization or call an explicit setup function from main",
    );
}

fn checkInitIoCall(ctx: *Context, call_node: ts.c.TSNode, callee: []const u8) !void {
    const forbidden = [_][]const u8{
        "net.Dial", "http.Get", "http.Post", "http.ListenAndServe",
        "os.Open",  "os.Create", "os.ReadFile", "os.WriteFile", "sql.Open",
    };
    for (forbidden) |f| {
        if (!std.mem.eql(u8, callee, f)) continue;
        try ctx.report(
            "go/no-init-abuse",
            ts.getNodeSpan(call_node),
            "Network or file I/O inside init() is forbidden",
            "Move side-effecting I/O out of init() into explicit startup code",
        );
        return;
    }
}

fn checkCompactGuard(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    const cond = ts.childByField(node, "condition");
    const alt = ts.childByField(node, "alternative");
    if (ts.isNull(cond) or ts.isNull(alt)) return;
    if (!std.mem.eql(u8, ts.getNodeText(cond, ctx.source), "err != nil")) return;
    try ctx.report(
        "go/compact-guards",
        ts.getNodeSpan(alt),
        "Prefer early return guard clause over else after 'if err != nil'",
        "Return inside the error branch and keep the happy path unindented",
    );
}

fn checkShortLocalName(
    ctx: *Context,
    ident: ts.c.TSNode,
    fn_node: ?ts.c.TSNode,
) interface.CheckError!void {
    const def = fn_node orelse return;
    if (lineSpanOf(def) >= 25) return;
    const name = ts.getNodeText(ident, ctx.source);
    if (name.len <= 18) return;
    try ctx.report(
        "go/short-local-names",
        ts.getNodeSpan(ident),
        "Overly verbose local variable name in a short function",
        "Use a concise idiomatic Go name in short functions (e.g. req, ctx, buf)",
    );
}

fn checkShortVarDecl(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_node: ?ts.c.TSNode,
) interface.CheckError!void {
    const left = ts.childByField(node, "left");
    if (ts.isNull(left)) return;
    const count = ts.namedChildCount(left);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const ch = ts.namedChild(left, i);
        if (isType(ts.getNodeType(ch), "identifier")) try checkShortLocalName(ctx, ch, fn_node);
    }
}

fn checkPow2Hint(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_node: ?ts.c.TSNode,
) interface.CheckError!void {
    const op = ts.childByField(node, "operator");
    if (ts.isNull(op)) return;
    const op_txt = ts.getNodeText(op, ctx.source);
    if (!std.mem.eql(u8, op_txt, "*") and !std.mem.eql(u8, op_txt, "/")) return;

    const right = ts.childByField(node, "right");
    if (ts.isNull(right) or !isType(ts.getNodeType(right), "int_literal")) return;
    const val = std.fmt.parseInt(u64, ts.getNodeText(right, ctx.source), 0) catch 0;
    if (!isPowerOfTwo(val)) return;

    const left = ts.childByField(node, "left");
    if (ts.isNull(left) or !isWideUnsignedExpr(left, ctx.source, fn_node)) return;

    try ctx.report(
        "go/pow2-shift-hint",
        ts.getNodeSpan(node),
        "Unsigned power-of-two multiplication or division can use bit shift",
        "Use '<<' or '>>' for unsigned values of rank >= uint32/uint",
    );
}

fn checkHttpClientLiteral(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    const type_node = ts.childByField(node, "type");
    if (ts.isNull(type_node)) return;
    if (!std.mem.eql(u8, ts.getNodeText(type_node, ctx.source), "http.Client")) return;
    const txt = ts.getNodeText(node, ctx.source);
    if (std.mem.indexOf(u8, txt, "Timeout") != null or
        std.mem.indexOf(u8, txt, "Transport") != null) return;

    try ctx.report(
        "go/http-client-timeout",
        ts.getNodeSpan(node),
        "http.Client literal lacks Timeout or custom Transport",
        "Set a non-zero Timeout or a Transport with explicit timeouts",
    );
}

fn checkCall(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_node: ?ts.c.TSNode,
    in_init: bool,
    in_loop: bool,
) interface.CheckError!void {
    const fn_ref = ts.childByField(node, "function");
    if (ts.isNull(fn_ref)) return;
    const callee = ts.getNodeText(fn_ref, ctx.source);

    if (in_init) try checkInitIoCall(ctx, node, callee);

    if (std.mem.eql(u8, callee, "fmt.Errorf")) {
        const args = ts.childByField(node, "arguments");
        if (!ts.isNull(args) and !subtreeHasText(args, ctx.source, "%w")) {
            try ctx.report(
                "go/explicit-error-wrap",
                ts.getNodeSpan(node),
                "fmt.Errorf call does not wrap the underlying error with %w",
                "Use '%w' to preserve the error chain unless masking intentionally",
            );
        }
        return;
    }

    if (std.mem.eql(u8, callee, "io.ReadAll")) {
        const def = fn_node orelse return;
        const fn_txt = ts.getNodeText(def, ctx.source);
        if (std.mem.indexOf(u8, fn_txt, "LimitReader") == null and
            std.mem.indexOf(u8, fn_txt, "MaxBytesReader") == null)
        {
            try ctx.report(
                "go/bounded-io",
                ts.getNodeSpan(node),
                "Unbounded io.ReadAll call without LimitReader or MaxBytesReader",
                "Wrap the reader with io.LimitReader or http.MaxBytesReader",
            );
        }
        return;
    }

    if (in_loop and (std.mem.eql(u8, callee, "regexp.Compile") or
        std.mem.eql(u8, callee, "regexp.MustCompile")))
    {
        try ctx.report(
            "go/no-regex-in-loop",
            ts.getNodeSpan(node),
            "regexp.Compile or MustCompile called inside a loop",
            "Compile the regular expression once at package scope or before the loop",
        );
        return;
    }

    if (std.mem.eql(u8, callee, "make")) {
        const args = ts.childByField(node, "arguments");
        if (ts.isNull(args) or ts.namedChildCount(args) != 2) return;
        const first = ts.getNodeText(ts.namedChild(args, 0), ctx.source);
        const second = ts.getNodeText(ts.namedChild(args, 1), ctx.source);
        if (!std.mem.startsWith(u8, first, "[]") or !std.mem.eql(u8, second, "0")) return;
        const def = fn_node orelse return;
        if (!subtreeHasText(def, ctx.source, "append(")) return;
        try ctx.report(
            "go/prealloc-slice",
            ts.getNodeSpan(node),
            "Slice initialized with zero capacity before loop append",
            "Preallocate with make([]T, 0, cap) when an upper bound is known",
        );
        return;
    }

    if (std.mem.eql(u8, callee, "json.NewDecoder")) {
        const def = fn_node orelse return;
        if (!subtreeHasText(def, ctx.source, "DisallowUnknownFields")) {
            try ctx.report(
                "go/json-disallow-unknown",
                ts.getNodeSpan(node),
                "json.NewDecoder used without DisallowUnknownFields",
                "Call dec.DisallowUnknownFields() when decoding strict API payloads",
            );
        }
    }
}

fn checkTypeConversion(
    ctx: *Context,
    node: ts.c.TSNode,
    in_loop: bool,
) interface.CheckError!void {
    if (!in_loop) return;
    const type_node = ts.childByField(node, "type");
    if (ts.isNull(type_node)) return;
    const tname = ts.getNodeText(type_node, ctx.source);
    if (!std.mem.eql(u8, tname, "[]byte") and !std.mem.eql(u8, tname, "string")) return;
    try ctx.report(
        "go/no-string-bytes-churn",
        ts.getNodeSpan(node),
        "Repeated []byte/string conversion inside a loop",
        "Prefer bytes.Buffer or strings.Builder to avoid per-iteration allocations",
    );
}

fn checkGoInLoop(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_node: ?ts.c.TSNode,
    in_loop: bool,
) interface.CheckError!void {
    if (!in_loop) return;
    const def = fn_node orelse return;
    const txt = ts.getNodeText(def, ctx.source);
    const has_sync = std.mem.indexOf(u8, txt, "WaitGroup") != null or
        std.mem.indexOf(u8, txt, "errgroup") != null or
        std.mem.indexOf(u8, txt, "ctx") != null or
        std.mem.indexOf(u8, txt, "Context") != null or
        std.mem.indexOf(u8, txt, "done") != null;
    if (has_sync) return;
    try ctx.report(
        "go/errgroup-or-cancel",
        ts.getNodeSpan(node),
        "Goroutine launched in a loop without WaitGroup, errgroup, or context",
        "Bound spawned goroutines with errgroup, sync.WaitGroup, or cancellation",
    );
}

fn isGoTestFile(path: []const u8) bool {
    return std.mem.endsWith(u8, path, "_test.go");
}

fn isStringLiteralNode(ntype: []const u8) bool {
    return isType(ntype, "interpreted_string_literal") or isType(ntype, "raw_string_literal");
}

fn hasKeyOutsideCacheKey(src: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, src, from, "key")) |idx| {
        const prefix_ok = idx < 6 or !std.mem.eql(u8, src[idx - 6 .. idx], "cache_");
        if (prefix_ok) return true;
        from = idx + 3;
    }
    return false;
}

fn hasSensitiveCryptoContext(src: []const u8) bool {
    const markers = [_][]const u8{
        "token", "nonce", "secret", "signature", "signing", "password", "hmac",
    };
    for (markers) |m| {
        if (std.mem.indexOf(u8, src, m) != null) return true;
    }
    return hasKeyOutsideCacheKey(src);
}

fn checkImportSecurity(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    const path_node = ts.childByField(node, "path");
    if (ts.isNull(path_node)) return;
    const import_path = std.mem.trim(u8, ts.getNodeText(path_node, ctx.source), "\"`");

    if (std.mem.eql(u8, import_path, "C") and !ctx.allow.allowsGoFfi(ctx.file_path)) {
        try ctx.report(
            "security/no-unsafe-outside-ffi",
            ts.getNodeSpan(node),
            "unsafe.Pointer, uintptr arithmetic, or cgo used outside FFI boundary",
            "Isolate cgo inside an allowlisted FFI file in .codestyle.json (go_ffi)",
        );
        return;
    }

    const is_weak = std.mem.eql(u8, import_path, "crypto/md5") or
        std.mem.eql(u8, import_path, "crypto/sha1") or
        std.mem.eql(u8, import_path, "math/rand");
    if (!is_weak) return;
    if (!hasSensitiveCryptoContext(ctx.source)) return;
    try ctx.report(
        "security/no-weak-crypto",
        ts.getNodeSpan(node),
        "Weak crypto primitive or math/rand used in security context",
        "Use crypto/rand, SHA-256+, or modern authenticated primitives",
    );
}

fn checkUnsafeSelector(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    if (ctx.allow.allowsGoFfi(ctx.file_path)) return;
    const txt = ts.getNodeText(node, ctx.source);
    if (!std.mem.eql(u8, txt, "unsafe.Pointer")) return;
    try ctx.report(
        "security/no-unsafe-outside-ffi",
        ts.getNodeSpan(node),
        "unsafe.Pointer, uintptr arithmetic, or cgo used outside FFI boundary",
        "Move unsafe pointer code to an allowlisted FFI file (go_ffi)",
    );
}

fn checkUintptrArith(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_node: ?ts.c.TSNode,
) interface.CheckError!void {
    if (ctx.allow.allowsGoFfi(ctx.file_path)) return;
    const op = ts.childByField(node, "operator");
    if (ts.isNull(op)) return;
    const op_txt = ts.getNodeText(op, ctx.source);
    if (!std.mem.eql(u8, op_txt, "+") and !std.mem.eql(u8, op_txt, "-")) return;
    const left = ts.childByField(node, "left");
    const right = ts.childByField(node, "right");
    if (ts.isNull(left) or ts.isNull(right)) return;
    const has_uintptr = subtreeHasText(left, ctx.source, "uintptr") or
        subtreeHasText(right, ctx.source, "uintptr") or
        isUintptrLocal(left, ctx.source, fn_node);
    if (!has_uintptr) return;
    try ctx.report(
        "security/no-unsafe-outside-ffi",
        ts.getNodeSpan(node),
        "unsafe.Pointer, uintptr arithmetic, or cgo used outside FFI boundary",
        "Avoid uintptr arithmetic outside allowlisted FFI boundary files",
    );
}

fn isUintptrLocal(node: ts.c.TSNode, source: []const u8, fn_node: ?ts.c.TSNode) bool {
    if (!isType(ts.getNodeType(node), "identifier")) return false;
    const def = fn_node orelse return false;
    const tname = findLocalDeclType(def, source, ts.getNodeText(node, source)) orelse return false;
    return std.mem.eql(u8, tname, "uintptr");
}

fn checkTlsInsecure(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    if (isGoTestFile(ctx.file_path)) return;
    const txt = ts.getNodeText(node, ctx.source);
    const bad_skip = std.mem.indexOf(u8, txt, "InsecureSkipVerify") != null and
        std.mem.indexOf(u8, txt, "true") != null;
    const bad_ver = std.mem.indexOf(u8, txt, "MinVersion") != null and
        (std.mem.indexOf(u8, txt, "VersionSSL30") != null or
            std.mem.indexOf(u8, txt, "VersionTLS10") != null or
            std.mem.indexOf(u8, txt, "VersionTLS11") != null);
    if (!bad_skip and !bad_ver) return;
    try ctx.report(
        "security/no-tls-insecure",
        ts.getNodeSpan(node),
        "TLS verification disabled or minimum TLS version lowered below 1.2",
        "Keep certificate verification enabled and MinVersion >= tls.VersionTLS12",
    );
}

fn isSqlMethodName(callee: []const u8) bool {
    const suffixes = [_][]const u8{
        ".Query", ".QueryContext", ".QueryRow", ".QueryRowContext",
        ".Exec",  ".ExecContext",
    };
    for (suffixes) |s| {
        if (std.mem.endsWith(u8, callee, s)) return true;
    }
    return false;
}

fn checkExecShellInterp(
    ctx: *Context,
    node: ts.c.TSNode,
    args: ts.c.TSNode,
) interface.CheckError!void {
    if (ts.namedChildCount(args) < 3) return;
    const sh = std.mem.trim(u8, ts.getNodeText(ts.namedChild(args, 0), ctx.source), "\"`");
    const flag = std.mem.trim(u8, ts.getNodeText(ts.namedChild(args, 1), ctx.source), "\"`");
    if (!std.mem.eql(u8, flag, "-c")) return;
    if (!std.mem.eql(u8, sh, "sh") and !std.mem.eql(u8, sh, "bash")) return;
    const cmd_arg = ts.namedChild(args, 2);
    if (isStringLiteralNode(ts.getNodeType(cmd_arg))) return;
    try ctx.report(
        "security/exec-no-shell-interp",
        ts.getNodeSpan(node),
        "Non-constant shell command passed to exec.Command sh/bash -c",
        "Invoke the target executable directly with separate argument values",
    );
}

fn sqlArgsHaveConcat(args: ts.c.TSNode, source: []const u8) bool {
    var cursor = ts.c.ts_tree_cursor_new(args);
    defer ts.c.ts_tree_cursor_delete(&cursor);

    while (true) {
        const cur = ts.c.ts_tree_cursor_current_node(&cursor);
        const nt = ts.getNodeType(cur);
        if (isType(nt, "binary_expression")) {
            const op = ts.childByField(cur, "operator");
            if (!ts.isNull(op) and std.mem.eql(u8, ts.getNodeText(op, source), "+")) return true;
        }
        if (isType(nt, "call_expression")) {
            const fn_ref = ts.childByField(cur, "function");
            if (!ts.isNull(fn_ref) and
                std.mem.eql(u8, ts.getNodeText(fn_ref, source), "fmt.Sprintf")) return true;
        }
        if (ts.c.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.c.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.c.ts_tree_cursor_goto_parent(&cursor)) return false;
        }
    }
}

fn checkSecurityCall(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_node: ?ts.c.TSNode,
) interface.CheckError!void {
    const fn_ref = ts.childByField(node, "function");
    if (ts.isNull(fn_ref)) return;
    const callee = ts.getNodeText(fn_ref, ctx.source);
    const args = ts.childByField(node, "arguments");

    if (std.mem.eql(u8, callee, "exec.Command") and !ts.isNull(args)) {
        try checkExecShellInterp(ctx, node, args);
        return;
    }

    if (isSqlMethodName(callee) and !ts.isNull(args)) {
        if (sqlArgsHaveConcat(args, ctx.source)) {
            try ctx.report(
                "security/sql-no-concat",
                ts.getNodeSpan(node),
                "SQL query built with string concatenation or fmt.Sprintf",
                "Use parameterized queries instead of string formatting",
            );
        }
        return;
    }

    if (std.mem.eql(u8, callee, "clear")) {
        const def = fn_node orelse return;
        const body_txt = ts.getNodeText(def, ctx.source);
        if (std.mem.indexOf(u8, body_txt, "return") != null or
            std.mem.indexOf(u8, body_txt, "Close(") != null)
        {
            try ctx.report(
                "security/no-plain-zeroize",
                ts.getNodeSpan(node),
                "Plain clear(buf) before return or cleanup may be optimized away",
                "Use a non-eliminated zeroize helper for sensitive secret buffers",
            );
        }
        return;
    }

    if (std.mem.eql(u8, callee, "zip.OpenReader") or
        std.mem.eql(u8, callee, "tar.NewReader"))
    {
        const def = fn_node orelse return;
        const body_txt = ts.getNodeText(def, ctx.source);
        if (std.mem.indexOf(u8, body_txt, "filepath.Join") != null and
            std.mem.indexOf(u8, body_txt, "Clean") == null and
            std.mem.indexOf(u8, body_txt, "..") == null)
        {
            try ctx.report(
                "security/zip-slip",
                ts.getNodeSpan(node),
                "Archive extraction joins paths without Clean/traversal guard",
                "Validate extracted paths with filepath.Clean and root prefix check",
            );
        }
        return;
    }

    if (std.mem.startsWith(u8, callee, "ioutil.") or
        std.mem.eql(u8, callee, "sort.Slice") or
        std.mem.eql(u8, callee, "sort.Strings") or
        std.mem.eql(u8, callee, "sort.Ints"))
    {
        try ctx.report(
            "migration/go127-stdlib",
            ts.getNodeSpan(node),
            "Legacy stdlib helper replaceable by modern slices/io/os APIs",
            "Replace ioutil.* with io/os and sort.Slice/Strings/Ints with slices",
        );
    }
}

fn checkManualZeroizeLoop(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_node: ?ts.c.TSNode,
) interface.CheckError!void {
    const def = fn_node orelse return;
    const body = ts.childByField(node, "body");
    if (ts.isNull(body)) return;
    const body_txt = ts.getNodeText(body, ctx.source);
    if (std.mem.indexOf(u8, body_txt, "] = 0") == null) return;
    const fn_txt = ts.getNodeText(def, ctx.source);
    if (std.mem.indexOf(u8, fn_txt, "return") == null and
        std.mem.indexOf(u8, fn_txt, "Close(") == null) return;
    try ctx.report(
        "security/no-plain-zeroize",
        ts.getNodeSpan(node),
        "Plain clear(buf) before return or cleanup may be optimized away",
        "Use a non-eliminated zeroize helper for sensitive secret buffers",
    );
}

fn checkGo126NewExpr(ctx: *Context, fn_node: ts.c.TSNode) interface.CheckError!void {
    const result = ts.childByField(fn_node, "result");
    if (ts.isNull(result)) return;
    if (!std.mem.startsWith(u8, ts.getNodeText(result, ctx.source), "*")) return;
    const body = ts.childByField(fn_node, "body");
    if (ts.isNull(body)) return;
    const body_txt = ts.getNodeText(body, ctx.source);
    if (lineSpanOf(fn_node) > 4) return;
    if (std.mem.indexOf(u8, body_txt, "return &") == null) return;
    try ctx.report(
        "migration/go126-new-expr",
        ts.getNodeSpan(fn_node),
        "Pointer-to-value helper pattern replaceable by Go 1.26 new(expr)",
        "Consider replacing pointer-wrapper helpers with Go 1.26 new(expr)",
    );
}

const WalkState = struct {
    fn_node: ?ts.c.TSNode = null,
    fn_long_named: bool = false,
    in_init: bool = false,
    in_loop: bool = false,
    depth: usize = 0,
};

fn visit(
    ctx: *Context,
    node: ts.c.TSNode,
    state: WalkState,
    init_count: *usize,
) interface.CheckError!WalkState {
    var next = state;
    const ntype = ts.getNodeType(node);

    if (isFnNode(ntype)) {
        next.fn_node = node;
        next.depth = 0;
        next.in_loop = false;
        next.in_init = isInitFn(node, ctx.source);
        next.fn_long_named = hasNamedReturn(node) and lineSpanOf(node) > 10;
        try checkInitAbuseCount(ctx, node, init_count);
        try checkMaxParams(ctx, node);
        try checkContextRequired(ctx, node);
        try checkGo126NewExpr(ctx, node);
    }

    if (isType(ntype, "for_statement")) {
        next.in_loop = true;
        try checkManualZeroizeLoop(ctx, node, next.fn_node);
    }

    if (isNestingNode(node, ntype)) {
        next.depth += 1;
        if (next.depth > 3) {
            try ctx.report(
                "complexity/max-nesting-depth",
                ts.getNodeSpan(node),
                "Control flow nesting depth exceeds maximum limit of 3",
                "Flatten nested blocks using early returns or guard clauses",
            );
        }
    }

    if (isType(ntype, "return_statement") and next.fn_long_named and
        ts.namedChildCount(node) == 0)
    {
        try ctx.report(
            "go/no-naked-returns",
            ts.getNodeSpan(node),
            "Naked return in a function with named returns longer than 10 lines",
            "Return explicit values instead of a bare return",
        );
    }

    if (isType(ntype, "if_statement")) try checkCompactGuard(ctx, node);
    if (isType(ntype, "import_spec")) try checkImportSecurity(ctx, node);
    if (isType(ntype, "selector_expression")) try checkUnsafeSelector(ctx, node);
    if (isType(ntype, "keyed_element")) try checkTlsInsecure(ctx, node);
    if (isType(ntype, "short_var_declaration")) try checkShortVarDecl(ctx, node, next.fn_node);
    if (isType(ntype, "binary_expression")) {
        try checkPow2Hint(ctx, node, next.fn_node);
        try checkUintptrArith(ctx, node, next.fn_node);
    }
    if (isType(ntype, "composite_literal")) try checkHttpClientLiteral(ctx, node);
    if (isType(ntype, "call_expression")) {
        try checkCall(ctx, node, next.fn_node, next.in_init, next.in_loop);
        try checkSecurityCall(ctx, node, next.fn_node);
    }
    if (isType(ntype, "type_conversion_expression")) {
        try checkTypeConversion(ctx, node, next.in_loop);
    }
    if (isType(ntype, "go_statement")) try checkGoInLoop(ctx, node, next.fn_node, next.in_loop);
    if (isType(ntype, "defer_statement") and next.in_loop) {
        try ctx.report(
            "go/defer-in-loop",
            ts.getNodeSpan(node),
            "defer statement inside a loop delays resource release",
            "Extract the loop body into a helper function so defer runs per iteration",
        );
    }

    return next;
}

/// Iterative Tree-sitter AST walk for Go files (never recursive).
pub fn run(ctx: *Context, root: ts.c.TSNode) interface.CheckError!void {
    var states = std.ArrayList(WalkState).empty;
    defer states.deinit(ctx.allocator);
    try states.append(ctx.allocator, .{});

    var init_count: usize = 0;
    var cursor = ts.c.ts_tree_cursor_new(root);
    defer ts.c.ts_tree_cursor_delete(&cursor);

    walk: while (true) {
        const node = ts.c.ts_tree_cursor_current_node(&cursor);
        const cur = states.items[states.items.len - 1];
        const child_state = try visit(ctx, node, cur, &init_count);

        if (ts.c.ts_tree_cursor_goto_first_child(&cursor)) {
            try states.append(ctx.allocator, child_state);
            continue;
        }
        while (!ts.c.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.c.ts_tree_cursor_goto_parent(&cursor)) break :walk;
            _ = states.pop();
        }
    }
}

fn checkSource(
    source: []const u8,
    file_path: []const u8,
) !std.ArrayList(diagnostic.Diagnostic) {
    const parser = ts.c.ts_parser_new() orelse return error.TestUnexpectedResult;
    defer ts.c.ts_parser_delete(parser);
    try std.testing.expect(ts.c.ts_parser_set_language(parser, ts.tree_sitter_go()));

    const tree = ts.c.ts_parser_parse_string(parser, null, source.ptr, @intCast(source.len)).?;
    defer ts.c.ts_tree_delete(tree);

    var diags = std.ArrayList(diagnostic.Diagnostic).empty;
    var ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = file_path,
        .source = source,
        .diagnostics = &diags,
    };
    try run(&ctx, ts.c.ts_tree_root_node(tree));
    return diags;
}

fn hasRule(diags: []const diagnostic.Diagnostic, id: []const u8) bool {
    for (diags) |d| {
        if (std.mem.eql(u8, d.rule_id, id)) return true;
    }
    return false;
}

test "go ast rules trigger on violations" {
    const src =
        "package sample\n" ++
        "func init() { os.Open(\"x\") }\n" ++
        "func init() {}\n" ++
        "func TooMany(a, b, c, d, e, f int) {\n" ++
        "\tcurrentRequestContext := 1\n" ++
        "\t_ = currentRequestContext\n" ++
        "\tif a > 0 { if b > 0 { if c > 0 { if d > 0 { return } } } }\n" ++
        "}\n" ++
        "func Fetch(u string) ([]byte, error) {\n" ++
        "\tresp, err := http.Get(u)\n" ++
        "\tif err != nil { return nil, fmt.Errorf(\"bad: %v\", err) } else { _ = resp }\n" ++
        "\t_ = http.Client{}\n" ++
        "\td := json.NewDecoder(resp.Body)\n" ++
        "\t_ = d\n" ++
        "\ts := make([]string, 0)\n" ++
        "\tfor _, x := range s {\n" ++
        "\t\t_ = regexp.MustCompile(x)\n" ++
        "\t\t_ = []byte(x)\n" ++
        "\t\ts = append(s, x)\n" ++
        "\t\tdefer resp.Body.Close()\n" ++
        "\t\tgo func() {}()\n" ++
        "\t}\n" ++
        "\treturn io.ReadAll(resp.Body)\n" ++
        "}\n" ++
        "func Naked() (res int) {\n" ++
        "\tres = 1\n\tres = 2\n\tres = 3\n\tres = 4\n\tres = 5\n" ++
        "\tres = 6\n\tres = 7\n\tres = 8\n\tres = 9\n\treturn\n" ++
        "}\n";

    var diags = try checkSource(src, "sample.go");
    defer diags.deinit(std.testing.allocator);

    const expected = [_][]const u8{
        "complexity/max-nesting-depth",
        "go/max-params",
        "go/no-naked-returns",
        "go/no-init-abuse",
        "go/compact-guards",
        "go/short-local-names",
        "go/explicit-error-wrap",
        "go/bounded-io",
        "go/http-client-timeout",
        "go/no-regex-in-loop",
        "go/prealloc-slice",
        "go/no-string-bytes-churn",
        "go/errgroup-or-cancel",
        "go/defer-in-loop",
        "go/json-disallow-unknown",
        "go/context-required",
    };
    for (expected) |id| {
        try std.testing.expect(hasRule(diags.items, id));
    }
}

test "go/pow2-shift-hint triggers only on wide unsigned types" {
    const ok_src =
        "package s\n" ++
        "func a(x int) int { return x * 4 }\n" ++
        "func b(x uint8) uint8 { return x * 4 }\n" ++
        "func c(x uint16) uint16 { return x / 2 }\n";
    var ok_diags = try checkSource(ok_src, "s_test.go");
    defer ok_diags.deinit(std.testing.allocator);
    try std.testing.expect(!hasRule(ok_diags.items, "go/pow2-shift-hint"));

    const hit_src =
        "package s\n" ++
        "func d(x uint32) uint32 { return x * 4 }\n" ++
        "func e(x uint) uint { return x / 8 }\n";
    var hit_diags = try checkSource(hit_src, "s.go");
    defer hit_diags.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), hit_diags.items.len);
    try std.testing.expect(hasRule(hit_diags.items, "go/pow2-shift-hint"));

    const compound_src =
        "package s\n" ++
        "func f(a uint32, b uint32) uint32 { return (a + b) * 4 }\n" ++
        "func g(x uint32) int { return int(x) * 4 }\n";
    var cmp_diags = try checkSource(compound_src, "s.go");
    defer cmp_diags.deinit(std.testing.allocator);
    try std.testing.expect(!hasRule(cmp_diags.items, "go/pow2-shift-hint"));
}

test "go security rules trigger and respect _test.go and go_ffi allowlist" {
    const src =
        "package s\n" ++
        "import \"C\"\n" ++
        "import \"crypto/md5\"\n" ++
        "func Bad(db any, cmd string, secret []byte, p uintptr) error {\n" ++
        "\t_ = md5.New\n" ++
        "\t_ = unsafe.Pointer(&secret)\n" ++
        "\t_ = p + 4\n" ++
        "\t_ = &tls.Config{InsecureSkipVerify: true, MinVersion: tls.VersionTLS10}\n" ++
        "\t_ = exec.Command(\"bash\", \"-c\", cmd)\n" ++
        "\t_, _ = db.Query(\"SELECT * FROM u WHERE id=\" + cmd)\n" ++
        "\t_, _ = zip.OpenReader(cmd)\n" ++
        "\t_ = filepath.Join(\"/tmp\", cmd)\n" ++
        "\tclear(secret)\n" ++
        "\treturn nil\n" ++
        "}\n";

    var diags = try checkSource(src, "s.go");
    defer diags.deinit(std.testing.allocator);

    const expected = [_][]const u8{
        "security/no-unsafe-outside-ffi",
        "security/no-weak-crypto",
        "security/no-tls-insecure",
        "security/exec-no-shell-interp",
        "security/sql-no-concat",
        "security/no-plain-zeroize",
        "security/zip-slip",
    };
    for (expected) |id| {
        try std.testing.expect(hasRule(diags.items, id));
    }

    // _test.go skips security/no-tls-insecure.
    var test_diags = try checkSource(src, "s_test.go");
    defer test_diags.deinit(std.testing.allocator);
    try std.testing.expect(!hasRule(test_diags.items, "security/no-tls-insecure"));

    // go_ffi allowlist skips security/no-unsafe-outside-ffi.
    const parser = ts.c.ts_parser_new() orelse return error.TestUnexpectedResult;
    defer ts.c.ts_parser_delete(parser);
    try std.testing.expect(ts.c.ts_parser_set_language(parser, ts.tree_sitter_go()));
    const tree = ts.c.ts_parser_parse_string(parser, null, src.ptr, @intCast(src.len)).?;
    defer ts.c.ts_tree_delete(tree);

    var ffi_diags = std.ArrayList(diagnostic.Diagnostic).empty;
    defer ffi_diags.deinit(std.testing.allocator);
    var ffi_ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "ffi/bridge.go",
        .source = src,
        .diagnostics = &ffi_diags,
        .allow = .{ .go_ffi = &.{"ffi/bridge.go"} },
    };
    try run(&ffi_ctx, ts.c.ts_tree_root_node(tree));
    try std.testing.expect(!hasRule(ffi_diags.items, "security/no-unsafe-outside-ffi"));
}

test "security/no-weak-crypto skips non-sensitive etag and cache_key checksums" {
    const ok_src =
        "package cache\n" ++
        "import \"crypto/md5\"\n" ++
        "func etag(cache_key string, signal int, design int) [16]byte {\n" ++
        "\tassign := signal + design\n" ++
        "\t_ = assign\n" ++
        "\treturn md5.Sum([]byte(cache_key))\n" ++
        "}\n";
    var ok_diags = try checkSource(ok_src, "cache.go");
    defer ok_diags.deinit(std.testing.allocator);
    try std.testing.expect(!hasRule(ok_diags.items, "security/no-weak-crypto"));

    const bad_src =
        "package auth\n" ++
        "import \"crypto/sha1\"\n" ++
        "func signature(data []byte) [20]byte { return sha1.Sum(data) }\n";
    var bad_diags = try checkSource(bad_src, "auth.go");
    defer bad_diags.deinit(std.testing.allocator);
    try std.testing.expect(hasRule(bad_diags.items, "security/no-weak-crypto"));
}

test "security/sql-no-concat ignores plus inside string literals" {
    const ok_src =
        "package repo\n" ++
        "func q(db any, id int) { _, _ = db.Query(\"SELECT 1 + 2 WHERE id = $1\", id) }\n";
    var ok_diags = try checkSource(ok_src, "repo.go");
    defer ok_diags.deinit(std.testing.allocator);
    try std.testing.expect(!hasRule(ok_diags.items, "security/sql-no-concat"));

    const bad_src =
        "package repo\n" ++
        "func q(db any, id string) {\n" ++
        "\t_, _ = db.Query(fmt.Sprintf(\"SELECT %s\", id))\n" ++
        "}\n";
    var bad_diags = try checkSource(bad_src, "repo.go");
    defer bad_diags.deinit(std.testing.allocator);
    try std.testing.expect(hasRule(bad_diags.items, "security/sql-no-concat"));
}

test "security/no-plain-zeroize flags manual zeroing loop" {
    const src =
        "package sec\n" ++
        "func wipe(buf []byte) int {\n" ++
        "\tfor i := range buf { buf[i] = 0 }\n" ++
        "\treturn len(buf)\n" ++
        "}\n";
    var diags = try checkSource(src, "sec.go");
    defer diags.deinit(std.testing.allocator);
    try std.testing.expect(hasRule(diags.items, "security/no-plain-zeroize"));
}

test "go migration rules fire only under migration profile and ignore comments/strings" {
    const src =
        "package mig\n" ++
        "// ioutil.ReadFile(\"a\") sort.Strings(xs)\n" ++
        "const doc = \"sort.Slice(xs, nil) return &v\"\n" ++
        "func ptr(v int) *int { return &v }\n" ++
        "func old(xs []string) ([]byte, error) {\n" ++
        "\tsort.Strings(xs)\n" ++
        "\treturn ioutil.ReadFile(\"a\")\n" ++
        "}\n";
    const parser = ts.c.ts_parser_new() orelse return error.TestUnexpectedResult;
    defer ts.c.ts_parser_delete(parser);
    try std.testing.expect(ts.c.ts_parser_set_language(parser, ts.tree_sitter_go()));
    const tree = ts.c.ts_parser_parse_string(parser, null, src.ptr, @intCast(src.len)).?;
    defer ts.c.ts_tree_delete(tree);

    var def_diags = std.ArrayList(diagnostic.Diagnostic).empty;
    defer def_diags.deinit(std.testing.allocator);
    var def_ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "mig.go",
        .source = src,
        .diagnostics = &def_diags,
        .profile = .default,
    };
    try run(&def_ctx, ts.c.ts_tree_root_node(tree));
    try std.testing.expect(!hasRule(def_diags.items, "migration/go126-new-expr"));
    try std.testing.expect(!hasRule(def_diags.items, "migration/go127-stdlib"));

    var mig_diags = std.ArrayList(diagnostic.Diagnostic).empty;
    defer mig_diags.deinit(std.testing.allocator);
    var mig_ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "mig.go",
        .source = src,
        .diagnostics = &mig_diags,
        .profile = .migration,
    };
    try run(&mig_ctx, ts.c.ts_tree_root_node(tree));
    try std.testing.expect(hasRule(mig_diags.items, "migration/go126-new-expr"));
    try std.testing.expect(hasRule(mig_diags.items, "migration/go127-stdlib"));
}
