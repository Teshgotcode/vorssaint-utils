// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import SQLite3

/// The Hermes reader's turns, straight from the rows its database reader hands
/// over.
enum HermesAgentTests {
    static func run(_ suite: TestSuite) {
        let reader = AgentProvider.hermes.reader
        let began = Date(timeIntervalSince1970: 1_790_088_000)
        var state = AgentLogState()
        let context = AgentLogEntry.turnContext(model: "nousresearch/hermes-4", project: "Fix the build")
        let prompt = line(#"{"id":"1","session_id":"s","role":"user","time_created":1790088000,"title":"Fix the build","model":"nousresearch/hermes-4"}"#)
        suite.expect(reader.parse(prompt, state: &state, now: began) == [.turnBegan(began), context],
                     "a Hermes prompt opens its turn with the session's model and title")
        let tool = line(#"{"id":"2","session_id":"s","role":"tool","time_created":1790088020}"#)
        suite.expect(reader.parse(tool, state: &state, now: began)
                        == [context, .turnActive(Date(timeIntervalSince1970: 1_790_088_020))],
                     "a tool result keeps the turn going")
        let call = line(#"{"id":"3","session_id":"s","role":"assistant","time_created":1790088040,"finish":"tool_calls"}"#)
        suite.expect(reader.parse(call, state: &state, now: began).last
                        == .turnActive(Date(timeIntervalSince1970: 1_790_088_040)),
                     "a reply that calls a tool keeps the turn going")
        let done = line(#"{"id":"4","session_id":"s","role":"assistant","time_created":1790088100,"finish":"stop"}"#)
        suite.expect(reader.parse(done, state: &state, now: began).last
                        == .turnEnded(Date(timeIntervalSince1970: 1_790_088_100), completed: true, duration: 100),
                     "a finished reply ends the turn with its real duration")
        suite.expect(reader.parse(tool, state: &state, now: began).isEmpty,
                     "a tool result outside a turn is nothing")
        let streaming = line(#"{"id":"5","session_id":"s","role":"assistant","time_created":1790088200,"finish":"tool_calls"}"#)
        suite.expect(reader.parse(streaming, state: &state, now: began)
                        == [.turnBegan(Date(timeIntervalSince1970: 1_790_088_200)), context],
                     "a reply that arrives without a prompt, as one written when the reading began, opens a turn")
        let failed = line(#"{"id":"8","session_id":"s","role":"assistant","time_created":1790088290}"#)
        suite.expect(reader.parse(failed, state: &state, now: began).last
                        == .turnEnded(Date(timeIntervalSince1970: 1_790_088_290), completed: true, duration: 90),
                     "a reply cut off without a finish, as when the app quits mid-turn, ends the turn")
        let error = line(#"{"id":"9","session_id":"s","role":"assistant","time_created":1790088295}"#)
        suite.expect(reader.parse(error, state: &state, now: began).isEmpty
                        && state.hermesSessions["s"]?.turnOpen == false,
                     "an error reply saved without a finish opens no turn of its own")
        let meta = line(#"{"id":"6","session_id":"s","role":"session_meta","time_created":1790088210}"#)
        suite.expect(reader.parse(meta, state: &state, now: began).isEmpty,
                     "session metadata holds no turn")
        let other = line(#"{"id":"7","session_id":"t","role":"user","time_created":1790088300,"directory":"/Users/me/code/app"}"#)
        suite.expect(reader.parse(other, state: &state, now: began).first == .turnBegan(Date(timeIntervalSince1970: 1_790_088_300))
                        && state.hermesSessions["t"]?.project == "app",
                     "a second session tracks its own turn beside the first, named by its folder")
        suite.expect(reader.parse(line(#"{"type":"reset"}"#), state: &state, now: began) == [.reset(began)]
                        && state.hermesSessions.isEmpty,
                     "a replaced database forgets its sessions")
        sqlTests(suite)
    }

    private static func line(_ json: String) -> Data { Data(json.utf8) }

    private static let schema = """
    CREATE TABLE sessions (
        id TEXT PRIMARY KEY,
        title TEXT,
        display_name TEXT,
        cwd TEXT,
        parent_session_id TEXT,
        model TEXT
    );
    CREATE TABLE messages (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        session_id TEXT NOT NULL,
        role TEXT NOT NULL,
        timestamp REAL NOT NULL,
        finish_reason TEXT
    );
    """

    private static func sqlTests(_ suite: TestSuite) {
        importedHistory(suite)
        inPlaceRewind(suite)
        interleavedSessions(suite)
    }

    /// An imported old row can have a larger id than a recent prompt. The
    /// first read must find the recent row by its timestamp, not by max(id).
    private static func importedHistory(_ suite: TestSuite) {
        let now = Date()
        let recent = now.timeIntervalSince1970 - 60
        let old = now.timeIntervalSince1970 - 7 * 3600
        withDatabase(suite, """
        INSERT INTO sessions (id, title, display_name, cwd, parent_session_id, model) VALUES
          ('live', 'Live project', NULL, '/tmp/live', NULL, 'model/live'),
          ('old', 'Old project', NULL, '/tmp/old', NULL, 'model/old');
        INSERT INTO messages (id, session_id, role, timestamp, finish_reason) VALUES
          (1, 'live', 'user', \(recent), NULL),
          (2, 'old', 'assistant', \(old), 'stop');
        """) { path in
            let cursor = AgentLogCursor(path: path, provider: .hermes)
            let rows = payloads(cursor)
            suite.expect(rows.contains { row in
                            row["session_id"] as? String == "live" && row["role"] as? String == "user"
                         } && cursor.offset == 1,
                         "an imported old row after a recent prompt does not hide the live turn")
            suite.expect(!rows.contains { $0["session_id"] as? String == "old" },
                         "rows older than the reading window stay out")
        }
    }

    /// Rewriting the same database in place must reset both the reader cursor
    /// and the turns already applied to the usage store.
    private static func inPlaceRewind(_ suite: TestSuite) {
        let now = Date()
        let stamp = now.timeIntervalSince1970 - 120
        withDatabase(suite, """
        INSERT INTO sessions (id, title, display_name, cwd, parent_session_id, model) VALUES
          ('old', 'Old turn', NULL, '/tmp/old', NULL, 'model/old');
        INSERT INTO messages (id, session_id, role, timestamp, finish_reason) VALUES
          (1, 'old', 'user', \(stamp), NULL),
          (2, 'old', 'assistant', \(stamp + 10), 'tool_calls');
        """) { path in
            let cursor = AgentLogCursor(path: path, provider: .hermes)
            let store = AgentUsageStore()
            store.reportsTransitions = true
            _ = readIntoStore(cursor, store, now: now)
            let oldID = "\(path)#old"
            let newID = "\(path)#new"
            suite.expect(store.live.contains { $0.id == oldID }, "the initial Hermes turn is open")
            guard execute(path, """
            DELETE FROM messages;
            DELETE FROM sessions;
            INSERT INTO sessions (id, title, display_name, cwd, parent_session_id, model) VALUES
              ('new', 'New turn', NULL, '/tmp/new', NULL, 'model/new');
            INSERT INTO messages (id, session_id, role, timestamp, finish_reason) VALUES
              (1, 'new', 'user', \(stamp + 20), NULL);
            """) else {
                suite.expect(false, "the Hermes database can be rewound in place")
                return
            }
            let second = readIntoStore(cursor, store, now: now)
            suite.expect(second.reset && store.live.contains { $0.id == newID }
                            && !store.live.contains { $0.id == oldID },
                         "an in-place rewind clears removed turns and reads the new row")
        }
    }

    /// Two sessions can be interleaved in one database. The first snapshot of
    /// each turn must retain that session's own model and project labels.
    private static func interleavedSessions(_ suite: TestSuite) {
        let now = Date()
        let start = now.timeIntervalSince1970 - 300
        withDatabase(suite, """
        INSERT INTO sessions (id, title, display_name, cwd, parent_session_id, model) VALUES
          ('a', 'Alpha', NULL, '/tmp/alpha', NULL, 'model/alpha'),
          ('b', 'Beta', NULL, '/tmp/beta', NULL, 'model/beta');
        INSERT INTO messages (id, session_id, role, timestamp, finish_reason) VALUES
          (1, 'a', 'user', \(start), NULL),
          (2, 'b', 'user', \(start + 10), NULL);
        """) { path in
            let cursor = AgentLogCursor(path: path, provider: .hermes)
            let store = AgentUsageStore()
            store.reportsTransitions = true
            _ = readIntoStore(cursor, store, now: now)
            let alpha = store.live.first { $0.id == "\(path)#a" }
            let beta = store.live.first { $0.id == "\(path)#b" }
            suite.expect(alpha?.model == "model/alpha" && alpha?.project == "Alpha"
                            && beta?.model == "model/beta" && beta?.project == "Beta",
                         "the first snapshot of each interleaved session keeps its own title and model")
            guard execute(path, """
            INSERT INTO messages (id, session_id, role, timestamp, finish_reason) VALUES
              (3, 'a', 'assistant', \(start + 20), 'stop'),
              (4, 'b', 'assistant', \(start + 30), 'stop');
            """) else {
                suite.expect(false, "the interleaved Hermes fixture can be completed")
                return
            }
            let second = readIntoStore(cursor, store, now: now)
            let projects = second.events.compactMap { event -> String? in
                if case .finished(_, _, _, _, let project) = event { return project }
                return nil
            }
            suite.expect(store.live.isEmpty && Set(projects) == Set(["Alpha", "Beta"]),
                         "interleaved sessions finish independently with their own projects")
        }
    }

    private static func payloads(_ cursor: AgentLogCursor) -> [[String: Any]] {
        var result: [[String: Any]] = []
        AgentHermesReader.readAppended(cursor) { data in
            if let object = AgentLogParser.object(data) { result.append(object) }
        }
        return result
    }

    private static func readIntoStore(_ cursor: AgentLogCursor, _ store: AgentUsageStore,
                                      now: Date) -> (events: [AgentUsageEvent], reset: Bool) {
        var events: [AgentUsageEvent] = []
        var reset = false
        AgentHermesReader.readAppended(cursor) { data in
            if let object = AgentLogParser.object(data), object["type"] as? String == "reset" {
                reset = true
            }
            let entries = HermesReader().parse(data, state: &cursor.state, now: now)
            guard !entries.isEmpty else { return }
            let file = "\(cursor.path)#\(cursor.state.session)"
            events += store.apply(entries, file: file, provider: .hermes, tracksTurns: true,
                                  modified: cursor.modified, now: now)
        }
        return (events, reset)
    }

    private static func withDatabase(_ suite: TestSuite, _ statements: String,
                                     _ body: (String) -> Void) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "vorss-hermes-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            suite.expect(false, "temporary Hermes database folder opens: \(error.localizedDescription)")
            return
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "state.db").path
        guard execute(path, schema + statements) else {
            suite.expect(false, "temporary Hermes database fixture executes")
            return
        }
        body(path)
    }

    private static func execute(_ path: String, _ sql: String) -> Bool {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, let database = db else {
            if let db { sqlite3_close(db) }
            return false
        }
        defer { sqlite3_close(database) }
        return sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK
    }
}
