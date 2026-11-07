# swift-harness-interop

Pure Swift codec and common transfer envelope library for agentic coding harness session transcripts.

## Supported Harnesses & Formats

| Harness | Enum Case | Native Archive Format |
| --- | --- | --- |
| Claude Code | `.claudeCode` | `claude-session-v1` |
| OpenAI Codex | `.codex` | `codex-rollout-v1` |
| OpenCode | `.openCode` | `opencode-export-v1`, `opencode-export-v2` |
| Antigravity | `.antigravity` | `antigravity-sqlite-v1` |
| Kiro | `.kiro` | `kiro-session-v1` |
| JetBrains Junie | `.junie` | `junie-session-v1` |
| Common Envelope | — | `kando.session.v1` |

## Core Types

- **`ArchivedTranscript`**: In-memory bundle of relative file paths and raw byte payloads (`[ArchivedTranscript.File]`) representing a single harness session transcript.
- **`TransferConversation`**: Portable conversation projection (`[Message]` with optional structured `.text`, `.toolUse`, and `.toolResult` `Block`s) stripped of private reasoning and harness-internal setup instructions.
- **`SessionTransferDocument`**: Lossless common transfer container (`kando.session.v1`) holding both the original `ArchivedTranscript` and the projected `TransferConversation`, verified with independent SHA-256 digests (`nativeSHA256` and `conversationSHA256`).
- **`SessionConversion`**: High-level entry point to `decode(_:)`, `encode(_:for:sessionID:directory:title:model:now:openCodeFormat:)`, `export(_:)`, and `restore(_:for:sessionID:directory:title:model:openCodeFormat:)`.
- **Wire & Format Codecs**:
  - `AntigravityTranscriptCodec`, `AntigravityTranscript`, `AntigravityWire`, `AntigravityClone`
  - `KiroTranscriptCodec`, `KiroTranscript`
  - `JunieTranscriptCodec`, `JunieNativeHistory`, `JunieJSON`, `JunieEventTranscript`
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
