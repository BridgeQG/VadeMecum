-- =============================================================================
-- Shared Quarto Utilities
-- =============================================================================

local U = {}

local CACHE_DIR = os.getenv("CACHE_DIR")
if CACHE_DIR == "" then CACHE_DIR = nil end

local DATA_FORMAT_DEFAULTS = { delimiter = "tab", comment = "#" }
local DATA_FORMATS_BY_EXTENSION = {
    csv = { delimiter = "," },
    tsv = { delimiter = "tab" }
}

local DELIMITER_RUNS = {
    tab = "\t+",
    space = " +",
    whitespace = "[ \t]+"
}

U._file_cache = {}
U._math_enabled = setmetatable({}, { __mode = "k" })

-- Resolves the directory of the calling feature filter
local function resolve_caller_dir(explicit_dir)
    if explicit_dir and explicit_dir ~= "" then
        return explicit_dir
    end
    if debug and debug.getinfo then
        local info = debug.getinfo(3, "S")
        local src = info and info.source and info.source:match("^@(.*[/\\])")
        if src then return src end
    end
    return (PANDOC_SCRIPT_FILE and PANDOC_SCRIPT_FILE:match("(.*[/\\])")) or ""
end

-- Trims leading and trailing whitespace
function U.trim(s)
    return s and s:match("^%s*(.-)%s*$") or ""
end

