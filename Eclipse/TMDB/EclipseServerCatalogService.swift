import Foundation

struct EclipseServerSearchResponse {
    let results: [TMDBSearchResult]
    let succeeded: Bool
    let isPartial: Bool
    let warnings: [String]
    let failedMediaTypes: [String]
}

struct EclipseServerBrowseResponse {
    let results: [TMDBSearchResult]
    let hasMore: Bool
    let isPartial: Bool
    let warnings: [String]
}

private struct MyDubListWorkerAnimeResponse: Decodable {
    let results: [TMDBSearchResult]
    let hasMore: Bool
    let providerPage: Int
    let providerOffset: Int
}

actor EclipseServerCatalogService {
    static let shared = EclipseServerCatalogService()

    // Retained only for non-catalogue metadata proxies (AniList, Fanart and TVMaze).
    static let providerBaseURL = URL(string: "https://catalogue-api-production-2d437ab5.up.railway.app")!
    private let baseURL = EclipseServerCatalogService.providerBaseURL
    private var lastSearchSucceeded = false
    private var animeWorkerCursors: [String: (providerPage: Int, providerOffset: Int)] = [:]

    private init() {}

    var lastRequestSucceeded: Bool { lastSearchSucceeded }
    func search(query: String, mediaTypes: [String]) async -> EclipseServerSearchResponse {
        lastSearchSucceeded = false
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let uniqueTypes = Array(Set(mediaTypes))
            .filter { ["movie", "series", "anime"].contains($0) }
            .sorted()
        guard !uniqueTypes.isEmpty, !query.isEmpty else {
            lastSearchSucceeded = true
            return EclipseServerSearchResponse(
                results: [], succeeded: true, isPartial: false,
                warnings: [], failedMediaTypes: []
            )
        }

        // TMDB multi-search indexes movies and series together. Query it once
        // instead of repeating nearly identical movie/TV searches and searching
        // TV a third time for anime. AniList qualifies the fetched TV candidates
        // in one batch request.
        let wantsMovies = uniqueTypes.contains("movie")
        let wantsSeries = uniqueTypes.contains("series")
        let wantsAnime = uniqueTypes.contains("anime")
        var results: [TMDBSearchResult] = []
        var failedMediaTypes: [String] = []
        var warnings: [String] = []

        let tmdbResults: [TMDBSearchResult]
        do {
            tmdbResults = try await TMDBService.shared.searchMulti(query: query, maxPages: 1)
        } catch {
            Logger.shared.log(
                "TMDB multi-search failed queryBytes=\(query.utf8.count): \(error.localizedDescription)",
                type: "Catalog"
            )
            let failed = uniqueTypes
            lastSearchSucceeded = false
            return EclipseServerSearchResponse(
                results: [], succeeded: false, isPartial: false,
                warnings: failed.map { "search_failed:\($0)" },
                failedMediaTypes: failed
            )
        }

        let movieResults = tmdbResults.filter { $0.mediaType.lowercased() == "movie" }
        let tvResults = tmdbResults.filter { $0.mediaType.lowercased() == "tv" }
        if wantsMovies { results.append(contentsOf: movieResults) }
        if wantsSeries { results.append(contentsOf: tvResults) }

        if wantsAnime {
            // Use the last verified MyDubList snapshot immediately. A cold
            // refresh runs in the background while AniList resolves identities;
            // it must not hold the search result grid open for a second request.
            let hasSnapshot = MyDubListDubFilter.shared.prepareCachedSnapshot()
            if !hasSnapshot {
                Task(priority: .utility) {
                    _ = await MyDubListDubFilter.shared.refresh()
                }
            }
            let identities = await AniListService.shared.searchAnimeIdentities(
                titles: tvResults.map(\.displayTitle)
            )
            let animeCandidates = tvResults.enumerated().compactMap { index, candidate -> TMDBSearchResult? in
                guard index < identities.count, let seed = identities[index] else { return nil }
                return candidate.withAnimeHint(true).withAnimeIdentitySeed(seed)
            }
            let snapshotReady = hasSnapshot || MyDubListDubFilter.shared.isReadyForCurrentSelection()
            if snapshotReady {
                results.append(contentsOf: animeCandidates.filter {
                    MyDubListDubFilter.shared.shouldInclude($0)
                })
            } else {
                // Unknown dub status is not a negative result. Show the
                // provider-matched candidates for this cold search and let the
                // completed snapshot qualify subsequent requests.
                results.append(contentsOf: animeCandidates)
                warnings.append("search_partial:anime_dub_eligibility_unknown")
            }
        }

        var unique: [String: TMDBSearchResult] = [:]
        for result in results {
            if let existing = unique[result.stableIdentity] {
                if result.popularity > existing.popularity {
                    unique[result.stableIdentity] = result
                }
            } else {
                unique[result.stableIdentity] = result
            }
        }
        let succeeded = failedMediaTypes.isEmpty
        lastSearchSucceeded = succeeded
        return EclipseServerSearchResponse(
            results: unique.values.sorted { $0.popularity > $1.popularity },
            succeeded: succeeded,
            isPartial: !failedMediaTypes.isEmpty || !warnings.isEmpty,
            warnings: warnings,
            failedMediaTypes: failedMediaTypes.sorted()
        )
    }

    private func fetchAnimeBrowsePage(
        filters: [String: Any],
        page: Int
    ) async -> EclipseServerBrowseResponse? {
        let defaults = ProfileSettingsStore.active
        func strings(_ value: Any?) -> [String] {
            (value as? [String] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        func boolSetting(_ key: String, default defaultValue: Bool) -> Bool {
            defaults.object(forKey: key) as? Bool ?? defaultValue
        }
        func firstNumber(_ keys: [String], fallback: Double) -> Double {
            for key in keys {
                if let value = filters[key] as? NSNumber { return value.doubleValue }
            }
            return fallback
        }
        let selectedKeys = strings(filters["selectedGenreKeys"])
        let excludedKeys = strings(filters["excludedGenreKeys"])
        let includeGenres = strings(filters["animeGenres"]).isEmpty
            ? selectedKeys.filter { !$0.lowercased().hasPrefix("keyword-") }
            : strings(filters["animeGenres"])
        let includeTags = strings(filters["animeKeywords"]).isEmpty
            ? selectedKeys.filter { $0.lowercased().hasPrefix("keyword-") }
                .map { String($0.dropFirst("keyword-".count)) }
            : strings(filters["animeKeywords"])
        let excludeGenres = strings(filters["excludedAnimeGenres"]).isEmpty
            ? excludedKeys.filter { !$0.lowercased().hasPrefix("keyword-") }
            : strings(filters["excludedAnimeGenres"])
        let excludeTags = strings(filters["excludedAnimeKeywords"]).isEmpty
            ? excludedKeys.filter { $0.lowercased().hasPrefix("keyword-") }
                .map { String($0.dropFirst("keyword-".count)) }
            : strings(filters["excludedAnimeKeywords"])
        func keywordMode(_ name: String) -> String {
            if includeTags.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                return "include"
            }
            if excludeTags.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                return "exclude"
            }
            return "any"
        }
        let minimumScore = Int(ceil(max(0, min(10, firstNumber(
            ["voteAverageGte", "minimumRating"], fallback: 6
        ))) * 10))
        let requestedFormats = strings(filters["formats"]).map { $0.uppercased() }
        let includeAnimeMovies = filters["includeMovies"] as? Bool ?? false
        let excludeAnimeMovies = (filters["excludeAnimeMovies"] as? Bool)
            ?? (filters["hideAnimeMovies"] as? Bool)
            ?? !includeAnimeMovies
        let upcomingOnly = (filters["upcomingOnly"] as? Bool)
            ?? (filters["showsUpcomingOnly"] as? Bool) ?? false
        let sortRaw = (filters["animeSort"] as? String ?? filters["sortBy"] as? String ?? "")
            .lowercased()
        let sort: String
        if sortRaw.contains("score") || sortRaw.contains("rating") { sort = "SCORE_DESC" }
        else if sortRaw == "start_date" || sortRaw.contains("oldest") { sort = "START_DATE" }
        else if sortRaw.contains("date") || sortRaw.contains("newest") { sort = "START_DATE_DESC" }
        else if sortRaw.contains("title") { sort = "TITLE_ROMAJI" }
        else { sort = "POPULARITY_DESC" }

        let minimumRuntimeMinutes = max(
            0,
            (filters["minimumRuntimeMinutes"] as? NSNumber)?.intValue
                ?? (boolSetting("catalogHideUnder20MinuteContent", default: true) ? 20 : 0)
        )
        var requestBody: [String: Any] = [
            "minimumRuntime": minimumRuntimeMinutes >= 20,
            "minimumRuntimeMinutes": minimumRuntimeMinutes,
            "maximumRuntimeMinutes": filters["maximumRuntimeMinutes"] as? Int ?? 0,
            "minimumVoteCount": filters["minimumVoteCount"] as? Int ?? 1,
            "minimumYear": max(1994, filters["minimumReleaseYear"] as? Int ?? 1994),
            "minimumScore": minimumScore,
            "minimumAge": 13,
            "hideAllAges": true,
            "hideBelowPG13": true,
            "hideHentai": boolSetting("catalogHideHentai", default: true),
            "hideYuri": boolSetting("catalogHideYuri", default: true),
            "hideYaoi": boolSetting("catalogHideYaoi", default: true),
            "hideUnwantedCategories": true,
            "hideSpecialsAndOVAs": boolSetting("catalogHideAnimeSpecialsAndOVAs", default: true),
            "hideUnreleased": upcomingOnly ? false : ((filters["hideUnreleased"] as? Bool)
                ?? boolSetting("catalogHideUnreleasedAnime", default: true)),
            "upcomingOnly": upcomingOnly,
            "harem": keywordMode("Harem"),
            "isekai": keywordMode("Isekai"),
            "includeGenres": includeGenres,
            "includeTags": includeTags,
            "excludeGenres": excludeGenres,
            "excludeTags": excludeTags,
            "includeYears": filters["selectedYears"] as? [Int] ?? [],
            "excludeYears": filters["excludedYears"] as? [Int] ?? [],
            "originCountries": strings(filters["originCountries"]).isEmpty
                ? strings(filters["selectedCountryCodes"]) : strings(filters["originCountries"]),
            "formats": requestedFormats,
            "includeMovies": includeAnimeMovies,
            "excludeMovies": excludeAnimeMovies,
            "statuses": upcomingOnly ? ["NOT_YET_RELEASED"] : strings(filters["statuses"]),
            "sort": sort
        ]
        if let maximumYear = filters["maximumReleaseYear"] as? Int {
            requestBody["maximumYear"] = maximumYear
        }

        guard let signatureData = try? JSONSerialization.data(
            withJSONObject: requestBody,
            options: [.sortedKeys]
        ) else { return nil }
        let signature = signatureData.base64EncodedString()
        let cursor = page <= 1
            ? (providerPage: 1, providerOffset: 0)
            : (animeWorkerCursors[signature] ?? (providerPage: 1, providerOffset: 0))
        requestBody["providerPage"] = cursor.providerPage
        requestBody["providerOffset"] = cursor.providerOffset

        guard let url = URL(string: "https://mydublist-eclipse.yana-stoya8.workers.dev/api/eclipse/anime") else {
            return nil
        }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Eclipse/1.0", forHTTPHeaderField: "User-Agent")
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                Logger.shared.log("MyDubList anime Worker failed HTTP \(status)", type: "Catalog")
                return nil
            }
            let decoded = try JSONDecoder().decode(MyDubListWorkerAnimeResponse.self, from: data)
            animeWorkerCursors[signature] = (
                providerPage: decoded.providerPage,
                providerOffset: decoded.providerOffset
            )
            return EclipseServerBrowseResponse(
                results: decoded.results,
                hasMore: decoded.hasMore,
                isPartial: false,
                warnings: []
            )
        } catch {
            Logger.shared.log("MyDubList anime Worker request failed: \(error.localizedDescription)", type: "Catalog")
            return nil
        }
    }

    func browse(mediaType: String, page: Int, filters: [String: Any]) async -> EclipseServerBrowseResponse? {
        let normalizedType = mediaType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalizedType {
        case "anime":
            // BrowseFilterPreferences is profile-scoped. Merge it with the live
            // screen request so changed controls are sent immediately while
            // persisted choices remain active when the screen omits a field.
            var animeFilters = filters
            let savedAnimeFilters: [String: Any] = await MainActor.run {
                guard let saved = BrowseFilterPreferences.load(profile: ProfileManager.shared.activeProfileID),
                      let data = try? JSONEncoder().encode(saved),
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let configurations = root["configurationsByMediaType"] as? [String: Any] else {
                    return [:]
                }
                return (configurations["anime"] ?? configurations["Anime"]) as? [String: Any] ?? [:]
            }
            // Genre preferences have several legacy/current representations.
            // If the live screen supplies any one of them, treat that as the
            // complete current selection and do not back-fill sibling fields
            // from saved preferences (which could resurrect stale genres).
            let liveIncludeGenreKeys: Set<String> = [
                "selectedGenreKeys", "animeGenres", "animeKeywords"
            ]
            let liveExcludeGenreKeys: Set<String> = [
                "excludedGenreKeys", "excludedAnimeGenres", "excludedAnimeKeywords"
            ]
            let hasLiveIncludeGenres = liveIncludeGenreKeys.contains { animeFilters[$0] != nil }
            let hasLiveExcludeGenres = liveExcludeGenreKeys.contains { animeFilters[$0] != nil }
            for (key, value) in savedAnimeFilters {
                if animeFilters[key] != nil { continue }
                if hasLiveIncludeGenres && liveIncludeGenreKeys.contains(key) { continue }
                if hasLiveExcludeGenres && liveExcludeGenreKeys.contains(key) { continue }
                animeFilters[key] = value
            }
            let selectedGenreKeys = animeFilters["selectedGenreKeys"] as? [String] ?? []
            let excludedGenreKeys = animeFilters["excludedGenreKeys"] as? [String] ?? []
            if animeFilters["animeGenres"] == nil {
                animeFilters["animeGenres"] = selectedGenreKeys.filter { !$0.lowercased().hasPrefix("keyword-") }
            }
            if animeFilters["animeKeywords"] == nil {
                animeFilters["animeKeywords"] = selectedGenreKeys
                    .filter { $0.lowercased().hasPrefix("keyword-") }
                    .map { String($0.dropFirst("keyword-".count)) }
            }
            if animeFilters["excludedAnimeGenres"] == nil {
                animeFilters["excludedAnimeGenres"] = excludedGenreKeys.filter { !$0.lowercased().hasPrefix("keyword-") }
            }
            if animeFilters["excludedAnimeKeywords"] == nil {
                animeFilters["excludedAnimeKeywords"] = excludedGenreKeys
                    .filter { $0.lowercased().hasPrefix("keyword-") }
                    .map { String($0.dropFirst("keyword-".count)) }
            }
            if animeFilters["originCountries"] == nil {
                animeFilters["originCountries"] = animeFilters["selectedCountryCodes"]
            }
            if animeFilters["minimumRating"] == nil {
                animeFilters["minimumRating"] = animeFilters["voteAverageGte"]
            }
            if animeFilters["browseAgeRating"] == nil {
                animeFilters["browseAgeRating"] = animeFilters["ageRatingRawValue"]
            }
            if animeFilters["upcomingOnly"] == nil {
                animeFilters["upcomingOnly"] = animeFilters["showsUpcomingOnly"]
            }
            if animeFilters["animeSort"] == nil {
                animeFilters["animeSort"] = animeFilters["sortRawValue"] ?? animeFilters["sortBy"]
            }
            if animeFilters["minimumReleaseYear"] == nil { animeFilters["minimumReleaseYear"] = 1994 }

            guard let pageResult = await fetchAnimeBrowsePage(filters: animeFilters, page: page) else {
                lastSearchSucceeded = false
                return EclipseServerBrowseResponse(
                    results: [], hasMore: false, isPartial: true,
                    warnings: ["mydublist_anime_worker_unavailable"]
                )
            }
            var eligible = pageResult.results

            // All catalogue eligibility decisions (dub language, genre/theme,
            // year, score, runtime, content exclusions, official production and
            // TMDB PG-13+ certification) are already applied by the Worker.
            // Keep artwork/detail enrichment asynchronous so it cannot delay
            // the 30-result browse response.
            for result in eligible.prefix(6) {
                Task(priority: .utility) {
                    _ = await TMDBService.shared.getEnglishFullHDTitlePoster(
                        id: result.id, mediaType: result.isMovie ? "movie" : "tv"
                    )
                    if result.isMovie {
                        guard let detail = try? await TMDBService.shared.getMovieDetails(id: result.id) else { return }
                        async let logo = FanartTVLogoService.shared.logoURL(imdbID: detail.imdbId)
                        async let hero = FanartTVLogoService.shared.backgroundURL(
                            imdbID: detail.imdbId, tvdbID: nil, tmdbID: result.id, isMovie: true
                        )
                        _ = await (logo, hero)
                    } else {
                        guard let detail = try? await TMDBService.shared.getTVShowWithSeasons(id: result.id) else { return }
                        async let logo = FanartTVLogoService.shared.logoURL(
                            imdbID: detail.externalIds?.imdbId, tvdbID: detail.externalIds?.tvdbId
                        )
                        async let hero = FanartTVLogoService.shared.backgroundURL(
                            imdbID: detail.externalIds?.imdbId, tvdbID: detail.externalIds?.tvdbId,
                            tmdbID: result.id, isMovie: false
                        )
                        async let credits = TMDBService.shared.getTVCredits(id: result.id)
                        async let englishImages = TMDBService.shared.getTVShowImages(id: result.id, preferredLanguage: "en")
                        async let spanishImages = TMDBService.shared.getTVShowImages(id: result.id, preferredLanguage: "es")
                        _ = try? await (logo, hero, credits, englishImages, spanishImages)
                        if let firstSeason = detail.seasons
                            .filter({ $0.seasonNumber > 0 })
                            .sorted(by: { $0.seasonNumber < $1.seasonNumber })
                            .first {
                            _ = try? await TMDBService.shared.getSeasonDetails(
                                tvShowId: result.id, seasonNumber: firstSeason.seasonNumber
                            )
                        }
                    }
                }
            }

            // AniMap identity seeds are returned by the Worker. Keep the
            // existing season/episode mapping path, but do not re-run catalogue
            // filtering in the app.
            lastSearchSucceeded = true
            return EclipseServerBrowseResponse(
                results: eligible, hasMore: pageResult.hasMore,
                isPartial: false, warnings: []
            )
        case "series", "tv":
            var tvFilters = filters
            let savedTVFilters: [String: Any] = await MainActor.run {
                guard let saved = BrowseFilterPreferences.load(profile: ProfileManager.shared.activeProfileID),
                      let data = try? JSONEncoder().encode(saved),
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let configurations = root["configurationsByMediaType"] as? [String: Any] else {
                    return [:]
                }
                return configurations["series"] as? [String: Any] ?? [:]
            }
            for (key, value) in savedTVFilters {
                // Preserve an explicit empty live selection; only omitted
                // request fields inherit the saved profile preference.
                if tvFilters[key] == nil { tvFilters[key] = value }
            }
            if tvFilters["genreIds"] == nil {
                tvFilters["genreIds"] = tvFilters["selectedGenreIDs"] ?? tvFilters["selectedGenreIds"]
            }
            if tvFilters["originCountries"] == nil {
                tvFilters["originCountries"] = tvFilters["selectedCountryCodes"]
            }
            if tvFilters["minimumRating"] == nil {
                tvFilters["minimumRating"] = tvFilters["voteAverageGte"] ?? tvFilters["minimumStars"]
            }
            if tvFilters["sortBy"] == nil {
                tvFilters["sortBy"] = tvFilters["sortRawValue"]
            }
            if tvFilters["minimumReleaseYear"] == nil { tvFilters["minimumReleaseYear"] = 1994 }
            return await browseUpcomingFromTMDB(mediaType: "series", page: page, filters: tvFilters)
        case "movie":
            var movieFilters = filters
            let savedMovieFilters: [String: Any] = await MainActor.run {
                guard let saved = BrowseFilterPreferences.load(profile: ProfileManager.shared.activeProfileID),
                      let data = try? JSONEncoder().encode(saved),
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let configurations = root["configurationsByMediaType"] as? [String: Any] else {
                    return [:]
                }
                return configurations["movie"] as? [String: Any] ?? [:]
            }
            for (key, value) in savedMovieFilters {
                // Preserve an explicit empty live selection; only omitted
                // request fields inherit the saved profile preference.
                if movieFilters[key] == nil { movieFilters[key] = value }
            }
            // Translate the saved BrowseFilterPreferences shape into the
            // TMDB in-app filter contract used for normal and Upcoming movies.
            if movieFilters["includedGenreNames"] == nil {
                movieFilters["includedGenreNames"] = movieFilters["selectedGenreKeys"]
            }
            if movieFilters["excludedGenreNames"] == nil {
                movieFilters["excludedGenreNames"] = movieFilters["excludedGenreKeys"]
            }
            if movieFilters["originCountries"] == nil {
                movieFilters["originCountries"] = movieFilters["selectedCountryCodes"]
            }
            if movieFilters["browseAgeRating"] == nil {
                movieFilters["browseAgeRating"] = movieFilters["ageRatingRawValue"]
            }
            if movieFilters["voteAverageGte"] == nil {
                movieFilters["voteAverageGte"] = movieFilters["minimumRating"]
            }
            if movieFilters["sortBy"] == nil {
                movieFilters["sortBy"] = movieFilters["sortRawValue"]
            }
            return await browseUpcomingFromTMDB(mediaType: "movie", page: page, filters: movieFilters)
        default:
            lastSearchSucceeded = false
            Logger.shared.log("Unsupported local catalogue media type: \(mediaType)", type: "Catalog")
            return nil
        }
    }

    private func browseUpcomingFromTMDB(
        mediaType: String,
        page: Int,
        filters: [String: Any]
    ) async -> EclipseServerBrowseResponse? {
        do {
            let isMovie = mediaType == "movie"
            let isAnime = mediaType == "anime"
            let isUpcoming = filters["upcomingOnly"] as? Bool == true
            let minimumVoteAverage = max(
                0.0,
                (filters["minimumRating"] as? NSNumber)?.doubleValue
                    ?? (filters["voteAverageGte"] as? NSNumber)?.doubleValue
                    ?? 6.0
            )
            let minimumVoteCount = max(
                0,
                (filters["minimumVoteCount"] as? NSNumber)?.intValue ?? 1
            )
            let defaults = ProfileSettingsStore.active
            let minimumRuntime = max(
                0,
                (filters["minimumRuntimeMinutes"] as? NSNumber)?.intValue
                    ?? (defaults.bool(forKey: "catalogHideUnder20MinuteContent") ? 20 : 0)
            )
            let maximumRuntime = (filters["maximumRuntimeMinutes"] as? NSNumber)?.intValue
            let excludedCountries = (filters["excludedCountries"] as? [String])
                ?? (filters["excludedCountryCodes"] as? [String]) ?? []
            let requestedCertification = filters["browseAgeRating"] as? String
                ?? filters["ageRatingRawValue"] as? String
            let normalizedCertification = requestedCertification?.uppercased()
            let defaultCertification = isMovie ? "PG-13" : "TV-14"
            let certificationLimit: String = {
                if let value = normalizedCertification,
                   ["G", "PG", "PG-13", "R", "NC-17", "TV-Y", "TV-Y7", "TV-G", "TV-PG", "TV-14", "TV-MA"].contains(value) {
                    return value
                }
                return defaultCertification
            }()
            // Convert the Browse screen's name-based selections into TMDB
            // discover IDs before making the request. Keeping these as local
            // title-text checks caused excluded genres/keywords to be returned
            // by TMDB and only discarded after the page had already arrived.
            let genreIDByName: [String: Int] = [
                "action": 28, "adventure": 12, "animation": 16, "comedy": 35,
                "crime": 80, "documentary": 99, "drama": 18, "family": 10751,
                "fantasy": 14, "history": 36, "horror": 27, "music": 10402,
                "mystery": 9648, "romance": 10749, "science fiction": 878,
                "sci-fi": 878, "tv movie": 10770, "thriller": 53, "war": 10752,
                "western": 37, "action & adventure": 10759, "kids": 10762,
                "news": 10763, "reality": 10764, "sci-fi & fantasy": 10765,
                "soap": 10766, "talk": 10767, "war & politics": 10768
            ]
            func normalizedFilterName(_ value: String) -> String {
                value.trimmingCharacters(in: .whitespacesAndNewlines)
                    .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                    .lowercased()
            }
            func resolvedGenreID(_ value: String) -> Int? {
                let key = normalizedFilterName(value)
                if let id = genreIDByName[key] { return id }
                let components = key.split(separator: "-")
                if components.count >= 2,
                   ["genre", "tmdb", "id"].contains(String(components[components.count - 2])),
                   let id = Int(components.last ?? ""),
                   id > 0 {
                    return id
                }
                return nil
            }
            let includedGenreNames = (filters["includedGenreNames"] as? [String])
                ?? (filters["selectedGenreKeys"] as? [String] ?? [])
            let excludedGenreNames = (filters["excludedGenreNames"] as? [String])
                ?? (filters["excludedGenreKeys"] as? [String] ?? [])
            let tmdbIncludedGenreIDs = Set(
                ((filters["genreIds"] as? [Int]) ?? (filters["selectedGenreIDs"] as? [Int]) ?? [])
                    + includedGenreNames.compactMap(resolvedGenreID)
            ).sorted()
            let tmdbExcludedGenreIDs = Set(
                ((filters["excludedGenreIds"] as? [Int]) ?? [])
                    + excludedGenreNames.compactMap(resolvedGenreID)
            ).sorted()
            let keywordNames = (filters["keywordNames"] as? [String]) ?? []
            let excludedKeywordNames = (filters["excludedKeywordNames"] as? [String]) ?? []
            let keywordIDMap = await TMDBService.shared.keywordIDs(
                for: keywordNames + excludedKeywordNames
            )
            let tmdbKeywordIDs = keywordNames.compactMap { keywordIDMap[$0] }
            let tmdbExcludedKeywordIDs = excludedKeywordNames.compactMap { keywordIDMap[$0] }

            let resultsFromTMDB: [TMDBSearchResult]
            var tmdbDateFormatter = DateFormatter()
            tmdbDateFormatter.locale = Locale(identifier: "en_US_POSIX")
            tmdbDateFormatter.calendar = Calendar(identifier: .gregorian)
            tmdbDateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
            tmdbDateFormatter.dateFormat = "yyyy-MM-dd"
            let tmdbToday = tmdbDateFormatter.string(from: Date())
            if isMovie {
                if filters["upcomingOnly"] as? Bool == true {
                    let response = try await TMDBService.shared.discoverMedia(
                        mediaType: "movie",
                        genreIds: tmdbIncludedGenreIDs,
                        requiredGenreIds: (filters["requiredGenreIds"] as? [Int]) ?? [],
                        excludedGenreIds: tmdbExcludedGenreIDs,
                        keywordIds: tmdbKeywordIDs,
                        excludedKeywordIds: tmdbExcludedKeywordIDs,
                        year: (filters["selectedYears"] as? [Int])?.count == 1 ? (filters["selectedYears"] as? [Int])?.first : nil,
                        dateGte: tmdbToday,
                        originCountries: (filters["originCountries"] as? [String]) ?? [],
                        excludedOriginCountries: excludedCountries,
                        minimumRuntimeMinutes: max(1, minimumRuntime),
                        maximumRuntimeMinutes: maximumRuntime,
                        certificationCountry: "US",
                        certificationLte: certificationLimit,
                        sortBy: filters["sortBy"] as? String ?? "primary_release_date.asc",
                        minimumVoteCount: nil,
                        voteAverageGte: nil,
                        page: page
                    )
                    resultsFromTMDB = response.results
                } else {
                    let sort = filters["sortBy"] as? String ?? "popularity.desc"
                    let response = try await TMDBService.shared.discoverMedia(
                        mediaType: "movie",
                        genreIds: tmdbIncludedGenreIDs,
                        requiredGenreIds: (filters["requiredGenreIds"] as? [Int]) ?? [],
                        excludedGenreIds: tmdbExcludedGenreIDs,
                        keywordIds: tmdbKeywordIDs,
                        excludedKeywordIds: tmdbExcludedKeywordIDs,
                        year: (filters["selectedYears"] as? [Int])?.count == 1 ? (filters["selectedYears"] as? [Int])?.first : nil,
                        dateGte: "1994-01-01",
                        originCountries: (filters["originCountries"] as? [String]) ?? [],
                        excludedOriginCountries: excludedCountries,
                        minimumRuntimeMinutes: max(1, minimumRuntime),
                        maximumRuntimeMinutes: maximumRuntime,
                        certificationCountry: "US",
                        certificationLte: certificationLimit,
                        sortBy: sort,
                        minimumVoteCount: minimumVoteCount,
                        voteAverageGte: minimumVoteAverage,
                        page: page
                    )
                    resultsFromTMDB = response.results
                }
            } else if isUpcoming {
                let response = try await TMDBService.shared.discoverMedia(
                    mediaType: "tv",
                    genreIds: tmdbIncludedGenreIDs,
                    requiredGenreIds: (filters["requiredGenreIds"] as? [Int]) ?? [],
                    excludedGenreIds: tmdbExcludedGenreIDs,
                    keywordIds: tmdbKeywordIDs,
                    excludedKeywordIds: tmdbExcludedKeywordIDs,
                    year: (filters["selectedYears"] as? [Int])?.count == 1 ? (filters["selectedYears"] as? [Int])?.first : nil,
                    dateGte: tmdbToday,
                    originCountries: (filters["originCountries"] as? [String]) ?? [],
                    excludedOriginCountries: excludedCountries,
                    minimumRuntimeMinutes: max(1, minimumRuntime),
                    maximumRuntimeMinutes: maximumRuntime,
                    certificationCountry: "US",
                    certificationLte: certificationLimit,
                    sortBy: filters["sortBy"] as? String ?? "first_air_date.asc",
                    minimumVoteCount: nil,
                    voteAverageGte: nil,
                    page: page
                )
                resultsFromTMDB = response.results
            } else {
                let sort = filters["sortBy"] as? String ?? "popularity.desc"
                let response = try await TMDBService.shared.discoverMedia(
                    mediaType: "tv",
                    genreIds: tmdbIncludedGenreIDs,
                    requiredGenreIds: (filters["requiredGenreIds"] as? [Int]) ?? [],
                    excludedGenreIds: tmdbExcludedGenreIDs,
                    keywordIds: tmdbKeywordIDs,
                    excludedKeywordIds: tmdbExcludedKeywordIDs,
                    year: (filters["selectedYears"] as? [Int])?.count == 1 ? (filters["selectedYears"] as? [Int])?.first : nil,
                    dateGte: "1994-01-01",
                    originCountries: (filters["originCountries"] as? [String]) ?? [],
                    excludedOriginCountries: excludedCountries,
                    minimumRuntimeMinutes: max(1, minimumRuntime),
                    maximumRuntimeMinutes: maximumRuntime,
                    certificationCountry: "US",
                    certificationLte: certificationLimit,
                    sortBy: sort,
                    minimumVoteCount: minimumVoteCount,
                    voteAverageGte: minimumVoteAverage,
                    page: page
                )
                resultsFromTMDB = response.results
            }
            var results = resultsFromTMDB.filter { $0.adult != true }

            // Fetch each result's TMDB detail record so upcoming filtering uses
            // real production, runtime and country metadata instead of guesses
            // from a discovery card. TMDB is the live source for these filters.
            typealias TMDBDetailPolicy = (runtime: Int?, production: [String], countries: [String], year: Int?, originalLanguage: String?, spokenLanguages: [String])
            var detailPolicy: [Int: TMDBDetailPolicy] = [:]
            func fetchDetailPolicy(for result: TMDBSearchResult) async -> (Int, TMDBDetailPolicy?) {
                do {
                    if isMovie {
                        let detail = try await TMDBService.shared.getMovieDetails(id: result.id)
                        let companies = (detail.productionCompanies ?? []).map(\.name)
                        let countries = (detail.productionCountries ?? []).map(\.iso3166_1)
                        let year = Int(String((detail.releaseDate ?? "").prefix(4)))
                        return (result.id, (detail.runtime, companies, countries, year, detail.originalLanguage,
                            detail.spokenLanguages?.map(\.iso6391) ?? []))
                    } else {
                        let detail = try await TMDBService.shared.getTVShowDetails(id: result.id)
                        let companies = ((detail.productionCompanies ?? []) + (detail.networks ?? [])).map(\.name)
                        let countries = detail.originCountry ?? []
                        let year = Int(String((detail.firstAirDate ?? "").prefix(4)))
                        let runtime = detail.episodeRunTime?.filter { $0 > 0 }.min()
                        return (result.id, (runtime, companies, countries, year, detail.originalLanguage,
                            detail.languages ?? []))
                    }
                } catch {
                    return (result.id, nil)
                }
            }
            // Bound detail hydration to avoid flooding TMDB when a page contains
            // 50 results. Cached details are reused across subsequent page visits.
            await withTaskGroup(of: (Int, TMDBDetailPolicy?).self) { group in
                var iterator = results.makeIterator()
                for _ in 0..<min(8, results.count) {
                    if let result = iterator.next() {
                        group.addTask { await fetchDetailPolicy(for: result) }
                    }
                }
                while let (id, value) = await group.next() {
                    if let value { detailPolicy[id] = value }
                    if let next = iterator.next() {
                        group.addTask { await fetchDetailPolicy(for: next) }
                    }
                }
            }

            let genreNamesByTMDBID: [Int: String] = [
                28: "Action", 12: "Adventure", 16: "Animation", 35: "Comedy",
                80: "Crime", 99: "Documentary", 18: "Drama", 10751: "Family",
                14: "Fantasy", 36: "History", 27: "Horror", 10402: "Music",
                9648: "Mystery", 10749: "Romance", 878: "Sci-Fi",
                10770: "TV Movie", 53: "Thriller", 10752: "War", 37: "Western",
                10759: "Action & Adventure", 10762: "Kids", 10763: "News",
                10764: "Reality", 10765: "Sci-Fi & Fantasy", 10766: "Soap",
                10767: "Talk", 10768: "War & Politics"
            ]
            func normalized(_ value: String) -> String {
                value.trimmingCharacters(in: .whitespacesAndNewlines)
                    .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            }
            let includedGenres = isAnime
                ? ((filters["animeGenres"] as? [String]) ?? [])
                : ((filters["includedGenreNames"] as? [String]) ?? [])
            let excludedGenres = isAnime
                ? ((filters["excludedAnimeGenres"] as? [String]) ?? [])
                : ((filters["excludedGenreNames"] as? [String]) ?? [])
            let includedKeywords = isAnime
                ? ((filters["animeKeywords"] as? [String]) ?? [])
                : ((filters["keywordNames"] as? [String]) ?? [])
            let excludedKeywords = isAnime
                ? ((filters["excludedAnimeKeywords"] as? [String]) ?? [])
                : ((filters["excludedKeywordNames"] as? [String]) ?? [])
            let includeGenreKeys = includedGenres.map(normalized).filter { !$0.isEmpty }
            let excludeGenreKeys = excludedGenres.map(normalized).filter { !$0.isEmpty }
            let includeKeywordKeys = includedKeywords.map(normalized).filter { !$0.isEmpty }
            let excludeKeywordKeys = excludedKeywords.map(normalized).filter { !$0.isEmpty }

            let selectedYears = Set((filters["selectedYears"] as? [Int]) ?? [])
            let excludedYears = Set((filters["excludedYears"] as? [Int]) ?? [])
            let minimumYear = max(1994, (filters["minimumReleaseYear"] as? Int) ?? 1994)
            let selectedCountries = Set(((filters["originCountries"] as? [String]) ?? []).map { $0.uppercased() })
            let dateFormatter = DateFormatter()
            dateFormatter.locale = Locale(identifier: "en_US_POSIX")
            dateFormatter.calendar = Calendar(identifier: .gregorian)
            dateFormatter.timeZone = TimeZone.current
            dateFormatter.dateFormat = "yyyy-MM-dd"
            let todayKey = dateFormatter.string(from: Date())
            let runtimeFilterEnabled = ProfileSettingsStore.active.bool(forKey: "catalogHideUnder20MinuteContent")
                || filters["minimumRuntimeMinutes"] != nil
                || filters["maximumRuntimeMinutes"] != nil
            results = results.filter { result in
                let genres = (result.genreIds ?? []).compactMap { genreNamesByTMDBID[$0] }.map(normalized)
                let searchable = normalized([result.displayTitle, result.originalName ?? "", result.overview ?? ""].joined(separator: " "))
                // Anime genre/theme eligibility is decided by MyDubList-S using
                // AniList/MAL taxonomy. Do not re-filter it against TMDB genre IDs
                // or title text here: those taxonomies are not interchangeable.
                if !isAnime {
                    if !includeGenreKeys.isEmpty || !includeKeywordKeys.isEmpty {
                        let genreMatch = includeGenreKeys.contains { key in genres.contains { $0 == key || $0.contains(key) || key.contains($0) } }
                        let keywordMatch = includeKeywordKeys.contains { searchable.contains($0) }
                        if !genreMatch && !keywordMatch { return false }
                    }
                    if excludeGenreKeys.contains(where: { key in genres.contains { $0 == key || $0.contains(key) || key.contains($0) } }) { return false }
                    if excludeKeywordKeys.contains(where: searchable.contains) { return false }
                }

                // Editorial categories are never eligible, regardless of the
                // user's ordinary browse genre selection.
                let blockedGenres = isMovie ? [99, 10402] : [99, 10402, 10763, 10767]
                if (result.genreIds ?? []).contains(where: { blockedGenres.contains($0) }) { return false }
                let editorialText = normalized([result.displayTitle, result.overview ?? ""].joined(separator: " "))
                if ["documentary", "talk show", "musical", "podcast"].contains(where: editorialText.contains) {
                    return false
                }

                guard let detail = detailPolicy[result.id] else { return false }
                // Unreleased titles stay out of ordinary browsing. They appear
                // only when the user explicitly selects the Upcoming filter.
                if !isUpcoming {
                    let releaseDate = isMovie ? result.releaseDate : result.firstAirDate
                    if let releaseDate, releaseDate > todayKey { return false }
                }
                guard let year = detail.year, year >= minimumYear else { return false }
                if !selectedYears.isEmpty && !selectedYears.contains(year) { return false }
                if excludedYears.contains(year) { return false }
                let countries = Set(detail.countries.map { $0.uppercased() })
                if !selectedCountries.isEmpty && selectedCountries.isDisjoint(with: countries) { return false }
                // TMDB detail metadata is mandatory: never return a title whose
                // runtime is absent, even when the user's minimum-runtime toggle
                // is off. Apply configured bounds at TMDB discover and recheck
                // the hydrated detail to reject incomplete or inconsistent rows.
                guard let runtime = detail.runtime, runtime > 0 else { return false }
                if runtimeFilterEnabled {
                    if runtime < minimumRuntime { return false }
                    if let maximumRuntime, runtime > maximumRuntime { return false }
                }
                let hideUnofficial = ProfileSettingsStore.active.bool(forKey: "catalogHideUnofficialContent")
                // Missing production metadata is never eligible, independently
                // of the optional unofficial-producer exclusion preference.
                guard !detail.production.isEmpty else { return false }
                if hideUnofficial && TMDBContentFilter.isUnofficialCreatorContent(
                    title: result.displayTitle,
                    overview: result.overview ?? "",
                    productionCompanies: detail.production
                ) { return false }
                if isAnime {
                    let animeGenreWords = Set(genres.joined(separator: " ")
                        .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
                    let animeTitleText = normalized([result.displayTitle, result.overview ?? ""].joined(separator: " "))
                    if ["hentai", "yaoi", "yaori", "yuri"].contains(where: animeGenreWords.contains)
                        || ["hentai", "yaoi", "yaori", "shounen ai", "shoujo ai", "boys love", "boy love", "girls love", "girl love"]
                            .contains(where: animeTitleText.contains) { return false }
                }
                // Live movie and TV browsing honors the minimum rating and
                // English/Spanish spoken-audio metadata. Upcoming deliberately
                // skips only those two filters; age, year, country, runtime,
                // production and genre preferences above still apply.
                if !isUpcoming {
                    guard let voteAverage = result.voteAverage,
                          voteAverage >= minimumVoteAverage else { return false }
                    let requestedLanguages = (filters["originalLanguages"] as? [String]
                        ?? filters["languageCodes"] as? [String] ?? ["en", "es"])
                        .map { $0.lowercased().split(separator: "-").first.map(String.init) ?? $0.lowercased() }
                    let allowedLanguages = Set(requestedLanguages)
                    // TMDB original_language is not evidence of an English or
                    // Spanish dub. Only explicit spoken-language metadata is
                    // considered here; a native-language value cannot satisfy this gate.
                    let spokenLanguages = Set(detail.spokenLanguages.map { $0.lowercased() })
                    guard !spokenLanguages.isDisjoint(with: allowedLanguages) else { return false }
                }
                return true
            }

            // Upcoming intentionally does not apply star-rating or original-
            // language filters. Every other selected content preference is
            // applied locally to the TMDB detail metadata above.
            await TMDBMaturityRatingStore.shared.resolve(
                results.map { (isMovie: isMovie, id: $0.id) }
            )
            let mediaTypeKey = isMovie ? "movie" : (isAnime ? "anime" : "series")
            let hideAllAges = defaults.bool(forKey: isMovie ? "catalogHideAllAgesMovies" :
                (isAnime ? "catalogHideAllAgesAnime" : "catalogHideAllAgesSeries"))
            let hideBelowMinimum: Bool
            if isMovie {
                hideBelowMinimum = defaults.bool(forKey: "catalogHideBelowPG13Movies")
            } else if isAnime {
                hideBelowMinimum = defaults.bool(forKey: "catalogHideBelowPG13Anime")
            } else {
                hideBelowMinimum = (defaults.object(forKey: "catalogHideBelowTV14Shows") as? Bool) ?? true
            }
            let minimum: MaturityRating? = hideBelowMinimum
                ? (isAnime || isMovie ? .teen : .age14) : nil
            let selectedAgeRaw = BrowseFilterPreferences.load(
                profile: ProfileManager.shared.activeProfileID
            )?.configurationsByMediaType[mediaTypeKey]?.ageRatingRawValue
            let requestedAgeRaw = filters["browseAgeRating"] as? String ?? selectedAgeRaw
            let selectedAge = BrowseAgeRating(rawValue: requestedAgeRaw ?? "") ?? .all
            results = results.filter { result in
                // A missing TMDB certification is not a safe rating: the
                // discover request asks TMDB for a certified title and the
                // detail-rating cache must independently confirm it.
                guard let rating = TMDBMaturityRatingStore.shared.rating(
                    isMovie: isMovie, id: result.id
                ), rating != .unknown else { return false }
                if hideAllAges && rating == .general { return false }
                if let minimum, rating < minimum { return false }
                return BrowsePendingAgeRatingPolicy.shouldInclude(
                    rating: rating, isAdult: result.adult == true, selected: selectedAge
                )
            }

            // Resolve English-titled poster artwork for the first visible live TMDB cards.
            await withTaskGroup(of: (Int, String?).self) { group in
                for (index, result) in results.prefix(6).enumerated() {
                    group.addTask {
                        let poster = await TMDBService.shared.getEnglishFullHDTitlePoster(
                            id: result.id, mediaType: isMovie ? "movie" : "tv"
                        )
                        return (index, poster?.url)
                    }
                }
                for await (index, posterURL) in group {
                    if let posterURL { results[index] = results[index].withFanartTVPosterURL(posterURL) }
                }
            }

            // Prewarm TMDB detail and Fanart hero/logo caches for visible cards.
            // This keeps navigation fast without introducing a separate catalogue DB.
            for result in results.prefix(6) {
                Task(priority: .utility) {
                    if isMovie {
                        guard let detail = try? await TMDBService.shared.getMovieDetails(id: result.id) else { return }
                        async let logo = FanartTVLogoService.shared.logoURL(imdbID: detail.imdbId)
                        async let hero = FanartTVLogoService.shared.backgroundURL(
                            imdbID: detail.imdbId, tvdbID: nil, tmdbID: result.id, isMovie: true
                        )
                        async let poster = TMDBService.shared.getEnglishFullHDTitlePoster(id: result.id, mediaType: "movie")
                        async let credits = TMDBService.shared.getMovieCredits(id: result.id)
                        async let englishImages = TMDBService.shared.getMovieImages(id: result.id, preferredLanguage: "en")
                        async let spanishImages = TMDBService.shared.getMovieImages(id: result.id, preferredLanguage: "es")
                        _ = try? await (logo, hero, poster, credits, englishImages, spanishImages)
                    } else {
                        guard let detail = try? await TMDBService.shared.getTVShowWithSeasons(id: result.id) else { return }
                        async let logo = FanartTVLogoService.shared.logoURL(
                            imdbID: detail.externalIds?.imdbId, tvdbID: detail.externalIds?.tvdbId
                        )
                        async let hero = FanartTVLogoService.shared.backgroundURL(
                            imdbID: detail.externalIds?.imdbId,
                            tvdbID: detail.externalIds?.tvdbId,
                            tmdbID: result.id,
                            isMovie: false
                        )
                        async let credits = TMDBService.shared.getTVCredits(id: result.id)
                        async let englishImages = TMDBService.shared.getTVShowImages(id: result.id, preferredLanguage: "en")
                        async let spanishImages = TMDBService.shared.getTVShowImages(id: result.id, preferredLanguage: "es")
                        _ = try? await (logo, hero, credits, englishImages, spanishImages)
                        if let firstSeason = detail.seasons
                            .filter({ $0.seasonNumber > 0 })
                            .sorted(by: { $0.seasonNumber < $1.seasonNumber })
                            .first {
                            _ = try? await TMDBService.shared.getSeasonDetails(
                                tvShowId: result.id, seasonNumber: firstSeason.seasonNumber
                            )
                        }
                    }
                }
            }

            lastSearchSucceeded = true
            return EclipseServerBrowseResponse(
                results: results,
                hasMore: resultsFromTMDB.count >= 20,
                isPartial: false,
                warnings: []
            )
        } catch {
            lastSearchSucceeded = false
            Logger.shared.log("TMDB upcoming browse failed for \(mediaType): \(error.localizedDescription)", type: "Catalog")
            return nil
        }
    }

    /// Resolve title-free detail hero artwork directly from TMDB/Fanart.
    func fetchTitlelessArtwork(mediaType: String, id: Int, title: String? = nil, malId: Int? = nil) async -> String? {
        guard ["movie", "series", "anime"].contains(mediaType), id > 0 else { return nil }
        if mediaType == "movie",
           let detail = try? await TMDBService.shared.getMovieDetails(id: id),
           let fanart = await FanartTVLogoService.shared.backgroundURL(imdbID: detail.imdbId, tvdbID: nil, tmdbID: id, isMovie: true) {
            return fanart
        }
        if mediaType == "series" || mediaType == "anime",
           let detail = try? await TMDBService.shared.getTVShowDetails(id: id),
           let fanart = await FanartTVLogoService.shared.backgroundURL(
                imdbID: detail.externalIds?.imdbId,
                tvdbID: detail.externalIds?.tvdbId,
                tmdbID: id,
                isMovie: false
           ) {
            return fanart
        }
        let resolved = await TMDBService.shared.getTitlelessFullHDBackdrop(
            id: id, mediaType: mediaType == "movie" ? "movie" : "tv"
        )
        return resolved?.url
    }

    func fetchFanartProvider(mediaType: String, id: String) async -> Data? {
        guard mediaType == "movie" || mediaType == "tv",
              !id.isEmpty, id.utf8.count <= 32 else { return nil }
        do {
            var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/provider/fanart"))
            request.httpMethod = "POST"
            request.timeoutInterval = 10
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["mediaType": mediaType, "id": id])
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else { return nil }
            return data
        } catch {
            return nil
        }
    }

    func fetchTVMazeProvider(imdbID: String?, tvdbID: Int?) async -> Data? {
        var body: [String: Any] = [:]
        if let imdbID, imdbID.range(of: #"^tt[0-9]{7,12}$"#, options: .regularExpression) != nil {
            body["imdbID"] = imdbID
        } else if let tvdbID, tvdbID > 0 {
            body["tvdbID"] = tvdbID
        } else {
            return nil
        }
        do {
            var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/provider/tvmaze"))
            request.httpMethod = "POST"
            request.timeoutInterval = 12
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else { return nil }
            return data
        } catch {
            return nil
        }
    }

}
