import Foundation

/// The app talks to one stable catalogue API. Provider discovery, filtering and
/// provider selection live on the server so catalogue edits do not require an IPA.
actor EclipseServerCatalogService {
    static let shared = EclipseServerCatalogService()

    private struct Manifest: Decodable {
        let refresh: Refresh?
        let serverOwnedCatalogues: Bool?
        struct Refresh: Decodable { let intervalSeconds: Int? }
    }

    nonisolated static let providerBaseURL = URL(string: "https://eclipse-catalogue-api-production.up.railway.app")!
    private let baseURL = EclipseServerCatalogService.providerBaseURL
    private var manifest: Manifest?
    private var manifestFetchedAt: Date?
    private var lastSearchSucceeded = false
    private var providerCursorsByMediaType: [String: [String: String]] = [:]

    private init() {}

    var lastRequestSucceeded: Bool { lastSearchSucceeded }

    func fetchFanartProvider(mediaType: String, id: String) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/provider/fanart"))
        request.httpMethod = "POST"
        request.timeoutInterval = 14
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["mediaType": mediaType, "id": id])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "EclipseServerDetail", code: (response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return data
    }


    func fetchTVMazeProvider(imdbID: String?, tvdbID: Int?) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/provider/tvmaze"))
        request.httpMethod = "POST"
        request.timeoutInterval = 14
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var body: [String: Any] = [:]
        if let imdbID, !imdbID.isEmpty { body["imdbID"] = imdbID }
        if let tvdbID, tvdbID > 0 { body["tvdbID"] = tvdbID }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "EclipseServerDetail", code: (response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return data
    }

    func fetchAnimeAgeRating(anilistID: Int?, malID: Int?) async -> String? {
        var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/provider/anime-age"))
        request.httpMethod = "POST"
        request.timeoutInterval = 18
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var body: [String: Int] = [:]
        if let anilistID, anilistID > 0 { body["anilistID"] = anilistID }
        if let malID, malID > 0 { body["malID"] = malID }
        guard !body.isEmpty, let data = try? JSONSerialization.data(withJSONObject: body) else {
            return nil
        }
        request.httpBody = data
        do {
            let (responseData, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let root = try JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
                return nil
            }
            return root["ageRating"] as? String
        } catch {
            return nil
        }
    }


    /// Fetches TMDB metadata through the server-owned provider adapter. The
    /// API key is held only by the server; the app sends a bounded path/parameter request.
    func fetchTMDBProvider(path: String, parameters: [String: [String]]) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/provider/tmdb"))
        request.httpMethod = "POST"
        request.timeoutInterval = 18
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "path": path,
            "parameters": parameters
        ], options: [.sortedKeys])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "EclipseServerDetail", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: "The server could not load title metadata."])
        }
        return data
    }

    /// Sends read-only AniList GraphQL documents to the server. Mutations are
    /// never issued by the detail metadata client.
    func fetchAniListProvider(query: String, variables: [String: String]?) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/provider/anilist"))
        request.httpMethod = "POST"
        request.timeoutInterval = 18
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var body: [String: Any] = ["query": query]
        if let variables { body["variables"] = variables }
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "EclipseServerDetail", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: "The server could not load anime metadata."])
        }
        return data
    }

    var serverOwnsCatalogues: Bool { manifest?.serverOwnedCatalogues != false }
    func search(query: String, mediaTypes: [String]) async -> [TMDBSearchResult] {
        lastSearchSucceeded = false
        guard !mediaTypes.isEmpty else {
            lastSearchSucceeded = true
            return []
        }
        await refreshManifestIfNeeded()

        let preferences = await Self.currentPreferences()
        let uniqueTypes = Array(Set(mediaTypes)).filter { ["movie", "series", "anime"].contains($0) }
        guard !uniqueTypes.isEmpty else {
            lastSearchSucceeded = true
            return []
        }

        let responses = await withTaskGroup(of: (Bool, [TMDBSearchResult]).self) { group in
            for mediaType in uniqueTypes {
                group.addTask { [baseURL] in
                    do {
                        var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/catalog/discover"))
                        request.httpMethod = "POST"
                        request.timeoutInterval = 35
                        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        request.setValue("application/json", forHTTPHeaderField: "Accept")
                        let body: [String: Any] = [
                            "mediaType": mediaType,
                            "query": query,
                            "page": 1,
                            "pageSize": 100,
                            "offset": 0,
                            "preferenceVersion": "ios-settings",
                            "preferences": preferences
                        ]
                        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
                        let (data, response) = try await URLSession.shared.data(for: request)
                        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let rows = root["results"] as? [[String: Any]] else {
                            return (false, [])
                        }
                        let statuses = root["providerStatus"] as? [String: [String: Any]] ?? [:]
                        let hasHealthyProvider = statuses.values.contains { $0["ok"] as? Bool == true }
                        return (hasHealthyProvider, Self.mapResults(rows, requestedMediaType: mediaType))
                    } catch {
                        return (false, [])
                    }
                }
            }
            var output: [(Bool, [TMDBSearchResult])] = []
            for await result in group { output.append(result) }
            return output
        }

        // Search is multi-type: one provider family (for example Anime)
        // may be temporarily unavailable while Movies/TV still return valid
        // results. Treat any healthy type as a usable partial response.
        lastSearchSucceeded = responses.contains { $0.0 }
        var merged: [String: TMDBSearchResult] = [:]
        for (_, rows) in responses {
            for row in rows {
                let key = row.stableIdentity
                if let existing = merged[key] {
                    let source = existing.catalogSource
                    let nextSource = row.catalogSource
                    let combinedSource: VerifiedCatalogSource?
                    if let source, let nextSource { combinedSource = source.merged(with: nextSource) }
                    else { combinedSource = source ?? nextSource }
                    merged[key] = TMDBSearchResult(
                        id: existing.id,
                        mediaType: existing.mediaType,
                        title: existing.title ?? row.title,
                        name: existing.name ?? row.name,
                        originalName: existing.originalName ?? row.originalName,
                        overview: existing.overview ?? row.overview,
                        posterPath: existing.posterPath ?? row.posterPath,
                        backdropPath: existing.backdropPath ?? row.backdropPath,
                        releaseDate: existing.releaseDate ?? row.releaseDate,
                        firstAirDate: existing.firstAirDate ?? row.firstAirDate,
                        voteAverage: existing.voteAverage ?? row.voteAverage,
                        popularity: max(existing.popularity, row.popularity),
                        adult: existing.adult ?? row.adult,
                        genreIds: Array(Set((existing.genreIds ?? []) + (row.genreIds ?? []))).sorted(),
                        originalLanguage: existing.originalLanguage ?? row.originalLanguage,
                        originCountry: existing.originCountry ?? row.originCountry,
                        voteCount: existing.voteCount ?? row.voteCount,
                        isAnimeHint: existing.isAnimeHint == true || row.isAnimeHint == true,
                        catalogSource: combinedSource,
                        serverCatalogueVerified: existing.isServerCatalogueVerified || row.isServerCatalogueVerified
                    )
                } else {
                    merged[key] = row
                }
            }
        }
        return merged.values.sorted { $0.popularity > $1.popularity }
    }

    func browse(mediaType: String, page: Int, filters: [String: Any]) async -> (results: [TMDBSearchResult], hasMore: Bool)? {
        await refreshManifestIfNeeded()
        if page <= 1 { providerCursorsByMediaType[mediaType] = [:] }
        let preferences = await Self.currentPreferences()
        do {
            var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/catalog/discover"))
            request.httpMethod = "POST"
            request.timeoutInterval = 35
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let body: [String: Any] = [
                "mediaType": mediaType,
                "query": "",
                "page": max(1, page),
                "pageSize": 100,
                "offset": 0,
                "preferenceVersion": "ios-settings",
                "preferences": preferences,
                "providerCursors": providerCursorsByMediaType[mediaType] ?? [:],
                "browseFilters": filters
            ]
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = root["results"] as? [[String: Any]] else {
                lastSearchSucceeded = false
                return nil
            }
            let statuses = root["providerStatus"] as? [String: [String: Any]] ?? [:]
            lastSearchSucceeded = statuses.values.contains { $0["ok"] as? Bool == true }
            if let cursors = root["nextProviderCursors"] as? [String: String] {
                providerCursorsByMediaType[mediaType] = cursors
            }
            return (
                Self.mapResults(rows, requestedMediaType: mediaType),
                root["hasMore"] as? Bool ?? false
            )
        } catch {
            lastSearchSucceeded = false
            return nil
        }
    }

    /// Fetches the supplementary MyAnimeList genre labels for one anime.
    /// AniList genres are already available from the initial anime metadata, so this
    /// request is intentionally independent and can update the detail page later.
    func fetchAnimeGenres(malId: Int) async -> [String] {
        guard malId > 0 else { return [] }
        do {
            var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/catalog/anime-genres"))
            request.httpMethod = "POST"
            request.timeoutInterval = 12
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["malIds": [malId]])
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let genresByID = root["genresByMalId"] as? [String: [String]] else {
                return []
            }
            return genresByID[String(malId)] ?? []
        } catch {
            return []
        }
    }

    /// Loads a paginated browse page for one server-owned catalogue.
    /// Returns nil only when the server request fails; an empty array is a valid empty page.
    func discoverBrowsePage(
        mediaType: String,
        catalogID: String,
        page: Int
    ) async -> [TMDBSearchResult]? {
        guard let response = await browse(
            mediaType: mediaType,
            page: page,
            filters: ["catalogID": catalogID]
        ) else {
            return nil
        }
        return response.results
    }

    private func refreshManifestIfNeeded() async {
        let interval = max(60, manifest?.refresh?.intervalSeconds ?? 300)
        if let manifestFetchedAt, Date().timeIntervalSince(manifestFetchedAt) < TimeInterval(interval), manifest != nil {
            return
        }
        do {
            var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/catalog/manifest"))
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 12
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return }
            manifest = try JSONDecoder().decode(Manifest.self, from: data)
            manifestFetchedAt = Date()
        } catch {
            // Keep the last known manifest during a temporary outage.
        }
    }

    private static func currentPreferences() async -> [String: Any] {
        await MainActor.run {
            let defaults = ProfileSettingsStore.active
            // Catalogue eligibility always requires verified English OR Spanish
            // audio. Country browsing selections are sent separately as originCountries
            // and can never disable or replace this language gate.
            let selectedAudioLanguages = ["en", "es"]
            let audioLanguages = ["en", "es"]

            var ageRatings: [String: String] = [:]
            if defaults.bool(forKey: "catalogHideBelowPG13Movies") || defaults.bool(forKey: "catalogHideAllAgesMovies") {
                ageRatings["movie"] = "PG-13"
            }
            if defaults.bool(forKey: "catalogHideBelowTV14Shows") || defaults.bool(forKey: "catalogHideAllAgesSeries") {
                ageRatings["series"] = "TV-14"
            }
            if defaults.bool(forKey: "catalogHideBelowPG13Anime") || defaults.bool(forKey: "catalogHideAllAgesAnime") {
                ageRatings["anime"] = "PG-13"
            }

            var excluded: [String] = []
            if defaults.bool(forKey: "catalogHideHentai") { excluded.append("hentai") }
            if defaults.bool(forKey: "catalogHideYuri") { excluded.append("yuri") }
            if defaults.bool(forKey: "catalogHideYaoi") { excluded.append("yaoi") }

            var preferences: [String: Any] = [
                "audioLanguages": audioLanguages,
                "animeDubLanguages": selectedAudioLanguages,
                "minimumAgeRatingByMediaType": ageRatings,
                "includeSpecials": !defaults.bool(forKey: "catalogHideAnimeSpecialsAndOVAs"),
                "includeOVAs": !defaults.bool(forKey: "catalogHideAnimeSpecialsAndOVAs"),
                "includeFanmade": !defaults.bool(forKey: "catalogHideUnofficialContent"),
                "excludedCategories": excluded,
                "includeUpcoming": true,
                "includeUpcomingByMediaType": [
                    "anime": !defaults.bool(forKey: "catalogHideUnreleasedAnime"),
                    "movie": !defaults.bool(forKey: "catalogHideUnreleasedMovies"),
                    "series": !defaults.bool(forKey: "catalogHideUnreleasedTVShows")
                ]
            ]
            // Enforce the catalogue-wide minimum independently of local
            // settings so every request uses the same release-year boundary.
            preferences["minimumReleaseYearByMediaType"] = [
                "anime": 1994,
                "movie": 1994,
                "series": 1994
            ]
            var originalLanguages: [String: [String]] = [:]
            for (mediaType, key) in [("movie", "catalogOriginalLanguagesMovies"), ("series", "catalogOriginalLanguagesTVShows"), ("anime", "catalogOriginalLanguagesAnime")] {
                let values = (defaults.array(forKey: key) as? [String] ?? []).map { $0.lowercased() }.filter { $0.range(of: "^[a-z]{2,3}$", options: .regularExpression) != nil }
                if !values.isEmpty { originalLanguages[mediaType] = values }
            }
            if !originalLanguages.isEmpty { preferences["originalLanguagesByMediaType"] = originalLanguages }
            if defaults.bool(forKey: "catalogHideUnder20MinuteContent") {
                // Apply the same minimum episode/movie duration to each catalogue type.
                // The server uses "series" for TV shows.
                preferences["minimumRuntimeMinutesByMediaType"] = [
                    "anime": 20,
                    "movie": 20,
                    "series": 20
                ]
            }
            return preferences
        }
    }

    private static func mapResults(_ rows: [[String: Any]], requestedMediaType: String) -> [TMDBSearchResult] {
        rows.compactMap { row in
            func string(_ keys: String...) -> String? {
                for key in keys { if let value = row[key] as? String, !value.isEmpty { return value } }
                return nil
            }
            func integer(_ keys: String...) -> Int? {
                for key in keys {
                    if let value = row[key] as? Int { return value }
                    if let value = row[key] as? NSNumber { return value.intValue }
                }
                return nil
            }
            func double(_ keys: String...) -> Double? {
                for key in keys {
                    if let value = row[key] as? Double, value.isFinite { return value }
                    if let value = row[key] as? NSNumber, value.doubleValue.isFinite { return value.doubleValue }
                }
                return nil
            }
            let rawID = integer("tmdbId", "tmdb_id", "id")
            let rawType = string("mediaType", "media_type") ?? requestedMediaType
            let identityRow = (row["animeIdentitySeed"] as? [String: Any]) ?? (row["anime_identity_seed"] as? [String: Any])
            let format = identityRow?["format"] as? String
            let metadataMediaType = string("metadataMediaType", "metadata_media_type")
            let isAnime = requestedMediaType == "anime" || rawType == "anime" || (row["isAnime"] as? Bool == true) || identityRow != nil
            // Server catalogue records can legitimately lack a TMDB numeric ID.
            // Never drop a server-returned card for that reason: retain a stable
            // positive local identity based on its provider URL or title/type.
            func stableServerID(_ value: String) -> Int {
                var hash: UInt64 = 14695981039346656037
                for byte in value.utf8 {
                    hash = (hash ^ UInt64(byte)) &* 1099511628211
                }
                let identifier = Int(hash & 0x001F_FFFF_FFFF_FFFF)
                return identifier > 0 ? identifier : 1
            }
            let providerIdentifier = string("providerURL", "provider_url", "flixLatamURL", "flixlatamURL")
                ?? (row["id"] as? String)
            let animeIdentity = identityRow?["anilistId"] as? Int
                ?? identityRow?["malId"] as? Int
            let fallbackIdentity = isAnime
                ? (animeIdentity.map { "anime-identity:\($0)" }
                    ?? providerIdentifier.map { "anime-provider:\($0)" }
                    ?? "anime-title:\((string("title", "name") ?? "unknown").lowercased())")
                : (providerIdentifier
                    ?? "\(requestedMediaType):\((string("title", "name") ?? "unknown").lowercased()):\(integer("releaseYear", "release_year") ?? 0)")
            let id = rawID.flatMap { $0 > 0 ? $0 : nil }
                ?? stableServerID("\(requestedMediaType):\(fallbackIdentity)")
            guard id > 0 else { return nil }
            let mediaType = rawType == "movie" || format?.uppercased() == "MOVIE" || metadataMediaType == "movie" ? "movie" : "tv"
            let sourceText = (string("catalogSource", "catalog_source") ?? "").lowercased()
            let source: VerifiedCatalogSource?
            if sourceText.contains("anikoto") {
                source = .aniKoto
            } else if sourceText.contains("flixlatam") {
                source = .flixLatam
            } else if sourceText.contains("latam stream") || sourceText == "latam-stream" {
                source = .latamStream
            } else if sourceText.contains("ani") && sourceText.contains("english") {
                source = .aniDubEnglish
            } else if sourceText.contains("ani") && sourceText.contains("spanish") {
                source = .aniDubSpanish
            } else {
                source = nil
            }
            let genres = (row["genreIds"] as? [Int]) ?? (row["genre_ids"] as? [Int])
            let animeSeed = identityRow.flatMap { identity -> AnimeMediaIdentitySeed? in
                guard let anilistId = identity["anilistId"] as? Int else { return nil }
                return AnimeMediaIdentitySeed(
                    anilistId: anilistId,
                    malId: identity["malId"] as? Int,
                    kitsuId: identity["kitsuId"] as? Int,
                    format: format,
                    animeTags: (identity["animeTags"] as? [String]) ?? (row["animeTags"] as? [String])
                )
            }
            let animeTags = (row["animeTags"] as? [String]) ?? (identityRow?["animeTags"] as? [String])
            let releaseYear = integer("releaseYear", "release_year")
            let countries = (row["originCountry"] as? [String]) ?? (row["origin_country"] as? [String])
            return TMDBSearchResult(
                id: id,
                mediaType: mediaType,
                title: string("title"),
                name: string("name") ?? (mediaType == "tv" ? string("title") : nil),
                originalName: string("originalName", "original_name"),
                overview: string("overview"),
                posterPath: string("posterPath", "poster_path"),
                backdropPath: string("backdropPath", "backdrop_path"),
                releaseDate: string("releaseDate", "release_date") ?? (mediaType == "movie" ? releaseYear.map { String(format: "%04d-01-01", $0) } : nil),
                firstAirDate: string("firstAirDate", "first_air_date") ?? (mediaType == "tv" ? releaseYear.map { String(format: "%04d-01-01", $0) } : nil),
                voteAverage: double("voteAverage", "vote_average"),
                popularity: double("popularity") ?? 0,
                adult: row["adult"] as? Bool,
                genreIds: genres,
                originalLanguage: string("originalLanguage", "original_language"),
                originCountry: countries,
                voteCount: integer("voteCount", "vote_count"),
                isAnimeHint: isAnime ? true : nil,
                animeIdentitySeed: animeSeed,
                animeArtworkURL: string("animeArtworkURL", "anime_artwork_url"),
                animeLogoURL: string("animeLogoURL", "anime_logo_url"),
                animeTags: animeTags,
                tvMazePosterURL: string("tvMazePosterURL", "tvmaze_poster_url"),
                fanartTVPosterURL: string("fanartTVPosterURL", "fanart_tv_poster_url"),
                catalogSource: source,
                serverCatalogueVerified: true
            )
        }
    }
}
