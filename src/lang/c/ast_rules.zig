const std = @import("std");
const ts = @import("../../core/ts.zig");
const diagnostic = @import("../../core/diagnostic.zig");
const interface = @import("../interface.zig");
const Context = interface.Context;

fn isUpper(c: u8) bool {
    return c >= 'A' and c <= 'Z';
}

fn isLower(c: u8) bool {
    return c >= 'a' and c <= 'z';
}

fn isCamelCase(name: []const u8) bool {
    var seg_lower = false;
    var seg_upper = false;
    for (name) |c| {
        if (c == '_') {
            seg_lower = false;
            seg_upper = false;
            continue;
        }
        if (isLower(c)) seg_lower = true;
        if (isUpper(c)) seg_upper = true;
        if (seg_lower and seg_upper) return true;
    }
    return false;
}

fn isUpperMacro(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (isLower(c)) return false;
    }
    return true;
}

fn isConstantSize(allocator: std.mem.Allocator, node: ts.c.TSNode, source: []const u8) bool {
    var stack = std.ArrayList(ts.c.TSNode).empty;
    defer stack.deinit(allocator);
    stack.append(allocator, node) catch return false;

    while (stack.items.len > 0) {
        const n = stack.pop().?;
        const ntype = ts.getNodeType(n);
        if (std.mem.eql(u8, ntype, "number_literal") or
            std.mem.eql(u8, ntype, "sizeof_expression")) continue;
        if (std.mem.eql(u8, ntype, "identifier")) {
            if (!isUpperMacro(ts.getNodeText(n, source))) return false;
            continue;
        }
        if (std.mem.eql(u8, ntype, "binary_expression")) {
            const left = ts.childByField(n, "left");
            const right = ts.childByField(n, "right");
            if (ts.isNull(left) or ts.isNull(right)) return false;
            stack.append(allocator, left) catch return false;
            stack.append(allocator, right) catch return false;
            continue;
        }
        if (std.mem.eql(u8, ntype, "parenthesized_expression")) {
            if (ts.namedChildCount(n) == 0) return false;
            stack.append(allocator, ts.namedChild(n, 0)) catch return false;
            continue;
        }
        return false;
    }
    return true;
}

fn hasChildOfTypeAndText(
    node: ts.c.TSNode,
    source: []const u8,
    node_type: []const u8,
    expected: []const u8,
) bool {
    const count = ts.childCount(node);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const ch = ts.child(node, i);
        if (ts.isNull(ch)) continue;
        if (!std.mem.eql(u8, ts.getNodeType(ch), node_type)) continue;
        if (std.mem.eql(u8, ts.getNodeText(ch, source), expected)) return true;
    }
    return false;
}

fn hasStorageClass(node: ts.c.TSNode, source: []const u8, class_name: []const u8) bool {
    return hasChildOfTypeAndText(node, source, "storage_class_specifier", class_name);
}

fn hasTypeQualifier(node: ts.c.TSNode, source: []const u8, qual_name: []const u8) bool {
    return hasChildOfTypeAndText(node, source, "type_qualifier", qual_name);
}

fn isPowerOfTwo(val: u64) bool {
    return val >= 2 and (val & (val - 1)) == 0;
}

fn isDeclaratorWrapper(t: []const u8) bool {
    return isType(t, "pointer_declarator") or isType(t, "array_declarator") or
        isType(t, "parenthesized_declarator") or isType(t, "init_declarator");
}

fn reportCamelCase(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    if (!isCamelCase(ts.getNodeText(node, ctx.source))) return;
    try ctx.report(
        "c/no-camel-case",
        ts.getNodeSpan(node),
        "Identifier uses camelCase or mixed case",
        "Use short lowercase names (e.g. buf, len) or snake_case",
    );
}

/// Queue the declarator and every parameter declarator of a function.
fn pushFunctionDeclarator(
    ctx: *Context,
    node: ts.c.TSNode,
    stack: *std.ArrayList(ts.c.TSNode),
) interface.CheckError!void {
    const params = ts.childByField(node, "parameters");
    if (!ts.isNull(params)) {
        var pi: u32 = ts.namedChildCount(params);
        while (pi > 0) {
            pi -= 1;
            const param = ts.namedChild(params, pi);
            if (!isType(ts.getNodeType(param), "parameter_declaration")) continue;
            const ident = ts.childByField(param, "declarator");
            if (!ts.isNull(ident)) try stack.append(ctx.allocator, ident);
        }
    }
    const inner = ts.childByField(node, "declarator");
    if (!ts.isNull(inner)) try stack.append(ctx.allocator, inner);
}

fn visitDeclarator(
    ctx: *Context,
    node: ts.c.TSNode,
    stack: *std.ArrayList(ts.c.TSNode),
) interface.CheckError!void {
    const t = ts.getNodeType(node);
    if (isType(t, "identifier") or isType(t, "field_identifier") or
        isType(t, "type_identifier"))
    {
        return reportCamelCase(ctx, node);
    }
    if (isType(t, "function_declarator")) {
        return pushFunctionDeclarator(ctx, node, stack);
    }
    if (!isDeclaratorWrapper(t)) return;

    const inner = ts.childByField(node, "declarator");
    if (!ts.isNull(inner)) try stack.append(ctx.allocator, inner);
}

fn checkCamelCaseDeclarator(ctx: *Context, declarator: ts.c.TSNode) interface.CheckError!void {
    var stack = std.ArrayList(ts.c.TSNode).empty;
    defer stack.deinit(ctx.allocator);
    try stack.append(ctx.allocator, declarator);

    while (stack.items.len > 0) {
        const node = stack.pop().?;
        if (ts.isNull(node)) continue;
        try visitDeclarator(ctx, node, &stack);
    }
}

fn hasSideEffects(root: ts.c.TSNode, source: []const u8) bool {
    var cursor = ts.c.ts_tree_cursor_new(root);
    defer ts.c.ts_tree_cursor_delete(&cursor);
    while (true) {
        const node = ts.c.ts_tree_cursor_current_node(&cursor);
        const t = ts.getNodeType(node);
        if (std.mem.eql(u8, t, "assignment_expression") or
            std.mem.eql(u8, t, "update_expression")) return true;
        if (std.mem.eql(u8, t, "call_expression")) {
            const fn_node = ts.childByField(node, "function");
            if (ts.isNull(fn_node)) return true;
            const fn_name = ts.getNodeText(fn_node, source);
            const pure = std.mem.eql(u8, fn_name, "memcmp") or
                std.mem.eql(u8, fn_name, "strcmp") or
                std.mem.eql(u8, fn_name, "strncmp") or
                std.mem.eql(u8, fn_name, "strlen");
            if (!pure) return true;
        }
        if (ts.c.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.c.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.c.ts_tree_cursor_goto_parent(&cursor)) return false;
        }
    }
}

fn enclosingLoop(node: ts.c.TSNode) ?ts.c.TSNode {
    var maybe_parent = ts.parent(node);
    while (maybe_parent) |curr| {
        const t = ts.getNodeType(curr);
        if (std.mem.eql(u8, t, "for_statement") or
            std.mem.eql(u8, t, "while_statement") or
            std.mem.eql(u8, t, "do_statement")) return curr;
        if (std.mem.eql(u8, t, "function_definition")) break;
        maybe_parent = ts.parent(curr);
    }
    return null;
}

fn subtreeHasIdent(root: ts.c.TSNode, source: []const u8, wanted: []const u8) bool {
    var cursor = ts.c.ts_tree_cursor_new(root);
    defer ts.c.ts_tree_cursor_delete(&cursor);
    while (true) {
        const node = ts.c.ts_tree_cursor_current_node(&cursor);
        if (std.mem.eql(u8, ts.getNodeType(node), "identifier") and
            std.mem.eql(u8, ts.getNodeText(node, source), wanted))
        {
            return true;
        }
        if (ts.c.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.c.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.c.ts_tree_cursor_goto_parent(&cursor)) return false;
        }
    }
}

fn subtreeHasNodeType(root: ts.c.TSNode, type_name: []const u8) bool {
    var cursor = ts.c.ts_tree_cursor_new(root);
    defer ts.c.ts_tree_cursor_delete(&cursor);
    while (true) {
        const node = ts.c.ts_tree_cursor_current_node(&cursor);
        if (std.mem.eql(u8, ts.getNodeType(node), type_name)) return true;
        if (ts.c.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.c.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.c.ts_tree_cursor_goto_parent(&cursor)) return false;
        }
    }
}

fn isMacroDef(ntype: []const u8) bool {
    return std.mem.eql(u8, ntype, "preproc_def") or
        std.mem.eql(u8, ntype, "preproc_function_def");
}

fn isMatchingUndef(node: ts.c.TSNode, source: []const u8, name: []const u8) bool {
    if (!std.mem.eql(u8, ts.getNodeType(node), "preproc_call")) return false;
    const directive = ts.childByField(node, "directive");
    if (ts.isNull(directive)) return false;
    const dtext = ts.getNodeText(directive, source);
    if (!std.mem.startsWith(u8, dtext, "#")) return false;
    const word = std.mem.trimStart(u8, dtext[1..], " \t");
    if (!std.mem.eql(u8, word, "undef")) return false;
    const arg = ts.childByField(node, "argument");
    if (ts.isNull(arg)) return false;
    const atext = std.mem.trim(u8, ts.getNodeText(arg, source), " \t\r");
    return std.mem.eql(u8, atext, name);
}

