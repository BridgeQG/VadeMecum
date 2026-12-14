(() => {
  const DEFAULTS = {
    node: {
      manualShape: "rectangle",
      mapShape: "circle",
      accentFill: "var(--wiki-accent-surface)",
      canvas: "var(--bs-body-bg)",
      automaticFillTint: 28,
      mapHueStep: 137.5,
      mapSaturation: 60,
      mapLightness: 60,
      borderContrastTint: 25,
      textContrastTint: 92,
      borderWidth: 1.5,
      cornerRadius: 1,
      minScale: 0.9,
      maxScale: 1.65,
      wideSize: [156, 72],
      squareSize: [112, 112],
      halfRangeCount: 3,
      fontSize: 18,
      minFontSize: 14,
      fontReduction: 0.85,
      tooltipLimit: 160
    },
    edge: {
      labelPadding: 7,
      maxBend: 24,
      bendRatio: 0.15,
      line: {
        stroke: "var(--bs-secondary-color)",
        strokeWidth: 1.5,
        targetMarker: { name: "block", width: 9, height: 7 }
      }
    },
    flow: { nodesep: 70, ranksep: 66 },
    network: {
      nodeSpacing: 16,
      linkGap: 56,
      maxStretch: 2,
      repulsion: -340,
      alphaDecay: 0.06,
      alphaMin: 0.015,
      initialTicks: 75,
      dragAlpha: 0.25,
      releaseAlpha: 0.2
    },
    viewport: {
      wheelFactor: 1.06,
      zoomStep: 1.15,
      fit: { padding: { top: 44, right: 24, bottom: 24, left: 24 }, maxScale: 1 }
    }
  };
  const RECTANGLE = { tag: "rect", size: DEFAULTS.node.wideSize, labelArea: 0.85 };
  const SHAPES = {
    rectangle: RECTANGLE,
    square: { ...RECTANGLE, size: DEFAULTS.node.squareSize },
    circle: { tag: "circle", size: DEFAULTS.node.squareSize, labelArea: 0.7 },
    ellipse: { tag: "ellipse", size: DEFAULTS.node.wideSize, labelArea: 0.7 },
    diamond: { tag: "polygon", size: DEFAULTS.node.squareSize, labelArea: 0.48, body: { refPoints: "0,10 10,0 20,10 10,20" } }
  };
  const XHTML = "http://www.w3.org/1999/xhtml";
  const LABEL_MARKUP = {
    tagName: "foreignObject",
    selector: "labelBox",
    children: [{ tagName: "div", ns: XHTML, selector: "labelContent" }]
  };
  const TOOLTIP_OVERFLOW = new RegExp(`^(.{${DEFAULTS.node.tooltipLimit - 1}}).{2,}$`, "su");

  // Routes reciprocal arrows on opposite sides of the line between their nodes
  function reciprocalRoute(_vertices, _options, edge) {
    const source = edge.sourceBBox.getCenter();
    const target = edge.targetBBox.getCenter();
    const dx = target.x - source.x;
    const dy = target.y - source.y;
    const length = Math.hypot(dx, dy);
    if (!length) return [];
    const bend = Math.min(DEFAULTS.edge.maxBend, length * DEFAULTS.edge.bendRatio) / length;
    return [{ x: (source.x + target.x) / 2 - dy * bend, y: (source.y + target.y) / 2 + dx * bend }];
  }

  // Computes node scales from folder depth and the selected link count
  function nodeScales(nodes, edges, mode) {
    if (mode === "uniform") return nodes.map(() => 1);

    const counts = new Map(nodes.map(({ id }) => [id, { incoming: new Set(), outgoing: new Set() }]));
    for (const { from, to } of edges) {
      counts.get(from).outgoing.add(to);
      counts.get(to).incoming.add(from);
    }
    const depths = [...new Set(nodes.map(({ depth }) => depth))].sort((a, b) => b - a);
    const bandIndex = new Map(depths.map((depth, index) => [depth, index]));
    const { minScale, maxScale, halfRangeCount } = DEFAULTS.node;
    const minArea = minScale ** 2;
    const maxArea = maxScale ** 2;
    const bandArea = (maxArea - minArea) / depths.length;
    return nodes.map(({ id, depth }) => {
      const links = counts.get(id);
      let fraction;
      if (mode === "net") {
        const net = links.incoming.size - links.outgoing.size;
        fraction = 0.5 + 0.5 * net / (Math.abs(net) + halfRangeCount);
      } else {
        const count = mode === "total" ? links.incoming.size + links.outgoing.size : links[mode].size;
        fraction = count / (count + halfRangeCount);
      }
      return Math.sqrt(minArea + (bandIndex.get(depth) + fraction) * bandArea);
    });
  }

  // Applies node styles and computes dimensions and font size
  function sizeNodes(nodes, edges, config) {
    const scales = nodeScales(nodes, edges, config.size);
    return nodes.map((node, i) => {
      const styled = { ...node, ...config.depthStyles?.[node.depth], ...config.namedStyles?.[node.style] };
      const shape = styled.shape || (node.depth === undefined ? DEFAULTS.node.manualShape : DEFAULTS.node.mapShape);
      const scale = scales[i];
      const [width, height] = SHAPES[shape].size.map(size => Math.round(size * scale));
      const fontSize = Math.round(DEFAULTS.node.fontSize * scale);
      return { ...styled, label: node.label, shape, width, height, fontSize };
    });
  }

  // Renders diagram math labels as MathML for use inside SVG, including WebKit
  async function prepareMath(labels) {
    const rendered = new Map();
    if (!labels.size) return rendered;

    const engine = await MathRenderer.waitForEngine();
    if (engine === "none") throw new Error("Could not load the page's math renderer.");
    for (const label of labels) {
      const element = document.createElement("span");
      const parts = MathRenderer.normalize(label).split(/(\\\([\s\S]*?\\\)|\\\[[\s\S]*?\\\])/g);
      for (const [index, part] of parts.entries()) {
        if (index % 2 === 0) {
          element.append(part);
        } else {
          const tex = part.slice(2, -2);
          const display = part.startsWith("\\[");
          const markup = engine === "mathjax"
            ? await MathJax.tex2mmlPromise(tex, { display })
            : katex.renderToString(tex, { displayMode: display, output: "mathml", throwOnError: false });
          element.insertAdjacentHTML("beforeend", markup);
        }
      }
      rendered.set(label, element.innerHTML);
    }
    return rendered;
  }

  // Creates an HTML label from plain text or previously rendered MathML
  function labelElement(item, math) {
    const label = document.createElement("div");
    label.className = "dynamic-diagram-label";
    if (item.math) label.innerHTML = math.get(item.label);
    else label.textContent = item.label;
    return label;
  }

  // Fits overflowing node labels with one font reduction and a line limit
  function fitNodeLabels(labels) {
    const { minFontSize, fontReduction } = DEFAULTS.node;
    const overflows = label => label.scrollHeight > label.parentElement.clientHeight;
    const smaller = labels.filter(overflows).map(label => ({
      label,
      size: Math.max(minFontSize, Math.round(parseFloat(getComputedStyle(label).fontSize) * fontReduction))
    }));
    for (const { label, size } of smaller) label.style.fontSize = `${size}px`;

    const clipped = smaller.filter(({ label }) => overflows(label)).map(({ label }) => ({
      label,
      lines: Math.floor(label.parentElement.clientHeight / parseFloat(getComputedStyle(label).lineHeight))
    }));
    for (const { label, lines } of clipped) {
      label.style.webkitLineClamp = Math.max(1, lines);
      label.classList.add("dynamic-diagram-label-clamped");
    }
  }

  // Measures the padded label boxes used by the layout and the renderer
  function prepareEdgeLabels(edges, container, math) {
    const labeledEdges = edges.filter(edge => edge.label);
    if (!labeledEdges.length) return;
    const measure = document.createElement("div");
    measure.className = "dynamic-diagram-measure";
    for (const edge of labeledEdges) {
      const label = labelElement(edge, math);
      label.classList.add("dynamic-diagram-edge-label");
      if (label.childNodes.length === 1 && label.firstChild.localName === "math") {
        label.style.display = "grid";
      }
      measure.append(label);
    }
    container.append(measure);

    const padding = 2 * DEFAULTS.edge.labelPadding;
    for (const [index, edge] of labeledEdges.entries()) {
      const label = measure.children[index];
      const { width, height } = label.getBoundingClientRect();
      edge.labelView = { label, width: Math.ceil(width) + padding, height: Math.ceil(height) + padding };
    }
    measure.remove();
  }

  // Resolves the final fill, border, and text colors from the node style and page theme
  function nodeColors(node) {
    const defaults = DEFAULTS.node;
    let fill = node.color || defaults.accentFill;
    if (!node.color && node.depth !== undefined) {
      const hue = (node.depth - 1) * defaults.mapHueStep;
      const depthColor = `hsl(${hue} ${defaults.mapSaturation}% ${defaults.mapLightness}%)`;
      fill = `color-mix(in srgb, ${depthColor} ${defaults.automaticFillTint}%, ${defaults.canvas})`;
    }
    const contrast = `contrast-color(${fill})`;
    return {
      fill,
      border: node["border-color"] || `color-mix(in srgb, ${contrast} ${defaults.borderContrastTint}%, ${fill})`,
      text: `color-mix(in srgb, ${contrast} ${defaults.textContrastTint}%, ${fill})`
    };
  }

  function cornerRadius(style, width, height) {
    const rounding = style["corner-radius"] ?? DEFAULTS.node.cornerRadius;
    return Math.min(width, height) * (rounding / 10);
  }

  // Shows the depth and named styles that are used in this map
  function mapLegend(nodes, config) {
    const depths = new Set(nodes.map(node => String(node.depth)));
    const names = new Set(nodes.map(node => node.style));
    const entries = [
      ...Object.entries(config.depthStyles ?? {}).filter(([key, { label }]) => label && depths.has(key))
        .map(([depth, style]) => [`Depth ${depth}`, { depth: Number(depth), ...style },
          node => String(node.depth) === depth]),
      ...Object.entries(config.namedStyles ?? {}).filter(([key, { label }]) => label && names.has(key))
        .map(([name, style]) => [name, { color: DEFAULTS.node.canvas, ...style }, node => node.style === name])
    ];
    if (!entries.length) return null;

    const legend = document.createElement("ul");
    legend.className = "dynamic-diagram-legend";
    legend.setAttribute("aria-label", "Diagram legend");
    const groups = [];
    for (const [name, style, matches] of entries) {
      const item = document.createElement("li");
      item.tabIndex = 0;
      const swatch = document.createElement("span");
      const shape = style.shape || DEFAULTS.node.mapShape;
      swatch.className = `dynamic-diagram-swatch ${shape}`;
      const { tag, size } = SHAPES[shape];
      if (tag === "rect") {
        const radius = cornerRadius(style, ...size);
        swatch.style.borderRadius = `${100 * radius / size[0]}% / ${100 * radius / size[1]}%`;
      }
      swatch.setAttribute("aria-hidden", "true");
      const { fill, border } = nodeColors(style);
      swatch.style.backgroundColor = fill;
      swatch.style.borderColor = border;
      swatch.style.borderWidth = `${style["border-width"] ?? DEFAULTS.node.borderWidth}px`;
      item.title = name;
      item.append(swatch, style.label);
      legend.append(item);
      groups.push({ item, nodeIds: nodes.filter(matches).map(node => node.id) });
    }
    return { element: legend, groups };
  }

  // Builds an X6 node using the resolved style and shape geometry
  function nodeCell(node, position) {
    const { tag, labelArea, body } = SHAPES[node.shape];
    const { width, height, fontSize } = node;
    const labelWidth = Math.floor(width * labelArea);
    const labelHeight = Math.floor(height * labelArea);
    const { fill, border, text } = nodeColors(node);
    const radius = tag === "rect" ? cornerRadius(node, width, height) : undefined;

    return {
      id: node.id,
      shape: tag,
      width,
      height,
      x: position.x - width / 2,
      y: position.y - height / 2,
      zIndex: 1,
      markup: [{ tagName: tag, selector: "body" }, { tagName: "title", selector: "title" }, LABEL_MARKUP],
      attrs: {
        body: {
          ...body,
          ...(radius === undefined ? {} : { rx: radius, ry: radius }),
          fill,
          stroke: border,
          strokeWidth: node["border-width"] ?? DEFAULTS.node.borderWidth
        },
        labelBox: { x: (width - labelWidth) / 2, y: (height - labelHeight) / 2, width: labelWidth, height: labelHeight },
        labelContent: { style: { fontSize: `${fontSize}px`, color: text } }
      }
    };
  }

  // Builds an X6 arrow using flow routes or the network's live connectors
  function edgeCell(edge, routes, directions) {
    const { id, from, to, labelView } = edge;
    const cell = {
      id,
      source: { cell: from, selector: "body" },
      target: { cell: to, selector: "body" },
      zIndex: 0,
      attrs: { line: DEFAULTS.edge.line }
    };
    if (routes.has(id)) {
      cell.vertices = routes.get(id).slice(1, -1).map(([x, y]) => ({ x, y }));
      cell.connector = "rounded";
    } else if (from === to) {
      cell.router = "oneSide";
      cell.connector = "rounded";
    } else if (directions.has(JSON.stringify([to, from]))) {
      cell.router = "dynamic-diagram-arc";
      cell.connector = "smooth";
    }
    if (labelView) {
      const { width, height } = labelView;
      cell.labels = [{
        markup: [LABEL_MARKUP],
        attrs: { labelBox: { x: -width / 2, y: -height / 2, width, height } },
        position: { distance: 0.5, options: { keepGradient: false } }
      }];
    }
    return cell;
  }

  // Spreads a force layout along the axis with room to spare
  function networkStretch(nodes, positions, viewport) {
    const { padding } = DEFAULTS.viewport.fit;
    const availableWidth = viewport.clientWidth - padding.left - padding.right;
    const availableHeight = viewport.clientHeight - padding.top - padding.bottom;
    if (availableWidth <= 0 || availableHeight <= 0) return { x: 1, y: 1 };

    let left = Infinity, right = -Infinity, top = Infinity, bottom = -Infinity;
    for (const { id, width, height } of nodes) {
      const { x, y } = positions.get(id);
      left = Math.min(left, x - width / 2);
      right = Math.max(right, x + width / 2);
      top = Math.min(top, y - height / 2);
      bottom = Math.max(bottom, y + height / 2);
    }
    const ratio = availableWidth / availableHeight * (bottom - top) / (right - left);
    const limit = factor => Math.max(1, Math.min(DEFAULTS.network.maxStretch, factor));
    return { x: limit(ratio), y: limit(1 / ratio) };
  }

  // Computes initial positions and binds live dragging for force layouts
  async function calculateLayout(nodes, edges, { layout: mode, direction, spacing = 1 }, viewport) {
    const flow = mode === "flow";
    const network = DEFAULTS.network;
    const nodeSize = ({ data }) => data.size;
    const radius = flow ? null : new Map(nodes.map(({ id, width, height }) => [id, Math.max(width, height) / 2]));
    const springs = flow ? edges : [...new Map(edges.map(edge =>
      [JSON.stringify([edge.from, edge.to].sort()), edge])).values()];
    let update;
    const layout = flow
      ? new Layout.DagreLayout({ ...DEFAULTS.flow, rankdir: direction === "horizontal" ? "LR" : "TB", nodeSize,
        edgeLabelSize: ({ data }) => data.labelSize })
      : new Layout.D3ForceLayout({
        nodeSize, nodeSpacing: network.nodeSpacing * spacing, preventOverlap: true,
        link: { distance: ({ source, target }) => radius.get(source.id) + radius.get(target.id) + network.linkGap * spacing },
        manyBody: { strength: network.repulsion },
        alphaDecay: network.alphaDecay, alphaMin: network.alphaMin,
        onTick: solver => update?.(solver)
      });

    try {
      const initialLayout = layout.execute({
        nodes: nodes.map(({ id, width, height }) => ({ id, data: { size: [width, height] } })),
        edges: springs.map(({ id, from, to, labelView }) => ({
          id, source: from, target: to,
          data: { labelSize: labelView ? [labelView.width, labelView.height] : [0, 0] }
        }))
      });
      if (!flow) layout.tick(network.initialTicks);
      await initialLayout;
      const positions = new Map();
      const routes = new Map();
      layout.forEachNode(({ id, x, y }) => positions.set(id, { x, y }));
      if (flow) {
        layout.forEachEdge(({ id, points }) => routes.set(id, points));
        layout.destroy();
        return { positions, routes };
      }
      const stretch = networkStretch(nodes, positions, viewport);
      for (const position of positions.values()) {
        position.x *= stretch.x;
        position.y *= stretch.y;
      }
      return {
        positions,
        routes,
        enableDrag(graph) {
          const cells = new Map(graph.getNodes().map(cell => [cell.id, {
            cell,
            view: graph.findViewByCell(cell),
            edges: graph.getConnectedEdges(cell).map(edge => graph.findViewByCell(edge))
          }]));
          let dragged;
          // Move every node before redrawing each affected arrow once.
          update = solver => {
            const changedEdges = new Set();
            solver.forEachNode(({ id, x, y }) => {
              if (id === dragged) return;
              const { cell, view, edges } = cells.get(id);
              const { width, height } = cell.size();
              const previous = cell.position();
              const left = x * stretch.x - width / 2;
              const top = y * stretch.y - height / 2;
              if (left === previous.x && top === previous.y) return;

              cell.position(left, top, { silent: true });
              view.translate();
              for (const edge of edges) changedEdges.add(edge);
            });
            for (const edge of changedEdges) {
              edge.updateConnection();
              const path = edge.getConnectionPathData();
              edge.findOne("line").setAttribute("d", path);
              edge.findOne("wrap").setAttribute("d", path);
              edge.updateLabelPositions();
            }
          };
          graph.on("node:moving", ({ node }) => {
            dragged = node.id;
            const { x, y } = node.getBBox().getCenter();
            layout.setFixedPosition(dragged, [x / stretch.x, y / stretch.y]);
            if (layout.getAlpha() < network.dragAlpha) layout.restart(network.dragAlpha);
          });
          graph.on("node:moved", ({ node }) => {
            if (node.id !== dragged) return;
            layout.setFixedPosition(dragged, null);
            dragged = undefined;
            layout.restart(network.releaseAlpha);
          });
        }
      };
    } catch (error) {
      if (!flow) layout.stop();
      layout.destroy();
      throw error;
    }
  }

  // Highlights connections or legend groups and opens links on click
  function focusConnections(graph, viewport, links, mode, groups = []) {
    let pinned;
    let highlighted = [];

    function highlight(cells) {
      highlighted.forEach(view => view.classList.remove("dynamic-diagram-related"));
      highlighted = Array.from(cells, cell => graph.findViewByCell(cell).container);
      viewport.classList.toggle("dynamic-diagram-focused", highlighted.length > 0);
      highlighted.forEach(view => view.classList.add("dynamic-diagram-related"));
    }

    function focus(node) {
      if (!node) return highlight([]);
      const edges = graph.getConnectedEdges(node, { incoming: mode !== "outgoing", outgoing: mode !== "incoming" });
      const cells = new Set([node]);
      for (const edge of edges) {
        cells.add(edge);
        cells.add(edge.getSourceCell());
        cells.add(edge.getTargetCell());
      }
      highlight(cells);
    }

    for (const { item, nodeIds } of groups) {
      const cells = nodeIds.map(id => graph.getCellById(id));
      const show = () => highlight(cells);
      item.addEventListener("pointerenter", show);
      item.addEventListener("focus", show);
      item.addEventListener("pointerleave", () => {
        if (document.activeElement !== item) focus(pinned);
      });
      item.addEventListener("blur", () => {
        if (!item.matches(":hover")) focus(pinned);
      });
    }

    for (const node of graph.getNodes()) {
      const element = graph.findViewByCell(node).container;
      element.addEventListener("pointerenter", () => focus(node));
      element.addEventListener("pointerleave", () => focus(pinned));
    }
    graph.on("node:click", ({ node }) => {
      const url = links.get(node.id);
      if (url) window.location.assign(url.href);
      else {
        pinned = node;
        focus(node);
      }
    });
    graph.on("blank:click", () => {
      pinned = undefined;
      focus();
    });
  }

  // Adds zoom, reset, and fullscreen controls to the shared viewport
  function addViewportControls(container, viewport, graph) {
    const controls = document.createElement("div");
    controls.className = "dynamic-diagram-controls";
    controls.setAttribute("role", "group");
    controls.setAttribute("aria-label", "Diagram view");
    const { fit, zoomStep } = DEFAULTS.viewport;
    const reset = () => graph.zoomToFit(fit);
    function button(symbol, name, action) {
      const element = document.createElement("button");
      element.type = "button";
      element.textContent = symbol;
      element.title = name;
      element.setAttribute("aria-label", name);
      element.addEventListener("click", action);
      controls.append(element);
      return element;
    }

    button("−", "Zoom out", () => graph.zoomTo(graph.zoom() / zoomStep));
    button("+", "Zoom in", () => graph.zoomTo(graph.zoom() * zoomStep));
    button("Reset", "Reset view", reset);
    if (document.fullscreenEnabled) {
      const fullscreen = button("⛶", "Fullscreen", async () => {
        try {
          if (document.fullscreenElement === container) await document.exitFullscreen();
          else await container.requestFullscreen();
        } catch (error) {
          console.warn("Could not change diagram fullscreen mode.", error);
        }
      });
      container.addEventListener("fullscreenchange", () => {
        const active = document.fullscreenElement === container;
        const name = active ? "Exit fullscreen" : "Fullscreen";
        fullscreen.title = name;
        fullscreen.setAttribute("aria-label", name);
        requestAnimationFrame(() => {
          graph.resize(viewport.clientWidth, viewport.clientHeight);
          reset();
        });
      });
    }
    container.append(controls);
    reset();
  }

  // Renders a diagram and binds its interactions
  async function mount(container, config, data, math) {
    if (!data.nodes.length) throw new Error("No articles were found in the selected folder.");
    const nodes = sizeNodes(data.nodes, data.edges, config);
    const links = new Map();
    for (const node of nodes) {
      if (!node.url) continue;
      const url = new URL(node.url, document.baseURI);
      if (url.protocol !== "http:" && url.protocol !== "https:" && url.protocol !== "file:") {
        throw new Error(`Invalid URL scheme for node "${node.label}".`);
      }
      links.set(node.id, url);
    }
    const edges = data.edges.map((edge, i) => ({ ...edge, id: `edge-${i}` }));
    const edgeData = new Map(edges.map(edge => [edge.id, edge]));
    const directions = new Set(edges.map(({ from, to }) => JSON.stringify([from, to])));
    prepareEdgeLabels(edges, container, math);
    const viewport = document.createElement("div");
    viewport.className = "dynamic-diagram-viewport";
    container.append(viewport);
    const legend = config.showLegend && mapLegend(nodes, config);
    if (legend) container.append(legend.element);
    const { positions, routes, enableDrag } = await calculateLayout(nodes, edges, config, viewport);
    const graph = new X6.Graph({
      container: viewport,
      autoResize: true,
      async: false,
      grid: { size: 1, visible: false },
      panning: true,
      mousewheel: { enabled: true, modifiers: ["ctrl", "meta"], factor: DEFAULTS.viewport.wheelFactor },
      interacting: { nodeMovable: config.layout === "network", edgeMovable: false, edgeLabelMovable: false },
      onEdgeLabelRendered({ edge, selectors }) {
        selectors.labelContent.append(edgeData.get(edge.id).labelView.label.cloneNode(true));
      }
    });
    graph.fromJSON({
      nodes: nodes.map(node => nodeCell(node, positions.get(node.id))),
      edges: edges.map(edge => edgeCell(edge, routes, directions))
    });

    const nodeLabels = nodes.map(node => {
      const view = graph.findViewByCell(node.id);
      const label = labelElement(node, math);
      view.findOne("labelContent").append(label);
      view.findOne("title").textContent = node.label.replace(TOOLTIP_OVERFLOW, "$1…");
      if (links.has(node.id)) view.container.classList.add("dynamic-diagram-link");
      return label;
    });
    fitNodeLabels(nodeLabels);
    focusConnections(graph, viewport, links, config.highlight, legend?.groups);
    if (enableDrag) enableDrag(graph);
    addViewportControls(container, viewport, graph);
  }

  // Prepares shared math labels and mounts the diagrams on the page
  async function init() {
    X6.Graph.registerRouter("dynamic-diagram-arc", reciprocalRoute);
    const graphData = document.getElementById("dynamic-diagram-data");
    const graphs = JSON.parse(graphData.textContent);
    const labels = new Set();
    const diagrams = Array.from(document.querySelectorAll(".dynamic-diagram[data-diagram]"), container => {
      const config = JSON.parse(container.dataset.diagram);
      const data = graphs[config.graph];
      const mathLabels = [...data.nodes, ...data.edges].filter(item => item.math);
      for (const item of mathLabels) labels.add(item.label);
      return { container, config, data, hasMath: mathLabels.length > 0 };
    });
    const math = prepareMath(labels);
    await Promise.all(diagrams.map(async ({ container, config, data, hasMath }) => {
      try {
        await mount(container, config, data, hasMath ? await math : undefined);
      } catch (error) {
        showError(container, error);
      }
    }));
  }

  function showError(container, error) {
    const message = document.createElement("p");
    message.className = "text-danger";
    message.textContent = error.message;
    container.replaceWith(message);
  }

  init().catch(error => {
    for (const container of document.querySelectorAll(".dynamic-diagram[data-diagram]")) {
      showError(container, error);
    }
  });
})();
