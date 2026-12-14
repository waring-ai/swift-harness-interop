import Foundation
import Testing
@testable import SwiftHarnessInterop

nonisolated enum NativeTranscriptCorpus {
    struct Capture: Decodable, Sendable {
        var agent: HarnessAgent
        var version: String
        var model: String
        var format: String
        var sessionID: String
        var scenario: String
        var files: [String]
    }

    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/SessionTransfer")

    static func archive(_ folder: String) throws -> ArchivedTranscript {
        let directory = root.appendingPathComponent(folder)
        let capture = try JSONDecoder().decode(Capture.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json")))
        return ArchivedTranscript(
            format: capture.format,
            agentSessionID: capture.sessionID,
            files: try capture.files.map { .init(path: $0, data: try Data(contentsOf: directory.appendingPathComponent($0))) }
        )
    }

    struct ExpectedMessage: Decodable {
        var role: String
        var text: String
        var date: String
    }

    static func expected(_ folder: String) throws -> [ExpectedMessage] {
        try JSONDecoder().decode(
            [ExpectedMessage].self,
            from: Data(contentsOf: root.appendingPathComponent(folder).appendingPathComponent("expected-messages.json"))
        )
    }
}

extension Trait where Self == ConditionTrait {
    static var requiresCaptures: Self {
        .enabled(if: FileManager.default.fileExists(atPath: NativeTranscriptCorpus.root.path), "Local native captures")
    }
}

@Suite struct SwiftHarnessInteropTests {
    nonisolated static let captures = [
        "claude-2.1.289",
        "codex-0.160.0",
        "opencode-2.0.20",
        "antigravity-1.3.4",
        "kiro-2.28.0",
        "junie-3813.7",
        "agent-harness-0.1.0"
    ]

    private static func sampleArchive(for agent: HarnessAgent) throws -> ArchivedTranscript {
        let start = Date(timeIntervalSince1970: 1_795_000_000)
        let conversation = TransferConversation(messages: [
            .init(role: "user", text: "What is two plus two?", date: start),
            .init(role: "assistant", text: "Four.", date: start + 1)
        ])
        return try SessionConversion.encode(
            conversation,
            for: agent,
            sessionID: SessionConversion.newSessionID(for: agent),
            directory: "/tmp/example",
            title: "Arithmetic",
            model: "provider/model"
        )
    }

    @Test(.requiresCaptures, arguments: captures)
    func nativeCaptureMatchesIndependentlyReviewedMessages(_ capture: String) throws {
        let conversation = try SessionConversion.decode(NativeTranscriptCorpus.archive(capture))
        let expected = try NativeTranscriptCorpus.expected(capture)
        try #require(conversation.messages.count == expected.count)
        for (actual, oracle) in zip(conversation.messages, expected) {
            #expect(actual.role == oracle.role)
            #expect(actual.text == oracle.text)
            #expect(abs(actual.date.timeIntervalSince(try #require(HarnessDate.parse(oracle.date)))) < 0.000_001)
        }
    }

    @Test(.requiresCaptures, arguments: captures)
    func allNativeSourcesConvertToEveryDestinationWithoutLosingReadableHistory(_ capture: String) throws {
        let native = try NativeTranscriptCorpus.archive(capture)
        let expected = try NativeTranscriptCorpus.expected(capture)
        let source = try SessionConversion.decode(native)
        // Native tool calls carry their ids in portable form; labelled text keeps the originals.
        let portableIDs = source.messages.flatMap(\.blocks).compactMap { block -> (String, String)? in
            guard case .toolUse(let id, _, _) = block, case .toolUse(let portable, _, _) = block.withPortableID,
                  portable != id else { return nil }
            return (id, portable)
        }
        let acceptedTexts = [
            expected.map(\.text),
            expected.map { message in
                portableIDs.reduce(message.text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
            }
        ]
        for target in HarnessAgent.allCases {
            let id = SessionConversion.newSessionID(for: target)
            let formats = target == .openCode
                ? [HarnessTranscriptFormat.openCodeExportV1, HarnessTranscriptFormat.openCodeExportV2]
                : [HarnessTranscriptFormat.openCodeExportV1]
            for format in formats {
                let converted = try SessionConversion.encode(
                    source,
                    for: target,
                    sessionID: id,
                    directory: "/tmp/target-repo",
                    title: "Fixture",
                    model: "provider/model#low",
                    openCodeFormat: format
                )
                let decoded = try SessionConversion.decode(converted)
                #expect(decoded.messages.map(\.role) == expected.map(\.role))
                #expect(acceptedTexts.contains(decoded.messages.map(\.text)))
                #expect(converted.agentSessionID != native.agentSessionID)
                #expect(zip(decoded.messages, source.messages).allSatisfy { abs($0.date.timeIntervalSince($1.date)) < 0.001_001 })
            }
        }
    }

    @Test(arguments: HarnessAgent.allCases)
    func syntheticSessionConvertsToEveryDestination(_ agent: HarnessAgent) throws {
        let native = try Self.sampleArchive(for: agent)
        let messages = try SessionConversion.decode(native).messages
        #expect(messages.map(\.role) == ["user", "assistant"])
        #expect(messages.map(\.text) == ["What is two plus two?", "Four."])
        try checkCommonDocument(native)
    }

    @Test(.requiresCaptures, arguments: captures)
    func commonDocumentPreservesEveryNativeByteAndConvertsToEveryDestination(_ capture: String) throws {
        try checkCommonDocument(NativeTranscriptCorpus.archive(capture))
    }

    private func checkCommonDocument(_ native: ArchivedTranscript) throws {
        let sourceAgent = try #require(SessionConversion.agent(forFormat: native.format))
        let expected = try SessionConversion.decode(native)
        let common = try SessionConversion.export(native)
        #expect(common.format == SessionTransferDocument.format)
        #expect(common.agentSessionID == native.agentSessionID)
        #expect(common.files.map(\.path) == [SessionTransferDocument.filePath])
        #expect(try SessionConversion.export(common) == common)

        let document = try SessionTransferDocument(archive: common)
        #expect(document.schema == SessionTransferDocument.schema)
        #expect(document.version == SessionTransferDocument.version)
        #expect(document.native == native)
        #expect(document.conversation == expected)
        #expect(try SessionConversion.decode(common) == expected)

        let sameAgent = try SessionConversion.restore(
            common,
            for: sourceAgent,
            directory: "/tmp/restored",
            title: "Restored",
            openCodeFormat: native.format
        )
        #expect(sameAgent == native)

        let rekeyed = try SessionConversion.restore(
            common,
            for: sourceAgent,
            sessionID: SessionConversion.newSessionID(for: sourceAgent),
            directory: "/tmp/restored",
            title: "Rekeyed",
            model: "provider/model",
            openCodeFormat: native.format
        )
        #expect(rekeyed.agentSessionID != native.agentSessionID)
        #expect(SessionConversion.matchesReadableHistory(try SessionConversion.decode(rekeyed), expected))

        for target in HarnessAgent.allCases {
            for format in target == .openCode
                ? [HarnessTranscriptFormat.openCodeExportV1, HarnessTranscriptFormat.openCodeExportV2]
                : [HarnessTranscriptFormat.openCodeExportV1] {
                let restored = try SessionConversion.restore(
                    common,
                    for: target,
                    sessionID: SessionConversion.newSessionID(for: target),
                    directory: "/tmp/restored",
                    title: "Restored",
                    model: "provider/model",
                    openCodeFormat: format
                )
                let decoded = try SessionConversion.decode(restored)
                #expect(SessionConversion.matchesReadableHistory(decoded, expected))
            }
        }
    }

    @Test(.requiresCaptures, arguments: ["claude-2.1.289-fork", "codex-0.160.0-fork", "opencode-2.0.20-fork"])
    func nativeForkRetainsAncestorButExcludesLaterParentWork(_ capture: String) throws {
        let conversation = try SessionConversion.decode(NativeTranscriptCorpus.archive(capture))
        let text = conversation.messages.map(\.text).joined(separator: "\n")
        #expect(text.contains("USER_"))
        #expect(text.contains("ASSISTANT_"))
        #expect(text.contains("TOOL_"))
        #expect(conversation.messages.last?.text == "FORK_BRANCH")
        #expect(!text.contains("PARENT_AFTER_FORK"))
    }

    @Test func legacyOpenCodeImportMigrationKeepsIdentityAndHistory() throws {
        let conversation = try SessionConversion.decode(Self.sampleArchive(for: .claudeCode))
        let legacy = try SessionConversion.encode(
            conversation,
            for: .openCode,
            sessionID: "ses_original",
            directory: "/tmp/original",
            title: "Original title",
            model: "provider/model"
        )
        let migrated = try #require(try OpenCodeV2Transcript.migratedImport(legacy.files[0].data, directory: "/tmp/destination"))
        let current = ArchivedTranscript(
            format: HarnessTranscriptFormat.openCodeExportV2,
            agentSessionID: legacy.agentSessionID,
            files: [.init(path: legacy.files[0].path, data: migrated)]
        )
        let decoded = try SessionConversion.decode(current)
        #expect(decoded.messages.map { [$0.role, $0.text] } == conversation.messages.map { [$0.role, $0.text] })
    }

    @Test(arguments: HarnessAgent.allCases)
    func sessionsWithoutPromptsStillHaveLosslessCommonExports(_ agent: HarnessAgent) throws {
        let native: ArchivedTranscript
        if agent == .junie {
            var snapshot = try Self.sampleArchive(for: .junie)
            snapshot.files.removeAll { $0.path.hasSuffix("/state.json") }
            for index in snapshot.files.indices where snapshot.files[index].path.hasSuffix("/events.jsonl") {
                snapshot.files[index].data = Data()
            }
            native = snapshot
        } else {
            native = try SessionConversion.encode(
                .init(messages: []),
                for: agent,
                sessionID: SessionConversion.newSessionID(for: agent),
                directory: "/tmp/empty-source",
                title: "Metadata only",
                model: "provider/model"
            )
        }
        let common = try SessionConversion.export(native)
        let document = try SessionTransferDocument(archive: common)
        #expect(document.native == native)
        #expect(document.conversation.messages.isEmpty)
        #expect(try SessionConversion.restore(common, for: agent, directory: "/tmp/empty-source", title: "Restore") == native)
        #expect(throws: SessionConversionError.self) { try SessionConversion.decode(common) }
    }

    @Test(arguments: ["checksum", "conversation", "schema", "version", "identity", "extraFile"])
    func corruptedCommonDocumentsFailBeforeRestoration(_ corruption: String) throws {
        let native = try Self.sampleArchive(for: .codex)
        var common = try SessionConversion.export(native)
        var object = try #require(try JSONSerialization.jsonObject(with: common.files[0].data) as? [String: Any])
        switch corruption {
        case "checksum":
            var source = try #require(object["native"] as? [String: Any])
            var files = try #require(source["files"] as? [[String: Any]])
            files[0]["data"] = Data("changed native bytes".utf8).base64EncodedString()
            source["files"] = files
            object["native"] = source
        case "conversation":
            var conversation = try #require(object["conversation"] as? [String: Any])
            var messages = try #require(conversation["messages"] as? [[String: Any]])
            messages[0]["text"] = "A changed prompt"
            conversation["messages"] = messages
            object["conversation"] = conversation
        case "schema": object["schema"] = "unknown.session"
        case "version": object["version"] = 2
        case "identity": common.agentSessionID = "another-session"
        case "extraFile": common.files.append(.init(path: "unexpected.bin", data: Data([0, 255])))
        default: Issue.record("Missing corruption case")
        }
        common.files[0].data = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: SessionConversionError.self) {
            try SessionConversion.restore(common, for: .claudeCode, directory: "/tmp/target", title: "Invalid")
        }
    }

    @Test(arguments: ["/absolute.bin", "../outside.bin", "a/../outside.bin", "a//alias.bin", "a/./alias.bin", "", "bad\0name"])
    func commonExportRejectsInvalidNativePaths(_ path: String) throws {
        var native = try Self.sampleArchive(for: .claudeCode)
        native.files.append(.init(path: path, data: Data([0, 1])))
        #expect(throws: SessionConversionError.self) { try SessionConversion.export(native) }
    }

    @Test func duplicateNativePathsAndNestedCommonDocumentsAreRejected() throws {
        var native = try Self.sampleArchive(for: .claudeCode)
        let common = try SessionConversion.export(native)
        native.files.append(native.files[0])
        #expect(throws: SessionConversionError.self) { try SessionConversion.export(native) }
        #expect(throws: SessionConversionError.self) { try SessionTransferDocument(native: common) }
    }

    @Test(arguments: [1, 16], ["\n", "\n\n"])
    func kiroAndClaudeRetainStructuredToolBlocksAndProvenance(_ turns: Int, _ separator: String) throws {
        var messages: [TransferConversation.Message] = []
        for turn in 0..<turns {
            let date = Date(timeIntervalSinceReferenceDate: 815_184_000.123_456 + Double(turn))
            messages.append(.init(role: "user", text: "[notification/info] is literal user text: café/東京 \(turn)", date: date))
            let calls: [TransferConversation.Block] = [
                .text("Inspect \(turn)"),
                .toolUse(id: "shell_\(turn)", name: "shell", input: "{ \"command\": \"cat /tmp/café\", \"turn\": \(turn) }"),
                .text("Then inspect the next file"),
                .toolUse(id: "read_\(turn)", name: "read", input: "{\"path\":\"/tmp/東京\"}")
            ]
            let results: [TransferConversation.Block] = [
                .text("[notification/info] is also literal text before the results"),
                .toolResult(id: "shell_\(turn)", text: "START_\(turn)\n" + String(repeating: "complete café/東京 output\n", count: 8) + "END_\(turn)", isError: false),
                .toolResult(id: "read_\(turn)", text: "Missing file \(turn)", isError: true),
                .text("Continue after both results")
            ]
            messages += [
                .init(role: "assistant", text: calls.map(\.text).joined(separator: separator), date: date, blocks: calls),
                .init(role: "user", text: results.map(\.text).joined(separator: separator), date: date, blocks: results)
            ]
        }
        let expected = TransferConversation(messages: messages)
        let archive = try SessionConversion.encode(
            expected,
            for: .kiro,
            sessionID: SessionConversion.newSessionID(for: .kiro),
            directory: "/tmp/structured-kiro",
            title: "Structured"
        )
        let decoded = try SessionConversion.decode(archive)
        #expect(decoded == expected)
        let common = try SessionConversion.export(archive)
        #expect(try SessionConversion.decode(common) == expected)

        let claude = try SessionConversion.restore(common, for: .claudeCode, directory: "/tmp/structured-claude", title: "From Kiro")
        let readback = try SessionConversion.decode(claude)
        #expect(readback.messages.map(\.blocks) == expected.messages.map(\.blocks))
    }

    @Test(.requiresCaptures) func antigravityDiagnosticTranscriptMatchesNativeSteps() throws {
        let archive = try NativeTranscriptCorpus.archive("antigravity-1.3.4")
        let log = try #require(archive.files.first { $0.path.hasSuffix("transcript.jsonl") })
        let messages = try AntigravityTranscript.decode(log.data)
        let expected = try NativeTranscriptCorpus.expected("antigravity-1.3.4")
        #expect(messages.map(\.role) == expected.map(\.role))
        #expect(messages.first?.text == expected.first?.text)
        #expect(messages.last?.text == expected.last?.text)
        // Native arguments are JSON-encoded strings; the portable input decodes them.
        guard case .toolUse(let id, let name, let input) = messages[1].blocks.last else {
            Issue.record("The planner step lost its tool call."); return
        }
        #expect(id == "agy-1-0" && name == "run_command")
        let arguments = try #require(try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
        #expect(arguments["WaitMsBeforeAsync"] as? Int == 2000)
        #expect(arguments["CommandLine"] as? String == "printf KANDO_TOOL_PROBE_492")
    }

    @Test func antigravityWireKeepsUntouchedFieldsByteForByteAndReadsTheLastValue() throws {
        // An overlong varint and a repeated field: protobuf readers take the
        // last occurrence, and unedited records must not be re-encoded.
        let data = Data([0x08, 0x81, 0x00]) + AntigravityWire.field(2, "first") + AntigravityWire.field(2, "last")
        var wire = try AntigravityWire(data)
        #expect(wire.data == data)
        #expect(wire.integer(1) == 1)
        #expect(wire.text(2) == "last")
        try wire.mapMessages(3) { $0 }
        #expect(wire.data == data)
    }

    @Test(.requiresCaptures) func kiroArchivesWithPublishCursorsAndSubExecutionsDecode() throws {
        var archive = try NativeTranscriptCorpus.archive("kiro-2.28.0")
        let metadata = try #require(archive.files.first { $0.path.hasSuffix("/session.json") })
        let session = String(metadata.path.dropLast("session.json".count))
        archive.files += [
            .init(path: session + "publish.cursor", data: Data("42".utf8)),
            .init(path: session + "sub-executions/exec-1.jsonl", data: Data())
        ]
        let expected = try NativeTranscriptCorpus.expected("kiro-2.28.0")
        #expect(try SessionConversion.decode(archive).messages.map(\.text) == expected.map(\.text))
    }

    @Test func junieRestoreWritesCompleteNativeModelMemory() throws {
        let conversation = try SessionConversion.decode(Self.sampleArchive(for: .claudeCode))
        let archive = try SessionConversion.encode(
            conversation, for: .junie, sessionID: SessionConversion.newSessionID(for: .junie),
            directory: "/tmp/junie-restore", title: "From Claude"
        )
        let stateFile = try #require(archive.files.first { $0.path.hasSuffix("/state.json") })
        let envelope = try JunieJSON.object(stateFile.data)
        let blob = try #require(((envelope["event"] as? [String: Any])?["agentEvent"] as? [String: Any])?["blob"] as? String)
        let state = try JunieJSON.object(Data(blob.utf8))
        // Junie reads an absent patch as a pending prior task.
        #expect(state["lastAgentPatch"] as? String == "")
        #expect(state["lastSessionHistorySnapshot"] != nil)
        #expect((state["lastAgentState"] as? [String: Any])?["type"] as? String == "com.intellij.ml.llm.matterhorn.agent.states.AgentState")
    }
    // MARK: - Images

    /// A 64×32 PNG, green on the left and blue on the right.
    static let swatch = "iVBORw0KGgoAAAANSUhEUgAAAEAAAAAgCAIAAAAt/+nTAAAAP0lEQVR4nO3PQQ0AMAwDsUAolPF/DcqgDEU+laUDcE5uqs151br3AAAAAAAAAAAAAAAAAAAAAAAAAAAAACsBHyEOgGrAhVpMAAAAAElFTkSuQmCC"

    static func imageConversation(images: Int = 1) -> TransferConversation {
        let start = Date(timeIntervalSince1970: 1_795_000_000)
        let prompt: [TransferConversation.Block] = [.text("[Image #1] The dashboard.")]
            + Array(repeating: .image(mediaType: "image/png", data: swatch), count: images)
        let result: [TransferConversation.Block] = [.toolResult(id: "toolu_chart", text: "", isError: false),
                                                     .image(mediaType: "image/png", data: swatch)]
        let call: [TransferConversation.Block] = [.text("I'll open the chart."),
                                                   .toolUse(id: "toolu_chart", name: "Read", input: #"{"file_path":"/srv/chart.png"}"#)]
        func message(_ role: String, _ blocks: [TransferConversation.Block], _ offset: Double) -> TransferConversation.Message {
            .init(role: role, text: TransferConversation.Block.readableText(blocks), date: start.addingTimeInterval(offset), blocks: blocks)
        }
        return .init(messages: [
            message("user", prompt, 0),
            message("assistant", call, 2),
            message("user", result, 4),
            .init(role: "assistant", text: "I've looked at both.", date: start.addingTimeInterval(6))
        ])
    }

    @Test func imagesReachDestinationsThatShowThemAndBecomePlaceholdersElsewhere() throws {
        let source = Self.imageConversation()
        let targets = HarnessAgent.allCases.map { ($0, HarnessTranscriptFormat.openCodeExportV1) }
            + [(HarnessAgent.openCode, HarnessTranscriptFormat.openCodeExportV2)]
        for (target, format) in targets {
            let converted = try SessionConversion.encode(
                source, for: target, sessionID: SessionConversion.newSessionID(for: target),
                directory: "/tmp/target-repo", title: "Images", model: "provider/model", openCodeFormat: format
            )
            let decoded = try SessionConversion.decode(converted)
            let shown = [.claudeCode, .codex, .kiro, .agentHarness].contains(target) || format == HarnessTranscriptFormat.openCodeExportV2
            #expect(SessionConversion.matchesReadableHistory(decoded, source), "\(target) \(format)")
            #expect(decoded.images.count == (shown ? 2 : 0), "\(target) \(format)")
            if !shown {
                #expect(decoded.messages.contains { $0.text.contains(TransferConversation.Block.imagePlaceholder) })
            }
        }
    }

    @Test func onlyTheLatestTwentyImagesStayImages() throws {
        let source = Self.imageConversation(images: 24)
        let converted = try SessionConversion.encode(
            source, for: .claudeCode, sessionID: SessionConversion.newSessionID(for: .claudeCode),
            directory: "/tmp/target-repo", title: "Images"
        )
        let decoded = try SessionConversion.decode(converted)
        #expect(SessionConversion.matchesReadableHistory(decoded, source))
        #expect(decoded.images.count == 20)
        // The result's image is the latest, so it is among those kept.
        let resultKeepsImage = decoded.messages[2].blocks.contains { $0.isImage }
        #expect(resultKeepsImage)
    }

    @Test func imageSizesAreReadFromHeaders() throws {
        let png = try #require(Data(base64Encoded: Self.swatch))
        #expect(ImageSize.size(png)?.0 == 64)
        #expect(ImageSize.size(png)?.1 == 32)
        #expect(ImageSize.fits(png, within: 63) == false)
    }
}
