// Reads Bootstrap's active palette for renderers that need color values.
window.readThemeColors = () => {
  const style = getComputedStyle(document.body);
  return {
    textColor: style.getPropertyValue("--bs-body-color").trim() || "#212529",
    borderColor: style.getPropertyValue("--bs-border-color").trim() || "#dee2e6",
    bgColor: style.getPropertyValue("--bs-body-bg").trim() || "#ffffff"
  };
};

// Validates math expressions before JavaScript compiles them.
window.MathExpressions = (() => {
  const math = Object.fromEntries(Object.getOwnPropertyNames(Math)
    .filter((name) => name !== "random" && ["number", "function"].includes(typeof Math[name]))
    .map((name) => [name, Math[name]]));
  Object.assign(math, { pi: Math.PI, e: Math.E, ln: Math.log });
  const mathNames = Object.keys(math);
  const mathScope = new Set(mathNames);
  const bindMath = `const { ${mathNames.join(", ")} } = $math;`;
  const token = /(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?|[A-Za-z_]\w*|\s+|[+\-*/(),]/y;

  function check(source, scope) {
    if (/\/\/|\/\*|\+\+|--/.test(source)) throw new Error(`Invalid operator in "${source}"`);

    const names = new Set();
    token.lastIndex = 0;
    while (token.lastIndex < source.length) {
      const start = token.lastIndex;
      const match = token.exec(source);
      if (!match) throw new Error(`Invalid token at column ${start + 1} in "${source}"`);
      const [word] = match;
      if (/^[A-Za-z_]/.test(word)) {
        if (!scope.has(word)) throw new Error(`Unknown or disallowed name "${word}" in "${source}"`);
        names.add(word);
      }
    }
    return names;
  }

  function compile(args, body) {
    const factory = new Function("$math", `"use strict";\n${bindMath}\nreturn (${args.join(", ")}) => {\n${body}\n};`);
    return factory(math);
  }

  function createScope(inputs = []) {
    const scope = new Set(mathScope);
    for (const name of inputs) {
      if (scope.has(name)) throw new Error(`Duplicate or reserved input name "${name}"`);
      scope.add(name);
    }
    return scope;
  }

  return { check, compile, createScope };
})();

// Renders and caches math for tables, plots, and diagrams.
window.MathRenderer = window.MathRenderer || {
  cache: new Map(),
  readyPromise: null,
  queue: Promise.resolve(),

  normalize(str) {
    if (str === null || str === undefined || str === "") return "";
    return String(str)
      .replace(/(^|[^\\])\$\$([\s\S]+?)\$\$/g, "$1\\[$2\\]")
      .replace(/(^|[^\\])\$([^$\n]+?)\$/g, "$1\\($2\\)");
  },

  hasMath(str) {
    return /\\\([\s\S]+?\\\)|\\\[[\s\S]+?\\\]/.test(this.normalize(str));
  },

  renderText(element, str) {
    const html = this.cache.get(this.normalize(str));
    if (html === undefined) element.textContent = str;
    else element.innerHTML = html;
    return element;
  },

  waitForEngine() {
    if (this.readyPromise) return this.readyPromise;
    const hasMathScript = Boolean(
      window.MathJax ||
      typeof renderMathInElement === "function" ||
      document.querySelector('script[src*="mathjax" i], script[src*="katex" i]')
    );
    if (!hasMathScript) return (this.readyPromise = Promise.resolve("none"));

    this.readyPromise = new Promise((resolve) => {
      let attempts = 0;
      const check = () => {
        if (window.MathJax?.startup?.promise) {
          window.MathJax.startup.promise.then(() => resolve("mathjax")).catch(() => resolve("none"));
        } else if (typeof window.MathJax?.typesetPromise === "function") {
          resolve("mathjax");
        } else if (typeof renderMathInElement === "function") {
          resolve("katex");
        } else if (attempts++ > 150) {
          resolve("none");
        } else {
          setTimeout(check, 20);
        }
      };
      check();
    });
    return this.readyPromise;
  },

  prepare(strings) {
    this.queue = this.queue.then(() => this._renderBatch(strings));
    return this.queue;
  },

  async _renderBatch(strings) {
    const normalized = strings
      .filter((s) => s !== null && s !== undefined && s !== "")
      .map((s) => this.normalize(s));
    const uncached = [...new Set(normalized)].filter((s) => !this.cache.has(s));
    if (uncached.length === 0) return;

    const engine = await this.waitForEngine();
    if (engine === "none") return;

    const sandbox = document.createElement("div");
    sandbox.style.cssText = "position:absolute;left:-9999px;top:-9999px;visibility:hidden;pointer-events:none;";
    const fragment = document.createDocumentFragment();
    const items = uncached.map((str) => {
      const span = document.createElement("span");
      span.textContent = str;
      fragment.appendChild(span);
      return { str, span };
    });
    sandbox.appendChild(fragment);
    document.body.appendChild(sandbox);

    try {
      if (engine === "mathjax") {
        await window.MathJax.typesetPromise([sandbox]);
      } else if (engine === "katex") {
        items.forEach(({ span }) => {
          renderMathInElement(span, {
            delimiters: [
              { left: "$$", right: "$$", display: true },
              { left: "\\(", right: "\\)", inline: true },
              { left: "\\[", right: "\\]", display: true },
              { left: "$", right: "$", inline: true }
            ],
            throwOnError: false
          });
        });
      }
      items.forEach(({ str, span }) => this.cache.set(str, span.innerHTML));
    } finally {
      sandbox.remove();
    }
  },

  get(str) {
    const norm = this.normalize(str);
    return norm === "" ? "" : (this.cache.get(norm) ?? norm);
  }
};

(() => {
  const selector = ".tabulator-container-wrap, .dynamic-plot-wrap, .dynamic-diagram";
  const pageGutter = 16;

  // Measures the text column and the space it can use without covering a sidebar.
  function placement(widget, sidebars, viewportWidth) {
    const parent = widget.parentElement;
    const rect = parent.getBoundingClientRect();
    const style = getComputedStyle(parent);
    const left = rect.left + parent.clientLeft + parseFloat(style.paddingLeft);
    const right = rect.left + parent.clientLeft + parent.clientWidth - parseFloat(style.paddingRight);
    if (right <= left || widget.matches(":fullscreen")) return;

    const center = (left + right) / 2;
    let availableLeft = Math.min(left, pageGutter);
    let availableRight = Math.max(right, viewportWidth - pageGutter);
    for (const sidebar of sidebars) {
      if (sidebar.right <= left) availableLeft = Math.max(availableLeft, sidebar.right);
      if (sidebar.left >= right) availableRight = Math.min(availableRight, sidebar.left);
    }
    const width = Math.floor(2 * Math.min(center - availableLeft, availableRight - center));
    return { widget, center, width };
  }

  // Centers each widget around its text column while keeping its own sizing rules.
  function init() {
    const widgets = [...document.querySelectorAll(selector)];
    if (!widgets.length) return;
    const sidebars = [...document.querySelectorAll("#quarto-sidebar, #quarto-margin-sidebar")];
    const parents = new Set(widgets.map(widget => widget.parentElement));
    for (const widget of widgets) widget.style.position = "relative";

    let frame;
    function scheduleLayout() {
      if (frame !== undefined) return;
      frame = requestAnimationFrame(() => {
        frame = undefined;
        const bounds = sidebars.map(sidebar => sidebar.getBoundingClientRect())
          .filter(rect => rect.width && rect.height);
        const viewportWidth = document.documentElement.clientWidth;
        const placements = widgets.map(widget => placement(widget, bounds, viewportWidth)).filter(Boolean);
        for (const { widget, width } of placements) widget.style.maxWidth = `${width}px`;

        const offsets = placements.map(({ widget, center }) => {
          const rect = widget.getBoundingClientRect();
          const previousOffset = parseFloat(widget.style.left) || 0;
          return center - (rect.left + rect.width / 2 - previousOffset);
        });
        placements.forEach(({ widget }, index) => {
          widget.style.left = `${offsets[index]}px`;
        });
      });
    }

    const observer = new ResizeObserver(scheduleLayout);
    for (const element of [...widgets, ...parents, ...sidebars]) observer.observe(element);
    window.addEventListener("resize", scheduleLayout);
    document.addEventListener("fullscreenchange", scheduleLayout);
    scheduleLayout();
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init, { once: true });
  } else init();
})();
