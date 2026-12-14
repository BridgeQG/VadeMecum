-- =============================================================================
-- LaTeX to Quarto Pandoc Lua Filter
-- =============================================================================

local TAG = "latex-to-quarto.lua"
local LABEL_PATTERN = "\\label%s*{([^}]+)}"

local function normalize_id(label)
    return (label:gsub(":", "-"):gsub("^tab%-", "tbl-"))
end

local function is_latex(el)
    return el.format == "tex" or el.format == "latex"
end

-- Attaches a Quarto label to display math recognized by Pandoc.
local function label_equation(el, register)
    if el.mathtype ~= "DisplayMath" then return end
    local id
    local content = el.text:gsub(LABEL_PATTERN, function(label)
        id = id or register(label, "eq")
        return ""
    end)
    if not id then return end

    el.text = content
    return {el, pandoc.Space(), pandoc.Str("{#" .. id .. "}")}
end

-- Uses the same caption label as a native Quarto Markdown table.
local function label_table(el, label, register)
    local caption = el.caption
    local last = caption.long[#caption.long]
    if label == "" or not last then return end

    local id = register(label, "tbl")
    last.content:extend({pandoc.Space(), pandoc.Str("{#" .. id .. "}")})
    caption.long[#caption.long] = last
    el.caption = caption
    el.identifier = ""
    return el
end

-- Parses LaTeX fragments and registers the targets Pandoc identifies.
local function read_latex(text, register)
    local labels = {}
    for label in text:gmatch(LABEL_PATTERN) do labels[label] = true end

    local fragment = pandoc.read(text, "latex+raw_tex", nil, {})
    if not next(labels) then return fragment end

    return fragment:walk({
        Header = function(el)
            if not labels[el.identifier] then return end
            el.identifier = register(el.identifier, "sec")
            return el
        end,
        Figure = function(el)
            if el.identifier == "" or #el.caption.long == 0 then return end
            el.identifier = register(el.identifier, "fig")
            local caption = pandoc.utils.blocks_to_inlines(el.caption.long)
            el.content:insert(pandoc.Para(caption))
            return pandoc.Div(el.content, el.attr)
        end,
        Table = function(el)
            return label_table(el, el.identifier, register)
        end,
        Div = function(el)
            if #el.content ~= 1 or el.content[1].t ~= "Table" then return end
            return label_table(el.content[1], el.identifier, register)
        end,
        Math = function(el)
            return label_equation(el, register)
        end
    })
end

-- Registers labels across the page before resolving forward references.
function Pandoc(doc)
    local labels, targets = {}, {}
    local has_latex = false

    local function register(label, kind)
        local id = normalize_id(label)
        if id:sub(1, #kind + 1) ~= kind .. "-" then id = kind .. "-" .. id end
        if labels[label] or targets[id] then
            error(string.format("[%s] Duplicate label '%s' for '%s'.", TAG, label, id), 0)
        end
        labels[label] = id
        targets[id] = "latex"
        return id
    end

    local function remember_id(id)
        if not id or not id:match("^%a+%-") then return end
        if targets[id] == "latex" then
            error(string.format("[%s] Converted label '%s' already exists on the page.", TAG, id), 0)
        end
        targets[id] = "quarto"
    end

    local function remember_target(el)
        remember_id(el.identifier)
    end

    local function translate(el)
        if not is_latex(el) then return end
        has_latex = true
        return read_latex(el.text, register).blocks
    end

    doc = doc:walk({
        CodeBlock = remember_target,
        Div = remember_target,
        Figure = remember_target,
        Header = remember_target,
        Image = remember_target,
        Table = remember_target,
        Str = function(el) remember_id(el.text:match("^{#([^%s}]+)}$")) end,
        RawBlock = translate,
        RawInline = function(el)
            local blocks = translate(el)
            if blocks and #blocks == 1 and (blocks[1].t == "Para" or blocks[1].t == "Plain") then
                return blocks[1].content
            end
        end
    })
    if not has_latex then return end

    return doc:walk({RawInline = function(el)
        if not is_latex(el) then return end
        local command, label = el.text:match("^\\(%a+)%s*{([^}]+)}$")
        if command ~= "ref" and command ~= "eqref" then return end

        local equation = command == "eqref"
        local id = labels[label] or normalize_id(label)
        if not labels[label] and equation and id:sub(1, 3) ~= "eq-" then id = "eq-" .. id end
        if not targets[id] then
            io.stderr:write(string.format("[%s] Unresolved LaTeX reference '%s'.\n", TAG, label))
            return pandoc.Str(equation and "(??)" or "??")
        end

        local cite = pandoc.Cite({pandoc.Str("[-@" .. id .. "]")}, {
            pandoc.Citation(id, "SuppressAuthor")
        })
        if equation then return {pandoc.Str("("), cite, pandoc.Str(")")} end
        return cite
    end})
end
