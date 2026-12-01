import Foundation

struct HomeCatalogDiscoveryResult: Sendable {
    let catalogs: [String: [TMDBSearchResult]]
    let failures: [String: String]
}

private struct HomeCatalogRequestOutcome: Sendable {
    let catalogID: String
    let mediaType: String
    let rows: [TMDBSearchResult]
    let rawResultCount: Int
    let failureMessage: String?
    let diagnostic: String
    let durationMilliseconds: Int
}

enum ServerCatalogFailurePresentation {
    static func message(statusCode: Int) -> String {
        switch statusCode {
        case 401, 403:
            return "Eclipse catalogue API rejected the server credentials (HTTP 401/403). Verify the catalogue service configuration, then tap Retry."
        case 408, 425:
            return "Eclipse catalogue API could not complete the request (HTTP \(statusCode)). Wait briefly, then tap Retry."
        case 429:
            return "Eclipse catalogue API is rate-limited (HTTP 429). Wait briefly, then tap Retry."
        case 500...599:
            return "Eclipse catalogue API is temporarily unavailable (HTTP \(statusCode)). Wait a moment, then tap Retry."
        case 400...499:
            return "Eclipse catalogue API rejected a Home request (HTTP \(statusCode)). Check the server request, then tap Retry."
        default:
            return "Eclipse catalogue API request failed (HTTP \(statusCode)). Tap Retry."
        }
    }

    static func message(for error: Error) -> String {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else {
            return "Eclipse catalogue API could not load a Home catalog. Tap Retry."
        }

        switch URLError.Code(rawValue: nsError.code) {
        case .timedOut:
            return "Eclipse catalogue API timed out. Check your internet connection, then tap Retry."
        case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost,
             .cannotFindHost, .dnsLookupFailed, .resourceUnavailable:
            return "Eclipse could not reach the catalogue API. Check your internet connection, then tap Retry."
        default:
            return "Eclipse could not reach the catalogue API. Check your internet connection, then tap Retry."
        }
    }

    static func diagnostic(statusCode: Int) -> String {
        "http_status=\(statusCode) endpoint=/api/v1/catalog/discover"
    }

    static func diagnostic(for error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return "transport_domain=NSURLErrorDomain transport_code=\(nsError.code)"
        }
        if nsError.domain == NSPOSIXErrorDomain {
            return "transport_domain=NSPOSIXErrorDomain transport_code=\(nsError.code)"
        }
        // Never log arbitrary error domains, localized descriptions, or failing URLs.
        return "failure=other error_code=\(nsError.code)"
    }
}

