init_file_watcher :: () {
    if watchers.initialized return;

    watchers.project_watcher = File_Watcher.{};
    #if OS == .LINUX {
        // On Linux, File_Watcher's recursive mode walks every subdirectory unfiltered
        // (ignoring Focus ignore/include/.gitignore rules) and calls stat() on every file.
        // Instead, we manage filtered recursive watches ourselves using should_descend_into_dir().
        project_watch_recursively :: false;
        watchers.watched_project_dirs = .{};
        watchers.watched_project_dirs.allocator = focus_allocator;
        watchers.project_watches_ready = false;
    } else {
        project_watch_recursively :: true;
    }
    if !init(*watchers.project_watcher, file_changed_callback, watch_recursively = project_watch_recursively) {
        add_user_error("Could not initialize the workspace file watcher. Files won't be reloaded. This is likely a bug.");
        watchers.initialized = false;
        return;
    }

    watchers.external_watcher = File_Watcher.{};
    if !init(*watchers.external_watcher, file_changed_callback, watch_recursively = false) {
        add_user_error("Could not initialize the workspace file watcher. Files won't be reloaded. This is likely a bug.");
        watchers.initialized = false;
        deinit(watchers.project_watcher);
        return;
    }

    watchers.thread_group = Thread_Group.{};
    init(*watchers.thread_group, num_threads = 1, group_proc = file_watcher_threadproc);
    start(*watchers.thread_group);

    watchers.initialized = true;
}

deinit_file_watcher :: () {
    if !watchers.initialized return;

    shutdown(*watchers.thread_group);

    while watchers.outstanding_tasks.count {
        task := watchers.outstanding_tasks[watchers.outstanding_tasks.count - 1];
        free_file_watcher_task(task);
    }

    deinit(watchers.project_watcher);
    deinit(watchers.external_watcher);

    #if OS == .LINUX {
        for value, key : watchers.watched_project_dirs  free(key,, focus_allocator);
        deinit(*watchers.watched_project_dirs);
        watchers.watched_project_dirs = .{};
        watchers.project_watches_ready = false;
    }

    for watchers.changes  free(it.full_path);
    array_reset_keeping_memory(*watchers.changes);
    for watch_files  free(it);
    array_reset_keeping_memory(*watch_files);
    watchers.initialized = false;
}

start_file_watcher :: (dirs_to_watch: [] string = .[]) {
    if !watchers.initialized {
        log_error("Trying to start the file watcher, but it's not initialized. This is a bug.\n");
        return;
    }

    #if OS == .LINUX {
        if dirs_to_watch {
            for dirs_to_watch {
                added, hit_watch_limit := watch_project_directory(it);
                if !added && hit_watch_limit {
                    log_error("Reached the system inotify watch limit while watching workspace directories.");
                    break;
                }
            }
        } else {
            for unique_project_dirs  watch_project_directory_tree(it);
        }
        watchers.project_watches_ready = true;
    } else {
        for unique_project_dirs {
            added := add_directories(*watchers.project_watcher, it);
            if !added log_error("Couldn't start watching directory '%'", it);
        }
    }

    // Add directories that contain standalone files which we want to watch
    for watch_dirs {
        if is_dir_watched_by_project_watcher(it) {
            remove it;
            continue;
        }
        added := add_directories(*watchers.external_watcher, it);
        if !added log_error("Couldn't start watching directory '%'", it);
    }

    // Start watching config files
    if global_config.loaded  then start_watching_file_if_not_already(global_config.path);
    if project_config.loaded then start_watching_file_if_not_already(project_config.path);
    start_watching_config_themes();

    // Make sure all buffers in the current workspace are watched
    // (this should cover workspace reloads)
    for * buffer : open_buffers {
        if buffer.internal || !buffer.has_file || !buffer.file.full_path continue;
        start_watching_file_if_not_already(buffer.file.full_path);
    }
}

