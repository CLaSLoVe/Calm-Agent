import Charts
import SwiftUI

private func usd(_ amount: Double) -> String {
    if amount > 0 && amount < 0.0001 { return "<$0.0001" }
    return amount.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US"))
        .precision(.fractionLength(amount > 0 && amount < 0.01 ? 4 : 2)))
}

struct TokenUsageRow: View {
    @ObservedObject private var usage = ModelUsage.shared

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "chart.xyaxis.line").frame(width: 16)
            Text("Model usage")
            Spacer()
            TimelineView(.everyMinute) { clock in
                let day = usage.day(at: clock.date)
                let total = day.models.isEmpty ? nil : day.total.formatted(.number.notation(.compactName)) + " tokens"
                let cost = day.estimatedCost.map { "≈ " + usd($0) }
                if total != nil || cost != nil {
                    Text(["Today", total, cost].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                        .help("Today’s tokens and estimated OpenAI cost in USD")
                }
            }
            Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
        }
        .font(.system(size: 13, weight: .medium)).frame(height: 24).contentShape(Rectangle())
    }
}

struct TokenUsageView: View {
    private enum Metric: String, CaseIterable {
        case tokens = "Tokens", cost = "Cost", cache = "Cache"

        var columns: [String] {
            switch self {
            case .tokens: ["Input", "Output", "Total"]
            case .cost: ["Total tokens", "Priced tokens", "Est. USD"]
            case .cache: ["Measured input", "Cached", "Hit rate"]
            }
        }

        func values(_ tokens: ModelUsage.Tokens) -> [String] {
            switch self {
            case .tokens: [tokens.input.formatted(), tokens.output.formatted(), tokens.total.formatted()]
            case .cost: [tokens.total.formatted(), tokens.estimate?.tokens.formatted() ?? "—",
                         tokens.estimate.map { usd($0.dollars) } ?? "—"]
            case .cache: [tokens.cache?.input.formatted() ?? "—", tokens.cache?.hits.formatted() ?? "—",
                          tokens.cache?.rate?.formatted(.percent.precision(.fractionLength(1))) ?? "—"]
            }
        }

        func amount(_ day: ModelUsage.Day) -> Double? {
            switch self {
            case .tokens: day.models.isEmpty ? nil : Double(day.total)
            case .cost: day.estimatedCost
            case .cache: day.tokens.cache?.rate
            }
        }

        func display(_ day: ModelUsage.Day) -> String {
            switch self {
            case .tokens: day.models.isEmpty ? "—" : day.total.formatted()
            case .cost: day.estimatedCost.map(usd) ?? "—"
            case .cache: day.tokens.cache?.rate?.formatted(.percent.precision(.fractionLength(1))) ?? "—"
            }
        }

        func detail(_ day: ModelUsage.Day) -> String {
            let tokens = day.tokens
            switch self {
            case .tokens:
                if day.models.isEmpty { return "No tokens reported" }
                return "\(tokens.input.formatted()) input  ·  \(tokens.output.formatted()) output" + (day.missingTokens ? "  ·  Partial" : "")
            case .cost:
                guard day.estimatedCost != nil else { return "No OpenAI cost estimate available" }
                let partial = day.partial || (tokens.estimate?.tokens ?? 0) < tokens.total
                return "Estimated OpenAI cost in USD" + (partial ? "  ·  Partial" : "")
            case .cache:
                guard let cache = tokens.cache, cache.input > 0 else { return "No cache data reported" }
                let partial = day.missingTokens || cache.input < tokens.input
                return "\(cache.hits.formatted()) cached of \(cache.input.formatted()) measured input tokens" + (partial ? "  ·  Partial" : "")
            }
        }
    }

