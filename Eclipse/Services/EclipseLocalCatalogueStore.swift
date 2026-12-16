import Foundation
import SQLite3

#if os(iOS)
import Combine
import MultipeerConnectivity
import UIKit
#endif

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

#if os(iOS)
import BackgroundTasks
#endif

/// Authoritative on-device catalogue database. Titles, seasons and episodes
/// are imported from TMDB and stored locally; no Railway database is required.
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

            INSERT OR IGNORE INTO catalogue_sync_state(key,value,updated_at)
                VALUES('device_transfer_revision','0',strftime('%Y-%m-%dT%H:%M:%fZ','now'));

            CREATE TRIGGER IF NOT EXISTS catalogue_titles_transfer_insert AFTER INSERT ON catalogue_titles BEGIN
                INSERT INTO catalogue_sync_state(key,value,updated_at)
                VALUES('device_transfer_revision','1',strftime('%Y-%m-%dT%H:%M:%fZ','now'))
                ON CONFLICT(key) DO UPDATE SET value=CAST(catalogue_sync_state.value AS INTEGER)+1,
                    updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');
            END;
            CREATE TRIGGER IF NOT EXISTS catalogue_titles_transfer_update AFTER UPDATE ON catalogue_titles BEGIN
                INSERT INTO catalogue_sync_state(key,value,updated_at)
                VALUES('device_transfer_revision','1',strftime('%Y-%m-%dT%H:%M:%fZ','now'))
                ON CONFLICT(key) DO UPDATE SET value=CAST(catalogue_sync_state.value AS INTEGER)+1,
                    updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');
            END;
            CREATE TRIGGER IF NOT EXISTS catalogue_titles_transfer_delete AFTER DELETE ON catalogue_titles BEGIN
                INSERT INTO catalogue_sync_state(key,value,updated_at)
                VALUES('device_transfer_revision','1',strftime('%Y-%m-%dT%H:%M:%fZ','now'))
                ON CONFLICT(key) DO UPDATE SET value=CAST(catalogue_sync_state.value AS INTEGER)+1,
                    updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');
            END;

            CREATE TRIGGER IF NOT EXISTS catalogue_seasons_transfer_insert AFTER INSERT ON catalogue_seasons BEGIN
                INSERT INTO catalogue_sync_state(key,value,updated_at)
                VALUES('device_transfer_revision','1',strftime('%Y-%m-%dT%H:%M:%fZ','now'))
                ON CONFLICT(key) DO UPDATE SET value=CAST(catalogue_sync_state.value AS INTEGER)+1,
                    updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');
            END;
            CREATE TRIGGER IF NOT EXISTS catalogue_seasons_transfer_update AFTER UPDATE ON catalogue_seasons BEGIN
                INSERT INTO catalogue_sync_state(key,value,updated_at)
                VALUES('device_transfer_revision','1',strftime('%Y-%m-%dT%H:%M:%fZ','now'))
                ON CONFLICT(key) DO UPDATE SET value=CAST(catalogue_sync_state.value AS INTEGER)+1,
                    updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');
            END;
            CREATE TRIGGER IF NOT EXISTS catalogue_seasons_transfer_delete AFTER DELETE ON catalogue_seasons BEGIN
                INSERT INTO catalogue_sync_state(key,value,updated_at)
                VALUES('device_transfer_revision','1',strftime('%Y-%m-%dT%H:%M:%fZ','now'))
                ON CONFLICT(key) DO UPDATE SET value=CAST(catalogue_sync_state.value AS INTEGER)+1,
                    updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');
            END;

            CREATE TRIGGER IF NOT EXISTS catalogue_episodes_transfer_insert AFTER INSERT ON catalogue_episodes BEGIN
                INSERT INTO catalogue_sync_state(key,value,updated_at)
                VALUES('device_transfer_revision','1',strftime('%Y-%m-%dT%H:%M:%fZ','now'))
                ON CONFLICT(key) DO UPDATE SET value=CAST(catalogue_sync_state.value AS INTEGER)+1,
                    updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');
            END;
            CREATE TRIGGER IF NOT EXISTS catalogue_episodes_transfer_update AFTER UPDATE ON catalogue_episodes BEGIN
                INSERT INTO catalogue_sync_state(key,value,updated_at)
                VALUES('device_transfer_revision','1',strftime('%Y-%m-%dT%H:%M:%fZ','now'))
                ON CONFLICT(key) DO UPDATE SET value=CAST(catalogue_sync_state.value AS INTEGER)+1,
                    updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');
            END;
            CREATE TRIGGER IF NOT EXISTS catalogue_episodes_transfer_delete AFTER DELETE ON catalogue_episodes BEGIN
                INSERT INTO catalogue_sync_state(key,value,updated_at)
                VALUES('device_transfer_revision','1',strftime('%Y-%m-%dT%H:%M:%fZ','now'))
                ON CONFLICT(key) DO UPDATE SET value=CAST(catalogue_sync_state.value AS INTEGER)+1,
                    updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');
            END;

            CREATE TRIGGER IF NOT EXISTS catalogue_maintenance_transfer_insert AFTER INSERT ON catalogue_maintenance_state BEGIN
                INSERT INTO catalogue_sync_state(key,value,updated_at)
                VALUES('device_transfer_revision','1',strftime('%Y-%m-%dT%H:%M:%fZ','now'))
                ON CONFLICT(key) DO UPDATE SET value=CAST(catalogue_sync_state.value AS INTEGER)+1,
                    updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');
            END;
            CREATE TRIGGER IF NOT EXISTS catalogue_maintenance_transfer_update AFTER UPDATE ON catalogue_maintenance_state BEGIN
                INSERT INTO catalogue_sync_state(key,value,updated_at)
                VALUES('device_transfer_revision','1',strftime('%Y-%m-%dT%H:%M:%fZ','now'))
                ON CONFLICT(key) DO UPDATE SET value=CAST(catalogue_sync_state.value AS INTEGER)+1,
                    updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');
            END;
            CREATE TRIGGER IF NOT EXISTS catalogue_maintenance_transfer_delete AFTER DELETE ON catalogue_maintenance_state BEGIN
                INSERT INTO catalogue_sync_state(key,value,updated_at)
                VALUES('device_transfer_revision','1',strftime('%Y-%m-%dT%H:%M:%fZ','now'))
                ON CONFLICT(key) DO UPDATE SET value=CAST(catalogue_sync_state.value AS INTEGER)+1,
                    updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');
            END;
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

    func deleteTitle(mediaType: String, databaseID: Int) throws {
        guard databaseID > 0 else { return }
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        try execute("BEGIN IMMEDIATE TRANSACTION")
        var shouldCommit = false
        defer { try? execute(shouldCommit ? "COMMIT" : "ROLLBACK") }

        let deletions: [(String, String)] = [
            ("catalogue_episodes", "title_id"),
            ("catalogue_seasons", "title_id"),
            ("catalogue_maintenance_state", "title_id"),
            ("catalogue_titles", "database_id")
        ]
        for (table, idColumn) in deletions {
            let sql = "DELETE FROM \(table) WHERE media_type=? AND \(idColumn)=?"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw Self.databaseError(handle, operation: "prepare_title_delete_\(table)")
            }
            defer { sqlite3_finalize(statement) }
            Self.bindText(statement, 1, mediaType)
            sqlite3_bind_int64(statement, 2, sqlite3_int64(databaseID))
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw Self.databaseError(handle, operation: "delete_title_\(table)")
            }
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

    func loadTitleDetail(mediaType: String, externalID: Int, source: String) throws -> [String: Any]? {
        let rows = try loadAllTitles(mediaType: mediaType)
        let normalizedSource = source.lowercased()
        for row in rows {
            let sourceIDs = (row["source_ids"] as? [String: Any])
                ?? (row["sourceIds"] as? [String: Any]) ?? [:]
            let metadata = row["metadata"] as? [String: Any] ?? [:]
            let metadataIDs = metadata["ids"] as? [String: Any] ?? [:]
            let value = sourceIDs[normalizedSource] ?? metadataIDs[normalizedSource]
                ?? (normalizedSource == "tmdb" ? (row["tmdb_id"] ?? row["tmdbId"]) : nil)
            let matched: Int? = {
                if let number = value as? NSNumber { return number.intValue }
                if let string = value as? String { return Int(string) }
                return nil
            }()
            guard matched == externalID,
                  let databaseID = Self.intValue(row["database_id"] ?? row["databaseId"] ?? row["id"]) else { continue }
            return try loadTitleDetail(mediaType: mediaType, databaseID: databaseID)
        }
        return nil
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
                m.status LIKE 'incomplete_%' OR m.status='error' OR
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
            guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.databaseError(handle, operation: "insert_missing_episode") }
        }
        shouldCommit = true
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

    /// Creates a consistent, standalone SQLite snapshot for a paired-device transfer.
    /// sqlite3_backup includes committed WAL content; copying catalogue.sqlite directly does not.
    func exportDeviceTransferSnapshot(to destinationURL: URL) throws {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "transfer_export_not_open") }
        try execute("PRAGMA wal_checkpoint(FULL)")
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: destinationURL)
        var destination: OpaquePointer?
        guard sqlite3_open_v2(
            destinationURL.path,
            &destination,
            SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK, let destination else {
            throw Self.databaseError(destination, operation: "transfer_export_open")
        }
        defer { sqlite3_close(destination) }
        guard let backup = sqlite3_backup_init(destination, "main", handle, "main") else {
            throw Self.databaseError(destination, operation: "transfer_export_prepare")
        }
        let stepResult = sqlite3_backup_step(backup, -1)
        let finishResult = sqlite3_backup_finish(backup)
        guard stepResult == SQLITE_DONE, finishResult == SQLITE_OK else {
            throw Self.databaseError(destination, operation: "transfer_export_copy")
        }
        guard FileManager.default.fileExists(atPath: destinationURL.path),
              ((try FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size] as? NSNumber)?.intValue ?? 0) > 0 else {
            throw NSError(
                domain: "EclipseLocalCatalogueDatabase",
                code: 30,
                userInfo: [NSLocalizedDescriptionKey: "The catalogue snapshot was empty."]
            )
        }
    }

    /// Merges a validated peer database without deleting local records.
    /// Rows are updated only when the incoming row has a newer timestamp.
    func mergeDeviceTransferSnapshot(from sourceURL: URL) throws -> (titles: Int, seasons: Int, episodes: Int) {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "transfer_merge_not_open") }
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw NSError(
                domain: "EclipseLocalCatalogueDatabase",
                code: 31,
                userInfo: [NSLocalizedDescriptionKey: "The received catalogue snapshot is missing."]
            )
        }

        let escapedPath = sourceURL.path.replacingOccurrences(of: "'", with: "''")
        try execute("ATTACH DATABASE '\(escapedPath)' AS eclipse_peer")
        var attached = true
        defer {
            if attached { try? execute("DETACH DATABASE eclipse_peer") }
        }

        func scalarInt(_ sql: String) throws -> Int {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
                  let statement else {
                throw Self.databaseError(handle, operation: "transfer_validate_prepare")
            }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else {
                throw Self.databaseError(handle, operation: "transfer_validate")
            }
            return Int(sqlite3_column_int64(statement, 0))
        }

        let expectedTables = try scalarInt("""
            SELECT COUNT(*) FROM eclipse_peer.sqlite_master
            WHERE type='table' AND name IN (
                'catalogue_titles','catalogue_seasons','catalogue_episodes',
                'catalogue_maintenance_state','catalogue_sync_state'
            )
            """)
        guard expectedTables == 5,
              let check = try? scalarText("PRAGMA eclipse_peer.quick_check"),
              check == "ok" else {
            throw NSError(
                domain: "EclipseLocalCatalogueDatabase",
                code: 32,
                userInfo: [NSLocalizedDescriptionKey: "The received catalogue failed its integrity or schema check."]
            )
        }

        try execute("BEGIN IMMEDIATE TRANSACTION")
        do {
            try execute("""
                INSERT INTO catalogue_titles(
                    media_type,database_id,tmdb_id,title,release_year,rating,payload,updated_at
                )
                SELECT media_type,database_id,tmdb_id,title,release_year,rating,payload,updated_at
                FROM eclipse_peer.catalogue_titles
                WHERE 1
                ON CONFLICT(media_type,database_id) DO UPDATE SET
                    tmdb_id=COALESCE(excluded.tmdb_id,catalogue_titles.tmdb_id),
                    title=CASE WHEN excluded.title='' THEN catalogue_titles.title ELSE excluded.title END,
                    release_year=COALESCE(excluded.release_year,catalogue_titles.release_year),
                    rating=COALESCE(excluded.rating,catalogue_titles.rating),
                    payload=excluded.payload,
                    updated_at=excluded.updated_at
                WHERE excluded.updated_at > catalogue_titles.updated_at;

                INSERT INTO catalogue_seasons(
                    media_type,title_id,season_number,payload,updated_at
                )
                SELECT media_type,title_id,season_number,payload,updated_at
                FROM eclipse_peer.catalogue_seasons
                WHERE 1
                ON CONFLICT(media_type,title_id,season_number) DO UPDATE SET
                    payload=excluded.payload, updated_at=excluded.updated_at
                WHERE excluded.updated_at > catalogue_seasons.updated_at;

                INSERT INTO catalogue_episodes(
                    media_type,title_id,season_number,episode_number,payload,updated_at
                )
                SELECT media_type,title_id,season_number,episode_number,payload,updated_at
                FROM eclipse_peer.catalogue_episodes
                WHERE 1
                ON CONFLICT(media_type,title_id,season_number,episode_number) DO UPDATE SET
                    payload=excluded.payload, updated_at=excluded.updated_at
                WHERE excluded.updated_at > catalogue_episodes.updated_at;

                INSERT INTO catalogue_maintenance_state(
                    media_type,title_id,last_checked_at,status,error
                )
                SELECT media_type,title_id,last_checked_at,status,error
                FROM eclipse_peer.catalogue_maintenance_state
                WHERE 1
                ON CONFLICT(media_type,title_id) DO UPDATE SET
                    last_checked_at=excluded.last_checked_at,
                    status=excluded.status,
                    error=excluded.error
                WHERE excluded.last_checked_at > catalogue_maintenance_state.last_checked_at;

                INSERT INTO catalogue_sync_state(key,value,updated_at)
                SELECT key,value,updated_at FROM eclipse_peer.catalogue_sync_state
                WHERE key <> 'device_transfer_revision'
                ON CONFLICT(key) DO UPDATE SET
                    value=excluded.value, updated_at=excluded.updated_at
                WHERE excluded.updated_at > catalogue_sync_state.updated_at;
                """)
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }

        let result = (
            try scalarInt("SELECT COUNT(*) FROM catalogue_titles"),
            try scalarInt("SELECT COUNT(*) FROM catalogue_seasons"),
            try scalarInt("SELECT COUNT(*) FROM catalogue_episodes")
        )
        try execute("DETACH DATABASE eclipse_peer")
        attached = false
        return result
    }

    func deviceTransferFingerprint() throws -> String {
        try openIfNeeded()
        guard let handle else { throw Self.databaseError(nil, operation: "transfer_fingerprint_not_open") }
        func scalarInt(_ sql: String) throws -> Int {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
                  let statement else {
                throw Self.databaseError(handle, operation: "transfer_fingerprint_prepare")
            }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else {
                throw Self.databaseError(handle, operation: "transfer_fingerprint_read")
            }
            return Int(sqlite3_column_int64(statement, 0))
        }
        let titleCount = try scalarInt("SELECT COUNT(*) FROM catalogue_titles")
        let seasonCount = try scalarInt("SELECT COUNT(*) FROM catalogue_seasons")
        let episodeCount = try scalarInt("SELECT COUNT(*) FROM catalogue_episodes")
        let latestTitle = try scalarText("SELECT COALESCE(MAX(updated_at),'') FROM catalogue_titles") ?? ""
        let latestSeason = try scalarText("SELECT COALESCE(MAX(updated_at),'') FROM catalogue_seasons") ?? ""
        let latestEpisode = try scalarText("SELECT COALESCE(MAX(updated_at),'') FROM catalogue_episodes") ?? ""
        let latestMaintenance = try scalarText("SELECT COALESCE(MAX(last_checked_at),'') FROM catalogue_maintenance_state") ?? ""
        let latestState = try scalarText("SELECT COALESCE(MAX(updated_at),'') FROM catalogue_sync_state") ?? ""
        let transferRevision = try scalarText("SELECT COALESCE(value,'0') FROM catalogue_sync_state WHERE key='device_transfer_revision'") ?? "0"
        return [
            String(titleCount), String(seasonCount), String(episodeCount), transferRevision,
            latestTitle, latestSeason, latestEpisode, latestMaintenance, latestState
        ].joined(separator: "|")
    }

    private func scalarText(_ sql: String) throws -> String? {
        guard let handle else { throw Self.databaseError(nil, operation: "not_open") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw Self.databaseError(handle, operation: "prepare_scalar_text")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: value)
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

    private let countries = ["US", "CA", "AU", "GB", "MX", "ES", "AR", "CU"]
    private let titlesPerBatch = 4
    private var running = false
    private var myDubEnglish: Set<Int>?
    private var myDubSpanish: Set<Int>?

    private init() {}

    func run() async -> Bool {
        guard !running else { return false }
        running = true
        defer { running = false }

        var failedLanes: [String] = []
        do {
            try Task.checkCancellation()
            do {
                try await purgeIneligibleLocalRows()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failedLanes.append("eligibility cleanup")
                Logger.shared.log("Local catalogue eligibility cleanup failed: \(error.localizedDescription)", type: "Catalog")
            }

            // Keep each importer independent. A TMDB or Cuevana outage must
            // not prevent the anime discovery lane from running, and an anime
            // provider outage must not stop TV discovery from progressing.
            try Task.checkCancellation()
            do {
                try await importTVBatch()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failedLanes.append("TV discovery")
                Logger.shared.log("Local TV catalogue import failed: \(error.localizedDescription)", type: "Catalog")
            }

            try Task.checkCancellation()
            do {
                try await importGlobalCuevanaBatch()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failedLanes.append("global TV discovery")
                Logger.shared.log("Global Cuevana TV import failed: \(error.localizedDescription)", type: "Catalog")
            }

            try Task.checkCancellation()
            do {
                try await importAnimeBatch()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failedLanes.append("anime discovery")
                Logger.shared.log("Local anime catalogue import failed: \(error.localizedDescription)", type: "Catalog")
            }

            let maintenanceSucceeded = await EclipseInAppCatalogueMaintenance.shared.runBatch()
            if !maintenanceSucceeded { failedLanes.append("database maintenance") }
            let counts = try await EclipseLocalCatalogueDatabase.shared.counts()
            let cycleStatus = failedLanes.isEmpty
                ? "complete"
                : "partial; failed lanes: \(failedLanes.joined(separator: ", "))"
            Logger.shared.log(
                "On-device catalogue cycle \(cycleStatus): \(counts.titles) titles, \(counts.seasons) seasons, \(counts.episodes) episodes.",
                type: "Catalog"
            )
            return failedLanes.isEmpty
        } catch is CancellationError {
            Logger.shared.log("On-device catalogue import paused; saved page cursors will resume it later.", type: "Catalog")
            return false
        } catch {
            Logger.shared.log("On-device catalogue import failed: \(error.localizedDescription)", type: "Catalog")
            return false
        }
    }

    private func purgeIneligibleLocalRows() async throws {
        for (mediaType, localType) in [("anime", "anime"), ("tv", "series")] {
            let rows = try await EclipseLocalCatalogueDatabase.shared.loadAllTitles(mediaType: localType)
            for row in rows {
                try Task.checkCancellation()
                let metadata = (row["metadata"] as? [String: Any]) ?? [:]
                let sourceIDs = (row["source_ids"] as? [String: Any]) ?? (row["sourceIds"] as? [String: Any]) ?? [:]
                let identity = (metadata["animeIdentitySeed"] as? [String: Any]) ?? [:]
                let title = String(describing: row["title"] ?? row["name"] ?? "")
                let date = String(describing: row["firstAirDate"] ?? row["releaseDate"] ?? row["first_air_date"] ?? "")
                let year = Int(date.prefix(4)) ?? (row["release_year"] as? NSNumber)?.intValue
                let rating = (row["vote_average"] as? NSNumber)?.doubleValue
                    ?? (row["rating"] as? NSNumber)?.doubleValue
                let age = String(describing: row["age_rating"] ?? row["ageRating"] ?? metadata["ageRating"] ?? "")
                let region = (row["age_rating_region"] as? String)
                    ?? (metadata["ageRatingRegion"] as? String)
                    ?? ((row["origin_country"] as? [String]) ?? []).first
                let ageTier = MaturityRating.classify(certification: age, region: region)
                let runtime = (row["shortest_episode_runtime"] as? NSNumber)?.doubleValue
                    ?? (row["runtime_minutes"] as? NSNumber)?.doubleValue
                    ?? (metadata["shortestEpisodeRuntime"] as? NSNumber)?.doubleValue
                let companies = (row["production_companies"] as? [String] ?? [])
                    + (row["production_networks"] as? [String] ?? [])
                    + (metadata["productionCompanies"] as? [String] ?? [])
                    + (metadata["productionNetworks"] as? [String] ?? [])
                let productionChecked = (row["production_metadata_checked"] as? Bool)
                    ?? (metadata["productionMetadataChecked"] as? Bool) ?? false
                let productionSource = String(describing:
                    row["production_metadata_source"] ?? metadata["productionMetadataSource"] ?? ""
                ).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let sourceAnimeGenres = (metadata["animeGenresBySource"] as? [String: [String]] ?? [:])
                    .values.flatMap { $0 }
                let genres = (row["genres"] as? [String] ?? [])
                    + (row["animeTags"] as? [String] ?? [])
                    + (metadata["animeTags"] as? [String] ?? [])
                    + sourceAnimeGenres
                let audio = (row["audioLanguages"] as? [String] ?? [])
                    + (metadata["audioLanguages"] as? [String] ?? [])
                let audioVerified = (row["audioEvidenceVerified"] as? Bool == true)
                    || (metadata["audioEvidenceVerified"] as? Bool == true)
                let evidenceSource = String(describing: metadata["audioEvidenceSource"] ?? row["audioEvidenceSource"] ?? "")
                let myDubListVerified = (metadata["myDubListVerified"] as? Bool == true)
                    || (sourceIDs["myDubListVerified"] as? Bool == true)
                let originCountries = Set((row["origin_country"] as? [String] ?? []).map { $0.uppercased() })
                let directImportCountries: Set<String> = ["US", "CA", "AU", "GB", "MX", "ES", "AR", "CU"]
                let validAudioSource = mediaType == "anime"
                    ? myDubListVerified && evidenceSource.localizedCaseInsensitiveContains("MyDubList")
                    : (!originCountries.isDisjoint(with: directImportCountries)
                        ? evidenceSource.localizedCaseInsensitiveContains("TMDB origin-country")
                        : evidenceSource.localizedCaseInsensitiveContains("Cuevana3"))
                let editorial = ["documentary", "talk", "musical", "music", "news", "podcast"]
                let genreWords = Set(genres.joined(separator: " ").lowercased()
                    .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
                let hasEditorialGenre = editorial.contains(where: { genreWords.contains($0) })
                    || String(describing: row["overview"] ?? metadata["overview"] ?? "")
                        .lowercased().contains("podcast")
                let forbiddenAnime = mediaType == "anime"
                    && Self.isForbiddenAnime(genres: genres, title: title)
                let hasCompleteMetadata = year != nil && rating != nil && !age.isEmpty
                    && ageTier != .unknown && runtime != nil
                    && productionChecked && productionSource == "tmdb" && !companies.isEmpty
                    && !genres.isEmpty && audioVerified && !audio.isEmpty
                    && !evidenceSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && validAudioSource
                // Missing metadata is a repair queue item, not proof that a title
                // violates policy. Keep it locally hidden until TMDB/providers can
                // complete the record; only delete once the evidence is complete.
                guard hasCompleteMetadata else { continue }

                let valid = year.map { $0 >= 1994 } == true
                    && (rating ?? 0) >= 6
                    && ageTier >= .teen
                    && (runtime ?? 0) >= 20
                    && !companies.joined(separator: " ").lowercased().contains("unofficial")
                    && !companies.joined(separator: " ").lowercased().contains("unoficial")
                    && !companies.joined(separator: " ").lowercased().contains("unknown")
                    && !companies.joined(separator: " ").lowercased().contains("fanmade")
                    && !companies.joined(separator: " ").lowercased().contains("fan-made")
                    && !companies.joined(separator: " ").lowercased().contains("fan made")
                    && !companies.joined(separator: " ").lowercased().contains("unverified")
                    && !TMDBContentFilter.isUnofficialCreatorContent(
                        title: title,
                        overview: String(describing: row["overview"] ?? metadata["overview"] ?? ""),
                        productionCompanies: companies
                    )
                    && !hasEditorialGenre && !forbiddenAnime
                    && audio.contains(where: { ["en", "es"].contains($0.lowercased()) })
                if !valid, let id = (row["database_id"] as? NSNumber)?.intValue
                    ?? (row["id"] as? NSNumber)?.intValue {
                    try await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: localType, databaseID: id)
                    Logger.shared.log("Removed ineligible local \(mediaType) TMDB:\(id) during policy cleanup.", type: "Catalog")
                }
            }
        }
    }

    private func importTVBatch() async throws {
        let defaults = UserDefaults.standard
        let countryIndex = ((defaults.integer(forKey: "eclipse.localCatalogue.tv.countryIndex") % countries.count) + countries.count) % countries.count
        let country = countries[countryIndex]
        let pageKey = "eclipse.localCatalogue.tv.\(country).page"
        let offsetKey = "eclipse.localCatalogue.tv.\(country).offset"
        let page = max(1, defaults.integer(forKey: pageKey))
        let offset = max(0, defaults.integer(forKey: offsetKey))

        let response = try await TMDBService.shared.discoverMedia(
            mediaType: "tv",
            originCountries: [country],
            sortBy: "popularity.desc",
            minimumVoteCount: 1,
            page: page
        )
        let candidates = response.results
        if candidates.isEmpty || offset >= candidates.count {
            if response.hasMore {
                defaults.set(page + 1, forKey: pageKey)
            } else {
                defaults.set(1, forKey: pageKey)
            }
            defaults.set(0, forKey: offsetKey)
            defaults.set((countryIndex + 1) % countries.count, forKey: "eclipse.localCatalogue.tv.countryIndex")
            return
        }

        let batch = Array(candidates.dropFirst(offset).prefix(titlesPerBatch))
        for candidate in batch {
            try Task.checkCancellation()
            await importTMDBShow(
                tmdbID: candidate.id,
                mediaType: "series",
                animeIdentity: nil,
                animeGenres: [],
                animeTags: []
            )
        }

        let nextOffset = offset + batch.count
        if nextOffset >= candidates.count {
            if response.hasMore {
                defaults.set(page + 1, forKey: pageKey)
            } else {
                defaults.set(1, forKey: pageKey)
            }
            defaults.set(0, forKey: offsetKey)
        } else {
            defaults.set(nextOffset, forKey: offsetKey)
        }
        defaults.set((countryIndex + 1) % countries.count, forKey: "eclipse.localCatalogue.tv.countryIndex")
    }
    private func importGlobalCuevanaBatch() async throws {
        let defaults = UserDefaults.standard
        let page = max(1, defaults.integer(forKey: "eclipse.localCatalogue.tv.globalPage"))
        let offset = max(0, defaults.integer(forKey: "eclipse.localCatalogue.tv.globalOffset"))
        let response = try await TMDBService.shared.discoverMedia(
            mediaType: "tv",
            sortBy: "popularity.desc",
            minimumVoteCount: 1,
            page: page
        )
        let candidates = response.results
        guard !candidates.isEmpty else {
            defaults.set(response.hasMore ? page + 1 : 1, forKey: "eclipse.localCatalogue.tv.globalPage")
            defaults.set(0, forKey: "eclipse.localCatalogue.tv.globalOffset")
            return
        }
        let batch = Array(candidates.dropFirst(offset).prefix(titlesPerBatch))
        for candidate in batch {
            try Task.checkCancellation()
            await importTMDBShow(
                tmdbID: candidate.id,
                mediaType: "series",
                animeIdentity: nil,
                animeGenres: [],
                animeTags: []
            )
        }
        let nextOffset = offset + batch.count
        if nextOffset >= candidates.count {
            defaults.set(response.hasMore ? page + 1 : 1, forKey: "eclipse.localCatalogue.tv.globalPage")
            defaults.set(0, forKey: "eclipse.localCatalogue.tv.globalOffset")
        } else {
            defaults.set(nextOffset, forKey: "eclipse.localCatalogue.tv.globalOffset")
        }
    }

    private func verifyCuevana(tmdbID: Int, title: String, year: Int) async -> Bool? {
        guard var components = URLComponents(
            url: EclipseServerCatalogService.providerBaseURL.appendingPathComponent("/api/v1/catalog/cuevana3"),
            resolvingAgainstBaseURL: false
        ) else { return nil }
        components.queryItems = [
            URLQueryItem(name: "seriesSearch", value: "1"),
            URLQueryItem(name: "tmdbId", value: String(tmdbID)),
            URLQueryItem(name: "query", value: title),
            URLQueryItem(name: "year", value: String(year))
        ]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 18
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  root["provider"] as? String == "Cuevana3",
                  let found = root["found"] as? Bool else { return nil }
            // A positive response must identify an actual Cuevana series page.
            // Never treat a generic/partial provider response as proof that the
            // title exists in Cuevana; false remains a definitive rejection.
            guard found else { return false }
            let providerTitle = (root["title"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !providerTitle.isEmpty,
                  let providerURLString = root["providerURL"] as? String,
                  let providerURL = URL(string: providerURLString),
                  providerURL.scheme?.lowercased() == "https",
                  let host = providerURL.host?.lowercased(),
                  host == "cuevana3.eu" || host == "www.cuevana3.eu"
                    || host == "wv3.cuevana3.eu" || host == "cuevana3n.pro"
                    || host == "www.cuevana3n.pro",
                  providerURL.path.range(of: #"/(?:ver-)?serie/[^/]+"#, options: .regularExpression) != nil
            else { return nil }
            return true
        } catch {
            Logger.shared.log("Cuevana verification failed for TMDB:\(tmdbID): \(error.localizedDescription)", type: "Catalog")
            return nil
        }
    }

    private func importAnimeBatch() async throws {
        let defaults = UserDefaults.standard
        let page = max(1, defaults.integer(forKey: "eclipse.localCatalogue.anime.page"))
        let offset = max(0, defaults.integer(forKey: "eclipse.localCatalogue.anime.offset"))
        guard let result = await AnimeMetadataService.shared.fetchAnimeCatalogPageWithMAL(
            .popular,
            page: page,
            limit: 50,
            tmdbService: TMDBService.shared
        ) else {
            throw NSError(domain: "EclipseInAppCatalogueImporter", code: 20,
                          userInfo: [NSLocalizedDescriptionKey: "AniList/MAL anime discovery is temporarily unavailable."])
        }

        let candidates = result.results
        guard !candidates.isEmpty else {
            defaults.set(result.hasMore ? page + 1 : 1, forKey: "eclipse.localCatalogue.anime.page")
            defaults.set(0, forKey: "eclipse.localCatalogue.anime.offset")
            return
        }
        let english = try await myDubbedIDs(language: "english")
        let spanish = try await myDubbedIDs(language: "spanish")
        let batch = Array(candidates.dropFirst(offset).prefix(titlesPerBatch))
        for candidate in batch {
            try Task.checkCancellation()
            guard candidate.mediaType == "tv",
                  let identity = candidate.animeIdentitySeed,
                  let malID = identity.malId,
                  english.contains(malID) || spanish.contains(malID) else {
                if let identity = candidate.animeIdentitySeed {
                    try? await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: "anime", databaseID: candidate.id)
                }
                continue
            }
            let providerGenres = candidate.genreNames ?? []
            let tags = candidate.animeTags ?? identity.animeTags ?? []
            let kitsuGenreNames: [String]
            if let kitsuID = identity.kitsuId {
                kitsuGenreNames = await kitsuGenres(kitsuID: kitsuID)
            } else {
                kitsuGenreNames = []
            }
            let genres = providerGenres + tags + kitsuGenreNames
            if Self.isForbiddenAnime(genres: genres, title: candidate.name ?? candidate.title ?? "") {
                try? await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: "anime", databaseID: candidate.id)
                continue
            }
            await importTMDBShow(
                tmdbID: candidate.id,
                mediaType: "anime",
                animeIdentity: identity,
                animeGenres: Array(Set(genres)).sorted(),
                animeTags: tags,
                animeProviderGenres: providerGenres,
                kitsuGenreNames: kitsuGenreNames,
                animeProductionStudios: candidate.productionStudios ?? [],
                animeAgeRating: candidate.ageRating
            )
        }

        let nextOffset = offset + batch.count
        if nextOffset >= candidates.count {
            defaults.set(result.hasMore ? page + 1 : 1, forKey: "eclipse.localCatalogue.anime.page")
            defaults.set(0, forKey: "eclipse.localCatalogue.anime.offset")
        } else {
            defaults.set(nextOffset, forKey: "eclipse.localCatalogue.anime.offset")
        }
    }

    private func myDubbedIDs(language: String) async throws -> Set<Int> {
        if language == "english", let cached = myDubEnglish { return cached }
        if language == "spanish", let cached = myDubSpanish { return cached }
        guard let url = URL(string: "https://raw.githubusercontent.com/Joelis57/MyDubList/main/dubs/confidence/low/dubbed_\(language).json") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawIDs = root["dubbed"] as? [Any] else {
            throw NSError(domain: "EclipseInAppCatalogueImporter", code: 21,
                          userInfo: [NSLocalizedDescriptionKey: "MyDubList \(language) dataset could not be verified."])
        }
        let ids = Set(rawIDs.compactMap { value -> Int? in
            if let number = value as? NSNumber { return number.intValue }
            if let string = value as? String { return Int(string) }
            return nil
        }.filter { $0 > 0 })
        if language == "english" { myDubEnglish = ids } else { myDubSpanish = ids }
        return ids
    }

    private func kitsuGenres(kitsuID: Int) async -> [String] {
        guard kitsuID > 0, let url = URL(string: "https://kitsu.io/api/edge/anime/\(kitsuID)?include=categories") else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("application/vnd.api+json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let included = root["included"] as? [[String: Any]] else { return [] }
            return included.compactMap { item in
                let attributes = item["attributes"] as? [String: Any] ?? [:]
                return (attributes["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
        } catch {
            Logger.shared.log("Kitsu genre lookup failed for \(kitsuID): \(error.localizedDescription)", type: "Anime")
            return []
        }
    }

    private static func isForbiddenAnime(genres: [String], title: String) -> Bool {
        func normalized(_ value: String) -> String {
            " " + value.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
                .joined(separator: " ") + " "
        }
        func containsTerm(_ text: String, _ term: String) -> Bool {
            normalized(text).contains(" \(term) ")
        }
        let genreText = genres.joined(separator: " ")
        let titleText = title
        // Genre/tag evidence is authoritative for yuri and yaoi categories.
        // Do not reject an unrelated title merely because a character is
        // named Yuri; explicit adult/BL wording in title or synopsis still fails.
        let forbiddenGenres = [
            "hentai", "yaoi", "yaori", "yuri", "shounen ai", "shoujo ai",
            "boys love", "boy love", "girls love", "girl love"
        ]
        let forbiddenTitleTerms = [
            "hentai", "yaoi", "yaori", "shounen ai", "shoujo ai",
            "boys love", "boy love", "girls love", "girl love"
        ]
        return forbiddenGenres.contains { containsTerm(genreText, $0) }
            || forbiddenTitleTerms.contains { containsTerm(titleText, $0) }
    }


    /// Re-fetches authoritative metadata for an existing local row. This is
    /// intentionally the same eligibility/import path as discovery so stale
    /// artwork, ratings, production data, genres and episode lists are repaired
    /// together instead of maintaining episodes while leaving title metadata stale.
    func refreshStoredTitle(_ row: [String: Any], mediaType: String) async {
        func intValue(_ value: Any?) -> Int? {
            if let number = value as? NSNumber { return number.intValue }
            if let string = value as? String { return Int(string) }
            return nil
        }
        func objectValue(_ value: Any?) -> [String: Any] {
            if let object = value as? [String: Any] { return object }
            if let string = value as? String, let data = string.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return object }
            return [:]
        }
        func strings(_ value: Any?) -> [String] {
            if let values = value as? [String] { return values }
            if let values = value as? [Any] { return values.compactMap { $0 as? String } }
            return []
        }

        let metadata = objectValue(row["metadata"])
        let sourceIDs = objectValue(row["source_ids"] ?? row["sourceIds"])
        let identityObject = objectValue(metadata["animeIdentitySeed"] ?? row["animeIdentitySeed"])
        let identity: AnimeMediaIdentitySeed? = {
            guard !identityObject.isEmpty,
                  let data = try? JSONSerialization.data(withJSONObject: identityObject),
                  let decoded = try? JSONDecoder().decode(AnimeMediaIdentitySeed.self, from: data) else { return nil }
            return decoded.sanitizedForPersistence
        }()
        guard let databaseID = intValue(row["database_id"] ?? row["id"] ?? row["tmdb_id"]),
              databaseID > 0 else { return }
        let tmdbID = intValue(sourceIDs["tmdb"] ?? sourceIDs["tmdbId"] ?? row["tmdb_id"] ?? row["tmdbId"]) ?? databaseID
        let isAnime = mediaType == "anime"
        let sourceGenres = objectValue(metadata["animeGenresBySource"])
        let providerGenres = strings(sourceGenres["AniListAndMAL"])
        let kitsuGenres = strings(sourceGenres["Kitsu"])
        let tags = strings(row["animeTags"] ?? metadata["animeTags"] ?? identity?.animeTags)
        let genres = Array(Set(strings(row["genres"]) + providerGenres + kitsuGenres + tags)).sorted()
        let studios = strings(row["production_studios"] ?? metadata["productionStudios"])
        let ageRating = metadata["ageRating"] as? String ?? row["age_rating"] as? String

        if isAnime && identity == nil {
            try? await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: "anime", databaseID: databaseID)
            try? await EclipseLocalCatalogueDatabase.shared.markTitleMaintained(
                mediaType: mediaType, titleID: databaseID, status: "skipped_missing_anime_identity"
            )
            return
        }

        await importTMDBShow(
            tmdbID: tmdbID,
            mediaType: mediaType,
            animeIdentity: identity,
            animeGenres: genres,
            animeTags: tags,
            animeProviderGenres: providerGenres,
            kitsuGenreNames: kitsuGenres,
            animeProductionStudios: studios,
            animeAgeRating: ageRating
        )
    }

    private func importTMDBShow(
        tmdbID: Int,
        mediaType: String,
        animeIdentity: AnimeMediaIdentitySeed?,
        animeGenres: [String],
        animeTags: [String],
        animeProviderGenres: [String] = [],
        kitsuGenreNames: [String] = [],
        animeProductionStudios: [String] = [],
        animeAgeRating: String? = nil
    ) async {
        let localType = mediaType == "anime" ? "anime" : "series"
        let previousRows = try? await EclipseLocalCatalogueDatabase.shared.loadAllTitles(mediaType: localType)
        let previousRow = previousRows?.first(where: {
            let value = $0["database_id"] ?? $0["id"]
            if let number = value as? NSNumber { return number.intValue == tmdbID }
            if let string = value as? String { return Int(string) == tmdbID }
            return false
        })
        let previousArtwork = previousRow?["artwork"] as? [String: Any] ?? [:]
        let previousMetadata: [String: Any] = {
            if let value = previousRow?["metadata"] as? [String: Any] { return value }
            if let value = previousRow?["metadata"] as? String,
               let data = value.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return object }
            return [:]
        }()
        do {
            let detail = try await TMDBService.shared.getTVShowDetails(id: tmdbID)
            let year = Int(String(detail.firstAirDate?.prefix(4) ?? ""))
            let isAnime = mediaType == "anime"
            let detailCountries = Set((detail.originCountry ?? []).map { $0.uppercased() })
            let isAsianAnimation = detail.genres.contains(where: { $0.id == 16 })
                && (!detailCountries.isDisjoint(with: ["JP", "CN", "KR"])
                    || ["ja", "zh", "ko"].contains((detail.originalLanguage ?? "").lowercased()))
            if !isAnime && isAsianAnimation {
                try? await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: localType, databaseID: tmdbID)
                return
            }
            guard let year else {
                try? await EclipseLocalCatalogueDatabase.shared.markTitleMaintained(
                    mediaType: localType, titleID: tmdbID, status: "incomplete_missing_release_year"
                )
                return
            }
            guard year >= 1994, detail.adult == false else {
                try? await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: localType, databaseID: tmdbID)
                return
            }
            guard detail.voteAverage > 0 else {
                try? await EclipseLocalCatalogueDatabase.shared.markTitleMaintained(
                    mediaType: localType, titleID: tmdbID, status: "incomplete_missing_rating"
                )
                return
            }
            guard detail.voteAverage >= 6 else {
                try? await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: localType, databaseID: tmdbID)
                return
            }

            let ratings = detail.contentRatings?.results ?? []
            let allTMDBCertifications = ratings.compactMap { item -> (String, MaturityRating, String)? in
                let rating = MaturityRating.classify(certification: item.rating, region: item.iso31661)
                guard rating != .unknown else { return nil }
                return (item.rating, rating, item.iso31661)
            }
            let originCertifications = allTMDBCertifications.filter { detailCountries.contains($0.2.uppercased()) }
            let selectedTMDBCertifications = originCertifications.isEmpty ? allTMDBCertifications : originCertifications
            let tmdbCertification = selectedTMDBCertifications.max { $0.1 < $1.1 }
            let animeProviderCertification: (String, MaturityRating, String)? = {
                guard isAnime, let animeAgeRating else { return nil }
                let rating = MaturityRating.classify(certification: animeAgeRating, region: "US")
                return rating == .unknown ? nil : (animeAgeRating, rating, "US")
            }()
            let availableCertifications = [tmdbCertification, animeProviderCertification].compactMap { $0 }
            guard !availableCertifications.isEmpty else {
                try? await EclipseLocalCatalogueDatabase.shared.markTitleMaintained(
                    mediaType: localType, titleID: tmdbID, status: "incomplete_missing_age_rating"
                )
                return
            }
            guard availableCertifications.allSatisfy({ $0.1 >= .teen }),
                  let certified = availableCertifications.max(by: { $0.1 < $1.1 }) else {
                try? await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: localType, databaseID: tmdbID)
                return
            }

            let directImportCountries: Set<String> = ["US", "CA", "AU", "GB", "MX", "ES", "AR", "CU"]
            let titleCountries = Set((detail.originCountry ?? []).map { $0.uppercased() })
            let isDirectCountryTitle = !titleCountries.isDisjoint(with: directImportCountries)
            var verifiedAudioLanguages: [String] = []
            var audioEvidenceSource = ""
            if isAnime {
                guard let malID = animeIdentity?.malId else {
                    try? await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: localType, databaseID: tmdbID)
                    return
                }
                let english = try await myDubbedIDs(language: "english")
                let spanish = try await myDubbedIDs(language: "spanish")
                if english.contains(malID) { verifiedAudioLanguages.append("en") }
                if spanish.contains(malID) { verifiedAudioLanguages.append("es") }
                guard !verifiedAudioLanguages.isEmpty else {
                    try? await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: localType, databaseID: tmdbID)
                    return
                }
                audioEvidenceSource = "MyDubList verified English/Spanish dub"
            } else if isDirectCountryTitle {
                let spoken = Set(((detail.languages ?? []) + [detail.originalLanguage ?? ""])
                    .map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) })
                verifiedAudioLanguages = ["en", "es"].filter { spoken.contains($0) }
                guard !verifiedAudioLanguages.isEmpty else {
                    try? await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: localType, databaseID: tmdbID)
                    return
                }
                audioEvidenceSource = "TMDB origin-country audio"
            } else {
                guard let cuevanaVerified = await verifyCuevana(tmdbID: tmdbID, title: detail.name, year: year) else {
                    try? await EclipseLocalCatalogueDatabase.shared.markTitleMaintained(
                        mediaType: localType, titleID: tmdbID, status: "incomplete_dub_verification"
                    )
                    return
                }
                guard cuevanaVerified else {
                    try? await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: localType, databaseID: tmdbID)
                    return
                }
                verifiedAudioLanguages = ["es"]
                audioEvidenceSource = "Cuevana3 Spanish-dub catalogue"
            }

            let tmdbCompanies = (detail.productionCompanies ?? []).map(\.name).filter { !$0.isEmpty }
            let networks = (detail.networks ?? []).map(\.name).filter { !$0.isEmpty }
            // Only TMDB's verified production companies/networks count as
            // proof of official production. AniList/MAL studio labels remain
            // descriptive anime metadata and can never make a title eligible.
            let studios = isAnime ? animeProductionStudios.filter { !$0.isEmpty } : []
            let companies = Array(Set(tmdbCompanies)).sorted()
            let productionNames = (companies + networks).joined(separator: " ").lowercased()
            guard !companies.isEmpty || !networks.isEmpty else {
                try? await EclipseLocalCatalogueDatabase.shared.markTitleMaintained(
                    mediaType: localType, titleID: tmdbID, status: "incomplete_missing_production"
                )
                return
            }
            guard !["unofficial", "unoficial", "unknown", "fanmade", "fan-made", "fan made", "unverified"].contains(where: { productionNames.contains($0) }),
                  !TMDBContentFilter.isUnofficialCreatorContent(
                    title: detail.name,
                    overview: detail.overview,
                    productionCompanies: companies + networks
                  ) else {
                try? await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: localType, databaseID: tmdbID)
                return
            }

            let editorialGenres = Set(["documentary", "talk", "talk show", "musical", "music", "news", "podcast"])
            let tmdbGenres = detail.genres.map(\.name)
            let editorialWords = (tmdbGenres + [detail.name]).joined(separator: " ")
                .lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
            let overviewWords = (detail.overview ?? "").lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
            guard !editorialGenres.contains(where: { editorialWords.contains($0) }),
                  !overviewWords.contains("podcast") else {
                try? await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: localType, databaseID: tmdbID)
                return
            }
            if isAnime && Self.isForbiddenAnime(genres: animeGenres + animeTags, title: detail.name + " " + (detail.overview ?? "")) {
                try? await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: localType, databaseID: tmdbID)
                return
            }

            let show = try await TMDBService.shared.getTVShowWithSeasons(id: tmdbID, forEpisodeRecovery: true, forceRefresh: true)
            guard !show.seasons.isEmpty else { throw URLError(.cannotDecodeContentData) }
            var seasonRows: [[String: Any]] = []
            var episodeRows: [[String: Any]] = []
            var regularRuntimes: [Int] = []
            for season in show.seasons.sorted(by: { $0.seasonNumber < $1.seasonNumber }) {
                try Task.checkCancellation()
                let seasonDetail = try await TMDBService.shared.getSeasonDetails(
                    tvShowId: tmdbID,
                    seasonNumber: season.seasonNumber,
                    forEpisodeRecovery: true,
                    forceRefresh: true
                )
                if season.episodeCount > 0 && seasonDetail.episodes.count < season.episodeCount {
                    throw NSError(domain: "EclipseInAppCatalogueImporter", code: 22,
                                  userInfo: [NSLocalizedDescriptionKey: "TMDB season \(season.seasonNumber) is incomplete: expected \(season.episodeCount), received \(seasonDetail.episodes.count)."])
                }
                seasonRows.append([
                    "id": season.id,
                    "title_id": tmdbID,
                    "season_number": season.seasonNumber,
                    "name": season.name,
                    "episode_count": seasonDetail.episodes.count,
                    "air_date": season.airDate as Any? ?? NSNull(),
                    "poster_url": season.fullPosterURL as Any? ?? NSNull()
                ])
                for episode in seasonDetail.episodes {
                    let runtime = episode.runtime
                    let titleText = episode.name.lowercased()
                    let isAnimeSpecial = isAnime && (season.seasonNumber == 0
                        || ["ova", "special", "recap", "summary", "preview"].contains(where: { titleText.contains($0) }))
                    if !isAnimeSpecial {
                        guard let runtime, runtime > 0 else {
                            throw NSError(domain: "EclipseInAppCatalogueImporter", code: 23,
                                          userInfo: [NSLocalizedDescriptionKey: "TMDB episode runtime is missing for \(detail.name)."])
                        }
                        regularRuntimes.append(runtime)
                    }
                    episodeRows.append([
                        "id": episode.id,
                        "title_id": tmdbID,
                        "season_number": episode.seasonNumber,
                        "episode_number": episode.episodeNumber,
                        "title": episode.name,
                        "overview": episode.overview as Any? ?? NSNull(),
                        "air_date": episode.airDate as Any? ?? NSNull(),
                        "runtime_minutes": runtime as Any? ?? NSNull(),
                        "still_url": episode.fullStillURL as Any? ?? NSNull(),
                        "thumbnail_url": episode.fullStillURL as Any? ?? NSNull()
                    ])
                }
            }
            guard !episodeRows.isEmpty, let shortestRuntime = regularRuntimes.min(), shortestRuntime >= 20 else {
                try? await EclipseLocalCatalogueDatabase.shared.deleteTitle(mediaType: localType, databaseID: tmdbID)
                return
            }

            var artwork: [String: Any] = [:]
            var englishArtwork: [String: Any] = [:]
            if let poster = await TMDBService.shared.getEnglishFullHDTitlePoster(id: tmdbID, mediaType: "tv") {
                artwork["posterURL"] = poster.url
                artwork["posterLanguage"] = "en"
                artwork["titleLanguageSource"] = "TMDB"
                artwork["titleLanguageVerified"] = true
                artwork["posterWidth"] = poster.width
                artwork["posterHeight"] = poster.height
                artwork["posterTitleless"] = false
                englishArtwork["poster"] = ["url": poster.url, "width": poster.width, "height": poster.height, "source": "TMDB"]
            }
            if let images = try? await TMDBService.shared.getTVShowImages(id: tmdbID, preferredLanguage: "en") {
                if let logo = images.logos?.filter({ $0.iso6391?.lowercased() == "en" })
                    .max(by: { $0.width * $0.height < $1.width * $1.height }) {
                    let url = TMDBService.tmdbImageBaseURL + logo.filePath
                    artwork["titleLogoURL"] = url
                    artwork["titleLogoLanguage"] = "en"
                    artwork["titleLogoSource"] = "TMDB"
                }
            }
            if let hero = await TMDBService.shared.getTitlelessFullHDBackdrop(id: tmdbID, mediaType: "tv") {
                artwork["heroURL"] = hero.url
                artwork["heroArtworkSource"] = "TMDB"
                artwork["heroTitleless"] = true
                artwork["heroTitlelessVerified"] = true
                artwork["heroWidth"] = hero.width
                artwork["heroHeight"] = hero.height
                englishArtwork["backdrop"] = [
                    "url": hero.url,
                    "width": hero.width, "height": hero.height, "source": "TMDB"
                ]
            }

            // Keep previously verified artwork when an upstream image API
            // temporarily omits an asset; a refresh must not erase good artwork.
            for (key, value) in previousArtwork where artwork[key] == nil {
                artwork[key] = value
            }
            if let oldEnglishArtwork = previousMetadata["englishFullHdArtwork"] as? [String: Any] {
                for (key, value) in oldEnglishArtwork where englishArtwork[key] == nil {
                    englishArtwork[key] = value
                }
            }

            var metadata: [String: Any] = [
                "tmdbMediaType": "tv",
                "releaseDate": detail.firstAirDate as Any? ?? NSNull(),
                "ageRating": certified.0,
                "ageRatingRegion": certified.2,
                "runtimeMinutes": shortestRuntime,
                "shortestEpisodeRuntime": shortestRuntime,
                "productionCompanies": companies,
                "productionNetworks": networks,
                "productionStudios": studios,
                "productionMetadataSource": "TMDB",
                "productionMetadataChecked": true,
                "productionFilterExempt": false,
                "audioLanguages": verifiedAudioLanguages,
                "audioEvidenceVerified": true,
                "audioEvidenceSource": audioEvidenceSource,
                "tvImportSourcePolicy": isDirectCountryTitle ? "tmdb-native-country" : (isAnime ? "mydublist-title-dub" : "cuevana3-series-spanish"),
                "myDubListVerified": isAnime,
                "myDubListAttribution": isAnime ? ("MyDubList — https://mydublist.com/ (CC BY 4.0)" as Any) : NSNull(),
                "myDubListLicense": isAnime ? ("CC BY 4.0" as Any) : NSNull(),
                "englishFullHdArtwork": englishArtwork,
                "genresSource": isAnime
                    ? (((animeIdentity?.anilistId ?? 0) > 0 ? ["AniList"] : [])
                        + (animeIdentity?.malId != nil ? ["MAL"] : [])
                        + (!kitsuGenreNames.isEmpty ? ["Kitsu"] : []))
                    : ["TMDB"],
                "tmdbGenres": tmdbGenres,
                "animeGenresBySource": isAnime
                    ? ["AniListAndMAL": animeProviderGenres, "Kitsu": kitsuGenreNames]
                    : [:]
            ]
            for (key, value) in previousMetadata where metadata[key] == nil {
                metadata[key] = value
            }
            metadata["englishFullHdArtwork"] = englishArtwork
            var sourceIDs: [String: Any] = [
                "tmdb": tmdbID,
                "audioEvidenceVerified": true,
                "myDubListVerified": isAnime,
                "myDubListLanguages": isAnime ? verifiedAudioLanguages : []
            ]
            if let animeIdentity {
                sourceIDs["anilist"] = animeIdentity.anilistId
                if let malID = animeIdentity.malId { sourceIDs["mal"] = malID }
                if let kitsuID = animeIdentity.kitsuId { sourceIDs["kitsu"] = kitsuID }
                metadata["animeIdentitySeed"] = [
                    "anilistId": animeIdentity.anilistId,
                    "malId": animeIdentity.malId as Any? ?? NSNull(),
                    "kitsuId": animeIdentity.kitsuId as Any? ?? NSNull(),
                    "format": animeIdentity.format as Any? ?? NSNull(),
                    "animeTags": animeTags
                ]
            }
            let genres = isAnime ? Array(Set(animeGenres)).sorted() : tmdbGenres
            let titleRow: [String: Any] = [
                "id": tmdbID,
                "database_id": tmdbID,
                "tmdb_id": tmdbID,
                "type": isAnime ? "anime" : "tv",
                "mediaType": isAnime ? "anime" : "tv",
                "title": detail.name,
                "name": detail.name,
                "originalName": detail.originalName as Any? ?? NSNull(),
                "overview": detail.overview as Any? ?? NSNull(),
                "firstAirDate": detail.firstAirDate as Any? ?? NSNull(),
                "releaseDate": detail.firstAirDate as Any? ?? NSNull(),
                "release_year": year,
                "vote_average": detail.voteAverage,
                "rating": detail.voteAverage,
                "popularity": detail.popularity,
                "adult": detail.adult,
                "genre_ids": detail.genres.map(\.id),
                "genres": genres,
                "origin_country": detail.originCountry ?? [],
                "age_rating": certified.0,
                "age_rating_region": certified.2,
                "runtime_minutes": shortestRuntime,
                "shortest_episode_runtime": shortestRuntime,
                "production_companies": companies,
                "production_networks": networks,
                "production_studios": studios,
                "production_metadata_source": "TMDB",
                "production_metadata_checked": true,
                "production_filter_exempt": false,
                "audioLanguages": verifiedAudioLanguages,
                "audioEvidenceVerified": true,
                "audioEvidenceSource": audioEvidenceSource,
                "source_ids": sourceIDs,
                "metadata": metadata,
                "artwork": artwork,
                "animeIdentitySeed": metadata["animeIdentitySeed"] as Any? ?? NSNull(),
                "animeTags": animeTags
            ]

            try await EclipseLocalCatalogueDatabase.shared.upsertTitles([titleRow], mediaType: localType)
            try await EclipseLocalCatalogueDatabase.shared.upsertSeasons(seasonRows, mediaType: localType)
            try await EclipseLocalCatalogueDatabase.shared.upsertEpisodes(episodeRows, mediaType: localType)
            try await EclipseLocalCatalogueDatabase.shared.markTitleMaintained(
                mediaType: localType, titleID: tmdbID, status: "checked"
            )
            Logger.shared.log(
                "Imported local \(mediaType) TMDB:\(tmdbID), seasons=\(seasonRows.count), episodes=\(episodeRows.count), shortest=\(shortestRuntime)m.",
                type: "Catalog"
            )
        } catch is CancellationError {
            return
        } catch {
            try? await EclipseLocalCatalogueDatabase.shared.markTitleMaintained(
                mediaType: localType, titleID: tmdbID, status: "error", error: error.localizedDescription
            )
            Logger.shared.log("Local \(mediaType) TMDB import failed for \(tmdbID): \(error.localizedDescription)", type: "Catalog")
        }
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
        guard UserDefaults.standard.bool(forKey: backgroundEnabledKey) else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            return
        }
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
        for mediaType in ["anime", "series"] {
            if let targetMediaType, targetMediaType != mediaType { continue }
            do {
                let rows = try await EclipseLocalCatalogueDatabase.shared.nextTitlesForMaintenance(
                    mediaType: mediaType,
                    limit: limitPerMediaType,
                    titleID: targetMediaType == mediaType ? targetTitleID : nil
                )
                for row in rows {
                    guard !Task.isCancelled else { return false }
                    // Full revalidation also repairs title metadata and artwork,
                    // while importing every season/episode currently exposed by TMDB.
                    await EclipseInAppCatalogueImporter.shared.refreshStoredTitle(row, mediaType: mediaType)
                }
            } catch {
                successful = false
                Logger.shared.log("Local \(mediaType) maintenance queue failed: \(error.localizedDescription)", type: "Catalog")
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



#if os(iOS)
/// Encrypted, same-app nearby pairing for transferring and merging the local catalogue.
/// Both devices must exchange their displayed one-time pairing codes before a session is accepted.
@MainActor
final class EclipsePairedDeviceSyncManager: NSObject, ObservableObject {
    static let shared = EclipsePairedDeviceSyncManager()
    private static let serviceType = "eclipsync"

    @Published private(set) var pairingCode = String(format: "%06d", Int.random(in: 100_000...999_999))
    @Published var remotePairingCode = ""
    @Published private(set) var isRunning = false
    @Published private(set) var status = "Not connected"
    @Published private(set) var connectedDeviceNames: [String] = []

    private let peerID = MCPeerID(displayName: UIDevice.current.name)
    private var session: MCSession!
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?
    private var discoveredPeers: [MCPeerID: String] = [:]
    private var pollTask: Task<Void, Never>?
    private var lastSentFingerprint: String?

    private override init() {
        super.init()
        session = MCSession(peer: peerID, securityIdentity: nil, encryptionPreference: .required)
        session.delegate = self
    }

    func connectToDevice() {
        if !isRunning { startPairing() }
        inviteMatchingPeers()
    }

    func startPairing() {
        guard !isRunning else { return }
        pairingCode = String(format: "%06d", Int.random(in: 100_000...999_999))
        discoveredPeers.removeAll()
        lastSentFingerprint = nil
        session.disconnect()
        session = MCSession(peer: peerID, securityIdentity: nil, encryptionPreference: .required)
        session.delegate = self

        let localAdvertiser = MCNearbyServiceAdvertiser(
            peer: peerID,
            discoveryInfo: ["code": pairingCode],
            serviceType: Self.serviceType
        )
        localAdvertiser.delegate = self
        localAdvertiser.startAdvertisingPeer()
        advertiser = localAdvertiser

        let localBrowser = MCNearbyServiceBrowser(peer: peerID, serviceType: Self.serviceType)
        localBrowser.delegate = self
        localBrowser.startBrowsingForPeers()
        browser = localBrowser

        isRunning = true
        status = "Waiting for the other device's pairing code"
    }

    func stopPairing() {
        advertiser?.stopAdvertisingPeer()
        browser?.stopBrowsingForPeers()
        advertiser = nil
        browser = nil
        pollTask?.cancel()
        pollTask = nil
        session.disconnect()
        discoveredPeers.removeAll()
        connectedDeviceNames = []
        isRunning = false
        status = "Not connected"
    }

    func syncNow() {
        guard !session.connectedPeers.isEmpty else {
            status = "Connect another device first"
            return
        }
        for peer in session.connectedPeers {
            sendCatalogueSnapshot(to: peer, force: true)
        }
    }

    private func inviteMatchingPeers() {
        let entered = remotePairingCode.filter(\.isNumber)
        guard entered.count == 6 else { return }
        for (peer, remoteCode) in discoveredPeers where remoteCode == entered {
            guard !session.connectedPeers.contains(peer) else { continue }
            browser?.invitePeer(
                peer,
                to: session,
                withContext: pairingCode.data(using: .utf8),
                timeout: 60
            )
            status = "Pairing with \(peer.displayName)…"
            return
        }
    }

    private func sendCatalogueSnapshot(to peer: MCPeerID, force: Bool) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let fingerprint = try await EclipseLocalCatalogueDatabase.shared.deviceTransferFingerprint()
                guard force || fingerprint != self.lastSentFingerprint else { return }
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("eclipse-catalogue-\(UUID().uuidString).sqlite")
                try await EclipseLocalCatalogueDatabase.shared.exportDeviceTransferSnapshot(to: url)
                guard self.session.connectedPeers.contains(peer) else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                self.lastSentFingerprint = fingerprint
                self.status = "Sending catalogue to \(peer.displayName)…"
                self.session.sendResource(
                    at: url,
                    withName: "catalogue.sqlite",
                    toPeer: peer
                ) { [weak self] error in
                    try? FileManager.default.removeItem(at: url)
                    Task { @MainActor in
                        guard let self else { return }
                        if let error {
                            self.lastSentFingerprint = nil
                            self.status = "Transfer failed: \(error.localizedDescription)"
                        } else {
                            self.status = "Catalogue sent to \(peer.displayName)"
                        }
                    }
                }
            } catch {
                self.status = "Could not prepare catalogue: \(error.localizedDescription)"
            }
        }
    }

    private func startChangeMonitor() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard !Task.isCancelled, let self else { return }
                for peer in self.session.connectedPeers {
                    self.sendCatalogueSnapshot(to: peer, force: false)
                }
            }
        }
    }
}