file_watcher_process_changes :: () {
    using watchers;

    // Process async results
    completed_tasks := get_completed_work(*thread_group);
    for completed_tasks {
        task := cast(*File_Watcher_Task) it;

        apply_moves_within_project(task);

        apply_file_watcher_task_results(task);

        free_file_watcher_task(task);
    }

    // Check for new changes
    process_changes(*project_watcher);
    process_changes(*external_watcher);

    if !changes return;

    if file_filter_changes_require_reload(changes) {
        for changes free(it.full_path);
        array_reset_keeping_memory(*changes);
        defer_action_reload_workspace(automatic = true);
        return;
    }

    directory_filters_changed := false;
    for changes if file_filter_directory_change(it) { directory_filters_changed = true; break; }
    if directory_filters_changed forget_ignore_table();

    #if OS == .LINUX {
        update_project_watches_for_changes(changes);
    }

    open_file_dialog_invalidate_directory(changes);
    for changes  color_preview_invalidate_theme(it.full_path);

    process_file_change_batch(changes);

    for changes  free(it.full_path);
    array_reset_keeping_memory(*changes);
}

start_watching_config_themes :: () {
    if !watchers.initialized return;

    push_allocator(focus_allocator);

    if global_config.loaded && global_config.theme_path {
        start_watching_file_if_not_already(global_config.theme_path);
    }
    if project_config.loaded && project_config.theme_path {
        start_watching_file_if_not_already(project_config.theme_path);
    }
}

start_watching_file_if_not_already :: (file_path: string, allow_missing := false) {
    assert(context.allocator.proc == focus_allocator.proc, "Unexpected context allocator for start_watching_file_if_not_already. This is a bug.");
    if file_is_watched(file_path) return;

    log("Start watching file '%'", file_path);

    parent_dir := get_parent_dir_path(file_path);
    if !array_find(watch_dirs, parent_dir) {
        parent_dir = copy_string(parent_dir);
        array_add(*watch_dirs, parent_dir);
        added := add_directories(*watchers.external_watcher, parent_dir);
        if !added {
            log_error("Couldn't start watching the directory '%' containing file '%'", parent_dir, file_path);
            return;
        }
        log("Started watching external directory '%'", parent_dir);
    }
    if allow_missing && !file_exists(file_path) return;  // parent is registered for creation events
    full_path, success := get_absolute_path(file_path,, temp);
    if !success {
        log_error("Couldn't start watching file % because it's not found", file_path);
        return;
    }
    full_path = copy_string(full_path);
    path_overwrite_separators(full_path, #char "/");
    array_add_if_unique(*watch_files, full_path);
}

stop_watching_file :: (file_path: string) {
    full_path, success := get_absolute_path(file_path,, temp);
    if !success then return;
    path_overwrite_separators(full_path, #char "/");

    found, index := array_find(watch_files, full_path);
    if found then array_unordered_remove_by_index(*watch_files, index);
}

file_is_watched :: (file_path: string) -> bool {
    parent_dir := get_parent_dir_path(file_path);
    if is_dir_watched_by_project_watcher(parent_dir) return true;  // project dirs are watched
    for watch_files {
        if platform_path_equals(it, file_path) return true;
    }
    return false;
}

file_filter_changes_require_reload :: (changes: [] File_Change) -> bool {
    for changes  if file_filter_control_change(it) return true;
    return false;
}

file_filter_control_change :: (change: File_Change) -> bool {
    if !is_file_filter_control_path(change.full_path) return false;
    _, __, ___, name := path_decomp(change.full_path);
    if platform_path_equals(name, ".git") &&
       is_directory(change.full_path) &&
       !(change.events & (.ADDED | .REMOVED | .MOVED)) return false;
    return true;
}

file_watcher_ignore_pending_results :: (buffer_id: Buffer_Id) {
    for task : watchers.outstanding_tasks {
        array_add_if_unique(*task.ignored_buffer_ids, buffer_id);
    }
}

#scope_file

file_changed_callback :: (watcher: *File_Watcher(void), change: *File_Change, user_data: *void) {
    events := change.events;

    #if OS == .LINUX {
        if watcher == *watchers.project_watcher && (events & (.ADDED | .MOVED)) && !is_symlink_path(change.full_path) {
            is_dir, ok := is_directory(change.full_path);
            if ok && is_dir then events |= .SCAN_CHILDREN;
        }
    }

    array_add(*watchers.changes, File_Change.{
        full_path = copy_string(change.full_path),
        events = events,
        time_of_last_change = change.time_of_last_change,
    });
}

normalize_watched_dir_path :: (dir_path: string) -> string {
    normalized := trim_right(dir_path, "/");
    if !normalized && dir_path then normalized = "/";
    return normalized;
}

should_watch_project_dir :: (dir_path: string) -> bool {
    normalized := normalize_watched_dir_path(dir_path);
    for unique_project_dirs {
        if platform_path_equals(normalized, it) return true;
        if path_is_within_other_path(normalized, it) {
            cur := normalized;
            while !platform_path_equals(cur, it) {
                if !should_descend_into_dir(cur) return false;
                parent := get_parent_dir_path(cur);
                if !parent || parent == cur break;
                cur = parent;
            }
            return true;
        }
    }
    return false;
}

is_dir_watched_by_project_watcher :: (dir_path: string) -> bool {
    #if OS == .LINUX {
        normalized := normalize_watched_dir_path(dir_path);
        if table_contains(*watchers.watched_project_dirs, normalized) return true;
        // Before start_file_watcher() populates watched_project_dirs (e.g. during
        // watch_ancestor_gitignore_files() or while scanning), predict whether the
        // directory will be watched by project_watcher.
        if !watchers.project_watches_ready return should_watch_project_dir(normalized);
        return false;
    } else {
        return path_is_within_project(dir_path);
    }
}

