import Foundation
import SwiftHarnessInterop

/// One problem a check found in a transcript.
struct Finding: Codable, Sendable {
    enum Severity: String, Codable, Sendable {
        /// A step threw.
        case error
        /// A step ran but the readable history changed.
        case mismatch
        /// Structure was lost or the source decode looks suspicious.
        case warning
    }

    var check: String
    var severity: Severity
    /// Short and free of identifiers, so equal problems group together.
    var summary: String
    var detail: String?
}

struct CorpusResult: Codable, Sendable {
    var entry: KandoArchive.Entry
    var messages = 0
    var userMessages = 0
    var toolBlocks = 0
    var seconds = 0.0
    var findings: [Finding] = []
}

/// A destination the corpus converts every source into.
struct Destination: Sendable {
    var agent: HarnessAgent
    var openCodeFormat = HarnessTranscriptFormat.openCodeExportV1

    var name: String {
        openCodeFormat == HarnessTranscriptFormat.openCodeExportV2 ? "openCodeV2" : agent.rawValue
    }

    static let all: [Destination] = HarnessAgent.allCases.flatMap { agent -> [Destination] in
        agent == .openCode
            ? [.init(agent: agent), .init(agent: agent, openCodeFormat: HarnessTranscriptFormat.openCodeExportV2)]
            : [.init(agent: agent)]
    }
}

/// Runs every conversion check against one archived transcript.
struct CorpusCheck {
    var destinations = Destination.all
    var dumpDirectory: URL?

    func run(_ entry: KandoArchive.Entry, rows: ArchivedTranscriptRows) -> CorpusResult {
        let start = Date()
        var result = evaluate(entry, rows: rows)
        result.seconds = Date().timeIntervalSince(start)
        return result
    }

    private func evaluate(_ entry: KandoArchive.Entry, rows: ArchivedTranscriptRows) -> CorpusResult {
        var result = CorpusResult(entry: entry)
        let native: ArchivedTranscript
        do {
            native = try rows.archive()
        } catch {
            result.findings.append(.init(check: "inflate", severity: .error, summary: describe(error)))
            return result
        }
        let source: TransferConversation
        do {
            source = try SessionConversion.decode(native, requireReadableConversation: false)
        } catch {
            result.findings.append(.init(check: "decode", severity: .error, summary: describe(error)))
            return result
        }
        result.messages = source.messages.count
        result.userMessages = source.messages.filter { $0.role == "user" }.count
        result.toolBlocks = source.messages.reduce(0) { $0 + $1.blocks.filter(\.isTool).count }
        dump(source, named: "source", entry: entry)
        result.findings += SourceHeuristics.findings(source)
        result.findings += NativeOracles.findings(native, decoded: source)
        guard (try? SessionConversion.requireReadable(source)) != nil else {
            result.findings.append(.init(check: "decode", severity: .warning, summary: "no readable conversation"))
            return result
        }
        result.findings += commonDocument(native, source: source)
        for destination in destinations {
            result.findings += convert(source, to: destination, entry: entry)
        }
        return result
    }

    // MARK: - Checks

    private func commonDocument(_ native: ArchivedTranscript, source: TransferConversation) -> [Finding] {
        do {
            let common = try SessionConversion.export(native)
            guard let agent = SessionConversion.agent(forFormat: native.format) else {
                return [.init(check: "export", severity: .error, summary: "unknown native format")]
            }
            var findings: [Finding] = []
            if try SessionConversion.decode(common, requireReadableConversation: false) != source {
                findings.append(.init(check: "export", severity: .mismatch, summary: "common conversation differs"))
            }
            let restored = try SessionConversion.restore(
                common,
                for: agent,
                directory: "/tmp/corpus",
                title: "Corpus",
                openCodeFormat: native.format
            )
            if restored != native {
                findings.append(.init(check: "export", severity: .mismatch, summary: "same-harness restore changed bytes"))
            }
            return findings
        } catch {
            return [.init(check: "export", severity: .error, summary: describe(error))]
        }
    }

    private func convert(
        _ source: TransferConversation,
        to destination: Destination,
        entry: KandoArchive.Entry
    ) -> [Finding] {
        let check = "convert:" + destination.name
        let converted: ArchivedTranscript
        do {
            converted = try SessionConversion.encode(
                source,
                for: destination.agent,
                sessionID: SessionConversion.newSessionID(for: destination.agent),
                directory: entry.repoPath ?? "/tmp/corpus",
                title: entry.title,
                model: "provider/model",
                openCodeFormat: destination.openCodeFormat
            )
        } catch {
            return [.init(check: check, severity: .error, summary: "encode: " + describe(error))]
        }
        let decoded: TransferConversation
        do {
            decoded = try SessionConversion.decode(converted)
        } catch {
            return [.init(check: check, severity: .error, summary: "decode: " + describe(error))]
        }
        dump(decoded, named: destination.name, entry: entry)
        if let difference = ConversationDiff.readable(decoded.messages, source.messages) {
            return [.init(check: check, severity: .mismatch, summary: difference.summary, detail: difference.detail)]
        }
        var findings: [Finding] = []
        if let difference = ConversationDiff.blocks(decoded.messages, source.messages) {
            findings.append(.init(check: check, severity: .warning, summary: difference.summary, detail: difference.detail))
        }
        if let difference = ConversationDiff.images(decoded.messages, source.messages) {
            findings.append(.init(check: check, severity: .warning, summary: difference.summary, detail: difference.detail))
        }
        return findings
    }

    // MARK: - Helpers

    private func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }

    private func dump(_ conversation: TransferConversation, named name: String, entry: KandoArchive.Entry) {
        guard let dumpDirectory else { return }
        let folder = dumpDirectory.appendingPathComponent("\(entry.cardID)-\(entry.sessionID)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try? encoder.encode(conversation).write(to: folder.appendingPathComponent(name + ".json"))
    }
}
