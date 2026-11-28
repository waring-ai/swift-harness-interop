import Foundation
import SQLite3
import SwiftHarnessInterop

/// Read-only access to the transcripts Kando keeps in `archive.sqlite`.
///
/// A transcript is the latest generation of every file a card saved for one
/// agent session, which is exactly what Kando hands to the converter on restore.
final class KandoArchive {
    struct Entry: Codable, Sendable {
        var cardID: String
        var cardAgent: String
        var title: String
        var repoPath: String?
        var format: String
        var sessionID: String
        var fileCount: Int
        var bytes: Int64
    }

    private var handle: OpaquePointer?

    init(url: URL) throws {
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            let message = handle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "open failed"
            sqlite3_close(handle)
            throw CorpusError("Cannot open \(url.path): \(message)")
        }
        sqlite3_busy_timeout(handle, 10_000)
    }

    deinit {
        sqlite3_close(handle)
    }

    // MARK: - Queries

    func entries() throws -> [Entry] {
        var result: [Entry] = []
        try query(
            """
            SELECT c.card_id, c.agent, c.title, c.repo_path, f.format, f.agent_session_id, COUNT(*), SUM(f.size)
            FROM transcript_file f JOIN card c USING (card_id)
            WHERE f.generation = (SELECT MAX(generation) FROM transcript_file g
                                  WHERE g.card_id = f.card_id AND g.path = f.path)
            GROUP BY c.card_id, f.agent_session_id COLLATE NOCASE
            ORDER BY c.agent, SUM(f.size)
            """
        ) { statement in
            result.append(
                Entry(
                    cardID: Self.text(statement, 0),
                    cardAgent: Self.text(statement, 1),
                    title: Self.text(statement, 2),
                    repoPath: sqlite3_column_type(statement, 3) == SQLITE_NULL ? nil : Self.text(statement, 3),
                    format: Self.text(statement, 4),
                    sessionID: Self.text(statement, 5),
                    fileCount: Int(sqlite3_column_int64(statement, 6)),
                    bytes: sqlite3_column_int64(statement, 7)
                )
            )
        }
        return result
    }

    /// Mirrors `SessionArchive.transcript(cardID:sessionID:)` in Kando.
    func transcript(_ entry: Entry) throws -> ArchivedTranscriptRows {
        var rows: [(path: String, format: String, session: String, size: Int64, encoding: String, data: Data)] = []
        try query(
            """
            SELECT path, format, agent_session_id, size, encoding, data FROM transcript_file f
            WHERE card_id = ?1 AND agent_session_id = ?2 COLLATE NOCASE
              AND generation = (SELECT MAX(generation) FROM transcript_file g
                                WHERE g.card_id = f.card_id AND g.path = f.path)
            ORDER BY path
            """,
            [entry.cardID, entry.sessionID]
        ) { statement in
            let count = Int(sqlite3_column_bytes(statement, 5))
            let data = sqlite3_column_blob(statement, 5).map { Data(bytes: $0, count: count) } ?? Data()
            rows.append((
                Self.text(statement, 0), Self.text(statement, 1), Self.text(statement, 2),
                sqlite3_column_int64(statement, 3), Self.text(statement, 4), data
            ))
        }
        return ArchivedTranscriptRows(rows: rows)
    }

    // MARK: - SQLite

    private func query(_ sql: String, _ values: [String] = [], row: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw CorpusError(String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient)
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try row(statement)
            case SQLITE_DONE: return
            default: throw CorpusError(String(cString: sqlite3_errmsg(handle)))
            }
        }
    }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }
}

/// Raw rows for one transcript, inflated on demand.
struct ArchivedTranscriptRows {
    var rows: [(path: String, format: String, session: String, size: Int64, encoding: String, data: Data)]

    func archive() throws -> ArchivedTranscript {
        guard let first = rows.first else { throw CorpusError("The transcript has no files.") }
        return ArchivedTranscript(
            format: first.format,
            agentSessionID: first.session,
            files: try rows.map { row in
                ArchivedTranscript.File(path: row.path, data: try Self.inflate(row.data, encoding: row.encoding, size: row.size))
            }
        )
    }

    private static func inflate(_ data: Data, encoding: String, size: Int64) throws -> Data {
        guard size > 0 else { return Data() }
        guard encoding == "deflate" else { return data }
        return try (data as NSData).decompressed(using: .zlib) as Data
    }
}

struct CorpusError: LocalizedError {
    var message: String
    var errorDescription: String? { message }

    init(_ message: String) {
        self.message = message
    }
}
