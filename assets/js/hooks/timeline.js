import { bisectLeft, extent, max } from "d3-array"
import { axisBottom, axisLeft } from "d3-axis"
import { brushX } from "d3-brush"
import { scaleLinear, scaleTime } from "d3-scale"
import { pointer, select } from "d3-selection"
import { area, curveMonotoneX, line } from "d3-shape"
import { timeFormat } from "d3-time-format"

// TimelineHook — D3/SVG replacement for the old Chart.js canvas hook.
//
// Why SVG: vector rendering stays crisp at any size/DPR (the canvas
// version blurred whenever it was created in a hidden panel and then
// CSS-stretched). Interactions Chart.js lacks:
 // - brush-to-zoom on the time axis (drag to zoom, double-click resets;
//   the zoom domain survives live ticks)
// - clickable legend chips toggling series visibility
// - a crosshair tooltip with every series value at the hovered time
//
// Data contract (unchanged from the server): the element carries
// `data-chart-data` as JSON {labels, times?, datasets:[{label, data,
// borderColor, backgroundColor, fill?}]}. Live updates arrive via the
// "chart_update" push event with {id, data}. `data-unit` is "%" by
// default or e.g. "Mbps" for the network chart.
export const TimelineHook = {
  mounted() {
    this._hidden = new Set()
    this._domain = null
    this._data = this._parseData()
    this._render()

    this._ro = new ResizeObserver(() => this._render())
    this._ro.observe(this.el)

    this.handleEvent("chart_update", ({ id, data }) => {
      if (this.el.id === id) {
        if (data && data.append) this._mergeAppend(data)
        else this._data = data
        this._render()
      }
    })
  },

  destroyed() {
    if (this._ro) this._ro.disconnect()
  },

  // Merge an incremental payload ({append: true, labels, times, datasets})
  // into the current series. Overlapping timestamps (same-ms re-push or a
  // cached tick) replace the tail instead of duplicating points.
  _mergeAppend(data) {
    const cur = this._data
    if (!cur || !Array.isArray(cur.times) || !Array.isArray(data.times) || data.times.length === 0) {
      this._data = data
      return
    }

    const firstNew = data.times[0]
    let keepCount = cur.times.length
    if (firstNew != null) {
      const cut = cur.times.findIndex((t) => t != null && t >= firstNew)
      if (cut >= 0) keepCount = cut
    }

    cur.labels = (cur.labels || []).slice(0, keepCount).concat(data.labels || [])
    cur.times = cur.times.slice(0, keepCount).concat(data.times)

    const byLabel = new Map((cur.datasets || []).map((d) => [d.label, d]))
    ;(data.datasets || []).forEach((ds) => {
      const existing = byLabel.get(ds.label)
      if (!existing) {
        const padded = Array(keepCount).fill(null).concat(ds.data || [])
        cur.datasets.push({ ...ds, data: padded })
      } else {
        existing.data = (existing.data || []).slice(0, keepCount).concat(ds.data || [])
      }
    })
  },

  _parseData() {
    try {
      const raw = this.el.dataset.chartData
      return raw ? JSON.parse(raw) : null
    } catch (_e) {
      return null
    }
  },

  _render() {
    const el = this.el
    const data = this._data
    const width = el.clientWidth
    const height = el.clientHeight
    if (!data || !data.datasets || data.datasets.length === 0) return
    if (!width || !height) return // hidden panel: ResizeObserver re-renders when shown

    const unit = el.dataset.unit || "%"
    const isPercent = unit === "%"
    const isDark = (el.dataset.theme || "dark") === "dark"
    const accent =
      getComputedStyle(el).getPropertyValue("--marsad-accent").trim() || "#38bdf8"
    const ink = isDark ? "#cbd5e1" : "#334155"
    const muted = isDark ? "#94a3b8" : "#64748b"
    const grid = isDark ? "rgba(148,163,184,0.10)" : "rgba(100,116,139,0.14)"
    // Exact values from the server, shown with up to 2 fractional digits
    // (no integer rounding, no trailing zeros: 37.42, 28.5, 8).
    const fmtVal = (v) => {
      if (v == null) return "—"
      const n = Number(v)
      return Number.isInteger(n) ? String(n) : String(parseFloat(n.toFixed(2)))
    }

    // --- x values: real timestamps when the server sends them, else index
    const useTimes =
      Array.isArray(data.times) &&
      data.times.length === data.labels?.length &&
      data.times.some((t) => t != null)
    const tsNum = useTimes
      ? data.times.map((t) => (t == null ? null : Number(t)))
      : data.labels.map((_, i) => i)
    const toX = useTimes ? (t) => new Date(t) : (t) => t
    const fromX = useTimes ? (d) => d.getTime() : (d) => d

    const valid = tsNum.filter((t) => t != null)
    if (valid.length === 0) return
    let [minT, maxT] = extent(valid)
    if (minT === maxT) {
      const pad = useTimes ? 30 * 60 * 1000 : 1
      minT -= pad
      maxT += pad
    }

    // --- zoom domain (kept across live ticks, clamped to the data extent)
    let domain
    if (this._domain) {
      const d0 = Math.max(fromX(this._domain[0]), minT)
      const d1 = Math.min(fromX(this._domain[1]), maxT)
      domain = d1 > d0 ? [toX(d0), toX(d1)] : [toX(minT), toX(maxT)]
      if (domain[0].valueOf() === toX(minT).valueOf() && domain[1].valueOf() === toX(maxT).valueOf()) {
        this._domain = null
      }
    } else {
      domain = [toX(minT), toX(maxT)]
    }

    const margin = { top: 24, right: 10, bottom: 22, left: isPercent ? 36 : 46 }
    const innerW = width - margin.left - margin.right
    const innerH = height - margin.top - margin.bottom
    if (innerW <= 0 || innerH <= 0) return

    const x = (useTimes ? scaleTime() : scaleLinear())
      .domain(domain)
      .range([0, innerW])

    const visible = data.datasets.filter((d) => !this._hidden.has(d.label))
    const yMaxData = max(visible.flatMap((d) => d.data || []), (v) => v) || 0
    const yDomain = isPercent ? [0, 100] : [0, yMaxData > 0 ? yMaxData * 1.15 : 1]
    const y = scaleLinear().domain(yDomain).range([innerH, 0])
    if (!isPercent) y.nice(4)

    this._x = x
    this._y = y
    this._tsNum = tsNum
    this._useTimes = useTimes

    const root = select(el)
    root.selectAll("*").remove()

    // --- legend (clickable chips, Chart.js-style visibility toggle)
    const legend = root
      .append("div")
      .style("position", "absolute")
      .style("top", "0")
      .style("right", "2px")
      .style("display", "flex")
      .style("flex-wrap", "wrap")
      .style("gap", "8px")
      .style("justify-content", "flex-end")
      .style("pointer-events", "none")

    data.datasets.forEach((ds) => {
      const off = this._hidden.has(ds.label)
      const chip = legend
        .append("button")
        .attr("type", "button")
        .style("pointer-events", "auto")
        .style("display", "flex")
        .style("align-items", "center")
        .style("gap", "5px")
        .style("font-size", "11px")
        .style("font-weight", "600")
        .style("color", off ? muted : ink)
        .style("background", "transparent")
        .style("border", "none")
        .style("padding", "2px 0")
        .style("cursor", "pointer")
        .style("opacity", off ? "0.45" : "1")
        .attr("aria-pressed", String(!off))
        .on("click", () => {
          if (this._hidden.has(ds.label)) this._hidden.delete(ds.label)
          else this._hidden.add(ds.label)
          this._render()
        })
      chip
        .append("span")
        .style("width", "8px")
        .style("height", "8px")
        .style("border-radius", "9999px")
        .style("background", ds.borderColor || "#94a3b8")
        .style("display", "inline-block")
      chip.append("span").text(ds.label)
    })

    // --- tooltip card: small, frosted, follows the hovered point
    const tooltip = root
      .append("div")
      .style("position", "absolute")
      .style("pointer-events", "none")
      .style("background", isDark ? "rgba(15,23,42,0.92)" : "rgba(255,255,255,0.96)")
      .style("backdrop-filter", "blur(6px)")
      .style("color", ink)
      .style("border", `1px solid ${isDark ? "rgba(148,163,184,0.25)" : "rgba(15,23,42,0.10)"}`)
      .style("border-radius", "12px")
      .style("padding", "8px 12px")
      .style("min-width", "148px")
      .style("font-size", "12px")
      .style("line-height", "1.55")
      .style("box-shadow", "0 14px 32px -12px rgba(0,0,0,0.5)")
      .style("opacity", "0")
      .style("transition", "opacity 120ms ease")
      .style("white-space", "nowrap")
      .style("z-index", "5")

    // --- svg plot
    const lastValues = visible
      .map((ds) => {
        const vals = (ds.data || []).filter((v) => v != null)
        return vals.length ? `${ds.label} ${fmtVal(vals[vals.length - 1])}` : null
      })
      .filter(Boolean)
      .join(", ")

    const svg = root
      .append("svg")
      .attr("width", width)
      .attr("height", height)
      .attr("viewBox", `0 0 ${width} ${height}`)
      .attr("role", "img")
      .attr("aria-label", `Timeline chart. Latest: ${lastValues}`)
      .style("display", "block")

    const g = svg
      .append("g")
      .attr("transform", `translate(${margin.left},${margin.top})`)

    const clipId = `${el.id || "timeline"}-clip`
    svg
      .append("defs")
      .append("clipPath")
      .attr("id", clipId)
      .append("rect")
      .attr("width", innerW)
      .attr("height", innerH)

    // horizontal gridlines
    const yTicks = y.ticks(isPercent ? 4 : 5)
    g.selectAll(".gridline")
      .data(yTicks)
      .join("line")
      .attr("x1", 0)
      .attr("x2", innerW)
      .attr("y1", (d) => y(d))
      .attr("y2", (d) => y(d))
      .attr("stroke", grid)
      .attr("stroke-width", 1)

    const spanMs = useTimes ? domain[1] - domain[0] : 0
    const fmtHM = timeFormat("%H:%M")
    const fmtMD = timeFormat("%m/%d %H:%M")
    const xTickFormat = (d) =>
      useTimes ? (spanMs > 48 * 3600 * 1000 ? fmtMD(d) : fmtHM(d)) : String(d)

    const xAxis = axisBottom(x)
      .ticks(Math.max(2, Math.round(innerW / 110)))
      .tickFormat(xTickFormat)
      .tickSize(0)
    g.append("g")
      .attr("transform", `translate(0,${innerH})`)
      .call(xAxis)
      .call((axis) => {
        axis.select(".domain").remove()
        axis.selectAll("text").attr("fill", muted).attr("font-size", "10px")
      })

    const yAxis = axisLeft(y)
      .ticks(isPercent ? 4 : 5)
      .tickFormat((v) => (isPercent ? `${v}%` : `${v}`))
      .tickSize(0)
    g.append("g")
      .call(yAxis)
      .call((axis) => {
        axis.select(".domain").remove()
        axis.selectAll("text").attr("fill", muted).attr("font-size", "10px")
      })

    // series paths (clipped to the plot area while zoomed)
    const seriesG = g.append("g").attr("clip-path", `url(#${clipId})`)
    const lineGen = line()
      .defined((d) => d.v != null && d.t != null)
      .x((d) => x(d.t))
      .y((d) => y(d.v))
      .curve(curveMonotoneX)
    const areaGen = area()
      .defined((d) => d.v != null && d.t != null)
      .x((d) => x(d.t))
      .y0(innerH)
      .y1((d) => y(d.v))
      .curve(curveMonotoneX)

    visible.forEach((ds) => {
      const pts = (ds.data || []).map((v, i) => ({
        t: tsNum[i] != null ? toX(tsNum[i]) : null,
        v
      }))
      if (ds.fill) {
        seriesG
          .append("path")
          .attr("d", areaGen(pts))
          .attr("fill", ds.backgroundColor || `${ds.borderColor}1f`)
          .attr("stroke", "none")
      }
      seriesG
        .append("path")
        .attr("d", lineGen(pts))
        .attr("fill", "none")
        .attr("stroke", ds.borderColor || "#94a3b8")
        .attr("stroke-width", 1.8)
    })

    // crosshair guide + hover dots
    const guide = g
      .append("line")
      .attr("y1", 0)
      .attr("y2", innerH)
      .attr("stroke", muted)
      .attr("stroke-width", 1)
      .attr("opacity", 0)

    const dots = visible.map((ds) =>
      g
        .append("circle")
        .attr("r", 3.5)
        .attr("fill", ds.borderColor || "#94a3b8")
        .attr("stroke", isDark ? "#0f172a" : "#ffffff")
        .attr("stroke-width", 1.5)
        .attr("opacity", 0)
    )

    const fmtTitle = (t) =>
      useTimes
        ? (spanMs > 48 * 3600 * 1000 ? fmtMD : fmtHM)(t)
        : (data.labels || [])[t] || ""

    // Hover handling lives on the plot group itself (events bubble up
    // from the brush overlay on top), so tooltips work while/after the
    // brush layer is present instead of being starved of mousemove.
    const overlay = g
      .append("rect")
      .attr("width", innerW)
      .attr("height", innerH)
      .attr("fill", "transparent")
      .style("cursor", "crosshair")
      .style("pointer-events", "none")

    g.on("mousemove", (event) => {
        const [mx] = pointer(event, g.node())
        const tNum = fromX(x.invert(mx))
        const i = Math.max(
          0,
          Math.min(
            tsNum.length - 1,
            bisectLeft(tsNum.map((v) => (v == null ? Infinity : v)), tNum) || 0
          )
        )
        // nearest neighbour
        const idx =
          i > 0 &&
          Math.abs(tNum - (tsNum[i - 1] ?? tNum)) <= Math.abs((tsNum[i] ?? tNum) - tNum)
            ? i - 1
            : i
        const tVal = tsNum[idx]
        if (tVal == null) return
        const gx = x(toX(tVal))
        guide.attr("x1", gx).attr("x2", gx).attr("opacity", 0.7)

        const rows = visible
          .map((ds, k) => {
            const v = (ds.data || [])[idx]
            if (v == null) return null
            if (v != null) dots[k].attr("cx", gx).attr("cy", y(v)).attr("opacity", 1)
            const text = isPercent ? `${fmtVal(v)}%` : `${fmtVal(v)} ${unit}`
            return `<div style="display:flex;justify-content:space-between;gap:16px"><span style="display:flex;align-items:center;gap:6px;opacity:.75"><span style="width:8px;height:8px;border-radius:9999px;background:${ds.borderColor || "#94a3b8"};display:inline-block"></span>${ds.label}</span><strong style="font-variant-numeric:tabular-nums">${text}</strong></div>`
          })
          .filter(Boolean)
          .join("")

        tooltip
          .html(
            `<div style="font-size:11px;font-weight:600;opacity:.65;margin-bottom:4px;letter-spacing:.02em">${fmtTitle(toX(tVal))}</div>${rows}`
          )
          .style("opacity", "1")

        const elW = el.clientWidth
        const elH = el.clientHeight
        const ttNode = tooltip.node()
        const ttW = ttNode.offsetWidth || 160
        const ttH = ttNode.offsetHeight || 80
        const absX = margin.left + gx
        const flip = absX + ttW + 16 > elW
        const firstVal = visible
          .map((ds) => (ds.data || [])[idx])
          .find((v) => v != null)
        const anchorY = firstVal != null ? margin.top + y(firstVal) : margin.top + 16
        const top = Math.max(4, Math.min(elH - ttH - 4, anchorY - ttH / 2))
        tooltip
          .style("left", `${flip ? absX - ttW - 12 : absX + 12}px`)
          .style("top", `${top}px`)
      })
      .on("mouseleave", () => {
        guide.attr("opacity", 0)
        dots.forEach((d) => d.attr("opacity", 0))
        tooltip.style("opacity", "0")
      })

    // brush-to-zoom (drag on the plot), double-click resets
    const brush = brushX()
      .extent([
        [0, 0],
        [innerW, innerH]
      ])
      .on("end", (event) => {
        const sel = event.selection
        if (!sel) {
          if (this._domain) {
            this._domain = null
            this._render()
          }
          return
        }
        if (Math.abs(sel[1] - sel[0]) < 4) return
        this._domain = [x.invert(sel[0]), x.invert(sel[1])]
        this._render()
      })

    g.append("g")
      .attr("class", "brush")
      .call(brush)
      .call((b) => {
        // Deliberately subtle: a faint tint while dragging, no chunky
        // handles — the selection should whisper, not cover the chart.
        b.selectAll(".selection")
          .attr("fill", accent)
          .attr("fill-opacity", 0.06)
          .attr("stroke", accent)
          .attr("stroke-opacity", 0.35)
          .attr("stroke-width", 1)
        b.selectAll(".handle").style("display", "none")
      })

    svg.on("dblclick", () => {
      if (this._domain) {
        this._domain = null
        this._render()
      }
    })
  }
}
