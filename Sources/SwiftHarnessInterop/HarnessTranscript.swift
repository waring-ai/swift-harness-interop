import Foundation

/// Supported agentic coding harnesses with native transcript codecs.
public nonisolated enum HarnessAgent: String, Codable, CaseIterable, Sendable {
    case claudeCode
    case codex
    case openCode
    case antigravity
    case kiro
    case junie
    case agentHarness

    public var defaultFormat: String {
        switch self {
        case .claudeCode: return HarnessTranscriptFormat.claudeSessionV1
        case .codex: return HarnessTranscriptFormat.codexRolloutV1
        case .openCode: return HarnessTranscriptFormat.openCodeExportV1
        case .antigravity: return HarnessTranscriptFormat.antigravitySQLiteV1
        case .kiro: return HarnessTranscriptFormat.kiroSessionV1
        case .junie: return HarnessTranscriptFormat.junieSessionV1
        case .agentHarness: return HarnessTranscriptFormat.agentHarnessSessionV1
        }
    }
}

/// Canonical archive format identifiers for native and common session transcripts.
public nonisolated enum HarnessTranscriptFormat {
    public static let common = SessionTransferDocument.format
    public static let claudeV1 = "claude-session-v1"
    public static let claudeSessionV1 = "claude-session-v1"
    public static let codexRolloutV1 = "codex-rollout-v1"
    public static let openCodeExportV1 = "opencode-export-v1"
    public static let openCodeExportV2 = "opencode-export-v2"
    public static let antigravitySQLiteV1 = "antigravity-sqlite-v1"
    public static let antigravitySessionV1 = "antigravity-sqlite-v1"
    public static let kiroSessionV1 = "kiro-session-v1"
    public static let junieSessionV1 = "junie-session-v1"
    public static let agentHarnessSessionV1 = "agent-harness-session-v1"
}

/// The files that make up one session's transcript, with paths relative to
/// the folder the harness keeps its transcripts in.
public nonisolated struct ArchivedTranscript: Codable, Equatable, Sendable {
    /// Names the layout of `files` (for example, `"claude-session-v1"` or `"kando.session.v1"`).
    public var format: String
    public var agentSessionID: String
    public var files: [File]

    public nonisolated struct File: Codable, Equatable, Sendable {
        public var path: String
        public var data: Data

        public init(path: String, data: Data) {
            self.path = path
            self.data = data
        }
    }

    public init(format: String, agentSessionID: String, files: [File]) {
        self.format = format
        self.agentSessionID = agentSessionID
        self.files = files
    }
}

/// ISO-8601 timestamp parsing shared across harness transcript codecs.
public nonisolated enum HarnessDate {
    public static func parse(_ text: String) -> Date? {
        (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601))
    }
}
