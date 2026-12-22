"use strict";
// Draws a draft for the working view, and one chart or diagram at a time for the Word file.
// What the model wrote arrives as data: text is set as text, a chart is built here from its numbers,
// and Mermaid runs in its strict mode. None of it is run as code.

const fallbackColors = ["3B6FB6", "D9822B", "5B9E6F", "8B6BB1", "C2504D", "4BACC6", "7F7F7F", "B8A23A"];
const fontFamily = '-apple-system, "Helvetica Neue", Arial, sans-serif';
let diagramCount = 0;

function palette(colors) {
  const usable = (colors || []).filter((c) => /^[0-9A-Fa-f]{6}$/.test(c) && !/^(FFFFFF|000000)$/i.test(c));
  return (usable.length ? usable.concat(fallbackColors) : fallbackColors).slice(0, 8).map((c) => "#" + c);
}

function isDark(hex) {
  const v = parseInt(hex.replace("#", ""), 16);
  return 0.299 * (v >> 16 & 255) + 0.587 * (v >> 8 & 255) + 0.114 * (v & 255) < 150;
}

// A light tint of a colour, for filled shapes with dark text on them.
function tint(hex, share) {
  const v = parseInt(hex.replace("#", ""), 16);
  const mix = (c) => Math.round(c + (255 - c) * share);
  return "#" + [v >> 16 & 255, v >> 8 & 255, v & 255].map((c) => mix(c).toString(16).padStart(2, "0")).join("");
}

function chartOption(block, colors) {
  const unit = block.unit || "";
  const categories = block.categories || [];
  const series = block.series || [];
  const few = categories.length * series.length <= 16;
  // A currency sign stands before the amount, any other unit after it.
  const number = (value) => {
    const text = new Intl.NumberFormat("nl-NL", { maximumFractionDigits: 2 }).format(value);
    return /^[€$£]$/.test(unit) ? unit + " " + text : text + (unit ? " " + unit : "");
  };
  const option = {
    animation: false,
    color: colors,
    textStyle: { fontFamily, fontSize: 12, color: "#1c1c1e" },
    title: block.title ? { text: block.title, left: "center", top: 6, textStyle: { fontSize: 15, fontWeight: 600, color: "#1c1c1e" } } : undefined,
    legend: { bottom: 4, type: "scroll", textStyle: { fontSize: 12 } },
    grid: { left: 12, right: 18, top: block.title ? 48 : 20, bottom: 40, containLabel: true },
  };
  const kind = block.chart;
  if (kind === "pie" || kind === "donut") {
    option.series = [{
      type: "pie",
      radius: kind === "donut" ? ["42%", "68%"] : "68%",
      center: ["50%", "50%"],
      data: categories.map((name, index) => ({ name, value: series[0].values[index] })),
      label: { formatter: (item) => item.name + "\n" + number(item.value) + " (" + Math.round(item.percent) + "%)", fontSize: 12 },
      itemStyle: { borderColor: "#fff", borderWidth: 2 },
    }];
    return option;
  }
  if (kind === "radar") {
    const top = Math.max(1, ...series.flatMap((s) => s.values)) * 1.1;
    option.radar = { indicator: categories.map((name) => ({ name, max: top })), center: ["50%", "54%"], radius: "62%", axisName: { color: "#1c1c1e" } };
    option.series = [{ type: "radar", data: series.map((s) => ({ name: s.name, value: s.values })), areaStyle: { opacity: 0.15 } }];
    return option;
  }
  option.xAxis = { type: "category", data: categories, axisLabel: { interval: 0, hideOverlap: true, fontSize: 12 }, axisTick: { alignWithLabel: true } };
  option.yAxis = { type: "value", axisLabel: { formatter: number, fontSize: 12 }, splitLine: { lineStyle: { color: "#e5e5ea" } } };
  if (series.length < 2) option.legend = undefined, option.grid.bottom = 14;
  option.series = series.map((s) => {
    const shown = { show: few, formatter: (item) => number(item.value), fontSize: 11 };
    switch (kind) {
      case "line": return { name: s.name, type: "line", data: s.values, symbolSize: 7, lineStyle: { width: 2.5 }, label: { ...shown, position: "top" } };
      case "area": return { name: s.name, type: "line", data: s.values, symbolSize: 6, lineStyle: { width: 2 }, areaStyle: { opacity: 0.25 }, stack: series.length > 1 ? "total" : undefined };
      case "scatter": return { name: s.name, type: "scatter", data: s.values, symbolSize: 12 };
      case "stacked_bar": return { name: s.name, type: "bar", data: s.values, stack: "total", barMaxWidth: 56, label: { ...shown, position: "inside" } };
      default: return { name: s.name, type: "bar", data: s.values, barMaxWidth: 56, label: { ...shown, position: "top" } };
    }
  });
  return option;
}