fn checkLocalMacroUndef(ctx: *Context, root: ts.c.TSNode) interface.CheckError!void {
    const count = ts.namedChildCount(root);
    var seen_function = false;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const item = ts.namedChild(root, i);
        const t = ts.getNodeType(item);
        if (std.mem.eql(u8, t, "function_definition")) {
            seen_function = true;
            try checkFnBodyMacroUndef(ctx, item, root, i + 1);
            continue;
        }
        if (!seen_function or !isMacroDef(t)) continue;

        const name_node = ts.childByField(item, "name");
        if (ts.isNull(name_node)) continue;
        const name = ts.getNodeText(name_node, ctx.source);

        var undef_found = false;
        var j: u32 = i + 1;
        while (j < count) : (j += 1) {
            if (isMatchingUndef(ts.namedChild(root, j), ctx.source, name)) {
                undef_found = true;
                break;
            }
        }
        if (!undef_found) {
            try ctx.report(
                "c/local-macro-undef",
                ts.getNodeSpan(item),
                "Function-local macro is not undefined after use",
                "Add '#undef MACRO_NAME' immediately after the function where it is used",
            );
        }
    }
}

fn checkFnBodyMacroUndef(
    ctx: *Context,
    fn_node: ts.c.TSNode,
    root: ts.c.TSNode,
    after_fn_idx: u32,
) interface.CheckError!void {
    var cursor = ts.c.ts_tree_cursor_new(fn_node);
    defer ts.c.ts_tree_cursor_delete(&cursor);

    while (true) {
        const node = ts.c.ts_tree_cursor_current_node(&cursor);
        if (isMacroDef(ts.getNodeType(node))) {
            try reportBodyMacroIfUndef(ctx, node, fn_node, root, after_fn_idx);
        }
        if (ts.c.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.c.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.c.ts_tree_cursor_goto_parent(&cursor)) return;
        }
    }
}

fn reportBodyMacroIfUndef(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_node: ts.c.TSNode,
    root: ts.c.TSNode,
    after_fn_idx: u32,
) interface.CheckError!void {
    const name_node = ts.childByField(node, "name");
    if (ts.isNull(name_node)) return;
    const name = ts.getNodeText(name_node, ctx.source);
    const def_end = ts.c.ts_node_end_byte(node);
    if (hasUndefAfterByte(fn_node, ctx.source, name, def_end)) return;

    const root_count = ts.namedChildCount(root);
    var j = after_fn_idx;
    while (j < root_count) : (j += 1) {
        if (isMatchingUndef(ts.namedChild(root, j), ctx.source, name)) return;
    }
    try ctx.report(
        "c/local-macro-undef",
        ts.getNodeSpan(node),
        "Function-local macro is not undefined after use",
        "Add '#undef MACRO_NAME' immediately after the function where it is used",
    );
}

fn hasUndefAfterByte(
    scope: ts.c.TSNode,
    source: []const u8,
    name: []const u8,
    min_byte: u32,
) bool {
    var cursor = ts.c.ts_tree_cursor_new(scope);
    defer ts.c.ts_tree_cursor_delete(&cursor);
    while (true) {
        const node = ts.c.ts_tree_cursor_current_node(&cursor);
        if (ts.c.ts_node_start_byte(node) >= min_byte and
            isMatchingUndef(node, source, name))
        {
            return true;
        }
        if (ts.c.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.c.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.c.ts_tree_cursor_goto_parent(&cursor)) return false;
        }
    }
}

const WalkState = struct {
    fn_node: ?ts.c.TSNode,
    depth: usize,
};

pub fn run(ctx: *Context, root: ts.c.TSNode) interface.CheckError!void {
    var states = std.ArrayList(WalkState).empty;
    defer states.deinit(ctx.allocator);
    try states.append(ctx.allocator, .{ .fn_node = null, .depth = 0 });

    var cursor = ts.c.ts_tree_cursor_new(root);
    defer ts.c.ts_tree_cursor_delete(&cursor);

    walk: while (true) {
        const node = ts.c.ts_tree_cursor_current_node(&cursor);
        const state = states.items[states.items.len - 1];
        const child_state = try visit(ctx, node, state.fn_node, state.depth);

        if (ts.c.ts_tree_cursor_goto_first_child(&cursor)) {
            try states.append(ctx.allocator, child_state);
            continue;
        }
        while (!ts.c.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.c.ts_tree_cursor_goto_parent(&cursor)) break :walk;
            _ = states.pop();
        }
    }

    try checkLocalMacroUndef(ctx, root);
}

fn isType(ntype: []const u8, name: []const u8) bool {
    return std.mem.eql(u8, ntype, name);
}

/// Text of the innermost identifier of a declarator, peeling wrappers first.
fn declaratorName(decl: ts.c.TSNode, source: []const u8) []const u8 {
    var inner = decl;
    while (true) {
        const t = ts.getNodeType(inner);
        if (isType(t, "function_declarator") or isType(t, "pointer_declarator") or
            isType(t, "array_declarator") or isType(t, "init_declarator"))
        {
            const next_inner = ts.childByField(inner, "declarator");
            if (ts.isNull(next_inner)) break;
            inner = next_inner;
            continue;
        }
        if (isType(t, "parenthesized_declarator")) {
            if (ts.namedChildCount(inner) == 0) break;
            inner = ts.namedChild(inner, 0);
            continue;
        }
        break;
    }
    return ts.getNodeText(inner, source);
}

fn checkInternalLinkage(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    if (!std.mem.endsWith(u8, ctx.file_path, ".c")) return;
    if (hasStorageClass(node, ctx.source, "static")) return;
    if (hasStorageClass(node, ctx.source, "extern")) return;

    const decl = ts.childByField(node, "declarator");
    if (!ts.isNull(decl)) {
        const name = declaratorName(decl, ctx.source);
        if (std.mem.eql(u8, name, "main")) return;
        if (ctx.c_header_symbols) |syms| {
            if (syms.contains(name)) return;
        }
    }

    try ctx.report(
        "c/internal-linkage",
        ts.getNodeSpan(node),
        "Global symbol lacks 'static' internal linkage specifier",
        "Mark functions and file-scope variables as 'static' unless part of " ++
            "the public header API",
    );
}

/// `style/brace-placement`: the body must open on the header's last line.
fn checkBracePlacement(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    const body = ts.childByField(node, "body");
    if (ts.isNull(body)) return;

    try checkBlockBraces(ctx, body);
}

fn reportBadBrace(ctx: *Context, block: ts.c.TSNode) interface.CheckError!void {
    try ctx.report(
        "style/brace-placement",
        ts.getNodeSpan(block),
        "Invalid brace placement",
        "Place opening '{' on the same line as the statement header and closing " ++
            "'}' on its own line",
    );
}

/// True when every byte between `line_start` and `stop` is a space or tab.
fn blankBefore(source: []const u8, line_start: usize, stop: usize) bool {
    var i = line_start;
    while (i < stop and i < source.len) : (i += 1) {
        if (source[i] != ' ' and source[i] != '\t') return false;
    }
    return true;
}

/// Opening `{` stays on the header line; closing `}` sits alone on its own.
fn checkBlockBraces(ctx: *Context, block: ts.c.TSNode) interface.CheckError!void {
    const start = ts.c.ts_node_start_byte(block);
    const end = ts.c.ts_node_end_byte(block);

    // Only whitespace before `{` means the brace sits on its own line.
    if (blankBefore(ctx.source, lineStart(ctx.source, start), start)) {
        try reportBadBrace(ctx, block);
        return;
    }
    if (end == 0 or end > ctx.source.len) return;

    const close = end - 1;
    if (lineStart(ctx.source, close) == lineStart(ctx.source, start)) {
        if (ts.namedChildCount(block) == 0) return;
        try reportBadBrace(ctx, block);
        return;
    }
    if (!blankBefore(ctx.source, lineStart(ctx.source, close), close)) {
        try reportBadBrace(ctx, block);
    }
}

fn lineStart(source: []const u8, offset: usize) usize {
    var i = if (offset < source.len) offset else source.len;
    while (i > 0 and source[i - 1] != '\n') : (i -= 1) {}
    return i;
}

/// The block of a statement or type definition, when it has braces.
fn blockNode(node: ts.c.TSNode, ntype: []const u8) ?ts.c.TSNode {
    const field = if (isType(ntype, "if_statement")) "consequence" else "body";
    const block = ts.childByField(node, field);
    if (ts.isNull(block)) return null;

    const bt = ts.getNodeType(block);
    if (!isType(bt, "compound_statement") and !isType(bt, "field_declaration_list")) return null;
    return block;
}

fn checkStatementBraces(
    ctx: *Context,
    node: ts.c.TSNode,
    ntype: []const u8,
) interface.CheckError!void {
    const block = blockNode(node, ntype) orelse return;
    try checkBlockBraces(ctx, block);
}

fn reportUninitialised(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    try ctx.report(
        "c/uninitialized-local",
        ts.getNodeSpan(node),
        "Local variable declared at function top must be explicitly initialized",
        "Initialize the variable before first read, or assign it " ++
            "unconditionally before any branch or 'goto cleanup'",
    );
}

fn isUsedAfterDecl(
    body: ts.c.TSNode,
    start_idx: u32,
    source: []const u8,
    name: []const u8,
) bool {
    const count = ts.namedChildCount(body);
    var i = start_idx;
    while (i < count) : (i += 1) {
        const stmt = ts.namedChild(body, i);
        if (ts.isNull(stmt)) continue;
        if (isType(ts.getNodeType(stmt), "comment")) continue;
        if (subtreeHasIdent(stmt, source, name)) return true;
    }
    return false;
}

fn isControlFlowStmt(ntype: []const u8) bool {
    return isType(ntype, "if_statement") or isType(ntype, "for_statement") or
        isType(ntype, "while_statement") or isType(ntype, "do_statement") or
        isType(ntype, "switch_statement") or isType(ntype, "goto_statement") or
        isType(ntype, "labeled_statement") or isType(ntype, "return_statement") or
        isType(ntype, "compound_statement");
}

