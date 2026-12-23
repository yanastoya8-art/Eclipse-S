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

    // Browse must always reach TMDB-S over the network. A cache-only URLSession
    // policy can surface NSURLErrorCannotLoadFromNetwork (-2000) when no cached
    // response exists, even while the Worker is healthy. Keep this transport
    // isolated from shared URLCache/session configuration.
    private static let tmdbBrowseSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 90
        // A sparse TMDB-S scan can need many bounded Worker continuations.
        // The resource timeout must cover the whole same-page resume loop, not
        // just one HTTP request, or the app abandons a valid page mid-scan.
        configuration.timeoutIntervalForResource = 600
        return URLSession(configuration: configuration)
    }()

    private var lastSearchSucceeded = false
    private var lastBrowseFailure: String?
    private var animeWorkerCursors: [String: (providerPage: Int, providerOffset: Int)] = [:]
    private var searchCache: [String: (expiresAt: Date, response: EclipseServerSearchResponse)] = [:]
    private let searchCacheLifetime: TimeInterval = 180

    private init() {}

    var lastRequestSucceeded: Bool { lastSearchSucceeded }
    var lastBrowseFailureDescription: String? { lastBrowseFailure }
    func search(query: String, mediaTypes: [String]) async -> EclipseServerSearchResponse {
        lastSearchSucceeded = false
        let startedAt = Date.timeIntervalSinceReferenceDate
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let uniqueTypes = Array(Set(mediaTypes))
            .filter { ["movie", "series", "anime"].contains($0) }
            .sorted()
        guard !uniqueTypes.isEmpty, !query.isEmpty else {
            lastSearchSucceeded = true
            return EclipseServerSearchResponse(results: [], succeeded: true, isPartial: false,
                                               warnings: [], failedMediaTypes: [])
        }

        // Include active profile filters in the cache identity so a result
        // accepted under one profile can never leak into another profile.
        let animeFilters = uniqueTypes.contains("anime") ? await savedSearchFilters(for: "anime") : [:]
        let movieFilters = uniqueTypes.contains("movie") ? await savedSearchFilters(for: "movie") : [:]
        let tvFilters = uniqueTypes.contains("series") ? await savedSearchFilters(for: "series") : [:]
        let filterKeyData = try? JSONSerialization.data(withJSONObject: [
            "anime": animeFilters, "movie": movieFilters, "series": tvFilters
        ], options: [.sortedKeys])
        let filterKey = filterKeyData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let searchCacheKey = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            + "|" + uniqueTypes.joined(separator: ",") + "|" + filterKey
        if let cached = searchCache[searchCacheKey], cached.expiresAt > Date() {
            lastSearchSucceeded = cached.response.succeeded
            return cached.response
        }

        let wantsTMDB = uniqueTypes.contains("movie") || uniqueTypes.contains("series")
        let wantsAnime = uniqueTypes.contains("anime")
        func selectedTMDBGenreIDs(_ values: [String]?) -> [Int] {
            let aliases = ["action": 28, "adventure": 12, "animation": 16, "comedy": 35,
                "crime": 80, "documentary": 99, "drama": 18, "family": 10751,
                "fantasy": 14, "history": 36, "horror": 27, "music": 10402,
                "mystery": 9648, "romance": 10749, "science fiction": 878,
                "thriller": 53, "war": 10752, "western": 37,
                "action & adventure": 10759, "kids": 10762, "news": 10763,
                "reality": 10764, "sci-fi & fantasy": 10765, "soap": 10766,
                "talk": 10767, "war & politics": 10768]
            return Array(Set((values ?? []).compactMap { value in
                let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if normalized.hasPrefix("tmdb-") { return Int(normalized.dropFirst(5)) }
                if let id = Int(normalized) { return id }
                return aliases[normalized]
            }))
        }
        let movieIncludeGenres = selectedTMDBGenreIDs(movieFilters["selectedGenreKeys"] as? [String])
        let movieExcludeGenres = selectedTMDBGenreIDs(movieFilters["excludedGenreKeys"] as? [String])
        let tvIncludeGenres = selectedTMDBGenreIDs(tvFilters["selectedGenreKeys"] as? [String])
        let tvExcludeGenres = selectedTMDBGenreIDs(tvFilters["excludedGenreKeys"] as? [String])
        let tmdbTask = Task<Result<[TMDBSearchResult], Error>, Never> {
            guard wantsTMDB else { return .success([]) }
            do {
                guard let url = URL(string: "https://tmdb-filter-s.yana-stoya8.workers.dev/search-title") else {
                    throw URLError(.badURL)
                }
                let requestedTypes = (uniqueTypes.contains("movie") ? ["movie"] : [])
                    + (uniqueTypes.contains("series") ? ["tv"] : [])
                let body: [String: Any] = [
                    "query": query,
                    "mediaTypes": requestedTypes,
                    "filters": [
                        "minimumYear": max(1994, (movieFilters["minimumReleaseYear"] as? Int)
                            ?? (tvFilters["minimumReleaseYear"] as? Int) ?? 1994),
                        "minimumRating": (movieFilters["minimumRating"] as? Double)
                            ?? (tvFilters["minimumRating"] as? Double) ?? 6,
                        "minRuntime": 20,
                        "minAgeRating": 13,
                        "maxAgeRating": 99,
                        "hideAllAges": true,
                        "countryInclude": (movieFilters["originCountries"] as? [String])
                            ?? (tvFilters["originCountries"] as? [String])
                            ?? ["US", "GB", "CA", "AU", "MX", "ES", "AR", "CU"],
                        "countryExclude": (movieFilters["excludedCountries"] as? [String])
                            ?? (tvFilters["excludedCountries"] as? [String]) ?? [],
                        "languageInclude": ["en", "es"],
                        "languageExclude": [],
                        "genreInclude": movieIncludeGenres.isEmpty ? tvIncludeGenres : movieIncludeGenres,
                        "genreExclude": movieExcludeGenres.isEmpty ? tvExcludeGenres : movieExcludeGenres,
                        "yearInclude": (movieFilters["selectedYears"] as? [Int]) ?? (tvFilters["selectedYears"] as? [Int]) ?? [],
                        "yearExclude": (movieFilters["excludedYears"] as? [Int]) ?? (tvFilters["excludedYears"] as? [Int]) ?? []
                    ]
                ]
                let data = try JSONSerialization.data(withJSONObject: body)
                var request = URLRequest(url: url, timeoutInterval: 75)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                request.httpBody = data
                let (responseData, response) = try await Self.tmdbBrowseSession.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw NSError(domain: "TMDBSearchWorker", code: (response as? HTTPURLResponse)?.statusCode ?? -1)
                }
                let payload = try JSONSerialization.jsonObject(with: responseData) as? [String: Any]
                let rows = payload?["results"] as? [[String: Any]] ?? []
                let encoded = try JSONSerialization.data(withJSONObject: rows)
                return .success(try JSONDecoder().decode([TMDBSearchResult].self, from: encoded))
            } catch { return .failure(error) }
        }
        let animeTask = Task<Result<[TMDBSearchResult], Error>, Never> {
            guard wantsAnime else { return .success([]) }
            do {
                guard let url = URL(string: "https://mydublist-eclipse.yana-stoya8.workers.dev/api/eclipse/anime") else {
                    throw URLError(.badURL)
                }
                var body = animeFilters
                body["mode"] = "search"
                body["query"] = query
                let data = try JSONSerialization.data(withJSONObject: body)
                var request = URLRequest(url: url, timeoutInterval: 75)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                request.httpBody = data
                let (responseData, response) = try await Self.tmdbBrowseSession.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw NSError(domain: "MyDubListSearchWorker", code: (response as? HTTPURLResponse)?.statusCode ?? -1)
                }
                let payload = try JSONSerialization.jsonObject(with: responseData) as? [String: Any]
                let rows = payload?["results"] as? [[String: Any]] ?? []
                let encoded = try JSONSerialization.data(withJSONObject: rows)
                return .success(try JSONDecoder().decode([TMDBSearchResult].self, from: encoded))
            } catch { return .failure(error) }
        }

        let (tmdbResult, animeResult) = await (tmdbTask.value, animeTask.value)
        var results: [TMDBSearchResult] = []
        var warnings: [String] = []
        var failedMediaTypes: [String] = []
        switch tmdbResult {
        case .success(let rows): results.append(contentsOf: rows)
        case .failure(let error):
            if uniqueTypes.contains("movie") { failedMediaTypes.append("movie") }
            if uniqueTypes.contains("series") { failedMediaTypes.append("series") }
            warnings.append("tmdb_search_failed")
            Logger.shared.log("TMDB-S title search failed: \(error.localizedDescription)", type: "Catalog")
        }
        switch animeResult {
        case .success(let rows): results.append(contentsOf: rows)
        case .failure(let error):
            failedMediaTypes.append("anime")
            warnings.append("mydublist_search_failed")
            Logger.shared.log("MyDubList-S anime title search failed: \(error.localizedDescription)", type: "Catalog")
        }

        var uniqueByIdentity: [String: TMDBSearchResult] = [:]
        for result in results {
            if let existing = uniqueByIdentity[result.stableIdentity] {
                if (result.isAnime && !existing.isAnime) ||
                    (result.isAnime == existing.isAnime && result.popularity > existing.popularity) {
                    uniqueByIdentity[result.stableIdentity] = result
                }
            } else {
                uniqueByIdentity[result.stableIdentity] = result
            }
        }
        let unique = uniqueByIdentity.values.sorted { $0.popularity > $1.popularity }
        let succeeded = failedMediaTypes.isEmpty
        let response = EclipseServerSearchResponse(
            results: unique, succeeded: succeeded,
            isPartial: !failedMediaTypes.isEmpty,
            warnings: warnings, failedMediaTypes: failedMediaTypes.sorted()
        )
        lastSearchSucceeded = succeeded
        Logger.shared.log(
            "SearchTiming: provider-owned title search completed in \(Int((Date.timeIntervalSinceReferenceDate - startedAt) * 1000))ms; results=\(unique.count); media=\(uniqueTypes.joined(separator: ","))",
            type: "Catalog"
        )
        if succeeded {
            if searchCache.count > 120 {
                searchCache = searchCache.filter { $0.value.expiresAt > Date() }
            }
            searchCache[searchCacheKey] = (Date().addingTimeInterval(searchCacheLifetime), response)
        }
        return response
    }

    private func savedSearchFilters(for mediaType: String) async -> [String: Any] {
        let saved: [String: Any] = await MainActor.run {
            guard let preferences = BrowseFilterPreferences.load(profile: ProfileManager.shared.activeProfileID),
                  let data = try? JSONEncoder().encode(preferences),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let configurations = root["configurationsByMediaType"] as? [String: Any] else { return [:] }
            return (configurations[mediaType] ?? configurations[mediaType.capitalized]) as? [String: Any] ?? [:]
        }
        var filters = saved
        let selected = filters["selectedGenreKeys"] as? [String] ?? []
        let excluded = filters["excludedGenreKeys"] as? [String] ?? []
        if mediaType == "anime" {
            filters["includeGenres"] = filters["animeGenres"] ?? selected.filter { !$0.lowercased().hasPrefix("keyword-") }
            filters["includeTags"] = filters["animeKeywords"] ?? selected.filter { $0.lowercased().hasPrefix("keyword-") }.map { String($0.dropFirst("keyword-".count)) }
            filters["excludeGenres"] = filters["excludedAnimeGenres"] ?? excluded.filter { !$0.lowercased().hasPrefix("keyword-") }
            filters["excludeTags"] = filters["excludedAnimeKeywords"] ?? excluded.filter { $0.lowercased().hasPrefix("keyword-") }.map { String($0.dropFirst("keyword-".count)) }
            filters["minimumYear"] = max(1994, filters["minimumReleaseYear"] as? Int ?? 1994)
            let rating = (filters["minimumRating"] as? Double) ?? (filters["voteAverageGte"] as? Double) ?? 6
            filters["minimumScore"] = Int(ceil(max(0, min(10, rating)) * 10))
            filters["minimumAge"] = 13
            filters["originCountries"] = filters["originCountries"] ?? filters["selectedCountryCodes"] ?? ["US", "GB", "CA", "AU", "MX", "ES", "AR", "CU"]
            filters["hideSpecialsAndOVAs"] = true
            filters["hideUnreleased"] = false
        } else {
            filters["minimumReleaseYear"] = max(1994, filters["minimumReleaseYear"] as? Int ?? 1994)
            filters["minimumRating"] = (filters["minimumRating"] as? Double) ?? (filters["voteAverageGte"] as? Double) ?? 6
            filters["originCountries"] = filters["originCountries"] ?? filters["selectedCountryCodes"] ?? ["US", "GB", "CA", "AU", "MX", "ES", "AR", "CU"]
        }
        return filters
    }

    private func verifyTMDBSearchCandidates(_ candidates: [TMDBSearchResult], media: String) async -> Set<String> {
        guard !candidates.isEmpty,
              let url = URL(string: "https://tmdb-filter-s.yana-stoya8.workers.dev/search-verify") else { return [] }
        do {
            // Every candidate, including native English/Spanish titles, passes
            // through TMDB-S. It accepts native titles and mapped SeriesYonkai
            // entries, and rejects all other foreign-language titles.
            let items: [[String: Any]] = candidates.map {
                ["id": $0.id, "original_language": $0.originalLanguage ?? ""]
            }
            let body = try JSONSerialization.data(withJSONObject: ["media": media, "items": items])
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ids = payload["acceptedIds"] as? [String] else {
                Logger.shared.log("TMDB-S search verification unavailable for \(media); unverified results discarded", type: "Catalog")
                return []
            }
            return Set(ids)
        } catch {
            Logger.shared.log("TMDB-S search verification failed for \(media): \(error.localizedDescription)", type: "Catalog")
            return []
        }
    }

    private func verifyMyDubListAnimeCandidates(_ candidates: [TMDBSearchResult]) async -> Set<Int> {
        let verifyStartedAt = Date.timeIntervalSinceReferenceDate
        let ids = Array(Set(candidates.compactMap { $0.animeIdentitySeed?.anilistId })).filter { $0 > 0 }
        guard !ids.isEmpty,
              let url = URL(string: "https://mydublist-eclipse.yana-stoya8.workers.dev/api/eclipse/anime") else { return [] }
        do {
            let body = try JSONSerialization.data(withJSONObject: ["mode": "verify", "aniListIds": ids])
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let accepted = payload["acceptedAniListIds"] as? [Int] else {
                Logger.shared.log("MyDubList-S search dub verification unavailable; anime results discarded", type: "Catalog")
                return []
            }
            Logger.shared.log("SearchTiming: MyDubList-S HTTP 200 in \(Int((Date.timeIntervalSinceReferenceDate - verifyStartedAt) * 1000))ms; submitted=\(ids.count), accepted=\(accepted.count)", type: "Catalog")
            return Set(accepted)
        } catch {
            Logger.shared.log("MyDubList-S search verification failed after \(Int((Date.timeIntervalSinceReferenceDate - verifyStartedAt) * 1000))ms: \(error.localizedDescription)", type: "Catalog")
            return []
        }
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
            return await browseFromTMDBS(mediaType: "tv", page: page, filters: tvFilters)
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
            return await browseFromTMDBS(mediaType: "movie", page: page, filters: movieFilters)
        default:
            lastSearchSucceeded = false
            Logger.shared.log("Unsupported local catalogue media type: \(mediaType)", type: "Catalog")
            return nil
        }
    }

    /// TMDB-S is the single eligibility/filtering authority for ordinary TV and movie Browse.
    /// The app sends the complete active profile filter snapshot and only decodes the
    /// already-filtered page; it must never perform a second local eligibility pass.
    private func browseFromTMDBS(
        mediaType: String,
        page: Int,
        filters: [String: Any]
    ) async -> EclipseServerBrowseResponse? {
        lastBrowseFailure = nil
        let browseStartedAt = Date.timeIntervalSinceReferenceDate
        let isMovie = mediaType == "movie"
        let defaults = ProfileSettingsStore.active
        func strings(_ value: Any?) -> [String] {
            (value as? [String] ?? []).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
        }
        func number(_ keys: [String], default fallback: Int) -> Int {
            for key in keys {
                if let value = filters[key] as? NSNumber { return value.intValue }
            }
            return fallback
        }
        func double(_ keys: [String], default fallback: Double) -> Double {
            for key in keys {
                if let value = filters[key] as? NSNumber { return value.doubleValue }
            }
            return fallback
        }
        let genreNamesByID: [Int: String] = [
            28: "Action", 12: "Adventure", 16: "Animation", 35: "Comedy",
            80: "Crime", 99: "Documentary", 18: "Drama", 10751: "Family",
            14: "Fantasy", 36: "History", 27: "Horror", 10402: "Music",
            9648: "Mystery", 10749: "Romance", 878: "Science Fiction",
            10770: "TV Movie", 53: "Thriller", 10752: "War", 37: "Western",
            10759: "Action & Adventure", 10762: "Kids", 10763: "News",
            10764: "Reality", 10765: "Sci-Fi & Fantasy", 10766: "Soap",
            10767: "Talk", 10768: "War & Politics"
        ]
        func genreNames(_ keys: [String]) -> [String] {
            keys.compactMap { raw in
                let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if value.lowercased().hasPrefix("tmdb-"),
                   let id = Int(value.dropFirst(5)) {
                    return genreNamesByID[id]
                }
                if let id = Int(value) { return genreNamesByID[id] }
                if value.lowercased().hasPrefix("keyword-") { return nil }
                return value.isEmpty ? nil : value
            }
        }

        let includedGenreValues = filters["includedGenreNames"] != nil
            ? strings(filters["includedGenreNames"])
            : strings(filters["selectedGenreKeys"])
        let excludedGenreValues = filters["excludedGenreNames"] != nil
            ? strings(filters["excludedGenreNames"])
            : strings(filters["excludedGenreKeys"])
        let includedGenres = genreNames(includedGenreValues)
        let excludedGenres = genreNames(excludedGenreValues)
        let countries = filters["originCountries"] != nil
            ? strings(filters["originCountries"])
            : strings(filters["selectedCountryCodes"])
        let excludedCountries = strings(filters["excludedCountries"]).isEmpty
            ? strings(filters["excludedCountryCodes"])
            : strings(filters["excludedCountries"])
        let languages = strings(filters["originalLanguages"]).isEmpty
            ? (strings(filters["languageCodes"]).isEmpty ? ["en", "es"] : strings(filters["languageCodes"]))
            : strings(filters["originalLanguages"])
        let runtimeFilterEnabled = defaults.object(forKey: "catalogHideUnder20MinuteContent") as? Bool ?? true
        let minimumRuntime = number(
            ["minimumRuntimeMinutes"],
            default: runtimeFilterEnabled ? 20 : 0
        )
        let upcoming = (filters["upcomingOnly"] as? Bool)
            ?? (filters["showsUpcomingOnly"] as? Bool) ?? false
        let globalMinimumAge = isMovie
            ? ((defaults.object(forKey: "catalogHideBelowPG13Movies") as? Bool ?? true) ? 13 : 0)
            : ((defaults.object(forKey: "catalogHideBelowTV14Shows") as? Bool ?? true) ? 13 : 0)
        let selectedAge = filters["browseAgeRating"] as? String ?? "all"
        // Browse age selections are lower bounds, never upper bounds.
        // "13+" must include 14+, 15+, TV-MA and other older audiences.
        let minimumAge: Int = {
            switch selectedAge {
            case "general": return 0
            case "teen": return max(13, globalMinimumAge)
            case "mature": return max(15, globalMinimumAge)
            case "adult": return max(18, globalMinimumAge)
            case "all": return globalMinimumAge
            default: return globalMinimumAge
            }
        }()
        let maximumAge: Int = selectedAge == "general" ? 0 : 99
        let hideAllAges = isMovie
            ? (defaults.object(forKey: "catalogHideAllAgesMovies") as? Bool ?? true)
            : (defaults.object(forKey: "catalogHideAllAgesSeries") as? Bool ?? true)

        var query: [URLQueryItem] = [
            URLQueryItem(name: "page", value: String(max(1, page))),
            URLQueryItem(name: "yearFrom", value: String(max(1994, number(["minimumReleaseYear"], default: 1994)))),
            URLQueryItem(name: "minRating", value: String(double(["minimumRating", "voteAverageGte"], default: 6))),
            URLQueryItem(name: "minVotes", value: String(number(["minimumVoteCount"], default: 1))),
            URLQueryItem(name: "minRuntime", value: String(max(0, minimumRuntime))),
            URLQueryItem(name: "minAgeRating", value: String(minimumAge)),
            URLQueryItem(name: "maxAgeRating", value: String(maximumAge)),
            URLQueryItem(name: "hideAllAges", value: hideAllAges ? "1" : "0"),
            URLQueryItem(name: "certificationCountry", value: "US"),
            URLQueryItem(name: "sort_by", value: (filters["sortBy"] as? String)
                ?? (filters["sortRawValue"] as? String) ?? "popularity.desc")
        ]
        if let maximumYear = filters["maximumReleaseYear"] as? Int {
            query.append(URLQueryItem(name: "yearTo", value: String(maximumYear)))
        }
        let selectedYears = (filters["selectedYears"] as? [Int] ?? []).sorted()
        let excludedYears = (filters["excludedYears"] as? [Int] ?? []).sorted()
        if !selectedYears.isEmpty {
            query.append(URLQueryItem(name: "includeYears", value: selectedYears.map(String.init).joined(separator: ",")))
        }
        if !excludedYears.isEmpty {
            query.append(URLQueryItem(name: "excludeYears", value: excludedYears.map(String.init).joined(separator: ",")))
        }
        if !includedGenres.isEmpty {
            query.append(URLQueryItem(name: "genreInclude", value: includedGenres.joined(separator: ",")))
        }
        if !excludedGenres.isEmpty {
            query.append(URLQueryItem(name: "genreExclude", value: excludedGenres.joined(separator: ",")))
        }
        if !languages.isEmpty {
            query.append(URLQueryItem(name: "languageInclude", value: languages.joined(separator: ",")))
        }
        if !countries.isEmpty {
            query.append(URLQueryItem(name: "countryInclude", value: countries.joined(separator: ",")))
        }
        if !excludedCountries.isEmpty {
            query.append(URLQueryItem(name: "countryExclude", value: excludedCountries.joined(separator: ",")))
        }
        if upcoming {
            query.append(URLQueryItem(name: "upcoming", value: "1"))
        }
        let endpoint = isMovie ? "movies" : "tv"
        var components = URLComponents(
            string: "https://tmdb-proxy-s.yana-stoya8.workers.dev/api/eclipse/\(endpoint)"
        )
        components?.queryItems = query
        guard let url = components?.url else {
            lastBrowseFailure = "TMDB-S \(mediaType) Browse could not construct a valid request URL."
            lastSearchSucceeded = false
            return nil
        }

        do {
            var request = URLRequest(
                url: url,
                cachePolicy: .reloadIgnoringLocalCacheData,
                timeoutInterval: 90
            )
            request.httpMethod = "GET"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue("no-cache", forHTTPHeaderField: "Pragma")
            request.setValue("Eclipse/1.0", forHTTPHeaderField: "User-Agent")

            // TMDB-S deliberately bounds each Worker invocation. Sparse filters
            // can therefore return a resumable partial page; repeat the same
            // logical page until the Worker fills it or exhausts its source.
            var root: [String: Any]?
            var scanAttempts = 0
            // Match the server smoke-test continuation budget. Each request
            // advances a persisted scan cursor; stop only when the page is
            // complete, cancelled, or a real transport/HTTP failure occurs.
            while scanAttempts < 100 {
                let (data, response) = try await Self.tmdbBrowseSession.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                    let responseText = String(data: data, encoding: .utf8)?
                        .replacingOccurrences(of: "\\n", with: " ")
                        .prefix(700) ?? ""
                    let detail = "TMDB-S \(mediaType) Browse returned HTTP \(status). Response: \(responseText)"
                    lastBrowseFailure = detail
                    Logger.shared.log(detail, type: "Catalog")
                    lastSearchSucceeded = false
                    return nil
                }
                guard let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    let responseText = String(data: data, encoding: .utf8)?.prefix(700) ?? "<non-UTF8 response>"
                    let detail = "TMDB-S \(mediaType) Browse returned invalid JSON: \(responseText)"
                    lastBrowseFailure = detail
                    Logger.shared.log(detail, type: "Catalog")
                    lastSearchSucceeded = false
                    return nil
                }
                root = decoded
                guard decoded["partial"] as? Bool == true else { break }
                scanAttempts += 1
                if scanAttempts < 100 && !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 250_000_000)
                } else {
                    break
                }
            }
            guard let root,
                  let rawResults = root["results"] as? [Any] else {
                let responseKeys = root?.keys.sorted().joined(separator: ",") ?? "no JSON object"
                let partial = root?["partial"] as? Bool
                let detail = "TMDB-S \(mediaType) Browse returned an invalid envelope (expected results array; keys: \(responseKeys); partial: \(String(describing: partial)); attempts: \(scanAttempts))."
                lastBrowseFailure = detail
                Logger.shared.log(detail, type: "Catalog")
                lastSearchSucceeded = false
                return nil
            }

            // A single malformed catalogue row must not invalidate an otherwise
            // usable page. Decode rows independently and retain every valid title.
            // This also makes the failing row count visible in diagnostics rather
            // than presenting a generic "invalid browse response" for the whole page.
            var results: [TMDBSearchResult] = []
            results.reserveCapacity(rawResults.count)
            var rejectedRows = 0
            let decoder = JSONDecoder()
            for rawResult in rawResults {
                guard JSONSerialization.isValidJSONObject(rawResult),
                      let rowData = try? JSONSerialization.data(withJSONObject: rawResult),
                      let result = try? decoder.decode(TMDBSearchResult.self, from: rowData) else {
                    rejectedRows += 1
                    continue
                }
                results.append(result)
            }
            if rejectedRows > 0 {
                Logger.shared.log(
                    "TMDB-S browse skipped \(rejectedRows) malformed result row(s); kept \(results.count)",
                    type: "Catalog"
                )
            }
            guard rawResults.isEmpty || !results.isEmpty else {
                Logger.shared.log(
                    "TMDB-S browse response contained \(rawResults.count) rows but none matched the app response model",
                    type: "Catalog"
                )
                lastSearchSucceeded = false
                return nil
            }

            let totalPages = (root["total_pages"] as? NSNumber)?.intValue ?? page
            let hasMore = (root["has_more"] as? Bool) ?? (page < totalPages)
            let isPartial = (root["partial"] as? Bool) ?? false
            if isPartial {
                let detail = "TMDB-S \(mediaType) Browse did not finish page \(page) after \(scanAttempts) scan attempts; kept \(results.count) usable result(s), has_more=\(hasMore), elapsed=\(Int((Date.timeIntervalSinceReferenceDate - browseStartedAt) * 1000))ms. The Worker still reports partial=true."
                lastBrowseFailure = detail
                Logger.shared.log(detail, type: "Catalog")
                lastSearchSucceeded = false
            } else {
                lastSearchSucceeded = true
                lastBrowseFailure = nil
                Logger.shared.log(
                    "TMDB-S \(mediaType) Browse page \(page) completed in \(Int((Date.timeIntervalSinceReferenceDate - browseStartedAt) * 1000))ms; results=\(results.count), hasMore=\(hasMore), scanAttempts=\(scanAttempts)",
                    type: "Catalog"
                )
            }
            return EclipseServerBrowseResponse(
                results: results,
                hasMore: hasMore,
                isPartial: isPartial,
                warnings: []
            )
        } catch {
            let nsError = error as NSError
            let detail = "TMDB-S \(mediaType) Browse network/request failure [\(nsError.domain):\(nsError.code)]: \(error.localizedDescription)"
            lastBrowseFailure = detail
            Logger.shared.log(detail, type: "Catalog")
            lastSearchSucceeded = false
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