function drawChart(host, block, colors) {
  host.className = "visual chart";
  const chart = echarts.init(host, null, { renderer: "canvas", devicePixelRatio: Math.max(2, window.devicePixelRatio || 1) });
  chart.setOption(chartOption(block, colors));
  // A page nobody sees gets no animation frames, so the chart is painted now and not on the next frame.
  chart.getZr().flush();
}

async function drawDiagram(host, block, colors) {
  host.className = "visual diagram";
  const main = colors[0];
  mermaid.initialize({
    startOnLoad: false,
    securityLevel: "strict",
    theme: "base",
    fontFamily,
    htmlLabels: false,
    flowchart: { htmlLabels: false, useMaxWidth: true, curve: "basis" },
    gantt: { useWidth: 640, barHeight: 22, fontSize: 12, sectionFontSize: 12, leftPadding: 110, axisFormat: "%d-%m-%y" },
    themeVariables: {
      fontFamily, fontSize: "14px",
      primaryColor: tint(main, 0.86), primaryBorderColor: main, primaryTextColor: "#1c1c1e",
      secondaryColor: tint(colors[1], 0.86), secondaryBorderColor: colors[1], secondaryTextColor: "#1c1c1e",
      tertiaryColor: "#f4f4f6", tertiaryBorderColor: "#c7c7cc", tertiaryTextColor: "#1c1c1e",
      lineColor: "#555559", textColor: "#1c1c1e", mainBkg: tint(main, 0.86), nodeBorder: main,
      clusterBkg: "#f7f7f9", clusterBorder: "#c7c7cc", edgeLabelBackground: "#ffffff",
      taskBkgColor: tint(main, 0.3), taskBorderColor: main, taskTextColor: isDark(tint(main, 0.3)) ? "#ffffff" : "#1c1c1e",
      taskTextOutsideColor: "#1c1c1e", taskTextDarkColor: "#1c1c1e",
      activeTaskBkgColor: tint(colors[1], 0.3), activeTaskBorderColor: colors[1],
      doneTaskBkgColor: "#c7c7cc", doneTaskBorderColor: "#8e8e93",
      critBkgColor: "#d94a43", critBorderColor: "#a3241e",
      sectionBkgColor: "#f4f4f6", altSectionBkgColor: "#ffffff", sectionBkgColor2: "#f4f4f6",
      gridColor: "#d1d1d6", todayLineColor: "#00000000",
      cScale0: tint(main, 0.3), cScale1: tint(colors[1], 0.3), cScale2: tint(colors[2], 0.3), cScale3: tint(colors[3], 0.3),
      pie1: colors[0], pie2: colors[1], pie3: colors[2], pie4: colors[3], pie5: colors[4], pie6: colors[5],
    },
  });
  diagramCount += 1;
  const id = "diagram" + diagramCount;
  try {
    const { svg } = await mermaid.render(id, block.mermaid);
    // Mermaid's drawing is parsed apart from the page and stripped of anything that could run, then added.
    const drawing = new DOMParser().parseFromString(svg, "text/html").body.firstElementChild;
    if (!drawing || drawing.localName !== "svg") throw new Error("Mermaid returned no drawing.");
    for (const node of drawing.querySelectorAll("script, iframe, object, embed, link, meta")) node.remove();
    for (const node of [drawing, ...drawing.querySelectorAll("*")]) {
      for (const attribute of [...node.attributes]) {
        if (/^on/i.test(attribute.name) || /^\s*javascript:/i.test(attribute.value)) node.removeAttribute(attribute.name);
      }
    }
    host.replaceChildren(drawing);
    // A planning has more dates than fit side by side: a date that would touch the one before it is left out.
    let edge = -Infinity;
    for (const label of drawing.querySelectorAll("g.grid .tick text")) {
      const box = label.getBoundingClientRect();
      if (box.left < edge + 6) label.remove();
      else edge = box.right;
    }
  } finally {
    // Mermaid leaves its drawing area behind when the source does not parse.
    for (const stray of document.querySelectorAll("#d" + id + ", body > #" + id)) stray.remove();
  }
}

