import Foundation
import SwiftHarnessInterop

/// Independent readings of a native transcript, taken from records the
/// decoder does not use (or uses differently), to catch what it drops or
/// lets through. Each oracle reports prompts the user typed that the decoded
/// history lost, and setup text that reached it as a user prompt.
enum NativeOracles {
    static func findings(_ native: ArchivedTranscript, decoded: TransferConversation) -> [Finding] {
        switch native.format {
        case HarnessTranscriptFormat.claudeSessionV1: claude(native, decoded: decoded)
        case HarnessTranscriptFormat.codexRolloutV1: codex(native, decoded: decoded)
        case HarnessTranscriptFormat.junieSessionV1: junie(native, decoded: decoded)
        case HarnessTranscriptFormat.antigravitySessionV1: antigravity(native, decoded: decoded)
        default: []
        }
    }

    // MARK: - Harnesses

    /// Claude marks typed prompts with `origin.kind == "human"`, and marks
    /// display-only companions of REPL inner tool calls with `isVirtual`.
    private static func claude(_ native: ArchivedTranscript, decoded: TransferConversation) -> [Finding] {
        let suffix = "/\(native.agentSessionID.lowercased()).jsonl"
        guard let file = native.files.first(where: { $0.path.lowercased().hasSuffix(suffix) }) else { return [] }
        let rows = records(file.data)
        let lastBoundary = rows.lastIndex { $0["subtype"] as? String == "compact_boundary" } ?? -1
        var prompts: [String] = [], virtualIDs: Set<String> = []
        // Editing a prompt adds a sibling; the earlier one is on an abandoned branch.
        var latestChild: [String: Int] = [:]
        for (index, row) in rows.enumerated() {
            if let parent = row["parentUuid"] as? String, row["type"] as? String == "user" { latestChild[parent] = index }
        }
        for (index, row) in rows.enumerated() where row["isSidechain"] as? Bool != true {
            if let parent = row["parentUuid"] as? String, row["type"] as? String == "user", latestChild[parent] != index { continue }
            let message = row["message"] as? [String: Any] ?? [:]
            if row["isVirtual"] as? Bool == true {
                for part in message["content"] as? [[String: Any]] ?? [] {
                    if let id = part["id"] as? String ?? part["tool_use_id"] as? String { virtualIDs.insert(id) }
                }
            }
            guard index > lastBoundary, row["type"] as? String == "user", row["isMeta"] as? Bool != true,
                  (row["origin"] as? [String: Any])?["kind"] as? String == "human",
                  let text = message["content"] as? String, !text.hasPrefix("<") else { continue }
            prompts.append(text)
        }
        var findings = missing(prompts, in: decoded, check: "oracle")
        findings += droppedResults(claudeResults(rows), in: decoded)
        let leaked = decoded.messages.flatMap(\.blocks).filter { block in
            switch block {
            case .toolUse(let id, _, _), .toolResult(let id, _, _): virtualIDs.contains(id)
            case .text, .image: false
            }
        }.count
        if leaked > 0 {
            findings.append(.init(check: "oracle", severity: .mismatch, summary: "display-only REPL tool rows decoded",
                                  detail: "\(leaked) blocks"))
        }
        // Tool output may quote anything, so only the person's own text counts.
        let commandText = decoded.messages.filter {
            $0.role == "user" && !$0.blocks.contains(where: \.isTool) && $0.text.contains("<command-")
        }
        if let first = commandText.first {
            findings.append(.init(check: "oracle", severity: .mismatch, summary: "slash command markup in user text",
                                  detail: "\(commandText.count) messages: " + ConversationDiff.snippet(first.text)))
        }
        return findings
    }

    /// Codex records what the person typed as `event_msg` `user_message`,
    /// separately from the model's `response_item` context.
    private static func codex(_ native: ArchivedTranscript, decoded: TransferConversation) -> [Finding] {
        var prompts: [String] = [], replies: [String] = []
        for file in native.files where file.path.hasSuffix(".jsonl") {
            let rows = records(file.data)
            guard let meta = rows.first?["payload"] as? [String: Any],
                  (meta["id"] as? String ?? meta["session_id"] as? String) == native.agentSessionID else { continue }
            for row in rows where row["type"] as? String == "event_msg" {
                let payload = row["payload"] as? [String: Any] ?? [:]
                guard let message = payload["message"] as? String, !message.isEmpty else { continue }
                switch payload["type"] as? String {
                // Older Codex versions echo injected setup as a user message.
                case "user_message" where !codexSetupPrefixes.contains(where: message.hasPrefix): prompts.append(message)
                case "agent_message": replies.append(message)
                default: break
                }
            }
        }
        var findings = missing(prompts, in: decoded, check: "oracle")
        findings += missing(replies, in: decoded, role: "assistant", check: "oracle")
        let typed = Set(prompts.map(normalized))
        let extras = decoded.messages.filter { message in
            message.role == "user" && message.blocks.isEmpty && !typed.contains(normalized(message.text))
                && !typed.contains { normalized(message.text).contains($0) }
        }
        if let first = extras.first, !prompts.isEmpty {
            findings.append(.init(check: "oracle", severity: .warning, summary: "user text the person never typed",
                                  detail: "\(extras.count) messages: " + ConversationDiff.snippet(first.text)))
        }
        return findings
    }

