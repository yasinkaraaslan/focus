tokenize_makefile :: (using buffer: *Buffer_Data, start_offset := -1, count := -1) -> [] Buffer_Region {
    start:  s64 = 0;
    length: s64 = bytes.count;
    if start_offset >= 0 {
        start = clamp(cast(s64) start_offset, 0, cast(s64) bytes.count);
        length = bytes.count - start;
        if count >= 0 then length = min(length, cast(s64) count);
    }
    if length <= 0 return .[];

    memset(tokens.data + start, xx Token_Type.default, length);

    ctx: Make_Tokenizer;
    ctx.buffer = buffer;
    ctx.base   = bytes.data;
    ctx.limit  = bytes.data + start + length;

    p := bytes.data + start;
    while p < ctx.limit {
        line_start := p;
        while p < ctx.limit && p.* != #char "\n" { p += 1; }
        line_end := p;
        if p < ctx.limit && p.* == #char "\n" { p += 1; }

        tokenize_makefile_line(*ctx, line_start, line_end);
    }

    return .[];
}

#scope_file

Make_Continuation :: enum u8 {
    none;
    recipe;
    value;
    prereq;
    comment;
}

Make_Tokenizer :: struct {
    buffer: *Buffer_Data;
    base:   *u8;
    limit:  *u8;

    define_depth: int;
    in_recipe:    bool;
    continuation: Make_Continuation;
}

paint :: inline (ctx: *Make_Tokenizer, start: *u8, end: *u8, type: Token_Type) {
    if end <= start return;
    offset := cast(s32) (start - ctx.base);
    len    := cast(s32) (end - start);
    if type == .comment {
        highlight_token(ctx.buffer, .{ start = offset, len = len, type = .comment });
    } else {
        memset(ctx.buffer.tokens.data + offset, xx type, len);
    }
}

line_has_continuation :: (line_start: *u8, line_end: *u8) -> bool {
    if line_end <= line_start return false;
    slashes := 0;
    q := line_end - 1;
    while q >= line_start && q.* == #char "\\" {
        slashes += 1;
        if q == line_start break;
        q -= 1;
    }
    return (slashes & 1) == 1;
}

