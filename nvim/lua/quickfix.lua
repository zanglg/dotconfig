-- Quickfix-first project search. Native /, n and N are left untouched.
-- <leader>/ and <leader>? use rg; <leader>sg and <leader>sw prefer a tgrep index.
-- Indexed search finds the nearest ancestor .tgrep and falls back to rg if absent.
-- q toggles quickfix.
-- In quickfix: dd deletes, gd/gk delete/keep / matches, Ctrl-O/Ctrl-I browse history.
-- Search backends stream into one history entry, batched every 50ms; dd edits it in place;
-- gd/gk freeze and create a new entry. Filesystem errors are ignored, regex errors aren't.
local M = {}
local active_grep

local function current_quickfix()
    return vim.fn.getqflist({ id = 0, items = 0, title = 0, context = 0, qfbufnr = 0 })
end

function M.toggle()
    local qf = vim.fn.getqflist({ winid = 0, size = 0 })
    if qf.winid ~= 0 then
        vim.cmd("silent! cclose")
    elseif qf.size == 0 then
        vim.notify("Quickfix is empty", vim.log.levels.INFO)
    else
        vim.cmd("silent! copen")
    end
end

local function stop_timer(ctx)
    if ctx.timer then
        ctx.timer:stop()
        if not ctx.timer:is_closing() then
            ctx.timer:close()
        end
        ctx.timer = nil
    end
end

local function stop_active_grep(flush_pending)
    local ctx = active_grep
    if not ctx then
        return
    end

    stop_timer(ctx)
    if flush_pending then
        -- Only complete records are safe to preserve when cancelling a job.
        -- Do not open/focus a window while freezing a background search.
        ctx.flush(false)
    end
    ctx.cancelled = true
    if ctx.job_id and ctx.job_id > 0 then
        pcall(vim.fn.jobstop, ctx.job_id)
    end
    if active_grep == ctx then
        active_grep = nil
    end
end

