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
    auto_type  = true,
    show_biblio = "hidden"
}

local PERSISTENT_DIR = os.getenv("PERSISTENT_DIR")
if PERSISTENT_DIR == "" then PERSISTENT_DIR = nil end

local CATALOG_BATCH_SIZE = 50
local INSPIRE_API = "https://inspirehep.net/api/literature"
local SIMBAD_URL = "https://simbad.cfa.harvard.edu/simbad"
local SKY_CUTOUT_API = "https://alasky.cds.unistra.fr/hips-image-services/hips2fits"
local SKY_CUTOUT_QUERY = "?hips=CDS%2FP%2FDSS2%2Fcolor&width=480&height=240&projection=TAN&fov=0.25&format=jpg"
local THUMBNAIL_DIR = "thumbnails"
local SIMBAD_FIELD_ORDER = {
    "main_id", "names", "url", "otype", "object_type",
    "ra_deg", "dec_deg", "redshift", "distance", "distance_unit", "update_date"
}

local BIBLIO_ATTRIBUTES = { expanded = " open", collapsed = "", hidden = " hidden" }

local has_dynamic_table = false
local has_table_math = false
local inspire_keys = {}
local inspire_keys_seen = {}
local table_bibliographies = {}
local simbad_names = {}

-- Percent-encodes URL query strings
local function url_encode(str)
    return (str:gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

-- Splits bare INSPIRE keys separated by commas or semicolons.
local function split_citation_keys(raw)
    local keys = {}
    for token in (raw or ""):gmatch("[^,;]+") do
        local key = U.trim(token)
        if key ~= "" then table.insert(keys, key) end
    end
    return keys
end

-- Records unique INSPIRE citation keys in initial CSV row order
local function register_inspire_key(key)
    if not inspire_keys_seen[key] then
        inspire_keys_seen[key] = true
        table.insert(inspire_keys, key)
    end
end

-- Indexes BibTeX entries by citation key using balanced-brace matching
local function index_bibtex_entries(raw_bib, entries_by_key)
    local pos, len = 1, #raw_bib
    while pos <= len do
        local start_idx, end_idx = raw_bib:find("@[%w_%-]+%s*%b{}", pos)
        if not start_idx then break end

        local entry_text = U.trim(raw_bib:sub(start_idx, end_idx))
        local entry_key = entry_text:match("^@[%w_%-]+%s*{%s*([^,%s]+)%s*,")
        if entry_key then
            entries_by_key[entry_key] = entry_text
        end
        pos = end_idx + 1
    end
end

-- Reads a file from the workflow's build directory.
local function read_build_file(name)
    if not PERSISTENT_DIR then return end
    local path = pandoc.path.join({ PERSISTENT_DIR, name })
    local file, err, code = io.open(path, "rb")
    if not file then
        if code == 2 then return end
        error(err, 0)
    end
    local handle <close> = file
    return assert(handle:read("*a"))
end

-- Replaces a saved catalog after the complete file has been written.
local function write_build_file(name, content)
    local path = pandoc.path.join({ PERSISTENT_DIR, name })
    local temp_path = path .. ".tmp"
    local file = assert(io.open(temp_path, "wb"))
    assert(file:write(content))
    assert(file:close())
    assert(os.rename(temp_path, path))
end

-- Fetches each missing or refreshable key at most once in the current build.
local function update_catalog(keys, records, checked, fetch_batch, needs_refresh)
    local pending = {}
    for _, key in ipairs(keys) do
        if not checked[key] and (not records[key] or (needs_refresh and needs_refresh(records[key]))) then
            pending[#pending + 1] = key
            checked[key] = true
        end
    end

    local updated = {}
    for first = 1, #pending, CATALOG_BATCH_SIZE do
        local last = math.min(first + CATALOG_BATCH_SIZE - 1, #pending)
        local batch = { table.unpack(pending, first, last) }
        local found = fetch_batch(batch)
        if found then
            for _, key in ipairs(batch) do
                if found[key] and found[key] ~= records[key] then
                    records[key] = found[key]
                    updated[#updated + 1] = key
                end
            end
        else
            io.stderr:write(string.format("[%s] Warning: Catalog lookup failed for %s.\n", TAG, table.concat(batch, ", ")))
        end
    end
    return updated, #pending > 0
end

-- Identifies cached preprints that may have acquired journal details.
local function is_preprint(entry)
    local references = pandoc.read(entry, "bibtex").meta.references
    local ref = references and references[1]
    if not ref then return false end

    local venue = ref["container-title"] and pandoc.utils.stringify(ref["container-title"]):lower() or ""
    if venue:match("^arxiv") then return true end
    if venue ~= "" then return false end

    local kind = ref.type and pandoc.utils.stringify(ref.type)
    local url = ref.URL and pandoc.utils.stringify(ref.URL):lower() or ""
    return kind == "article-journal" or url:match("^https?://arxiv%.org/") ~= nil
        or entry:lower():match('archiveprefix%s*=%s*[{"]?%s*arxiv') ~= nil
end

-- Retrieves a batch in BibTeX so the existing citation renderer can use it directly.
local function fetch_inspire_batch(keys)
    local terms = {}
    for _, key in ipairs(keys) do
        terms[#terms + 1] = 'texkey:"' .. key .. '"'
    end
    local url = INSPIRE_API .. "?q=" .. url_encode(table.concat(terms, " OR "))
        .. "&size=" .. tostring(#keys) .. "&format=bibtex"
    local ok, _, body = pcall(pandoc.mediabag.fetch, url)
    if not ok or not body or not body:match("@%w+%s*{") then return end

    local records = {}
    index_bibtex_entries(body, records)
    return records
end

local function load_inspire_entries(keys, checked)
    local records = {}
    local saved = read_build_file("inspire.bib")
    if saved then index_bibtex_entries(saved, records) end

    local updated, attempted = update_catalog(keys, records, checked, fetch_inspire_batch, is_preprint)
    if PERSISTENT_DIR and #updated > 0 then
        local keys_in_order, entries = {}, {}
        for key in pairs(records) do keys_in_order[#keys_in_order + 1] = key end
        table.sort(keys_in_order)
        for _, key in ipairs(keys_in_order) do entries[#entries + 1] = records[key] end
        write_build_file("inspire.bib", table.concat(entries, "\n\n") .. "\n")
    end
    return records, attempted
end

-- Saves a survey cutout when a SIMBAD object first enters the cache.
local function save_simbad_thumbnail(oid, object)
    if not PERSISTENT_DIR or type(object.ra_deg) ~= "number" or type(object.dec_deg) ~= "number" then return end
    local name = THUMBNAIL_DIR .. "/" .. oid .. ".jpg"
    if pandoc.path.exists(pandoc.path.join({ PERSISTENT_DIR, name }), "file") then return end

    local query = SKY_CUTOUT_QUERY .. string.format("&ra=%.10f&dec=%.10f", object.ra_deg, object.dec_deg)
    local ok, _, jpeg = pcall(pandoc.mediabag.fetch, SKY_CUTOUT_API .. query)
    if not ok or not jpeg or jpeg:sub(1, 3) ~= string.char(255, 216, 255) then
        io.stderr:write(string.format("[%s] Warning: Could not download the sky thumbnail for %s.\n", TAG, object.main_id))
        return
    end

    pandoc.system.make_directory(pandoc.path.join({ PERSISTENT_DIR, THUMBNAIL_DIR }), true)
    write_build_file(name, jpeg)
end

-- Queries exact catalog identifiers and their NAME aliases in a single TAP batch.
local function fetch_simbad_batch(names, objects)
    local identifiers, labels = {}, {}
    for _, name in ipairs(names) do
        local aliases = { name }
        if not name:match("^NAME ") then aliases[#aliases + 1] = "NAME " .. name end
        for _, alias in ipairs(aliases) do
            if not labels[alias] then
                labels[alias] = {}
                identifiers[#identifiers + 1] = "'" .. alias:gsub("'", "''") .. "'"
            end
            table.insert(labels[alias], name)
        end
    end

    local query = [[SELECT i.id, b.oid, b.main_id, b.otype, b.ra, b.dec, b.rvz_redshift,
                            t.description, b.update_date, d.dist, d.unit, d.mespos AS distance_position
                     FROM ident AS i JOIN basic AS b ON i.oidref = b.oid
                     LEFT JOIN otypedef AS t ON b.otype = t.otype
                     LEFT JOIN mesDistance AS d ON b.oid = d.oidref AND d.dist IS NOT NULL AND d.unit <> ''
                     WHERE i.id IN (]] .. table.concat(identifiers, ", ") .. ") ORDER BY distance_position"
    local url = SIMBAD_URL .. "/sim-tap/sync?REQUEST=doQuery&LANG=ADQL&FORMAT=json&QUERY=" .. url_encode(query)
    local ok, _, body = pcall(pandoc.mediabag.fetch, url)
    if not ok or not body then return end
    local decoded, result = pcall(pandoc.json.decode, body)
    if not decoded or type(result) ~= "table" or type(result.data) ~= "table" then return end

    local matches, ambiguous, fetched = {}, {}, {}
    for _, row in ipairs(result.data) do
        local oid, main_id = math.tointeger(row[2]), row[3]
        if labels[row[1]] and oid and type(main_id) == "string" and main_id:find("%S") then
            local key = tostring(oid)
            if not objects[key] and not fetched[key] then
                fetched[key] = {
                    main_id = main_id,
                    names = {},
                    url = SIMBAD_URL .. "/sim-id?Ident=" .. url_encode(main_id),
                    otype = row[4],
                    object_type = row[8],
                    ra_deg = row[5],
                    dec_deg = row[6],
                    redshift = row[7],
                    distance = row[10],
                    distance_unit = type(row[11]) == "string" and U.trim(row[11]) or row[11],
                    update_date = row[9]
                }
            end
            for _, name in ipairs(labels[row[1]]) do
                if matches[name] and matches[name] ~= key then ambiguous[name] = true end
                matches[name] = key
            end
        end
    end
    for name, oid in pairs(matches) do
        if ambiguous[name] then
            matches[name] = nil
        else
            if not objects[oid] then
                objects[oid] = fetched[oid]
                save_simbad_thumbnail(oid, objects[oid])
            end
        end
    end
    return matches
end

-- Groups the names used on this page under their SIMBAD objects.
local function group_simbad_objects(names, by_name, objects)
    local page_objects = {}
    for _, name in ipairs(names) do
        local oid = by_name[name]
        if oid then
            local object = page_objects[oid]
            if not object then
                object = {}
                for key, value in pairs(objects[oid]) do object[key] = value end
                local thumbnail = THUMBNAIL_DIR .. "/" .. oid .. ".jpg"
                if PERSISTENT_DIR and pandoc.path.exists(pandoc.path.join({ PERSISTENT_DIR, thumbnail }), "file") then
                    object.thumbnail = pandoc.path.join({ quarto.project.offset, "persistent", thumbnail }):gsub("\\", "/")
                end
                object.names = {}
                page_objects[oid] = object
            end
            table.insert(object.names, name)
        end
    end
    return page_objects
end

-- Writes each record's fields in the same order.
local function write_simbad_objects(objects)
    local sort_fields = [[
        to_entries | sort_by(.key) | map(.value |= (
            to_entries | sort_by(.key as $key | ($fields | index($key) // length), .key) | from_entries
        )) | from_entries
    ]]
    local args = {"--argjson", "fields", pandoc.json.encode(SIMBAD_FIELD_ORDER), sort_fields}
    write_build_file("simbad.json", pandoc.pipe("jq", args, pandoc.json.encode(objects)))
end

local function load_simbad_objects(names, checked)
    local saved = read_build_file("simbad.json")
    local objects = saved and pandoc.json.decode(saved) or {}
    local by_name = {}
    for oid, object in pairs(objects) do
        if type(object.names) ~= "table" then
            error("[" .. TAG .. "] The SIMBAD cache uses the old format. "
                .. "Delete persistent/simbad.json from gh-pages and deploy again.", 0)
        end
        for _, name in ipairs(object.names) do by_name[name] = oid end
    end

    local updated, attempted = update_catalog(names, by_name, checked, function(batch)
        return fetch_simbad_batch(batch, objects)
    end)
    for _, name in ipairs(updated) do
        table.insert(objects[by_name[name]].names, name)
    end
    if PERSISTENT_DIR and #updated > 0 then write_simbad_objects(objects) end
    return group_simbad_objects(names, by_name, objects), attempted
end

local function render_citations(table_data, entries, meta, index)
    local records, keys_by_id = {}, {}
    local prefix = "dynamic-table-" .. index .. "-"
    for _, key in ipairs(table_data.keys) do
        if entries[key] then
            table.insert(records, entries[key])
            keys_by_id[prefix .. key] = key
        end
    end
    if #records == 0 then return {} end

    local references = pandoc.read(table.concat(records, "\n\n"), "bibtex").meta.references
    for _, reference in ipairs(references) do
        reference.id = prefix .. pandoc.utils.stringify(reference.id)
    end

    local cells = pandoc.Blocks{}
    for _, cell in ipairs(table_data.cells) do
        local inlines = pandoc.Inlines{}
        for i, key in ipairs(cell.keys) do
            if i > 1 then inlines:extend({pandoc.Str(","), pandoc.Space()}) end
            local label = pandoc.Str(key)
            local id = prefix .. key
            inlines:insert(keys_by_id[id] and pandoc.Cite({label}, {pandoc.Citation(id, "NormalCitation")}) or label)
        end
        cells:insert(pandoc.Div({pandoc.Plain(inlines)}, pandoc.Attr("", {}, {
            ["data-citation-cell"] = cell.id
        })))
    end

    local table_doc = pandoc.utils.citeproc(pandoc.Pandoc(cells, {
        references = references,
        ["link-citations"] = true,
        csl = meta.csl,
        lang = meta.lang,
        ["link-bibliography"] = meta["link-bibliography"]
    }))

    local bibliography, bibliography_index = table_doc.blocks:find_if(function(block)
        return block.t == "Div" and block.identifier == "refs"
    end)
    if not bibliography then return {} end
    table_doc.blocks:remove(bibliography_index)
    bibliography.identifier = ""

    -- Preserve citeproc's links and citation metadata while displaying only the key.
    table_doc = table_doc:walk({Cite = function(cite)
        local id = cite.citations[1].id
        local label = pandoc.Str(keys_by_id[id])
        local target
        cite:walk({Link = function(link)
            if link.target == "#ref-" .. id then target = link end
        end})
        if not target then return label end
        target.content = {label}
        target.attributes["data-tippy-popperoptions"] = '{"strategy":"fixed"}'
        cite.content = {target}
        return cite
    end})

    -- Quarto scans these links at page load. Tabulator moves the same nodes into cells.
    -- The raw HTML keeps this table's citations out of the main document's citeproc pass.
    return pandoc.RawBlock("html", table.concat({
        '<details class="dynamic-table-refs quarto-appendix-contents"' .. BIBLIO_ATTRIBUTES[table_data.show_biblio] .. '>',
        '<summary class="fw-semibold py-2">Table references</summary>',
        pandoc.write(pandoc.Pandoc({bibliography}), "html"),
        '<div class="dynamic-table-citations" hidden>',
        pandoc.write(pandoc.Pandoc(table_doc.blocks), "html"),
        '</div>',
        '</details>'
    }, "\n"))
end

-- Reports a malformed CSV record at its source line
local function csv_error(src, line, message)
    error(string.format("[%s] %s:%d: %s", TAG, src, line, message), 0)
end

-- Yields CSV records and their starting lines, including multiline quoted fields
local function csv_records(file, src)
    local lines = file:lines()
    local line_number = 0
    local function read_line()
        local line = lines()
        if line == nil then return end
        line_number = line_number + 1
        return (line:gsub("\r$", ""))
    end

    local function read_quoted_field(line, pos)
        local chunks, start_line = {}, line_number
        while true do
            local quote = line:find('"', pos, true)
            if not quote then
                chunks[#chunks + 1] = line:sub(pos) .. "\n"
                line = read_line()
                if not line then csv_error(src, start_line, "unterminated quoted field") end
                pos = 1
            elseif line:sub(quote + 1, quote + 1) == '"' then
                chunks[#chunks + 1] = line:sub(pos, quote)
                pos = quote + 2
            else
                chunks[#chunks + 1] = line:sub(pos, quote - 1)
                pos = line:match("^[ \t]*()", quote + 1)
                if pos <= #line and line:sub(pos, pos) ~= "," then
                    csv_error(src, line_number, "expected a comma or end of record after the closing quote")
                end
                return table.concat(chunks), line, pos
            end
        end
    end

    return function()
        local line
        repeat line = read_line() until not line or line:match("%S")
        if not line then return end

        local fields, pos, start_line = {}, 1, line_number
        while true do
            local value
            local quoted_start = line:match('^[ \t]*"()', pos)
            if quoted_start then
                value, line, pos = read_quoted_field(line, quoted_start)
            else
                local comma = line:find(",", pos, true) or #line + 1
                value = line:sub(pos, comma - 1)
                if value:find('"', 1, true) then
                    csv_error(src, line_number, "unexpected double quote in an unquoted field")
                end
                value = U.trim(value)
                pos = comma
            end
            fields[#fields + 1] = value
            if pos > #line then return fields, start_line end
            pos = pos + 1
        end
    end
end

-- Infers numeric vs string column type from non-empty cell values
local function auto_detect_column_type(rows, col_index)
    local has_numeric = false
    for _, r in ipairs(rows) do
        local val = U.trim(r["col_" .. tostring(col_index - 1)] or "")
        if val ~= "" then
            if not tonumber(val) then return "string" end
            has_numeric = true
        end
    end
    return has_numeric and "number" or "string"
end

-- Parses named dropdown choices and their alternative match values
local function parse_dropdown_choices(body, line)
    local choices = {}
    local function invalid()
        error(string.format("[%s] Expected dropdown(Label: value | alternative, ...) in '%s'", TAG, line), 0)
    end
    for choice in (body .. ","):gmatch("(.-),") do
        local label, raw_values = choice:match("^(.-):(.*)$")
        label = U.trim(label)
        if label == "" then invalid() end
        local values = {}
        for raw in (raw_values .. "|"):gmatch("(.-)|") do
            local value = U.trim(raw)
            if value == "" then invalid() end
            values[#values + 1] = value
        end
        choices[#choices + 1] = { label = label, values = values }
    end
    return choices
end

-- Parses per-column directives (header, unit conversions, dropdown choices, and formatting tags)
local function parse_column_rule(line)
    local col_idx = tonumber(line:match("^col%a*%s+(%d+)"))
    if not col_idx then return nil end
    local body = U.trim(line:match(":%s*(.*)$") or "")
    local rule = { index = col_idx }

    -- A quoted header can contain commas. Remove its entire option before splitting tags.
    local first, last, header = body:find('header%s*=%s*(%b"")%s*,?')
    if not first then
        first, last, header = body:find("header%s*=%s*(%b'')%s*,?")
    end
    if not first then
        first, last, header = body:find("header%s*=%s*([^,]*),?")
    end
    if first then
        local title = U.strip_quotes(U.trim(header))
        if title ~= "" then rule.header = title end
        body = body:sub(1, first - 1) .. body:sub(last + 1)
    end

    -- Extract unit conversion map
    local units_str = body:match("units%((.-)%)")
    if units_str then
        local map, units = {}, {}
        for pair in units_str:gmatch("[^,]+") do
            local u, f = pair:match("^%s*(.-)%s*:%s*([%d%.eE%-%+]+)%s*$")
            if u and f then map[u] = tonumber(f); table.insert(units, u) end
        end
        rule.units = units
        rule.map = map
        rule.type = "number"
        body = body:gsub("units%((.-)%)", "")
    end

    local dropdown_start, dropdown_end, dropdown = body:find("%f[%w]dropdown%s*(%b())")
    if dropdown then
        rule.dropdown = parse_dropdown_choices(dropdown:sub(2, -2), line)
        body = body:sub(1, dropdown_start - 1) .. body:sub(dropdown_end + 1)
    end
    if body:find("%f[%w]dropdown%s*%(") then
        error(string.format("[%s] Invalid dropdown configuration in '%s'", TAG, line), 0)
    end

    for tag in body:gmatch("[^,]+") do
        tag = U.trim(tag)
        if tag == "unsortable" then
            rule.sortable = false
        elseif tag == "sortable" then
            rule.sortable = true
        elseif tag == "dropdown" then
            rule.dropdown = rule.dropdown or true
        elseif tag == "string" then
            rule.type = "string"
        elseif tag == "number" then
            rule.type = "number"
        elseif tag == "latex" then
            rule.latex = true
        elseif tag == "latexnum" then
            rule.latexnum = true
            rule.latex = true
            rule.type = "number"
        elseif tag == "inspire" or tag == "simbad" then
            rule[tag] = true
            rule.type = "string"
        end
    end

    return rule
end

-- Creates default table configuration options
local function default_table_options()
    return {
        searchable  = DEFAULTS.searchable,
        per_page    = DEFAULTS.per_page,
        sortable    = DEFAULTS.sortable,
        show_biblio = DEFAULTS.show_biblio
    }
end

-- Applies a key-value option to a table options object
local function apply_table_option(opts, key, val)
    key = U.trim(key):lower()
    val = U.trim(val)
    if val == "" then return end
    if key == "src" then opts.src = val
    elseif key == "searchable" then opts.searchable = val ~= "false"
    elseif key == "per-page" then opts.per_page = tonumber(val:match("^[+-]?%d+"))
    elseif key == "sortable" then opts.sortable = val ~= "false"
    elseif key == "show-biblio" then
        if not BIBLIO_ATTRIBUTES[val] then
            error(string.format("[%s] show-biblio must be 'expanded', 'collapsed', or 'hidden'", TAG), 0)
        end
        opts.show_biblio = val
    end
end

-- Builds the HTML mount container and optional bibliography placeholder for a CSV table
local function render_table(opts, columns_meta)
    local file <close> = U.open_data_file(opts.src, SCRIPT_DIR)
    if not file then
        error(string.format("[%s] Error: Cannot open CSV file at '%s'. Check file path.", TAG, opts.src))
    end

    local records = csv_records(file, opts.src)
    local headers = records()
    if not headers then return nil end

    local rows = {}
    for fields, line in records do
        if #fields ~= #headers then
            csv_error(opts.src, line, string.format("expected %d fields from the header, found %d", #headers, #fields))
        end
        local row = {id = #rows}
        for j, value in ipairs(fields) do
            row["col_" .. tostring(j - 1)] = value
        end
        rows[#rows + 1] = row
    end

    has_dynamic_table = true

    local meta_by_index = {}
    for _, m in ipairs(columns_meta or {}) do meta_by_index[m.index] = m end

    -- Resolve column types and collect catalog identifiers
    local inspire_fields = {}
    local final_columns_meta = {}
    for j = 1, #headers do
        local idx = j - 1
        local col_rule = meta_by_index[idx] or { index = idx }

        if not col_rule.type and DEFAULTS.auto_type then
            col_rule.type = auto_detect_column_type(rows, j)
        end

        has_table_math = has_table_math or col_rule.latex == true

        local field = "col_" .. tostring(idx)
        if col_rule.inspire then
            table.insert(inspire_fields, field)
        elseif col_rule.simbad then
            for _, row in ipairs(rows) do
                local name = row[field]
                if name:find("%S") then simbad_names[name] = true end
            end
        end

        table.insert(final_columns_meta, col_rule)
    end

    local html = string.format(
        '<div class="tabulator-container-wrap" data-headers="%s" data-rows="%s" data-columns="%s" data-searchable="%s" data-perpage="%s" data-sortable="%s"></div>',
        U.html_escape(pandoc.json.encode(headers)),
        U.html_escape(pandoc.json.encode(rows)),
        U.html_escape(pandoc.json.encode(final_columns_meta)),
        tostring(opts.searchable),
        tostring(opts.per_page),
        tostring(opts.sortable)
    )

    local table_block = pandoc.RawBlock("html", html)
    if #inspire_fields == 0 then return table_block end

    local keys, seen, cells = {}, {}, {}
    for row_index, row in ipairs(rows) do
        for _, field in ipairs(inspire_fields) do
            local cell_keys = split_citation_keys(row[field])
            if #cell_keys > 0 then
                table.insert(cells, {id = (row_index - 1) .. "-" .. field, keys = cell_keys})
            end
            for _, key in ipairs(cell_keys) do
                if not seen[key] and key:match("^[^%s@%[%]]+$") then
                    seen[key] = true
                    table.insert(keys, key)
                    register_inspire_key(key)
                end
            end
        end
    end
    if #keys == 0 then return table_block end

    table.insert(table_bibliographies, {keys = keys, cells = cells, show_biblio = opts.show_biblio})
    local marker = pandoc.Div({}, pandoc.Attr("", {}, {["dynamic-table-bibliography"] = tostring(#table_bibliographies)}))
    return {table_block, marker}
end

-- Pandoc filter hook for shorthand '!dynamic-table: path.csv' paragraphs
function Para(p)
    local src = U.directive(p, "dynamic-table")
    if not src then return nil end
    local opts = default_table_options()
    opts.src = src
    return render_table(opts, {})
end

-- Pandoc filter hook for literal table configuration blocks.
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

-- Renders each table bibliography independently, then injects the shared client assets.
function Pandoc(doc)
    if not has_dynamic_table then return doc end

    local has_sources = next(simbad_names) ~= nil
    local saved_checked = (#inspire_keys > 0 or has_sources) and read_build_file("checked.json")
    local checked = saved_checked and pandoc.json.decode(saved_checked) or {inspire = {}, simbad = {}}
    local inspire_attempted, simbad_attempted
    if #table_bibliographies > 0 then
        local entries
        entries, inspire_attempted = load_inspire_entries(inspire_keys, checked.inspire)
        local meta = doc.meta
        -- Request Pandoc's citation styles for bibliographies emitted as raw HTML.
        if next(entries) and meta["csl-css"] == nil then meta["csl-css"] = true end
        doc = doc:walk({
            Div = function(div)
                local index = tonumber(div.attributes["dynamic-table-bibliography"])
                if index and table_bibliographies[index] then
                    return render_citations(table_bibliographies[index], entries, meta, index)
                end
            end
        })
        table_bibliographies = {}
        inspire_keys = {}
        inspire_keys_seen = {}
    end

    local body_prefix = '<script src="https://unpkg.com/tabulator-tables@5.5.2/dist/js/tabulator.min.js"></script>'
    if has_sources then
        local names = {}
        for name in pairs(simbad_names) do names[#names + 1] = name end
        table.sort(names)
        local objects
        objects, simbad_attempted = load_simbad_objects(names, checked.simbad)
        if next(objects) then
            local json = pandoc.json.encode(objects):gsub("<", "\\u003c")
            body_prefix = body_prefix .. '\n<script type="application/json" id="dynamic-table-simbad-objects">'
                .. json .. '</script>'
        end
        simbad_names = {}
    end
    if PERSISTENT_DIR and (inspire_attempted or simbad_attempted) then
        write_build_file("checked.json", pandoc.json.encode(checked))
    end

    if has_table_math then U.ensure_quarto_math(doc) end
    U.inject_widget(doc, "dynamic-tables", SCRIPT_DIR, {
        shared = true,
        head = '<link rel="stylesheet" href="https://unpkg.com/tabulator-tables@5.5.2/dist/css/tabulator.min.css">',
        body_prefix = body_prefix
    })
    has_dynamic_table = false
    has_table_math = false
    return doc
end