skip_spaces :: inline (p: *u8, end: *u8) -> *u8 {
    while p < end && (p.* == #char " " || p.* == #char "\t") { p += 1; }
    return p;
}

read_word :: (p: *u8, end: *u8) -> string, *u8 {
    start := p;
    while p < end && (ascii_is_alnum(p.*) || p.* == #char "_" || p.* == #char "-" || p.* == #char ".") {
        p += 1;
    }
    return string.{ count = p - start, data = start }, p;
}

tokenize_makefile_line :: (ctx: *Make_Tokenizer, line_start: *u8, line_end: *u8) {
    has_cont := line_has_continuation(line_start, line_end);
    content_end := line_end;
    if has_cont {
        content_end = line_end - 1;
        paint(ctx, content_end, line_end, .operation);
    }

    if ctx.continuation != .none {
        if #complete ctx.continuation == {
            case .comment;
                paint(ctx, line_start, content_end, .comment);
                if !has_cont then ctx.continuation = .none;
            case .recipe;
                in_comment := tokenize_recipe_content(ctx, line_start, content_end);
                // In shell recipes, a trailing backslash inside a shell comment does not continue.
                if in_comment && has_cont {
                    paint(ctx, content_end, line_end, .comment);
                    ctx.continuation = .none;
                } else if !has_cont {
                    ctx.continuation = .none;
                }
            case .value;
                tokenize_make_value(ctx, line_start, content_end);
                if !has_cont then ctx.continuation = .none;
            case .prereq;
                saw_recipe, in_comment := tokenize_prerequisites(ctx, line_start, content_end);
                if in_comment && saw_recipe && has_cont {
                    paint(ctx, content_end, line_end, .comment);
                    ctx.continuation = .none;
                } else if has_cont {
                    ctx.continuation = ifx saw_recipe then .recipe else .prereq;
                } else {
                    ctx.continuation = .none;
                }
            case .none;
        }
        return;
    }

    if ctx.define_depth > 0 {
        p := skip_spaces(line_start, content_end);
        if p < content_end {
            word, after_word := read_word(p, content_end);
            if word == "endef" && (after_word == content_end || after_word.* == #char " " || after_word.* == #char "\t" || after_word.* == #char "#") {
                paint(ctx, p, after_word, .keyword);
                tokenize_make_value(ctx, after_word, content_end);
                ctx.define_depth -= 1;
                return;
            }
            if try_tokenize_define_header(ctx, p, content_end) return;
        }
        if line_start < content_end && line_start.* == #char "\t" {
            tokenize_recipe_line(ctx, line_start, content_end, has_cont, line_end);
        } else {
            tokenize_make_value(ctx, line_start, content_end);
        }
        return;
    }

    // Blank / whitespace-only line keeps current recipe state.
    first_nonspace := skip_spaces(line_start, content_end);
    if first_nonspace >= content_end {
        if !has_cont return;
    }

    // Tab-indented line: recipe line.
    if line_start < content_end && line_start.* == #char "\t" {
        tokenize_recipe_line(ctx, line_start, content_end, has_cont, line_end);
        return;
    }

    p := first_nonspace;
    if p >= content_end return;

    // Top-level comment (preserves in_recipe state across comments inside rules).
    if p.* == #char "#" {
        paint(ctx, p, content_end, .comment);
        if has_cont then ctx.continuation = .comment;
        return;
    }

    // Directives and conditionals.
    word, after_word := read_word(p, content_end);
    at_word_boundary := after_word == content_end || after_word.* == #char " " || after_word.* == #char "\t" || after_word.* == #char "#" || after_word.* == #char "(";

    if at_word_boundary {
        if word == "include" || word == "-include" || word == "sinclude" {
            paint(ctx, p, after_word, .directive);
            ctx.in_recipe = false;
            tokenize_make_value(ctx, after_word, content_end);
            if has_cont then ctx.continuation = .value;
            return;
        }

        if word == "vpath" {
            paint(ctx, p, after_word, .directive);
            ctx.in_recipe = false;
            tokenize_make_value(ctx, after_word, content_end);
            if has_cont then ctx.continuation = .value;
            return;
        }

        if word == "ifeq" || word == "ifneq" || word == "ifdef" || word == "ifndef" || word == "endif" || word == "else" {
            paint(ctx, p, after_word, .keyword);
            rest := skip_spaces(after_word, content_end);
            if word == "else" && rest < content_end {
                next_word, after_next := read_word(rest, content_end);
                if (next_word == "ifeq" || next_word == "ifneq" || next_word == "ifdef" || next_word == "ifndef") &&
                   (after_next == content_end || after_next.* == #char " " || after_next.* == #char "\t" || after_next.* == #char "(") {
                    paint(ctx, rest, after_next, .keyword);
                    rest = after_next;
                }
            }
            tokenize_make_value(ctx, rest, content_end);
            if has_cont then ctx.continuation = .value;
            return;
        }

        if word == "undefine" || word == "unexport" {
            paint(ctx, p, after_word, .keyword);
            ctx.in_recipe = false;
            tokenize_var_list(ctx, after_word, content_end);
            if has_cont then ctx.continuation = .value;
            return;
        }

        if word == "endef" {
            paint(ctx, p, after_word, .keyword);
            ctx.in_recipe = false;
            tokenize_make_value(ctx, after_word, content_end);
            return;
        }

        if try_tokenize_define_header(ctx, p, content_end) {
            ctx.in_recipe = false;
            return;
        }

        if word == "override" || word == "export" || word == "private" {
            // Consume chained variable modifier keywords (e.g. "override export FOO := 1").
            cur := p;
            while cur < content_end {
                cur = skip_spaces(cur, content_end);
                w, after_w := read_word(cur, content_end);
                if (w == "override" || w == "export" || w == "private") &&
                   (after_w == content_end || after_w.* == #char " " || after_w.* == #char "\t" || after_w.* == #char "#") {
                    paint(ctx, cur, after_w, .keyword);
                    cur = after_w;
                } else {
                    break;
                }
            }
            ctx.in_recipe = false;
            cur = skip_spaces(cur, content_end);
            assign_pos, assign_len, colon_pos, _ := scan_assignment_and_colon(cur, content_end);
            if assign_pos != null && (colon_pos == null || assign_pos < colon_pos) {
                tokenize_assignment(ctx, cur, assign_pos, assign_pos + assign_len, content_end);
            } else {
                tokenize_var_list(ctx, cur, content_end);
            }
            if has_cont then ctx.continuation = .value;
            return;
        }
    }

    // Distinguish variable assignment from target rule.
    assign_pos, assign_len, colon_pos, colon_len := scan_assignment_and_colon(p, content_end);
    if assign_pos != null && (colon_pos == null || assign_pos < colon_pos) {
        ctx.in_recipe = false;
        tokenize_assignment(ctx, p, assign_pos, assign_pos + assign_len, content_end);
        if has_cont then ctx.continuation = .value;
        return;
    }

    if colon_pos != null {
        tokenize_targets(ctx, p, colon_pos);
        paint(ctx, colon_pos, colon_pos + colon_len, .operation);

        after_colon := skip_spaces(colon_pos + colon_len, content_end);

        // Check for target-specific variable assignment: e.g. "debug: private CFLAGS += -g"
        if try_tokenize_target_specific_var(ctx, after_colon, content_end) {
            ctx.in_recipe = false;
            if has_cont then ctx.continuation = .value;
            return;
        }

        ctx.in_recipe = true;

        // Check for static pattern rule: e.g. "$(OBJS): %.o: %.c"
        _, _, second_colon, second_colon_len := scan_assignment_and_colon(after_colon, content_end, stop_at_semicolon = true);
        if second_colon != null {
            tokenize_targets(ctx, after_colon, second_colon);
            paint(ctx, second_colon, second_colon + second_colon_len, .operation);
            after_colon = second_colon + second_colon_len;
        }

        saw_recipe, in_comment := tokenize_prerequisites(ctx, after_colon, content_end);
        if in_comment && saw_recipe && has_cont {
            paint(ctx, content_end, line_end, .comment);
        } else if has_cont {
            ctx.continuation = ifx saw_recipe then .recipe else .prereq;
        }
        return;
    }

    // Fallback: standalone Make expression (e.g. "$(eval ...)", "$(info ...)", etc.).
    tokenize_make_value(ctx, p, content_end);
    if has_cont then ctx.continuation = .value;
}

