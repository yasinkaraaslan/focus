go_to_definition :: (editor: *Editor, buffer: *Buffer, placement: Editor_Placement = .in_place) {
    if buffer.lang != .Jai && buffer.lang != .C {
        add_user_warning("Go to definition is available for Jai and C files.", dismiss_in_seconds = 3);
        return;
    }
    if !workspace_scan_complete {
        add_user_warning("The workspace is still scanning. Try go to definition again shortly.", dismiss_in_seconds = 3);
        return;
    }

    position := get_main_cursor(editor).pos;
    include_right_edge := !context.config.settings.vim_mode || editor.vim.mode == .Insert;
    source := to_string(buffer.bytes);
    name: string;
    candidates: [] Definition_Location;

    if buffer.lang == .C {
        span, tag, member := c_identifier_at(source, position, include_right_edge);
        if span.start == span.end {
            add_user_warning("Place the cursor on a C identifier.", dismiss_in_seconds = 3);
            return;
        }
        if member {
            add_user_warning("Go to definition for C struct and union members is unavailable.", dismiss_in_seconds = 3);
            return;
        }
        name = get_range_as_string(buffer, span);
        candidates = find_c_definitions(editor.buffer_id, name, tag, span.start);
    } else {
        span, qualified := jai_identifier_at(source, position, include_right_edge);
        if span.start == span.end {
            add_user_warning("Place the cursor on a Jai identifier.", dismiss_in_seconds = 3);
            return;
        }
        if qualified {
            add_user_warning("Go to definition for qualified Jai names is unavailable.", dismiss_in_seconds = 3);
            return;
        }
        name = get_range_as_string(buffer, span);
        candidates = find_jai_definitions(editor.buffer_id, name, span.start);
    }
    if !candidates {
        add_user_warning("No definition found for '%'.", name, dismiss_in_seconds = 3);
        return;
    }

    if candidates.count == 1 {
        jump_to_definition(candidates[0], placement);
    } else {
        array_reset_keeping_memory(*definition_dialog.candidates);
        array_add(*definition_dialog.candidates, ..candidates);
        definition_dialog.default_placement = placement;
        show_dialog(*definition_dialog);
    }
}

Definition_Location :: struct {
    buffer_id: Buffer_Id;
    offset: s32;
    revision: u64;
    lang: Buffer.Lang;
}

find_jai_definitions :: (origin_id: Buffer_Id, name: string, position: s32) -> [] Definition_Location /* temp */ {
    candidates: [..] Definition_Location;
    candidates.allocator = temp;

    origin := get_buffer(origin_id);
    ensure_buffer_loaded(origin);
    refresh_jai_definition_index(origin);

    // The nearest visible lexical scope wins. Keep all declarations in that
    // scope so overloads can be chosen explicitly.
    nearest_depth: s32 = 0;
    for declaration : origin.jai_definitions.symbols {
        if !declaration.scope continue;
        scope := origin.jai_definitions.scopes[declaration.scope];
        if scope.depth < nearest_depth || position < scope.start || position > scope.end continue;
        if declaration.name.start > position continue;
        if !jai_names_equal(get_range_as_string(origin, declaration.name), name) continue;

        if scope.depth > nearest_depth {
            candidates.count = 0;
            nearest_depth = scope.depth;
        }
        array_add(*candidates, .{origin_id, declaration.name.start, origin.content_revision, .Jai});
    }
    if candidates return candidates;

    add_jai_file_definitions(*candidates, origin_id, name, only_private = true);
    if candidates return candidates;

    add_jai_file_definitions(*candidates, origin_id, name);
    for * buffer : open_buffers {
        id := buffer.id;
        if id == origin_id || buffer.lang != .Jai || !buffer.has_file || buffer.internal || buffer.binary continue;
        if buffer.deleted && !buffer.modified continue;
        ensure_buffer_loaded(buffer);
        refresh_jai_definition_index(buffer);
        add_jai_file_definitions(*candidates, id, name);
    }
    filter_jai_workspace_definitions(*candidates, origin_id);
    return candidates;
}

