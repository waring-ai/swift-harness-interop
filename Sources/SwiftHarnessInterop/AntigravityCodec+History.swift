import Foundation

extension AntigravityTranscriptCodec {
    /// The conversation's steps in full, a marker for each checkpoint step,
    /// and the conversations of the subagents it created.
    ///
    /// Compaction leaves the earlier steps in the database and adds a
    /// checkpoint step holding the summary the model resumed from. A
    /// subagent is a conversation of its own, named by a descriptor in its
    /// parent's `brain/<id>/.system_generated/subagents` folder.
    public static func history(_ archive: ArchivedTranscript) throws -> SessionHistory {
        try staged(archive) { root in try history(id: archive.agentSessionID, root: root, above: []) }
    }

    private static func history(id: String, root: URL, above: Set<String>) throws -> SessionHistory {
        let entries = try entries(id: id, root: root)
        func index(after step: Int) -> Int { entries.firstIndex { $0.step > step } ?? entries.count }
        var result = SessionHistory(messages: entries.map(\.message))
        let summaries = checkpointSummaries(id: id, root: root)
        result.compactions = try checkpoints(id: id, root: root).map { checkpoint in
            .init(messageIndex: index(after: checkpoint.step), date: checkpoint.date, summary: summaries[checkpoint.step])
        }

        let brain = root.appendingPathComponent("brain/\(id)/.system_generated")
        let descriptors = (try? FileManager.default.contentsOfDirectory(
            at: brain.appendingPathComponent("subagents"), includingPropertiesForKeys: nil)) ?? []
        var subagents: [(started: Date?, agent: SessionHistory.Subagent)] = []
        for url in descriptors.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where url.pathExtension == "json" {
            guard let descriptor = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any],
                  let child = descriptor["conversationId"] as? String, (try? validateID(child)) != nil,
                  child != id, !above.contains(child) else { continue }
            let kind = descriptor["subagentDescriptor"] as? [String: Any] ?? [:]
            // The step that created it answers the call that asked for it.
            let step = descriptor["spawnStepIndex"] as? Int
            let call = step.flatMap { step in
                entries.first { $0.step == step }?.message.blocks.lazy.compactMap { block -> String? in
                    if case .toolResult(let id, _, _) = block { return id }
                    return nil
                }.first
            }
            // A subagent that never ran a step leaves a descriptor and no database.
            let stored = FileManager.default.fileExists(atPath: root.appendingPathComponent("conversations/\(child).db").path)
            let own = stored ? try? history(id: child, root: root, above: above.union([id])) : nil
            subagents.append((nil, SessionHistory.Subagent(
                id: child,
                toolCallID: call,
                messageIndex: step.map(index(after:)),
                kind: kind["typeName"] as? String,
                title: kind["role"] as? String,
                history: own ?? SessionHistory(messages: [])
            )))
        }
        result.subagents = SessionConversion.inStartOrder(subagents)
        return result
    }

    private static func checkpoints(id: String, root: URL) throws -> [(step: Int, date: Date?)] {
        let db = try InteropSQLiteConnection(
            url: root.appendingPathComponent("conversations/\(id).db"), readOnly: true, allowsWALRecovery: true)
        var checkpoints: [(step: Int, date: Date?)] = []
        try db.query("SELECT idx, step_payload FROM steps WHERE step_type = 23 AND status != 5 ORDER BY idx") { row in
            let step = row.blob(1).flatMap { try? AntigravityWire($0) }
            checkpoints.append((Int(row.integer(0)), step?.message(5)?.message(1)?.date))
        }
        return checkpoints
    }

    /// The summary's text is read from the diagnostic log, which names each
    /// checkpoint by its step; a conversation without the log keeps its markers.
    private static func checkpointSummaries(id: String, root: URL) -> [Int: String] {
        let log = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
        guard let data = try? Data(contentsOf: log) else { return [:] }
        var summaries: [Int: String] = [:]
        for line in data.split(separator: 10) {
            guard let record = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  record["type"] as? String == "CHECKPOINT", let step = record["step_index"] as? Int,
                  let content = record["content"] as? String, !content.isEmpty else { continue }
            summaries[step] = content
        }
        return summaries
    }
}
