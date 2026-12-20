import Foundation
import SQLite3

struct CodexDesktopAuthSnapshot: Equatable, Sendable {
    enum OwnerState: Equatable, Sendable {
        case unknown
        case signedOut
        case account(ownerHash: String, accountIdentifier: String?, userIdentifier: String?)
    }

    struct DesktopThreadCreation: Equatable, Sendable {
        let threadID: String
        let createdAt: Date
        let creatorAccountID: String
        let creatorUserID: String?
    }

    let ownerState: OwnerState
    let stateModifiedAt: Date?
    let latestDesktopThreadCreation: DesktopThreadCreation?

    static let empty = CodexDesktopAuthSnapshot(
        ownerState: .unknown,
        stateModifiedAt: nil,
        latestDesktopThreadCreation: nil
    )
}

protocol CodexDesktopStateReading {
    func readSnapshot() -> CodexDesktopAuthSnapshot
}

/// Read-only observer for Codex Desktop's own persisted active-account state
/// (`.codex-global-state.sqlite` / `.codex-global-state.json`) and newly created
/// desktop thread metadata (`state_5.sqlite`). Never reads auth tokens or
/// conversation message bodies, and skips SQLite opens whenever file stamps match.
final class CodexDesktopStateReader: CodexDesktopStateReading {
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let ownerContentKey = "electron-renderer-content-owner"
    private static let ownerAtomsPrefix = "electron-owner-atoms:"
    private static let accountSectionImportPrefix = "account-section-import-owner:"
    private static let signedOutMarker = "signed-out"

    private struct FileStamp: Equatable {
        let size: UInt64
        let modifiedAt: Date
        let inode: UInt64
    }

    private let codexHomeURL: URL
    private let fileManager: FileManager
    private var cachedGlobalStamps: [FileStamp?] = []
    private var cachedThreadStamps: [FileStamp?] = []
    private var hasCachedGlobalResult = false
    private var hasCachedThreadResult = false
    private var cachedOwnerState: CodexDesktopAuthSnapshot.OwnerState = .unknown
    private var cachedStateModifiedAt: Date?
    private var cachedLatestThreadCreation: CodexDesktopAuthSnapshot.DesktopThreadCreation?

    init(codexHomeURL: URL, fileManager: FileManager = .default) {
        self.codexHomeURL = codexHomeURL
        self.fileManager = fileManager
    }

    func readSnapshot() -> CodexDesktopAuthSnapshot {
        let globalSQLiteURL = codexHomeURL.appendingPathComponent(".codex-global-state.sqlite")
        let globalSQLiteWALURL = URL(fileURLWithPath: globalSQLiteURL.path + "-wal")
        let globalJSONURL = codexHomeURL.appendingPathComponent(".codex-global-state.json")

        let globalStamps = [
            fileStamp(for: globalSQLiteURL),
            fileStamp(for: globalSQLiteWALURL),
            fileStamp(for: globalJSONURL)
        ]
        if !hasCachedGlobalResult || globalStamps != cachedGlobalStamps {
            cachedGlobalStamps = globalStamps
            hasCachedGlobalResult = true
            let resolved = readGlobalOwnerState(
                sqliteURL: globalSQLiteURL,
                sqliteStamp: globalStamps[0],
                sqliteWALStamp: globalStamps[1],
                jsonURL: globalJSONURL,
                jsonStamp: globalStamps[2]
            )
            cachedOwnerState = resolved.ownerState
            cachedStateModifiedAt = resolved.modifiedAt
        }

        let stateDBURL = codexHomeURL.appendingPathComponent("state_5.sqlite")
        let stateDBWALURL = URL(fileURLWithPath: stateDBURL.path + "-wal")
        let threadStamps = [
            fileStamp(for: stateDBURL),
            fileStamp(for: stateDBWALURL)
        ]
        if !hasCachedThreadResult || threadStamps != cachedThreadStamps {
            cachedThreadStamps = threadStamps
            hasCachedThreadResult = true
            cachedLatestThreadCreation = readLatestDesktopThreadCreation(databaseURL: stateDBURL)
        }

        return CodexDesktopAuthSnapshot(
            ownerState: cachedOwnerState,
            stateModifiedAt: cachedStateModifiedAt,
            latestDesktopThreadCreation: cachedLatestThreadCreation
        )
    }