/// The app talks to one stable catalogue API. Provider discovery, filtering and
/// provider selection live on the server so catalogue edits do not require an IPA.
actor EclipseServerCatalogService {
    static let shared = EclipseServerCatalogService()

    private struct Manifest: Decodable {
        let catalogueVersion: String?
        let serverOwnedCatalogues: Bool?
        let clientCatalogueFallback: Bool?
        let refresh: Refresh?
        struct Refresh: Decodable { let intervalSeconds: Int? }
    }

    private let baseURL = URL(string: "https://eclipse-catalogue-api-production.up.railway.app")!
    private var manifest: Manifest?
    private var manifestFetchedAt: Date?
    private var lastSearchSucceeded = false
    private var providerCursorsByMediaType: [String: [String: String]] = [:]

    private init() {}

    var lastRequestSucceeded: Bool { lastSearchSucceeded }
    // Built-in catalogue discovery is server-only. Never fall back to bundled iOS providers,
    // even if an older or misconfigured manifest advertises client fallback.
    var serverOwnsCatalogues: Bool { true }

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

    func discoverHomeCatalogs(catalogIDs: Set<String>) async -> [String: [TMDBSearchResult]] {
        await discoverHomeCatalogsWithDiagnostics(catalogIDs: catalogIDs).catalogs
    }

    /// Returns per-catalog failures alongside valid partial results. The app
    /// remains server-owned; this reports server outages instead of silently
    /// turning failed requests into indistinguishable empty shelves.
    func discoverHomeCatalogsWithDiagnostics(
        catalogIDs: Set<String>
    ) async -> HomeCatalogDiscoveryResult {
        await refreshManifestIfNeeded()
        guard serverOwnsCatalogues else {
            return HomeCatalogDiscoveryResult(catalogs: [:], failures: [:])
        }
        let preferences = await Self.currentPreferences()
        let unofficialKeywordNames = await MainActor.run {
            ProfileSettingsStore.active.bool(forKey: "catalogHideUnofficialContent")
                ? ["fan film", "fan-made", "fan made", "fan fiction", "fanfiction", "unofficial"]
                : []
        }
        var requested = catalogIDs
        if catalogIDs.contains("forYou") { requested.insert("trending") }
        if await MainActor.run(body: { ProfileSettingsStore.active.string(forKey: "heroBannerCatalogId") == "anime" }) {
            requested.formUnion(["trendingAnime", "popularAnime"])
        }

        let kids: [String: (String, [Int], String, String?, Int?)] = [
            "kids.familyMovies": ("movie", [10751], "any", "PG", nil),
            "kids.cartoonMovies": ("movie", [16], "any", "PG", nil),
            "kids.kidsTV": ("series", [10762], "any", nil, nil),
            "kids.animatedSeries": ("series", [16, 10751], "all", nil, nil),
            "kids.adventureMovies": ("movie", [12], "any", "PG", nil),
            "kids.funnyMovies": ("movie", [35, 10751], "all", "PG", nil),
            "kids.fantasyMovies": ("movie", [14], "any", "PG", nil),
            "kids.topRatedFamily": ("movie", [10751], "any", "PG", 500),
            "kids.newForKids": ("movie", [10751, 16], "any", "PG", 20)
        ]
        let animeSorts: [String: String] = [
            "trendingAnime": "TRENDING_DESC",
            "popularAnime": "POPULARITY_DESC",
            "topRatedAnime": "SCORE_DESC",
            "bestAnime": "SCORE_DESC",
            "airingAnime": "START_DATE_DESC"
        ]
        let movieIDs: Set<String> = ["popularMovies", "nowPlayingMovies", "upcomingMovies", "topRatedMovies", "bestMovies"]
        let seriesIDs: Set<String> = ["popularTVShows", "onTheAirTV", "airingTodayTV", "topRatedTVShows", "bestTVShows", "upcomingTV"]
        var requests: [(String, String, [String: Any])] = []
        for id in requested.sorted() {
            if let (type, genres, match, certification, minimumVotes) = kids[id] {
                var filters: [String: Any] = [
                    "catalogID": id,
                    "genreIds": genres,
                    "excludedGenreIds": [27, 53, 80, 10752, 9648, 10768, 10749],
                    "genreMatch": match,
                    "sortBy": id == "kids.topRatedFamily" ? "vote_average.desc" : (id == "kids.newForKids" ? "primary_release_date.desc" : "popularity.desc")
                ]
                if let certification { filters["certificationLte"] = certification; filters["certificationCountry"] = "US" }
                if let minimumVotes { filters["minimumVoteCount"] = minimumVotes }
                filters["excludedKeywordNames"] = unofficialKeywordNames
                requests.append((id, type, filters))
            } else if let sort = animeSorts[id] {
                let serverID = id == "bestAnime" ? "topRatedAnime" : id
                requests.append((id, "anime", ["catalogID": serverID, "animeSort": sort, "excludedKeywordNames": unofficialKeywordNames]))
            } else if id == "trending" || id == "featured" {
                requests.append((id, "movie", ["catalogID": id, "excludedKeywordNames": unofficialKeywordNames]))
                requests.append((id, "series", ["catalogID": id, "excludedKeywordNames": unofficialKeywordNames]))
            } else if movieIDs.contains(id) {
                let serverID = id == "bestMovies" ? "topRatedMovies" : id
                requests.append((id, "movie", ["catalogID": serverID, "excludedKeywordNames": unofficialKeywordNames]))
            } else if seriesIDs.contains(id) {
                let serverID = id == "bestTVShows" ? "topRatedTVShows" : id
                requests.append((id, "series", ["catalogID": serverID, "excludedKeywordNames": unofficialKeywordNames]))
            }
        }

        let outcomes = await withTaskGroup(of: HomeCatalogRequestOutcome.self) { group in
            for (catalogID, mediaType, filters) in requests {
                group.addTask { [baseURL] in
                    let startedAt = ProcessInfo.processInfo.systemUptime
                    func durationMilliseconds() -> Int {
                        Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000).rounded())
                    }

                    do {
                        var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/catalog/discover"))
                        request.httpMethod = "POST"
                        request.timeoutInterval = 45
                        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        request.setValue("application/json", forHTTPHeaderField: "Accept")
                        request.httpBody = try JSONSerialization.data(withJSONObject: [
                            "mediaType": mediaType,
                            "query": "",
                            "page": 1,
                            "pageSize": 40,
                            "offset": 0,
                            "preferenceVersion": "home-settings",
                            "preferences": preferences,
                            "browseFilters": filters
                        ], options: [.sortedKeys])
                        let (data, response) = try await URLSession.shared.data(for: request)
                        guard let http = response as? HTTPURLResponse else {
                            return HomeCatalogRequestOutcome(
                                catalogID: catalogID,
                                mediaType: mediaType,
                                rows: [],
                                rawResultCount: 0,
                                failureMessage: "Eclipse catalogue API returned an invalid response. Tap Retry.",
                                diagnostic: "failure=invalid_http_response",
                                durationMilliseconds: durationMilliseconds()
                            )
                        }
                        guard (200..<300).contains(http.statusCode) else {
                            return HomeCatalogRequestOutcome(
                                catalogID: catalogID,
                                mediaType: mediaType,
                                rows: [],
                                rawResultCount: 0,
                                failureMessage: ServerCatalogFailurePresentation.message(statusCode: http.statusCode),
                                diagnostic: ServerCatalogFailurePresentation.diagnostic(statusCode: http.statusCode),
                                durationMilliseconds: durationMilliseconds()
                            )
                        }
                        guard let json = try? JSONSerialization.jsonObject(with: data),
                              let root = json as? [String: Any],
                              let rows = root["results"] as? [[String: Any]] else {
                            return HomeCatalogRequestOutcome(
                                catalogID: catalogID,
                                mediaType: mediaType,
                                rows: [],
                                rawResultCount: 0,
                                failureMessage: "Eclipse catalogue API returned unreadable catalog data. Tap Retry.",
                                diagnostic: "failure=invalid_response_body",
                                durationMilliseconds: durationMilliseconds()
                            )
                        }
                        let mapped = Self.mapResults(rows, requestedMediaType: mediaType)
                        return HomeCatalogRequestOutcome(
                            catalogID: catalogID,
                            mediaType: mediaType,
                            rows: mapped,
                            rawResultCount: rows.count,
                            failureMessage: nil,
                            diagnostic: "http_status=\(http.statusCode)",
                            durationMilliseconds: durationMilliseconds()
                        )
                    } catch {
                        return HomeCatalogRequestOutcome(
                            catalogID: catalogID,
                            mediaType: mediaType,
                            rows: [],
                            rawResultCount: 0,
                            failureMessage: ServerCatalogFailurePresentation.message(for: error),
                            diagnostic: ServerCatalogFailurePresentation.diagnostic(for: error),
                            durationMilliseconds: durationMilliseconds()
                        )
                    }
                }
            }

            var output: [HomeCatalogRequestOutcome] = []
            for await outcome in group { output.append(outcome) }
            return output
        }

        var normalized: [String: [TMDBSearchResult]] = [:]
        var failures: [String: String] = [:]
        for outcome in outcomes {
            let failureKey = "\(outcome.catalogID)/\(outcome.mediaType)"
            if let failureMessage = outcome.failureMessage {
                failures[failureKey] = failureMessage
            } else {
                // A valid empty page is still a successful refresh. Failed
                // requests are omitted so callers can retain their last good shelf.
                normalized[outcome.catalogID, default: []].append(contentsOf: outcome.rows)
            }
            Logger.shared.log(
                "HomeServerCatalog: catalog=\(outcome.catalogID) media_type=\(outcome.mediaType) outcome=\(outcome.failureMessage == nil ? "success" : "failed") raw_count=\(outcome.rawResultCount) mapped_count=\(outcome.rows.count) duration_ms=\(outcome.durationMilliseconds) \(outcome.diagnostic)",
                type: outcome.failureMessage == nil ? "Catalog" : "Error"
            )
        }

        if let values = normalized["topRatedMovies"], requested.contains("bestMovies") { normalized["bestMovies"] = values }
        if let values = normalized["topRatedTVShows"], requested.contains("bestTVShows") { normalized["bestTVShows"] = values }
        if let values = normalized["topRatedAnime"], requested.contains("bestAnime") { normalized["bestAnime"] = values }
        normalized = normalized.mapValues { rows in
            var seen = Set<String>()
            return rows.filter { seen.insert($0.stableIdentity).inserted }
        }
        for catalogID in ["trending", "featured"] {
            normalized[catalogID] = normalized[catalogID]?.sorted { $0.popularity > $1.popularity }
        }
        return HomeCatalogDiscoveryResult(catalogs: normalized, failures: failures)
    }

    func discoverFirstPages(force: Bool) async -> [TMDBSearchResult] {
        let catalogIDs: Set<String> = [
            "trending", "popularMovies", "popularTVShows", "trendingAnime", "popularAnime"
        ]
        let catalogs = await discoverHomeCatalogs(catalogIDs: catalogIDs)
        return catalogs.values.flatMap { $0 }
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
            // Some verified anime catalogues (notably Anime DBS) use a provider
            // URL as their record ID and have no TMDB mapping. Do not silently
            // discard those server-verified records. Give them a deterministic
            // positive local identity; the AniList/MAL seed remains authoritative
            // for anime detail and metadata lookups.
            func stableAnimeID(_ value: String) -> Int {
                var hash: UInt64 = 14695981039346656037
                for byte in value.utf8 {
                    hash = (hash ^ UInt64(byte)) &* 1099511628211
                }
                let identifier = Int(hash & UInt64(Int.max))
                return identifier > 0 ? identifier : 1
            }
            let providerIdentifier = string("providerURL", "provider_url", "flixLatamURL", "flixlatamURL")
                ?? (row["id"] as? String)
            let animeIdentity = identityRow?["anilistId"] as? Int
                ?? identityRow?["malId"] as? Int
            let id = rawID.flatMap { $0 > 0 ? $0 : nil }
                ?? (isAnime ? stableAnimeID(animeIdentity.map { "anime-identity:\($0)" } ?? providerIdentifier.map { "anime-provider:\($0)" } ?? "anime-title:\((string("title", "name") ?? "unknown").lowercased())") : nil)
            guard let id, id > 0 else { return nil }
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