    private static func junie(_ native: ArchivedTranscript, decoded: TransferConversation) -> [Finding] {
        guard let events = native.files.first(where: { $0.path == "sessions/\(native.agentSessionID)/events.jsonl" }) else { return [] }
        let prompts = records(events.data).compactMap { row -> String? in
            guard row["kind"] as? String == "UserPromptEvent" else { return nil }
            return row["presentablePrompt"] as? String ?? row["prompt"] as? String
        }
        return missing(prompts, in: decoded, check: "oracle")
    }

    /// The diagnostic log is written by the runtime beside its database.
    private static func antigravity(_ native: ArchivedTranscript, decoded: TransferConversation) -> [Finding] {
        let path = "brain/\(native.agentSessionID)/.system_generated/logs/transcript.jsonl"
        guard let log = native.files.first(where: { $0.path == path }),
              let messages = try? AntigravityTranscript.decode(log.data) else { return [] }
        // The log truncates long records in place.
        let prompts = messages.filter { $0.role == "user" && $0.blocks.isEmpty && !$0.text.contains("<truncated ") }.map(\.text)
        var findings = missing(prompts, in: decoded, check: "oracle")
        let logRoles = messages.map(\.role), decodedRoles = decoded.messages.map(\.role)
        if logRoles.count != decodedRoles.count {
            findings.append(.init(check: "oracle", severity: .warning, summary: "diagnostic log message count differs",
                                  detail: "log \(logRoles.count) vs decoded \(decodedRoles.count)"))
        }
        return findings
    }

    // MARK: - Helpers

    /// Ids of tool results Claude recorded in the main conversation. Virtual
    /// rows echo a REPL script's inner calls; request blobs repeat ids.
    private static func claudeResults(_ rows: [[String: Any]]) -> Set<String> {
        var ids: Set<String> = []
        for row in rows where row["type"] as? String == "user" && row["uuid"] is String
            && row["isSidechain"] as? Bool != true && row["isVirtual"] as? Bool != true {
            let parts = (row["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            for part in parts where part["type"] as? String == "tool_result" {
                if let id = part["tool_use_id"] as? String { ids.insert(id) }
            }
        }
        return ids
    }

    /// A native result whose call the decoder kept belongs beside it.
    private static func droppedResults(_ native: Set<String>, in decoded: TransferConversation) -> [Finding] {
        var calls: Set<String> = [], results: Set<String> = []
        for block in decoded.messages.flatMap(\.blocks) {
            switch block {
            case .toolUse(let id, _, _): calls.insert(id)
            case .toolResult(let id, _, _): results.insert(id)
            case .text, .image: break
            }
        }
        let dropped = native.intersection(calls).subtracting(results)
        guard let first = dropped.sorted().first else { return [] }
        return [.init(check: "oracle", severity: .mismatch, summary: "native tool results dropped",
                      detail: "\(dropped.count) of \(calls.count); first \(first)")]
    }

    private static func missing(
        _ expected: [String],
        in decoded: TransferConversation,
        role: String = "user",
        check: String
    ) -> [Finding] {
        let texts = decoded.messages.filter { $0.role == role }.map { normalized($0.text) }
        let lost = expected.filter { text in
            let needle = normalized(text)
            return !needle.isEmpty && !texts.contains { $0 == needle || $0.contains(needle) }
        }
        guard let first = lost.first else { return [] }
        return [.init(
            check: check, severity: .mismatch,
            summary: role == "user" ? "typed prompts missing" : "assistant replies missing",
            detail: "\(lost.count) of \(expected.count): " + ConversationDiff.snippet(first)
        )]
    }

    /// Setup the Codex decoder leaves out of the readable history.
    private static let codexSetupPrefixes = [
        "# AGENTS.md instructions", "<environment_context>", "<permissions instructions>", "<turn_aborted>"
    ]

    /// Harnesses join a message's text parts differently, so only the words
    /// and their order count.
    private static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func records(_ data: Data) -> [[String: Any]] {
        data.split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
    }
}
