import CGtk
import CornCore
import CornWindow
import Foundation

/// The Statistics section: the span (today, 7 or 30 days), the stopped attempts per day and per hour as stacked bar
/// charts drawn with GTK, each block's numbers and the stops, as on macOS. The daemon is asked when the section is
/// shown, when the span changes and every 5 s while it stays shown, never otherwise. The content is built anew only
/// when the report changes, and a stop group that was open stays open.
final class StatsPage {
    let widget: Widget
    weak var window: MainWindow?
    private var session = StatsSession()
    private var timer: UInt32 = 0
    private var asking = false
    private var drawn: StatsReport?
    private var expanded: Set<String> = []

    private var period: ChoiceRow<StatsPeriod>!
    private let stack: OpaquePointer
    private let problem: Widget
    private let content: Widget

    init() {
        stack = c(gtk_stack_new()!)
        problem = label("", ["dim-label"], xalign: 0.5)
        gtk_label_set_justify(c(problem), GTK_JUSTIFY_CENTER)
        let problemIcon = gtk_image_new_from_icon_name("dialog-warning-symbolic")!
        gtk_image_set_pixel_size(c(problemIcon), 32)
        let problemPage = box(true, spacing: 12, [problemIcon, problem])
        gtk_widget_set_valign(problemPage, GTK_ALIGN_CENTER)
        gtk_widget_set_halign(problemPage, GTK_ALIGN_CENTER)
        margins(problemPage, 24)
        let spinner = adw_spinner_new()!
        gtk_widget_set_size_request(spinner, 32, 32)
        gtk_widget_set_valign(spinner, GTK_ALIGN_CENTER)
        gtk_widget_set_halign(spinner, GTK_ALIGN_CENTER)
        cc_accessible_label(spinner, "Loading statistics")

        content = box(true, spacing: 18)
        margins(content, 18)
        let clamp = adw_clamp_new()!
        adw_clamp_set_maximum_size(c(clamp), 900)
        adw_clamp_set_child(c(clamp), content)
        let scroll = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_child(c(scroll), clamp)
        gtk_scrolled_window_set_policy(c(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)

        gtk_stack_add_named(stack, spinner, "loading")
        gtk_stack_add_named(stack, problemPage, "problem")
        gtk_stack_add_named(stack, scroll, "content")
        gtk_widget_set_vexpand(w(stack), 1)

        let top = box(false, spacing: 8)
        margins(top, 8)
        widget = box(true, spacing: 0, [top, gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!, w(stack)])
        period = ChoiceRow(name: "Period", choices: StatsPeriod.allCases.map { ($0.title, $0) }) { [weak self] p in self?.chose(p) }
        append(top, period.widget)
        render()
    }

    private func chose(_ p: StatsPeriod) {
        guard p != session.period else { return }
        session.period = p
        render()
        ask()
    }

    /// Starts asking (the section is shown).
    func start() {
        guard timer == 0 else { return }
        ask()
        timer = every(milliseconds: UInt32(StatsSession.interval * 1000)) { [weak self] in
            self?.ask()
            return self != nil
        }
    }

    /// Stops asking (another section is shown, or the window closes).
    func stop() {
        if timer != 0 { g_source_remove(timer); timer = 0 }
    }

    private func ask() {
        guard !asking, let window else { return }
        asking = true
        let days = session.period.rawValue
        window.query(session.request) { [weak self] outcome in
            guard let self else { return }
            asking = false
            session.answered(outcome, days: days)
            render()
            // The span changed while the answer was on its way: ask for the one chosen now.
            if days != session.period.rawValue { ask() }
        }
    }

    // MARK: Drawing

    private func render() {
        period.update(selected: session.period) { _ in true }
        if let why = session.problem {
            setText(problem, why)
            gtk_stack_set_visible_child_name(stack, "problem")
        } else if let report = session.shown {
            if report != drawn { build(report) }
            gtk_stack_set_visible_child_name(stack, "content")
        } else {
            gtk_stack_set_visible_child_name(stack, "loading")
        }
    }

    private func heading(_ text: String) -> Widget { label(text, ["heading"]) }

    private func build(_ report: StatsReport) {
        drawn = report
        removeChildren(content)
        let stats = StatsContent(report)
        let calendar = Calendar.current

        if let empty = stats.empty {
            append(content, label(empty, ["dim-label"]))
        } else {
            let legend = Legend(stats.legend)
            let daily = StatsBars.daily(report, calendar: calendar)
            append(content, chartSection("Stopped attempts per day", legend: legend.widget, chart: BarChart(daily, stats, name: "Stopped attempts per day")))
            let hourly = StatsBars.hourly(report)
            append(content, chartSection("By hour of the day", legend: nil, chart: BarChart(hourly, stats, name: "Stopped attempts by hour of the day")))
        }

        let blocks = box(true, spacing: 10, [heading("Blocks")])
        if stats.blocks.isEmpty { append(blocks, label("No blocks.", ["dim-label"])) }
        for b in stats.blocks {
            let lines = box(true, spacing: 2, [label(b.label, ["heading"]), label(b.summary)])
            for d in b.details { append(lines, label(d, ["dim-label"])) }
            append(blocks, lines)
        }
        append(content, blocks)

        let stops = box(true, spacing: 10, [heading(report.days == 1 ? "Today's stops" : "Stops by day")])
        let sections = stats.stopSections
        if sections.allSatisfy({ $0.groups.isEmpty }) {
            append(stops, label("None.", ["dim-label"]))
        } else {
            for section in sections where !section.groups.isEmpty {
                let groups = box(true, spacing: 4)
                if report.days > 1 { append(groups, label(section.title, ["caption-heading"])) }
                for g in section.groups { append(groups, group(g, stats)) }
                append(stops, groups)
            }
        }
        if let note = stats.olderNote { append(stops, label(note, ["dim-label", "caption"])) }
        append(content, stops)
    }

    private func chartSection(_ title: String, legend: Widget?, chart: BarChart) -> Widget {
        let section = box(true, spacing: 8, [heading(title)])
        if let legend { append(section, legend) }
        append(section, chart.widget)
        let values = box(true, spacing: 2)
        let lines = chart.bars.lines
        for line in lines.isEmpty ? ["No stops."] : lines {
            let l = label(line)
            gtk_label_set_selectable(c(l), 1)
            append(values, l)
        }
        margins(values, 6)
        let expander = gtk_expander_new("Values")!
        cc_accessible_label(expander, "\(title): values")
        gtk_expander_set_child(c(expander), values)
        append(section, expander)
        return section
    }

    /// A group of stops, collapsed to one line; it opens to list them and stays open across new reports.
    private func group(_ g: StopGroups.Group, _ stats: StatsContent) -> Widget {
        let expander = gtk_expander_new(stats.groupLine(g))!
        let lines = box(true, spacing: 2)
        margins(lines, 4)
        gtk_widget_set_margin_start(lines, 18)
        for line in stats.stopLines(g) {
            let l = label(line, ["monospace"])
            gtk_label_set_selectable(c(l), 1)
            append(lines, l)
        }
        gtk_expander_set_child(c(expander), lines)
        gtk_expander_set_expanded(c(expander), expanded.contains(g.id) ? 1 : 0)
        let id = g.id
        onPointer(expander, "notify::expanded") { [weak self] _ in
            guard let self else { return }
            if gtk_expander_get_expanded(c(expander)) != 0 { expanded.insert(id) } else { expanded.remove(id) }
        }
        return expander
    }
}

/// The legend over the charts: each block's colour and pattern next to its label.
private struct Legend {
    let widget: Widget

