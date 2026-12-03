import Foundation
import SwiftHarnessInterop

/// Locates the first place two conversations disagree, in words a person can scan.
enum ConversationDiff {
    struct Difference {
        var summary: String
        var detail: String
    }

    typealias Message = TransferConversation.Message

    /// Compares what `SessionConversion.matchesReadableHistory` compares. A
    /// destination with native tools regroups blocks, so its differences are
    /// located block by block.
    static func readable(_ actual: [Message], _ expected: [Message]) -> Difference? {
        if SessionConversion.matchesReadableHistory(.init(messages: actual), .init(messages: expected)) { return nil }
        if actual.contains(where: { !$0.blocks.isEmpty }) {
            return messages(units(actual), units(expected)) ?? .init(summary: "blocks regrouped", detail: "")
        }
        return messages(actual, expected) ?? .init(summary: "blocks regrouped", detail: "")
    }

    /// Each block as its own message, with its message's role and time.
    private static func units(_ messages: [Message]) -> [Message] {
        messages.flatMap { message in
            message.blocks.isEmpty ? [message] : message.blocks.map { .init(role: message.role, text: $0.text, date: message.date, blocks: [$0]) }
        }
    }

    private static func messages(_ actual: [Message], _ expected: [Message]) -> Difference? {
        for (index, pair) in zip(actual, expected).enumerated() {
            let (lhs, rhs) = pair
            if lhs.role != rhs.role {
                return .init(
                    summary: "role differs",
                    detail: "#\(index): \(lhs.role) vs expected \(rhs.role)\n" + context(actual, expected, index)
                )
            }
            if lhs.text != rhs.text {
                return .init(summary: "text differs", detail: "#\(index) (\(rhs.role)): " + textDifference(lhs.text, rhs.text))
            }
            if abs(lhs.date.timeIntervalSince(rhs.date)) >= 0.001_001 {
                return .init(
                    summary: "date differs",
                    detail: "#\(index): \(lhs.date.timeIntervalSince1970) vs expected \(rhs.date.timeIntervalSince1970)"
                )
            }
        }
        guard actual.count != expected.count else { return nil }
        let index = min(actual.count, expected.count)
        return .init(
            summary: actual.count < expected.count ? "messages dropped" : "messages added",
            detail: "\(actual.count) vs expected \(expected.count); first extra #\(index): "
                + snippet((actual.count > index ? actual[index] : expected[index]).text)
        )
    }

    /// Tool structure, in order, regardless of how messages group it.
    static func blocks(_ actual: [Message], _ expected: [Message]) -> Difference? {
        func tools(_ messages: [Message]) -> [TransferConversation.Block] {
            messages.flatMap { $0.foldingImages().blocks.filter(\.isTool).map(\.withPortableID) }
        }
        let lhs = tools(actual), rhs = tools(expected)
        guard lhs != rhs else { return nil }
        if lhs.isEmpty { return .init(summary: "all tool blocks labelled as text", detail: "\(rhs.count) expected") }
        let index = zip(lhs, rhs).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(lhs.count, rhs.count)
        let summary = lhs.count < rhs.count ? "tool blocks flattened to text" : "tool blocks changed"
        return .init(summary: summary, detail: "\(lhs.count) vs expected \(rhs.count); first at #\(index): "
            + (index < lhs.count ? kind(lhs[index]) : "-") + " vs " + (index < rhs.count ? kind(rhs[index]) : "-"))
    }

    /// Images the destination kept, against the source's.
    static func images(_ actual: [Message], _ expected: [Message]) -> Difference? {
        func count(_ messages: [Message]) -> Int { messages.reduce(0) { $0 + $1.blocks.filter(\.isImage).count } }
        let kept = count(actual), total = count(expected)
        guard kept < total else { return nil }
        return .init(summary: kept == 0 ? "images as placeholders" : "some images as placeholders",
                     detail: "\(kept) of \(total) kept")
    }

    // MARK: - Formatting

    private static func kind(_ block: TransferConversation.Block) -> String {
        switch block {
        case .text: "text"
        case .toolUse(_, let name, _): "use:" + name
        case .toolResult(_, _, let isError): isError ? "result!" : "result"
        case .image: "image"
        }
    }

    private static func context(_ actual: [Message], _ expected: [Message], _ index: Int) -> String {
        "  actual:   " + snippet(actual[index].text) + "\n  expected: " + snippet(expected[index].text)
    }

    static func textDifference(_ actual: String, _ expected: String) -> String {
        let lhs = Array(actual), rhs = Array(expected)
        var prefix = 0
        while prefix < lhs.count, prefix < rhs.count, lhs[prefix] == rhs[prefix] { prefix += 1 }
        let start = max(0, prefix - 40)
        func window(_ characters: [Character]) -> String {
            let end = min(characters.count, prefix + 80)
            return start < end ? String(characters[start..<end]).debugDescription : "\"\""
        }
        return "lengths \(lhs.count)/\(rhs.count), first change at \(prefix)\n  actual:   \(window(lhs))\n  expected: \(window(rhs))"
    }