async function drawVisual(host, block, colors) {
  if (block.type === "chart") drawChart(host, block, colors);
  else await drawDiagram(host, block, colors);
}

// The boxes and connectors of a drawn flowchart with their places, for a drawing in another program.
async function graphOf(block, colors) {
  const stage = document.getElementById("stage");
  stage.replaceChildren();
  const host = document.createElement("div");
  stage.appendChild(host);
  try {
    await drawDiagram(host, block, palette(colors));
    const drawing = host.firstElementChild;
    const origin = drawing.getBoundingClientRect();
    // Mermaid gives colours as rgb(); a drawing program takes hex.
    const hex = (value) => {
      const parts = /^rgba?\((\d+), (\d+), (\d+)(?:, ([\d.]+))?/.exec(value || "");
      if (!parts || parts[4] === "0") return null;
      return "#" + parts.slice(1, 4).map((n) => Number(n).toString(16).padStart(2, "0")).join("");
    };
    // Each line of a label is its own tspan.
    const words = (node) => [...node.querySelectorAll("text")]
      .flatMap((text) => (text.children.length ? [...text.children] : [text]).map((line) => line.textContent.trim()))
      .filter(Boolean).join("\n");
    const boxOf = (group, id) => {
      const outline = group.querySelector(":scope > rect, :scope > polygon, :scope > circle, :scope > ellipse, :scope > path, :scope > g.basic");
      if (!outline) return null;
      const box = outline.getBoundingClientRect();
      const inner = outline.localName === "g" ? outline.querySelector("path, rect, polygon") || outline : outline;
      const style = getComputedStyle(inner);
      const shape = inner.localName === "polygon" && inner.points.numberOfItems === 4 ? "diamond"
        : inner.localName === "circle" || inner.localName === "ellipse" ? "ellipse"
        : inner.localName === "path" || Number(inner.getAttribute("rx")) > 0 ? "rounded" : "rectangle";
      return { id, x: box.left + box.width / 2 - origin.left, y: box.top + box.height / 2 - origin.top,
        width: box.width, height: box.height, shape, text: words(group),
        fill: hex(style.fill), stroke: hex(style.stroke) };
    };
    const name = (group, index) => group.getAttribute("data-id") || group.id || "shape" + index;
    const nodes = [...drawing.querySelectorAll("g.node")].map((group, i) => boxOf(group, name(group, i))).filter(Boolean);
    const groups = [...drawing.querySelectorAll("g.cluster")].map((group, i) => boxOf(group, name(group, i))).filter(Boolean);
    // A connector joins the boxes its ends lie on. A line stops short for its arrow head, and it may lie inside
    // a group's frame, so a box within reach goes before any frame.
    const nearest = (point) => {
      const away = (node) => Math.hypot(
        Math.max(Math.abs(point.x - node.x) - node.width / 2, 0), Math.max(Math.abs(point.y - node.y) - node.height / 2, 0));
      const best = (list) => list.reduce((found, node) => (!found || away(node) < away(found) ? node : found), null);
      const node = best(nodes);
      return node && away(node) <= 16 ? node : best(groups) || node;
    };
    const labels = [...drawing.querySelectorAll("g.edgeLabel[data-id]")];
    // The lines, without the arrow heads that are drawn as paths of their own.
    const edges = [...drawing.querySelectorAll("g.edgePaths path:not(.marker)")].map((path) => {
      const length = path.getTotalLength(), matrix = path.getScreenCTM();
      const at = (d) => {
        const p = path.getPointAtLength(d).matrixTransform(matrix);
        return { x: p.x - origin.left, y: p.y - origin.top };
      };
      const from = nearest(at(0)), to = nearest(at(length));
      if (!from || !to) return null;
      const label = labels.findIndex((one) => one && one.getAttribute("data-id").startsWith(`L_${from.id}_${to.id}_`));
      const text = label < 0 ? "" : words(labels[label]);
      if (label >= 0) labels[label] = null;
      const arrow = !!path.getAttribute("marker-end") || !!path.nextElementSibling?.classList.contains("marker");
      return { from: from.id, to: to.id, label: text, arrow };
    }).filter(Boolean);
    return { width: origin.width, height: origin.height, nodes, groups, edges };
  } catch (error) {
    return { error: String(error && error.message || error).slice(0, 600) };
  } finally {
    stage.replaceChildren();
  }
}

// One chart or diagram on an empty page. Returns the size to capture, or the reason it cannot be drawn.
async function renderVisual(block, colors) {
  document.body.className = "";
  const stage = document.getElementById("stage");
  stage.replaceChildren();
  const host = document.createElement("div");
  stage.appendChild(host);
  try {
    await drawVisual(host, block, palette(colors));
  } catch (error) {
    stage.replaceChildren();
    return { error: String(error && error.message || error).slice(0, 600) };
  }
  await new Promise((done) => setTimeout(done, 20));
  const box = stage.getBoundingClientRect();
  return { width: Math.ceil(box.width), height: Math.ceil(box.height) };
}

function element(tag, className, text) {
  const made = document.createElement(tag);
  if (className) made.className = className;
  if (text !== undefined) appendText(made, text);
  return made;
}

// Text with **bold** and *italic*, added as text nodes.
function appendText(host, text) {
  const pattern = /\*\*([^*\n]+)\*\*|\*([^*\n]+)\*/g;
  let position = 0;
  for (const match of String(text).matchAll(pattern)) {
    host.append(text.slice(position, match.index));
    const marked = document.createElement(match[1] !== undefined ? "strong" : "em");
    marked.textContent = match[1] !== undefined ? match[1] : match[2];
    host.append(marked);
    position = match.index + match[0].length;
  }
  host.append(String(text).slice(position));
}

function table(columns, rows, form) {
  const made = element("table", form ? "form" : "");
  if (columns) {
    const head = made.createTHead().insertRow();
    for (const column of columns) head.appendChild(element("th", "", column));
  }
  const body = made.createTBody();
  for (const row of rows) {
    const line = body.insertRow();
    row.forEach((cell, index) => line.appendChild(element("td", form && index === 0 ? "label" : "", cell)));
  }
  return made;
}

let lastSections = {};

// The whole draft as a page. `texts` holds the few fixed words in the user's language.
// The sheet has a fixed width: a narrower pane shows it smaller, as Word does.
function fitPage() { document.body.style.zoom = Math.min(1, window.innerWidth / 792); }

async function renderDocument(draft, texts) {
  document.body.className = "preview";
  fitPage();
  window.onresize = fitPage;
  const colors = palette(draft.colors);
  document.documentElement.style.setProperty("--main", colors[0]);
  document.documentElement.style.setProperty("--on-main", isDark(colors[0]) ? "#fff" : "#1c1c1e");
  const stage = document.getElementById("stage");
  stage.style.display = "none";
  let page = document.querySelector(".page");
  const scroll = window.scrollY;
  if (!page) document.body.appendChild(page = element("div", "page"));
  page.replaceChildren();

  page.appendChild(element("h1", "title", draft.title));
  page.appendChild(element("div", "template", draft.templateName));
  if (draft.fieldNames.length) {
    const fields = element("div", "fields");
    for (const name of draft.fieldNames) {
      fields.appendChild(element("div", "name", name));
      const value = draft.fields[name];
      fields.appendChild(element("div", value ? "" : "empty", value || texts.empty));
    }
    page.appendChild(fields);
  }
  const tables = (sectionID) => draft.tables.filter((t) => (t.sectionID || null) === sectionID);
  for (const form of tables(null)) page.appendChild(table(null, form.cells, true));
  for (const question of draft.questions.filter((q) => !q.sectionID)) page.appendChild(element("div", "question", question.text));

  // A tab of a workbook: the rows that hold something, with what was filled in marked.
  const grid = (sheet) => {
    const shown = sheet.cells.filter((c) => (c.value ?? c.text) || c.formula);
    const columns = [...new Set(shown.map((c) => c.column))].sort((a, b) => a - b);
    const made = element("table", "sheet");
    const body = made.createTBody();
    for (const row of [...new Set(shown.map((c) => c.row))].sort((a, b) => a - b)) {
      const line = body.insertRow();
      let index = 0;
      for (const cell of sheet.cells.filter((c) => c.row === row && columns.includes(c.column)).sort((a, b) => a.column - b.column)) {
        const at = columns.indexOf(cell.column);
        if (at < index) continue;
        if (at > index) line.appendChild(element("td", "")).colSpan = at - index;
        const kind = cell.value != null ? "filled" : cell.locked && !cell.formula ? "label" : "";
        const made = line.appendChild(element("td", kind, cell.value ?? cell.text));
        made.colSpan = Math.max(1, columns.filter((c) => c >= cell.column && c < cell.column + cell.span).length);
        index = at + made.colSpan;
      }
    }
    return made;
  };

  const drawn = [];
  let changed = null;
  const seen = {};
  for (const section of draft.sections) {
    const heading = element("h2", "level" + section.level, section.title);
    heading.id = "section-" + section.id;
    page.appendChild(heading);
    const body = element("div", "");
    page.appendChild(body);
    const sheet = (draft.sheets || []).find((one) => one.id === section.id);
    const signature = JSON.stringify([section.blocks, sheet && sheet.cells.map((c) => c.value)]);
    seen[section.id] = signature;
    if (lastSections[section.id] !== undefined && lastSections[section.id] !== signature) {
      body.className = "changed";
      changed = changed || heading;
    }
    for (const question of draft.questions.filter((q) => q.sectionID === section.id)) body.appendChild(element("div", "question", question.text));
    if (!section.blocks.length && section.guidance) body.appendChild(element("p", "guidance", section.guidance));
    if (sheet) body.appendChild(grid(sheet));
    // Questions are numbered through the whole questionnaire.
    let number = draft.sections.slice(0, draft.sections.indexOf(section))
      .reduce((sum, one) => sum + one.blocks.filter((b) => b.type === "question").length, 0);
    for (const block of section.blocks) {
      switch (block.type) {
        case "paragraph": body.appendChild(element("p", "", block.text)); break;
        case "heading": body.appendChild(element("h3", "", block.text)); break;
        case "bullets":
        case "numbered": {
          const list = element(block.type === "bullets" ? "ul" : "ol", "");
          for (const item of block.items) list.appendChild(element("li", "", item));
          body.appendChild(list);
          break;
        }
        case "table": body.appendChild(table(block.columns, block.rows, false)); break;
        case "question": {
          body.appendChild(element("p", "", `${++number}. ${block.text}`));
          const choices = element("ul", "choices");
          for (const item of block.items || []) choices.appendChild(element("li", "", item));
          body.appendChild(block.items ? choices : element("div", "open-answer"));
          break;
        }
        default: {
          const host = element("div", "");
          body.appendChild(host);
          drawn.push(drawVisual(host, block, colors).catch((error) => {
            host.className = "error";
            host.textContent = String(error && error.message || error).slice(0, 300);
          }));
        }
      }
      if (block.caption || (block.title && block.type === "diagram")) body.appendChild(element("div", "caption", block.caption || block.title));
    }
    for (const form of tables(section.id)) body.appendChild(table(null, form.cells, true));
  }
  await Promise.all(drawn);
  const first = Object.keys(lastSections).length === 0;
  lastSections = seen;
  if (changed && !first) changed.scrollIntoView({ behavior: "smooth", block: "start" });
  else window.scrollTo(0, scroll);
  return true;
}

function scrollToSection(id) {
  const heading = document.getElementById("section-" + id);
  if (heading) heading.scrollIntoView({ behavior: "smooth", block: "start" });
}
