import Foundation

/// Days with work activity (AI sessions, GitHub events, commits) but no foreground record.
///
/// The daemon cannot record without Accessibility permission, and an ad-hoc signed update
/// silently drops that permission. Weekends and holidays have no activity either, so only
/// active days without `focus` spans point at a stopped daemon.
public enum RecordingGap {
    public static func days(in input: ReportInput, calendar: Calendar) -> [String] {
        let day = { (date: Date) -> String in
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
        }
        let recorded = Set(input.spans.filter { $0.name == "focus" }.map { day($0.start) })
        var active = Set(input.spans.filter { $0.name.hasPrefix("gen_ai.") }.map { day($0.start) })
        active.formUnion(input.logs.filter { $0.name == "github.event" || $0.name == "git.commit" }.map { day($0.timestamp) })
        return active.subtracting(recorded).sorted()
    }
}
