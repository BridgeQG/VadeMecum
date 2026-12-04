-- =============================================================================
-- Dynamic Diagrams Lua Filter
-- =============================================================================

local path = pandoc.path
local SCRIPT_DIR = path.directory(PANDOC_SCRIPT_FILE)
local U = dofile(path.join({ SCRIPT_DIR, "..", "shared-utils.lua" }))

local DEFAULTS = {
    height = 400,
    min_dimension = 200,
    direction = "vertical",
    highlight = "all",
    manual_size = "uniform",
    folder_size = "incoming"
}

local SHAPES = { rectangle = true, square = true, circle = true, ellipse = true, diamond = true }
local STYLE_NAME = "[%w_][%w_%-]*"
local SIZES = { uniform = true, outgoing = true, incoming = true, total = true, net = true }
local OPTIONS = { source = true, layout = true, direction = true, size = true, spacing = true, width = true, height = true, highlight = true, ["show-legend"] = true }
local ASSETS = {
    shared = true,
    body_prefix = [[
<script src="https://cdn.jsdelivr.net/npm/@antv/x6@3.1.5/dist/x6.min.js"></script>
<script src="https://cdn.jsdelivr.net/npm/@antv/layout@2.0.0/dist/index.min.js"></script>]]
}

local function read_file(filename)
    local file = assert(io.open(filename, "rb"))
    local contents = assert(file:read("*a"))
    file:close()
    return contents
end