    private func fileStamp(for url: URL) -> FileStamp? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let modifiedAt = attributes[.modificationDate] as? Date else {
            return nil
        }
        return FileStamp(
            size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0,
            modifiedAt: modifiedAt,
            inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        )
    }

    // MARK: - Global State (.codex-global-state.sqlite / .json)

    private func readGlobalOwnerState(
        sqliteURL: URL,
        sqliteStamp: FileStamp?,
        sqliteWALStamp: FileStamp?,
        jsonURL: URL,
        jsonStamp: FileStamp?
    ) -> (ownerState: CodexDesktopAuthSnapshot.OwnerState, modifiedAt: Date?) {
        if sqliteStamp != nil, let sqliteOwner = readSQLiteGlobalOwner(databaseURL: sqliteURL) {
            let modifiedAt = [sqliteStamp?.modifiedAt, sqliteWALStamp?.modifiedAt]
                .compactMap { $0 }
                .max()
            return (sqliteOwner, modifiedAt)
        }

        if jsonStamp != nil, let jsonOwner = readJSONGlobalOwner(jsonURL: jsonURL) {
            return (jsonOwner, jsonStamp?.modifiedAt)
        }

        return (.unknown, nil)
    }

    private func readSQLiteGlobalOwner(
        databaseURL: URL
    ) -> CodexDesktopAuthSnapshot.OwnerState? {
        var database: OpaquePointer?
        guard sqlite3_open_v2(
            databaseURL.path,
            &database,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX,
            nil
        ) == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            return nil
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 25)

        guard readUserVersion(database) != 0, settingsTableExists(database) else {
            return nil
        }

        guard let rawOwnerJSON = querySingleText(
            database: database,
            sql: "SELECT value FROM settings WHERE scope = 'global' AND key = ? LIMIT 1",
            bindings: [Self.ownerContentKey]
        ) else {
            return .unknown
        }

        guard let ownerValue = decodeJSONString(rawOwnerJSON)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !ownerValue.isEmpty else {
            return .unknown
        }

        if ownerValue == Self.signedOutMarker {
            return .signedOut
        }

        let resolvedPair = queryOwnerAccountPair(database: database, ownerHash: ownerValue)
        return .account(
            ownerHash: ownerValue,
            accountIdentifier: resolvedPair?.accountID,
            userIdentifier: resolvedPair?.userID
        )
    }

    private func queryOwnerAccountPair(
        database: OpaquePointer,
        ownerHash: String
    ) -> (accountID: String, userID: String?)? {
        let scope = "\(Self.ownerAtomsPrefix)\(ownerHash)"
        let pattern = "\(Self.accountSectionImportPrefix)%"
        let sql = "SELECT key, value FROM settings WHERE scope = ? AND key LIKE ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            return nil
        }
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_text(statement, 1, scope, -1, Self.sqliteTransient)
        sqlite3_bind_text(statement, 2, pattern, -1, Self.sqliteTransient)

        var candidates: [(accountID: String, userID: String?)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let rawKey = sqlite3_column_text(statement, 0) else { continue }
            let key = String(cString: rawKey)
            let accountID = String(key.dropFirst(Self.accountSectionImportPrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !accountID.isEmpty else { continue }
            let rawValue = sqlite3_column_text(statement, 1).map { String(cString: $0) }
            let userID = rawValue.flatMap(decodeJSONString)?
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if let userID, !userID.isEmpty {
                let candidateIdentity = AccountIdentity(
                    accountIdentifier: accountID,
                    userIdentifier: userID,
                    email: nil,
                    planType: nil,
                    fingerprint: ""
                )
                if candidateIdentity.ownerHash == ownerHash {
                    return (accountID, userID)
                }
            }
            candidates.append((accountID, userID))
        }

        return candidates.count == 1 ? candidates[0] : nil
    }

    private func readJSONGlobalOwner(
        jsonURL: URL
    ) -> CodexDesktopAuthSnapshot.OwnerState? {
        guard let data = try? Data(contentsOf: jsonURL),
              let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        guard let rawOwner = (document[Self.ownerContentKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawOwner.isEmpty else {
            return .unknown
        }
        if rawOwner == Self.signedOutMarker {
            return .signedOut
        }

        let scopeKey = "\(Self.ownerAtomsPrefix)\(rawOwner)"
        if let ownerAtoms = document[scopeKey] as? [String: Any] {
            var candidates: [(accountID: String, userID: String?)] = []
            for (key, value) in ownerAtoms where key.hasPrefix(Self.accountSectionImportPrefix) {
                let accountID = String(key.dropFirst(Self.accountSectionImportPrefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !accountID.isEmpty else { continue }
                let userID = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let userID, !userID.isEmpty {
                    let candidate = AccountIdentity(
                        accountIdentifier: accountID,
                        userIdentifier: userID,
                        email: nil,
                        planType: nil,
                        fingerprint: ""
                    )
                    if candidate.ownerHash == rawOwner {
                        return .account(
                            ownerHash: rawOwner,
                            accountIdentifier: accountID,
                            userIdentifier: userID
                        )
                    }
                }
                candidates.append((accountID, userID))
            }
            if candidates.count == 1 {
                return .account(
                    ownerHash: rawOwner,
                    accountIdentifier: candidates[0].accountID,
                    userIdentifier: candidates[0].userID
                )
            }
        }

        return .account(ownerHash: rawOwner, accountIdentifier: nil, userIdentifier: nil)
    }

    // MARK: - state_5.sqlite Newly Created Desktop Thread Metadata

    private func readLatestDesktopThreadCreation(
        databaseURL: URL
    ) -> CodexDesktopAuthSnapshot.DesktopThreadCreation? {
        guard fileManager.fileExists(atPath: databaseURL.path) else { return nil }
        var database: OpaquePointer?
        guard sqlite3_open_v2(
            databaseURL.path,
            &database,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX,
            nil
        ) == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            return nil
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 25)

        let sql = """
        SELECT id, created_at, creator_account_id, creator_user_id
        FROM threads
        WHERE originator = 'Codex Desktop'
          AND creator_account_id IS NOT NULL
          AND creator_account_id != ''
        ORDER BY created_at DESC
        LIMIT 1
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            return nil
        }
        defer { sqlite3_finalize(statement) }

        guard sqlite3_step(statement) == SQLITE_ROW,
              let rawID = sqlite3_column_text(statement, 0),
              let rawAccountID = sqlite3_column_text(statement, 2) else {
            return nil
        }

        let threadID = String(cString: rawID).trimmingCharacters(in: .whitespacesAndNewlines)
        let accountID = String(cString: rawAccountID).trimmingCharacters(in: .whitespacesAndNewlines)
        let rawEpoch = sqlite3_column_double(statement, 1)
        guard !threadID.isEmpty, !accountID.isEmpty, rawEpoch > 0 else {
            return nil
        }
        let seconds = rawEpoch > 1_000_000_000_000 ? rawEpoch / 1_000 : rawEpoch
        let userID = sqlite3_column_text(statement, 3)
            .map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }

        return CodexDesktopAuthSnapshot.DesktopThreadCreation(
            threadID: threadID,
            createdAt: Date(timeIntervalSince1970: seconds),
            creatorAccountID: accountID,
            creatorUserID: userID
        )
    }

    // MARK: - SQLite Helpers

    private func readUserVersion(_ database: OpaquePointer) -> Int32 {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            return 0
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int(statement, 0)
    }

    private func settingsTableExists(_ database: OpaquePointer) -> Bool {
        querySingleText(
            database: database,
            sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'settings' LIMIT 1",
            bindings: []
        ) != nil
    }

    private func querySingleText(
        database: OpaquePointer,
        sql: String,
        bindings: [String]
    ) -> String? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            return nil
        }
        defer { sqlite3_finalize(statement) }

        for (index, value) in bindings.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, Self.sqliteTransient)
        }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let text = sqlite3_column_text(statement, 0) else {
            return nil
        }
        return String(cString: text)
    }

    private func decodeJSONString(_ raw: String) -> String? {
        guard let data = raw.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? String else {
            return nil
        }
        return value
    }
}