try_tokenize_define_header :: (ctx: *Make_Tokenizer, start: *u8, end: *u8) -> bool {
    cur := start;
    first_mod := cur;
    found_define := false;
    define_start: *u8;
    define_end: *u8;

    while cur < end {
        cur = skip_spaces(cur, end);
        w, after_w := read_word(cur, end);
        at_bound := after_w == end || after_w.* == #char " " || after_w.* == #char "\t" || after_w.* == #char "#";
        if at_bound && (w == "override" || w == "export" || w == "private") {
            cur = after_w;
            continue;
        }
        if at_bound && w == "define" {
            found_define = true;
            define_start = cur;
            define_end = after_w;
        }
        break;
    }
    if !found_define return false;

    // Paint any leading modifiers and "define".
    cur = first_mod;
    while cur < define_start {
        cur = skip_spaces(cur, define_start);
        _, after_w := read_word(cur, define_start);
        if after_w > cur {
            paint(ctx, cur, after_w, .keyword);
            cur = after_w;
        } else {
            break;
        }
    }
    paint(ctx, define_start, define_end, .keyword);

    // Variable name and optional assignment operator.
    rest := skip_spaces(define_end, end);
    assign_pos, assign_len, _, _ := scan_assignment_and_colon(rest, end);
    if assign_pos != null {
        tokenize_var_name(ctx, rest, assign_pos);
        paint(ctx, assign_pos, assign_pos + assign_len, .operation);
        tokenize_make_value(ctx, assign_pos + assign_len, end);
    } else {
        tokenize_var_list(ctx, rest, end);
    }

    ctx.define_depth += 1;
    return true;
}