Definition_Dialog :: struct {
    using #as generic_dialog: Generic_Choice_Dialog(Definition_Entry);
    generic_dialog.global_widget_id = .definition_dialog;
    generic_dialog.refresh_entries = refresh_definition_entries;
    generic_dialog.open_entry = open_selected_definition;
    candidates: [..] Definition_Location;
    default_placement: Editor_Placement;  // where plain Enter opens the definition
}

Definition_Entry :: struct {
    name: string;
    location: Definition_Location;
}

definition_dialog: Definition_Dialog;

deinit_definition_dialog :: () {
    using definition_dialog;
    candidates.count = 0;
    reset(*memory_pool);
    array_reset(*filtered);
}


#scope_file

add_jai_file_definitions :: (candidates: *[..] Definition_Location, id: Buffer_Id, name: string, only_private := false) {
    buffer := get_buffer(id);

    for declaration : buffer.jai_definitions.symbols {
        if declaration.scope || declaration.file_private != only_private continue;
        if !jai_names_equal(get_range_as_string(buffer, declaration.name), name) continue;
        array_add(candidates, Definition_Location.{id, declaration.name.start, buffer.content_revision, .Jai});
    }
}

definition_location_is_current :: (location: Definition_Location) -> bool {
    found, buffer := find_buffer(location.buffer_id);
    if !found return false;

    return buffer.lang == location.lang && buffer.content_revision == location.revision &&
           (!buffer.deleted || buffer.modified);
}

refresh_definition_entries :: (filter: Fuzzy_Filter) {
    using definition_dialog;
    for location, i : candidates {
        if !definition_location_is_current(location) continue;

        buffer := get_buffer(location.buffer_id);
        if buffer.dirty then rescan_for_lines(buffer);

        line := offset_to_real_line(buffer, location.offset);
        signature := trim(get_real_line_as_string(buffer, line));
        path := "Untitled";
        if buffer.has_file {
            _, _, _, basename := path_decomp(buffer.file.full_path);
            path = ifx buffer.file.path then tprint("%/%", buffer.file.path, basename) else basename;
        }
        name := tprint("%:%  •  %", path, line + 1, signature);

        score, _, highlights := fuzzy_match(name, filter, want_highlights = true);
        if score <= 0 && filter.full_string continue;

        entry := array_add(*filtered);
        entry.name = copy_string(name);
        entry.location = location;
        entry.highlights = highlights;
        entry.sort_key = cast(u64) (candidates.count - i);
    }
}

open_selected_definition :: (placement: Editor_Placement) {
    using definition_dialog;
    if selected < 0 || selected >= filtered.count return;

    location := filtered[selected].location;
    hide_dialog(definition_dialog);
    jump_to_definition(location, ifx placement == .in_place then default_placement else placement);
}

jump_to_definition :: (location: Definition_Location, placement: Editor_Placement) {
    if !definition_location_is_current(location) {
        add_user_warning("The definition changed. Run go to definition again.", dismiss_in_seconds = 3);
        return;
    }

    origin_id := get_active_editor_id();
    if origin_id < 0 return;
    origin, origin_buffer := get_editor_and_buffer(origin_id);
    if origin_buffer.dirty then rescan_for_lines(origin_buffer);

    origin_cursor := get_main_cursor(origin);
    if placement == .in_place && location.buffer_id == origin.buffer_id && location.offset == origin_cursor.pos return;

    if context.config.settings.vim_mode && origin.vim.mode == .Insert then new_edit_group(origin_buffer, origin);

    if location.buffer_id != origin.buffer_id || placement != .in_place {
        editors_open_buffer(location.buffer_id, placement);
        target_id := get_active_editor_id();
        if target_id < 0 || get_editor(target_id).buffer_id != location.buffer_id return;
        if target_id == origin_id && placement != .in_place return;
    }

    history_record_jump(origin_id, origin_cursor);

    editor, buffer := get_active_editor_and_buffer();
    if buffer.dirty then rescan_for_lines(buffer);

    cursor := leave_only_main_cursor(editor);
    cursor.pos = location.offset;
    cursor.sel = location.offset;
    cursor.col_wanted = -1;

    vim_reset_to_normal(editor, buffer, preserve_cursor = true);

    history_sync_last_seen_cursor(editor.id, cursor.*);
    editor.cursor_moved = true;
    editor.refresh_selection = true;
    editor.scroll_to_cursor = .yes;
    cursors_start_blinking();
    redraw_requested = true;
}
