import Foundation
import SwiftHarnessInterop

// Converts every transcript in Kando's archive through every harness codec
// and reports where readable history or structure is lost.
//
//   swift run -c release harness-corpus [--archive PATH] [--agent NAME] [--card PREFIX]
//       [--max-mb N] [--min-mb N] [--limit N] [--jobs N] [--out DIR] [--dump DIR] [--targets a,b]

struct Options {
    var archive = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/Kando/archive.sqlite")
    var agent: String?
    var card: String?
    var maxMB = Double.infinity
    var minMB = 0.0
    var limit = Int.max
    var jobs = max(1, ProcessInfo.processInfo.activeProcessorCount - 2)
    var out = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/corpus")
    var dump: URL?
    var targets: Set<String>?

    init(_ arguments: [String]) throws {
        var iterator = arguments.makeIterator()
        func value(_ flag: String) throws -> String {
            guard let value = iterator.next() else { throw CorpusError("\(flag) needs a value") }
            return value
        }
        while let flag = iterator.next() {
            switch flag {
            case "--archive": archive = URL(fileURLWithPath: try value(flag))
            case "--agent": agent = try value(flag)
            case "--card": card = try value(flag).uppercased()
            case "--max-mb": maxMB = Double(try value(flag)) ?? maxMB
            case "--min-mb": minMB = Double(try value(flag)) ?? minMB
            case "--limit": limit = Int(try value(flag)) ?? limit
            case "--jobs": jobs = Int(try value(flag)) ?? jobs
            case "--out": out = URL(fileURLWithPath: try value(flag))
            case "--dump": dump = URL(fileURLWithPath: try value(flag))
            case "--targets": targets = Set(try value(flag).split(separator: ",").map(String.init))
            default: throw CorpusError("Unknown option \(flag)")
            }
        }
    }
}

if CommandLine.arguments.dropFirst().first == "decode" {
    try ConvertCommand.decode(Array(CommandLine.arguments.dropFirst(2)))
    exit(0)
}
if CommandLine.arguments.dropFirst().first == "history" {
    try await HistoryCommand.run(Array(CommandLine.arguments.dropFirst(2)))
    exit(0)
}
if CommandLine.arguments.dropFirst().first == "convert" {
    try ConvertCommand.run(Array(CommandLine.arguments.dropFirst(2)))
    exit(0)
}

let options = try Options(Array(CommandLine.arguments.dropFirst()))
let entries = try KandoArchive(url: options.archive).entries().filter { entry in
    let megabytes = Double(entry.bytes) / 1_000_000
    let agent = SessionConversion.agent(forFormat: entry.format)?.rawValue ?? entry.format
    return (options.agent.map { $0 == agent } ?? true)
        && (options.card.map { entry.cardID.hasPrefix($0) } ?? true)
        && megabytes <= options.maxMB && megabytes >= options.minMB
}.prefix(options.limit)

let check = CorpusCheck(
    destinations: options.targets.map { targets in Destination.all.filter { targets.contains($0.name) } } ?? Destination.all,
    dumpDirectory: options.dump
)
FileHandle.standardError.write(Data("Checking \(entries.count) transcripts with \(options.jobs) jobs\n".utf8))

let results = await withTaskGroup(of: CorpusResult.self, returning: [CorpusResult].self) { group in
    var pending = entries.makeIterator()
    var results: [CorpusResult] = []
    func schedule() {
        guard let entry = pending.next() else { return }
        group.addTask {
            do {
                let rows = try KandoArchive(url: options.archive).transcript(entry)
                return check.run(entry, rows: rows)
            } catch {
                var result = CorpusResult(entry: entry)
                result.findings = [.init(check: "load", severity: .error, summary: error.localizedDescription)]
                return result
            }
        }
    }
    for _ in 0..<options.jobs { schedule() }
    for await result in group {
        results.append(result)
        let problems = result.findings.filter { $0.severity != .warning }.count
        let line = String(
            format: "[%d/%d] %@ %@ %.1fs %d msgs, %d problems\n",
            results.count, entries.count, result.entry.format, result.entry.cardID,
            result.seconds, result.messages, problems
        )
        FileHandle.standardError.write(Data(line.utf8))
        schedule()
    }
    return results
}

try CorpusReport(results: results).write(to: options.out)
print(CorpusReport(results: results).markdown)