try_tokenize_target_specific_var :: (ctx: *Make_Tokenizer, start: *u8, end: *u8) -> bool {
    cur := start;
    first := cur;
    while cur < end {
        cur = skip_spaces(cur, end);
        w, after_w := read_word(cur, end);
        if (w == "override" || w == "export" || w == "private") &&
           (after_w == end || after_w.* == #char " " || after_w.* == #char "\t") {
            cur = after_w;
        } else {
            break;
        }
    }
    cur = skip_spaces(cur, end);
    assign_pos, assign_len, colon_pos, _ := scan_assignment_and_colon(cur, end, stop_at_semicolon = true);
    if assign_pos == null || (colon_pos != null && colon_pos < assign_pos) return false;

    // Must have a non-empty variable name before the assignment operator.
    if skip_spaces(cur, assign_pos) >= assign_pos return false;

    // Paint modifier keywords.
    m := first;
    while m < cur {
        m = skip_spaces(m, cur);
        _, after_w := read_word(m, cur);
        if after_w > m {
            paint(ctx, m, after_w, .keyword);
            m = after_w;
        } else {
            break;
        }
    }

    tokenize_assignment(ctx, cur, assign_pos, assign_pos + assign_len, end);
    return true;
}

scan_assignment_and_colon :: (start: *u8, end: *u8, stop_at_semicolon := false) -> assign_pos: *u8, assign_len: s64, colon_pos: *u8, colon_len: s64 {
    p := start;
    depth := 0;
    in_single := false;
    in_double := false;

    assign_pos: *u8;
    assign_len: s64;
    colon_pos: *u8;
    colon_len: s64;

    while p < end {
        c := p.*;
        if c == #char "\\" && p + 1 < end {
            p += 2;
            continue;
        }
        if !in_single && !in_double {
            if c == #char "$" && p + 1 < end {
                next := (p + 1).*;
                if next == #char "(" || next == #char "{" {
                    depth += 1;
                    p += 2;
                    continue;
                }
                p += 2;
                continue;
            }
            if depth > 0 {
                if c == #char "(" || c == #char "{" then depth += 1;
                else if c == #char ")" || c == #char "}" then depth -= 1;
                p += 1;
                continue;
            }
            if c == #char "#" break;
            if stop_at_semicolon && c == #char ";" break;

            if c == #char "'" { in_single = true; p += 1; continue; }
            if c == #char "\"" { in_double = true; p += 1; continue; }

            // Check multi-char assignment operators before standalone ':'
            if c == #char ":" {
                if p + 3 < end && (p + 1).* == #char ":" && (p + 2).* == #char ":" && (p + 3).* == #char "=" {
                    if assign_pos == null { assign_pos = p; assign_len = 4; }
                    p += 4;
                    continue;
                }
                if p + 2 < end && (p + 1).* == #char ":" && (p + 2).* == #char "=" {
                    if assign_pos == null { assign_pos = p; assign_len = 3; }
                    p += 3;
                    continue;
                }
                if p + 1 < end && (p + 1).* == #char "=" {
                    if assign_pos == null { assign_pos = p; assign_len = 2; }
                    p += 2;
                    continue;
                }
                if colon_pos == null {
                    colon_pos = p;
                    colon_len = ifx p + 1 < end && (p + 1).* == #char ":" then 2 else 1;
                }
                p += ifx p + 1 < end && (p + 1).* == #char ":" then 2 else 1;
                continue;
            }
            if (c == #char "?" || c == #char "+" || c == #char "!") && p + 1 < end && (p + 1).* == #char "=" {
                if assign_pos == null { assign_pos = p; assign_len = 2; }
                p += 2;
                continue;
            }
            if c == #char "=" {
                if assign_pos == null { assign_pos = p; assign_len = 1; }
                p += 1;
                continue;
            }
        } else {
            if in_single && c == #char "'" then in_single = false;
            else if in_double && c == #char "\"" then in_double = false;
        }
        p += 1;
    }

    return assign_pos, assign_len, colon_pos, colon_len;
}

tokenize_assignment :: (ctx: *Make_Tokenizer, lhs_start: *u8, op_start: *u8, op_end: *u8, end: *u8) {
    tokenize_var_name(ctx, lhs_start, op_start);
    paint(ctx, op_start, op_end, .operation);
    tokenize_make_value(ctx, op_end, end);
}

tokenize_var_name :: (ctx: *Make_Tokenizer, start: *u8, end: *u8) {
    p := skip_spaces(start, end);
    trimmed_end := end;
    while trimmed_end > p && ((trimmed_end - 1).* == #char " " || (trimmed_end - 1).* == #char "\t") {
        trimmed_end -= 1;
    }
    if p >= trimmed_end return;

    full_name := string.{ count = trimmed_end - p, data = p };
    if is_builtin_variable(full_name) {
        paint(ctx, p, trimmed_end, .builtin_variable);
        return;
    }

    while p < trimmed_end {
        if p.* == #char "$" {
            p = tokenize_dollar_expansion(ctx, p, trimmed_end);
        } else if p.* == #char " " || p.* == #char "\t" {
            p += 1;
        } else {
            seg := p;
            while p < trimmed_end && p.* != #char "$" && p.* != #char " " && p.* != #char "\t" { p += 1; }
            paint(ctx, seg, p, .identifier);
        }
    }
}

