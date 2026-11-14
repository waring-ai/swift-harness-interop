import Darwin
import Foundation

/// Pure wire helpers for OpenAI Codex (`codex-rollout-v1`) JSONL and `.jsonl.zst` rollout files.
public nonisolated enum CodexRollout {
    public static func matchesFile(_ name: String, sessionID: String) -> Bool {
        name.hasPrefix("rollout-") && name.contains(sessionID)
            && (name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst"))
    }

    public static func decodeIfNeeded(_ data: Data, path: String) -> Data? {
        path.hasSuffix(".zst") ? decodeCompressed(data) : data
    }

    /// Use fixed executable locations and argv, never interpolate transcript
    /// paths into a shell command. Missing zstd means unknown, not deleted.
    public static var zstdExecutable: URL? {
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        return paths.map({ URL(fileURLWithPath: $0).appendingPathComponent("zstd") })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) })
    }

    public static func decodeCompressed(_ data: Data) -> Data? {
        guard data.starts(with: [0x28, 0xb5, 0x2f, 0xfd]), let zstd = zstdExecutable else { return nil }
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = zstd
        process.arguments = ["-d", "-q", "-c"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let inputWriter = input.fileHandleForWriting
        let dataCopy = data
        DispatchQueue.global(qos: .userInitiated).async {
            try? inputWriter.write(contentsOf: dataCopy)
            try? inputWriter.close()
        }
        var decoded = Data()
        while true {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            decoded.append(chunk)
        }
        process.waitUntilExit()
        return process.terminationStatus == 0 ? decoded : nil
    }
}
