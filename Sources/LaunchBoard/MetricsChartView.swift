import SwiftUI
import Charts
import LaunchBoardCore

/// Prepared chart series for one history: line segments that never cross unmeasured time, and the unmeasured spans themselves.
struct HistorySeries {
    let cpu: [ChartSegmenter.Segment]
    let rss: [ChartSegmenter.Segment]
    let gaps: [ClosedRange<Date>]
    let rssGaps: [ClosedRange<Date>]
    let cpuAverage: Double?
    let cpuMax: Double?
    let latestRSS: Double?
    /// Share of the requested window that has a CPU value.
    let coverage: Double

    init(_ history: MetricHistory, sampleInterval: TimeInterval) {
        // A point may be missing (absent) or present with nil values. Joining is allowed across at most one missed tick.
        let maxGap = history.resolution == .minute ? 90 : max(sampleInterval * 1.6, 15)
        let cpuPoints = history.points.map { ChartPoint(date: $0.end, value: $0.cpuPercent) }
        let rssPoints = history.points.map { ChartPoint(date: $0.end, value: $0.rssBytes.map { Double($0) / 1_048_576 }) }
        cpu = ChartSegmenter.segments(cpuPoints, maxGap: maxGap)
        rss = ChartSegmenter.segments(rssPoints, maxGap: maxGap)
        var spans = ChartSegmenter.gaps(cpuPoints, maxGap: maxGap)
        // Leading and trailing unmeasured time (before the first and after the last value) is also a gap, e.g. a Mac that went offline.
        let measured = history.points.filter { $0.cpuPercent != nil }
        if let first = measured.first?.end, first.timeIntervalSince(history.since) > maxGap { spans.insert(history.since...first, at: 0) }
        if let last = measured.last?.end, history.until.timeIntervalSince(last) > maxGap { spans.append(last...history.until) }
        if measured.isEmpty, history.since < history.until { spans = [history.since...history.until] }
        gaps = spans
        rssGaps = ChartSegmenter.gaps(rssPoints, maxGap: maxGap)
        cpuAverage = MetricMath.weightedCPUAverage(history.points)
        cpuMax = history.points.compactMap { $0.cpuMaxPercent ?? $0.cpuPercent }.max()
        latestRSS = rssPoints.last(where: { $0.value != nil })?.value
        let window = history.until.timeIntervalSince(history.since)
        let measuredSeconds = history.points.reduce(0.0) { $0 + ($1.cpuPercent == nil ? 0 : $1.end.timeIntervalSince($1.start)) }
        coverage = window > 0 ? min(1, measuredSeconds / window) : 0
    }
}

