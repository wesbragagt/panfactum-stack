-- Parse JSON array string to Lua table: '["a","b"]' -> {"a", "b"}
-- Used when glob_patterns is passed as JSON from Terraform's jsonencode()
function parse_json_array(json_str)
    if type(json_str) == "table" then
        return json_str  -- Already a table, return as-is
    end
    local result = {}
    for item in json_str:gmatch('"([^"]*)"') do
        table.insert(result, item)
    end
    return result
end

-- Check if any modified/added/removed files in the webhook payload match the glob patterns
-- @param body: GitHub webhook payload (must have .commits array)
-- @param glob_patterns: Lua table or JSON string of glob patterns to match against
-- @return boolean: true if any file matches any pattern
function is_modified(body, glob_patterns)
    -- Handle JSON string input from Terraform jsonencode()
    glob_patterns = parse_json_array(glob_patterns)

    -- Convert glob pattern to Lua pattern for matching
    local function glob_to_lua_pattern(glob)
        -- Escape special Lua pattern characters (excluding ? which we handle separately)
        local pattern = glob:gsub('([()%%.%+%-%[%]%^%$])', '%%%1')

        -- Convert glob patterns to Lua patterns
        -- Note: Lua patterns use different syntax than standard regex
        -- . = any char (escaped above)
        -- %w = word char, %d = digit, %a = alpha, %s = space

        -- Handle **/ (matches zero or more directories)
        -- Must be done before ** to avoid partial matches
        pattern = pattern:gsub('%*%*/', '\x01')  -- Placeholder for **/

        -- Handle ** (recursive match - matches anything including /)
        pattern = pattern:gsub('%*%*', '\x00')  -- Placeholder for **

        -- Handle * (single level match - matches anything except /)
        pattern = pattern:gsub('%*', '[^/]*')

        -- Handle ? (single character match)
        pattern = pattern:gsub('%?', '[^/]')

        -- Restore **/ as "zero or more directories" (optional path segments)
        pattern = pattern:gsub('\x01', '.-/?')

        -- Restore ** as "anything including /"
        pattern = pattern:gsub('\x00', '.*')

        -- Anchor pattern to match full paths
        return '^' .. pattern .. '$'
    end

    -- Function to check if a filename matches any glob pattern
    local function matches_any_pattern(filename)
        for _, glob_pattern in ipairs(glob_patterns) do
            local lua_pattern = glob_to_lua_pattern(glob_pattern)
            if string.match(filename, lua_pattern) then
                return true
            end
        end
        return false
    end

    -- Handle nil/missing commits (e.g., branch deletion events)
    if not body.commits then
        return false
    end

    -- Iterate through each commit
    for _, commit in ipairs(body.commits) do
        -- Check modified files (with nil safety)
        if commit.modified then
            for _, modified_file in ipairs(commit.modified) do
                if matches_any_pattern(modified_file) then
                    return true
                end
            end
        end
        -- Check added files (with nil safety)
        if commit.added then
            for _, added_file in ipairs(commit.added) do
                if matches_any_pattern(added_file) then
                    return true
                end
            end
        end
        -- Check removed files (with nil safety)
        if commit.removed then
            for _, removed_file in ipairs(commit.removed) do
                if matches_any_pattern(removed_file) then
                    return true
                end
            end
        end
    end

    return false
end
