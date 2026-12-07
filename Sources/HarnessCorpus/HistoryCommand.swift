import CryptoKit
import Foundation
import SwiftHarnessInterop

/// `harness-corpus history [--archive PATH] [--agent NAME] [--card PREFIX] [--jobs N]`
///
/// Prints one tab-separated line per archived transcript: the card, session
/// and format, a digest of what `decode` returns, and what `history` adds to
/// it. Comparing the digest column of two runs shows whether a change to the
/// library altered the conversation that transfer and resume carry.
enum HistoryCommand {
    static func run(_ arguments: [String]) async throws {
        let options = try Options(arguments)
        let entries = try KandoArchive(url: options.archive).entries().filter { entry in
            let agent = SessionConversion.agent(forFormat: entry.format)?.rawValue ?? entry.format
            return (options.agent.map { $0 == agent } ?? true)
                && (options.card.map { entry.cardID.hasPrefix($0) } ?? true)
        }.prefix(options.limit)

        let lines = await withTaskGroup(of: String.self, returning: [String].self) { group in
            var pending = entries.makeIterator()
            var lines: [String] = []
            func schedule() {
                guard let entry = pending.next() else { return }
                group.addTask { line(entry, archive: options.archive) }
            }
            for _ in 0..<options.jobs { schedule() }
            for await line in group {
                lines.append(line)
                schedule()
            }
            return lines
        }
        print(lines.sorted().joined(separator: "\n"))
        // One card: show where its compactions and subagents sit.
        guard options.card != nil, let entry = entries.first,
              let native = try? KandoArchive(url: options.archive).transcript(entry).archive(),
              let history = try? SessionConversion.history(native) else { return }
        print(outline(history, indent: ""))
    }

    private static func outline(_ history: SessionHistory, indent: String) -> String {
        var lines = history.compactions.map { compaction in
            indent + "compaction before message \(compaction.messageIndex) of \(history.messages.count)"
                + ", summary \(compaction.summary.map { "\($0.count) characters" } ?? "not readable")"
        }
        for agent in history.subagents {
            let place = agent.messageIndex.map { "before message \($0)" } ?? "unplaced"
            lines.append(indent + "subagent \(agent.id) [\(agent.kind ?? "-")] \(agent.title ?? "") "
                + "\(place), call \(agent.toolCallID ?? "-"), \(agent.history.messages.count) messages")
            let nested = outline(agent.history, indent: indent + "  ")
            if !nested.isEmpty { lines.append(nested) }
        }
        return lines.joined(separator: "\n")
    }

    private static func line(_ entry: KandoArchive.Entry, archive url: URL) -> String {
        var columns = [entry.cardID, entry.sessionID, entry.format]
        do {
            let native = try KandoArchive(url: url).transcript(entry).archive()
            columns.append(decodeDigest(native))
            columns.append(historySummary(native))
        } catch {
            columns.append("load-error")
        }
        return columns.joined(separator: "\t")
    }

    private static func decodeDigest(_ native: ArchivedTranscript) -> String {
        do {
            let messages = try SessionConversion.decode(native, requireReadableConversation: false).messages
            return "\(messages.count):" + digest(messages)
        } catch {
            return "decode-error"
        }
    }

    /// Messages, compactions, subagents and the subagents' messages, or how
    /// the main thread differs from `decode` where it should not.
    private static func historySummary(_ native: ArchivedTranscript) -> String {
        do {
            let history = try SessionConversion.history(native)
            let agents = history.allSubagents
            var summary = "messages=\(history.messages.count) compactions=\(history.compactions.count)"
                + " subagents=\(agents.count) subagentMessages=\(agents.reduce(0) { $0 + $1.history.messages.count })"
            let decoded = try? SessionConversion.decode(native, requireReadableConversation: false).messages
            if history.compactions.isEmpty, let decoded, decoded != history.messages { summary += " DIFFERS-FROM-DECODE" }
            if history.compactions.contains(where: { $0.messageIndex > history.messages.count }) { summary += " BAD-INDEX" }
            if agents.contains(where: { ($0.messageIndex ?? 0) < 0 }) { summary += " BAD-INDEX" }
            return summary
        } catch {
            return "history-error: \(error.localizedDescription)"
        }
    }

    private static func digest<Value: Encodable>(_ value: Value) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return "unencodable" }
        return SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
