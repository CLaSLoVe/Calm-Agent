import Charts
import SwiftUI

struct TokenUsageRow: View {
    @ObservedObject private var usage = ModelUsage.shared

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "chart.xyaxis.line").frame(width: 16)
            Text("Token usage")
            Spacer()
            TimelineView(.everyMinute) { clock in
                let day = usage.day(at: clock.date)
                let cost = day.dollars.formatted(.currency(code: "USD").precision(.fractionLength(2)))
                Text(day.partial ? "Today ≈ \(cost) · partial" : "Today ≈ \(cost)")
                    .font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                    .help("Estimated OpenAI cost across all modes today")
            }
            Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
        }
        .font(.system(size: 13, weight: .medium)).frame(height: 24).contentShape(Rectangle())
    }
}

struct TokenUsageView: View {
    @ObservedObject private var usage = ModelUsage.shared
    @State private var range = 7
    @State private var hovered: Int?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TimelineView(.everyMinute) { clock in
            let days = usage.history(count: range, ending: clock.date)
            let models = Set(days.flatMap { $0.models.keys }).sorted()
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("Daily tokens").font(.system(size: 13, weight: .medium))
                    Spacer()
                    ForEach([7, 30], id: \.self) { count in
                        Button {
                            hovered = nil
                            range = count
                        } label: {
                            Text("\(count) days").font(.system(size: 12, weight: .medium))
                                .foregroundStyle(range == count ? Color.primary : Color.secondary)
                                .padding(.horizontal, 12).frame(height: 26)
                                .background(.primary.opacity(range == count ? 0.075 : 0), in: Capsule())
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("usage-range-\(count)")
                            .accessibilityAddTraits(range == count ? [.isSelected] : [])
                    }
                }
                if models.isEmpty {
                    ContentUnavailableView("No token data yet", systemImage: "chart.xyaxis.line",
                        description: Text("Usage appears when a model reports its token count."))
                        .frame(height: 250).accessibilityIdentifier("usage-empty")
                } else {
                    let index = hovered.flatMap { days.indices.contains($0) ? $0 : nil } ?? days.count - 1
                    let day = days[index]
                    VStack(alignment: .leading, spacing: 20) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(day.total.formatted())
                                .font(.system(size: 28, weight: .semibold, design: .rounded)).monospacedDigit()
                            Text(day.date.formatted(.dateTime.month(.abbreviated).day()))
                                .font(.system(size: 13)).foregroundStyle(.secondary)
                            if day.missingTokens { Text("Partial").font(.caption).foregroundStyle(.secondary) }
                        }
                        plot(days, models: models, index: index)
                    }
                    .padding(18).background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 19))
                    breakdown(day, models: models)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func color(_ index: Int) -> Color {
        let colors: [Color] = scheme == .dark
            ? [Color(red: 0.73, green: 0.66, blue: 1), Color(red: 0.38, green: 0.83, blue: 0.76), .orange, .pink, .blue]
            : [Color(red: 0.40, green: 0.33, blue: 0.73), Color(red: 0.08, green: 0.52, blue: 0.48), .orange, .pink, .blue]
        return colors[index % colors.count]
    }

    private func plot(_ days: [ModelUsage.Day], models: [String], index: Int) -> some View {
        let domain = (days.count - range)...(days.count - 1)
        let ticks = range == 7 ? Array(domain) : [0, 6, 12, 18, 24, 29].map { domain.lowerBound + $0 }
        return Chart {
            RuleMark(x: .value("Day", index))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 4])).foregroundStyle(.secondary.opacity(0.35))
            ForEach(models.indices, id: \.self) { series in
                let model = models[series]
                ForEach(days.indices, id: \.self) { i in
                    let total = days[i].models[model]?.total ?? 0
                    LineMark(x: .value("Day", i), y: .value("Tokens", total), series: .value("Model", model))
                        .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                        .foregroundStyle(color(series))
                        .accessibilityLabel("\(model), \(days[i].date.formatted(date: .abbreviated, time: .omitted))")
                    if i == index || days.count <= 7 {
                        PointMark(x: .value("Day", i), y: .value("Tokens", total))
                            .symbolSize(i == index ? 58 : 18).foregroundStyle(color(series))
                    }
                }
            }
        }
        .chartXScale(domain: domain, range: .plotDimension(startPadding: 22, endPadding: 22))
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { mark in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 4]))
                if let value = mark.as(Double.self) {
                    AxisValueLabel { Text(value.formatted(.number.notation(.compactName))).font(.caption) }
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
        .padding(.bottom, 20).frame(height: 188).accessibilityIdentifier("usage-lines")
    }

    private func breakdown(_ day: ModelUsage.Day, models: [String]) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 16, verticalSpacing: 14) {
            GridRow {
                Text("Model").frame(maxWidth: .infinity, alignment: .leading)
                Text("Input")
                Text("Output")
                Text("Total")
            }.font(.system(size: 11)).foregroundStyle(.secondary)
            ForEach(models.indices, id: \.self) { index in
                let name = models[index]
                let tokens = day.models[name] ?? ModelUsage.Tokens()
                Divider().opacity(0.5)
                GridRow {
                    HStack(spacing: 8) {
                        Circle().fill(color(index)).frame(width: 8, height: 8)
                        Text(name).lineLimit(1).truncationMode(.middle).help(name)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Text(tokens.input.formatted()).foregroundStyle(.secondary)
                    Text(tokens.output.formatted()).foregroundStyle(.secondary)
                    Text(tokens.total.formatted()).fontWeight(.medium)
                }
            }
        }.font(.system(size: 12).monospacedDigit()).padding(.horizontal, 6)
    }
}
