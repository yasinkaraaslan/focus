// Highlights formatted `man` output (not the roff source). The formatting tells us what's a literal and what's an
// argument, and code samples are highlighted as C. Without the formatting we can still recognize flags and links.
tokenize_man_page :: (using buffer: *Buffer_Data, start_offset := -1, count := -1) -> [] Buffer_Region {
    source := to_string(bytes);
    start  := 0;
    end    := source.count;
    if start_offset >= 0 {
        start = clamp(start_offset, 0, source.count);
        end   = clamp(start + count, start, source.count);
    }

    memset(tokens.data + start, xx Token_Type.default, end - start);

    styles: [] Man_Style;
    if extra && extra.type == .man_page then styles = (cast(*Man_Page_Extra) extra).styles;
    if styles.count != source.count then styles = .[];

    may_have_c_code := contains(source, "#include");
    in_synopsis     := false;
    after_c_code    := false;  // whether the previous paragraph in this section was C code

    line_start := start;
    while line_start < end {
        line_end := get_line_end(source, line_start, end);

        indent := 0;
        while line_start + indent < line_end && source[line_start + indent] == #char " "  indent += 1;
        text_start := line_start + indent;

        if text_start == line_end {
            line_start = line_end + 1;
            continue;
        }

        is_subheading := indent == 3 && (!styles || (styles[text_start] & .bold));
        if indent == 0 || is_subheading {
            // The first and the last lines of the page contain its name, date etc.
            is_page_edge := line_start == 0 || line_end == source.count;
            type := ifx is_subheading then Token_Type.header2 else ifx is_page_edge then Token_Type.comment else .header1;
            set_token(buffer, line_start, line_end, type);

            if indent == 0 then in_synopsis = slice(source, line_start, line_end - line_start) == "SYNOPSIS";
            after_c_code = false;
            line_start = line_end + 1;
            continue;
        }

        paragraph_end := get_paragraph_end(source, line_start, end);
        // NOTE: This has to be a separate variable. In `x = a && f(x)` the compiler (beta 0.3.002) overwrites x with a
        // before evaluating the argument, so f gets the wrong value.
        code_is_expected := in_synopsis || after_c_code;
        after_c_code = may_have_c_code && is_c_code(slice(source, line_start, paragraph_end - line_start), code_is_expected);
        if after_c_code {
            tokenize_c(buffer, line_start, paragraph_end - line_start);
        } else {
            tokenize_text(buffer, source, styles, line_start, paragraph_end);
        }
        line_start = paragraph_end + 1;
    }

    return .[];
}

#scope_file

get_line_end :: (source: string, line_start: s64, end: s64) -> s64 {
    line_end := line_start;
    while line_end < end && source[line_end] != #char "\n"  line_end += 1;
    return line_end;
}

// Paragraphs end before a blank line or a heading
get_paragraph_end :: (source: string, start: s64, end: s64) -> s64 {
    paragraph_end := get_line_end(source, start, end);
    while paragraph_end + 1 < end {
        next := paragraph_end + 1;
        if source[next] != #char " " break;
        next_end := get_line_end(source, next, end);
        if !trim(slice(source, next, next_end - next)) break;
        paragraph_end = next_end;
    }
    return paragraph_end;
}

// Code isn't marked in any way, so we have to guess. If we expect to see code, then a statement is enough,
// otherwise it has to be something that never occurs in prose.
is_c_code :: (paragraph: string, code_is_expected: bool) -> bool {
    first_line := trim_left(paragraph);
    if starts_with(first_line, "#include <") || starts_with(first_line, "#include \"") || starts_with(first_line, "#define ") return true;
    if code_is_expected && starts_with(first_line, "/*") return true;

    remaining := paragraph;
    while remaining {
        line := remaining;
        line.count = get_line_end(remaining, 0, remaining.count);
        advance(*remaining, min(line.count + 1, remaining.count));

        line = trim(line);
        if line == "{" || ends_with(line, " {") return true;
        if code_is_expected && (line == "}" || ends_with(line, ";")) return true;
    }
    return false;
}

tokenize_text :: (buffer: *Buffer_Data, source: string, styles: [] Man_Style, start: s64, end: s64) {
    i := start;
    while i < end {
        char  := source[i];
        style := ifx styles then styles[i];

        // Links to other pages, which could be formatted in different ways
        if ascii_is_alnum(char) {
            _, name_end := man_name_range(source, i, allow_punctuation = true);
            if name_end < end && source[name_end] == #char "(" {
                section := man_section_at(source, name_end);
                if section {
                    link_end := name_end + section.count + 2;
                    set_token(buffer, i, link_end, .function);
                    i = link_end;
                    continue;
                }
            }
        }

        if style & .underline {
            run_end := i + 1;
            while run_end < end && (styles[run_end] & .underline) && !ascii_is_space(source[run_end])  run_end += 1;
            set_token(buffer, i, run_end, .type);
            i = run_end;
        } else if char == #char "-" && ((style & .bold) || can_start_flag(source, i, start)) {
            flag_end := i;
            while flag_end < end && source[flag_end] == #char "-"  flag_end += 1;
            while flag_end < end && has_style(styles, flag_end, style) && (ascii_is_alnum(source[flag_end]) || source[flag_end] == #char "-")  flag_end += 1;
            if flag_end > i + 1 || (style & .bold) then set_token(buffer, i, flag_end, .value);
            i = flag_end;
        } else if (style & .bold) && !is_separator(char) {
            word_end := i;
            while word_end < end && has_style(styles, word_end, style) && !is_separator(source[word_end])  word_end += 1;
            word := slice(source, i, word_end - i);
            set_token(buffer, i, word_end, ifx is_constant_name(word) then Token_Type.macro else .function);
            i = word_end;
        } else if ascii_is_alnum(char) {
            // Skip the whole word so that we don't look for flags or links in the middle of it
            while i < end && has_style(styles, i, style) && (ascii_is_alnum(source[i]) || source[i] == #char "-")  i += 1;
        } else {
            i += 1;
        }
    }
}

has_style :: inline (styles: [] Man_Style, offset: s64, style: Man_Style) -> bool {
    return !styles || styles[offset] == style;
}

// Separates literals from each other, e.g. in "-a, --all" or "--color=auto|never"
is_separator :: (char: u8) -> bool {
    if ascii_is_space(char) return true;
    if char == {
        case #char ","; #through;
        case #char ";"; #through;
        case #char ":"; #through;
        case #char "="; #through;
        case #char "|"; #through;
        case #char "("; #through;
        case #char ")"; #through;
        case #char "["; #through;
        case #char "]"; return true;
    }
    return false;
}

// e.g. O_RDONLY, EINVAL, SIGKILL
is_constant_name :: (word: string) -> bool {
    if word.count < 2 || !is_upper(word[0]) && word[0] != #char "_" return false;
    for word  if !is_upper(it) && !ascii_is_digit(it) && it != #char "_" return false;
    return true;
}

can_start_flag :: (source: string, offset: s64, text_start: s64) -> bool {
    if offset == text_start return true;
    if source[offset-1] == {
        case #char " "; #through;
        case #char "["; #through;
        case #char "("; #through;
        case #char "{"; #through;
        case #char "|"; #through;
        case #char ","; return true;
    }
    return false;
}

set_token :: (buffer: *Buffer_Data, start: s64, end: s64, type: Token_Type) {
    memset(buffer.tokens.data + start, xx type, end - start);
}