    init(_ entries: [(label: String, series: Int)]) {
        let flow = gtk_flow_box_new()!
        gtk_flow_box_set_selection_mode(c(flow), GTK_SELECTION_NONE)
        gtk_flow_box_set_max_children_per_line(c(flow), 8)
        gtk_flow_box_set_column_spacing(c(flow), 12)
        cc_accessible_label(flow, "Legend")
        for e in entries {
            let swatch = cc_swatch_area()!
            gtk_drawing_area_set_content_width(c(swatch), 14)
            gtk_drawing_area_set_content_height(c(swatch), 14)
            gtk_widget_set_valign(swatch, GTK_ALIGN_CENTER)
            let series = e.series
            drawWith(swatch) { cr, width, height in
                ChartPaint.segment(cr, series: series, x: 0, y: 0, width: Double(width), height: Double(height), outline: ChartPaint.foreground(swatch))
            }
            let item = box(false, spacing: 6, [swatch, label(e.label, wrap: false)])
            gtk_flow_box_append(c(flow), item)
        }
        widget = flow
    }
}

/// One stacked bar chart, drawn with cairo: value grid and ticks on the left, one bar per day or hour, a segment per
/// block in its colour and pattern. Hovering a segment tells its block, stops and top sites; the bars' text is the
/// chart's accessible description and is listed under it.
private final class BarChart {
    let widget: Widget
    let bars: StatsBars
    private let stats: StatsContent
    private var plot = (x: 0.0, y: 0.0, width: 0.0, height: 0.0)

