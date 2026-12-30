// Man pages: `man` runs on a background thread and its output is shown in a readonly buffer.

Man_Request :: struct {
    name:    string;
    section: string;  // empty if not specified
}

// `count` is the Vim count: 3K looks in section 3.
man_open_page_under_cursor :: (buffer: Buffer, offset: s32, count: s32 = 0) {
    request, found := man_request_at(buffer, offset);
    if !found {
        add_user_warning("There is no man page name under the cursor.", dismiss_in_seconds = 3);
        return;
    }
    if count > 0 then request.section = tprint("%", count);
    man_open_page(request, buffer.lang);
}

man_open_page_from_text :: (text: string, count: s32 = 0, lang: Buffer.Lang = .Plain_Text) {
    request, valid := parse_man_request(text);
    if !valid {
        add_user_warning("This is not a valid man page name.", dismiss_in_seconds = 3);
        return;
    }
    if count > 0 then request.section = tprint("%", count);
    man_open_page(request, lang);
}

// Called every frame from the main thread
update_man_pages :: () {
    if !man_lookups_in_progress return;
    if active_global_widget != .editors && active_global_widget != .build_panel return;  // don't pull focus from an open dialog

    get_completed_work(*man_thread_group);  // only frees the queue entries. Results come through man_finished_lookups

    lock(*man_mutex);
    finished := array_copy(man_finished_lookups,, temp);
    array_reset_keeping_memory(*man_finished_lookups);
    unlock(*man_mutex);

    for lookup : finished {
        man_lookups_in_progress -= 1;
        defer free_man_lookup(lookup);
        if lookup.id != man_last_lookup_id continue;  // the user has asked for another page since

        if #complete lookup.result == {
            case .found;
                show_man_page(lookup.title, lookup.text, lookup.styles);
            case .not_found;
                if lookup.section {
                    add_user_warning("No man page for '%' in section %.", lookup.name, lookup.section, dismiss_in_seconds = 3);
                } else {
                    add_user_warning("No man page for '%'.", lookup.name, dismiss_in_seconds = 3);
                }
            case .man_is_missing;
                add_user_error("Couldn't run 'man'. Is it installed?", dismiss_in_seconds = 5);
            case .failed;
                add_user_error("Couldn't format the man page for '%'.", lookup.name, dismiss_in_seconds = 5);
        }
    }
}

// Accepts "printf", "printf(3)", "3 printf" and "git commit" (which opens git-commit).
parse_man_request :: (text: string) -> request: Man_Request /* temp */, valid: bool {
    words: [..] string;
    words.allocator = temp;
    for split(text, " ",, temp) {
        word := trim(it, "\t\r\n ");
        if word then array_add(*words, word);
    }
    if !words return .{}, false;

    request: Man_Request;
    if words.count > 1 && is_man_section(words[0]) {
        request.section = words[0];
        array_ordered_remove_by_index(*words, 0);
    }
    request.name = join(..words, "-",, temp);

    paren := find_index_from_left(request.name, #char "(");
    if paren > 0 {
        section := man_section_at(request.name, paren);
        if section && paren + section.count + 2 == request.name.count {
            request.section = section;
            request.name.count = paren;
        }
    }

    // `man` treats names with slashes as local files, and we don't want any options here
    if request.name[0] == #char "-" return .{}, false;
    for request.name {
        if it <= #char " " || it == 127 || it == #char "/" return .{}, false;
    }
    return request, true;
}

// Finds the page name under the cursor or, like in Vim, the first one after it on the same line.
man_request_at :: (buffer: Buffer, offset: s32) -> request: Man_Request /* temp */, found: bool {
    source := to_string(buffer.bytes);
    if !source return .{}, false;

    pos := clamp(cast(s64) offset, 0, source.count - 1);

    // In code, `foo-bar` is a subtraction and `exit(1)` is a call, but in text they are page names.
    is_text := false;
    if buffer.lang == {
        case .Man_Page;   #through;
        case .Plain_Text; #through;
        case .Markdown;   is_text = true;
        case;
            if buffer.tokens.count == buffer.bytes.count {
                token := cast(Token_Type) buffer.tokens[pos];
                is_text = token == .comment || token == .multiline_comment;
            }
    }
    allow_punctuation := is_text || buffer.lang == .Shell || buffer.lang == .Makefile;

    if is_text {
        // The cursor could be on the section, i.e. on the "(3)" part of "printf(3)"
        paren := pos;
        if source[paren] == #char ")" && paren > 0 then paren -= 1;
        while paren > 0 && ascii_is_alnum(source[paren])  paren -= 1;
        if paren > 0 && source[paren] == #char "(" && ascii_is_alnum(source[paren-1]) && man_section_at(source, paren) then pos = paren - 1;
    }

    while pos < source.count && source[pos] != #char "\n" && !ascii_is_alnum(source[pos])  pos += 1;
    if pos >= source.count || source[pos] == #char "\n" return .{}, false;

    start, end := man_name_range(source, pos, allow_punctuation);
    name := slice(source, start, end - start);

    if buffer.lang == .Man_Page {
        // Hyphenation is off, so a hyphen at the end of a line means that a name like git-commit-tree was split there
        line_start := start;
        while line_start > 0 && source[line_start-1] == #char " "  line_start -= 1;
        if line_start > 1 && source[line_start-1] == #char "\n" && source[line_start-2] == #char "-" {
            previous_start, previous_end := man_name_range(source, line_start - 2, true);
            if previous_end == line_start - 1 && previous_end - previous_start > 1 {
                name = tprint("%1%2", slice(source, previous_start, previous_end - previous_start), name);
            }
        }
        if source[end-1] == #char "-" && end < source.count && source[end] == #char "\n" {
            next := end + 1;
            while next < source.count && source[next] == #char " "  next += 1;
            if next < source.count && ascii_is_alnum(source[next]) {
                _, next_end := man_name_range(source, next, true);
                name = tprint("%1%2", name, slice(source, next, next_end - next));
                end = next_end;
            }
        }
    }

    name = trim_left(name, "-.:+@");  // e.g. command line flags
    name = trim_right(name, "-.:@");  // e.g. the end of a sentence
    if !name return .{}, false;

    request := Man_Request.{ name = copy_string(name,, temp) };
    if is_text && end < source.count && source[end] == #char "(" then request.section = copy_string(man_section_at(source, end),, temp);
    return request, true;
}

