import Foundation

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
    var serverOwnsCatalogues: Bool { manifest?.serverOwnedCatalogues == true && manifest?.clientCatalogueFallback == false }

    func search(query: String, mediaTypes: [String]) async -> [TMDBSearchResult] {
        lastSearchSucceeded = false
        guard !mediaTypes.isEmpty else {
            lastSearchSucceeded = true
            return []
        }
        await refreshManifestIfNeeded()
        guard manifest != nil else { return [] }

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

        lastSearchSucceeded = responses.count == uniqueTypes.count && responses.allSatisfy { $0.0 }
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
                        catalogSource: combinedSource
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
        guard manifest != nil else { return nil }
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
            let selected = MyDubListDubFilter.shared.selectedLanguages
            let audioLanguages = defaults.bool(forKey: "catalogRequireEnglishSpanishAudio") ? selected.compactMap { value -> String? in
                let normalized = value.lowercased()
                if normalized == "en" || normalized.contains("english") { return "en" }
                if normalized == "es" || normalized.contains("spanish") || normalized.contains("latino")
                    || normalized.contains("castellano") { return "es" }
                return nil
            } : []

            func minimumYear(_ key: String) -> Int? { defaults.bool(forKey: key) ? 1994 : nil }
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
            var years: [String: Int] = [:]
            if let year = minimumYear("catalogHidePre1994Movies") { years["movie"] = year }
            if let year = minimumYear("catalogHidePre1994TVShows") { years["series"] = year }
            if let year = minimumYear("catalogHidePre1994Anime") { years["anime"] = year }
            if !years.isEmpty { preferences["minimumReleaseYearByMediaType"] = years }
            var originalLanguages: [String: [String]] = [:]
            for (mediaType, key) in [("movie", "catalogOriginalLanguagesMovies"), ("series", "catalogOriginalLanguagesTVShows"), ("anime", "catalogOriginalLanguagesAnime")] {
                let values = (defaults.array(forKey: key) as? [String] ?? []).map { $0.lowercased() }.filter { $0.range(of: "^[a-z]{2,3}$", options: .regularExpression) != nil }
                if !values.isEmpty { originalLanguages[mediaType] = values }
            }
            if !originalLanguages.isEmpty { preferences["originalLanguagesByMediaType"] = originalLanguages }
            if defaults.bool(forKey: "catalogHideUnder20MinuteContent") {
                preferences["minimumRuntimeMinutesByMediaType"] = ["anime": 20]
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
            guard let id = rawID, id > 0 else { return nil }
            let rawType = string("mediaType", "media_type") ?? requestedMediaType
            let identityRow = (row["animeIdentitySeed"] as? [String: Any]) ?? (row["anime_identity_seed"] as? [String: Any])
            let format = identityRow?["format"] as? String
            let isAnime = requestedMediaType == "anime" || rawType == "anime" || (row["isAnime"] as? Bool == true) || identityRow != nil
            let mediaType = rawType == "movie" || format?.uppercased() == "MOVIE" ? "movie" : "tv"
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
                catalogSource: source
            )
        }
    }
}