    @ObservedObject private var usage = ModelUsage.shared
    @State private var range = 7
    @State private var metric = Metric.tokens
    @State private var hovered: Int?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.calmReducedMotion) private var reduced
    @Namespace private var selection

    var body: some View {
        TimelineView(.everyMinute) { clock in
            let days = usage.history(count: range, ending: clock.date)
            let summary = ModelUsage.Day.combined(days)
            let index = hovered.flatMap { days.indices.contains($0) ? $0 : nil }
            let selected = index.map { days[$0] } ?? summary
            let models = summary.models.keys.sorted()
            VStack(alignment: .leading, spacing: 18) {
                controls
                if days.isEmpty {
                    ContentUnavailableView("No usage yet", systemImage: "chart.xyaxis.line",
                        description: Text("Usage appears when a model reports its token count."))
                        .frame(height: 250).accessibilityIdentifier("usage-empty")
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(metric.display(selected))
                                .font(.system(size: 28, weight: .semibold, design: .rounded)).monospacedDigit()
                                .accessibilityIdentifier("usage-total")
                            if metric == .cache { Text("hit rate").foregroundStyle(.secondary) }
                            Spacer()
                            Text(index == nil ? "Last \(range) days" : selected.date.formatted(.dateTime.month(.abbreviated).day()))
                                .foregroundStyle(.secondary)
                        }
                        Text(metric.detail(selected)).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if metric.amount(summary) != nil {
                            ZStack {
                                plot(days, models: models, index: index)
                                    .id("\(metric.rawValue)-\(range)")
                                    .transition(.opacity)
                            }
                            .animation(CalmMotion.animation(reduced: reduced), value: range)
                            .animation(CalmMotion.animation(reduced: reduced), value: metric)
                        }
                    }
                    .padding(18).background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 19))
                    if !models.isEmpty {
                        ZStack { breakdown(selected, models: models).id(metric).transition(.opacity) }
                            .animation(CalmMotion.animation(reduced: reduced), value: metric)
                    }
                    if metric == .cache {
                        Text("Hit rate uses only requests that report cached tokens. Cached tokens are already included in input.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if metric == .cost && (summary.tokens.estimate?.tokens ?? 0) < summary.total {
                        Text("Unpriced usage is excluded. Older estimates may only be available as daily totals.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var controls: some View {
        HStack(spacing: 5) {
            Picker("Usage metric", selection: $metric) {
                ForEach(Metric.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 236).accessibilityIdentifier("usage-metric")
            .onChange(of: metric) { _, _ in hovered = nil }
            Spacer()
            ForEach([7, 30], id: \.self) { count in
                Button {
                    hovered = nil
                    range = count
                } label: {
                    Text("\(count) days").font(.system(size: 12, weight: .medium))
                        .foregroundStyle(range == count ? Color.primary : Color.secondary)
                        .padding(.horizontal, 12).frame(height: 26)
                        .background {
                            if range == count {
                                Capsule().fill(.primary.opacity(0.075)).matchedGeometryEffect(id: "range", in: selection)
                            }
                        }
                        .contentShape(Rectangle())
                }.buttonStyle(CalmButtonStyle()).accessibilityIdentifier("usage-range-\(count)")
                    .accessibilityAddTraits(range == count ? [.isSelected] : [])
            }
        }.animation(CalmMotion.animation(reduced: reduced), value: range)
    }

    private func color(_ index: Int) -> Color {
        let colors: [Color] = scheme == .dark
            ? [Color(red: 0.73, green: 0.66, blue: 1), Color(red: 0.38, green: 0.83, blue: 0.76), .orange, .pink, .blue]
            : [Color(red: 0.40, green: 0.33, blue: 0.73), Color(red: 0.08, green: 0.52, blue: 0.48), .orange, .pink, .blue]
        return colors[index % colors.count]
    }

    private func axisLabel(_ value: Double) -> String {
        switch metric {
        case .tokens: value.formatted(.number.notation(.compactName))
        case .cost: usd(value)
        case .cache: value.formatted(.percent.precision(.fractionLength(0)))
        }
    }

    private func plot(_ days: [ModelUsage.Day], models: [String], index: Int?) -> some View {
        let domain = (days.count - range)...(days.count - 1)
        let ticks = range == 7 ? Array(domain) : [0, 6, 12, 18, 24, 29].map { domain.lowerBound + $0 }
        return Chart {
            if let index {
                RuleMark(x: .value("Day", index))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 4])).foregroundStyle(.secondary.opacity(0.35))
            }
            if metric == .tokens {
                ForEach(models.indices, id: \.self) { series in
                    let model = models[series]
                    ForEach(days.indices, id: \.self) { i in
                        let total = days[i].models[model]?.total ?? 0
                        LineMark(x: .value("Day", i), y: .value("Tokens", Double(total)), series: .value("Model", model))
                            .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                            .foregroundStyle(color(series))
                            .accessibilityLabel("\(model), \(days[i].date.formatted(date: .abbreviated, time: .omitted))")
                        if i == index || days.count <= 7 {
                            PointMark(x: .value("Day", i), y: .value("Tokens", Double(total)))
                                .symbolSize(i == index ? 58 : 18).foregroundStyle(color(series))
                        }
                    }
                }
            } else {
                ForEach(days.indices, id: \.self) { i in
                    if let amount = metric.amount(days[i]) {
                        let tint = color(metric == .cost ? 0 : 1).opacity(index == nil || i == index ? 0.9 : 0.35)
                        if amount == 0 {
                            PointMark(x: .value("Day", i), y: .value(metric.rawValue, 0.0)).foregroundStyle(tint)
                        } else {
                            BarMark(x: .value("Day", i), y: .value(metric.rawValue, amount), width: .fixed(range == 7 ? 26 : 8))
                                .cornerRadius(3).foregroundStyle(tint)
                                .accessibilityLabel(days[i].date.formatted(date: .abbreviated, time: .omitted))
                                .accessibilityValue(metric.display(days[i]))
                        }
                    }
                }
            }
        }
        .chartXScale(domain: domain, range: .plotDimension(startPadding: 22, endPadding: 22))
        .chartYScale(domain: .automatic(includesZero: true, dataType: Double.self) { values in
            if metric == .cache { values.append(1) }
        })
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { mark in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 4]))
                if let value = mark.as(Double.self) {
                    AxisValueLabel(anchor: .trailing) { Text(axisLabel(value)).font(.caption) }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                if let plot = proxy.plotFrame {
                    let bounds = geometry[plot]
                    ForEach(ticks, id: \.self) { tick in
                        if let x = proxy.position(forX: tick),
                           let date = Calendar.current.date(byAdding: .day, value: tick, to: days[0].date) {
                            Text(date.formatted(.dateTime.month(.abbreviated).day()))
                                .font(.caption).foregroundStyle(.secondary).fixedSize()
                                .position(x: bounds.minX + x, y: bounds.maxY + 13)
                        }
                    }
                }
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if case .active(let point) = phase, let frame = proxy.plotFrame,
                           let x: Double = proxy.value(atX: point.x - geometry[frame].minX) {
                            hovered = days.indices.contains(Int(x.rounded())) ? Int(x.rounded()) : nil
                        } else {
                            hovered = nil
                        }
                    }
            }
        }
        .padding(.bottom, 20).frame(height: 178).accessibilityIdentifier("usage-lines")
    }

    private func breakdown(_ day: ModelUsage.Day, models: [String]) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 13) {
            GridRow {
                Text("Model").frame(maxWidth: .infinity, alignment: .leading)
                ForEach(metric.columns, id: \.self) { Text($0) }
            }.font(.system(size: 11)).foregroundStyle(.secondary)
            ForEach(models.indices, id: \.self) { index in
                let name = models[index]
                let values = metric.values(day.models[name] ?? ModelUsage.Tokens())
                Divider().opacity(0.5)
                GridRow {
                    HStack(spacing: 8) {
                        if metric == .tokens { Circle().fill(color(index)).frame(width: 8, height: 8) }
                        Text(name).lineLimit(1).truncationMode(.middle).help(name)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Text(values[0]).foregroundStyle(.secondary)
                    Text(values[1]).foregroundStyle(.secondary)
                    Text(values[2]).fontWeight(.medium)
                }
            }
        }.font(.system(size: 12).monospacedDigit()).padding(.horizontal, 6)
    }
}