#if OS == .LINUX {
    watch_project_directory :: (dir_path: string) -> added: bool, hit_watch_limit: bool {
        P :: #import "POSIX";

        normalized := normalize_watched_dir_path(dir_path);
        added := add_directories(*watchers.project_watcher, normalized);
        if !added {
            hit_watch_limit := P.errno() == P.ENOSPC;
            log_error("Couldn't start watching directory '%'", normalized);
            return false, hit_watch_limit;
        }

        if !table_contains(*watchers.watched_project_dirs, normalized) {
            table_add(*watchers.watched_project_dirs, copy_string(normalized,, focus_allocator), true);
        }
        return true, false;
    }

    watch_project_directory_tree :: (root_dir: string) {
        P :: #import "POSIX";

        queue: [..] string;
        queue.allocator = temp;
        array_add(*queue, copy_temporary_string(normalize_watched_dir_path(root_dir)));

        cursor := 0;
        while cursor < queue.count {
            dir := queue[cursor];
            cursor += 1;

            added, hit_watch_limit := watch_project_directory(dir);
            if !added {
                if hit_watch_limit {
                    log_error("Reached the system inotify watch limit while watching workspace directories.");
                    break;
                }
                continue;
            }

            dirp := P.opendir(temp_c_string(dir));
            if !dirp continue;
            defer P.closedir(dirp);

            while true {
                entry := P.readdir(dirp);
                if !entry break;

                name := to_string(entry.d_name.data);
                if name == "." || name == ".." || (entry.d_type != .DIR && entry.d_type != .UNKNOWN) continue;

                full_path := ifx dir == "/" then tprint("/%", name) else tprint("%/%", dir, name);
                if entry.d_type == .UNKNOWN {
                    st: P.stat_t;
                    if P.lstat(temp_c_string(full_path), *st) != 0 || !P.S_ISDIR(st.st_mode) continue;
                }

                if should_descend_into_dir(full_path) then array_add(*queue, full_path);
            }
        }
    }

    forget_watched_project_subdirs :: (path: string) {
        normalized := normalize_watched_dir_path(path);
        if !table_contains(*watchers.watched_project_dirs, normalized) return;
        for value, key : watchers.watched_project_dirs {
            if path_is_within_other_path(key, normalized) {
                remove value;
                free(key,, focus_allocator);
            }
        }
    }

    update_project_watches_for_changes :: (changes: [] File_Change) {
        for change : changes {
            if change.events & (.REMOVED | .MOVED_FROM) then forget_watched_project_subdirs(change.full_path);
        }
        for change : changes {
            if !(change.events & (.ADDED | .MOVED)) || is_symlink_path(change.full_path) continue;
            is_dir, ok := is_directory(change.full_path);
            if ok && is_dir && should_watch_project_dir(change.full_path) then watch_project_directory_tree(change.full_path);
        }
    }
}