    init(_ bars: StatsBars, _ stats: StatsContent, name: String) {
        self.bars = bars
        self.stats = stats
        widget = cc_chart_area()!
        gtk_drawing_area_set_content_height(c(widget), 180)
        gtk_widget_set_hexpand(widget, 1)
        gtk_widget_set_has_tooltip(widget, 1)
        cc_accessible_label(widget, name)
        cc_accessible_description(widget, bars.lines.isEmpty ? "No stops." : bars.lines.joined(separator: "; "))
        drawWith(widget) { [unowned self] cr, width, height in draw(cr, Double(width), Double(height)) }
        onQueryTooltip(widget) { [weak self] x, y, _, tooltip in
            guard let self, let text = tip(x: Double(x), y: Double(y)) else { return false }
            gtk_tooltip_set_text(tooltip, text)
            return true
        }
        // The chart lives as long as its widget.
        let retained = Unmanaged.passRetained(self)
        on(widget, "destroy") { retained.release() }
    }

    private func draw(_ cr: OpaquePointer, _ width: Double, _ height: Double) {
        let fg = ChartPaint.foreground(widget)
        let tickLayouts = bars.ticks.map { cc_layout(widget, "\($0)", 0.85)! }
        defer { tickLayouts.forEach { g_object_unref(UnsafeMutableRawPointer($0)) } }
        let left = Double(tickLayouts.map { ChartPaint.size($0).width }.max() ?? 0) + 8
        let axisHeight = Double(tickLayouts.first.map { ChartPaint.size($0).height } ?? 12) + 4
        plot = (left, 6, max(1, width - left - 2), max(1, height - 6 - axisHeight))
        let scale = plot.height / Double(max(bars.top, 1))

        for (tick, layout) in zip(bars.ticks, tickLayouts) {
            let y = plot.y + plot.height - Double(tick) * scale
            cairo_set_source_rgba(cr, fg.red, fg.green, fg.blue, tick == 0 ? 0.5 : 0.15)
            cairo_set_line_width(cr, 1)
            cairo_move_to(cr, plot.x, y.rounded() + 0.5)
            cairo_line_to(cr, plot.x + plot.width, y.rounded() + 0.5)
            cairo_stroke(cr)
            let size = ChartPaint.size(layout)
            cairo_set_source_rgba(cr, fg.red, fg.green, fg.blue, 0.7)
            cairo_move_to(cr, left - 6 - Double(size.width), y - Double(size.height) / 2)
            pango_cairo_show_layout(cr, layout)
        }

        let slot = plot.width / Double(max(bars.bars.count, 1))
        let barWidth = max(2, (slot * 0.7).rounded())
        for (i, bar) in bars.bars.enumerated() {
            let x = (plot.x + Double(i) * slot + (slot - barWidth) / 2).rounded()
            var bottom = plot.y + plot.height
            for s in bar.segments {
                let h = Double(s.point.stops) * scale
                ChartPaint.segment(cr, series: s.series, x: x, y: bottom - h, width: barWidth, height: h, outline: fg)
                bottom -= h
            }
            guard !bar.axis.isEmpty, let layout = cc_layout(widget, bar.axis, 0.85) else { continue }
            let size = ChartPaint.size(layout)
            cairo_set_source_rgba(cr, fg.red, fg.green, fg.blue, 0.7)
            cairo_move_to(cr, x + barWidth / 2 - Double(size.width) / 2, plot.y + plot.height + 3)
            pango_cairo_show_layout(cr, layout)
            g_object_unref(UnsafeMutableRawPointer(layout))
        }
    }