tokenize_var_list :: (ctx: *Make_Tokenizer, start: *u8, end: *u8) {
    p := start;
    while p < end {
        p = skip_spaces(p, end);
        if p >= end break;
        if p.* == #char "#" {
            paint(ctx, p, end, .comment);
            break;
        }
        if p.* == #char "$" {
            p = tokenize_dollar_expansion(ctx, p, end);
            continue;
        }
        seg := p;
        while p < end && p.* != #char " " && p.* != #char "\t" && p.* != #char "#" && p.* != #char "$" { p += 1; }
        name := string.{ count = p - seg, data = seg };
        paint(ctx, seg, p, ifx is_builtin_variable(name) then .builtin_variable else .identifier);
    }
}

tokenize_targets :: (ctx: *Make_Tokenizer, start: *u8, end: *u8) {
    p := start;
    while p < end {
        p = skip_spaces(p, end);
        if p >= end break;

        seg_start := p;
        has_dollar := false;
        while p < end && p.* != #char " " && p.* != #char "\t" {
            if p.* == #char "$" {
                has_dollar = true;
                break;
            }
            p += 1;
        }

        if !has_dollar {
            name := string.{ count = p - seg_start, data = seg_start };
            paint(ctx, seg_start, p, ifx is_special_target(name) then .directive else .function);
        } else {
            if p > seg_start then paint(ctx, seg_start, p, .function);
            p = tokenize_dollar_expansion(ctx, p, end);
        }
    }
}

tokenize_prerequisites :: (ctx: *Make_Tokenizer, start: *u8, end: *u8) -> saw_recipe: bool, in_comment: bool {
    p := start;
    while p < end {
        c := p.*;
        if c == #char "\\" && p + 1 < end {
            paint(ctx, p, p + 2, .operation);
            p += 2;
            continue;
        }
        if c == #char "#" {
            paint(ctx, p, end, .comment);
            return false, true;
        }
        if c == #char ";" {
            paint(ctx, p, p + 1, .punctuation);
            p = skip_spaces(p + 1, end);
            p = tokenize_recipe_prefixes(ctx, p, end);
            in_comment := tokenize_recipe_content(ctx, p, end);
            return true, in_comment;
        }
        if c == #char "|" {
            paint(ctx, p, p + 1, .operation);
            p += 1;
            continue;
        }
        if c == #char "$" {
            p = tokenize_dollar_expansion(ctx, p, end);
            continue;
        }
        if c == #char "\"" || c == #char "'" {
            p = tokenize_quoted_string(ctx, p, end, c);
            continue;
        }
        p += 1;
    }
    return false, false;
}

tokenize_recipe_line :: (ctx: *Make_Tokenizer, line_start: *u8, content_end: *u8, has_cont: bool, line_end: *u8) {
    p := skip_spaces(line_start, content_end);
    p = tokenize_recipe_prefixes(ctx, p, content_end);
    in_comment := tokenize_recipe_content(ctx, p, content_end);
    if in_comment && has_cont {
        paint(ctx, content_end, line_end, .comment);
        ctx.continuation = .none;
    } else if has_cont {
        ctx.continuation = .recipe;
    }
}

tokenize_recipe_prefixes :: (ctx: *Make_Tokenizer, start: *u8, end: *u8) -> *u8 {
    p := start;
    while p < end && (p.* == #char "@" || p.* == #char "-" || p.* == #char "+") {
        paint(ctx, p, p + 1, .modifier);
        p += 1;
    }
    return p;
}