    static func snippet(_ text: String, limit: Int = 160) -> String {
        String(text.prefix(limit)).debugDescription
    }
}

/// Signs that a source decoder let through something it should not have, or
/// lost something it should have kept. No oracle exists for real sessions,
/// so these are leads, not verdicts.
enum SourceHeuristics {
    static let injectedMarkers = [
        "<system-reminder>", "<command-name>", "<local-command-stdout>", "<environment_context>",
        "<user_instructions>", "<permissions instructions>", "# AGENTS.md instructions", "<task-notification>",
        "<agent-message", "Caveat: The messages below", "<EPHEMERAL_MESSAGE>", "<USER_REQUEST>",
        "<user_information>", "<ADDITIONAL_METADATA>", "<conversation_summary>"
    ]

    static func findings(_ conversation: TransferConversation) -> [Finding] {
        var findings: [Finding] = []
        let messages = conversation.messages
        let undated = messages.filter { $0.date.timeIntervalSince1970 < 86_400 * 365 }.count
        if undated > 0 {
            findings.append(.init(check: "source", severity: .warning, summary: "undated messages", detail: "\(undated) of \(messages.count)"))
        }
        var backwards = 0
        for (lhs, rhs) in zip(messages, messages.dropFirst()) where rhs.date < lhs.date.addingTimeInterval(-1) { backwards += 1 }
        if backwards > 0 {
            findings.append(.init(check: "source", severity: .warning, summary: "dates go backwards", detail: "\(backwards) times"))
        }
        for marker in injectedMarkers {
            let hits = messages.enumerated().filter { $0.element.role == "user" && plainText($0.element).contains(marker) }
            if let first = hits.first {
                findings.append(.init(
                    check: "source", severity: .warning, summary: "user text contains " + marker,
                    detail: "\(hits.count) messages; #\(first.offset): " + ConversationDiff.snippet(plainText(first.element), limit: 240)
                ))
            }
        }
        // A lost or misplaced result changes what the model was shown; an
        // interrupted call was never answered natively either.
        let pairing = ToolPairing(messages)
        if let first = pairing.lost.first {
            findings.append(.init(check: "source", severity: .mismatch, summary: "tool calls without results",
                                  detail: "\(pairing.lost.count) of \(pairing.calls); first \(first)"))
        }
        if !pairing.interrupted.isEmpty {
            findings.append(.init(check: "source", severity: .warning, summary: "interrupted tool calls",
                                  detail: "\(pairing.interrupted.count) of \(pairing.calls)"))
        }
        if let first = pairing.early.first {
            findings.append(.init(check: "source", severity: .mismatch, summary: "tool results before their calls",
                                  detail: "\(pairing.early.count) of \(pairing.calls); first \(first)"))
        }
        if let first = pairing.orphaned.first {
            findings.append(.init(check: "source", severity: .mismatch, summary: "tool results without calls",
                                  detail: "\(pairing.orphaned.count); first \(first)"))
        }
        let attachments = messages.filter { $0.text.contains("[Attachment omitted") }
        if let first = attachments.first {
            findings.append(.init(check: "source", severity: .warning, summary: "attachments replaced by placeholders",
                                  detail: "\(attachments.count) messages; " + ConversationDiff.snippet(first.text, limit: 120)))
        }
        let blank = messages.filter { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        if blank > 0 {
            findings.append(.init(check: "source", severity: .warning, summary: "blank messages", detail: "\(blank) of \(messages.count)"))
        }
        // About four characters a token; past a 200k window the destination
        // must compact before its first reply.
        let tokens = messages.reduce(0) { $0 + $1.text.utf8.count } / 4
        if tokens > 200_000 {
            findings.append(.init(check: "source", severity: .warning, summary: "history beyond a 200k-token context",
                                  detail: "≈\(tokens / 1000)k tokens"))
        }
        let textual = messages.filter { $0.blocks.isEmpty && $0.text.hasPrefix("[Historical tool") }.count
        if textual > 0 {
            findings.append(.init(check: "source", severity: .warning, summary: "tool history only as text", detail: "\(textual) messages"))
        }
        return findings
    }

    /// Tool results legitimately quote anything, so only prose counts.
    private static func plainText(_ message: TransferConversation.Message) -> String {
        guard !message.blocks.isEmpty else { return message.text }
        return message.blocks.compactMap { if case .text(let text) = $0 { return text }; return nil }.joined(separator: "\n")
    }
}
