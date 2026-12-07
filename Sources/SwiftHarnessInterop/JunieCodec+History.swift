import Foundation

extension JunieTranscriptCodec {
    /// The session's conversation and the turns of each subagent it spawned.
    ///
    /// Junie never compacts its event log, only the model memory in
    /// `state.json`, so there are no compaction markers. A subagent's events
    /// share the main agent's stream, told apart by the agent they name.
    public static func history(_ archive: ArchivedTranscript) throws -> SessionHistory {
        var history = SessionHistory(messages: try decode(archive).messages)
        let path = "sessions/\(archive.agentSessionID)/events.jsonl"
        guard let events = archive.files.first(where: { $0.path == path }) else { return history }

        // Replay the stream to learn how much had been said when each subagent first acted.
        var main = JunieEventTranscript()
        var found: [(task: String, id: String, name: String?, index: Int, date: Date)] = []
        let lines = events.data.split(separator: 10, omittingEmptySubsequences: false)
        for (offset, line) in lines.enumerated() {
            if let row = try? JunieJSON.object(Data(line)),
               let native = (row["event"] as? [String: Any])?["agentEvent"] as? [String: Any],
               let agent = native["agent"] as? [String: Any], agent["kind"] as? String != "MainAgent",
               let id = agent["id"] as? String {
                let task = (row["taskId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? main.task
                if !found.contains(where: { $0.task == task && $0.id == id }) {
                    found.append((task, id, agent["name"] as? String, main.entries.count, JunieJSON.date(row["timestampMs"])))
                }
            }
            let isLast = offset == lines.count - 1
            try main.append(isLast ? Data(line) : Data(line) + [10], requireComplete: isLast)
        }
        // Batch runs are read from model memory instead, whose turns the stream's positions do not index.
        let isIndexed = main.entries.map(\.message) == history.messages
        history.subagents = try found.map { subagent in
            var transcript = JunieEventTranscript(following: subagent.id, inTask: subagent.task)
            try transcript.append(events.data, requireComplete: true)
            return SessionHistory.Subagent(
                id: subagent.task + "/" + subagent.id,
                messageIndex: isIndexed ? subagent.index : nil,
                kind: subagent.name,
                history: SessionHistory(messages: transcript.entries.map(\.message))
            )
        }
        return history
    }
}