process_file_change_batch :: (changes: [] File_Change) {
    task := create_file_watcher_task();

    dirs_to_scan: [..] string;
    dirs_to_scan.allocator = temp;

    update_scan_queue :: (dirs_to_scan: *[..] string, dir: string) {
        for dirs_to_scan.* {
            if path_is_within_other_path(dir, it) return;  // dir is already covered
        }
        for dirs_to_scan.* {
            if path_is_within_other_path(it, dir) remove it;  // we're adding a parent of an existing dir
        }
        array_add(dirs_to_scan, dir);
    }

    for change : changes {
        path := change.full_path;

        if change.events & (.REMOVED | .MOVED) then add_affected_path(task, path);

        if !path_is_within_project(path) {
            for watched_path : watch_files {
                if path_is_within_other_path(watched_path, path) {
                    add_file_to_refresh(task, watched_path, force = platform_path_equals(watched_path, path));  // force refresh on direct events
                }
            }
            continue;
        }

        is_dir, success := is_directory(path);

        if (change.events & .SCAN_CHILDREN) || (success && is_dir) {
            if should_watch_project_dir(path) {
                update_scan_queue(*dirs_to_scan, path);
            } else {
                add_affected_path(task, path);
            }
            continue;
        }

        // Known buffers still need checking even if their files disappear
        known_buffer_id := find_buffer_id_by_path(path);
        if known_buffer_id >= 0 {
            buf := get_buffer(known_buffer_id);
            add_file_to_refresh(task, path, force = true, is_hollow = !buf.content_loaded);
            continue;
        }

        if success {
            if !should_ignore_file(path) || is_our_config_file(path) {
                add_file_to_refresh(task, path, force = true, is_new = true);
                task.have_new_project_paths = true;
            }
            continue;
        }

        if change.events & (.ADDED | .REMOVED | .MOVED) {
            parent_dir := get_parent_dir_path(path);
            if parent_dir && should_watch_project_dir(parent_dir) then update_scan_queue(*dirs_to_scan, parent_dir);
        }
    }

    // Scan the scan queue
    visitor_func :: (file: *File_Visit_Info, task: *File_Watcher_Task) {
        path := file.full_name;

        if file.is_directory {
            if !should_descend_into_dir(path) then file.descend_into_directory = false;
            return;
        }
        if file.is_symlink return;

        if find_buffer_id_by_path(path) >= 0 return;  // let the scanner discover only new files
        if should_ignore_file(path) && !is_our_config_file(path) return;

        add_file_to_refresh(task, path, force = true, is_new = true);
        task.have_new_project_paths = true;
    }

    for dirs_to_scan {
        add_affected_path(task, it);  // any directory we need to scan is affected

        log("Scanning dir: %\n", it);
        visit_files(it, recursive = true, task, visitor_func, visit_directories = true);
    }

    array_add(*watchers.outstanding_tasks, task);
    add_work(*watchers.thread_group, task);
}

