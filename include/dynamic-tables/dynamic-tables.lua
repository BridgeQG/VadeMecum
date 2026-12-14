-- =============================================================================
-- Dynamic Tables Lua Filter
-- =============================================================================

local TAG = "dynamic-tables.lua"
local SCRIPT_DIR = (PANDOC_SCRIPT_FILE and PANDOC_SCRIPT_FILE:match("(.*[/\\])")) or ""

local U
do
    local orig_path = package.path
    package.path = SCRIPT_DIR .. "../?.lua;" .. orig_path
    local ok, mod = pcall(require, "shared-utils")
    package.path = orig_path
    if not ok then
        error(string.format("[%s] Error: Required module 'shared-utils.lua' not found: %s", TAG, tostring(mod)))
    end
    U = mod
end

local DEFAULTS = {
    searchable = true,
    sortable   = true,
    per_page   = 15,
    dec_range = {0.01, 100}
}
local SEPARATOR_ARGUMENT = [[%s*sep%s*:%s*(["'])(.-)%1%s*]]

local has_dynamic_table = false
local has_table_math = false

-- Splits list inputs before applying a value transformation.
local function split_entries(raw, separator)
    local entries, pos = pandoc.List{}, 1
    repeat
        local first, last = raw:find(separator, pos, true)
        local entry = U.trim(raw:sub(pos, first and first - 1 or #raw))
        if entry ~= "" then entries:insert(entry) end
        pos = last and last + 1
    until not pos
    return entries
end

-- Parses named filter choices and their alternative match values.
local function parse_filter_choices(body, line)
    local choices = {}
    local message = string.format("[%s] Expected filter(Label: value | alternative, ...) in '%s'", TAG, line)
    for choice in (body .. ","):gmatch("(.-),") do
        local label, raw_values = choice:match("^(.-):(.*)$")
        label = U.trim(label)
        assert(label ~= "", message)
        local values = {}
        for raw in (raw_values .. "|"):gmatch("(.-)|") do
            local value = U.trim(raw)
            assert(value ~= "", message)
            values[#values + 1] = value
        end
        choices[#choices + 1] = { label = label, values = values }
    end
    return choices
end

-- Validates the bounds for ordinary decimal notation.
local function parse_dec_range(value)
    local lower, upper = value:match("^%[([^,]+),([^,]+)%]$")
    lower, upper = tonumber(lower), tonumber(upper)
    assert(lower and upper and lower >= 0 and lower < upper and upper < math.huge,
        string.format("[%s] Expected dec-range: [min, max] with finite 0 <= min < max (got '%s')", TAG, value))
    return {lower, upper}
end

local function read_quoted(input)
    local quote = input:sub(1, 1)
    if quote == '"' or quote == "'" then return input:match("^(%b" .. quote .. quote .. ")()") end
end

-- Reads display arguments without splitting templates or ranges at their commas.
local function read_display_args(input, line)
    local args = {}
    local message = string.format("[%s] Expected display(dec: \"...\", sci: \"...\", dec-range: [min, max]) in '%s'", TAG, line)
    repeat
        local key, start = input:match("^%s*([%w%-]+)%s*:%s*()")
        assert(key and not args[key], message)
        input = input:sub(start)
        local value, finish
        if key == "dec-range" then
            value, finish = input:match("^(%b[])()")
            assert(value, message)
            args[key] = parse_dec_range(value)
        else
            value, finish = read_quoted(input)
            assert((key == "dec" or key == "sci") and value, message)
            args[key] = U.strip_quotes(value)
        end
        local delimiter, rest = input:sub(finish):match("^%s*([,)])(.*)$")
        assert(delimiter, message)
        if delimiter == ")" then return args, U.trim(rest) end
        input = rest
    until false
end

-- Reads one column option, keeping quoted text and parenthesized arguments intact.
local function next_column_option(body, line)
    local key, rest = body:match("^([%w_]+)%s*(.*)$")
    if not key then return end

    local args
    if rest:sub(1, 1) == "(" then
        local finish
        if key == "display" then
            args, rest = read_display_args(rest:sub(2), line)
        else
            if key == "value" then
                local _, _, end_of_args = rest:match("^%(" .. SEPARATOR_ARGUMENT .. "%)()")
                finish = end_of_args
            end
            if not finish then
                local _, end_of_args = rest:match("^(%b())()")
                finish = end_of_args
            end
            if not finish then return key end
            args = rest:sub(2, finish - 2)
            rest = U.trim(rest:sub(finish))
        end
    end

    local input = rest:match("^=%s*(.*)$")
    if not input then return key, args, nil, rest end

    local quote = input:sub(1, 1)
    if quote == '"' or quote == "'" then
        local quoted, finish = read_quoted(input)
        if quoted then return key, args, quoted:sub(2, -2), input:sub(finish), true end
        return key
    end

    local depth = 0
    for pos, char in input:gmatch("()([(),])") do
        if char == "," and depth == 0 then
            return key, args, U.trim(input:sub(1, pos - 1)), input:sub(pos)
        elseif char == "(" then
            depth = depth + 1
        elseif char == ")" then
            depth = depth - 1
        end
    end
    return key, args, U.trim(input), ""
end

local function parse_column_rule(line)
    local col_idx = tonumber(line:match("^col%a*%s+(%d+)"))
    if not col_idx then return nil end
    local body = U.trim(line:match(":%s*(.*)$") or "")
    local rule = { index = col_idx }

    while body ~= "" do
        local key, args, value, rest, quoted = next_column_option(body, line)
        assert(rest and (rest == "" or rest:match("^%s*,")),
            string.format("[%s] Invalid column option in '%s'", TAG, line))
        body = U.trim((rest:gsub("^%s*,", "")))
        if key == "value" then
            local separator
            if args then
                local _, argument = args:match("^" .. SEPARATOR_ARGUMENT .. "$")
                separator = argument
                assert(separator and separator ~= "",
                    string.format("[%s] Expected value(sep: \"...\") in '%s'", TAG, line))
            end
            assert((value and value ~= "") or (separator and value == nil),
                string.format("[%s] Expected value=... or value(sep: \"...\") in '%s'", TAG, line))
            rule.value = value
            rule.value_is_text = quoted
            rule.value_separator = separator
        elseif key == "display" then
            assert(not rule.display and not (args and value ~= nil),
                string.format("[%s] Use either display=\"...\" or display(...) once in '%s'", TAG, line))
            assert(args or quoted, string.format("[%s] Expected display=\"...\" or display(...) in '%s'", TAG, line))
            rule.display = args or {template = value}
        elseif key == "header" then
            assert(value and not args, string.format("[%s] Expected header=... in '%s'", TAG, line))
            rule.header = value
        elseif key == "units" then
            assert(args and value == nil,
                string.format("[%s] Expected units(Unit: factor, ...) in '%s'", TAG, line))
            local units = {}
            for pair in (args .. ","):gmatch("(.-),") do
                local label, factor = pair:match("^(.-):(.*)$")
                label = U.trim(label)
                factor = tonumber(factor)
                assert(label ~= "" and factor and factor > 0 and factor < math.huge,
                    string.format("[%s] Expected a unit label and a finite positive factor for '%s' in '%s'",
                        TAG, U.trim(pair), line))
                table.insert(units, {label = label, factor = factor})
            end
            rule.units = units
        elseif key == "filter" then
            assert(value == nil, string.format("[%s] Expected filter or filter(Label: value, ...) in '%s'", TAG, line))
            rule.filter = args and parse_filter_choices(args, line) or true
        elseif key == "sortable" then
            assert(not args and not quoted and (value == "true" or value == "false"),
                string.format("[%s] Expected sortable=true or sortable=false in '%s'", TAG, line))
            rule.sortable = value == "true"
        elseif key == "string" or key == "number" then
            assert(value == nil and not args, string.format("[%s] Use bare %s in '%s'", TAG, key, line))
            rule.type = key
        else
            assert(false, string.format("[%s] Unknown column option '%s' in '%s'", TAG, key, line))
        end
    end

    return rule
end

local function default_table_options()
    return {
        searchable  = DEFAULTS.searchable,
        per_page    = DEFAULTS.per_page,
        sortable    = DEFAULTS.sortable,
        dec_range   = DEFAULTS.dec_range
    }
end

local function apply_table_option(opts, key, val)
    key = U.trim(key):lower()
    val = U.trim(val)
    if val == "" and key ~= "header-row" then return end
    if key == "src" then opts.src = val
    elseif key == "delimiter" or key == "comment" or key == "header-row" then opts[key] = val
    elseif key == "searchable" then opts.searchable = val ~= "false"
    elseif key == "per-page" then opts.per_page = tonumber(val:match("^[+-]?%d+"))
    elseif key == "sortable" then opts.sortable = val ~= "false"
    elseif key == "dec-range" then opts.dec_range = parse_dec_range(val)
    end
end

-- Reads inline Markdown from a value template before Quarto processes the document.
local function read_inline_markdown(value, context)
    local blocks = pandoc.read(value, "markdown").blocks
    if #blocks == 0 then return pandoc.Inlines{}, false end
    assert(#blocks == 1 and (blocks[1].t == "Para" or blocks[1].t == "Plain"),
        context .. " value must produce inline Markdown")
    local inlines = blocks[1].content
    for _, inline in ipairs(inlines) do
        if inline.t ~= "Str" and inline.t ~= "Space" and inline.t ~= "SoftBreak" then
            return inlines, true
        end
    end
    return inlines, false
end

-- Builds the table container and the entries that need document rendering.
local function render_table(opts, columns_meta)
    local records, file <close> = U.open_data_records(opts, SCRIPT_DIR, TAG, true)
    local headers, rows = nil, pandoc.List{}
    for fields, _, is_header in records do
        if is_header then
            headers = fields
        else
            if not headers then
                headers = {}
                for j = 1, #fields do headers[j] = "c" .. (j - 1) end
            end
            rows:insert({id = #rows, fields = fields})
        end
    end
    if not headers then return end

    has_dynamic_table = true
    local rules, displays, columns, cells = {}, {}, {}, pandoc.Blocks{}
    for _, rule in ipairs(columns_meta) do
        assert(rule.index < #headers, string.format("[%s] %s: no source field for col %d", TAG, opts.src, rule.index))
        if rule.display then
            assert(not displays[rule.index],
                string.format("[%s] %s: use either display=\"...\" or display(...) once for col %d", TAG, opts.src, rule.index))
            displays[rule.index] = rule.display
        end
        rules[rule.index] = rule
    end

    for j = 1, #headers do
        local index = j - 1
        local context = string.format("[%s] %s: col %d", TAG, opts.src, index)
        local column = rules[index] or {index = index}
        local field = "col_" .. index
        local value, is_text, separator = column.value, column.value_is_text, column.value_separator
        local markdown_template = is_text and value:gsub("^(%[%-?@){input}(%])$", "%1{{input}}%2")
        local numeric, has_number = true, false
        column.field = field
        column.list = separator ~= nil
        headers[j] = column.header or headers[j]
        local display = displays[index]
        column.display = display
        column.math = display and (U.has_math(display.template) or U.has_math(display.dec) or U.has_math(display.sci))

        if value and not is_text then
            assert(column.type ~= "string", context .. " uses a numeric expression in a string column")
            column.formula = value
        end

        for _, row in ipairs(rows) do
            local raw = row.fields[j]
            local entries = separator and split_entries(raw, separator) or {raw}
            local rendered, any_markup = is_text and pandoc.Inlines{}, false
            for k, entry in ipairs(entries) do
                if is_text and entry ~= "" then
                    local input = entry
                    entry = (value:gsub("{input}", function() return input end))
                    entries[k] = entry
                    local literal = input:gsub("  +", function(spaces) return ("&#32;"):rep(#spaces) end)
                    local markdown = literal == input and markdown_template == value and entry
                        or markdown_template:gsub("{input}", function() return literal end)
                    local inlines, markup = read_inline_markdown(markdown, context)
                    any_markup = any_markup or markup
                    rendered:insert(pandoc.Span(inlines))
                end
                if U.trim(entry) ~= "" then
                    local number = tonumber(entry)
                    numeric = numeric and number ~= nil
                    has_number = has_number or number ~= nil
                end
                column.math = column.math or U.has_math(entry)
            end
            row[field] = separator and entries or entries[1]
            if any_markup then
                column.markup = true
                local attr = pandoc.Attr("", {}, {["data-table-cell"] = row.id .. "-" .. field})
                cells:insert(pandoc.Div({pandoc.Plain(rendered)}, attr))
            end
        end

        column.type = column.type or ((column.formula or (numeric and has_number)) and "number" or "string")
        assert(not column.markup or column.type == "string", context .. " uses inline Markdown in a numeric column")
        assert(not column.units or column.type == "number", context .. " requires a numeric column for units(...)")
        assert(not display or display.template or column.type == "number",
            context .. " requires a numeric column for display(...)")
        column.value, column.value_is_text, column.value_separator, column.header = nil, nil, nil, nil
        has_table_math = has_table_math or column.math or U.has_math(headers[j])
        columns[j] = column
    end

    for _, row in ipairs(rows) do row.fields = nil end
    local html = string.format(
        '<div class="tabulator-container-wrap" data-headers="%s" data-rows="%s" data-columns="%s" data-searchable="%s" data-perpage="%s" data-sortable="%s" data-dec-range="%s"></div>',
        U.html_escape(pandoc.json.encode(headers)),
        U.html_escape(pandoc.json.encode(rows)),
        U.html_escape(pandoc.json.encode(columns)),
        tostring(opts.searchable),
        tostring(opts.per_page),
        tostring(opts.sortable),
        U.html_escape(pandoc.json.encode(opts.dec_range))
    )

    local table_block = pandoc.RawBlock("html", html)
    if #cells == 0 then return table_block end

    local rendered_cells = pandoc.Div(cells, pandoc.Attr("", {"dynamic-table-rendered-cells"}, {hidden = "hidden"}))
    return {table_block, rendered_cells}
end

-- Reads the one-line table directive.
function Para(p)
    local src = U.directive(p, "dynamic-table")
    if not src then return nil end
    local opts = default_table_options()
    opts.src = src
    return render_table(opts, {})
end

-- Reads table and column options from a fenced block.
function CodeBlock(el)
    if not el.classes:includes("dynamic-table") then return nil end
    local opts = default_table_options()
    local columns_meta = {}

    for k, v in pairs(el.attributes) do
        apply_table_option(opts, k, v)
    end

    for _, line in ipairs(U.literal_lines(el.text)) do
        if not line:match("^#") then
            local key, val = line:match("^([%w_%-]+):%s*(.*)$")
            if key and val then
                apply_table_option(opts, key, val)
            elseif line:lower():match("^col") then
                local col_rule = parse_column_rule(line)
                if col_rule then table.insert(columns_meta, col_rule) end
            end
        end
    end

    return (opts.src and opts.src ~= "") and render_table(opts, columns_meta) or nil
end

-- Registers the table's client assets.
function Pandoc(doc)
    if not has_dynamic_table then return doc end

    if has_table_math then U.ensure_quarto_math(doc) end
    U.inject_widget(doc, "dynamic-tables", SCRIPT_DIR, {
        shared = true,
        head = '<link rel="stylesheet" href="https://unpkg.com/tabulator-tables@5.5.2/dist/css/tabulator.min.css">',
        body_prefix = '<script src="https://unpkg.com/tabulator-tables@5.5.2/dist/js/tabulator.min.js"></script>'
    })
    has_dynamic_table = false
    has_table_math = false
    return doc
end