-- Reads a standalone !feature: value paragraph.
function U.directive(para, feature)
    local prefix = "!" .. feature .. ":"
    local text = U.trim(pandoc.utils.stringify(para))
    if text:sub(1, #prefix) ~= prefix then return end
    local value = U.trim(text:sub(#prefix + 1))
    if value ~= "" then return value end
end

-- Reads trimmed, nonempty configuration lines from a literal block.
function U.literal_lines(text)
    local lines = {}
    for line in text:gmatch("[^\r\n]+") do
        line = U.trim(line)
        if line ~= "" then table.insert(lines, line) end
    end
    return lines
end

-- Removes matching single or double quotes around a configuration value.
function U.strip_quotes(s)
    if type(s) ~= "string" then return s end
    return s:match('^"(.*)"$') or s:match("^'(.*)'$") or s
end

-- Escapes special HTML characters for safe attribute injection
function U.html_escape(s)
    return s and (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;")) or ""
end

-- Checks whether a string contains inline or display LaTeX delimiters
function U.has_math(s)
    return type(s) == "string" and (s:find("\\%(") ~= nil or s:find("\\%[") ~= nil or s:find("%$") ~= nil)
end

-- Reads and caches a text asset from disk
function U.read_asset(path, tag)
    if U._file_cache[path] then
        return U._file_cache[path]
    end
    local file = io.open(path, "r")
    if not file then
        error(string.format("[%s] Error: Cannot open asset at '%s'. Check file path.", tag or "shared-utils", path))
    end
    local content = file:read("*a")
    file:close()
    U._file_cache[path] = content
    return content
end

-- Opens a data file relative to working directory, project root (from include/<feature>/), or active document
local function open_data_file(src, script_dir)
    local file = io.open(src, "r")
    if file then return file end

    local dir = resolve_caller_dir(script_dir)
    if dir ~= "" then
        file = io.open(dir .. "../../" .. src, "r")
        if file then return file end
    end

    if PANDOC_STATE and PANDOC_STATE.input_files and #PANDOC_STATE.input_files > 0 then
        local doc_dir = PANDOC_STATE.input_files[1]:match("(.*[/\\])")
        if doc_dir then
            file = io.open(doc_dir .. src, "r")
            if file then return file end
        end
    end

    return nil
end

-- Resolves an exact delimiter or a named run of separator characters.
local function data_delimiter(option, fail)
    local run = DELIMITER_RUNS[option]
    if run then return run, true end
    if option == [["\t"]] then return "\t" end

    local delimiter = U.strip_quotes(option)
    if delimiter == "" or delimiter:find('["\r\n]') then
        fail(string.format("invalid delimiter %s", option))
    end
    return delimiter
end

-- Yields records and their starting lines, including multiline quoted fields
local function delimited_records(file, delimiter, runs, comment, fail)
    local leading_run = runs and ("^" .. delimiter .. "()")
    local lines = file:lines()
    local line_number = 0

    local function read_line()
        local line = lines()
        if line == nil then return end
        line_number = line_number + 1
        return (line:gsub("\r$", ""))
    end

    local function field_boundary(line, pos)
        local first, last = line:find(delimiter, pos, not runs)
        if first then return first, last + 1 end
        return #line + 1
    end

    local function read_quoted_field(line, pos)
        local chunks, start_line = {}, line_number
        while true do
            local quote = line:find('"', pos, true)
            if not quote then
                chunks[#chunks + 1] = line:sub(pos) .. "\n"
                line = read_line()
                if not line then fail("unterminated quoted field", start_line) end
                pos = 1
            elseif line:sub(quote + 1, quote + 1) == '"' then
                chunks[#chunks + 1] = line:sub(pos, quote)
                pos = quote + 2
            else
                chunks[#chunks + 1] = line:sub(pos, quote - 1)
                return table.concat(chunks), line, quote + 1
            end
        end
    end

    local function is_comment(line)
        if comment == "" then return false end
        local first = line:match("^[ \t]*()")
        return line:sub(first, first + #comment - 1) == comment
    end

    return function()
        local line, pos
        repeat
            line = read_line()
            if not line then return end
            pos = leading_run and line:match(leading_run) or 1
        until pos <= #line and not is_comment(line)

        local fields, start_line = {}, line_number
        while true do
            local value, boundary, next_pos
            if line:sub(pos, pos) == '"' then
                value, line, pos = read_quoted_field(line, pos + 1)
                boundary, next_pos = field_boundary(line, pos)
                if boundary ~= pos then
                    fail("expected a delimiter or end of record after the closing quote", line_number)
                end
            else
                boundary, next_pos = field_boundary(line, pos)
                value = line:sub(pos, boundary - 1)
                if value:find('"', 1, true) then
                    fail("unexpected double quote in an unquoted field", line_number)
                end
            end
            fields[#fields + 1] = value
            if not next_pos or (runs and next_pos > #line) then return fields, start_line end
            pos = next_pos
        end
    end
end

-- Opens a delimited file and marks the header record for its caller.
function U.open_data_records(options, script_dir, tag, default_header_row)
    local src = U.strip_quotes(options.src)
    local extension = src:match("%.([^./\\]+)$")
    local format = DATA_FORMATS_BY_EXTENSION[(extension or ""):lower()] or {}

    local function fail(message, line)
        local location = line and string.format("%s:%d", src, line) or src
        error(string.format("[%s] %s: %s", tag, location, message), 0)
    end

    local delimiter, runs = data_delimiter(options.delimiter or format.delimiter or DATA_FORMAT_DEFAULTS.delimiter, fail)
    local comment = U.strip_quotes(options.comment or format.comment or DATA_FORMAT_DEFAULTS.comment)
    local header_option = options["header-row"]
    local header_row = default_header_row
    if header_option ~= nil then
        if header_option ~= "true" and header_option ~= "false" then
            fail(string.format("header-row must be true or false (got '%s')", header_option))
        end
        header_row = header_option == "true"
    end

    local file = open_data_file(src, script_dir)
    if not file then fail("cannot open data file") end
    local next_record = delimited_records(file, delimiter, runs, comment, fail)
    local width
    local function read_record()
        local fields, line = next_record()
        if not fields then return end
        local is_header = not width and header_row
        if width and #fields ~= width then
            fail(string.format("expected %d fields, found %d", width, #fields), line)
        end
        width = #fields
        return fields, line, is_header
    end
    return read_record, file
end

-- Injects HTML into a Quarto document location ('in-header' or 'after-body')
function U.inject_html(doc, location, html)
    if quarto and quarto.doc and quarto.doc.include_text then
        quarto.doc.include_text(location, html)
    else
        table.insert(doc.blocks, pandoc.RawBlock("html", html))
    end
end

-- Appends HTML/JS at the end of the document body
function U.inject_after_body(doc, html)
    U.inject_html(doc, "after-body", html)
end

-- Enables Quarto's math renderer when widget labels contain math
function U.ensure_quarto_math(doc)
    if U._math_enabled[doc] then return end
    U._math_enabled[doc] = true

    table.insert(doc.blocks, pandoc.Plain({
        pandoc.Span({ pandoc.Math("InlineMath", "") }, pandoc.Attr("", {}, { style = "display:none;" }))
    }))
end

-- Registers the browser utilities once for widgets that use them
local function inject_shared_utils(doc, dir)
    local script = dir .. "../shared-utils.js"
    if quarto and quarto.doc then
        if not quarto.doc.is_format("html") then return end
        if not pandoc.path.is_absolute(script) then
            script = pandoc.path.join({ pandoc.system.get_working_directory(), script })
        end
        quarto.doc.add_html_dependency({
            name = "scientificwiki-shared-utils",
            version = "1.0.0",
            scripts = { pandoc.path.normalize(script) }
        })
    elseif not doc.meta["scientificwiki-shared-utils"] then
        doc.meta["scientificwiki-shared-utils"] = true
        U.inject_after_body(doc, "<script>\n" .. U.read_asset(script, "shared-utils.js") .. "\n</script>")
    end
end

-- Injects a widget's co-located <name>.css (in-header) and/or <name>.js (after-body)
function U.inject_widget(doc, name, script_dir, opts)
    opts = opts or {}
    local dir = resolve_caller_dir(script_dir)
    if opts.shared then inject_shared_utils(doc, dir) end

    local css_path = dir .. name .. ".css"
    local js_path  = dir .. name .. ".js"

    local has_css = io.open(css_path, "r")
    if has_css then has_css:close() end
    local has_js = io.open(js_path, "r")
    if has_js then has_js:close() end

    if not has_css and not has_js then
        error(string.format("[%s] Error: No '%s.css' or '%s.js' found in '%s'", name, name, name, dir))
    end

    if opts.head or has_css then
        local head_parts = {}
        if opts.head then table.insert(head_parts, opts.head) end
        if has_css then
            table.insert(head_parts, "<style>\n" .. U.read_asset(css_path, name) .. "\n</style>")
        end
        U.inject_html(doc, "in-header", table.concat(head_parts, "\n"))
    end

    if opts.body_prefix or has_js then
        local body_parts = {}
        if opts.body_prefix then table.insert(body_parts, opts.body_prefix) end
        if has_js then
            table.insert(body_parts, "<script>\n" .. U.read_asset(js_path, name) .. "\n</script>")
        end
        U.inject_after_body(doc, table.concat(body_parts, "\n"))
    end
end

-- Percent-encodes URL query strings
function U.url_encode(str)
    return (str:gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

function U.cache_path(name)
    return CACHE_DIR and pandoc.path.join({CACHE_DIR, name})
end

local function read_file(path)
    if not path then return end
    local file, err, code = io.open(path, "rb")
    if not file then
        if code == 2 then return end
        error(err, 0)
    end
    local handle <close> = file
    return assert(handle:read("*a"))
end

local function write_file(path, content)
    pandoc.system.make_directory(pandoc.path.directory(path), true)
    local temp_path = path .. ".tmp"
    local file = assert(io.open(temp_path, "wb"))
    assert(file:write(content))
    assert(file:close())
    assert(os.rename(temp_path, path))
end

function U.read_cache(name)
    return read_file(U.cache_path(name))
end

function U.write_cache(name, content)
    write_file(U.cache_path(name), content)
end

local CATALOG_FAILURE_LIMIT = 3

-- Spaces requests and pauses an unavailable service for the current build.
function U.fetch_catalog(url, limits, state, decode, request)
    if (state.failures or 0) >= CATALOG_FAILURE_LIMIT then return end

    local ok, mime_or_error, body = pcall(request or pandoc.mediabag.fetch, url)
    local result, reason
    if ok then
        result, reason = decode(body, mime_or_error)
    else
        reason = tostring(mime_or_error)
    end

    local cooldown = (not ok and limits.failure_cooldown) or limits.cooldown
    if cooldown > 0 then pandoc.pipe("sleep", {tostring(cooldown)}, "") end

    state.failures = result and 0 or (state.failures or 0) + 1
    if state.failures == CATALOG_FAILURE_LIMIT then
        io.stderr:write(string.format("[%s] Warning: Pausing requests for this build after %d consecutive failures.\n",
            limits.service, CATALOG_FAILURE_LIMIT))
    end
    return result, reason
end

-- Fetches each missing or refreshable key at most once in the current build.
function U.update_catalog(keys, records, state, fetch_batch, tag, batch_size, needs_refresh)
    local pending = {}
    for _, key in ipairs(keys) do
        if not state.keys[key] and (not records[key] or (needs_refresh and needs_refresh(records[key]))) then
            pending[#pending + 1] = key
        end
    end

    local updated, attempted = {}, false
    for first = 1, #pending, batch_size do
        local last = math.min(first + batch_size - 1, #pending)
        local batch = { table.unpack(pending, first, last) }
        local found, reason = fetch_batch(batch)
        if not found and not reason then break end

        attempted = true
        for _, key in ipairs(batch) do
            state.keys[key] = true
            if found and found[key] and found[key] ~= records[key] then
                records[key] = found[key]
                updated[#updated + 1] = key
            end
        end
        if not found then
            io.stderr:write(string.format("[%s] Warning: Catalog lookup failed for %s: %s\n",
                tag, table.concat(batch, ", "), reason))
        end
    end
    return updated, attempted
end

-- Shares attempts and service failures across documents during a deployment.
function U.with_catalog_checks(catalog, update)
    local path = U.cache_path("../checked.json")
    local saved = read_file(path)
    local checked = saved and pandoc.json.decode(saved) or {}
    local state = checked[catalog] or {keys = {}}
    checked[catalog] = state
    local result, attempted = update(state)
    if path and attempted then
        write_file(path, pandoc.json.encode(checked))
    end
    return result
end

return U
