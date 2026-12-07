import Foundation

/// Everything one session recorded, for reading rather than resuming.
///
/// `SessionConversion.decode` returns what the model has in context, which is
/// what a transfer carries: after a compaction that is the summary and what
/// followed it, and never a subagent's own turns. A history keeps the turns a
/// compaction dropped from context, marks where each compaction happened, and
/// holds every subagent's transcript beside the call that started it.
public nonisolated struct SessionHistory: Codable, Equatable, Sendable {
    /// The main thread, oldest first, including turns said before a compaction.
    public var messages: [TransferConversation.Message]
    /// Where the harness replaced earlier turns with a summary, oldest first.
    public var compactions: [Compaction]
    /// The agents this thread started, in the order they started.
    public var subagents: [Subagent]

    public init(
        messages: [TransferConversation.Message],
        compactions: [Compaction] = [],
        subagents: [Subagent] = []
    ) {
        self.messages = messages
        self.compactions = compactions
        self.subagents = subagents
    }

    public struct Compaction: Codable, Equatable, Sendable {
        /// `messages[..<messageIndex]` were said before the compaction. Zero
        /// when the transcript opens with one: what came before it is in
        /// another session, not in this archive.
        public var messageIndex: Int
        public var date: Date?
        /// What the model was given in place of the earlier turns, when the
        /// harness stores it readable. It is never one of `messages`.
        public var summary: String?

        public init(messageIndex: Int, date: Date? = nil, summary: String? = nil) {
            self.messageIndex = messageIndex
            self.date = date
            self.summary = summary
        }
    }

    public struct Subagent: Codable, Equatable, Sendable {
        /// The harness's own identity for the agent, unique within the session.
        public var id: String
        /// The tool call among the parent's messages that started it, when
        /// the harness records one. One call can start several agents.
        public var toolCallID: String?
        /// The parent's `messages[..<messageIndex]` were said before it
        /// started. Nil when neither a call nor a time places it.
        public var messageIndex: Int?
        /// The kind of agent the harness started, such as `Explore` or `worker`.
        public var kind: String?
        /// The short name or description the harness shows for it.
        public var title: String?
        /// Its own transcript, with its own compactions and subagents.
        public var history: SessionHistory

        public init(
            id: String,
            toolCallID: String? = nil,
            messageIndex: Int? = nil,
            kind: String? = nil,
            title: String? = nil,
            history: SessionHistory
        ) {
            self.id = id
            self.toolCallID = toolCallID
            self.messageIndex = messageIndex
            self.kind = kind
            self.title = title
            self.history = history
        }
    }

    /// Every subagent below this thread, parents before their children.
    public var allSubagents: [Subagent] {
        subagents.flatMap { [$0] + $0.history.allSubagents }
    }
}