    /// The tooltip at a point: the segment's block, stops and top sites, or the bar's line between segments.
    private func tip(x: Double, y: Double) -> String? {
        guard plot.width > 0, x >= plot.x, x < plot.x + plot.width, y <= plot.y + plot.height else { return nil }
        let i = Int((x - plot.x) / (plot.width / Double(bars.bars.count)))
        guard i >= 0, i < bars.bars.count else { return nil }
        let bar = bars.bars[i]
        let value = (plot.y + plot.height - y) / plot.height * Double(bars.top)
        if let segment = bars.segment(bar: i, value: value) { return stats.tooltip(segment, bar: bar) }
        return bar.text
    }
}

/// How the charts paint a block: its colour, a pattern on top so blocks differ without colour, and a thin outline.
private enum ChartPaint {
    typealias RGB = StatsSeries.RGB

    /// The widget's text colour (light or dark, as the style says).
    static func foreground(_ widget: Widget) -> RGB {
        var color = GdkRGBA()
        gtk_widget_get_color(widget, &color)
        return (Double(color.red), Double(color.green), Double(color.blue))
    }

    static func size(_ layout: OpaquePointer) -> (width: Int32, height: Int32) {
        var width: Int32 = 0, height: Int32 = 0
        pango_layout_get_pixel_size(layout, &width, &height)
        return (width, height)
    }

    static func segment(_ cr: OpaquePointer, series: Int, x: Double, y: Double, width: Double, height: Double, outline: RGB) {
        guard height > 0, width > 0 else { return }
        let color = StatsSeries.color(series)
        cairo_save(cr)
        cairo_rectangle(cr, x, y, width, height)
        cairo_set_source_rgb(cr, color.red, color.green, color.blue)
        cairo_fill_preserve(cr)
        cairo_clip(cr)
        // The pattern in black or white, whichever stands out on the colour.
        let light = 0.2126 * color.red + 0.7152 * color.green + 0.0722 * color.blue > 0.5
        cairo_set_source_rgba(cr, light ? 0 : 1, light ? 0 : 1, light ? 0 : 1, 0.45)
        cairo_set_line_width(cr, 1.2)
        let step = 5.0
        switch StatsSeries.pattern(series) {
        case .solid:
            break
        case .diagonal, .crosshatch:
            var k = -height
            while k < width + height {
                cairo_move_to(cr, x + k, y + height)
                cairo_line_to(cr, x + k + height, y)
                if StatsSeries.pattern(series) == .crosshatch {
                    cairo_move_to(cr, x + k, y)
                    cairo_line_to(cr, x + k + height, y + height)
                }
                k += step
            }
            cairo_stroke(cr)
        case .horizontal:
            var j = y + height - step / 2
            while j > y {
                cairo_move_to(cr, x, j)
                cairo_line_to(cr, x + width, j)
                j -= step
            }
            cairo_stroke(cr)
        case .vertical:
            var i = x + step / 2
            while i < x + width {
                cairo_move_to(cr, i, y)
                cairo_line_to(cr, i, y + height)
                i += step
            }
            cairo_stroke(cr)
        case .dots:
            var j = y + height - step / 2
            while j > y {
                var i = x + step / 2
                while i < x + width {
                    cairo_new_sub_path(cr)
                    cairo_arc(cr, i, j, 1.1, 0, 2 * .pi)
                    i += step
                }
                j -= step
            }
            cairo_fill(cr)
        }
        cairo_restore(cr)
        cairo_rectangle(cr, x + 0.5, y + 0.5, width - 1, height - 1)
        cairo_set_source_rgba(cr, outline.red, outline.green, outline.blue, 0.55)
        cairo_set_line_width(cr, 1)
        cairo_stroke(cr)
    }
}
