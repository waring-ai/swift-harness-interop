# swift-harness-interop

Pure Swift codec and common transfer envelope library for agentic coding harness session transcripts.

## Installation

Requires Swift 6.2 or later and macOS 13 or later. To use a local checkout, add
`.package(path: "../swift-harness-interop")` to your package dependencies and
`.product(name: "SwiftHarnessInterop", package: "swift-harness-interop")` to your target dependencies.
Reading compressed Codex rollouts (`.jsonl.zst`) also requires the `zstd` executable.

## Transcript privacy

An exported document preserves the original files byte for byte. It can contain private
prompts, file paths, tool output, images and credentials. Review the contents before
sharing an archive or a report from `harness-corpus`.

## Supported Harnesses & Formats

| Harness | Enum Case | Native Archive Format |
| --- | --- | --- |
| Claude Code | `.claudeCode` | `claude-session-v1` |
| OpenAI Codex | `.codex` | `codex-rollout-v1` |
| OpenCode | `.openCode` | `opencode-export-v1`, `opencode-export-v2` |
| Antigravity | `.antigravity` | `antigravity-sqlite-v1` |
| Kiro | `.kiro` | `kiro-session-v1` |
| JetBrains Junie | `.junie` | `junie-session-v1` |
| swift-agent-harness | `.agentHarness` | `agent-harness-session-v1` |
| Common Envelope | — | `kando.session.v1` |

## Core Types

- **`ArchivedTranscript`**: In-memory bundle of relative file paths and raw byte payloads (`[ArchivedTranscript.File]`) representing a single harness session transcript.
- **`TransferConversation`**: Portable conversation projection (`[Message]` with optional structured `.text`, `.toolUse`, and `.toolResult` `Block`s) stripped of private reasoning and harness-internal setup instructions.
- **`SessionTransferDocument`**: Lossless common transfer container (`kando.session.v1`) holding both the original `ArchivedTranscript` and the projected `TransferConversation`, verified with independent SHA-256 digests (`nativeSHA256` and `conversationSHA256`).
- **`SessionHistory`**: Everything a session recorded, for reading: the main thread including turns before a compaction, a marker per compaction, and each subagent's transcript (see Session History).
- **`SessionConversion`**: High-level entry point to `history(_:)`, `decode(_:)`, `encode(_:for:sessionID:directory:title:model:now:openCodeFormat:)`, `export(_:)`, and `restore(_:for:sessionID:directory:title:model:openCodeFormat:)`.
- **Wire & Format Codecs**:
  - `AntigravityTranscriptCodec`, `AntigravityTranscript`, `AntigravityWire`, `AntigravityClone`
  - `KiroTranscriptCodec`, `KiroTranscript`
  - `JunieTranscriptCodec`, `JunieNativeHistory`, `JunieJSON`, `JunieEventTranscript`
  - `AgentHarnessTranscriptCodec`
  - `OpenCodeV2Transcript`
  - `CodexRollout`

## Usage

```swift
import SwiftHarnessInterop

// 1. Export any native transcript archive into the lossless common envelope (`kando.session.v1`)
let commonArchive = try SessionConversion.export(nativeArchive)

// 2. Inspect the portable conversation history
let conversation = try SessionConversion.decode(commonArchive)

// 3. Restore to the same harness (losslessly returns original native bytes) or convert to another harness
let restoredForClaude = try SessionConversion.restore(
    commonArchive,
    for: .claudeCode,
    directory: "/path/to/workspace",
    title: "Restored Session"
)
```

## Session History

`decode` returns what the model has in context, which is what a transfer or resume carries: after a compaction that is the summary and what followed, and never a subagent's own turns. To show, search or index a session, use `history`. It keeps the turns a compaction dropped, marks each compaction, and reads every subagent's transcript. It never feeds a transfer.

```swift
// A native archive or a `kando.session.v1` one.
let history = try SessionConversion.history(archive)

history.messages                  // the main thread in full, oldest first
for compaction in history.compactions {
    compaction.messageIndex       // messages[..<messageIndex] came before it; 0 means the earlier turns are in another session
    compaction.summary            // nil where the harness stores it unreadable
}
for agent in history.subagents {  // history.allSubagents also lists nested agents
    agent.toolCallID              // the call among the parent's messages that started it, when one is recorded
    agent.messageIndex            // where it started among the parent's messages
    agent.history                 // its own messages, compactions and subagents
}
```

| Harness | Compactions | Subagents |
| --- | --- | --- |
| Claude Code | Each `compact_boundary`, with its summary | `subagents/agent-*.jsonl`, linked by the meta's `toolUseId` and nested by `parentAgentId` |
| OpenAI Codex | Each `compacted` row; the summary is encrypted | Child rollouts archived with the parent, linked by `agent_path` |
| Antigravity | Each checkpoint step, with the summary from the diagnostic log | Conversations named in `brain/<id>/.system_generated/subagents` |
| JetBrains Junie | None: the event log is never compacted | Events of agents other than the main one |
| swift-agent-harness | Stored as written: the file's `history` is a `SessionHistory` | None |
| OpenCode, Kiro | None recorded | None archived |

`swift run -c release harness-corpus history [--agent NAME] [--card PREFIX]` prints, for every transcript in Kando's archive, a digest of what `decode` returns and what `history` adds. Two runs with the same digest column carry the same conversation on transfer.

## swift-agent-harness

swift-agent-harness saves each session as one JSON document at `<directory>/<session id>.json` under
`~/.swift-agent-harness/sessions`, `<directory>` being the working directory with every character but ASCII letters
and digits written as `-`. The document's `history` field is a `SessionHistory`, so `history` returns it as
stored and `decode` is the last compaction's summary, as a user message, followed by the messages after it. The
harness also stores swift-agent's `AgentContext` beside it; the codec never reads that field. It writes a document
with only `history` and the metadata the harness lists sessions by, and the harness rebuilds its context from
`history` on loading. Tool calls are written as `toolUse` blocks only when their result follows; any other becomes
labelled text, since the harness's providers reject an unanswered call.

## Development

Run `swift build -c release` to build the library and command-line tool, and `swift test`
to run the tests. Tests that need [local native captures](Tests/SwiftHarnessInteropTests/Fixtures/README.md)
are skipped when the capture directory is absent.

## License

Released under the [MIT License](LICENSE).