apply_file_watcher_task_results :: (task: *File_Watcher_Task) {
    for * result : task.results {
        buffer_id := find_buffer_id_by_path(result.path);
        if buffer_id >= 0 {
            if array_find(task.ignored_buffer_ids, buffer_id) continue;

            buffer := get_buffer(buffer_id);
            if result.file_exists {
                if !buffer.content_loaded {
                    if buffer.deleted then buffer.deleted = false;
                } else if result.loaded_data.has_file {
                    replace_buffer_data(buffer, result.loaded_data);
                } else if buffer.deleted {
                    reload_from_disk(buffer.id);
                } else {
                    continue;
                }
                maybe_defer_refresh_config_or_theme(result.path);
                finder.need_to_refresh_results = true;
                open_file_dialog_invalidate_file(result.path);
            } else {
                if !buffer.deleted {
                    buffer.time_when_deleted = frame_time64;
                    buffer.deleted = true;
                    finder.need_to_refresh_results = true;
                    open_file_dialog_invalidate_file(result.path);
                }
            }
        } else {
            if result.file_exists {
                if result.loaded_data.has_file {
                    publish_prepared_buffer(*result.loaded_data);
                } else if result.is_new_hollow {
                    register_hollow_buffer(result.path);
                } else {
                    continue;
                }
                maybe_defer_refresh_config_or_theme(result.path);
                finder.need_to_refresh_results = true;
                open_file_dialog_invalidate_file(result.path);
            }
        }
    }
}

apply_moves_within_project :: (task: *File_Watcher_Task) {
    if !task.moves return;

    move_destinations: Table(Buffer_Id, string);
    move_destinations.allocator = temp;

    for move : task.moves {
        if array_find(task.ignored_buffer_ids, move.buffer_id) continue;

        buffer := get_buffer(move.buffer_id);

        if buffer.internal || !buffer.has_file continue;
        if !platform_path_equals(buffer.file.full_path, move.old_path) continue;
        if !same_identity(buffer.file_identity, move.identity) continue;

        if buffer.deleted && frame_time64 - buffer.time_when_deleted > 5.0 continue;

        if find_buffer_id_by_path(move.old_path) != move.buffer_id continue;

        // Existing destination associations take precedence
        if find_buffer_id_by_path(move.new_path) >= 0 continue;

        existing_destination := table_find_pointer(*move_destinations, move.buffer_id);
        if existing_destination {
            if !platform_path_equals(existing_destination.*, move.new_path) then existing_destination.* = "";
            continue;
        }

        table_add(*move_destinations, move.buffer_id, move.new_path);
    }

    if move_destinations.count == 0 return;

    for dest_path, buffer_id : move_destinations {
        if !dest_path continue;
        buffers_table_remove(get_buffer(buffer_id));
    }

    moved_any := false;

    for dest_path, buffer_id : move_destinations {
        if !dest_path continue;

        buffer := get_buffer(buffer_id);
        assert(find_buffer_id_by_path(dest_path) < 0);

        open_file_dialog_invalidate_file(buffer.file.full_path);
        open_file_dialog_invalidate_file(dest_path);

        new_file := get_file_info_from_full_path(copy_string(dest_path));
        new_lang := get_lang_from_path(dest_path);

        buffers_table_set(buffer, dest_path);

        lock(*buffer.content_lock);
        lock(*buffer.metadata_lock);

        old_path := buffer.file.full_path;

        buffer.file = new_file;
        buffer.lang = new_lang;
        buffer.settings_revision += 1;
        buffer.needs_tokenizing = true;
        buffer.deleted = false;

        free(old_path);

        unlock(*buffer.metadata_lock);
        unlock(*buffer.content_lock);

        maybe_detect_and_set_indentation(buffer);
        refresh_all_editors_for_buffer(buffer_id);

        moved_any = true;
    }

    if moved_any {
        finder.need_to_refresh_results = true;

        _, active_buffer := get_active_editor_and_buffer();
        if active_buffer then update_window_title(active_buffer.id);
    }
}