local function run_search(query, backend)
    if not query or query == "" then
        return
    end
    if vim.fn.executable(backend.executable) ~= 1 then
        vim.notify(backend.executable .. " is not installed", vim.log.levels.ERROR)
        return
    end

    stop_active_grep(true)
    local cwd = vim.fn.getcwd()
    vim.fn.setqflist({}, " ", {
        title = backend.name .. ": " .. query,
        items = {},
        context = { query = query, cwd = cwd, backend = backend.name },
    })

    local ctx = {
        qf_id = vim.fn.getqflist({ id = 0 }).id,
        tab = vim.api.nvim_get_current_tabpage(),
        cancelled = false,
        pending = {},
        partial = "",
        opened = vim.fn.getqflist({ winid = 0 }).winid ~= 0,
        stderr = {},
    }
    active_grep = ctx

    local function flush(open_window)
        if ctx.cancelled or #ctx.pending == 0 then
            return
        end

        -- Lists can be removed by branching history or setqflist({}, "f").
        -- Never let a late callback recreate a discarded list.
        if vim.fn.getqflist({ id = ctx.qf_id }).id ~= ctx.qf_id then
            stop_active_grep(false)
            return
        end

        local lines = ctx.pending
        ctx.pending = {}
        local ok, result = pcall(vim.fn.setqflist, {}, "a", {
            id = ctx.qf_id,
            lines = lines,
            efm = "%f:%l:%c:%m",
        })
        if not ok or result ~= 0 then
            stop_active_grep(false)
            return
        end

        -- Only open once, and only if this is still the displayed list/tab.
        -- Manual closing and history navigation must not be undone by rg.
        if open_window and not ctx.opened then
            ctx.opened = true
            if vim.api.nvim_get_current_tabpage() == ctx.tab
                and vim.fn.getqflist({ id = 0 }).id == ctx.qf_id
            then
                vim.cmd("silent! copen")
            end
        end
    end
    ctx.flush = flush

    local function schedule_flush()
        if ctx.cancelled or ctx.timer then
            return
        end
        ctx.timer = vim.defer_fn(function()
            ctx.timer = nil
            flush(true)
        end, 50)
    end

    local function consume_stdout(data)
        if ctx.cancelled or not data or #data == 0 then
            return
        end
        -- jobstart's first/last elements can be fragments of a single line.
        if #data == 1 then
            ctx.partial = ctx.partial .. data[1]
            return
        end
        local first = ctx.partial .. data[1]
        if first ~= "" then
            ctx.pending[#ctx.pending + 1] = first
        end
        for i = 2, #data - 1 do
            if data[i] ~= "" then
                ctx.pending[#ctx.pending + 1] = data[i]
            end
        end
        ctx.partial = data[#data]
        schedule_flush()
    end

    local ok, job_id = pcall(vim.fn.jobstart, backend.argv(query, cwd), {
        cwd = cwd,
        stdout_buffered = false,
        stderr_buffered = true,
        on_stdout = function(_, data)
            consume_stdout(data)
        end,
        on_stderr = function(_, data)
            if not ctx.cancelled then
                ctx.stderr = data or {}
            end
        end,
        on_exit = function(_, code)
            vim.schedule(function()
                if ctx.cancelled then
                    return
                end
                stop_timer(ctx)
                if ctx.partial ~= "" then
                    ctx.pending[#ctx.pending + 1] = ctx.partial
                    ctx.partial = ""
                end
                flush(true)
                if active_grep == ctx then
                    active_grep = nil
                end
                if ctx.cancelled then
                    return
                end

                local stderr = vim.trim(table.concat(ctx.stderr, "\n"))
                if code == 1 then
                    vim.notify("No matches: " .. query, vim.log.levels.INFO)
                elseif code ~= 0 then
                    local message = stderr ~= "" and stderr
                        or string.format("%s exited with code %d", backend.name, code)
                    vim.notify(message, vim.log.levels.ERROR)
                end
            end)
        end,
    })
    if not ok or not job_id or job_id <= 0 then
        stop_active_grep(false)
        vim.notify("Failed to start " .. backend.executable, vim.log.levels.ERROR)
        return
    end
    ctx.job_id = job_id
end

local rg_backend = {
    name = "rg",
    executable = "rg",
    argv = function(query, cwd)
        return {
            "rg",
            "--no-config",
            "--vimgrep",
            "--color=never",
            "--line-buffered",
            "--smart-case",
            "--follow",
            "--no-messages",
            "--",
            query,
            -- Absolute filenames remain valid if :cd/:lcd changes during the job.
            cwd,
        }
    end,
}

function M.grep(query)
    run_search(query, rg_backend)
end

local function find_tgrep_index(cwd)
    local dir = vim.fs.normalize(vim.fn.fnamemodify(cwd, ":p"))
    while true do
        local candidate = vim.fs.joinpath(dir, ".tgrep")
        if vim.fn.isdirectory(candidate) == 1 then
            return candidate
        end

        local parent = vim.fs.dirname(dir)
        if parent == dir then
            return nil
        end
        dir = parent
    end
end

function M.indexed_grep(query)
    if not query or query == "" then
        return
    end

    local index_path = find_tgrep_index(vim.fn.getcwd())
    if not index_path then
        return M.grep(query)
    end

    run_search(query, {
        name = "tgrep",
        executable = "tgrep",
        argv = function(search_query, cwd)
            return {
                "tgrep",
                "--index-path",
                index_path,
                "--smart-case",
                "--vimgrep",
                "--color=never",
                "--line-buffered",
                "--no-messages",
                "--",
                search_query,
                -- Search from cwd; tgrep resolves this as a scope within the index root.
                cwd,
            }
        end,
    })
end

function M.grep_project()
    -- Treat Ctrl-C as cancellation rather than an error from the mapping.
    local ok, query = pcall(vim.fn.input, "Grep: ")
    if ok then
        M.grep(query)
    end
end

function M.grep_current_word()
    M.grep(vim.fn.expand("<cword>"))
end

function M.indexed_grep_project()
    -- Treat Ctrl-C as cancellation rather than an error from the mapping.
    local ok, query = pcall(vim.fn.input, "Indexed grep: ")
    if ok then
        M.indexed_grep(query)
    end
end

function M.indexed_grep_current_word()
    M.indexed_grep(vim.fn.expand("<cword>"))
end

-- match() obeys ignorecase, but not smartcase. Approximate native / casing;
-- an explicit \c or \C in the pattern still takes precedence over this prefix.
-- Filtering is line-wise: buffer-position/multiline search atoms aren't /-exact.
local function effective_search_pattern(pattern)
    if not vim.o.ignorecase or (vim.o.smartcase and pattern:find("%u")) then
        return "\\C" .. pattern
    end
    return "\\c" .. pattern
end

local function delete_entry()
    local qf = current_quickfix()
    local row = vim.api.nvim_win_get_cursor(0)[1]
    if row > #qf.items then
        return
    end
    table.remove(qf.items, row)
    local idx = math.min(row, #qf.items)
    vim.fn.setqflist({}, "r", {
        id = qf.id,
        items = qf.items,
        idx = idx,
        title = qf.title,
        context = qf.context,
    })
    if idx > 0 then
        pcall(vim.api.nvim_win_set_cursor, 0, { idx, 0 })
    end
end

local function filter_quickfix(keep_matches)
    local pattern = vim.fn.getreg("/")
    if pattern == "" then
        vim.notify("No / search pattern", vim.log.levels.WARN)
        return
    end
    local match_pattern = effective_search_pattern(pattern)
    local ok, err = pcall(vim.fn.match, "", match_pattern)
    if not ok then
        vim.notify("Invalid / search pattern: " .. tostring(err), vim.log.levels.ERROR)
        return
    end

    stop_active_grep(true)
    local qf = current_quickfix()
    if #qf.items == 0 then
        return
    end
    -- Match exactly the displayed filename/location/text, not just item.text.
    local lines = vim.api.nvim_buf_get_lines(qf.qfbufnr, 0, -1, false)
    if #lines ~= #qf.items then
        vim.notify("Quickfix buffer and list are out of sync", vim.log.levels.ERROR)
        return
    end

    local filtered = {}
    for i, item in ipairs(qf.items) do
        if (vim.fn.match(lines[i], match_pattern) >= 0) == keep_matches then
            filtered[#filtered + 1] = item
        end
    end
    vim.fn.setqflist({}, " ", {
        items = filtered,
        context = qf.context,
        title = string.format("%s /%s/", keep_matches and "keep" or "delete", pattern),
    })
end


local function find_preview_window(tab)
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if vim.api.nvim_win_is_valid(win) and vim.wo[win].previewwindow then
            return win
        end
    end
end

local function entry_filename(qf, item)
    if not item or item.valid ~= 1 then
        return nil
    end

    local filename
    if item.bufnr and item.bufnr > 0 and vim.api.nvim_buf_is_valid(item.bufnr) then
        filename = vim.api.nvim_buf_get_name(item.bufnr)
    end
    filename = (filename and filename ~= "") and filename or item.filename
    if not filename or filename == "" then
        return nil
    end

    -- Resolve relative paths against the cwd captured when this search ran.
    local is_absolute = filename:match("^/") or filename:match("^%a:[/\\\\]")
    if not is_absolute then
        local cwd = qf.context and qf.context.cwd or vim.fn.getcwd()
        filename = vim.fs.joinpath(cwd, filename)
    end
    return vim.fs.normalize(filename)
end

local function set_preview_close_mapping(buf)
    -- Buffer-local mappings also apply if this buffer is shown in another window.
    -- In that case, do nothing; only q in the actual preview window closes it.
    vim.keymap.set("n", "q", function()
        if vim.wo.previewwindow then
            vim.cmd("pclose")
        end
    end, {
        buffer = buf,
        silent = true,
        desc = "Close preview",
    })
end

local function move_preview_to_entry(preview_win, qf, item, notify)
    local function report(message, level)
        if notify then
            vim.notify(message, level or vim.log.levels.WARN)
        end
    end

    local filename = entry_filename(qf, item)
    if not filename then
        return false
    end

    local ok, preview_buf = pcall(vim.fn.bufadd, filename)
    if not ok or not preview_buf or preview_buf <= 0 then
        report("Could not load preview file: " .. filename, vim.log.levels.ERROR)
        return false
    end

    local loaded, load_err = pcall(vim.fn.bufload, preview_buf)
    if not loaded or not vim.api.nvim_buf_is_loaded(preview_buf) then
        report("Could not load preview file: " .. tostring(load_err or filename), vim.log.levels.ERROR)
        return false
    end

    if vim.api.nvim_win_get_buf(preview_win) ~= preview_buf then
        local switched, switch_err = pcall(vim.api.nvim_win_set_buf, preview_win, preview_buf)
        if not switched then
            report("Could not update preview: " .. tostring(switch_err), vim.log.levels.ERROR)
            return false
        end
    end

    set_preview_close_mapping(preview_buf)

    local line_count = vim.api.nvim_buf_line_count(preview_buf)
    local line = math.min(math.max(tonumber(item.lnum) or 1, 1), math.max(line_count, 1))
    local lines = vim.api.nvim_buf_get_lines(preview_buf, line - 1, line, false)
    local line_text = lines[1] or ""
    local col = math.min(math.max((tonumber(item.col) or 1) - 1, 0), #line_text)

    vim.api.nvim_win_set_cursor(preview_win, { line, col })
    vim.api.nvim_win_call(preview_win, function()
        vim.cmd("normal! zz")
    end)
    return true
end

local function follow_quickfix_cursor(qf_buf)
    -- This autocmd is attached only to the Quickfix buffer. Preview movement,
    -- scrolling, and cursor changes cannot trigger this callback.
    if vim.api.nvim_get_current_buf() ~= qf_buf then
        return
    end

    local tab = vim.api.nvim_get_current_tabpage()
    local preview_win = find_preview_window(tab)
    if not preview_win then
        return
    end

    local qf = current_quickfix()
    if qf.qfbufnr ~= qf_buf then
        return
    end

    local row = vim.api.nvim_win_get_cursor(0)[1]
    local item = qf.items[row]
    -- Keep the last valid preview when the cursor is on a non-entry line.
    if not item or item.valid ~= 1 then
        return
    end

    move_preview_to_entry(preview_win, qf, item, false)
end

local function preview_entry()
    local tab = vim.api.nvim_get_current_tabpage()
    local preview_win = find_preview_window(tab)

    -- K is a toggle: close an existing preview.
    if preview_win then
        vim.cmd("pclose")
        return
    end

    local qf = current_quickfix()
    local row = vim.api.nvim_win_get_cursor(0)[1]
    local item = qf.items[row]
    local filename = entry_filename(qf, item)
    if not filename then
        vim.notify("No valid quickfix entry on this line", vim.log.levels.INFO)
        return
    end

    local ok, err = pcall(vim.cmd, { cmd = "pedit", args = { filename } })
    if not ok then
        vim.notify("Could not open preview: " .. tostring(err), vim.log.levels.ERROR)
        return
    end

    preview_win = find_preview_window(tab)
    if not preview_win then
        vim.notify("Neovim did not create a preview window", vim.log.levels.ERROR)
        return
    end

    move_preview_to_entry(preview_win, qf, item, true)
end

local function history(delta)
    local current = vim.fn.getqflist({ nr = 0 }).nr
    local last = vim.fn.getqflist({ nr = "$" }).nr
    if current + delta >= 1 and current + delta <= last then
        vim.cmd(delta < 0 and "silent! colder" or "silent! cnewer")
    end
end

local group = vim.api.nvim_create_augroup("config-quickfix", { clear = true })
vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = "qf",
    callback = function(event)
        -- Location lists share filetype=qf, but these operations are global.
        local info = vim.fn.getwininfo(vim.api.nvim_get_current_win())[1]
        if not info or info.loclist == 1 then
            return
        end
        vim.wo.winfixheight = true
        local function map(key, callback, desc)
            vim.keymap.set("n", key, callback, { buffer = event.buf, silent = true, desc = desc })
        end
        map("q", "<cmd>silent! cclose<cr>", "Close quickfix")
        map("K", preview_entry, "Toggle quickfix preview")
        vim.api.nvim_clear_autocmds({ group = group, event = "CursorMoved", buffer = event.buf })
        vim.api.nvim_create_autocmd("CursorMoved", {
            group = group,
            buffer = event.buf,
            callback = function()
                follow_quickfix_cursor(event.buf)
            end,
        })
        map("dd", delete_entry, "Delete quickfix entry")
        map("gd", function()
            filter_quickfix(false)
        end, "Delete entries matching / search")
        map("gk", function()
            filter_quickfix(true)
        end, "Keep entries matching / search")
        map("<C-o>", function()
            history(-1)
        end, "Previous quickfix list")
        -- In many terminals Ctrl-I and Tab are the same key.
        map("<C-i>", function()
            history(1)
        end, "Next quickfix list")
    end,
})
vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
        stop_active_grep(false)
    end,
})

return M