tokenize_recipe_content :: (ctx: *Make_Tokenizer, start: *u8, end: *u8) -> ended_in_comment: bool {
    p := start;
    expect_command := true;

    while p < end {
        c := p.*;
        if c == #char " " || c == #char "\t" {
            p += 1;
            continue;
        }
        if c == #char "\\" && p + 1 < end {
            paint(ctx, p, p + 2, .operation);
            p += 2;
            expect_command = false;
            continue;
        }
        if c == #char "#" {
            // In shell, '#' begins a comment at start of word (after whitespace or shell separator).
            prev_is_boundary := p == start ||
                                (p - 1).* == #char " " || (p - 1).* == #char "\t" ||
                                (p - 1).* == #char ";" || (p - 1).* == #char "|" ||
                                (p - 1).* == #char "&" || (p - 1).* == #char "(";
            if prev_is_boundary {
                paint(ctx, p, end, .comment);
                return true;
            }
            p += 1;
            continue;
        }
        if c == #char "$" {
            p = tokenize_dollar_expansion(ctx, p, end);
            expect_command = false;
            continue;
        }
        if c == #char "\"" || c == #char "'" {
            p = tokenize_quoted_string(ctx, p, end, c);
            expect_command = false;
            continue;
        }
        if c == #char ";" {
            paint(ctx, p, p + 1, .punctuation);
            p += 1;
            expect_command = true;
            continue;
        }
        if c == #char "|" || c == #char "&" {
            if p + 1 < end && (p + 1).* == c {
                paint(ctx, p, p + 2, .operation);
                p += 2;
            } else {
                paint(ctx, p, p + 1, .operation);
                p += 1;
            }
            expect_command = true;
            continue;
        }
        if c == #char ">" || c == #char "<" {
            if p + 1 < end && ((p + 1).* == c || (p + 1).* == #char "&") {
                paint(ctx, p, p + 2, .operation);
                p += 2;
            } else {
                paint(ctx, p, p + 1, .operation);
                p += 1;
            }
            expect_command = false;
            continue;
        }
        if c == #char "(" || c == #char ")" || c == #char "{" || c == #char "}" {
            paint(ctx, p, p + 1, .punctuation);
            p += 1;
            if c == #char "(" || c == #char "{" then expect_command = true;
            continue;
        }
        if c == #char "=" {
            paint(ctx, p, p + 1, .operation);
            p += 1;
            expect_command = false;
            continue;
        }

        // Read a shell word / token.
        word_start := p;
        while p < end && !is_recipe_delim(p.*) { p += 1; }
        word := string.{ count = p - word_start, data = word_start };

        if is_shell_keyword(word) {
            paint(ctx, word_start, p, .keyword);
            expect_command = word == "then" || word == "else" || word == "elif" || word == "do" || word == "if" || word == "while" || word == "until";
        } else if expect_command && is_shell_builtin(word) {
            paint(ctx, word_start, p, .builtin_function);
            expect_command = false;
        } else if is_number_word(word) {
            paint(ctx, word_start, p, .number);
            expect_command = false;
        } else {
            expect_command = false;
        }
    }

    return false;
}

is_recipe_delim :: inline (c: u8) -> bool {
    return c == #char " " || c == #char "\t" || c == #char "$" || c == #char "\"" || c == #char "'" ||
           c == #char ";" || c == #char "|" || c == #char "&" || c == #char ">" || c == #char "<" ||
           c == #char "(" || c == #char ")" || c == #char "{" || c == #char "}" || c == #char "=" ||
           c == #char "\\" || c == #char "#";
}

tokenize_make_value :: (ctx: *Make_Tokenizer, start: *u8, end: *u8) {
    p := start;
    while p < end {
        c := p.*;
        if c == #char "\\" && p + 1 < end {
            paint(ctx, p, p + 2, .operation);
            p += 2;
            continue;
        }
        if c == #char "#" {
            paint(ctx, p, end, .comment);
            return;
        }
        if c == #char "$" {
            p = tokenize_dollar_expansion(ctx, p, end);
            continue;
        }
        if c == #char "\"" || c == #char "'" {
            p = tokenize_quoted_string(ctx, p, end, c);
            continue;
        }
        if c == #char "(" || c == #char ")" || c == #char "," {
            paint(ctx, p, p + 1, .punctuation);
            p += 1;
            continue;
        }
        if ascii_is_digit(c) && (p == start || (p - 1).* == #char " " || (p - 1).* == #char "\t" || (p - 1).* == #char "(" || (p - 1).* == #char ",") {
            num_start := p;
            while p < end && (ascii_is_alnum(p.*) || p.* == #char "." || p.* == #char "_" || p.* == #char "-" || p.* == #char "/") { p += 1; }
            word := string.{ count = p - num_start, data = num_start };
            if is_number_word(word) then paint(ctx, num_start, p, .number);
            continue;
        }
        p += 1;
    }
}