file_watcher_threadproc :: (group: *Thread_Group, thread: *Thread, work: *void) -> Thread_Continue_Status {
    task := cast(*File_Watcher_Task) work;

    context_set_config_snapshot(task.config_snapshot);
    defer buffer_settings_cache_destroy();

    move_sources: Table(File_Identity, File_Watcher_Move_Source, given_hash_function = get_file_identity_hash, given_compare_function = same_identity);
    move_sources.allocator = temp;

    // We have to check all open buffers because if e.g. a directory is deleted, we won't get a notification
    // for every file within that directory and must check ourselves
    if task.affected_paths || task.have_new_project_paths {
        for buffer : task.buffer_ptrs_snapshot {
            buffer_path: string;
            buffer_mod_info: Buffer.Mod_Info;
            buffer_identity: File_Identity;
            buffer_is_hollow: bool;

            {
                lock(*buffer.metadata_lock);
                defer unlock(*buffer.metadata_lock);

                if buffer.internal || !buffer.has_file || !buffer.file.full_path continue;

                buffer_path = copy_temporary_string(buffer.file.full_path);
                buffer_mod_info = buffer.mod_info;
                buffer_identity = buffer.file_identity;
                buffer_is_hollow = !buffer.content_loaded;
            }

            if task.have_new_project_paths && !buffer_is_hollow && is_valid(buffer_identity) && path_is_within_project(buffer_path) {
                existing := table_find_pointer(*move_sources, buffer_identity);
                if existing {
                    existing.buffer_id = -1;
                } else {
                    table_add(*move_sources, buffer_identity, .{ buffer_id = buffer.id, path = buffer_path });
                }
            }

            for affected_path : task.affected_paths {
                if path_is_within_other_path(buffer_path, affected_path) {
                    add_file_to_refresh(task, buffer_path, force = false, mod_info = buffer_mod_info, is_hollow = buffer_is_hollow);
                    break;
                }
            }
        }
    }

    // Deduplicate file refreshes
    {
        path_to_index: Table(string, int, given_hash_function = get_platform_path_hash, given_compare_function = platform_path_equals);
        path_to_index.allocator = temp;

        for task.files_to_refresh {
            found, index := table_find(*path_to_index, it.path);
            if found {
                task.files_to_refresh[index].force |= it.force;
                task.files_to_refresh[index].is_hollow &= it.is_hollow;
                task.files_to_refresh[index].is_new |= it.is_new;
                remove it;
            } else {
                table_add(*path_to_index, it.path, it_index);
            }
        }
    }

    for task.files_to_refresh {
        if !it.is_hollow && !it.is_new && !it.force && !file_has_changed_on_disk(it.path, it.mod_info) {
            array_add(*task.results, .{ path = it.path, file_exists = true });  // main might reload if the buffer exists but was deleted
            continue;
        }

        if path_is_missing(it.path) {
            array_add(*task.results, .{ path = it.path, file_exists = false });
            continue;
        }

        if it.is_hollow {
            array_add(*task.results, .{ path = it.path, file_exists = true });
            continue;
        }

        file_identity: File_Identity;
        if it.is_new {
            array_add(*task.results, .{ path = it.path, file_exists = true, is_new_hollow = true });
            if task.have_new_project_paths && move_sources.count > 0 && path_is_within_project(it.path) {
                file_identity = get_file_identity(it.path);
            }
        } else {
            success, buffer_data := load_buffer_data_from_file(it.path);
            if !success {
                log_error("Couldn't load buffer data when refreshing '%'", it.path);
                continue;
            }
            file_identity = buffer_data.file_identity;
            array_add(*task.results, .{ path = it.path, file_exists = true, loaded_data = buffer_data });
        }

        // Process moves

        if !task.have_new_project_paths continue;
        if !is_valid(file_identity) continue;
        if !path_is_within_project(it.path) continue;

        found, source := table_find(*move_sources, file_identity);
        if !found || source.buffer_id < 0 continue;
        if platform_path_equals(source.path, it.path) continue;

        // Don't follow a file into a backup while its original path exists
        if !path_is_missing(source.path) continue;

        in_project, project_dir := path_is_within_project(source.path);
        if !in_project continue;

        // Renaming a workspace root is treated as a deletion
        root_is_directory, root_success := is_directory(project_dir.path);
        if !root_success || !root_is_directory continue;

        array_add(*task.moves, .{
            buffer_id = source.buffer_id,
            old_path = copy_string(source.path,, task.allocator),
            new_path = it.path,
            identity = file_identity,
        });
    }

    reset_temporary_storage();

    return .CONTINUE;
}

