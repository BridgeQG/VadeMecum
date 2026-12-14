-- =============================================================================
-- SIMBAD Fetching Lua Filter
-- =============================================================================

local SCRIPT_DIR = PANDOC_SCRIPT_FILE:match("(.*[/\\])") or ""
local U = dofile(SCRIPT_DIR .. "../shared-utils.lua")

local TAG = "simbad-fetching.lua"
local SIMBAD_URL = "https://simbad.cfa.harvard.edu/simbad"
local SKY_CUTOUT_API = "https://alasky.cds.unistra.fr/hips-image-services/hips2fits"
local SKY_CUTOUT_QUERY = "?hips=CDS%2FP%2FDSS2%2Fcolor&width=480&height=240&projection=TAN&fov=0.25&format=jpg"
local CACHE_FILE = "simbad-fetching/sources.json"
local THUMBNAIL_DIR = "simbad-fetching/thumbnails"
local SIMBAD_LIMITS = { service = "SIMBAD TAP", batch_size = 25, cooldown = 0.5 }
local SKY_CUTOUT_LIMITS = { service = "CDS HiPS2FITS", cooldown = 1 }
local SIMBAD_FIELD_ORDER = {
    "main_id", "names", "url", "otype", "object_type",
    "ra_deg", "dec_deg", "redshift", "distance", "distance_unit", "update_date"
}

-- Requests a cutout using curl's HTTPS client.
local function request_thumbnail(url)
    local response = pandoc.pipe("curl", {
        "--fail", "--silent", "--show-error", "--http1.1",
        "--connect-timeout", "10", "--max-time", "20",
        "--write-out", "\n%{content_type}", "--", url
    }, "")
    local body, mime = response:match("^(.*)\n([^\r\n]*)$")
    return mime, body
end

