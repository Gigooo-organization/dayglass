import Foundation
import Testing
@testable import DayglassCore

@Suite struct WeeklySummaryTests {
    private let utc = DayglassCalendar.gregorian(in: TimeZone(identifier: "UTC")!)

    @Test func flagsActiveDaysWithoutForegroundRecords() {
        let input = ReportInput(
            spans: [
                span("focus", "2026-12-14T09:00:00Z"),
                span("gen_ai.session", "2026-12-14T10:00:00Z"),
                // AI was used but the daemon recorded nothing: permission was lost.
                span("gen_ai.session", "2026-12-15T10:00:00Z"),
            ],
            logs: [
                ObservedLog(name: "github.event", timestamp: date("2026-12-16T03:00:00Z")),
                ObservedLog(name: "dayglass.run", timestamp: date("2026-12-17T03:00:00Z")),
            ]
        )

        // 12/17 has no work activity at all (e.g. a holiday), so it is not a recording gap.
        #expect(RecordingGap.days(in: input, calendar: utc) == ["2026-12-15", "2026-12-16"])
    }

    @Test func summarizesHoursPerProjectAndCategoryForPasting() throws {
        let result = ReportResult(
            time: [
                row("2026-12-14", "STCM", "coding", 3600, ai: 900),
                row("2026-12-15", "STCM", "meeting", 1800, ai: 0),
                row("2026-12-15", "WECS", "communication", 2700, ai: 600),
                row("2026-12-15", nil, "research", 900, ai: 0),
                row("2026-12-16", "WECS", "review", 0, ai: 0),
            ],
            blocks: [],
            questions: []
        )

        let markdown = try ReportRenderer.render(result, format: .md, table: .summary)

        #expect(markdown.contains("2026-12-14〜2026-12-16"))
        #expect(markdown.contains("| STCM | 1.5h | 0.25h |"))
        #expect(markdown.contains("| WECS | 0.75h | 0.17h |"))
        #expect(markdown.contains("| 未割当 | 0.25h | 0h |"))
        #expect(markdown.contains("| 合計 | 2.5h | 0.42h |"))
        #expect(markdown.contains("| 実装 | 1h |"))
        #expect(markdown.contains("| 会議 | 0.5h |"))
        #expect(markdown.contains("| 連絡 | 0.75h |"))
        // Zero-second rows are noise in a weekly report.
        #expect(!markdown.contains("レビュー"))
        // Projects are ordered by hours, with unassigned time last.
        let stcm = try #require(markdown.range(of: "| STCM |"))
        let wecs = try #require(markdown.range(of: "| WECS |"))
        let unassigned = try #require(markdown.range(of: "| 未割当 |"))
        #expect(stcm.lowerBound < wecs.lowerBound && wecs.lowerBound < unassigned.lowerBound)
        #expect(!markdown.contains("⚠️"))
        // AI time is not a subset of the rounded hours (parallel sessions count separately),
        // so the header must not say "of which".
        #expect(markdown.contains("| 案件 | 時間 | AI稼働 |"))
        #expect(!markdown.contains("うちAI"))
    }

    @Test func warnsInsteadOfSilentlyReportingZeroHours() throws {
        let empty = ReportResult(time: [], blocks: [], questions: [])

        let markdown = try ReportRenderer.render(empty, format: .md, table: .summary, recordingGaps: ["2026-12-15", "2026-12-16"])

        #expect(markdown.contains("⚠️"))
        #expect(markdown.contains("2026-12-15, 2026-12-16"))
        #expect(markdown.contains("アクセシビリティ"))
    }

    private func span(_ name: String, _ start: String) -> ObservedSpan {
        ObservedSpan(name: name, start: date(start), end: date(start).addingTimeInterval(600))
    }

    private func row(_ day: String, _ project: String?, _ category: String, _ seconds: Int, ai: Int) -> ReportTimeRow {
        ReportTimeRow(
            day: day, project: project, category: category, seconds: seconds, aiSeconds: ai,
            confidence: project == nil ? "unassigned" : "inferred",
            confirmedSeconds: 0, inferredSeconds: project == nil ? 0 : seconds, unassignedSeconds: project == nil ? seconds : 0,
            projectBasis: "", categoryBasis: ""
        )
    }

    private func date(_ value: String) -> Date {
        ISO8601DateFormatter().date(from: value)!
    }
}
