import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

#if os(iOS)
import BackgroundTasks
#endif

/// Durable on-device catalogue mirror. The remote catalogue remains untouched
/// until a complete local mirror has been verified by the app.
actor EclipseLocalCatalogueDatabase {
    static let shared = EclipseLocalCatalogueDatabase()
    private var handle: OpaquePointer?

    private init() {}

    private var databaseURL: URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EclipseCatalogue", isDirectory: true)
        return root.appendingPathComponent("catalogue.sqlite")
    }

    private func openIfNeeded() throws {
        guard handle == nil else { return }
        let directory = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var database: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let database else {
            throw Self.databaseError(database, operation: "open")
        }
        handle = database
        sqlite3_busy_timeout(database, 10_000)
        try execute("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;")
        try execute("""
            CREATE TABLE IF NOT EXISTS catalogue_titles (
                media_type TEXT NOT NULL,
                database_id INTEGER NOT NULL,
                tmdb_id INTEGER,
                title TEXT NOT NULL DEFAULT '',
                release_year INTEGER,
                rating REAL,
                payload BLOB NOT NULL,
                updated_at TEXT NOT NULL,
                PRIMARY KEY(media_type, database_id)
            );
            CREATE TABLE IF NOT EXISTS catalogue_seasons (
                media_type TEXT NOT NULL,
                title_id INTEGER NOT NULL,
                season_number INTEGER NOT NULL,
                payload BLOB NOT NULL,
                updated_at TEXT NOT NULL,
                PRIMARY KEY(media_type, title_id, season_number)
            );
            CREATE TABLE IF NOT EXISTS catalogue_episodes (
                media_type TEXT NOT NULL,
                title_id INTEGER NOT NULL,
                season_number INTEGER NOT NULL,
                episode_number INTEGER NOT NULL,
                payload BLOB NOT NULL,
                updated_at TEXT NOT NULL,
                PRIMARY KEY(media_type, title_id, season_number, episode_number)
            );
            CREATE TABLE IF NOT EXISTS catalogue_maintenance_state (
                media_type TEXT NOT NULL,
                title_id INTEGER NOT NULL,
                last_checked_at TEXT NOT NULL,
                status TEXT NOT NULL,
                error TEXT,
                PRIMARY KEY(media_type, title_id)
            );
            CREATE TABLE IF NOT EXISTS catalogue_sync_state (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS catalogue_titles_year_idx ON catalogue_titles(media_type, release_year);
            CREATE INDEX IF NOT EXISTS catalogue_seasons_title_idx ON catalogue_seasons(media_type, title_id, season_number);
            CREATE INDEX IF NOT EXISTS catalogue_episodes_title_idx ON catalogue_episodes(media_type, title_id, season_number, episode_number);
            """)
    }

    private func execute(_ sql: String) throws {
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(error)
            throw NSError(domain: "EclipseLocalCatalogueDatabase", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private static func bindText(_ statement: OpaquePointer, _ index: Int32, _ value: String?) {
        guard let value else {
            sqlite3_bind_null(statement, index)
            return
        }
        value.withCString { pointer in
            sqlite3_bind_text(statement, index, pointer, -1, SQLITE_TRANSIENT)
        }
    }

    private static func databaseError(_ database: OpaquePointer?, operation: String) -> NSError {
        let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite unavailable"
        return NSError(domain: "EclipseLocalCatalogueDatabase", code: 2,
                       userInfo: [NSLocalizedDescriptionKey: "\(operation): \(message)"])
    }

    func upsertTitles(_ rows: [[String: Any]], mediaType: String) throws {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        try execute("BEGIN IMMEDIATE TRANSACTION")
        var shouldCommit = false
        defer { try? execute(shouldCommit ? "COMMIT" : "ROLLBACK") }
        let statementSQL = """
            INSERT INTO catalogue_titles(media_type,database_id,tmdb_id,title,release_year,rating,payload,updated_at)
            VALUES(?,?,?,?,?,?,?,?)
            ON CONFLICT(media_type,database_id) DO UPDATE SET
              tmdb_id=COALESCE(excluded.tmdb_id,catalogue_titles.tmdb_id),
              title=CASE WHEN excluded.title='' THEN catalogue_titles.title ELSE excluded.title END,
              release_year=COALESCE(excluded.release_year,catalogue_titles.release_year),
              rating=COALESCE(excluded.rating,catalogue_titles.rating),
              payload=excluded.payload, updated_at=excluded.updated_at
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, statementSQL, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw Self.databaseError(handle, operation: "prepare_title_upsert")
        }
        defer { sqlite3_finalize(statement) }
        for row in rows {
            guard let id = Self.intValue(row["id"] ?? row["database_id"] ?? row["databaseId"]), id > 0 else { continue }
            let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .fragmentsAllowed])
            let metadata = row["metadata"] as? [String: Any] ?? [:]
            let sourceIDs = row["source_ids"] as? [String: Any] ?? row["sourceIds"] as? [String: Any] ?? [:]
            let tmdb = Self.intValue(sourceIDs["tmdb"] ?? row["tmdb_id"] ?? row["tmdbId"])
            let title = (row["title"] as? String) ?? (row["name"] as? String) ?? ""
            let year = Self.intValue(row["release_year"] ?? row["releaseYear"] ?? metadata["releaseYear"])
            let rating = Self.doubleValue(row["rating"] ?? row["vote_average"] ?? metadata["rating"])
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            Self.bindText(statement, 1, mediaType)
            sqlite3_bind_int64(statement, 2, sqlite3_int64(id))
            if let tmdb { sqlite3_bind_int64(statement, 3, sqlite3_int64(tmdb)) } else { sqlite3_bind_null(statement, 3) }
            Self.bindText(statement, 4, title)
            if let year { sqlite3_bind_int(statement, 5, Int32(year)) } else { sqlite3_bind_null(statement, 5) }
            if let rating { sqlite3_bind_double(statement, 6, rating) } else { sqlite3_bind_null(statement, 6) }
            _ = data.withUnsafeBytes { bytes in
                sqlite3_bind_blob(statement, 7, bytes.baseAddress, Int32(bytes.count), SQLITE_TRANSIENT)
            }
            Self.bindText(statement, 8, ISO8601DateFormatter().string(from: Date()))
            guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.databaseError(handle, operation: "upsert_title") }
        }
        shouldCommit = true
    }

    func updateTitlePoster(databaseID: String, mediaType: String, posterURL: String,
                            width: Int, height: Int) throws {
        try openIfNeeded()
        guard let handle, let id = Int64(databaseID), id > 0,
              width >= 1080, height >= 1920,
              let components = URLComponents(string: posterURL),
              components.scheme == "https", components.host == "image.tmdb.org" else { return }
        let selectSQL = "SELECT payload FROM catalogue_titles WHERE media_type=? AND database_id=? LIMIT 1"
        var select: OpaquePointer?
        guard sqlite3_prepare_v2(handle, selectSQL, -1, &select, nil) == SQLITE_OK, let select else {
            throw Self.databaseError(handle, operation: "prepare_poster_read")
        }
        defer { sqlite3_finalize(select) }
        Self.bindText(select, 1, mediaType)
        sqlite3_bind_int64(select, 2, id)
        guard sqlite3_step(select) == SQLITE_ROW,
              let bytes = sqlite3_column_blob(select, 0) else { return }
        let count = Int(sqlite3_column_bytes(select, 0))
        guard count > 0 else { return }
        let data = Data(bytes: bytes, count: count)
        guard var row = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        func object(_ value: Any?) -> [String: Any] {
            if let value = value as? [String: Any] { return value }
            if let raw = value as? String, let data = raw.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return parsed
            }
            return [:]
        }
        var artwork = object(row["artwork"])
        artwork["url"] = posterURL
        artwork["posterURL"] = posterURL
        artwork["thumbnailURL"] = posterURL
        artwork["posterWidth"] = width
        artwork["posterHeight"] = height
        artwork["posterLanguage"] = "en"
        artwork["titleLanguage"] = "en"
        artwork["titleLanguageVerified"] = true
        artwork["titleBearingPosterVerified"] = true
        artwork["titleLanguageSource"] = "TMDB English title poster"
        artwork["posterTitleless"] = false
        artwork["titleless"] = false
        row["artwork"] = artwork
        row["posterURL"] = posterURL
        row["posterUrl"] = posterURL
        row["thumbnailURL"] = posterURL
        row["thumbnailUrl"] = posterURL
        row["thumbnail_asset"] = posterURL
        row["posterTitleless"] = false
        var metadata = object(row["metadata"])
        metadata["posterURL"] = posterURL
        metadata["posterLanguage"] = "en"
        metadata["posterTitleLanguageVerified"] = true
        metadata["posterTitleless"] = false
        metadata["titleLanguageSource"] = "TMDB English title poster"
        var artworkVersion = metadata["englishFullHdArtwork"] as? [String: Any] ?? [:]
        artworkVersion["poster"] = [
            "url": posterURL, "width": width, "height": height, "source": "TMDB", "language": "en"
        ]
        metadata["englishFullHdArtwork"] = artworkVersion
        metadata["englishFullHdArtworkVersion"] = "tmdb-fanart-en-fhd-v14"
        if mediaType == "anime" {
            metadata["animeArtworkAssetURL"] = posterURL
            metadata["animeArtworkAssetVerified"] = true
            metadata["animeArtworkAssetLanguage"] = "en"
            metadata["animeArtworkAssetSource"] = "TMDB"
            row["animeArtworkURL"] = posterURL
            row["anime_artwork_url"] = posterURL
        }
        row["metadata"] = metadata
        let updated = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .fragmentsAllowed])
        let updateSQL = "UPDATE catalogue_titles SET payload=?,updated_at=? WHERE media_type=? AND database_id=?"
        var update: OpaquePointer?
        guard sqlite3_prepare_v2(handle, updateSQL, -1, &update, nil) == SQLITE_OK, let update else {
            throw Self.databaseError(handle, operation: "prepare_poster_update")
        }
        defer { sqlite3_finalize(update) }
        _ = updated.withUnsafeBytes { buffer in
            sqlite3_bind_blob(update, 1, buffer.baseAddress, Int32(buffer.count), SQLITE_TRANSIENT)
        }
        Self.bindText(update, 2, ISO8601DateFormatter().string(from: Date()))
        Self.bindText(update, 3, mediaType)
        sqlite3_bind_int64(update, 4, id)
        guard sqlite3_step(update) == SQLITE_DONE else {
            throw Self.databaseError(handle, operation: "update_poster")
        }
    }

    func upsertSeasons(_ rows: [[String: Any]], mediaType: String) throws {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        try execute("BEGIN IMMEDIATE TRANSACTION")
        var shouldCommit = false
        defer { try? execute(shouldCommit ? "COMMIT" : "ROLLBACK") }
        let sql = """
            INSERT INTO catalogue_seasons(media_type,title_id,season_number,payload,updated_at)
            VALUES(?,?,?,?,?)
            ON CONFLICT(media_type,title_id,season_number)
            DO UPDATE SET payload=excluded.payload,updated_at=excluded.updated_at
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw Self.databaseError(handle, operation: "prepare_season_upsert")
        }
        defer { sqlite3_finalize(statement) }
        for row in rows {
            guard let titleID = Self.intValue(row["title_id"] ?? row["titleId"]),
                  let season = Self.intValue(row["season_number"] ?? row["seasonNumber"]),
                  titleID > 0, season >= 0 else { continue }
            let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .fragmentsAllowed])
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            Self.bindText(statement, 1, mediaType)
            sqlite3_bind_int64(statement, 2, sqlite3_int64(titleID))
            sqlite3_bind_int(statement, 3, Int32(season))
            _ = data.withUnsafeBytes { bytes in
                sqlite3_bind_blob(statement, 4, bytes.baseAddress, Int32(bytes.count), SQLITE_TRANSIENT)
            }
            Self.bindText(statement, 5, ISO8601DateFormatter().string(from: Date()))
            guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.databaseError(handle, operation: "upsert_season") }
        }
        shouldCommit = true
    }

    func upsertEpisodes(_ rows: [[String: Any]], mediaType: String) throws {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        try execute("BEGIN IMMEDIATE TRANSACTION")
        var shouldCommit = false
        defer { try? execute(shouldCommit ? "COMMIT" : "ROLLBACK") }
        let sql = """
            INSERT INTO catalogue_episodes(media_type,title_id,season_number,episode_number,payload,updated_at)
            VALUES(?,?,?,?,?,?)
            ON CONFLICT(media_type,title_id,season_number,episode_number)
            DO UPDATE SET payload=excluded.payload,updated_at=excluded.updated_at
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw Self.databaseError(handle, operation: "prepare_episode_upsert")
        }
        defer { sqlite3_finalize(statement) }
        for row in rows {
            guard let titleID = Self.intValue(row["title_id"] ?? row["titleId"]),
                  let season = Self.intValue(row["season_number"] ?? row["seasonNumber"]),
                  let episode = Self.intValue(row["episode_number"] ?? row["episodeNumber"]),
                  titleID > 0, season >= 0, episode >= 0 else { continue }
            let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .fragmentsAllowed])
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            Self.bindText(statement, 1, mediaType)
            sqlite3_bind_int64(statement, 2, sqlite3_int64(titleID))
            sqlite3_bind_int(statement, 3, Int32(season))
            sqlite3_bind_int(statement, 4, Int32(episode))
            _ = data.withUnsafeBytes { bytes in
                sqlite3_bind_blob(statement, 5, bytes.baseAddress, Int32(bytes.count), SQLITE_TRANSIENT)
            }
            Self.bindText(statement, 6, ISO8601DateFormatter().string(from: Date()))
            guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.databaseError(handle, operation: "upsert_episode") }
        }
        shouldCommit = true
    }

    func mirrorIsComplete() throws -> Bool {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT value FROM catalogue_sync_state WHERE key='mirror.complete' LIMIT 1", -1, &statement, nil) == SQLITE_OK,
              let statement else { throw Self.databaseError(handle, operation: "prepare_mirror_state") }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else { return false }
        return String(cString: value) == "true"
    }

    func loadTitleDetail(mediaType: String, databaseID: Int) throws -> [String: Any]? {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        func readPayloads(_ sql: String) throws -> [[String: Any]] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw Self.databaseError(handle, operation: "prepare_local_detail")
            }
            defer { sqlite3_finalize(statement) }
            Self.bindText(statement, 1, mediaType)
            sqlite3_bind_int64(statement, 2, sqlite3_int64(databaseID))
            var rows: [[String: Any]] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let bytes = sqlite3_column_blob(statement, 0) else { continue }
                let length = Int(sqlite3_column_bytes(statement, 0))
                let data = Data(bytes: bytes, count: length)
                if let row = try JSONSerialization.jsonObject(with: data) as? [String: Any] { rows.append(row) }
            }
            return rows
        }
        let titleRows = try readPayloads("SELECT payload FROM catalogue_titles WHERE media_type=? AND database_id=? LIMIT 1")
        guard var title = titleRows.first else { return nil }
        title["seasons"] = try readPayloads("SELECT payload FROM catalogue_seasons WHERE media_type=? AND title_id=? ORDER BY season_number")
        title["episodes"] = try readPayloads("SELECT payload FROM catalogue_episodes WHERE media_type=? AND title_id=? ORDER BY season_number,episode_number")
        return title
    }

    func loadAllTitles(mediaType: String) throws -> [[String: Any]] {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT payload FROM catalogue_titles WHERE media_type=? ORDER BY database_id", -1, &statement, nil) == SQLITE_OK,
              let statement else { throw Self.databaseError(handle, operation: "prepare_local_browse") }
        defer { sqlite3_finalize(statement) }
        Self.bindText(statement, 1, mediaType)
        var rows: [[String: Any]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let bytes = sqlite3_column_blob(statement, 0) else { continue }
            let length = Int(sqlite3_column_bytes(statement, 0))
            let data = Data(bytes: bytes, count: length)
            if let row = try JSONSerialization.jsonObject(with: data) as? [String: Any] { rows.append(row) }
        }
        return rows
    }

    func nextTitlesForMaintenance(mediaType: String, limit: Int, titleID: Int? = nil) throws -> [[String: Any]] {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        let sql = """
            SELECT t.payload FROM catalogue_titles t
            LEFT JOIN catalogue_maintenance_state m
              ON m.media_type=t.media_type AND m.title_id=t.database_id
            WHERE t.media_type=? AND (
              (? IS NOT NULL AND t.database_id=?) OR
              (? IS NULL AND (m.last_checked_at IS NULL OR
                m.last_checked_at < strftime('%Y-%m-%dT%H:%M:%fZ','now','-7 days')))
            )
            ORDER BY COALESCE(m.last_checked_at,'1970-01-01T00:00:00Z') ASC, t.database_id ASC
            LIMIT ?
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw Self.databaseError(handle, operation: "prepare_maintenance_queue")
        }
        defer { sqlite3_finalize(statement) }
        Self.bindText(statement, 1, mediaType)
        if let titleID {
            sqlite3_bind_int64(statement, 2, sqlite3_int64(titleID))
            sqlite3_bind_int64(statement, 3, sqlite3_int64(titleID))
            sqlite3_bind_int64(statement, 4, sqlite3_int64(titleID))
        } else {
            sqlite3_bind_null(statement, 2)
            sqlite3_bind_null(statement, 3)
            sqlite3_bind_null(statement, 4)
        }
        sqlite3_bind_int(statement, 5, Int32(max(1, limit)))
        var rows: [[String: Any]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let bytes = sqlite3_column_blob(statement, 0) else { continue }
            let length = Int(sqlite3_column_bytes(statement, 0))
            let data = Data(bytes: bytes, count: length)
            if let row = try JSONSerialization.jsonObject(with: data) as? [String: Any] { rows.append(row) }
        }
        return rows
    }

    func markTitleMaintained(mediaType: String, titleID: Int, status: String, error: String? = nil) throws {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        let sql = """
            INSERT INTO catalogue_maintenance_state(media_type,title_id,last_checked_at,status,error)
            VALUES(?,?,?,?,?)
            ON CONFLICT(media_type,title_id) DO UPDATE SET
              last_checked_at=excluded.last_checked_at,status=excluded.status,error=excluded.error
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw Self.databaseError(handle, operation: "prepare_maintenance_state")
        }
        defer { sqlite3_finalize(statement) }
        Self.bindText(statement, 1, mediaType)
        sqlite3_bind_int64(statement, 2, sqlite3_int64(titleID))
        Self.bindText(statement, 3, ISO8601DateFormatter().string(from: Date()))
        Self.bindText(statement, 4, status)
        if let error { Self.bindText(statement, 5, error) } else { sqlite3_bind_null(statement, 5) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.databaseError(handle, operation: "save_maintenance_state") }
    }

    func insertMissingEpisodes(_ rows: [[String: Any]], mediaType: String) throws {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        try execute("BEGIN IMMEDIATE TRANSACTION")
        var shouldCommit = false
        defer { try? execute(shouldCommit ? "COMMIT" : "ROLLBACK") }
        let sql = """
            INSERT INTO catalogue_episodes(media_type,title_id,season_number,episode_number,payload,updated_at)
            VALUES(?,?,?,?,?,?)
            ON CONFLICT(media_type,title_id,season_number,episode_number) DO NOTHING
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw Self.databaseError(handle, operation: "prepare_missing_episode_insert")
        }
        defer { sqlite3_finalize(statement) }
        for row in rows {
            guard let titleID = Self.intValue(row["title_id"] ?? row["titleId"]),
                  let season = Self.intValue(row["season_number"] ?? row["seasonNumber"]),
                  let episode = Self.intValue(row["episode_number"] ?? row["episodeNumber"]),
                  titleID > 0, season > 0, episode > 0 else { continue }
            let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .fragmentsAllowed])
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            Self.bindText(statement, 1, mediaType)
            sqlite3_bind_int64(statement, 2, sqlite3_int64(titleID))
            sqlite3_bind_int(statement, 3, Int32(season))
            sqlite3_bind_int(statement, 4, Int32(episode))
            _ = data.withUnsafeBytes { bytes in
                sqlite3_bind_blob(statement, 5, bytes.baseAddress, Int32(bytes.count), SQLITE_TRANSIENT)
            }
            Self.bindText(statement, 6, ISO8601DateFormatter().string(from: Date()))
            guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.databaseError(handle, operation: "insert_missing_episode") }
        }
        shouldCommit = true
    }

    func checkpointValue(for key: String) throws -> String? {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT value FROM catalogue_sync_state WHERE key=? LIMIT 1", -1, &statement, nil) == SQLITE_OK,
              let statement else { throw Self.databaseError(handle, operation: "prepare_checkpoint_read") }
        defer { sqlite3_finalize(statement) }
        Self.bindText(statement, 1, key)
        guard sqlite3_step(statement) == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: value)
    }

    func deleteTitle(mediaType: String, databaseID: Int) throws {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        try execute("BEGIN IMMEDIATE TRANSACTION")
        var shouldCommit = false
        defer { try? execute(shouldCommit ? "COMMIT" : "ROLLBACK") }
        for sql in [
            "DELETE FROM catalogue_episodes WHERE media_type=? AND title_id=?",
            "DELETE FROM catalogue_seasons WHERE media_type=? AND title_id=?",
            "DELETE FROM catalogue_maintenance_state WHERE media_type=? AND title_id=?",
            "DELETE FROM catalogue_titles WHERE media_type=? AND database_id=?"
        ] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw Self.databaseError(handle, operation: "prepare_title_delete")
            }
            Self.bindText(statement, 1, mediaType)
            sqlite3_bind_int64(statement, 2, sqlite3_int64(databaseID))
            let status = sqlite3_step(statement)
            sqlite3_finalize(statement)
            guard status == SQLITE_DONE else { throw Self.databaseError(handle, operation: "delete_title") }
        }
        shouldCommit = true
    }

    func saveCheckpoint(_ value: String, for key: String) throws {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        let sql = """
            INSERT INTO catalogue_sync_state(key,value,updated_at) VALUES(?,?,?)
            ON CONFLICT(key) DO UPDATE SET value=excluded.value,updated_at=excluded.updated_at
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw Self.databaseError(handle, operation: "prepare_checkpoint")
        }
        defer { sqlite3_finalize(statement) }
        Self.bindText(statement, 1, key)
        Self.bindText(statement, 2, value)
        Self.bindText(statement, 3, ISO8601DateFormatter().string(from: Date()))
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.databaseError(handle, operation: "save_checkpoint") }
    }

    func counts(for mediaType: String) throws -> (titles: Int, seasons: Int, episodes: Int) {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        func count(_ sql: String) throws -> Int {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw Self.databaseError(handle, operation: "prepare_scoped_count")
            }
            defer { sqlite3_finalize(statement) }
            Self.bindText(statement, 1, mediaType)
            guard sqlite3_step(statement) == SQLITE_ROW else { throw Self.databaseError(handle, operation: "scoped_count") }
            return Int(sqlite3_column_int64(statement, 0))
        }
        return (
            try count("SELECT COUNT(*) FROM catalogue_titles WHERE media_type=?"),
            try count("SELECT COUNT(*) FROM catalogue_seasons WHERE media_type=?"),
            try count("SELECT COUNT(*) FROM catalogue_episodes WHERE media_type=?")
        )
    }

    func counts() throws -> (titles: Int, seasons: Int, episodes: Int) {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        func count(_ sql: String) throws -> Int {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw Self.databaseError(handle, operation: "prepare_count")
            }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { throw Self.databaseError(handle, operation: "count") }
            return Int(sqlite3_column_int64(statement, 0))
        }
        return (
            try count("SELECT COUNT(*) FROM catalogue_titles"),
            try count("SELECT COUNT(*) FROM catalogue_seasons"),
            try count("SELECT COUNT(*) FROM catalogue_episodes")
        )
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }
}

actor EclipseInAppCatalogueImporter {
    static let shared = EclipseInAppCatalogueImporter()
    private let apiBase = URL(string: "https://catalogue-importer-production.up.railway.app")!
    private var running = false
    private let lastSuccessfulSyncKey = "eclipse.localCatalogue.lastSuccessfulSync"
    private let minimumSyncInterval: TimeInterval = 6 * 60 * 60

    func run() async -> Bool {
        guard !running else { return false }
        running = true
        defer { running = false }
        if let lastSync = UserDefaults.standard.object(forKey: lastSuccessfulSyncKey) as? Date,
           Date().timeIntervalSince(lastSync) < minimumSyncInterval {
            return await EclipseInAppCatalogueMaintenance.shared.runBatch()
        }
        do {
            for type in ["anime", "tv"] {
                try Task.checkCancellation()
                let localType = type == "tv" ? "series" : "anime"
                let total = try await syncTitles(type: type)
                guard total > 0 else {
                    throw NSError(domain: "EclipseInAppCatalogueImporter", code: 7,
                                  userInfo: [NSLocalizedDescriptionKey: "Refusing to mark an empty \(type) export as a complete local mirror."])
                }
                let localTitleCount = try await EclipseLocalCatalogueDatabase.shared.counts(for: localType).titles
                guard localTitleCount >= total else {
                    throw NSError(domain: "EclipseInAppCatalogueImporter", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "Local title verification failed for \(type): expected at least \(total), found \(localTitleCount)."])
                }
                try await EclipseLocalCatalogueDatabase.shared.saveCheckpoint("titles:\(total)", for: "\(type).titles")
                let seasonTotal = try await syncSeasons(type: type)
                guard seasonTotal > 0 else {
                    throw NSError(domain: "EclipseInAppCatalogueImporter", code: 8,
                                  userInfo: [NSLocalizedDescriptionKey: "Refusing to accept an empty \(type) season export."])
                }
                let localSeasonCount = try await EclipseLocalCatalogueDatabase.shared.counts(for: localType).seasons
                guard localSeasonCount >= seasonTotal else {
                    throw NSError(domain: "EclipseInAppCatalogueImporter", code: 6,
                                  userInfo: [NSLocalizedDescriptionKey: "Local season verification failed for \(type): expected at least \(seasonTotal), found \(localSeasonCount)."])
                }
                try await EclipseLocalCatalogueDatabase.shared.saveCheckpoint("seasons:\(seasonTotal)", for: "\(type).seasons")
                let episodeTotal = try await syncEpisodes(type: type)
                guard episodeTotal > 0 else {
                    throw NSError(domain: "EclipseInAppCatalogueImporter", code: 9,
                                  userInfo: [NSLocalizedDescriptionKey: "Refusing to accept an empty \(type) episode export."])
                }
                let localEpisodeCount = try await EclipseLocalCatalogueDatabase.shared.counts(for: localType).episodes
                guard localEpisodeCount >= episodeTotal else {
                    throw NSError(domain: "EclipseInAppCatalogueImporter", code: 4,
                                  userInfo: [NSLocalizedDescriptionKey: "Local episode verification failed for \(type): expected at least \(episodeTotal), found \(localEpisodeCount)."])
                }
                try await EclipseLocalCatalogueDatabase.shared.saveCheckpoint("episodes:\(episodeTotal)", for: "\(type).episodes")
            }
            try await EclipseLocalCatalogueDatabase.shared.saveCheckpoint("true", for: "mirror.complete")
            let maintenanceSucceeded = await EclipseInAppCatalogueMaintenance.shared.runBatch()
            let counts = try await EclipseLocalCatalogueDatabase.shared.counts()
            UserDefaults.standard.set(Date(), forKey: lastSuccessfulSyncKey)
            Logger.shared.log("Local catalogue mirror synced: \(counts.titles) titles, \(counts.seasons) seasons, \(counts.episodes) episodes; native maintenance batch \(maintenanceSucceeded ? "completed" : "has retryable errors").", type: "Catalog")
            return maintenanceSucceeded
        } catch is CancellationError {
            Logger.shared.log("Local catalogue sync paused; it will resume on the next launch/background opportunity.", type: "Catalog")
            return false
        } catch {
            Logger.shared.log("Local catalogue sync failed: \(error.localizedDescription)", type: "Catalog")
            let maintenanceSucceeded = await EclipseInAppCatalogueMaintenance.shared.runBatch()
            return maintenanceSucceeded
        }
    }

    private func syncSeasons(type: String) async throws -> Int {
        var page = 1
        var total = 0
        while true {
            try Task.checkCancellation()
            var components = URLComponents(url: apiBase.appendingPathComponent("/api/v1/admin/seasons"), resolvingAgainstBaseURL: false)!
            components.queryItems = [
                URLQueryItem(name: "type", value: type),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "limit", value: "500")
            ]
            var request = URLRequest(url: components.url!)
            request.timeoutInterval = 30
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = root["items"] as? [[String: Any]] else {
                throw NSError(domain: "EclipseInAppCatalogueImporter", code: 5,
                              userInfo: [NSLocalizedDescriptionKey: "Season export returned an invalid response for \(type), page \(page)."])
            }
            try await EclipseLocalCatalogueDatabase.shared.upsertSeasons(rows, mediaType: type == "tv" ? "series" : "anime")
            let reportedTotal = (root["total"] as? NSNumber)?.intValue ?? rows.count
            total = max(total, reportedTotal)
            if rows.isEmpty || page * 500 >= reportedTotal { break }
            page += 1
        }
        return total
    }

    private func syncEpisodes(type: String) async throws -> Int {
        var page = 1
        var total = 0
        while true {
            try Task.checkCancellation()
            var components = URLComponents(url: apiBase.appendingPathComponent("/api/v1/admin/episodes"), resolvingAgainstBaseURL: false)!
            components.queryItems = [
                URLQueryItem(name: "type", value: type),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "limit", value: "500")
            ]
            var request = URLRequest(url: components.url!)
            request.timeoutInterval = 30
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = root["items"] as? [[String: Any]] else {
                throw NSError(domain: "EclipseInAppCatalogueImporter", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Episode export returned an invalid response for \(type), page \(page)."])
            }
            try await EclipseLocalCatalogueDatabase.shared.upsertEpisodes(rows, mediaType: type == "tv" ? "series" : "anime")
            let reportedTotal = (root["total"] as? NSNumber)?.intValue ?? rows.count
            total = max(total, reportedTotal)
            if rows.isEmpty || page * 500 >= reportedTotal { break }
            page += 1
        }
        return total
    }

    private func syncTitles(type: String) async throws -> Int {
        var page = 1
        var total = 0
        while true {
            try Task.checkCancellation()
            var components = URLComponents(url: apiBase.appendingPathComponent("/api/v1/admin/titles"), resolvingAgainstBaseURL: false)!
            components.queryItems = [
                URLQueryItem(name: "type", value: type),
                URLQueryItem(name: "status", value: "published"),
                URLQueryItem(name: "sync", value: "1"),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "limit", value: "50")
            ]
            var request = URLRequest(url: components.url!)
            request.timeoutInterval = 30
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = root["items"] as? [[String: Any]] else {
                throw NSError(domain: "EclipseInAppCatalogueImporter", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Catalogue export returned an invalid response for \(type), page \(page)."])
            }
            try await EclipseLocalCatalogueDatabase.shared.upsertTitles(rows, mediaType: type == "tv" ? "series" : "anime")
            let reportedTotal = (root["total"] as? NSNumber)?.intValue ?? rows.count
            total = max(total, reportedTotal)
            if rows.isEmpty || page * 50 >= reportedTotal { break }
            page += 1
        }
        return total
    }
}

#if os(iOS)
enum EclipseCatalogueBackgroundWork {
    static let identifier = "\(Bundle.main.bundleIdentifier ?? "app.Eclipse.Soupy").catalogue-processing"
    static let backgroundEnabledKey = "catalogueBackgroundSyncEnabled"

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let task = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            schedule()
            let work = Task(priority: .utility) {
                await EclipseInAppCatalogueImporter.shared.run()
            }
            task.expirationHandler = { work.cancel() }
            Task {
                let succeeded = await work.value
                task.setTaskCompleted(success: succeeded && !work.isCancelled)
            }
        }
    }

    static func schedule() {
        guard UserDefaults.standard.bool(forKey: backgroundEnabledKey) else { return }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            Logger.shared.log("Catalogue background processing could not be scheduled: \(error.localizedDescription)", type: "Catalog")
        }
    }
}
#endif

actor EclipseInAppCatalogueMaintenance {
    static let shared = EclipseInAppCatalogueMaintenance()
    private var running = false

    func runBatch(limitPerMediaType: Int = 5, targetMediaType: String? = nil, targetTitleID: Int? = nil) async -> Bool {
        guard !running else { return false }
        running = true
        defer { running = false }
        var successful = true
        for (databaseType, mediaType) in [("anime", "anime"), ("tv", "series")] {
            if let targetMediaType, targetMediaType != mediaType { continue }
            do {
                let titles = try await EclipseLocalCatalogueDatabase.shared.nextTitlesForMaintenance(
                    mediaType: mediaType, limit: limitPerMediaType,
                    titleID: targetMediaType == mediaType ? targetTitleID : nil
                )
                for row in titles {
                    guard !Task.isCancelled else { return false }
                    let id = Self.intValue(row["id"] ?? row["database_id"])
                    let metadata = Self.objectValue(row["metadata"])
                    let animeIdentity = Self.objectValue(metadata["animeIdentitySeed"])
                    let tmdbMediaType = String(describing: metadata["tmdbMediaType"] ?? animeIdentity["tmdbMediaType"] ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if databaseType == "anime" && tmdbMediaType == "movie" {
                        if let id, id > 0 {
                            try await EclipseLocalCatalogueDatabase.shared.markTitleMaintained(
                                mediaType: mediaType, titleID: id, status: "skipped_anime_movie"
                            )
                        }
                        continue
                    }
                    let titleDubLanguages = Self.verifiedLanguages(row)
                    let titleDubProof = Self.hasDubProof(row, mediaType: databaseType)
                    let titleMetadata = metadata
                    let isNativeTMDBAudio = databaseType == "tv"
                        && (titleMetadata["tvImportSourcePolicy"] as? String == "tmdb-native-country"
                            || (titleMetadata["audioEvidenceSource"] as? String)?
                                .localizedCaseInsensitiveContains("TMDB origin-country") == true)
                    let episodeDubProvider = databaseType == "anime"
                        ? "MyDubList title-level audio evidence"
                        : (isNativeTMDBAudio ? "TMDB native audio" : "Cuevana3")
                    guard let id, id > 0, let tmdbID = Self.tmdbID(from: row) else {
                        if let id, id > 0 {
                            try await EclipseLocalCatalogueDatabase.shared.markTitleMaintained(
                                mediaType: mediaType, titleID: id, status: "skipped_no_tmdb_id"
                            )
                        }
                        continue
                    }
                    guard titleDubProof else {
                        try await EclipseLocalCatalogueDatabase.shared.markTitleMaintained(
                            mediaType: mediaType, titleID: id, status: "skipped_no_dub_proof"
                        )
                        continue
                    }
                    do {
                        let show = try await TMDBService.shared.getTVShowWithSeasons(
                            id: tmdbID, forSchedule: false, forEpisodeRecovery: true
                        )
                        var seasonRows: [[String: Any]] = []
                        var episodeRows: [[String: Any]] = []
                        for season in show.seasons where season.seasonNumber >= 0 {
                            try Task.checkCancellation()
                            let detail = try await TMDBService.shared.getSeasonDetails(
                                tvShowId: tmdbID, seasonNumber: season.seasonNumber,
                                forSchedule: false, forEpisodeRecovery: true
                            )
                            seasonRows.append([
                                "title_id": id, "season_number": season.seasonNumber,
                                "season_title": season.name, "release_date": season.airDate as Any? ?? NSNull(),
                                "episode_count": detail.episodes.count,
                                "source_ids": ["tmdbSeasonId": season.id],
                                "metadata": ["posterURL": season.fullPosterURL as Any? ?? NSNull()]
                            ])
                            for episode in detail.episodes where episode.episodeNumber > 0 {
                                episodeRows.append([
                                    "title_id": id, "season_number": episode.seasonNumber,
                                    "episode_number": episode.episodeNumber,
                                    "title": episode.name, "synopsis": episode.overview as Any? ?? NSNull(),
                                    "air_date": episode.airDate as Any? ?? NSNull(),
                                    "runtime_minutes": episode.runtime as Any? ?? NSNull(),
                                    "dubbed": true,
                                    "dub_provider": episodeDubProvider,
                                    "dub_languages": titleDubLanguages,
                                    "audio_languages": titleDubLanguages,
                                    "language": titleDubLanguages.first ?? (databaseType == "tv" ? "es" : "en"),
                                    "title_type": databaseType,
                                    "source_ids": [
                                        "provider": episodeDubProvider,
                                        "catalogSource": "TMDB",
                                        "tmdbEpisodeId": episode.id,
                                        "stillURL": episode.stillURL as Any? ?? NSNull(),
                                        "dubLanguages": titleDubLanguages,
                                        "audioLanguages": titleDubLanguages,
                                        "nativeAudioVerified": isNativeTMDBAudio,
                                        "myDubListTitleEvidence": databaseType == "anime"
                                    ]
                                ])
                            }
                        }
                        try await EclipseLocalCatalogueDatabase.shared.upsertSeasons(seasonRows, mediaType: mediaType)
                        try await EclipseLocalCatalogueDatabase.shared.insertMissingEpisodes(episodeRows, mediaType: mediaType)
                        try await EclipseLocalCatalogueDatabase.shared.markTitleMaintained(
                            mediaType: mediaType, titleID: id, status: "checked"
                        )
                    } catch is CancellationError {
                        return false
                    } catch {
                        successful = false
                        try? await EclipseLocalCatalogueDatabase.shared.markTitleMaintained(
                            mediaType: mediaType, titleID: id, status: "error", error: error.localizedDescription
                        )
                    }
                }
            } catch {
                successful = false
                Logger.shared.log("Local \(databaseType) maintenance queue failed: \(error.localizedDescription)", type: "Catalog")
            }
        }
        return successful
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private static func objectValue(_ value: Any?) -> [String: Any] {
        if let object = value as? [String: Any] { return object }
        if let string = value as? String, let data = string.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return object }
        return [:]
    }

    private static func verifiedLanguages(_ row: [String: Any]) -> [String] {
        let metadata = objectValue(row["metadata"])
        let sourceIDs = objectValue(row["source_ids"] ?? row["sourceIds"])
        let raw = row["audioLanguages"] ?? row["audio_languages"] ?? row["dubLanguages"]
            ?? row["dub_languages"] ?? metadata["audioLanguages"] ?? metadata["dubLanguages"]
            ?? sourceIDs["myDubListLanguages"]
        return Array(Set(stringValues(raw).map { $0.lowercased() }
            .filter { $0 == "en" || $0 == "es" })).sorted()
    }

    private static func hasDubProof(_ row: [String: Any], mediaType: String) -> Bool {
        let metadata = objectValue(row["metadata"])
        let sourceIDs = objectValue(row["source_ids"] ?? row["sourceIds"])
        let verified = (row["audioEvidenceVerified"] as? Bool) == true
            || (row["audio_evidence_verified"] as? Bool) == true
            || (metadata["audioEvidenceVerified"] as? Bool) == true
            || (metadata["audioEpisodeCoverageVerified"] as? Bool) == true
            || (sourceIDs["myDubListVerified"] as? Bool) == true
        let myDubListVerified = (metadata["myDubListVerified"] as? Bool) == true
            || (sourceIDs["myDubListVerified"] as? Bool) == true
            || (metadata["audioEvidenceSource"] as? String)?
                .localizedCaseInsensitiveContains("MyDubList") == true
        if mediaType == "anime" && !myDubListVerified { return false }
        return verified && !verifiedLanguages(row).isEmpty
    }

    private static func stringValues(_ value: Any?) -> [String] {
        if let values = value as? [String] { return values }
        if let values = value as? [Any] {
            return values.compactMap { item in
                if let string = item as? String { return string }
                if let number = item as? NSNumber { return number.stringValue }
                if let object = item as? [String: Any] {
                    return (object["code"] as? String) ?? (object["iso_639_1"] as? String)
                        ?? (object["language"] as? String) ?? (object["name"] as? String)
                }
                return nil
            }
        }
        if let string = value as? String, let data = string.data(using: .utf8),
           let values = try? JSONSerialization.jsonObject(with: data) as? [Any] {
            return stringValues(values)
        }
        return []
    }

    private static func tmdbID(from row: [String: Any]) -> Int? {
        let metadata = objectValue(row["metadata"])
        let sourceIDs = objectValue(row["source_ids"] ?? row["sourceIds"])
        let tmdb = objectValue(metadata["tmdb"])
        return intValue(sourceIDs["tmdb"] ?? sourceIDs["tmdbId"] ?? row["tmdb_id"]
                        ?? row["tmdbId"] ?? metadata["tmdbId"] ?? tmdb["id"])
    }
}

