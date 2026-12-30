get_most_recent_projects :: () -> [] string {
    projects := load_recent_projects_from_file();
    update_cached_projects(projects);

    return cached_projects;
}

add_to_most_recent_projects :: (path: string) {
    abs_path, success := get_absolute_path(path,, temp);
    if !success {
        log_error("Couldn't get absolute path from %, can't add to most recent projects", path);
        return;
    }
    path_overwrite_separators(abs_path, #char "/");

    disk_projects := load_recent_projects_from_file();
    if disk_projects && platform_path_equals(disk_projects[0], abs_path) {
        update_cached_projects(disk_projects);
        return;
    }

    deduped_projects: [..] string;
    deduped_projects.allocator = temp;

    array_add(*deduped_projects, abs_path); // insert at the first position

    for project : disk_projects {
        path_overwrite_separators(project, #char "/");
        for deduped_projects  if platform_path_equals(it, project) continue project;
        array_add(*deduped_projects, copy_temporary_string(project));
    }

    new_file_contents := tprint("%\n%\n", RECENT_PROJECTS_HEADER, join(..deduped_projects, "\n",, temp));
    target_file := get_recent_projects_file_path();
    success = write_recent_projects_file(target_file, new_file_contents);
    if !success { log_error("Couldn't write to file %", target_file); return; }

    update_cached_projects(deduped_projects);
}

find_project_config_for_path :: (path: string) -> string /* temp */ {
    abs_path, ok := get_absolute_path(path,, temp);
    if !ok return "";
    path_overwrite_separators(abs_path, #char "/");
    if abs_path.count > 1 then abs_path = trim_right(abs_path, "/");

    candidates: [..] string;
    candidates.allocator = temp;

    // Check most recent projects first so ties favor the more recently used project
    for get_most_recent_projects() {
        array_add(*candidates, copy_temporary_string(it));
    }

    visitor :: (info: *File_Visit_Info, candidates: *[..] string) {
        if !ends_with_nocase(info.full_name, ".focus-config") return;
        full_path := copy_temporary_string(info.full_name);
        path_overwrite_separators(full_path, #char "/");
        for candidates.*  if platform_path_equals(it, full_path) return;
        array_add(candidates, full_path);
    }
    visit_files(projects_dir, recursive = true, *candidates, visitor, visit_files = true, visit_directories = false);

    best_project: string;
    best_match_len := -1;

    for candidate : candidates {
        match_len := project_config_workspace_match_length(candidate, abs_path);
        if match_len > best_match_len {
            best_match_len = match_len;
            best_project = candidate;
        }
    }

    return best_project;
}

#scope_file

project_config_workspace_match_length :: (config_path: string, target_abs: string) -> s64 {
    file_data, success := read_entire_file(config_path,, temp);
    if !success return -1;

    config_parent_dir := get_parent_dir_path(config_path);

    local_handler: Text_File_Handler;
    local_handler.do_version_number = false;
    start_from_memory(*local_handler, config_path, config_path, trim_left(file_data, " \t\n\r"));
    if local_handler.failed return -1;

    in_workspace_members := false;
    best_len := -1;

    while true {
        line, found := consume_next_line(*local_handler);
        if !found break;

        if begins_with(line, "[[") {
            if ends_with(line, "]]") {
                section_name := trim(line, " \t[]");
                in_workspace_members = (section_name == "workspace");
                if !in_workspace_members && best_len >= 0 break;
            }
            continue;
        }
        if begins_with(line, "[") {
            if in_workspace_members {
                in_workspace_members = false;
                if best_len >= 0 break;
            }
            continue;
        }
        if !in_workspace_members continue;

        member_path := copy_temporary_string(line);
        path_overwrite_separators(member_path, #char "/");
        if member_path.count > 1 then member_path = trim_right(member_path, "/");
        if !member_path continue;

        if !is_absolute_path(member_path) && config_parent_dir {
            member_path = ifx member_path == "." then config_parent_dir else tprint("%/%", config_parent_dir, member_path);
        }

        resolved, resolved_ok := get_absolute_path(member_path,, temp);
        if resolved_ok {
            member_path = resolved;
            path_overwrite_separators(member_path, #char "/");
            if member_path.count > 1 then member_path = trim_right(member_path, "/");
        }

        if path_is_within_other_path(target_abs, member_path) && member_path.count > best_len {
            best_len = member_path.count;
        }
    }

    return best_len;
}

write_recent_projects_file :: (target_file: string, contents: string) -> bool {
    #if OS == .WINDOWS {
        return write_entire_file(target_file, contents);
    } else {
        now := current_time_consensus_backwards_compatible();
        tmp_file := tprint("%.tmp_%_%", target_file, formatInt(now.high, base = 16), formatInt(now.low, base = 16));
        if write_entire_file(tmp_file, contents) {
            if file_move(tmp_file, target_file) return true;
            file_delete(tmp_file);
        }
        return write_entire_file(target_file, contents);
    }
}

load_recent_projects_from_file :: () -> [] string /* temp */ {
    results: [..] string;
    results.allocator = temp;

    file_path := get_recent_projects_file_path();
    if !file_exists(file_path) return results;

    file_data, success := read_entire_file(file_path,, temp);
    if !success {
        log_error("Couldn't read file '%'", file_path);
        return results;
    }

    file_data = trim_left(file_data, " \t\n\r");  // skip empty lines, otherwise the handler will crash!
    local_handler: Text_File_Handler;
    start_from_memory(*local_handler, file_path, file_path, file_data);
    if local_handler.failed {
        log_error("Couldn't parse file '%'", file_path);
        return results;
    }

    while true {
        path, found := consume_next_line(*local_handler);
        if !found break;

        if !ends_with_nocase(path, ".focus-config") || !file_exists(path) continue;
        path_overwrite_separators(path, #char "/");
        array_add(*results, path);
    }

    return results;
}

update_cached_projects :: (projects: [] string) {
    push_allocator(focus_allocator);

    for cached_projects  free(it);
    array_reset_keeping_memory(*cached_projects);

    for projects {
        if !file_exists(it) {
            log_error("Project file '%' doesn't exist, so it's been removed from most recent projects.", it);
            continue;
        }
        array_add(*cached_projects, copy_string(it));
    }
}

get_recent_projects_file_path :: inline () -> string /* temp */ {
    return tprint("%/recent-projects", temp_dir);
}

cached_projects: [..] string;

RECENT_PROJECTS_HEADER :: #string DONE
[1]
# This is an automatically generated file, please do not edit it.
DONE
