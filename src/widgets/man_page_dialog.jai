man_page_dialog_handle_event :: (event: Input.Event) -> handled: bool {
    using man_page_dialog;

    if event.type == .KEYBOARD && event.key_pressed {
        action := map_event_to_action(event, Action_Search_Dialog);
        if action == {
            case .escape;                   #through;
            case .close_dialog;             activate_editors(); return true;
            case .open_entry;               #through;
            case .open_entry_in_side_pane;
                text := copy_temporary_string(to_string(input.text));
                activate_editors();
                if trim(text) then man_open_page_from_text(text);
                return true;
        }
        return text_input_handle_event(*input, event);

    } else if event.type == .TEXT_INPUT {
        text_input_type_char(*input, event.utf32);
        return true;
    }
    return false;
}

show_man_page_dialog :: () {
    active_global_widget = .man_page_dialog;

    using man_page_dialog;

    // Select text when opening
    input.cursor.sel = 0;
    input.cursor.pos = xx input.text.count;
}

man_page_dialog: struct {
    input: Text_Input;
}