fn isUsedInSameDeclAfter(
    stmt: ts.c.TSNode,
    start_child: u32,
    source: []const u8,
    name: []const u8,
) bool {
    const count = ts.childCount(stmt);
    var i = start_child;
    while (i < count) : (i += 1) {
        const ch = ts.child(stmt, i);
        if (ts.isNull(ch)) continue;
        if (subtreeHasIdent(ch, source, name)) return true;
    }
    return false;
}

fn isDirectAssignTo(stmt: ts.c.TSNode, source: []const u8, name: []const u8) bool {
    if (!isType(ts.getNodeType(stmt), "expression_statement")) return false;
    if (ts.namedChildCount(stmt) != 1) return false;
    const expr = ts.namedChild(stmt, 0);
    if (!isType(ts.getNodeType(expr), "assignment_expression")) return false;

    const op = ts.childByField(expr, "operator");
    const left = ts.childByField(expr, "left");
    const right = ts.childByField(expr, "right");
    if (ts.isNull(op) or ts.isNull(left) or ts.isNull(right)) return false;

    return std.mem.eql(u8, ts.getNodeText(op, source), "=") and
        isType(ts.getNodeType(left), "identifier") and
        std.mem.eql(u8, ts.getNodeText(left, source), name) and
        !subtreeHasIdent(right, source, name);
}

/// True when `name` is unconditionally overwritten by `name = expr;` (where
/// `expr` does not read `name`) before any control-flow boundary or read.
fn isAssignedBeforeRead(
    body: ts.c.TSNode,
    start_idx: u32,
    source: []const u8,
    name: []const u8,
) bool {
    const count = ts.namedChildCount(body);
    var i = start_idx;
    while (i < count) : (i += 1) {
        const stmt = ts.namedChild(body, i);
        if (ts.isNull(stmt)) continue;

        const st = ts.getNodeType(stmt);
        if (isType(st, "comment") or isType(st, "type_definition")) continue;
        if (isControlFlowStmt(st)) return false;
        if (isDirectAssignTo(stmt, source, name)) return true;
        if (subtreeHasIdent(stmt, source, name)) return false;
    }
    return false;
}

/// `c/uninitialized-local`: a top-of-body declaration without a value that is
/// used later and is not unconditionally assigned before first read or branch.
fn checkDeclaratorInitialised(
    ctx: *Context,
    body: ts.c.TSNode,
    stmt: ts.c.TSNode,
    stmt_idx: u32,
) interface.CheckError!void {
    var di: u32 = 0;
    const count = ts.childCount(stmt);
    while (di < count) : (di += 1) {
        const dchild = ts.child(stmt, di);
        if (ts.isNull(dchild)) continue;

        const dt = ts.getNodeType(dchild);
        const needs_check = (isType(dt, "init_declarator") and
            ts.isNull(ts.childByField(dchild, "value"))) or
            isType(dt, "identifier") or isType(dt, "pointer_declarator");
        if (!needs_check) continue;

        const name = declaratorName(dchild, ctx.source);
        if (name.len == 0) continue;
        if (isUsedInSameDeclAfter(stmt, di + 1, ctx.source, name)) {
            try reportUninitialised(ctx, dchild);
            continue;
        }
        if (!isUsedAfterDecl(body, stmt_idx + 1, ctx.source, name)) continue;
        if (isAssignedBeforeRead(body, stmt_idx + 1, ctx.source, name)) continue;

        try reportUninitialised(ctx, dchild);
    }
}

/// `c/declarations-at-top` over the function's outer block.
fn checkStatementsAtTop(ctx: *Context, body: ts.c.TSNode) interface.CheckError!void {
    var seen_statement = false;
    var ci: u32 = 0;
    const count = ts.namedChildCount(body);
    while (ci < count) : (ci += 1) {
        const stmt = ts.namedChild(body, ci);
        if (ts.isNull(stmt)) continue;

        const st = ts.getNodeType(stmt);
        if (isType(st, "comment") or isType(st, "type_definition")) continue;

        if (!isType(st, "declaration")) {
            seen_statement = true;
            continue;
        }
        if (seen_statement) {
            try ctx.report(
                "c/declarations-at-top",
                ts.getNodeSpan(stmt),
                "Local variable must be declared at the very top of the function body",
                "Move this declaration to the top of the function",
            );
        }
        try checkDeclaratorInitialised(ctx, body, stmt, ci);
    }
}

fn checkFunctionDefinition(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    const decl = ts.childByField(node, "declarator");
    if (!ts.isNull(decl)) try checkCamelCaseDeclarator(ctx, decl);

    try checkInternalLinkage(ctx, node);
    try checkBracePlacement(ctx, node);

    const body = ts.childByField(node, "body");
    if (!ts.isNull(body)) try checkStatementsAtTop(ctx, body);
}

fn isCharSizedSpecifier(node: ts.c.TSNode, source: []const u8) bool {
    return hasChildOfTypeAndText(node, source, "primitive_type", "char");
}

fn isPrintfCastNode(node: ts.c.TSNode, source: []const u8) bool {
    const type_desc = ts.parent(node) orelse return false;
    if (!isType(ts.getNodeType(type_desc), "type_descriptor")) return false;

    const cast = ts.parent(type_desc) orelse return false;
    if (!isType(ts.getNodeType(cast), "cast_expression")) return false;

    var cur = ts.parent(cast);
    while (cur) |n| {
        const nt = ts.getNodeType(n);
        if (isType(nt, "argument_list")) {
            const call = ts.parent(n) orelse return false;
            if (!isType(ts.getNodeType(call), "call_expression")) return false;
            const func = ts.childByField(call, "function");
            if (ts.isNull(func)) return false;
            return std.mem.endsWith(u8, ts.getNodeText(func, source), "printf");
        }
        if (isType(nt, "compound_statement") or isType(nt, "function_definition") or
            isType(nt, "declaration")) return false;
        cur = ts.parent(n);
    }
    return false;
}

/// `c/explicit-int-types`: bare `int` and sized specifiers outside `main`,
/// `unsigned char` / `signed char`, and casts inside `*printf()` calls.
fn checkExplicitIntTypes(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_node: ?ts.c.TSNode,
) interface.CheckError!void {
    if (isType(ts.getNodeType(node), "sized_type_specifier") and
        isCharSizedSpecifier(node, ctx.source)) return;
    if (isPrintfCastNode(node, ctx.source)) return;
    if (fn_node) |definition| {
        if (isMainSignatureNode(definition, node, ctx.source)) return;
    }
    try ctx.report(
        "c/explicit-int-types",
        ts.getNodeSpan(node),
        "Bare C integer type with platform-dependent size is forbidden",
        "Use explicit types from <stdint.h> or <stddef.h> (e.g. int32_t, " ++
            "uint32_t, size_t, ssize_t, ptrdiff_t)",
    );
}

/// True when `node` is the return type or the first parameter type of `main`,
/// which the C standard fixes as `int`.
fn isMainSignatureNode(fn_node: ts.c.TSNode, node: ts.c.TSNode, source: []const u8) bool {
    const decl = ts.childByField(fn_node, "declarator");
    if (ts.isNull(decl)) return false;
    if (!std.mem.eql(u8, declaratorName(decl, source), "main")) return false;

    const type_node = ts.childByField(fn_node, "type");
    if (!ts.isNull(type_node) and
        ts.c.ts_node_start_byte(type_node) == ts.c.ts_node_start_byte(node)) return true;

    const params = ts.childByField(decl, "parameters");
    if (ts.isNull(params) or ts.namedChildCount(params) == 0) return false;

    const first_param = ts.childByField(ts.namedChild(params, 0), "type");
    return !ts.isNull(first_param) and
        ts.c.ts_node_start_byte(first_param) == ts.c.ts_node_start_byte(node);
}

/// `c/const-lookup-tables`: a file-scope initialised array must be `const`.
fn checkConstLookupTable(
    ctx: *Context,
    node: ts.c.TSNode,
    at_file_scope: bool,
) interface.CheckError!void {
    if (!at_file_scope and !hasStorageClass(node, ctx.source, "static")) return;
    if (hasTypeQualifier(node, ctx.source, "const")) return;
    if (!declaresInitialisedArray(node)) return;

    try ctx.report(
        "c/const-lookup-tables",
        ts.getNodeSpan(node),
        "Initialized lookup array or table is not marked 'const'",
        "Add the 'const' qualifier to read-only array declarations",
    );
}

fn declaresInitialisedArray(node: ts.c.TSNode) bool {
    var ai: u32 = 0;
    const count = ts.namedChildCount(node);
    while (ai < count) : (ai += 1) {
        const child = ts.namedChild(node, ai);
        if (ts.isNull(child)) continue;
        if (!isType(ts.getNodeType(child), "init_declarator")) continue;

        const decl = ts.childByField(child, "declarator");
        if (ts.isNull(decl)) continue;
        if (isType(ts.getNodeType(decl), "array_declarator")) return true;
    }
    return false;
}

fn checkDeclaration(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_node: ?ts.c.TSNode,
) interface.CheckError!void {
    var di: u32 = 0;
    const count = ts.namedChildCount(node);
    while (di < count) : (di += 1) {
        const child = ts.namedChild(node, di);
        if (!ts.isNull(child)) try checkCamelCaseDeclarator(ctx, child);
    }

    if (fn_node == null) {
        if (!hasStorageClass(node, ctx.source, "static") and
            !hasStorageClass(node, ctx.source, "extern"))
        {
            try checkInternalLinkage(ctx, node);
        }
    } else {
        try checkDeclarationIsAtTop(ctx, node);
    }

    try checkConstLookupTable(ctx, node, fn_node == null);
}