create_file_watcher_task :: () -> *File_Watcher_Task {
    task := New(File_Watcher_Task);

    task.allocator = allocator_of(*task.memory_pool);
    task.affected_paths.allocator   = task.allocator;
    task.files_to_refresh.allocator = task.allocator;
    task.results.allocator          = task.allocator;
    task.moves.allocator            = task.allocator;

    task.ignored_buffer_ids.allocator = focus_allocator;  // must not use the task memory pool because the main thread appends to it

    task.buffer_ptrs_snapshot = get_immutable_buffer_ptrs_snapshot();
    begin_buffer_snapshot_use();

    task.config_snapshot = acquire_current_config_snapshot();

    return task;
}

free_file_watcher_task :: (task: *File_Watcher_Task) {
    found, index := array_find(watchers.outstanding_tasks, task);
    assert(found);
    array_unordered_remove_by_index(*watchers.outstanding_tasks, index);

    end_buffer_snapshot_use();
    release_config_snapshot(task.config_snapshot);

    for * task.results  free_buffer_data(*it.loaded_data);

    array_free(task.ignored_buffer_ids);

    fini(*task.memory_pool);
    free(task);
}

add_affected_path :: inline (task: *File_Watcher_Task, path: string) {
    array_add(*task.affected_paths, copy_string(path,, task.allocator));
}

add_file_to_refresh :: inline (task: *File_Watcher_Task, path: string, force: bool, mod_info: Buffer.Mod_Info = .{}, is_hollow := false, is_new := false) {
    array_add(*task.files_to_refresh, .{
        path = copy_string(path,, task.allocator),
        force = force,
        is_hollow = is_hollow,
        is_new = is_new,
        mod_info = mod_info,
    });
}


File_Watcher_Task :: struct {
    memory_pool: Flat_Pool;
    allocator: Allocator;

    buffer_ptrs_snapshot: [] *Buffer;
    config_snapshot: *Config_Snapshot;

    have_new_project_paths: bool;
    affected_paths:   [..] string;
    files_to_refresh: [..] File_Refresh;

    ignored_buffer_ids: [..] Buffer_Id;  // to handle a data race when a file is saved while the file watcher is working

    results: [..] File_Watcher_Task_Result;
    moves:   [..] File_Watcher_Move;
}

File_Refresh :: struct {
    force: bool;
    is_hollow: bool;
    is_new: bool;
    path: string;
    mod_info: Buffer.Mod_Info;
}

File_Watcher_Task_Result :: struct {
    path: string;
    file_exists: bool;
    is_new_hollow: bool;
    loaded_data: Buffer_Data;
}

File_Watcher_Move :: struct {
    buffer_id: Buffer_Id;
    old_path: string;
    new_path: string;
    identity: File_Identity;
}

File_Watcher_Move_Source :: struct {
    buffer_id: Buffer_Id;
    path: string;
}

watchers : struct {
    initialized := false;
    last_buffer_check: float64;

    thread_group: Thread_Group;
    outstanding_tasks: [..] *File_Watcher_Task;

    project_watcher:  File_Watcher;   // recursive (managed via should_descend_into_dir on Linux)
    external_watcher: File_Watcher;   // non-recursive
    #if OS == .LINUX {
        watched_project_dirs: Table(string, bool);
        project_watches_ready := false;
    }

    changes: [..] File_Change;
}

watch_dirs:  [..] string;       // dirs we watch which are not project dirs
watch_files: [..] string;       // files outside of projects that we want to watch