-- Downloads and caches a survey cutout.
local function save_simbad_thumbnail(name, object, state)
    local query = SKY_CUTOUT_QUERY .. string.format("&ra=%.10f&dec=%.10f", object.ra_deg, object.dec_deg)
    local jpeg, reason = U.fetch_catalog(SKY_CUTOUT_API .. query, SKY_CUTOUT_LIMITS, state, function(body, mime)
        if body:sub(1, 3) == string.char(255, 216, 255) then return body end
        return nil, string.format("expected JPEG, received %s (%d bytes)", mime, #body)
    end, request_thumbnail)
    if not jpeg then
        if reason then
            io.stderr:write(string.format("[%s] Warning: Could not download the sky thumbnail for %s: %s\n",
                TAG, object.main_id, reason))
        end
        return nil, reason
    end

    U.write_cache(name, jpeg)
    return true
end

-- Matches identifiers independently of case and spacing.
local function identifier_key(name)
    return name:gsub("%s+", ""):lower()
end

-- Queries catalog identifiers and their NAME aliases in a single TAP batch.
local function fetch_simbad_batch(names, objects, state)
    local identifiers, labels = {}, {}
    for _, name in ipairs(names) do
        local aliases = { name }
        if not name:upper():match("^NAME%s+") then aliases[#aliases + 1] = "NAME " .. name end
        for _, alias in ipairs(aliases) do
            local key = identifier_key(alias)
            if not labels[key] then
                labels[key] = {}
                identifiers[#identifiers + 1] = "'" .. alias:gsub("'", "''") .. "'"
            end
            table.insert(labels[key], name)
        end
    end

    local query = [[SELECT i.id, b.oid, b.main_id, b.otype, b.ra, b.dec, b.rvz_redshift,
                            t.description, b.update_date, d.dist, d.unit, d.mespos AS distance_position
                     FROM ident AS i JOIN basic AS b ON i.oidref = b.oid
                     LEFT JOIN otypedef AS t ON b.otype = t.otype
                     LEFT JOIN mesDistance AS d ON b.oid = d.oidref AND d.dist IS NOT NULL AND d.unit <> ''
                     WHERE i.id IN (]] .. table.concat(identifiers, ", ") .. ") ORDER BY distance_position"
    local url = SIMBAD_URL .. "/sim-tap/sync?REQUEST=doQuery&LANG=ADQL&FORMAT=json&QUERY=" .. U.url_encode(query)
    local result, reason = U.fetch_catalog(url, SIMBAD_LIMITS, state, function(body, mime)
        local decoded, response = pcall(pandoc.json.decode, body)
        if decoded and type(response) == "table" and type(response.data) == "table" then return response end
        return nil, string.format("expected TAP JSON with a data array, received %s (%d bytes)", mime, #body)
    end)
    if not result then return nil, reason end

    local matches, ambiguous, fetched = {}, {}, {}
    for _, row in ipairs(result.data) do
        local oid, main_id = math.tointeger(row[2]), row[3]
        local requested = type(row[1]) == "string" and labels[identifier_key(row[1])]
        if requested and oid and type(main_id) == "string" and main_id:find("%S") then
            local key = tostring(oid)
            if not objects[key] and not fetched[key] then
                fetched[key] = {
                    main_id = main_id,
                    names = {},
                    url = SIMBAD_URL .. "/sim-id?Ident=" .. U.url_encode(main_id),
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
            for _, name in ipairs(requested) do
                if matches[name] and matches[name] ~= key then ambiguous[name] = true end
                matches[name] = key
            end
        end
    end
    for name, oid in pairs(matches) do
        if ambiguous[name] then
            matches[name] = nil
        elseif not objects[oid] then
            objects[oid] = fetched[oid]
        end
    end
    return matches
end

-- Groups the names used on this page under their SIMBAD objects.
local function group_simbad_objects(names, by_name, objects, online_objects)
    local page_objects, missing_thumbnails = {}, {}
    for _, name in ipairs(names) do
        local oid = by_name[name]
        if oid then
            local object = page_objects[oid]
            if not object then
                object = {}
                for key, value in pairs(objects[oid]) do object[key] = value end
                local thumbnail = THUMBNAIL_DIR .. "/" .. oid .. ".jpg"
                local path = U.cache_path(thumbnail)
                if path then
                    local url = pandoc.path.join({ quarto.project.offset, "cache", thumbnail }):gsub("\\", "/")
                    local source = online_objects[oid]
                    if pandoc.path.exists(path, "file") then
                        object.thumbnail = url
                    elseif source and type(source.ra_deg) == "number" and type(source.dec_deg) == "number" then
                        missing_thumbnails[#missing_thumbnails + 1] = {
                            oid = oid, name = thumbnail, url = url, source = source
                        }
                    end
                end
                object.names = {}
                page_objects[oid] = object
            end
            table.insert(object.names, name)
        end
    end
    if #missing_thumbnails > 0 then
        U.with_catalog_checks("simbad-thumbnails", function(state)
            local attempted = false
            for _, thumbnail in ipairs(missing_thumbnails) do
                local oid = thumbnail.oid
                if not state.keys[oid] then
                    local saved, reason = save_simbad_thumbnail(thumbnail.name, thumbnail.source, state)
                    if not saved and not reason then break end
                    state.keys[oid] = true
                    attempted = true
                    if saved then page_objects[oid].thumbnail = thumbnail.url end
                end
            end
            return nil, attempted
        end)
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
    U.write_cache(CACHE_FILE, pandoc.pipe("jq", args, pandoc.json.encode(objects)))
end

-- Matches requested spellings against the aliases already in the catalog.
local function index_sources(objects, path, names)
    local by_key = {}
    local function add(name, oid)
        local key = identifier_key(name)
        local existing = by_key[key]
        if existing == nil then
            by_key[key] = oid
        elseif existing ~= oid then
            by_key[key] = false
        end
    end
    for oid, object in pairs(objects) do
        if type(object.names) ~= "table" or type(object.main_id) ~= "string" or type(object.url) ~= "string" then
            error(string.format("[%s] Source %s in %s needs main_id, names, and url.", TAG, oid, path), 0)
        end
        add(object.main_id, oid)
        for _, name in ipairs(object.names) do add(name, oid) end
    end
    local by_name = {}
    for _, name in ipairs(names) do
        local oid = by_key[identifier_key(name)]
        if oid then by_name[name] = oid end
    end
    return by_name
end

local function load_simbad_objects(names, state)
    local saved = U.read_cache(CACHE_FILE)
    local objects = saved and pandoc.json.decode(saved) or {}
    local by_name = index_sources(objects, CACHE_FILE, names)
    local updated, attempted = U.update_catalog(names, by_name, state, function(batch)
        return fetch_simbad_batch(batch, objects, state)
    end, TAG, SIMBAD_LIMITS.batch_size)
    for _, name in ipairs(updated) do
        table.insert(objects[by_name[name]].names, name)
    end
    if U.cache_path(CACHE_FILE) and #updated > 0 then write_simbad_objects(objects) end
    return {objects = objects, by_name = by_name}, attempted
end

local function source_name(span)
    if span.classes:includes("simbad") then
        local name = U.trim(pandoc.utils.stringify(span.content))
        if name ~= "" then return name end
    end
end

-- Resolves all marked sources on the page before HTML is written.
local function resolve_sources(doc)
    local catalog = doc.meta["source-catalog"]
    local online = doc.meta["simbad-fetching"] == true
    if not (catalog or online) or not quarto.doc.is_format("html") then return end

    local names, seen = {}, {}
    doc:walk({Span = function(span)
        local name = source_name(span)
        if name and not seen[name] then
            names[#names + 1] = name
            seen[name] = true
        end
    end})
    if #names == 0 then return end

    local objects, by_name, online_objects = {}, {}, {}
    if catalog then
        local path = pandoc.utils.stringify(catalog)
        objects = pandoc.json.decode(U.read_asset(path, TAG))
        by_name = index_sources(objects, path, names)
    end

    if online then
        local missing = {}
        for _, name in ipairs(names) do
            if not by_name[name] then missing[#missing + 1] = name end
        end
        if #missing > 0 then
            local fetched = U.with_catalog_checks("simbad", function(state)
                return load_simbad_objects(missing, state)
            end)
            online_objects = fetched.objects
            for _, name in ipairs(missing) do
                local oid = fetched.by_name[name]
                by_name[name] = oid
                if oid and not objects[oid] then objects[oid] = fetched.objects[oid] end
            end
        end
    end

    local page_objects = group_simbad_objects(names, by_name, objects, online_objects)
    if not next(page_objects) then return end

    doc = doc:walk({Span = function(span)
        local name = source_name(span)
        local oid = name and by_name[name]
        if not oid then return end
        local object = page_objects[oid]
        local link = pandoc.Link(span.content, object.url, "", span.attr)
        link.attributes["data-simbad-oid"] = oid
        return link
    end})

    local json = pandoc.json.encode(page_objects):gsub("<", "\\u003c")
    U.inject_widget(doc, "simbad-fetching", SCRIPT_DIR, {
        body_prefix = '<script type="application/json" id="simbad-objects">' .. json .. '</script>'
    })
    return doc
end

return {{Pandoc = resolve_sources}}