/// `c/declarations-at-top` for a declaration inside a nested block. A loop
/// initializer declares its own counter and is exempt.
fn checkDeclarationIsAtTop(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    const parent = ts.parent(node) orelse return;
    if (!isType(ts.getNodeType(parent), "compound_statement")) return;

    // A compound statement whose parent is the function definition is the
    // function body, where declarations belong.
    const grand = ts.parent(parent) orelse return;
    if (isType(ts.getNodeType(grand), "function_definition")) return;

    try ctx.report(
        "c/declarations-at-top",
        ts.getNodeSpan(node),
        "Local variable must be declared at the very top of the function body",
        "Move this declaration to the top of the function",
    );
}

/// `c/no-vla`: an array bound that is not a compile-time constant.
fn checkVla(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    const size_node = ts.childByField(node, "size");
    if (ts.isNull(size_node)) return;
    if (isConstantSize(ctx.allocator, size_node, ctx.source)) return;

    try ctx.report(
        "c/no-vla",
        ts.getNodeSpan(node),
        "Variable Length Array (VLA) is forbidden",
        "Use a compile-time constant bound (macro or enum) for stack arrays",
    );
}

fn checkLoopCounterScope(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    const init = ts.childByField(node, "initializer");
    if (ts.isNull(init) or !isType(ts.getNodeType(init), "assignment_expression")) return;

    try ctx.report(
        "c/loop-counter-scope",
        ts.getNodeSpan(init),
        "Loop counter assigned instead of declared inside the for header",
        "Declare the iteration variable directly inside the loop header (e.g. " ++
            "'for (size_t i = 0; ...)')",
    );
}

fn checkInfiniteLoopFor(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    const cond = ts.childByField(node, "condition");
    if (ts.isNull(cond)) return;

    const txt = ts.getNodeText(cond, ctx.source);
    if (!std.mem.eql(u8, txt, "(1)") and !std.mem.eql(u8, txt, "(true)")) return;

    try ctx.report(
        "c/infinite-loop-for",
        ts.getNodeSpan(node),
        "Use 'for (;;)' for infinite loops instead of 'while (1)'",
        "Replace 'while (1)' with 'for (;;)'",
    );
}

fn reportBraceless(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    try ctx.report(
        "style/mandatory-braces",
        ts.getNodeSpan(node),
        "Control block body must be enclosed in braces '{ ... }'",
        "Add curly braces around the statement body",
    );
}

/// `style/mandatory-braces` for `if`, including the `else` chain.
fn checkIfBraces(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    const cons = ts.childByField(node, "consequence");
    if (!ts.isNull(cons) and !isType(ts.getNodeType(cons), "compound_statement")) {
        try reportBraceless(ctx, node);
    }

    const alt = ts.childByField(node, "alternative");
    if (ts.isNull(alt) or ts.namedChildCount(alt) == 0) return;

    const alt_body = ts.namedChild(alt, 0);
    const at = ts.getNodeType(alt_body);
    if (isType(at, "compound_statement") or isType(at, "if_statement")) return;
    try reportBraceless(ctx, alt);
}

fn isLoopNode(ntype: []const u8) bool {
    return isType(ntype, "for_statement") or isType(ntype, "while_statement") or
        isType(ntype, "do_statement") or isType(ntype, "switch_statement");
}

/// `style/mandatory-braces` for a loop or switch body.
fn checkLoopBraces(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    const body = ts.childByField(node, "body");
    if (ts.isNull(body)) return;
    if (isType(ts.getNodeType(body), "compound_statement")) return;
    try reportBraceless(ctx, node);
}

/// True when `node` opens a nesting level. An `else if` continues the level
/// of its `if`, so it does not count.
fn opensNesting(node: ts.c.TSNode, ntype: []const u8) bool {
    if (isLoopNode(ntype)) return true;
    if (!isType(ntype, "if_statement")) return false;

    const parent_node = ts.parent(node) orelse return true;
    return !isType(ts.getNodeType(parent_node), "else_clause");
}

fn checkNestingDepth(ctx: *Context, node: ts.c.TSNode, depth: usize) interface.CheckError!void {
    if (depth <= 3) return;
    try ctx.report(
        "complexity/max-nesting-depth",
        ts.getNodeSpan(node),
        "Control flow nesting depth exceeds maximum limit of 3",
        "Flatten nested blocks using early returns, guard clauses, or 'goto cleanup;'",
    );
}

/// Only unsigned types whose conversion rank is at least `int` (32-bit or
/// wider on standard targets). Narrower types like `uint8_t`, `uint16_t`,
/// `unsigned char`, and `unsigned short` undergo C99 integer promotion to
/// signed `int` before `*` or `/`.
fn isUnsignedTypeName(name: []const u8) bool {
    const names = [_][]const u8{
        "size_t",         "uint32_t",       "uint64_t",      "uintptr_t",
        "uintmax_t",      "uint_fast32_t",  "uint_fast64_t", "uint_least32_t",
        "uint_least64_t",
    };
    for (names) |u| {
        if (std.mem.eql(u8, name, u)) return true;
    }
    return false;
}

fn isUnsignedTypeNode(type_node: ts.c.TSNode, source: []const u8) bool {
    var cur = type_node;
    while (true) {
        const nt = ts.getNodeType(cur);
        if (isType(nt, "type_identifier") or isType(nt, "primitive_type")) {
            return isUnsignedTypeName(ts.getNodeText(cur, source));
        }
        if (isType(nt, "sized_type_specifier")) {
            const txt = ts.getNodeText(cur, source);
            return std.mem.indexOf(u8, txt, "unsigned") != null and
                std.mem.indexOf(u8, txt, "char") == null and
                std.mem.indexOf(u8, txt, "short") == null;
        }
        if (isType(nt, "type_descriptor")) {
            const inner = ts.childByField(cur, "type");
            if (ts.isNull(inner)) return false;
            const decl = ts.childByField(cur, "declarator");
            if (!ts.isNull(decl)) return false;
            cur = inner;
            continue;
        }
        return false;
    }
}

fn isScalarIdentDecl(node: ts.c.TSNode, source: []const u8, wanted: []const u8) bool {
    var inner = node;
    if (isType(ts.getNodeType(inner), "init_declarator")) {
        inner = ts.childByField(inner, "declarator");
        if (ts.isNull(inner)) return false;
    }
    if (!isType(ts.getNodeType(inner), "identifier")) return false;
    return std.mem.eql(u8, ts.getNodeText(inner, source), wanted);
}

fn declMatchesScalar(node: ts.c.TSNode, source: []const u8, wanted: []const u8) bool {
    const nt = ts.getNodeType(node);
    if (isType(nt, "parameter_declaration")) {
        const decl = ts.childByField(node, "declarator");
        if (ts.isNull(decl)) return false;
        return isScalarIdentDecl(decl, source, wanted);
    }
    if (isType(nt, "declaration")) {
        var i: u32 = 0;
        const count = ts.namedChildCount(node);
        while (i < count) : (i += 1) {
            const ch = ts.namedChild(node, i);
            if (ts.isNull(ch)) continue;
            if (isScalarIdentDecl(ch, source, wanted)) return true;
        }
    }
    return false;
}

fn isUnsignedLocalOrParam(
    fn_node: ts.c.TSNode,
    source: []const u8,
    ident: []const u8,
) bool {
    var cursor = ts.c.ts_tree_cursor_new(fn_node);
    defer ts.c.ts_tree_cursor_delete(&cursor);

    while (true) {
        const node = ts.c.ts_tree_cursor_current_node(&cursor);
        const nt = ts.getNodeType(node);
        if ((isType(nt, "parameter_declaration") or isType(nt, "declaration")) and
            declMatchesScalar(node, source, ident))
        {
            const type_node = ts.childByField(node, "type");
            if (ts.isNull(type_node)) return false;
            return isUnsignedTypeNode(type_node, source);
        }
        if (ts.c.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.c.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.c.ts_tree_cursor_goto_parent(&cursor)) return false;
        }
    }
}

fn isUnsignedOperand(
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
    if (isType(nt, "sizeof_expression")) return true;
    if (isType(nt, "number_literal")) {
        const txt = ts.getNodeText(cur, source);
        return std.mem.indexOfAny(u8, txt, "uU") != null;
    }
    if (isType(nt, "cast_expression")) {
        const type_desc = ts.childByField(cur, "type");
        if (ts.isNull(type_desc)) return false;
        return isUnsignedTypeNode(type_desc, source);
    }
    if (isType(nt, "identifier")) {
        const def = fn_node orelse return false;
        return isUnsignedLocalOrParam(def, source, ts.getNodeText(cur, source));
    }
    return false;
}

fn checkBitwisePow2(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_node: ?ts.c.TSNode,
) interface.CheckError!void {
    const op = ts.childByField(node, "operator");
    if (ts.isNull(op)) return;

    const op_text = ts.getNodeText(op, ctx.source);
    if (!std.mem.eql(u8, op_text, "*") and !std.mem.eql(u8, op_text, "/")) return;

    const right = ts.childByField(node, "right");
    if (ts.isNull(right) or !isType(ts.getNodeType(right), "number_literal")) return;

    const val = std.fmt.parseInt(u64, ts.getNodeText(right, ctx.source), 0) catch 0;
    if (!isPowerOfTwo(val)) return;

    const left = ts.childByField(node, "left");
    if (ts.isNull(left) or !isUnsignedOperand(left, ctx.source, fn_node)) return;

    try ctx.report(
        "c/bitwise-pow2",
        ts.getNodeSpan(node),
        "Multiplication or division by a constant power of two",
        "Use bitwise shift ('<<' or '>>') for power-of-two arithmetic on " ++
            "unsigned values",
    );
}

