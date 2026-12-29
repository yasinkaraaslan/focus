C_Definition_Index :: struct {
    revision: u64;
    ready: bool;
    symbols: [..] C_Symbol;
}

refresh_c_definition_index :: (buffer: *Buffer) {
    lock(*buffer.content_lock);
    defer unlock(*buffer.content_lock);

    index := *buffer.c_definitions;
    if index.ready && index.revision == buffer.content_revision return;

    array_reset_keeping_memory(*index.symbols);
    scan_c_definitions(to_string(buffer.bytes), index);
    index.revision = buffer.content_revision;
    index.ready = true;
}

c_identifier_at :: (source: string, offset: s32, include_right_edge: bool)
                 -> name: Offset_Range, tag: bool, member: bool {
    previous: C_Token;
    tokenizer := c_navigation_tokenizer(source, *previous);
    name: Offset_Range;
    tag, member := false;

    while true {
        token := get_next_c_token(*tokenizer);
        if token.type == .eof || token.start > offset break;
        if token.type == .comment || token.type == .multiline_comment {
            if offset < token.start + token.len return .{}, false, false;
            continue;
        }

        if c_is_name(token) {
            end := token.start + token.len;
            if offset < end || (include_right_edge && offset == end) {
                name = .{token.start, end};
                tag = c_is_tag_keyword(previous);
                member = c_punctuation(previous, .period) ||
                         (previous.type == .operation && previous.operation == .arrow);
                if offset < end return name, tag, member;
            }
        }
        previous = token;
    }
    return name, tag, member;
}

find_c_definitions :: (origin_id: Buffer_Id, name: string, tag: bool, position: s32)
                    -> [] Definition_Location /* temp */ {
    candidates: [..] Definition_Location;
    candidates.allocator = temp;
    best_rank := -1;

    scratch: [..] u8;
    scratch.allocator = focus_allocator;
    defer array_free(scratch);

    for * buffer : open_buffers {
        if buffer.lang != .C || buffer.internal || buffer.binary continue;
        id := buffer.id;
        same_file := id == origin_id;
        if !same_file && (!buffer.has_file || (buffer.deleted && !buffer.modified)) continue;

        // Skip parsing/loading unindexed or hollow buffers that do not even contain the target identifier.
        if !buffer.content_loaded {
            if same_file {
                ensure_buffer_loaded(buffer);
            } else {
                ok, text := read_file_text_into_scratch(buffer.file.full_path, *scratch, strip_crlf = false);
                if !ok || fast_find_index_from_left(text, name) < 0 continue;
                ensure_buffer_loaded(buffer);
            }
        } else if !buffer.c_definitions.ready || buffer.c_definitions.revision != buffer.content_revision {
            if fast_find_index_from_left(to_string(buffer.bytes), name) < 0 continue;
        }

        refresh_c_definition_index(buffer);
        is_header := false;
        if buffer.has_file {
            _, _, extension := path_decomp(buffer.file.full_path);
            is_header = extension == "h" || extension == "H";
        }

        for symbol : buffer.c_definitions.symbols {
            if symbol.tag != tag continue;
            if symbol.file_private && !same_file && !is_header continue;
            if symbol.macro && same_file && symbol.name.start > position continue;
            if get_range_as_string(buffer, symbol.name) != name continue;

            // Internal linkage in the current file takes precedence. Otherwise,
            // prefer a definition to a prototype, extern, or forward declaration.
            rank := 0;
            if symbol.definition then rank += 2;
            if same_file then rank += 1;
            if same_file && symbol.file_private then rank += 4;
            if rank < best_rank continue;
            if rank > best_rank {
                candidates.count = 0;
                best_rank = rank;
            }
            array_add(*candidates, .{id, symbol.name.start, buffer.content_revision, .C});
        }
    }
    return candidates;
}

#scope_file

C_Symbol :: struct {
    name: Offset_Range;
    definition: bool;
    file_private: bool;
    tag: bool;
    macro: bool;
}

C_Index_Token :: struct {
    using token: C_Token;
    after_group: s32 = -1;
}

c_navigation_tokenizer :: (source: string, previous: *C_Token) -> Tokenizer {
    tokenizer: Tokenizer;
    tokenizer.buf = source;
    tokenizer.t = source.data;
    tokenizer.max_t = source.data + source.count;
    tokenizer.prev_tokens[0] = previous;
    return tokenizer;
}

c_punctuation :: (token: C_Token, punctuation: type_of(C_Token.punctuation)) -> bool {
    return token.type == .punctuation && token.punctuation == punctuation;
}

c_is_name :: (token: C_Token) -> bool {
    // The highlighter treats common library typedefs and macros as keywords.
    return token.type == .identifier || token.type == .type || token.type == .value;
}