struct MetricsChartView: View {
    @ObservedObject var model: BoardModel
    let row: BoardRow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("기간", selection: $model.chart.range) {
                ForEach(HistoryRange.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            Text("주 PID만 측정 · 자식 프로세스 제외 · CPU는 코어 1개 = 100%").font(.caption).foregroundStyle(.secondary)
            switch model.chart.rowID == row.id ? model.chart.phase : .idle {
            case .idle, .loading:
                ProgressView("이력을 불러오는 중…").frame(maxWidth: .infinity, minHeight: 120)
            case let .unavailable(text), let .failed(text):
                ContentUnavailableView {
                    Label("부하 이력 없음", systemImage: "chart.xyaxis.line")
                } description: {
                    Text(text)
                } actions: {
                    Button("다시 시도") { model.loadHistory(force: true) }
                }
            case let .loaded(history, offset):
                charts(history, clockOffset: offset)
            }
        }
        .task(id: "\(row.id)#\(model.chart.range.rawValue)") {
            model.loadHistory(force: true)
            // Refresh while visible; each load waits for the previous one, so slow servers never stack requests.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                if Task.isCancelled { break }
                model.loadHistory(force: true)
            }
        }
    }

    @ViewBuilder func charts(_ history: MetricHistory, clockOffset: TimeInterval) -> some View {
        let series = HistorySeries(history, sampleInterval: model.sampleInterval(for: row))
        VStack(alignment: .leading, spacing: 12) {
            Text(summary(series, history)).font(.callout).fixedSize(horizontal: false, vertical: true)
            if history.points.isEmpty {
                Text("이 기간에 기록된 표본이 없습니다. 수집 전이거나 보관 기간이 지났습니다.").font(.callout).foregroundStyle(.secondary)
            } else {
                chart(title: "CPU (%)", segments: series.cpu, gaps: series.gaps, history: history, unit: "%", zeroBaseline: true)
                chart(title: "메모리 RSS (MB)", segments: series.rss, gaps: series.rssGaps, history: history, unit: "MB", zeroBaseline: false)
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2).fill(.gray.opacity(0.18)).frame(width: 14, height: 10)
                        .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(.gray.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [2, 2])))
                        .accessibilityHidden(true)
                    Text("측정 안 됨 · 잠자기, 수집 실패, 연결 끊김, 프로세스 교체 구간이며 0으로 보간하지 않습니다.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(footer(history, clockOffset: clockOffset)).font(.caption).foregroundStyle(.secondary)
        }
    }

    func chart(title: String, segments: [ChartSegmenter.Segment], gaps: [ClosedRange<Date>], history: MetricHistory, unit: String, zeroBaseline: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Chart {
                ForEach(Array(gaps.enumerated()), id: \.offset) { _, gap in
                    RectangleMark(xStart: .value("시작", gap.lowerBound), xEnd: .value("끝", gap.upperBound))
                        .foregroundStyle(.gray.opacity(0.14))
                        .accessibilityLabel("측정 안 됨")
                        .accessibilityValue("\(gap.lowerBound.formatted(date: .omitted, time: .shortened))부터 \(gap.upperBound.formatted(date: .omitted, time: .shortened))까지")
                }
                ForEach(segments) { segment in
                    if segment.points.count == 1, let point = segment.points.first {
                        // A lone sample has no neighbour to join; show it as a dot instead of hiding it.
                        PointMark(x: .value("시각", point.date), y: .value(title, point.value)).symbolSize(12)
                    } else {
                        ForEach(Array(segment.points.enumerated()), id: \.offset) { _, point in
                            LineMark(x: .value("시각", point.date), y: .value(title, point.value), series: .value("구간", segment.id))
                                .interpolationMethod(.linear)
                        }
                    }
                }
            }
            .chartXScale(domain: history.since...history.until)
            .chartYScale(domain: .automatic(includesZero: zeroBaseline))
            .chartYAxisLabel(unit)
            .frame(height: 120)
            .accessibilityLabel(title)
        }
    }

    func summary(_ series: HistorySeries, _ history: MetricHistory) -> String {
        guard series.cpuAverage != nil || series.latestRSS != nil else { return "이 기간에는 측정값이 없습니다." }
        var parts: [String] = []
        if let average = series.cpuAverage { parts.append("CPU 평균 \(MetricFormat.cpu(average))") }
        if let max = series.cpuMax { parts.append("최대 \(MetricFormat.cpu(max))") }
        if let rss = series.latestRSS { parts.append("최근 메모리 \(MetricFormat.memory(bytes: rss * 1_048_576))") }
        parts.append("기간 중 \(MetricFormat.percent(series.coverage))% 측정")
        return parts.joined(separator: " · ")
    }

    /// Names the clock the time axis uses. History windows are requested in the server's own clock.
    func footer(_ history: MetricHistory, clockOffset: TimeInterval) -> String {
        var parts = [history.resolution == .minute ? "1분 집계(평균)" : "원본 표본", row.server.name]
        if !row.server.isLocal {
            let seconds = MetricFormat.wholeSeconds(clockOffset) ?? 0
            parts.append(abs(seconds) >= 2 ? "시간축은 서버 시계 기준 · 이 Mac보다 \(abs(seconds))초 \(seconds > 0 ? "빠름" : "느림")" : "시간축은 서버 시계 기준")
        }
        if history.truncated { parts.append("표본이 많아 최근 일부만 표시") }
        if !row.current { parts.append("서버 연결이 끊겨 마지막 관측까지만 표시") }
        return parts.joined(separator: " · ")
    }
}