tokenize_quoted_string :: (ctx: *Make_Tokenizer, start: *u8, end: *u8, quote: u8) -> *u8 {
    p := start;
    paint(ctx, p, p + 1, .string_literal);
    p += 1;

    while p < end {
        c := p.*;
        if quote == #char "\"" && c == #char "\\" && p + 1 < end {
            paint(ctx, p, p + 2, .string_literal);
            p += 2;
            continue;
        }
        if c == #char "$" {
            // Make expands $ references even inside single or double quotes.
            p = tokenize_dollar_expansion(ctx, p, end);
            continue;
        }
        paint(ctx, p, p + 1, .string_literal);
        p += 1;
        if c == quote break;
    }

    return p;
}

tokenize_dollar_expansion :: (ctx: *Make_Tokenizer, start: *u8, end: *u8) -> *u8 {
    if start + 1 >= end {
        paint(ctx, start, end, .operation);
        return end;
    }

    next := (start + 1).*;
    if next == #char "$" {
        paint(ctx, start, start + 2, .operation);
        return start + 2;
    }

    if next == #char "(" || next == #char "{" {
        close: u8 = cast(u8) (ifx next == #char "(" then #char ")" else #char "}");
        paint(ctx, start, start + 2, .punctuation);
        p := start + 2;

        // Check for built-in function call: $(func args...)
        name_start := p;
        while p < end && p.* != close && p.* != #char " " && p.* != #char "\t" && p.* != #char ":" && p.* != #char "$" {
            p += 1;
        }
        name := string.{ count = p - name_start, data = name_start };

        if p < end && (p.* == #char " " || p.* == #char "\t") && is_builtin_function(name) {
            paint(ctx, name_start, p, .builtin_function);
            // Parse function arguments until matching close delimiter.
            inner_depth := 0;
            while p < end {
                c := p.*;
                if c == close {
                    if inner_depth == 0 break;
                    inner_depth -= 1;
                    paint(ctx, p, p + 1, .punctuation);
                    p += 1;
                } else if c == next {
                    inner_depth += 1;
                    paint(ctx, p, p + 1, .punctuation);
                    p += 1;
                } else if c == #char "$" {
                    p = tokenize_dollar_expansion(ctx, p, end);
                } else if c == #char "," {
                    paint(ctx, p, p + 1, .punctuation);
                    p += 1;
                } else if c == #char "\"" || c == #char "'" {
                    p = tokenize_quoted_string(ctx, p, end, c);
                } else {
                    p += 1;
                }
            }
        } else {
            // Variable reference or substitution reference: $(VAR), $(@D), $(SRCS:.c=.o), $(FOO_$(BAR))
            if p > name_start {
                if is_automatic_var_name(name) || is_builtin_variable(name) {
                    paint(ctx, name_start, p, .builtin_variable);
                } else {
                    paint(ctx, name_start, p, .identifier);
                }
            }

            in_subst := false;
            while p < end && p.* != close {
                c := p.*;
                if c == #char "$" {
                    p = tokenize_dollar_expansion(ctx, p, end);
                } else if !in_subst && c == #char ":" {
                    in_subst = true;
                    paint(ctx, p, p + 1, .operation);
                    p += 1;
                } else if in_subst && c == #char "=" {
                    paint(ctx, p, p + 1, .operation);
                    p += 1;
                } else if !in_subst && c != #char " " && c != #char "\t" {
                    seg := p;
                    while p < end && p.* != close && p.* != #char "$" && p.* != #char ":" && p.* != #char " " && p.* != #char "\t" { p += 1; }
                    paint(ctx, seg, p, .identifier);
                } else {
                    p += 1;
                }
            }
        }

        if p < end && p.* == close {
            paint(ctx, p, p + 1, .punctuation);
            p += 1;
        }
        return p;
    }

    if is_single_char_auto_var(next) {
        paint(ctx, start, start + 2, .builtin_variable);
        return start + 2;
    }

    paint(ctx, start, start + 1, .punctuation);
    paint(ctx, start + 1, start + 2, .identifier);
    return start + 2;
}