fn checkOperatorLinebreak(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    const left = ts.childByField(node, "left");
    const op = ts.childByField(node, "operator");
    const right = ts.childByField(node, "right");
    if (ts.isNull(left) or ts.isNull(op) or ts.isNull(right)) return;

    // The operator stayed on the left operand's line while the right operand
    // moved down, leaving the operator dangling at the end.
    const op_row = ts.c.ts_node_start_point(op).row;
    if (op_row != ts.c.ts_node_end_point(left).row) return;
    if (ts.c.ts_node_start_point(right).row <= op_row) return;

    try ctx.report(
        "style/operator-linebreak",
        ts.getNodeSpan(op),
        "Binary operator placed at the end of a broken line",
        "Move the binary operator to the beginning of the next line",
    );
}

/// True when `sum` is an addition and one of its operands equals `bound`.
fn sumsInto(sum: ts.c.TSNode, bound: ts.c.TSNode, source: []const u8) bool {
    if (!isType(ts.getNodeType(sum), "binary_expression")) return false;

    const op = ts.childByField(sum, "operator");
    if (ts.isNull(op)) return false;
    if (!std.mem.eql(u8, ts.getNodeText(op, source), "+")) return false;

    return additionUses(sum, ts.getNodeText(bound, source), source);
}

/// True when either side of `sum` equals `bound`.
fn additionUses(sum: ts.c.TSNode, bound: []const u8, source: []const u8) bool {
    const left = ts.childByField(sum, "left");
    if (!ts.isNull(left) and std.mem.eql(u8, ts.getNodeText(left, source), bound)) return true;

    const right = ts.childByField(sum, "right");
    return !ts.isNull(right) and std.mem.eql(u8, ts.getNodeText(right, source), bound);
}

/// `security/no-post-overflow-check`: `a + b < a` tests after the overflow.
fn checkPostOverflowCheck(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    const op = ts.childByField(node, "operator");
    if (ts.isNull(op)) return;

    const op_text = ts.getNodeText(op, ctx.source);
    if (!isComparison(op_text)) return;

    const left = ts.childByField(node, "left");
    const right = ts.childByField(node, "right");
    if (ts.isNull(left) or ts.isNull(right)) return;

    const suspicious = sumsInto(left, right, ctx.source) or sumsInto(right, left, ctx.source);
    if (!suspicious) return;

    try ctx.report(
        "security/no-post-overflow-check",
        ts.getNodeSpan(node),
        "Post-addition overflow check relies on undefined signed overflow or " ++
            "pointer wraparound",
        "Use a pre-condition bounds check before addition (e.g. 'a > SIZE_MAX - b')",
    );
}

fn isComparison(op_text: []const u8) bool {
    return std.mem.eql(u8, op_text, "<") or std.mem.eql(u8, op_text, "<=") or
        std.mem.eql(u8, op_text, ">") or std.mem.eql(u8, op_text, ">=");
}

/// `security/safe-realloc` for `p = realloc(p, n)` and for the initialised
/// declaration `void *p = realloc(p, n)`.
fn checkSafeRealloc(ctx: *Context, node: ts.c.TSNode) interface.CheckError!void {
    if (isType(ts.getNodeType(node), "init_declarator")) {
        const target = ts.childByField(node, "declarator");
        const value = ts.childByField(node, "value");
        if (ts.isNull(target) or ts.isNull(value)) return;
        return reportReallocIntoSelf(ctx, node, target, value);
    }

    const left = ts.childByField(node, "left");
    const right = ts.childByField(node, "right");
    if (ts.isNull(left) or ts.isNull(right)) return;
    return reportReallocIntoSelf(ctx, node, left, right);
}

fn reportReallocIntoSelf(
    ctx: *Context,
    node: ts.c.TSNode,
    left: ts.c.TSNode,
    right: ts.c.TSNode,
) interface.CheckError!void {
    if (!isType(ts.getNodeType(right), "call_expression")) return;

    const fn_node = ts.childByField(right, "function");
    if (ts.isNull(fn_node)) return;
    if (!std.mem.eql(u8, ts.getNodeText(fn_node, ctx.source), "realloc")) return;

    const args = ts.childByField(right, "arguments");
    if (ts.isNull(args) or ts.namedChildCount(args) == 0) return;

    const first_arg = ts.namedChild(args, 0);
    const left_txt = ts.getNodeText(left, ctx.source);
    if (!std.mem.eql(u8, left_txt, ts.getNodeText(first_arg, ctx.source))) return;

    try ctx.report(
        "security/safe-realloc",
        ts.getNodeSpan(node),
        "Direct reassignment of pointer in 'realloc' leaks memory on failure",
        "Assign 'realloc' result to a temporary pointer 'void *tmp' and check for " ++
            "NULL before updating target pointer",
    );
}

fn checkSubroutineAbort(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_node: ?ts.c.TSNode,
) interface.CheckError!void {
    const fn_ref = ts.childByField(node, "function");
    if (ts.isNull(fn_ref)) return;
    if (!isTerminatingCall(ts.getNodeText(fn_ref, ctx.source))) return;
    if (fn_node) |definition| {
        const decl = ts.childByField(definition, "declarator");
        if (!ts.isNull(decl) and std.mem.eql(u8, declaratorName(decl, ctx.source), "main")) return;
    }

    try ctx.report(
        "c/no-subroutine-abort",
        ts.getNodeSpan(node),
        "Subroutine must not terminate the process directly",
        "Propagate an explicit error status code back to the caller",
    );
}

fn isTerminatingCall(fn_name: []const u8) bool {
    const names = [_][]const u8{ "exit", "_Exit", "quick_exit", "die", "err", "errx" };
    for (names) |name| {
        if (std.mem.eql(u8, fn_name, name)) return true;
    }
    return false;
}

fn checkBannedFunctions(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_name: []const u8,
) interface.CheckError!void {
    const names = [_][]const u8{
        "strcpy", "strcat", "sprintf", "vsprintf", "gets",
        "atoi",   "atol",   "atoll",   "strtok",
    };
    for (names) |name| {
        if (!std.mem.eql(u8, fn_name, name)) continue;
        try ctx.report(
            "security/banned-functions",
            ts.getNodeSpan(node),
            "Call to banned unsafe standard library routine",
            "Use bounded alternatives (snprintf, memcpy with explicit bounds, " ++
                "strtol/strtoul)",
        );
        return;
    }
}

fn checkAssertSideEffects(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_name: []const u8,
) interface.CheckError!void {
    if (!std.mem.eql(u8, fn_name, "assert")) return;

    const args = ts.childByField(node, "arguments");
    if (ts.isNull(args) or ts.namedChildCount(args) == 0) return;

    const arg0 = ts.namedChild(args, 0);
    if (!hasSideEffects(arg0, ctx.source)) return;

    try ctx.report(
        "security/assert-no-side-effects",
        ts.getNodeSpan(arg0),
        "Expression inside 'assert()' contains side effects or function calls " ++
            "that vanish under -DNDEBUG",
        "Evaluate the operation into a variable before calling assert(), or use " ++
            "an explicit guard with abort()",
    );
}

fn checkEintrLoop(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_name: []const u8,
) interface.CheckError!void {
    const names = [_][]const u8{ "read", "write", "poll", "waitpid" };
    var matched = false;
    for (names) |name| {
        if (std.mem.eql(u8, fn_name, name)) matched = true;
    }
    if (!matched) return;

    if (enclosingLoop(node)) |loop| {
        if (subtreeHasIdent(loop, ctx.source, "EINTR")) return;
    }

    try ctx.report(
        "security/eintr-loop",
        ts.getNodeSpan(node),
        "Interruptible blocking syscall is not wrapped in an EINTR retry loop",
        "Wrap read/write/poll in a loop that retries when return value is -1 " ++
            "and errno == EINTR",
    );
}

fn checkCloexec(ctx: *Context, node: ts.c.TSNode, fn_name: []const u8) interface.CheckError!void {
    const names = [_][]const u8{
        "open",    "openat",        "socket",
        "accept4", "epoll_create1", "pipe2",
    };
    var matched = false;
    for (names) |name| {
        if (std.mem.eql(u8, fn_name, name)) matched = true;
    }
    if (!matched) return;

    const args = ts.childByField(node, "arguments");
    if (!ts.isNull(args) and
        std.mem.indexOf(u8, ts.getNodeText(args, ctx.source), "CLOEXEC") != null) return;

    try ctx.report(
        "security/cloexec-required",
        ts.getNodeSpan(node),
        "File descriptor or socket opened without close-on-exec flag",
        "Bitwise-OR 'O_CLOEXEC' or 'SOCK_CLOEXEC' into the flags argument",
    );
}

fn isZeroLiteral(text: []const u8) bool {
    return std.mem.eql(u8, text, "0") or
        std.mem.eql(u8, text, "0x0") or
        std.mem.eql(u8, text, "0X0") or
        std.mem.eql(u8, text, "0u") or
        std.mem.eql(u8, text, "0U") or
        std.mem.eql(u8, text, "'\\0'");
}

fn checkMemsetScrub(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_name: []const u8,
) interface.CheckError!void {
    if (!std.mem.eql(u8, fn_name, "memset")) return;

    const args = ts.childByField(node, "arguments");
    if (ts.isNull(args) or ts.namedChildCount(args) < 3) return;
    const fill = std.mem.trim(u8, ts.getNodeText(ts.namedChild(args, 1), ctx.source), " \t");
    if (!isZeroLiteral(fill)) return;

    const parent_stmt = ts.parent(node) orelse return;
    var next_sib = ts.c.ts_node_next_sibling(parent_stmt);
    while (!ts.isNull(next_sib) and isType(ts.getNodeType(next_sib), "comment")) {
        next_sib = ts.c.ts_node_next_sibling(next_sib);
    }
    if (ts.isNull(next_sib)) return;
    if (!precedesRelease(next_sib, ctx.source)) return;

    try ctx.report(
        "security/no-plain-memset-scrub",
        ts.getNodeSpan(node),
        "Plain 'memset' before return or cleanup may be optimized away by the " ++
            "compiler",
        "For sensitive buffers, use a volatile pointer loop paired with a " ++
            "compiler memory barrier",
    );
}