extension EclipsePairedDeviceSyncManager: MCNearbyServiceAdvertiserDelegate {
    nonisolated func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser,
        didReceiveInvitationFromPeer peerID: MCPeerID,
        withContext context: Data?,
        invitationHandler: @escaping (Bool, MCSession?) -> Void
    ) {
        let receivedCode = context.flatMap { String(data: $0, encoding: .utf8) }
        Task { @MainActor in
            guard self.isRunning, receivedCode == self.pairingCode else {
                invitationHandler(false, nil)
                return
            }
            invitationHandler(true, self.session)
            self.status = "Connecting to \(peerID.displayName)…"
        }
    }

    nonisolated func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser,
        didNotStartAdvertisingPeer error: Error
    ) {
        Task { @MainActor in self.status = "Nearby advertising failed: \(error.localizedDescription)" }
    }
}

extension EclipsePairedDeviceSyncManager: MCNearbyServiceBrowserDelegate {
    nonisolated func browser(
        _ browser: MCNearbyServiceBrowser,
        foundPeer peerID: MCPeerID,
        withDiscoveryInfo info: [String: String]?
    ) {
        let code = info?["code"] ?? ""
        Task { @MainActor in
            self.discoveredPeers[peerID] = code
            self.inviteMatchingPeers()
        }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        Task { @MainActor in self.discoveredPeers.removeValue(forKey: peerID) }
    }

