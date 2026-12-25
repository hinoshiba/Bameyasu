import Charts
import SwiftUI

struct HistoryView: View {
    @EnvironmentObject private var history: HistoryStore
    @State private var deleteFailed = false

    var body: some View {
        NavigationStack {
            ZStack {
                WorkspaceBackground()
                if !history.isLoaded {
                    ScrollView {
                        HistoryUnavailableView()
                            .padding()
                    }
                } else if history.rows.isEmpty {
                    ContentUnavailableView {
                        Label(L10n.text("まだ記録がありません", "No history yet"), systemImage: "chart.xyaxis.line")
                    } description: {
                        Text(L10n.text("仕事場をチェックすると、改善前後をここで比べられます。", "Run a workspace check to compare before and after."))
                    }
                } else {
                    let displayedRows = history.rows
                    List {
                        Section {
                            historyChart
                                .listRowBackground(Color.clear)
                                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 16, trailing: 16))
                        }

                        Section(L10n.text("すべてのチェック", "All checks")) {
                            ForEach(displayedRows) { row in
                                let assessment = row.assessment
                                let selection = row.id
                                NavigationLink {
                                    HistoryDetailView(selection: selection)
                                } label: {
                                    HStack(spacing: 13) {
                                        ZStack {
                                            Circle()
                                                .fill((row.hasSufficientCoverage ? WorkspaceColor.score(assessment.score) : Color.secondary).opacity(0.13))
                                            Text(row.hasSufficientCoverage ? "\(assessment.score)" : "—")
                                                .font(.headline.monospacedDigit())
                                                .foregroundStyle(row.hasSufficientCoverage ? WorkspaceColor.score(assessment.score) : Color.secondary)
                                        }
                                        .frame(width: 48, height: 48)

                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(assessment.measuredAt, format: .dateTime.year().month().day().hour().minute())
                                                .font(.subheadline.weight(.semibold))
                                            Text(assessment.recommendations.first?.title ?? L10n.text("改善項目なし", "No action needed"))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                            }
                            .onDelete { offsets in
                                deleteFailed = !history.delete(at: offsets, from: displayedRows)
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle(L10n.text("記録", "History"))
            .alert(L10n.text("記録を削除できませんでした", "Couldn’t delete this check"), isPresented: $deleteFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(L10n.text("記録は変更されていません。もう一度お試しください。", "History is unchanged. Please try again."))
            }
        }
    }

    private var historyChart: some View {
        let scored = history.trend
        return VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("整い度の変化", "Readiness over time"))
                .font(.headline)
            if scored.isEmpty {
                Text(L10n.text("光と姿勢を確認した記録ができると、ここに変化を表示します。", "Complete light and ergonomics checks to see a trend here."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 100, alignment: .center)
            } else {
                Chart(scored) { row in
                    let assessment = row.assessment
                    LineMark(
                        x: .value(L10n.text("日時", "Date"), assessment.measuredAt),
                        y: .value(L10n.text("整い度", "Readiness"), assessment.score)
                    )
                    .foregroundStyle(WorkspaceColor.ember)
                    .interpolationMethod(.catmullRom)

                    PointMark(
                        x: .value(L10n.text("日時", "Date"), assessment.measuredAt),
                        y: .value(L10n.text("整い度", "Readiness"), assessment.score)
                    )
                    .foregroundStyle(WorkspaceColor.score(assessment.score))
                }
                .chartYScale(domain: 0...100)
                .chartYAxis {
                    AxisMarks(values: [0, 50, 100])
                }
                .frame(height: 180)
                .accessibilityLabel(L10n.text("直近14回の環境の整い度", "Workspace readiness for the latest 14 checks"))
            }
        }
        .workspaceCard()
    }
}

private struct HistoryDetailView: View {
    @EnvironmentObject private var history: HistoryStore
    let selection: HistoryStore.Row.ID

    var body: some View {
        ZStack {
            WorkspaceBackground()
            ScrollView {
                if !history.isLoaded {
                    HistoryUnavailableView().padding()
                } else if let assessment = history.assessment(for: selection) {
                    VStack(spacing: 18) {
                        if assessment.hasSufficientCoverage {
                            ScoreOrb(score: assessment.score, diameter: 148)
                        } else {
                            InsufficientCoverageOrb(diameter: 148)
                        }
                        Text(assessment.measuredAt, format: .dateTime.year().month().day().hour().minute())
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        ForEach(assessment.metrics) { MetricCard(metric: $0) }
                        Text(L10n.formatted("評価アルゴリズム v%@", "Scoring algorithm v%@", assessment.algorithmVersion))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(20)
                } else {
                    ContentUnavailableView {
                        Label(L10n.text("この記録はありません", "This check is no longer available"), systemImage: "clock")
                    }
                }
            }
        }
        .navigationTitle(L10n.text("チェック結果", "Check result"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct HistoryUnavailableView: View {
    @EnvironmentObject private var history: HistoryStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(L10n.text("記録を読み込めません", "History unavailable"), systemImage: "exclamationmark.triangle")
                .font(.headline)
            Text(history.loadState == .unrecognizedFormat
                ? L10n.text(
                    "記録の形式を認識できません。元の記録はそのままです。新しい結果は共有できますが、保存はできません。設定の「サポート」からお問い合わせください。",
                    "The history format is unrecognized. Your records are unchanged. You can share new results, but saving is unavailable. For help, open Support in Settings."
                )
                : L10n.text(
                    "記録を読み込むまで新しい結果は保存できません。端末のロックを解除してから再読み込みしてください。",
                    "New checks can’t be saved until your history loads. Unlock your device and reload."
                ))
                .fixedSize(horizontal: false, vertical: true)
            Button(L10n.text("再読み込み", "Reload")) { history.loadIfNeeded() }
                .buttonStyle(.bordered)
        }
        .workspaceCard()
    }
}