fn isCleanupOrReturnNode(node: ts.c.TSNode, source: []const u8) bool {
    const nt = ts.getNodeType(node);
    if (isType(nt, "return_statement")) return true;
    if (isType(nt, "labeled_statement")) {
        const label = ts.childByField(node, "label");
        return !ts.isNull(label) and std.mem.eql(u8, ts.getNodeText(label, source), "cleanup");
    }
    if (isType(nt, "call_expression")) {
        const callee = ts.childByField(node, "function");
        return !ts.isNull(callee) and std.mem.eql(u8, ts.getNodeText(callee, source), "free");
    }
    return false;
}

/// True when the AST statement after the scrub is a `return`, a `cleanup:`
/// label, or calls `free()`. Matches AST nodes instead of substrings so
/// identifiers like `free_list` and `return_code` do not trigger.
fn precedesRelease(stmt: ts.c.TSNode, source: []const u8) bool {
    var cursor = ts.c.ts_tree_cursor_new(stmt);
    defer ts.c.ts_tree_cursor_delete(&cursor);

    while (true) {
        const cur = ts.c.ts_tree_cursor_current_node(&cursor);
        if (isCleanupOrReturnNode(cur, source)) return true;
        if (ts.c.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.c.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.c.ts_tree_cursor_goto_parent(&cursor)) return false;
        }
    }
}

fn checkCalls(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_node: ?ts.c.TSNode,
) interface.CheckError!void {
    const fn_ref = ts.childByField(node, "function");
    if (ts.isNull(fn_ref)) return;
    const fn_name = ts.getNodeText(fn_ref, ctx.source);

    try checkSubroutineAbort(ctx, node, fn_node);
    try checkBannedFunctions(ctx, node, fn_name);
    try checkAssertSideEffects(ctx, node, fn_name);
    try checkEintrLoop(ctx, node, fn_name);
    try checkCloexec(ctx, node, fn_name);
    try checkMemsetScrub(ctx, node, fn_name);
}

/// `c/return-var-name`: the status returned from a `goto cleanup` function is
/// named `res`.
fn checkReturnVarName(
    ctx: *Context,
    node: ts.c.TSNode,
    fn_node: ts.c.TSNode,
) interface.CheckError!void {
    if (!subtreeHasNodeType(fn_node, "labeled_statement")) return;

    const expr = ts.namedChild(node, 0);
    if (ts.isNull(expr) or !isType(ts.getNodeType(expr), "identifier")) return;
    if (std.mem.eql(u8, ts.getNodeText(expr, ctx.source), "res")) return;

    try ctx.report(
        "c/return-var-name",
        ts.getNodeSpan(expr),
        "Primary return status variable must be named 'res'",
        "Rename the return status variable to 'res'",
    );
}

fn visit(
    ctx: *Context,
    node: ts.c.TSNode,
    current_fn: ?ts.c.TSNode,
    depth: usize,
) interface.CheckError!WalkState {
    if (ts.isNull(node)) return .{ .fn_node = current_fn, .depth = depth };

    const ntype = ts.getNodeType(node);
    var state = WalkState{ .fn_node = current_fn, .depth = depth };

    if (isType(ntype, "function_definition")) {
        state.fn_node = node;
        state.depth = 0;
        try checkFunctionDefinition(ctx, node);
    }
    if (isType(ntype, "declaration")) try checkDeclaration(ctx, node, current_fn);
    if (isType(ntype, "field_declaration") or isType(ntype, "type_definition")) {
        var di: u32 = 0;
        const count = ts.namedChildCount(node);
        while (di < count) : (di += 1) {
            const child = ts.namedChild(node, di);
            if (!ts.isNull(child)) try checkCamelCaseDeclarator(ctx, child);
        }
    }
    if (isType(ntype, "struct_specifier")) {
        const name = ts.childByField(node, "name");
        if (!ts.isNull(name)) try checkCamelCaseDeclarator(ctx, name);
    }
    if (isType(ntype, "array_declarator") and current_fn != null) try checkVla(ctx, node);
    if (isType(ntype, "for_statement")) try checkLoopCounterScope(ctx, node);
    if (isType(ntype, "while_statement")) try checkInfiniteLoopFor(ctx, node);

    if (isType(ntype, "sized_type_specifier") or
        (isType(ntype, "primitive_type") and
            std.mem.eql(u8, ts.getNodeText(node, ctx.source), "int")))
    {
        try checkExplicitIntTypes(ctx, node, current_fn);
    }

    if (isLoopNode(ntype) or isType(ntype, "if_statement")) {
        try checkStatementBraces(ctx, node, ntype);
    }
    if (isType(ntype, "struct_specifier") or isType(ntype, "union_specifier") or
        isType(ntype, "enum_specifier")) try checkStatementBraces(ctx, node, ntype);
    if (isLoopNode(ntype)) try checkLoopBraces(ctx, node);
    if (isType(ntype, "if_statement")) try checkIfBraces(ctx, node);
    if (opensNesting(node, ntype)) {
        state.depth += 1;
        try checkNestingDepth(ctx, node, state.depth);
    }

    if (isType(ntype, "binary_expression")) {
        try checkBitwisePow2(ctx, node, current_fn);
        try checkOperatorLinebreak(ctx, node);
        try checkPostOverflowCheck(ctx, node);
    }
    if (isType(ntype, "assignment_expression") or isType(ntype, "init_declarator")) {
        try checkSafeRealloc(ctx, node);
    }
    if (isType(ntype, "call_expression")) try checkCalls(ctx, node, current_fn);
    if (isType(ntype, "return_statement")) {
        if (current_fn) |definition| try checkReturnVarName(ctx, node, definition);
    }

    return state;
}

fn isHeaderContainer(t: []const u8) bool {
    return isType(t, "translation_unit") or isType(t, "preproc_ifdef") or
        isType(t, "preproc_if") or isType(t, "preproc_else") or
        isType(t, "preproc_elif") or isType(t, "linkage_specification") or
        isType(t, "declaration_list");
}

fn isDeclaratorNode(t: []const u8) bool {
    return isType(t, "identifier") or isType(t, "function_declarator") or
        isType(t, "pointer_declarator") or isType(t, "array_declarator") or
        isType(t, "parenthesized_declarator") or isType(t, "init_declarator");
}

fn putHeaderSymbol(
    allocator: std.mem.Allocator,
    decl: ts.c.TSNode,
    source: []const u8,
    out: *std.StringHashMap(void),
) error{OutOfMemory}!void {
    const name = declaratorName(decl, source);
    if (name.len == 0 or out.contains(name)) return;
    try out.put(try allocator.dupe(u8, name), {});
}

fn collectDeclarationSymbols(
    allocator: std.mem.Allocator,
    node: ts.c.TSNode,
    source: []const u8,
    out: *std.StringHashMap(void),
) error{OutOfMemory}!void {
    var ci: u32 = 0;
    const count = ts.namedChildCount(node);
    while (ci < count) : (ci += 1) {
        const child = ts.namedChild(node, ci);
        if (ts.isNull(child) or !isDeclaratorNode(ts.getNodeType(child))) continue;
        try putHeaderSymbol(allocator, child, source, out);
    }
}

/// Collect non-`static` top-level function and variable declarations from a C
/// header AST so `c/internal-linkage` does not flag public API definitions.
pub fn collectHeaderSymbols(
    allocator: std.mem.Allocator,
    tree: *const ts.c.TSTree,
    source: []const u8,
    out: *std.StringHashMap(void),
) error{OutOfMemory}!void {
    const root = ts.c.ts_tree_root_node(tree);
    if (ts.isNull(root)) return;

    var stack = std.ArrayList(ts.c.TSNode).empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, root);

    while (stack.items.len > 0) {
        const node = stack.pop().?;
        if (ts.isNull(node)) continue;

        const ntype = ts.getNodeType(node);
        if (isHeaderContainer(ntype)) {
            var ci: u32 = ts.namedChildCount(node);
            while (ci > 0) {
                ci -= 1;
                try stack.append(allocator, ts.namedChild(node, ci));
            }
            continue;
        }
        if (hasStorageClass(node, source, "static")) continue;

        if (isType(ntype, "function_definition")) {
            const decl = ts.childByField(node, "declarator");
            if (!ts.isNull(decl)) try putHeaderSymbol(allocator, decl, source, out);
            continue;
        }
        if (isType(ntype, "declaration")) {
            try collectDeclarationSymbols(allocator, node, source, out);
        }
    }
}

fn checkSource(source: []const u8, file_path: []const u8) !std.ArrayList(diagnostic.Diagnostic) {
    const parser = ts.c.ts_parser_new();
    defer ts.c.ts_parser_delete(parser);
    _ = ts.c.ts_parser_set_language(parser, ts.tree_sitter_c());

    const tree = ts.c.ts_parser_parse_string(parser, null, source.ptr, @intCast(source.len));
    defer ts.c.ts_tree_delete(tree);
    const root = ts.c.ts_tree_root_node(tree);

    var diags = std.ArrayList(diagnostic.Diagnostic).empty;
    var ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = file_path,
        .source = source,
        .diagnostics = &diags,
    };
    try run(&ctx, root);
    return diags;
}