is_single_char_auto_var :: inline (c: u8) -> bool {
    return c == #char "@" || c == #char "<" || c == #char "^" || c == #char "+" ||
           c == #char "?" || c == #char "*" || c == #char "|" || c == #char "%";
}

is_automatic_var_name :: (name: string) -> bool {
    if name.count == 1 return is_single_char_auto_var(name[0]);
    if name.count == 2 && is_single_char_auto_var(name[0]) && (name[1] == #char "D" || name[1] == #char "F") return true;
    return false;
}

is_number_word :: (word: string) -> bool {
    if !word return false;
    if begins_with(word, "0x") || begins_with(word, "0X") {
        if word.count == 2 return false;
        for i: 2..word.count-1 { if !is_hex(word[i]) return false; }
        return true;
    }
    for word { if !ascii_is_digit(it) return false; }
    return true;
}

is_special_target :: (name: string) -> bool {
    return array_find(SPECIAL_TARGETS, name);
}

is_builtin_function :: (name: string) -> bool {
    return array_find(BUILTIN_FUNCTIONS, name);
}

is_builtin_variable :: (name: string) -> bool {
    return array_find(BUILTIN_VARIABLES, name);
}

is_shell_keyword :: (name: string) -> bool {
    return array_find(SHELL_KEYWORDS, name);
}

is_shell_builtin :: (name: string) -> bool {
    return array_find(SHELL_BUILTINS, name);
}

SPECIAL_TARGETS :: string.[
    ".PHONY",
    ".SUFFIXES",
    ".DEFAULT",
    ".PRECIOUS",
    ".INTERMEDIATE",
    ".NOTINTERMEDIATE",
    ".SECONDARY",
    ".SECONDEXPANSION",
    ".DELETE_ON_ERROR",
    ".IGNORE",
    ".LOW_RESOLUTION_TIME",
    ".SILENT",
    ".EXPORT_ALL_VARIABLES",
    ".NOTPARALLEL",
    ".ONESHELL",
    ".POSIX",
    ".NOEXPORT",
    ".MAKE",
    ".WAIT",
    ".DEFAULT_GOAL",
];

BUILTIN_FUNCTIONS :: string.[
    "subst",
    "patsubst",
    "strip",
    "findstring",
    "filter",
    "filter-out",
    "sort",
    "word",
    "wordlist",
    "words",
    "firstword",
    "lastword",
    "dir",
    "notdir",
    "suffix",
    "basename",
    "addsuffix",
    "addprefix",
    "join",
    "wildcard",
    "realpath",
    "abspath",
    "if",
    "or",
    "and",
    "intcmp",
    "foreach",
    "let",
    "file",
    "call",
    "value",
    "eval",
    "origin",
    "flavor",
    "shell",
    "error",
    "warning",
    "info",
];

BUILTIN_VARIABLES :: string.[
    "MAKE",
    "MAKECMDGOALS",
    "MAKEFILE_LIST",
    "MAKEFILES",
    "MAKEFLAGS",
    "MAKELEVEL",
    "MAKEOVERRIDES",
    "MFLAGS",
    "CURDIR",
    "SHELL",
    "VPATH",
    "SUFFIXES",
    ".DEFAULT_GOAL",
    ".RECIPEPREFIX",
    ".SHELLFLAGS",
    ".FEATURES",
    ".INCLUDE_DIRS",
    ".VARIABLES",
    ".LIBPATTERNS",
    "CC",
    "CXX",
    "CPP",
    "AS",
    "AR",
    "LD",
    "RM",
    "CFLAGS",
    "CXXFLAGS",
    "CPPFLAGS",
    "ASFLAGS",
    "ARFLAGS",
    "LDFLAGS",
    "LDLIBS",
    "OUTPUT_OPTION",
];

SHELL_KEYWORDS :: string.[
    "if",
    "then",
    "else",
    "elif",
    "fi",
    "for",
    "in",
    "do",
    "done",
    "while",
    "until",
    "case",
    "esac",
];

SHELL_BUILTINS :: string.[
    "echo",
    "printf",
    "cd",
    "exit",
    "export",
    "unset",
    "set",
    "test",
    "true",
    "false",
    "return",
    "shift",
    "read",
    "exec",
    "eval",
];