-- Resolves article links relative to their source page
local function link_target(page_id, href)
    local target = href:match("^[^?#]*")
    if target == "" or target:match("^%a[%w+.-]*:") or target:sub(1, 2) == "//" then return end
    target = target:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
    if target:sub(1, 1) ~= "/" then target = (page_id:match("^.*/") or "") .. target end
    if target:sub(-1) == "/" or target:match("/%.%.?$") then
        target = target:gsub("/$", "") .. "/index.html"
    end

    local parts = {}
    for part in target:gmatch("[^/]+") do
        if part == ".." then
            parts[#parts] = nil
        elseif part ~= "." then
            parts[#parts + 1] = part
        end
    end
    return table.concat(parts, "/")
end

-- Builds a graph from article metadata and links within the selected folder
local function folder_graph(project, folder)
    local project_dir = project.directory
    local output_dir = path.normalize(project.output_directory or "")
    local nodes, edges, articles, pages = pandoc.List(), pandoc.List(), {}, {}
    local stringify = pandoc.utils.stringify

    local function read_directory(directory, depth)
        local filenames = pandoc.system.list_directory(path.join({ project_dir, directory }))
        table.sort(filenames)
        for _, name in ipairs(filenames) do
            local source = directory == "." and name or directory .. "/" .. name
            local filename = path.join({ project_dir, source })
            if path.exists(filename, "directory") then
                if name:sub(1, 1) ~= "." and path.normalize(filename) ~= output_dir
                    and not path.exists(filename, "symlink") then
                    read_directory(source, depth + 1)
                end
            elseif name:match("%.qmd$") and not path.exists(filename, "symlink") then
                local article = pandoc.read(read_file(filename), "markdown")
                if article.meta.draft ~= true then
                    local stem = path.split_extension(name)
                    local title = stringify(pandoc.Pandoc({}, { title = article.meta.title }):walk({
                        Math = function(math) return pandoc.Str("$" .. math.text .. "$") end
                    }).meta.title or "")
                    local output = article.meta["output-file"]
                    local id = source:sub(1, #source - #name) .. (output and stringify(output) or stem .. ".html")
                    local targets = {}
                    article:walk({ Link = function(link)
                        local target = link_target(source, link.target)
                        if target then targets[target] = true end
                    end })
                    local url = id:gsub("[^%w%-%._~/]", function(byte)
                        return string.format("%%%02X", byte:byte())
                    end)
                    local style
                    if article.meta.diagram ~= nil then
                        style = stringify(article.meta.diagram)
                        if pandoc.utils.type(article.meta.diagram) ~= "Inlines" or not style:match("^" .. STYLE_NAME .. "$") then
                            error("[dynamic-diagrams] " .. source .. ": 'diagram' must be a single style name", 0)
                        end
                    end
                    nodes:insert({ id = id, label = title ~= "" and title or stem, depth = depth,
                        style = style, url = path.join({ project.offset, url }):gsub("\\", "/") })
                    articles[id] = targets
                    pages[source], pages[id] = id, id
                end
            end
        end
    end

    read_directory(folder, 1)
    for _, node in ipairs(nodes) do
        local linked, targets = {}, {}
        for target in pairs(articles[node.id]) do
            local id = pages[target]
            if id and id ~= node.id and not linked[id] then
                linked[id] = true
                targets[#targets + 1] = id
            end
        end
        table.sort(targets)
        for _, target in ipairs(targets) do edges:insert({ from = node.id, to = target }) end
    end

    return { nodes = nodes, edges = edges }
end

-- Parses the shared attribute syntax for nodes and selection rules
local function parse_attributes(attrs, context, extra)
    local block = pandoc.read("[node]" .. attrs, "markdown").blocks[1]
    local span = block.content[1]
    if #block.content ~= 1 or span.t ~= "Span" or span.identifier ~= "" or #span.classes ~= 0 then
        error(context .. ": invalid style attributes " .. attrs, 0)
    end
    local style = {}
    for key, value in pairs(span.attributes) do
        local dimension = (key == "border-width" or key == "corner-radius") and tonumber(value)
        if (key == "shape" and SHAPES[value])
            or ((key == "color" or key == "border-color") and (value:match("^#%x%x%x$") or value:match("^#%x%x%x%x%x%x$")))
            or (dimension and dimension >= 0 and dimension < math.huge
                and (key ~= "corner-radius" or dimension <= 5))
            or (key == extra and U.trim(value) ~= "") then
            style[key] = dimension or value
        else
            error(context .. ": invalid node option '" .. key .. "' = '" .. value .. "'", 0)
        end
    end
    return style
end

-- Separates a node name from its optional attributes
local function parse_node(line, context, standalone)
    local name, attrs = line:match("^(.-)%s+(%b{})$")
    name = U.trim(name or line)
    if name == "" or (standalone and not attrs) then
        error(context .. ": expected a connection or a node with attributes in " .. line, 0)
    end
    return name, attrs and parse_attributes(attrs, context, "url")
end

-- Parses a connection and its optional arrow label
local function parse_connection(line, context)
    local left, to = (" " .. line .. " "):match("^(.-)%s+%-%->%s+(.*)$")
    if not left then return end
    local from, label = (left .. " "):match("^(.-)%s+%-%-%s+(.*)$")
    from, to = U.trim(from or left), U.trim(to)
    label = label and U.trim(label)
    local function has_arrow(text)
        return (" " .. text .. " "):find("%s%-%->?%s") ~= nil
    end
    if from == "" or to == "" or (label and (label == "" or has_arrow(label))) or has_arrow(to) then
        error(context .. ": invalid connection " .. line, 0)
    end
    return { from = from, to = to, label = label }
end

-- Builds a graph from connections and standalone node declarations
local function parse_graph(rows, context)
    local nodes, edges, seen = pandoc.List(), pandoc.List(), {}
    local function node(spec, standalone)
        local name, attrs = parse_node(spec, context, standalone)
        if not seen[name] then
            local item = { id = tostring(#nodes + 1), label = name }
            nodes:insert(item)
            seen[name] = item
        end
        local item = seen[name]
        if attrs then
            for key, value in pairs(attrs) do item[key] = value end
        end
        return item.id
    end

    for _, row in ipairs(rows) do
        if row.from then
            local from = node(row.from)
            local to = node(row.to)
            edges:insert({ from = from, to = to, label = row.label })
        else
            node(row.text, true)
        end
    end
    return { nodes = nodes, edges = edges }
end

-- Separates diagram options from connection and styling lines
local function parse_block(text, context)
    local options, rows = {}, {}
    for _, line in ipairs(U.literal_lines(text)) do
        local connection = parse_connection(line, context)
        local key, value = line:match("^([%w%-]+)%s*:%s*(.*)$")
        if connection then
            rows[#rows + 1] = connection
        elseif OPTIONS[key] and not line:match("%s+%b{}$") then
            if value == "" or options[key] then
                error(context .. ": expected one value for '" .. key .. "'", 0)
            end
            options[key] = value
        else
            rows[#rows + 1] = { text = line }
        end
    end
    return options, rows
end

-- Validates a diagram dimension in whole pixels
local function parse_dimension(value, name, context)
    local pixels = tonumber(value)
    if not pixels or pixels < DEFAULTS.min_dimension or pixels % 1 ~= 0 then
        error(context .. ": " .. name .. " must be a whole number of at least " .. DEFAULTS.min_dimension .. " pixels", 0)
    end
    return pixels
end

-- Validates diagram options and fills in the defaults for the selected source
local function diagram_options(options, context)
    local width = options.width and parse_dimension(options.width, "width", context)
    local height = parse_dimension(options.height or DEFAULTS.height, "height", context)

    local layout, source = options.layout, options.source
    if layout ~= "flow" and layout ~= "network" then
        error(context .. ": specify 'layout: flow' or 'layout: network'", 0)
    end
    if source and layout ~= "network" then
        error(context .. ": source requires 'layout: network'", 0)
    end
    local size = options.size or (source and DEFAULTS.folder_size or DEFAULTS.manual_size)
    if not SIZES[size] then error(context .. ": invalid node size mode '" .. size .. "'", 0) end
    local direction = options.direction
    if direction and (layout ~= "flow" or (direction ~= "vertical" and direction ~= "horizontal")) then
        error(context .. ": direction must be 'vertical' or 'horizontal' and requires the flow layout", 0)
    end
    local highlight = options.highlight or DEFAULTS.highlight
    if highlight ~= "all" and highlight ~= "incoming" and highlight ~= "outgoing" then
        error(context .. ": highlight must be 'all', 'incoming', or 'outgoing'", 0)
    end

    local spacing
    if options.spacing then
        spacing = tonumber(options.spacing)
        if layout ~= "network" or not spacing or not (spacing > 0 and spacing < math.huge) then
            error(context .. ": spacing must be a positive number and requires the network layout", 0)
        end
    end

    local legend = options["show-legend"]
    if legend and legend ~= "true" and legend ~= "false" then
        error(context .. ": show-legend must be 'true' or 'false'", 0)
    end
    if legend == "true" and not source then
        error(context .. ": show-legend requires a folder map", 0)
    end

    return {
        layout = layout, direction = direction or (layout == "flow" and DEFAULTS.direction or nil),
        size = size, spacing = spacing, highlight = highlight, showLegend = legend == "true"
    }, width, height
end

-- Parses depth and named selection rules through the same attribute reader
local function parse_selection_rules(rows, context)
    local styles = { depth = {}, style = {} }
    for _, row in ipairs(rows) do
        local kind, name, attrs
        if row.text then
            kind, name, attrs = row.text:match("^(%a+)%s+(" .. STYLE_NAME .. ")%s*:%s*(%b{})$")
        end
        local rules = styles[kind]
        if not rules or (kind == "depth" and not name:match("^[1-9]%d*$")) then
            error(context .. ": expected 'depth N: {...}' or 'style NAME: {...}' in a folder map", 0)
        end
        local style = rules[name] or {}
        for key, value in pairs(parse_attributes(attrs, context, "label")) do style[key] = value end
        rules[name] = style
    end
    return next(styles.depth) and styles.depth or nil, next(styles.style) and styles.style or nil
end

-- Resolves a map source within the Quarto project
local function folder_source(project, source, context)
    if not project or not project.directory or path.is_absolute(source) then
        error(context .. ": use a folder path relative to the Quarto project", 0)
    end
    local folders = {}
    for part in source:gsub("\\", "/"):gmatch("[^/]+") do
        if part == ".." then error(context .. ": use a folder within the Quarto project", 0) end
        if part ~= "." then
            folders[#folders + 1] = part
            if path.exists(path.join({ project.directory, table.concat(folders, "/") }), "symlink") then
                error(context .. ": use a folder within the Quarto project", 0)
            end
        end
    end
    local folder = #folders > 0 and table.concat(folders, "/") or "."
    if not path.exists(path.join({ project.directory, folder }), "directory") then
        error(context .. ": folder '" .. source .. "' does not exist", 0)
    end
    return folder
end

-- Builds the HTML mount container for a diagram
local function render_diagram(config, id, width, height)
    local style = string.format("height:%.0fpx", height)
    if width then style = style .. string.format(";width:%.0fpx", width) end
    return pandoc.Div({}, pandoc.Attr(id, { "dynamic-diagram" }, {
        ["data-diagram"] = pandoc.json.encode(config),
        style = style
    }))
end

-- Pandoc document hook for collecting graph data and injecting the client assets
function Pandoc(doc)
    if FORMAT ~= "html" and FORMAT ~= "html5" then return end

    local has_math = false
    local graphs, folders = pandoc.List(), {}
    local function store_graph(graph)
        for _, items in ipairs({ graph.nodes, graph.edges }) do
            for _, item in ipairs(items) do
                if U.has_math(item.label) then
                    item.math = true
                    has_math = true
                end
            end
        end
        graphs:insert(graph)
        return #graphs
    end

    doc = doc:walk({
        CodeBlock = function(el)
            if not el.classes:includes("dynamic-diagram") then return end
            local id = el.identifier
            local context = "[dynamic-diagrams]" .. (id ~= "" and " #" .. id or "")
            for key in pairs(el.attributes) do
                error(context .. ": put '" .. key .. "' inside the block as a key: value line", 0)
            end
            local options, rows = parse_block(el.text, context)
            local config, width, height = diagram_options(options, context)
            local graph
            if options.source then
                config.depthStyles, config.namedStyles = parse_selection_rules(rows, context)
                local project = quarto and quarto.project
                local folder = folder_source(project, options.source, context)
                if not folders[folder] then
                    folders[folder] = store_graph(folder_graph(project, folder))
                end
                graph = folders[folder]
            else
                if #rows == 0 then error(context .. ": add at least one node or connection", 0) end
                graph = store_graph(parse_graph(rows, context))
            end
            config.graph = graph - 1
            return render_diagram(config, id, width, height)
        end
    })

    if #graphs == 0 then return doc end
    local json = pandoc.json.encode(graphs):gsub("<", "\\u003c")
    U.inject_after_body(doc, '<script type="application/json" id="dynamic-diagram-data">' .. json .. '</script>')
    if has_math then U.ensure_quarto_math(doc) end
    U.inject_widget(doc, "dynamic-diagrams", SCRIPT_DIR .. path.separator, ASSETS)
    return doc
end