test "valid.c produces zero diagnostics" {
    // Same text as tests/fixtures/c/valid.c; the fixture is not importable
    // from here, so the sample is repeated line by line.
    const src =
        "#define _POSIX_C_SOURCE 200809L\n" ++
        "#include <stdio.h>\n" ++
        "#include <stdint.h>\n" ++
        "\n" ++
        "static int32_t calculate_total(int32_t a, int32_t b) {\n" ++
        "    int32_t res = 0;\n" ++
        "    if (a > 0) {\n" ++
        "        res = a + b;\n" ++
        "    } else {\n" ++
        "        res = b;\n" ++
        "    }\n" ++
        "    return res;\n" ++
        "}\n" ++
        "\n" ++
        "int main(int argc, char **argv) {\n" ++
        "    int32_t total = calculate_total(10, 20);\n" ++
        "    (void)argc;\n" ++
        "    (void)argv;\n" ++
        "    return total == 30 ? 0 : 1;\n" ++
        "}\n";
    var diags = try checkSource(src, "tests/fixtures/c/valid.c");
    defer diags.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
}

test "c/no-vla trigger" {
    const src = "static void foo(size_t n) { uint8_t arr[n]; }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "c/no-vla")) found = true;
    }
    try std.testing.expect(found);
}

test "c/no-subroutine-abort trigger" {
    const src = "static void foo(void) { exit(1); }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "c/no-subroutine-abort")) found = true;
    }
    try std.testing.expect(found);
}

test "c/no-camel-case trigger" {
    const src = "static void myFunc(void) {}";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "c/no-camel-case")) found = true;
    }
    try std.testing.expect(found);
}

test "c/no-camel-case allows uppercase acronym segments in snake_case" {
    const allowed = [_][]const u8{
        "static void HTTP_parser(void) {}",
        "static void v2_API_client(void) {}",
        "static void SHA256_ctx(void) {}",
        "static void UUID_buf(void) {}",
        "static void get_TLS_ctx(void) {}",
        "static void parse_URL_v2(void) {}",
    };
    for (allowed) |src| {
        var diags = try checkSource(src, "test.c");
        defer diags.deinit(std.testing.allocator);
        for (diags.items) |d| {
            try std.testing.expect(!std.mem.eql(u8, d.rule_id, "c/no-camel-case"));
        }
    }

    const rejected = [_][]const u8{
        "static void HTTPParser(void) {}",
        "static void sha256Ctx(void) {}",
        "static void V2ApiClient(void) {}",
        "static void parse_myJson(void) {}",
        "static void Bad_name(void) {}",
    };
    for (rejected) |src| {
        var diags = try checkSource(src, "test.c");
        defer diags.deinit(std.testing.allocator);
        var found = false;
        for (diags.items) |d| {
            if (std.mem.eql(u8, d.rule_id, "c/no-camel-case")) found = true;
        }
        try std.testing.expect(found);
    }
}

test "c/return-var-name trigger" {
    const src = "static int32_t foo(void) { int32_t status = 0; goto cleanup; " ++
        "cleanup: return status; }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "c/return-var-name")) found = true;
    }
    try std.testing.expect(found);
}

test "style/mandatory-braces trigger" {
    const src = "static void foo(int32_t x) { if (x > 0) return; }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "style/mandatory-braces")) found = true;
    }
    try std.testing.expect(found);
}

test "style/brace-placement trigger" {
    const src = "static void foo(void)\n{\n}";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "style/brace-placement")) found = true;
    }
    try std.testing.expect(found);
}

test "c/explicit-int-types trigger" {
    const src = "static int foo(void) { short x = 1; return 0; }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "c/explicit-int-types")) found = true;
    }
    try std.testing.expect(found);
}

test "c/declarations-at-top and c/uninitialized-local trigger" {
    const src =
        "static int32_t foo(int32_t x) { int32_t a = 1; a += x; " ++
        "int32_t b; return a + b; }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found_top = false;
    var found_uninit = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "c/declarations-at-top")) found_top = true;
        if (std.mem.eql(u8, d.rule_id, "c/uninitialized-local")) found_uninit = true;
    }
    try std.testing.expect(found_top);
    try std.testing.expect(found_uninit);
}

test "c/uninitialized-local skips unused and unconditionally overwritten locals" {
    const cases = [_][]const u8{
        "static void foo(void) { int32_t unused; }",
        "static int32_t foo(int32_t x) { int32_t val; val = x + 1; return val; }",
        "static int32_t foo(int32_t x) { int32_t res; res = x; " ++
            "if (x < 0) { goto cleanup; } cleanup: return res; }",
    };
    for (cases) |src| {
        var diags = try checkSource(src, "test.c");
        defer diags.deinit(std.testing.allocator);
        for (diags.items) |d| {
            try std.testing.expect(!std.mem.eql(u8, d.rule_id, "c/uninitialized-local"));
        }
    }
}

test "c/uninitialized-local flags return var uninitialized before branch to cleanup" {
    const src =
        "static int32_t foo(int32_t x) { int32_t res; " ++
        "if (x < 0) { goto cleanup; } res = x; cleanup: return res; }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "c/uninitialized-local")) found = true;
    }
    try std.testing.expect(found);
}

test "c/uninitialized-local handles nested block goto, switch, alias, and same-decl use" {
    const should_flag = [_][]const u8{
        "static int32_t foo(int32_t x) { int32_t res; " ++
            "{ if (x < 0) { goto cleanup; } } res = x; cleanup: return res; }",
        "static int32_t foo(int32_t k) { int32_t res; " ++
            "switch (k) { case 1: res = 1; break; default: break; } return res; }",
        "static int32_t foo(void) { int32_t x; int32_t *p = &x; *p = 1; return *p; }",
        "static int32_t foo(void) { int32_t x, y = x; return y; }",
    };
    for (should_flag) |src| {
        var diags = try checkSource(src, "test.c");
        defer diags.deinit(std.testing.allocator);
        var found = false;
        for (diags.items) |d| {
            if (std.mem.eql(u8, d.rule_id, "c/uninitialized-local")) found = true;
        }
        try std.testing.expect(found);
    }

    const should_allow = [_][]const u8{
        "static int32_t foo(int32_t k) { int32_t res; res = 0; " ++
            "switch (k) { case 1: res = 1; break; default: break; } return res; }",
        "static int32_t foo(int32_t x) { int32_t res; res = x; " ++
            "{ if (x < 0) { goto cleanup; } } cleanup: return res; }",
    };
    for (should_allow) |src| {
        var diags = try checkSource(src, "test.c");
        defer diags.deinit(std.testing.allocator);
        for (diags.items) |d| {
            try std.testing.expect(!std.mem.eql(u8, d.rule_id, "c/uninitialized-local"));
        }
    }
}

test "c/loop-counter-scope trigger" {
    const src = "static void foo(void) { size_t i = 0; for (i = 0; i < 10; i++) {} }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "c/loop-counter-scope")) found = true;
    }
    try std.testing.expect(found);
}

test "c/const-lookup-tables trigger" {
    const src = "static uint8_t table[] = { 1, 2, 3 };";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "c/const-lookup-tables")) found = true;
    }
    try std.testing.expect(found);
}

test "c/internal-linkage trigger" {
    const src = "void foo(void) {}";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "c/internal-linkage")) found = true;
    }
    try std.testing.expect(found);
}

test "c/infinite-loop-for trigger" {
    const src = "static void foo(void) { while (1) {} }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "c/infinite-loop-for")) found = true;
    }
    try std.testing.expect(found);
}

test "security/safe-realloc trigger" {
    const src = "static void foo(void) { void *buf = NULL; buf = realloc(buf, 100); }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "security/safe-realloc")) found = true;
    }
    try std.testing.expect(found);
}

test "security/assert-no-side-effects trigger" {
    const src = "static void foo(int32_t x) { assert(x++ > 0); }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "security/assert-no-side-effects")) found = true;
    }
    try std.testing.expect(found);
}

test "security/no-post-overflow-check trigger" {
    const src = "static void foo(uint32_t a, uint32_t b) { if (a + b < a) { return; } }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "security/no-post-overflow-check")) found = true;
    }
    try std.testing.expect(found);
}

test "security/eintr-loop trigger" {
    const src = "static void foo(int32_t fd, void *buf) { read(fd, buf, 10); }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "security/eintr-loop")) found = true;
    }
    try std.testing.expect(found);
}

test "security/eintr-loop ignores close and wrapper calls" {
    const cases = [_][]const u8{
        "static void foo(int32_t fd) { close(fd); }",
        "static void foo(int32_t fd, void *buf) { xread(fd, buf, 10); }",
    };
    for (cases) |src| {
        var diags = try checkSource(src, "test.c");
        defer diags.deinit(std.testing.allocator);
        for (diags.items) |d| {
            try std.testing.expect(!std.mem.eql(u8, d.rule_id, "security/eintr-loop"));
        }
    }
}

test "security/cloexec-required trigger" {
    const src = "static void foo(void) { open(path, 0); }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "security/cloexec-required")) found = true;
    }
    try std.testing.expect(found);
}

test "security/banned-functions trigger" {
    const src = "static void foo(char *dst, const char *src_str) { strcpy(dst, src_str); }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "security/banned-functions")) found = true;
    }
    try std.testing.expect(found);
}

test "security/no-plain-memset-scrub trigger" {
    const should_flag = [_][]const u8{
        "static void foo(void *ptr) { memset(ptr, 0, 100); free(ptr); }",
        "static void foo(void *ptr) { memset(ptr, 0, 100); /* scrub */ return; }",
    };
    for (should_flag) |src| {
        var diags = try checkSource(src, "test.c");
        defer diags.deinit(std.testing.allocator);
        var found = false;
        for (diags.items) |d| {
            if (std.mem.eql(u8, d.rule_id, "security/no-plain-memset-scrub")) found = true;
        }
        try std.testing.expect(found);
    }
}