c_is_tag_keyword :: (token: C_Token) -> bool {
    return token.type == .keyword &&
           (token.keyword == .kw_struct || token.keyword == .kw_union || token.keyword == .kw_enum);
}

c_add_symbol :: (index: *C_Definition_Index, token: C_Token, definition: bool,
                 file_private := false, tag := false, macro := false) {
    array_add(*index.symbols, .{.{token.start, token.start + token.len}, definition, file_private, tag, macro});
}

scan_c_definitions :: (source: string, index: *C_Definition_Index) {
    tokens: [..] C_Index_Token;
    defer array_free(tokens);
    openings: [..] s32;
    defer array_free(openings);

    previous: C_Token;
    tokenizer := c_navigation_tokenizer(source, *previous);
    while true {
        eat_white_space(*tokenizer);
        if tokenizer.t < tokenizer.max_t && tokenizer.t.* == #char "#" {
            c_scan_directive(*tokenizer, index);
            previous = .{};
            continue;
        }

        token := get_next_c_token(*tokenizer);
        if token.type == .comment || token.type == .multiline_comment continue;
        i := cast(s32) tokens.count;
        array_add(*tokens, .{token = token});
        if token.type == .eof break;
        previous = token;
        if token.type != .punctuation continue;

        if token.punctuation == {
            case .l_paren;   #through;
            case .l_bracket; #through;
            case .l_brace;   array_add(*openings, i);
            case .r_paren;   #through;
            case .r_bracket; #through;
            case .r_brace;
                if !openings continue;
                // Recover from an unfinished expression at the end of a body.
                if token.punctuation == .r_brace {
                    while openings && tokens[openings[openings.count - 1]].punctuation != .l_brace {
                        openings.count -= 1;
                    }
                    if !openings continue;
                }
                opening := openings[openings.count - 1];
                left := tokens[opening].punctuation;
                if (left == .l_paren && token.punctuation == .r_paren) ||
                   (left == .l_bracket && token.punctuation == .r_bracket) ||
                   (left == .l_brace && token.punctuation == .r_brace) {
                    tokens[opening].after_group = i + 1;
                    openings.count -= 1;
                }
        }
    }

    i: s32;
    while tokens[i].type != .eof {
        next := c_scan_file_declaration(tokens, i, index);
        if next > i {
            i = next;
            continue;
        }

        // Resume after the unknown statement or block. Its contents are not
        // file-scope declarations.
        while tokens[i].type != .eof {
            token := tokens[i];
            i = c_after_token(tokens, i);
            if c_punctuation(token.token, .l_brace) {
                if token.after_group < 0 then return;
                break;
            }
            if c_punctuation(token.token, .semicolon) break;
        }
    }
}

c_scan_directive :: (tokenizer: *Tokenizer, index: *C_Definition_Index) {
    line_end := tokenizer.t;
    while line_end < tokenizer.max_t && line_end.* != #char "\n" line_end += 1;

    // Bound directive parsing to this line, even when the '#' has no name.
    source_end := tokenizer.max_t;
    tokenizer.max_t = line_end;
    directive := get_next_c_token(tokenizer);
    if directive.type == .directive && directive.directive == .di_define {
        name := get_next_c_token(tokenizer);
        while name.type == .multiline_comment name = get_next_c_token(tokenizer);
        if c_is_name(name) then c_add_symbol(index, name, true, macro = true);
    }
    tokenizer.max_t = source_end;

    // Macro replacement text can contain punctuation that resembles declarations.
    while line_end < source_end && (line_end - 1).* == #char "\\" {
        line_end += 1;
        while line_end < source_end && line_end.* != #char "\n" line_end += 1;
    }
    tokenizer.t = line_end;
}

c_after_token :: (tokens: [] C_Index_Token, i: s32) -> s32 {
    if tokens[i].after_group >= 0 return tokens[i].after_group;
    return i + 1;
}

