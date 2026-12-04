-- =============================================================================
-- Shared Quarto Utilities
-- =============================================================================

local U = {}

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
function U.open_data_file(src, script_dir)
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

return U
