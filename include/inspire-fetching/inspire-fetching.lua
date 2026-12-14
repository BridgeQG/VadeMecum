-- =============================================================================
-- INSPIRE Fetching Lua Filter
-- =============================================================================

local SCRIPT_DIR = PANDOC_SCRIPT_FILE:match("(.*[/\\])") or ""
local U = dofile(SCRIPT_DIR .. "../shared-utils.lua")

local TAG = "inspire-fetching.lua"
local API_URL = "https://inspirehep.net/api/literature"
local CACHE_FILE = "inspire-fetching/references.bib"
local REQUEST_LIMITS = { service = "INSPIRE", batch_size = 50, cooldown = 1, failure_cooldown = 5 }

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

-- Retrieves a batch of citation records in BibTeX.
local function fetch_inspire_batch(keys, state)
    local terms = {}
    for _, key in ipairs(keys) do
        local escaped = key:gsub('[\\"]', '\\%0')
        terms[#terms + 1] = 'texkey:"' .. escaped .. '"'
    end
    local url = API_URL .. "?q=" .. U.url_encode(table.concat(terms, " OR "))
        .. "&size=" .. tostring(#keys) .. "&format=bibtex"
    return U.fetch_catalog(url, REQUEST_LIMITS, state, function(body, mime)
        local records = {}
        index_bibtex_entries(body, records)
        if body:find("%S") and not next(records) then
            return nil, string.format("expected BibTeX, received %s (%d bytes)", mime, #body)
        end
        return records
    end)
end

local function load_entries(keys, state)
    local records = {}
    local saved = U.read_cache(CACHE_FILE)
    if saved then index_bibtex_entries(saved, records) end

    local updated, attempted = U.update_catalog(keys, records, state, function(batch)
        return fetch_inspire_batch(batch, state)
    end, TAG, REQUEST_LIMITS.batch_size, is_preprint)
    if U.cache_path(CACHE_FILE) and #updated > 0 then
        local keys_in_order, entries = {}, {}
        for key in pairs(records) do keys_in_order[#keys_in_order + 1] = key end
        table.sort(keys_in_order)
        for _, key in ipairs(keys_in_order) do entries[#entries + 1] = records[key] end
        U.write_cache(CACHE_FILE, table.concat(entries, "\n\n") .. "\n")
    end
    local entries = {}
    for _, key in ipairs(keys) do
        if records[key] then entries[#entries + 1] = records[key] end
    end
    local references = pandoc.read(table.concat(entries, "\n\n"), "bibtex").meta.references
    return references, attempted
end

-- Adds missing records before the page's native citation pass.
local function resolve_citations(doc)
    if doc.meta["inspire-fetching"] ~= true then return end

    local keys, seen = {}, {}
    doc:walk({Cite = function(cite)
        for _, citation in ipairs(cite.citations) do
            local key = citation.id
            if key ~= "*" and not seen[key] then
                keys[#keys + 1] = key
                seen[key] = true
            end
        end
    end})
    if #keys == 0 then return end

    local local_keys = {}
    for _, reference in ipairs(pandoc.utils.references(doc)) do
        local_keys[pandoc.utils.stringify(reference.id)] = true
    end

    local missing = {}
    for _, key in ipairs(keys) do
        if not local_keys[key] then missing[#missing + 1] = key end
    end
    if #missing == 0 then return end

    local fetched = U.with_catalog_checks("inspire", function(state)
        return load_entries(missing, state)
    end)
    if fetched and #fetched > 0 then
        doc.meta.references = doc.meta.references or pandoc.MetaList{}
        doc.meta.references:extend(fetched)
        return doc
    end
end

return {{Pandoc = resolve_citations}}