test "security/no-plain-memset-scrub ignores substring matches in identifiers" {
    const cases = [_][]const u8{
        "static void foo(void *ptr, int32_t *free_list) { memset(ptr, 0, 100); free_list[0] = 1; }",
        "static void foo(void *ptr) { int32_t return_code = 0; " ++
            "memset(ptr, 0, 100); return_code = 1; }",
        "static void foo(void *ptr) { memset(ptr, 0, 100); my_free(ptr); }",
    };
    for (cases) |src| {
        var diags = try checkSource(src, "test.c");
        defer diags.deinit(std.testing.allocator);
        for (diags.items) |d| {
            try std.testing.expect(!std.mem.eql(u8, d.rule_id, "security/no-plain-memset-scrub"));
        }
    }
}

test "c/bitwise-pow2 trigger" {
    const src = "static uint32_t foo(uint32_t x) { return x * 4; }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "c/bitwise-pow2")) found = true;
    }
    try std.testing.expect(found);
}

test "c/bitwise-pow2 skips signed and unknown operands" {
    const cases = [_][]const u8{
        "static int32_t foo(int32_t x) { return x * 4; }",
        "static int32_t foo(int32_t x) { return x / 8; }",
        "static int32_t foo(void) { int32_t x = -4; return x / 2; }",
        "static uint32_t foo(void) { return ext_val * 4; }",
        "static uint32_t foo(uint32_t *p) { return (uint32_t)((uintptr_t)p * 0); }",
        // Narrow unsigned types promote to signed int in C99.
        "static uint32_t foo(uint8_t x) { return x * 4; }",
        "static uint32_t foo(uint16_t x) { return x / 8; }",
        "static uint32_t foo(unsigned char x) { return x * 2; }",
        "static uint32_t foo(const unsigned short x) { return x * 4; }",
        // Pointer casts, opaque typedefs, and compound expressions are skipped.
        "static size_t foo(void *p) { return (size_t)((uint32_t *)p) * 0; }",
        "static uint32_t foo(uint32_t *p) { return (uint32_t *)p * 4; }",
        "typedef uint32_t my_word_t; static my_word_t foo(my_word_t x) { return x * 4; }",
        "static uint32_t foo(uint32_t a, uint32_t b) { return (a + b) * 4; }",
    };
    for (cases) |src| {
        var diags = try checkSource(src, "test.c");
        defer diags.deinit(std.testing.allocator);
        for (diags.items) |d| {
            try std.testing.expect(!std.mem.eql(u8, d.rule_id, "c/bitwise-pow2"));
        }
    }
}

test "c/bitwise-pow2 triggers on unsigned locals, casts, and size_t" {
    const cases = [_][]const u8{
        "static size_t foo(size_t n) { return n / 8; }",
        "static uint32_t foo(int32_t x) { return (uint32_t)x * 4; }",
        "static unsigned int foo(unsigned int x) { return x * 2; }",
        "static uint32_t foo(const uint32_t x) { return x * 4; }",
        "static size_t foo(void) { uint64_t v = 16; return (size_t)(v / 4); }",
        "static uint32_t foo(uint32_t a, uint32_t b) { return (uint32_t)(a + b) * 4; }",
        "struct s { uint32_t a; uint64_t b; }; " ++
            "static size_t foo(void) { return sizeof(struct s) * 4; }",
        "static size_t foo(uint32_t *p) { return sizeof(*p) / 2; }",
        "static uint32_t foo(void) { return 16u * 4; }",
    };
    for (cases) |src| {
        var diags = try checkSource(src, "test.c");
        defer diags.deinit(std.testing.allocator);
        var found = false;
        for (diags.items) |d| {
            if (std.mem.eql(u8, d.rule_id, "c/bitwise-pow2")) found = true;
        }
        try std.testing.expect(found);
    }
}

test "complexity/max-nesting-depth trigger" {
    const src = "static void foo(int32_t x) { if (x > 0) { for (size_t i = 0; " ++
        "i < 10; i++) { while (x > 1) { switch (x) { default: break; } } } } }";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "complexity/max-nesting-depth")) found = true;
    }
    try std.testing.expect(found);
}

test "declarations-at-top ignores comments" {
    const src = "static void foo(void) {\n\t// comment\n\tint32_t x = 0;\n\t(void)x;\n}";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    for (diags.items) |d| {
        try std.testing.expect(!std.mem.eql(u8, d.rule_id, "c/declarations-at-top"));
    }
}

test "style/operator-linebreak trigger" {
    const src = "static int32_t foo(int32_t a, int32_t b) {\n\treturn a +\n\t\tb;\n}";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "style/operator-linebreak")) found = true;
    }
    try std.testing.expect(found);
}

test "style/operator-linebreak allows operator on next line" {
    const src = "static int32_t foo(int32_t a, int32_t b) {\n\treturn a\n\t\t+ b;\n}";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    for (diags.items) |d| {
        try std.testing.expect(!std.mem.eql(u8, d.rule_id, "style/operator-linebreak"));
    }
}

test "c/local-macro-undef trigger" {
    const src = "static void foo(void) {}\n#define LOCAL_MAX 16\nstatic void bar(void) {}\n";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "c/local-macro-undef")) found = true;
    }
    try std.testing.expect(found);
}

test "c/local-macro-undef satisfied by undef" {
    const src = "static void foo(void) {}\n#define LOCAL_MAX 16\n" ++
        "static void bar(void) {}\n#undef LOCAL_MAX\n";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    for (diags.items) |d| {
        try std.testing.expect(!std.mem.eql(u8, d.rule_id, "c/local-macro-undef"));
    }
}

test "c/local-macro-undef ignores top-of-file macros" {
    const src = "#define _POSIX_C_SOURCE 200809L\n#define BUF_SIZE 64\nstatic void foo(void) {}\n";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    for (diags.items) |d| {
        try std.testing.expect(!std.mem.eql(u8, d.rule_id, "c/local-macro-undef"));
    }
}

test "c/uninitialized-local allows stack array buffers" {
    const src =
        "#include <stdint.h>\n" ++
        "static void foo(void) {\n" ++
        "\tuint8_t buf[8192];\n" ++
        "\t(void)buf;\n" ++
        "}\n";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    for (diags.items) |d| {
        try std.testing.expect(!std.mem.eql(u8, d.rule_id, "c/uninitialized-local"));
    }
}

test "c/explicit-int-types allows unsigned char and printf casts" {
    const src =
        "#include <stdio.h>\n" ++
        "#include <stdint.h>\n" ++
        "static void foo(uint64_t val) {\n" ++
        "\tunsigned char buf[16] = {0};\n" ++
        "\tprintf(\"%lu %zu\", (unsigned long)val, sizeof(buf));\n" ++
        "}\n";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    for (diags.items) |d| {
        try std.testing.expect(!std.mem.eql(u8, d.rule_id, "c/explicit-int-types"));
    }
}

test "c/explicit-int-types still flags non-printf casts" {
    const src =
        "#include <stdint.h>\n" ++
        "static uint64_t foo(uint64_t val) {\n" ++
        "\treturn (unsigned long)val;\n" ++
        "}\n";
    var diags = try checkSource(src, "test.c");
    defer diags.deinit(std.testing.allocator);
    var found = false;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "c/explicit-int-types")) found = true;
    }
    try std.testing.expect(found);
}

test "c/internal-linkage skips symbols declared in headers" {
    const header_src =
        "#ifndef UC_H\n" ++
        "#define UC_H\n" ++
        "typedef struct uc uc_t;\n" ++
        "uc_t *uc_new(void);\n" ++
        "void uc_free(uc_t *uc);\n" ++
        "#endif\n";
    const c_src =
        "#include \"uc.h\"\n" ++
        "uc_t *uc_new(void) { return 0; }\n" ++
        "void uc_free(uc_t *uc) { (void)uc; }\n" ++
        "void helper_internal(void) {}\n";

    const parser = ts.c.ts_parser_new();
    defer ts.c.ts_parser_delete(parser);
    _ = ts.c.ts_parser_set_language(parser, ts.tree_sitter_c());

    var header_syms = std.StringHashMap(void).init(std.testing.allocator);
    defer {
        var it = header_syms.keyIterator();
        while (it.next()) |k| std.testing.allocator.free(k.*);
        header_syms.deinit();
    }

    const h_tree = ts.c.ts_parser_parse_string(
        parser,
        null,
        header_src.ptr,
        @intCast(header_src.len),
    );
    defer ts.c.ts_tree_delete(h_tree);
    try collectHeaderSymbols(std.testing.allocator, h_tree.?, header_src, &header_syms);

    const c_tree = ts.c.ts_parser_parse_string(
        parser,
        null,
        c_src.ptr,
        @intCast(c_src.len),
    );
    defer ts.c.ts_tree_delete(c_tree);

    var diags = std.ArrayList(diagnostic.Diagnostic).empty;
    defer diags.deinit(std.testing.allocator);
    var ctx = Context{
        .allocator = std.testing.allocator,
        .file_path = "uc.c",
        .source = c_src,
        .diagnostics = &diags,
        .c_header_symbols = &header_syms,
    };
    try run(&ctx, ts.c.ts_tree_root_node(c_tree.?));

    var linkage_count: usize = 0;
    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, "c/internal-linkage")) {
            linkage_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), linkage_count);
}

test "deep nesting does not overflow stack" {
    var src = std.ArrayList(u8).empty;
    defer src.deinit(std.testing.allocator);
    try src.appendSlice(std.testing.allocator, "static void foo(void) { int32_t x = ");
    for (0..5000) |_| try src.appendSlice(std.testing.allocator, "(");
    try src.appendSlice(std.testing.allocator, "0");
    for (0..5000) |_| try src.appendSlice(std.testing.allocator, ")");
    try src.appendSlice(std.testing.allocator, "; (void)x; }");
    var diags = try checkSource(src.items, "test.c");
    defer diags.deinit(std.testing.allocator);
}