// The range of the page name which the offset belongs to
man_name_range :: (source: string, offset: s64, allow_punctuation: bool) -> start: s64, end: s64 {
    is_name_char :: (source: string, i: s64, allow_punctuation: bool) -> bool {
        char := source[i];
        if ascii_is_alnum(char) return true;
        if !allow_punctuation   return false;
        if char == {
            case #char "-"; #through;
            case #char "."; #through;
            case #char "+"; #through;
            case #char "@"; return true;
            case #char ":"; return (i > 0 && source[i-1] == #char ":") || (i + 1 < source.count && source[i+1] == #char ":");  // Perl modules
        }
        return false;
    }

    start, end := offset, offset;
    while start > 0          && is_name_char(source, start - 1, allow_punctuation)  start -= 1;
    while end < source.count && is_name_char(source, end,       allow_punctuation)  end   += 1;
    return start, end;
}

// Returns "3p" for "(3p)", or an empty string if there's no valid section in these parentheses
man_section_at :: (source: string, paren_offset: s64) -> string {
    MAX_SECTION_LENGTH :: 10;

    start := paren_offset + 1;
    end   := start;
    while end < source.count && end - start < MAX_SECTION_LENGTH && ascii_is_alnum(source[end])  end += 1;
    if end >= source.count || source[end] != #char ")" return "";

    section := slice(source, start, end - start);
    return ifx is_man_section(section) then section else "";
}

// Turns terminal formatting into styles, one per byte of the text. Depending on the implementation of `man`
// the formatting is either escape sequences or characters printed on top of each other.
// We also want to be able to search for (and follow) names with hyphens, so they have to be ASCII.
parse_man_output :: (output: string) -> text: string, styles: [] Man_Style {
    bytes:  [..] u8;
    styles: [..] Man_Style;
    array_reserve(*bytes,  output.count);
    array_reserve(*styles, output.count);
    defer { array_free(bytes); array_free(styles); }

    current:      Man_Style;  // set by escape sequences
    overprinting: Man_Style;  // only applies to the next character

    i := 0;
    while i < output.count {
        char := output[i];

        if char == 8 {
            // Bold is "x\bx" and underline is "_\bx": drop the character before the backspace
            i += 1;
            if !bytes.count continue;
            start := bytes.count - 1;
            while start > 0 && (bytes[start] & 0xC0) == 0x80  start -= 1;

            overprinting = styles[start];
            overprinting |= ifx bytes[start] == #char "_" && i < output.count && output[i] != #char "_" then .underline else .bold;
            bytes.count  = start;
            styles.count = start;
            continue;
        }

        if char == 27 {
            i = parse_escape_sequence(output, i, *current);
            continue;
        }

        if char < #char " " && char != #char "\n" && char != #char "\t" { i += 1; continue; }

        char_len := 1;
        while i + char_len < output.count && (output[i + char_len] & 0xC0) == 0x80  char_len += 1;
        utf8_char := slice(output, i, char_len);
        i += char_len;

        if utf8_char == "\u2010" || utf8_char == "\u2212" then utf8_char = "-";  // hyphen and minus

        for utf8_char {
            array_add(*bytes, it);
            array_add(*styles, current | overprinting);
        }
        overprinting = 0;
    }

    // Trim blank lines around the page
    start, end := 0, bytes.count;
    while start < end && bytes[start] == #char "\n"          start += 1;
    while end > start && ascii_is_space(bytes[end-1])        end   -= 1;

    text := copy_string(slice(cast(string) bytes, start, end - start));
    return text, array_copy(array_view(styles, start, end - start));
}

