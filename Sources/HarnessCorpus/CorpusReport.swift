import Foundation
import SwiftHarnessInterop

/// Groups findings so the largest classes of failure come first.
struct CorpusReport {
    var results: [CorpusResult]

    func write(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var lines = Data()
        for result in results.sorted(by: { $0.entry.cardID < $1.entry.cardID }) {
            lines.append(try encoder.encode(result))
            lines.append(10)
        }
        try lines.write(to: directory.appendingPathComponent("results.jsonl"))
        try Data(markdown.utf8).write(to: directory.appendingPathComponent("summary.md"))
    }

    var markdown: String {
        var text = "# Harness corpus\n\n"
        let bySource = Dictionary(grouping: results) { SessionConversion.agent(forFormat: $0.entry.format)?.rawValue ?? $0.entry.format }
        // Every destination gets a column, so a clean one is visible as clean.
        let checks = Set(results.flatMap { $0.findings.map(\.check) } + Destination.all.map { "convert:" + $0.name }).sorted()
        text += "| source | transcripts | clean | " + checks.joined(separator: " | ") + " |\n"
        text += "|" + String(repeating: " --- |", count: checks.count + 3) + "\n"
        for (source, group) in bySource.sorted(by: { $0.key < $1.key }) {
            let clean = group.filter { $0.findings.allSatisfy { $0.severity == .warning } }.count
            let cells = checks.map { check -> String in
                let failing = group.filter { $0.findings.contains { $0.check == check && $0.severity != .warning } }.count
                let warned = group.filter { $0.findings.contains { $0.check == check && $0.severity == .warning } }.count
                return failing == 0 && warned == 0 ? "" : "\(failing)" + (warned > 0 ? " (+\(warned)w)" : "")
            }
            text += "| \(source) | \(group.count) | \(clean) | " + cells.joined(separator: " | ") + " |\n"
        }
        text += "\n## Findings by class\n\n"
        let classes = Dictionary(grouping: results.flatMap { result in result.findings.map { (result, $0) } }) { pair in
            let source = SessionConversion.agent(forFormat: pair.0.entry.format)?.rawValue ?? pair.0.entry.format
            return "\(pair.1.severity.rawValue) · \(source) · \(pair.1.check) · \(pair.1.summary)"
        }
        for (key, members) in classes.sorted(by: { ($0.value.count, $1.key) > ($1.value.count, $0.key) }) {
            text += "- **\(members.count)** \(key)\n"
            for (result, finding) in members.prefix(2) {
                let detail = finding.detail.map { " — " + $0.replacingOccurrences(of: "\n", with: "\n    ") } ?? ""
                text += "  - \(result.entry.cardID.prefix(8)) \(result.entry.sessionID)\(detail)\n"
            }
        }
        let slow = results.sorted { $0.seconds > $1.seconds }.prefix(5)
        text += "\n## Slowest\n\n"
        for result in slow {
            text += String(format: "- %.1fs %@ %@ (%.0f MB, %d files, %d messages)\n",
                           result.seconds, result.entry.format, result.entry.cardID,
                           Double(result.entry.bytes) / 1_000_000, result.entry.fileCount, result.messages)
        }
        return text
    }
}
