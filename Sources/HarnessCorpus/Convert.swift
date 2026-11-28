import Foundation
import SwiftHarnessInterop

/// `harness-corpus convert FIXTURE --to AGENT --out DIR [--directory CWD] [--model M] [--opencode-v2]`
///
/// Converts one capture (a folder holding `manifest.json` with `format`,
/// `sessionID` and `files`) to a destination harness and writes the native
/// files under DIR, so a live CLI can be pointed at them.
enum ConvertCommand {
    struct Manifest: Decodable {
        var format: String
        var sessionID: String
        var files: [String]
    }

    /// A capture folder, or `card:PREFIX` for a card's transcript in Kando's archive.
    static func load(_ source: String) throws -> ArchivedTranscript {
        if source.hasPrefix("card:") {
            let prefix = source.dropFirst(5).uppercased()
            let archive = try KandoArchive(url: Options([]).archive)
            guard let entry = try archive.entries().first(where: { $0.cardID.hasPrefix(prefix) }) else {
                throw CorpusError("No archived card starts with \(prefix)")
            }
            return try archive.transcript(entry).archive()
        }
        let folder = URL(fileURLWithPath: source)
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: folder.appendingPathComponent("manifest.json")))
        return ArchivedTranscript(
            format: manifest.format, agentSessionID: manifest.sessionID,
            files: try manifest.files.map { .init(path: $0, data: try Data(contentsOf: folder.appendingPathComponent($0))) }
        )
    }

    /// `harness-corpus decode SOURCE` prints the readable messages as JSON.
    static func decode(_ arguments: [String]) throws {
        guard let source = arguments.first else { throw CorpusError("decode needs a capture folder or card:PREFIX") }
        let native = try load(source)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let rows = try SessionConversion.decode(native).messages.map { message -> [String: Any] in
            var row: [String: Any] = ["role": message.role, "text": message.text, "date": formatter.string(from: message.date)]
            if !message.blocks.isEmpty { row["blocks"] = message.blocks.map(Self.kind) }
            return row
        }
        let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: data, as: UTF8.self))
    }

    private static func kind(_ block: TransferConversation.Block) -> String {
        switch block {
        case .text: "text"
        case .toolUse(_, let name, _): "use:" + name
        case .toolResult(_, _, let isError): isError ? "result!" : "result"
        case .image(let mediaType, let data): "image:\(mediaType):\(data.utf8.count)"
        }
    }

    static func run(_ arguments: [String]) throws {
        var iterator = arguments.makeIterator()
        guard let source = iterator.next() else { throw CorpusError("convert needs a capture folder") }
        var target: HarnessAgent?, out: URL?, directory = FileManager.default.currentDirectoryPath
        var model: String?, openCodeFormat = HarnessTranscriptFormat.openCodeExportV1
        while let flag = iterator.next() {
            switch flag {
            case "--to": target = iterator.next().flatMap(HarnessAgent.init(rawValue:))
            case "--out": out = iterator.next().map { URL(fileURLWithPath: $0) }
            case "--directory": directory = iterator.next() ?? directory
            case "--model": model = iterator.next()
            case "--opencode-v2": openCodeFormat = HarnessTranscriptFormat.openCodeExportV2
            default: throw CorpusError("Unknown option \(flag)")
            }
        }
        guard let target, let out else { throw CorpusError("convert needs --to and --out") }
        let native = try load(source)
        let converted = try SessionConversion.restore(
            SessionConversion.export(native), for: target,
            sessionID: SessionConversion.newSessionID(for: target),
            directory: directory, title: "Kando live probe", model: model, openCodeFormat: openCodeFormat
        )
        for file in converted.files {
            let url = out.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try file.data.write(to: url)
        }
        print(converted.agentSessionID)
        for file in converted.files { print(file.path) }
    }
}