// "/usr/share/man/man3/SSL_read.3ossl.gz" -> "SSL_read(3ossl)"
get_man_page_title :: (path: string) -> string /* temp */ {
    name := path;
    slash := find_index_from_right(name, #char "/");
    if slash >= 0 then advance(*name, slash + 1);

    for string.[".gz", ".xz", ".bz2", ".zst", ".lzma", ".lz", ".Z", ".br"] {
        if ends_with(name, it) { name.count -= it.count; break; }
    }

    dot := find_index_from_right(name, #char ".");
    if dot <= 0 return copy_string(name,, temp);
    return tprint("%1(%2)", slice(name, 0, dot), slice(name, dot + 1, name.count - dot - 1));
}

Man_Style :: enum_flags u8 {
    bold;       // literal text: functions, constants, commands and flags
    underline;  // arguments, file names and emphasis
}

#scope_file

// Returns the offset after the sequence
parse_escape_sequence :: (s: string, offset: s64, style: *Man_Style) -> s64 {
    i := offset + 1;
    if i >= s.count return i;

    if s[i] == #char "]" {
        // Hyperlinks: \e]8;;URL\e\ (or a bell character at the end)
        while i < s.count {
            if s[i] == 7 return i + 1;
            if s[i] == 27 && i + 1 < s.count && s[i+1] == #char "\\" return i + 2;
            i += 1;
        }
        return i;
    }

    if s[i] != #char "[" return i;
    i += 1;

    params_start := i;
    while i < s.count && (s[i] < 0x40 || s[i] > 0x7E)  i += 1;
    if i >= s.count return i;
    if s[i] != #char "m" return i + 1;

    for split(slice(s, params_start, i - params_start), ";",, temp) {
        if it == {
            case "";   #through;
            case "0";  style.* = 0;
            case "1";  style.* |= .bold;
            case "22"; style.* &= ~.bold;
            case "3";  #through;  // italic
            case "4";  style.* |= .underline;
            case "23"; #through;
            case "24"; style.* &= ~.underline;
            case "38"; #through;
            case "48"; break;     // the rest are the components of a color
        }
    }
    return i + 1;
}

Man_Lookup :: struct {
    using request: Man_Request;  // strings are owned
    id: s64;
    width: s32;
    preferred_sections: [] string;  // constant, tried in order before all the others

    result: enum { failed; found; not_found; man_is_missing; };
    title:  string;
    text:   string;
    styles: [] Man_Style;
}

man_open_page :: (request: Man_Request, lang: Buffer.Lang) {
    lookup := New(Man_Lookup);
    lookup.name    = copy_string(request.name);
    lookup.section = copy_string(request.section);
    lookup.width   = get_man_page_width();

    if lang == {
        case .C;   #through;
        case .Cpp;   lookup.preferred_sections = C_SECTIONS;
        case .Shell; lookup.preferred_sections = SHELL_SECTIONS;
    }

    man_last_lookup_id += 1;
    lookup.id = man_last_lookup_id;

    if !man_thread_group.initted {
        init(*man_mutex);
        init(*man_thread_group, num_threads = 1, group_proc = man_threadproc, group_name = "Man Pages");
        man_thread_group.logging = false;
        for * man_thread_group.worker_info { it.thread.starting_context.logger_data = context.logger_data; }
        start(*man_thread_group);
    }

    man_lookups_in_progress += 1;
    add_work(*man_thread_group, lookup);
}

man_threadproc :: (group: *Thread_Group, thread: *Thread, work: *void) -> Thread_Continue_Status {
    lookup := cast(*Man_Lookup) work;

    find_and_format_man_page(lookup);

    lock(*man_mutex);
    array_add(*man_finished_lookups, lookup);
    unlock(*man_mutex);
    platform_wake_up_main_thread();

    reset_temporary_storage();

    return .CONTINUE;
}

find_and_format_man_page :: (using lookup: *Man_Lookup) {
    // The page could be found without a section as well, so the last one to try is empty
    sections: [..] string;
    sections.allocator = temp;
    if section {
        array_add(*sections, section);
    } else {
        array_add(*sections, ..preferred_sections);
        array_add(*sections, "");
    }

    for section_to_try : sections {
        exit_code, path := run_man(width, "-w", section_to_try, name);
        defer free(path);
        if exit_code == {
            case 0;
            case EXIT_CODE_FAILED_TO_RUN; result = .failed;         return;
            case 127;                     result = .man_is_missing; return;  // reported by `env`
            case;                         result = .not_found;      continue;
        }

        first_line := path;
        newline := find_index_from_left(path, #char "\n");
        if newline >= 0 then first_line.count = newline;
        title = copy_string(get_man_page_title(trim(first_line)));

        format_exit_code, output := run_man(width, section_to_try, name);
        defer free(output);
        text, styles = parse_man_output(output);
        result = ifx format_exit_code == 0 && text then .found else .failed;
        return;
    }
}

run_man :: (width: s32, man_args: .. string) -> exit_code: s32, output: string {
    args: [..] string;
    args.allocator = temp;
    // Make sure that the user's environment doesn't affect the output. Hyphenation and justification are turned off.
    array_add(*args, "env", "-u", "MANOPT", "MAN_KEEP_FORMATTING=1", "MANROFFOPT=-rHY=0 -dAD=l", tprint("MANWIDTH=%", width), "man");
    for man_args  if it then array_add(*args, it);

    TIMEOUT_MS :: 15_000;
    process_result, output, errors, timed_out := run_command(..args, capture_and_return_output = true, timeout_ms = TIMEOUT_MS);
    free(errors);
    if process_result.type != .EXITED || timed_out return EXIT_CODE_FAILED_TO_RUN, output;
    return process_result.exit_code, output;
}

show_man_page :: (title: string, text: string, styles: [] Man_Style) {
    buffer: *Buffer;
    for * open_buffers {
        if it.internal && it.lang == .Man_Page && it.file.name == title { buffer = it; break; }
    }

    if !buffer {
        buffer = get_buffer(create_an_empty_buffer());
        buffer.readonly = true;
        buffer.internal = true;
        lock(*buffer.metadata_lock);
        buffer.lang = .Man_Page;
        buffer.file.name = copy_string(title);
        buffer.settings_revision += 1;
        unlock(*buffer.metadata_lock);
    }

    // The text of an existing page could change if the pane width is different now
    if to_string(buffer.bytes) != text {
        replace_range_raw(buffer, 0, xx buffer.bytes.count, text,, current_editor_id = -1, current_buffer_id = buffer.id);
        buffer.hash = calculate_hash(to_view(buffer.bytes));
        rescan_for_lines(buffer);

        free_buffer_extra(buffer.extra);
        extra := New(Man_Page_Extra);
        extra.styles = array_copy(styles);
        buffer.extra = extra;
        buffer.needs_tokenizing = true;
    }

    editors_open_buffer(buffer.id, get_man_page_placement());
    redraw_requested = true;
}

// Follow links between pages in the same pane, but don't cover the code we came from
get_man_page_placement :: () -> Editor_Placement {
    editor, buffer := get_active_editor_and_buffer();
    return ifx buffer && buffer.lang == .Man_Page then .in_place else .on_the_side;
}

get_man_page_width :: () -> s32 {
    MIN_WIDTH :: 40;
    MAX_WIDTH :: 100;  // longer lines are hard to read
    LINE_NUMBERS_WIDTH :: 7;

    width_in_chars := cast(s32) (editors_get_future_pane_rect(get_man_page_placement()).w / get_char_x_advance()) - 3;  // leave some space for the margins
    if should_show_line_numbers(*context.config.settings) then width_in_chars -= LINE_NUMBERS_WIDTH;
    return clamp(width_in_chars, MIN_WIDTH, MAX_WIDTH);
}

is_man_section :: (s: string) -> bool {
    if !s || !ascii_is_digit(s[0]) return false;
    for s  if !ascii_is_alnum(it) return false;
    return true;
}

free_man_lookup :: (lookup: *Man_Lookup) {
    free(lookup.name);
    free(lookup.section);
    free(lookup.title);
    free(lookup.text);
    array_free(lookup.styles);
    free(lookup);
}

C_SECTIONS     :: string.["2", "3"];
SHELL_SECTIONS :: string.["1", "8"];

EXIT_CODE_FAILED_TO_RUN :: -1;

man_thread_group: Thread_Group;
man_mutex: Mutex;
man_finished_lookups: [..] *Man_Lookup;  // protected by the mutex

// Only used by the main thread
man_lookups_in_progress := 0;
man_last_lookup_id      := 0;