    nonisolated func browser(
        _ browser: MCNearbyServiceBrowser,
        didNotStartBrowsingForPeers error: Error
    ) {
        Task { @MainActor in self.status = "Nearby discovery failed: \(error.localizedDescription)" }
    }
}

extension EclipsePairedDeviceSyncManager: MCSessionDelegate {
    nonisolated func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        Task { @MainActor in
            self.connectedDeviceNames = session.connectedPeers.map(\.displayName)
            switch state {
            case .connected:
                self.status = "Connected to \(peerID.displayName)"
                self.startChangeMonitor()
                self.sendCatalogueSnapshot(to: peerID, force: true)
            case .connecting:
                self.status = "Connecting to \(peerID.displayName)…"
            case .notConnected:
                self.status = self.connectedDeviceNames.isEmpty ? "Not connected" : "Connected to another device"
                if self.connectedDeviceNames.isEmpty {
                    self.pollTask?.cancel()
                    self.pollTask = nil
                    self.lastSentFingerprint = nil
                }
            @unknown default:
                self.status = "Connection state changed"
            }
        }
    }

    nonisolated func session(
        _ session: MCSession,
        didReceive data: Data,
        fromPeer peerID: MCPeerID
    ) {}

    nonisolated func session(
        _ session: MCSession,
        didReceive stream: InputStream,
        withName streamName: String,
        fromPeer peerID: MCPeerID
    ) {}

    nonisolated func session(
        _ session: MCSession,
        didStartReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        with progress: Progress
    ) {}

    nonisolated func session(
        _ session: MCSession,
        didFinishReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        at localURL: URL?,
        withError error: Error?
    ) {
        guard resourceName == "catalogue.sqlite", let localURL, error == nil else {
            Task { @MainActor in
                self.status = error.map { "Receive failed: \( $0.localizedDescription)" } ?? "Received an unsupported transfer"
            }
            return
        }
        let receivedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("eclipse-received-\(UUID().uuidString).sqlite")
        do {
            try FileManager.default.copyItem(at: localURL, to: receivedURL)
        } catch {
            Task { @MainActor in self.status = "Could not stage received catalogue: \(error.localizedDescription)" }
            return
        }
        Task { [weak self] in
            defer { try? FileManager.default.removeItem(at: receivedURL) }
            do {
                let counts = try await EclipseLocalCatalogueDatabase.shared
                    .mergeDeviceTransferSnapshot(from: receivedURL)
                let fingerprint = try await EclipseLocalCatalogueDatabase.shared.deviceTransferFingerprint()
                await MainActor.run {
                    guard let self else { return }
                    self.lastSentFingerprint = fingerprint
                    self.status = "Merged catalogue from \(peerID.displayName): \(counts.titles) titles, \(counts.episodes) episodes"
                }
            } catch {
                await MainActor.run {
                    self?.status = "Catalogue merge rejected: \(error.localizedDescription)"
                }
            }
        }
    }

    nonisolated func session(
        _ session: MCSession,
        didReceiveCertificate certificate: [Any]?,
        fromPeer peerID: MCPeerID,
        certificateHandler: @escaping (Bool) -> Void
    ) {
        certificateHandler(true)
    }
}
#endif