c_scan_file_declaration :: (tokens: [] C_Index_Token, start: s32, index: *C_Definition_Index) -> s32 {
    i := start;
    saw_type, is_static, is_extern, is_typedef := false;
    forward_tag: C_Token;

    while true {
        token := tokens[i].token;
        if token.type == .modifier {
            is_static ||= token.keyword == .kw_static;
            is_extern ||= token.keyword == .kw_extern;
            saw_type ||= token.keyword == .kw_signed || token.keyword == .kw_unsigned;
        } else if c_is_tag_keyword(token) {
            saw_type = true;
            i += 1;
            tag: C_Token;
            if c_is_name(tokens[i].token) {
                tag = tokens[i].token;
                i += 1;
            }
            if c_punctuation(tokens[i].token, .l_brace) && tokens[i].after_group >= 0 {
                if tag.len then c_add_symbol(index, tag, true, tag = true);
                if token.keyword == .kw_enum {
                    c_scan_enum_constants(tokens, i + 1, tokens[i].after_group - 1, index);
                }
                i = tokens[i].after_group;
            } else {
                forward_tag = tag;
            }
            continue;
        } else if token.type == .keyword && token.keyword == .kw_typedef {
            is_typedef = true;
        } else if token.type == .keyword && (token.keyword == .kw_inline || token.keyword == .kw__Noreturn ||
                                            token.keyword == .kw_restrict) {
            // Function specifiers and qualifiers can appear before the type.
        } else if token.type == .type && (!saw_type || c_is_builtin_type(token)) {
            saw_type = true;
        } else if token.type == .identifier && !saw_type {
            // A typedef from a header is lexed as an ordinary identifier.
            saw_type = true;
        } else {
            break;
        }
        i += 1;
    }
    if !saw_type return start;

    if c_punctuation(tokens[i].token, .semicolon) {
        if forward_tag.len then c_add_symbol(index, forward_tag, false, tag = true);
        return i + 1;
    }

    // A bare identifier followed by parentheses may be a file-scope macro call.
    if i == start + 1 && tokens[start].type == .identifier &&
       c_punctuation(tokens[i].token, .l_paren) &&
       !(tokens[i + 1].type == .operation && tokens[i + 1].operation == .asterisk) return start;

    while tokens[i].type != .eof {
        next, name, kind := c_parse_declarator(tokens, i);
        if !name.len return start;
        i = next;

        if kind == .function && !is_typedef && c_punctuation(tokens[i].token, .l_brace) {
            c_add_symbol(index, name, true, file_private = is_static);
            // Keep the definition usable while its body is being typed.
            return ifx tokens[i].after_group >= 0 then tokens[i].after_group else cast(s32) tokens.count - 1;
        }

        initialized := tokens[i].type == .operation && tokens[i].operation == .equal;
        if initialized {
            i += 1;
            while tokens[i].type != .eof && !c_punctuation(tokens[i].token, .semicolon) &&
                  !c_punctuation(tokens[i].token, .comma) {
                i = c_after_token(tokens, i);
            }
        }

        last := c_punctuation(tokens[i].token, .semicolon);
        if !last && !c_punctuation(tokens[i].token, .comma) return start;
        definition := is_typedef || initialized || (kind != .function && !is_extern);
        c_add_symbol(index, name, definition, file_private = is_static);
        i += 1;
        if last return i;
    }
    return start;
}

c_is_builtin_type :: (token: C_Token) -> bool {
    return token.keyword == .kw_char || token.keyword == .kw_double || token.keyword == .kw_float ||
           token.keyword == .kw_int || token.keyword == .kw_long || token.keyword == .kw_short ||
           token.keyword == .kw_void || token.keyword == .kw_bool || token.keyword == .kw__Bool ||
           token.keyword == .kw__Complex || token.keyword == .kw__Imaginary ||
           token.keyword == .kw__Decimal32 || token.keyword == .kw__Decimal64 || token.keyword == .kw__Decimal128;
}

C_Declarator_Kind :: enum { plain; pointer; array; function; }

c_parse_declarator :: (tokens: [] C_Index_Token, start: s32, depth := 0)
                    -> next: s32, name: C_Token, kind: C_Declarator_Kind {
    i := start;
    pointer := false;
    while tokens[i].type == .operation && tokens[i].operation == .asterisk {
        pointer = true;
        i += 1;
        while tokens[i].type == .modifier ||
              (tokens[i].type == .keyword && tokens[i].keyword == .kw_restrict) i += 1;
    }

    name: C_Token;
    kind := C_Declarator_Kind.plain;
    if c_is_name(tokens[i].token) {
        name = tokens[i].token;
        i += 1;
    } else if depth < 32 && c_punctuation(tokens[i].token, .l_paren) && tokens[i].after_group >= 0 {
        end := tokens[i].after_group;
        i, name, kind = c_parse_declarator(tokens, i + 1, depth + 1);
        if !name.len || i != end - 1 return start, .{}, .plain;
        i = end;
    } else {
        return start, .{}, .plain;
    }

    while tokens[i].after_group >= 0 {
        if c_punctuation(tokens[i].token, .l_paren) {
            if kind == .plain then kind = .function;
        } else if c_punctuation(tokens[i].token, .l_bracket) {
            if kind == .plain then kind = .array;
        } else {
            break;
        }
        i = tokens[i].after_group;
    }
    if pointer && kind == .plain then kind = .pointer;
    return i, name, kind;
}

c_scan_enum_constants :: (tokens: [] C_Index_Token, start: s32, end: s32, index: *C_Definition_Index) {
    i := start;
    while i < end {
        if c_is_name(tokens[i].token) then c_add_symbol(index, tokens[i].token, true);
        while i < end && !c_punctuation(tokens[i].token, .comma) {
            i = c_after_token(tokens, i);
        }
        i += 1;
    }
}
