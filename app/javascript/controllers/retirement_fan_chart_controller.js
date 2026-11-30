import { Controller } from "@hotwired/stimulus";
import * as d3 from "d3";
import {
  CHART_TOOLTIP_CLASSES,
  CHART_TOOLTIP_CONTEXT_CLASSES,
  CHART_TOOLTIP_VALUE_CLASSES,
} from "utils/chart_tooltip";
import SettledResize from "utils/settled_resize";

// The retirement planner's fan chart: the portfolio by age in today's money,
// a band from the 10th to the 90th percentile of the projection's paths and
// a line at the median, with the retirement age marked.
//
// Data shape (RetirementPlans::OutlookComponent#chart_data):
//   { ages: [..], p10: [..], p50: [..], p90: [..], retirement_age, currency }
// Labels come from the server, already translated.

const MARGIN = { top: 12, right: 8, bottom: 24, left: 56 };

export default class extends Controller {
  static values = {
    data: Object,
    ageTemplate: { type: String, default: "Age {age}" },
    p10Label: { type: String, default: "10th percentile" },
    p50Label: { type: String, default: "Median" },
    p90Label: { type: String, default: "90th percentile" },
  };

  _settledResize = null;

  connect() {
    this._install();
    this._settledResize = new SettledResize(this.element, this._reinstall, {
      margins: { left: MARGIN.left, right: MARGIN.right },
    });
    this._settledResize.start();
  }

  disconnect() {
    this._teardown();
    this._settledResize?.stop();
  }

  _reinstall = () => {
    this._teardown();
    this._install();
    this._settledResize?.drew();
  };

  _teardown() {
    d3.select(this.element).selectAll("*").remove();
  }

  _install() {
    const data = this.dataValue || {};
    const ages = data.ages || [];
    const width = this.element.clientWidth;
    const height = this.element.clientHeight;
    if (width < 50 || height < 50 || ages.length < 2) return;

    const points = ages.map((age, i) => ({
      age,
      p10: data.p10[i],
      p50: data.p50[i],
      p90: data.p90[i],
    }));
    const innerWidth = width - MARGIN.left - MARGIN.right;
    const innerHeight = height - MARGIN.top - MARGIN.bottom;

    const x = d3.scaleLinear().domain(d3.extent(ages)).range([0, innerWidth]);
    const yMax = d3.max(points, (d) => d.p90) || 1;
    const y = d3
      .scaleLinear()
      .domain([0, yMax * 1.05])
      .nice(4)
      .range([innerHeight, 0]);

    const svg = d3
      .select(this.element)
      .append("svg")
      .attr("width", width)
      .attr("height", height)
      .attr("viewBox", [0, 0, width, height])
      .attr("aria-hidden", "true");
    const group = svg
      .append("g")
      .attr("transform", `translate(${MARGIN.left},${MARGIN.top})`);

    group
      .append("g")
      .call(
        d3
          .axisLeft(y)
          .ticks(4)
          .tickSize(-innerWidth)
          .tickFormat((v) => this._fmtShort(v, data.currency)),
      )
      .call((g) => g.select(".domain").remove())
      .call((g) => g.selectAll("line").attr("stroke", "var(--color-gray-200)"))
      .call((g) =>
        g
          .selectAll("text")
          .attr("class", "text-secondary fill-current")
          .style("font-size", "11px"),
      );

    group
      .append("g")
      .attr("transform", `translate(0,${innerHeight})`)
      .call(
        d3
          .axisBottom(x)
          .ticks(Math.min(8, ages.length))
          .tickFormat(d3.format("d"))
          .tickSize(0),
      )
      .call((g) => g.select(".domain").remove())
      .call((g) =>
        g
          .selectAll("text")
          .attr("class", "text-secondary fill-current")
          .style("font-size", "11px"),
      );

    if (data.retirement_age != null && data.retirement_age >= ages[0]) {
      group
        .append("line")
        .attr("x1", x(data.retirement_age))
        .attr("x2", x(data.retirement_age))
        .attr("y1", 0)
        .attr("y2", innerHeight)
        .attr("stroke", "var(--color-gray-400)")
        .attr("stroke-dasharray", "3 3");
    }

    group
      .append("path")
      .datum(points)
      .attr("fill", "var(--color-success)")
      .attr("fill-opacity", 0.15)
      .attr(
        "d",
        d3
          .area()
          .x((d) => x(d.age))
          .y0((d) => y(d.p10))
          .y1((d) => y(d.p90)),
      );

    group
      .append("path")
      .datum(points)
      .attr("fill", "none")
      .attr("stroke", "var(--color-success)")
      .attr("stroke-width", 2)
      .attr(
        "d",
        d3
          .line()
          .x((d) => x(d.age))
          .y((d) => y(d.p50)),
      );

    this._installTooltip(
      group,
      points,
      x,
      y,
      innerWidth,
      innerHeight,
      data.currency,
    );
  }

  _installTooltip(group, points, x, y, innerWidth, innerHeight, currency) {
    const tooltip = d3
      .select(this.element)
      .append("div")
      .attr("class", `${CHART_TOOLTIP_CLASSES} opacity-0 top-0`);
    const marker = group
      .append("line")
      .attr("y1", 0)
      .attr("y2", innerHeight)
      .attr("stroke", "var(--color-gray-400)")
      .style("opacity", 0);
    const bisect = d3.bisector((d) => d.age).center;

    group
      .append("rect")
      .attr("width", innerWidth)
      .attr("height", innerHeight)
      .attr("fill", "transparent")
      .on("mousemove", (event) => {
        const [mx] = d3.pointer(event);
        const point = points[bisect(points, x.invert(mx))];
        marker
          .attr("x1", x(point.age))
          .attr("x2", x(point.age))
          .style("opacity", 1);
        tooltip
          .html(this._tooltipHtml(point, currency))
          .style("opacity", 1)
          .style("left", `${event.pageX + 10}px`)
          .style("top", `${event.pageY - 10}px`);
      })
      .on("mouseleave", () => {
        marker.style("opacity", 0);
        tooltip.style("opacity", 0);
      });
  }

  _tooltipHtml(point, currency) {
    const row = (label, value) =>
      `<div class="flex justify-between gap-4"><span class="text-secondary">${label}</span>` +
      `<span class="${CHART_TOOLTIP_VALUE_CLASSES}">${this._fmt(value, currency)}</span></div>`;
    const heading = this.ageTemplateValue.replace("{age}", point.age);
    return [
      `<div class="${CHART_TOOLTIP_CONTEXT_CLASSES}">${heading}</div>`,
      row(this.p90LabelValue, point.p90),
      row(this.p50LabelValue, point.p50),
      row(this.p10LabelValue, point.p10),
    ].join("");
  }

  _fmt(amount, currency) {
    try {
      return new Intl.NumberFormat(undefined, {
        style: "currency",
        currency: currency || "USD",
        maximumFractionDigits: 0,
      }).format(amount);
    } catch {
      return Math.round(amount).toLocaleString();
    }
  }

  _fmtShort(amount, currency) {
    try {
      return new Intl.NumberFormat(undefined, {
        style: "currency",
        currency: currency || "USD",
        notation: "compact",
        maximumFractionDigits: 1,
      }).format(amount);
    } catch {
      return d3.format(".2s")(amount);
    }
  }
}
