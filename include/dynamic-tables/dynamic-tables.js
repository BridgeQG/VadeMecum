(() => {
  if (window.__quartoDynamicTablesInit) return;
  window.__quartoDynamicTablesInit = true;

  const LIST_DISPLAY_SEPARATOR = ", ";

  // Selects scientific notation from the scaled magnitude before rounding.
  function useScientific(number, [lower, upper]) {
    const abs = Math.abs(number);
    return abs > 0 && (abs < lower || abs >= upper);
  }

  // Parses display placeholders once per template.
  function compileDisplay(template, column) {
    if (template === undefined) return;
    const context = `col ${column.index}, display`;
    const parts = [];
    let offset = 0;
    let needsNumber = false;
    let hasParts = false;
    let mantissaDigits;

    for (const match of template.matchAll(/\{value([^{}]*)\}/g)) {
      const options = /^(?:\.sci\.([me]))?(?:,(\d+))?$/.exec(match[1]);
      if (!options) throw new Error(`${context}: invalid placeholder ${match[0]}`);
      const [, component, precision] = options;
      const digits = precision === undefined ? undefined : Number(precision);
      if (digits > 100 || (component === "e" && digits !== undefined)) {
        throw new Error(`${context}: invalid decimal precision in ${match[0]}`);
      }
      if (component === "m" && digits !== undefined) {
        if (mantissaDigits !== undefined && mantissaDigits !== digits) {
          throw new Error(`${context}: use one mantissa precision per template`);
        }
        mantissaDigits = digits;
      }
      hasParts ||= component !== undefined;
      needsNumber ||= component !== undefined || digits !== undefined;
      parts.push({ before: template.slice(offset, match.index), component, digits });
      offset = match.index + match[0].length;
    }

    if (!parts.length) throw new Error(`${context}: expected a {value} placeholder`);
    if (column.markup && (parts.length !== 1 || needsNumber)) {
      throw new Error(`${context}: inline Markdown requires one bare {value} placeholder`);
    }
    if (needsNumber && column.type !== "number") {
      throw new Error(`${context}: numeric placeholders require a numeric column`);
    }
    return { parts, after: template.slice(offset), needsNumber, hasParts, mantissaDigits: mantissaDigits ?? 2 };
  }

  function formatValue(column, value, factor) {
    if (value === null || value === undefined || value === "") return "";
    const number = column.type === "number" ? Number(value) * factor : NaN;
    const numeric = Number.isFinite(number);
    const scientific = numeric && useScientific(number, column.decimalRange);
    const display = column.display ?? (scientific ? column.scientificDisplay : column.decimalDisplay);
    if (!numeric && (!display || display.needsNumber)) return String(value);

    if (!display) return scientific ? number.toExponential(2) : String(Number(number.toFixed(4)));

    const bare = numeric && factor !== 1 ? String(number) : String(value);
    const [mantissa, exponent] = display.hasParts ? number.toExponential(display.mantissaDigits).split("e") : [];
    return display.parts.map(({ before, component, digits }) => {
      if (component === "m") return before + mantissa;
      if (component === "e") return before + Number(exponent);
      return before + (digits === undefined ? bare : number.toFixed(digits));
    }).join("") + display.after;
  }

  function formatCellValue(column, value, factor = column.factor) {
    return cellEntries(value).map(entry => formatValue(column, entry, factor)).filter(Boolean).join(LIST_DISPLAY_SEPARATOR);
  }

  // Formats entries while preserving their Quarto links and spans.
  function formatRenderedCell(node, column) {
    const entries = Array.from(node.children);
    const { display, math } = column;
    node.replaceChildren();
    entries.forEach((entry, index) => {
      if (display) {
        entry.prepend(renderCellText(display.parts[0].before, math));
        entry.append(renderCellText(display.after, math));
      }
      if (index > 0) node.append(LIST_DISPLAY_SEPARATOR);
      node.append(entry);
    });
  }

  function cellEntries(value) {
    return Array.isArray(value) ? value : [value];
  }

  // Compares list entries in order using the column's type.
  function sortLists(numeric) {
    return (a, b, _aRow, _bRow, _column, direction) => {
      if (!a.length) return b.length ? (direction === "asc" ? 1 : -1) : 0;
      if (!b.length) return direction === "asc" ? -1 : 1;
      for (let i = 0; i < Math.min(a.length, b.length); i++) {
        const difference = numeric ? Number(a[i]) - Number(b[i])
          : String(a[i]).localeCompare(String(b[i]));
        if (difference) return difference;
      }
      return a.length - b.length;
    };
  }

  function renderCellText(value, math) {
    if (!math || !MathRenderer.hasMath(value)) return document.createTextNode(value);
    return MathRenderer.renderText(document.createElement("span"), value);
  }

  function renderTitle(value) {
    const label = document.createElement("span");
    MathRenderer.renderText(label, value);
    return label;
  }

  // Builds the select menu used for filters and unit switching.
  function createSelectMenu(options, onChange, selectedValue = "") {
    const select = document.createElement("select");
    select.className = "form-select form-select-sm tabulator-unified-select";

    options.forEach(({ label, value }) => {
      const optionEl = document.createElement("option");
      optionEl.value = value;
      optionEl.textContent = label;
      if (String(value) === String(selectedValue)) optionEl.selected = true;
      select.appendChild(optionEl);
    });

    select.addEventListener("click", e => e.stopPropagation());
    select.addEventListener("change", e => onChange(e.target.value));
    return select;
  }

  const ColumnFeatures = {
    filter: (colDef, colCfg, ctx) => {
      const options = [{ label: "All", value: "" }];
      if (Array.isArray(colCfg.filter)) {
        const accepted = colCfg.filter.map(choice => new Set(choice.values));
        options.push(...colCfg.filter.map(({ label }, index) => ({ label, value: String(index) })));
        colDef.headerFilterFunc = (selected, value) =>
          selected === "" || cellEntries(value).some(item => accepted[selected].has(String(item)));
      } else {
        const values = [...new Set(ctx.rows.flatMap(row => cellEntries(row[colCfg.field]))
          .map(value => String(value ?? "")).filter(Boolean))].sort();
        options.push(...values.map(value => ({ label: value, value })));
        colDef.headerFilterFunc = (selected, value) =>
          selected === "" || cellEntries(value).some(item => String(item) === selected);
      }
      colDef.headerFilter = (cell, onRendered, success) => createSelectMenu(options, success);
    },

    units: (colDef, colCfg, ctx) => {
      const options = colCfg.units.map(({ label }, index) => ({ label, value: index }));
      colDef.titleFormatter = () => {
        const wrap = document.createElement("div");
        wrap.className = "tabulator-title-wrap";

        const label = renderTitle(colCfg.name);
        label.className = "fw-bold";
        wrap.appendChild(label);

        const select = createSelectMenu(
          options,
          async (selected) => {
            const index = Number(selected);
            const { factor } = colCfg.units[index];
            if (colCfg.math) {
              await MathRenderer.prepare(ctx.columnMath(colCfg, factor));
            }
            if (select.value !== selected) return;
            colCfg.unitIndex = index;
            colCfg.factor = factor;

            const column = ctx.table.getColumn(colCfg.field);
            for (const cell of column.getCells()) {
              cell.getElement().replaceChildren(colDef.formatter(cell));
            }
            column.setWidth(true);
            ctx.table.getRows("visible").forEach(row => row.normalizeHeight());
          },
          colCfg.unitIndex
        );

        wrap.appendChild(select);
        return wrap;
      };
    }
  };

  // Computes numeric columns once, before Tabulator sorts or filters the rows.
  function evaluateColumns(columns, rows) {
    const { check, compile, createScope } = window.MathExpressions;
    const scope = createScope(["input"]);
    for (const column of columns) {
      if (!column.formula) continue;
      try {
        const expression = column.formula.replaceAll("{input}", "input");
        if (/\binput\b/.test(column.formula.replaceAll("{input}", ""))) {
          throw new Error("use {input} for the current entry");
        }
        check(expression, scope);
        const evaluate = compile(["input"], `return (${expression});`);
        rows.forEach((row, index) => {
          const transform = value => {
            if (value.trim() === "") return "";
            const input = Number(value);
            if (!Number.isFinite(input)) throw new Error(`data row ${index + 1} contains "${value}" instead of a number`);
            const result = evaluate(input);
            return Number.isFinite(result) ? result : "";
          };
          const value = row[column.field];
          row[column.field] = Array.isArray(value) ? value.map(transform).filter(item => item !== "") : transform(value);
        });
      } catch (error) {
        throw new Error(`col ${column.index}, value=${column.formula}: ${error.message}`);
      }
    }
  }

  class TabulatorTableController {
    constructor(container) {
      this.container = container;
      const headers = JSON.parse(container.dataset.headers);
      const decimalRange = JSON.parse(container.dataset.decRange);
      this.rows = JSON.parse(container.dataset.rows);
      this.perPage = parseInt(container.dataset.perpage, 10);
      this.searchable = container.dataset.searchable !== "false";
      this.sortable = container.dataset.sortable !== "false";

      this.columnConfigs = JSON.parse(container.dataset.columns).map(config => {
        const { template, dec, sci, "dec-range": range } = config.display ?? {};
        return {
          ...config,
          display: compileDisplay(template, config),
          decimalDisplay: compileDisplay(dec, config),
          scientificDisplay: compileDisplay(sci, config),
          name: headers[config.index],
          decimalRange: range ?? decimalRange,
          unitIndex: 0,
          factor: config.units?.[0].factor ?? 1
        };
      });

      if (this.columnConfigs.some(column => column.formula)) evaluateColumns(this.columnConfigs, this.rows);

      this.renderedCells = new Map();
      const source = container.nextElementSibling;
      if (source?.classList.contains("dynamic-table-rendered-cells")) {
        for (const node of source.children) this.renderedCells.set(node.dataset.tableCell, node);
        this.renderedSource = source;
      }

      this.table = null;
    }

    // Collects cell math for the selected unit.
    columnMath(column, factor = column.factor) {
      const values = [];
      for (const row of this.rows) {
        if (!this.renderedCells.has(`${row.id}-${column.field}`)) {
          values.push(formatCellValue(column, row[column.field], factor));
        }
      }
      if (column.markup && column.display) {
        values.push(column.display.parts[0].before, column.display.after);
      }
      return values.filter(value => MathRenderer.hasMath(value));
    }

    // Hides pagination when all filtered rows fit on one page.
    syncPagination() {
      if (!this.table) return;
      const footer = this.table.element?.querySelector(".tabulator-footer");
      if (!footer) return;

      const activeRows = this.table.getDataCount("active");
      const pageSize = this.table.getPageSize();
      footer.style.display = activeRows > pageSize ? "" : "none";
    }

    syncUI() {
      this.syncPagination();
      this.table?.getRows("visible").forEach(row => row.normalizeHeight());
    }

    // Prepares math before Tabulator measures the cells.
    async init() {
      const math = this.columnConfigs.flatMap(column => {
        const values = column.math ? this.columnMath(column) : [];
        if (MathRenderer.hasMath(column.name)) values.push(column.name);
        return values;
      });
      if (math.length > 0) await MathRenderer.prepare(math);

      if (this.renderedCells.size) {
        const columns = new Map(this.columnConfigs.map(column => [column.field, column]));
        for (const [id, node] of this.renderedCells) {
          for (const link of node.querySelectorAll('a[role="doc-biblioref"]')) {
            link._tippy?.setProps({appendTo: () => document.body});
          }
          formatRenderedCell(node, columns.get(id.slice(id.indexOf("-") + 1)));
        }
        this.renderedSource.remove();
      }

      let searchInput = null;
      if (this.searchable) {
        const topBar = document.createElement("div");
        topBar.className = "d-flex justify-content-between align-items-center mb-2 flex-wrap gap-2";
        topBar.innerHTML = '<input type="text" class="form-control form-control-sm tabulator-search-input" style="width:220px;" placeholder="Search table...">';
        this.container.appendChild(topBar);
        searchInput = topBar.querySelector(".tabulator-search-input");
      }

      const tableDiv = document.createElement("div");
      this.container.appendChild(tableDiv);

      const columns = this.columnConfigs.map(colCfg => {
        const colDef = {
          title: colCfg.name,
          field: colCfg.field,
          maxWidth: 320,
          headerSort: colCfg.sortable !== undefined ? colCfg.sortable : this.sortable,
          sorter: colCfg.list ? sortLists(colCfg.type === "number") : colCfg.type,
          sorterParams: { alignEmptyValues: "bottom" },
          headerHozAlign: "left"
        };

        colDef.titleFormatter = () => renderTitle(colCfg.name);
        colDef.formatter = cell => {
          const rendered = this.renderedCells.get(`${cell.getRow().getIndex()}-${colCfg.field}`);
          if (rendered) return rendered;
          return renderCellText(formatCellValue(colCfg, cell.getValue()), colCfg.math);
        };

        if (colCfg.filter) ColumnFeatures.filter(colDef, colCfg, this);
        if (colCfg.units) ColumnFeatures.units(colDef, colCfg, this);

        return colDef;
      });

      this.table = new Tabulator(tableDiv, {
        data: this.rows,
        columns: columns,
        layout: "fitData",
        renderVertical: "basic",
        responsiveLayout: false,
        pagination: "local",
        paginationSize: this.perPage,
        paginationSizeSelector: [10, 15, 25, 50],
        movableColumns: false
      });

      this.table.on("renderComplete", () => this.syncUI());

      if (searchInput) {
        let searchTimer = null;
        const fields = this.columnConfigs.map(c => c.field);
        const rowSearchIndex = new WeakMap();
        const getRowText = (row) => {
          let text = rowSearchIndex.get(row);
          if (text === undefined) {
            text = fields.map(f => row[f] ?? "").join("\0").toLowerCase();
            rowSearchIndex.set(row, text);
          }
          return text;
        };

        searchInput.addEventListener("input", (e) => {
          clearTimeout(searchTimer);
          const query = e.target.value.toLowerCase().trim();
          searchTimer = setTimeout(() => {
            if (query === "") {
              this.table.clearFilter();
            } else {
              this.table.setFilter(data => getRowText(data).includes(query));
            }
          }, 150);
        });
      }
    }
  }

  function initDynamicTables() {
    document.querySelectorAll(".tabulator-container-wrap").forEach(async container => {
      try {
        const controller = new TabulatorTableController(container);
        await controller.init();
      } catch (error) {
        const message = document.createElement("p");
        message.className = "text-danger";
        message.textContent = `Cannot render table: ${error.message}`;
        container.replaceChildren(message);
      }
    });
  }

  if (document.readyState === "loading") {
    window.addEventListener("DOMContentLoaded", initDynamicTables, {once: true});
  } else {
    initDynamicTables();
  }
})();
