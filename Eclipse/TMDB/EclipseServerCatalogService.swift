import Foundation

/// The app talks to one stable catalogue API. Provider discovery, filtering and
/// provider selection live on the server so catalogue edits do not require an IPA.
struct EclipseServerLibraryAnimeHint: Encodable, Sendable {
    let title: String
    let year: Int?
    let anilistId: Int?
    let malId: Int?
}

// Immutable JSON rows are collected on one request and only read after the actor returns.
struct EclipseServerScheduleResponse: @unchecked Sendable {
    let rows: [[String: Any]]
    let isPartial: Bool
    let warnings: [String]
    let pagesFetched: Int
    let successfulSources: Set<String>
    let authoritativeSources: Set<String>
    let episodeEvidence: [[String: Any]]
    /// True when one or more exact per-episode providers are still auditing.
    /// An empty evidence array in this state is not a confirmed no-dub result.
    let verificationPending: Bool
}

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

actor EclipseServerCatalogService {
    static let shared = EclipseServerCatalogService()

    private struct Manifest: Decodable {
        let refresh: Refresh?
        let serverOwnedCatalogues: Bool?
        struct Refresh: Decodable { let intervalSeconds: Int? }
    }

    static let providerBaseURL = URL(string: "https://eclipse-catalogue-api-production.up.railway.app")!
    private static let databaseBaseURL = URL(string: "https://catalogue-api-production-2d437ab5.up.railway.app")!
    private static let databaseBrowseBaseURL = URL(string: "https://catalogue-importer-production.up.railway.app")!
    private let baseURL = EclipseServerCatalogService.providerBaseURL
    private var manifest: Manifest?
    private var manifestFetchedAt: Date?
    private var manifestRefreshInFlight = false
    private var lastLaunchPreferenceSyncAt: Date?
    private var launchGeneration = UUID().uuidString
    private var lastSearchSucceeded = false
    private var providerCursorsByRequest: [String: [String: String]] = [:]
    // A discover response can have more than 100 already-filtered rows from
    // the current provider batch as well as a continuation cursor for the next
    // provider batch. Drain the current response by offset before advancing
    // provider page/cursors.
    private var providerPageByRequest: [String: Int] = [:]
    private var providerOffsetByRequest: [String: Int] = [:]
    private var databaseAnimeScheduleMetadataCache: [String: TMDBSearchResult] = [:]
    private var databaseAnimeScheduleMetadataMisses: Set<String> = []

    private init() {}

    var lastRequestSucceeded: Bool { lastSearchSucceeded }
    var serverOwnsCatalogues: Bool { manifest?.serverOwnedCatalogues != false }
    func search(query: String, mediaTypes: [String]) async -> EclipseServerSearchResponse {
        lastSearchSucceeded = false
        guard !mediaTypes.isEmpty else {
            lastSearchSucceeded = true
            return EclipseServerSearchResponse(results: [], succeeded: true, isPartial: false, warnings: [], failedMediaTypes: [])
        }
        await refreshManifestIfNeeded()

        let preferences = await Self.currentPreferences()
        let uniqueTypes = Array(Set(mediaTypes)).filter { ["movie", "series", "anime"].contains($0) }
        // Capture actor-isolated launch state before entering the concurrent task group.
        let preferenceVersion = "ios-settings-\(launchGeneration)"
        guard !uniqueTypes.isEmpty else {
            lastSearchSucceeded = true
            return EclipseServerSearchResponse(results: [], succeeded: true, isPartial: false, warnings: [], failedMediaTypes: [])
        }

        let responses = await withTaskGroup(of: (String, Bool, [TMDBSearchResult], Bool, [String]).self) { group in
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
                            "pageSize": 50,
                            "offset": 0,
                            "preferenceVersion": preferenceVersion,
                            "preferences": preferences
                        ]
                        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
                        let (data, response) = try await URLSession.shared.data(for: request)
                        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                              root["mediaType"] as? String == mediaType,
                              (root["page"] as? Int) == 1,
                              (root["pageSize"] as? Int) == 50,
                              (root["offset"] as? Int) == 0,
                              let rows = root["results"] as? [[String: Any]] else {
                            return (mediaType, false, [], true, ["invalid_response"])
                        }
                        let statuses = root["providerStatus"] as? [String: [String: Any]] ?? [:]
                        let hasHealthyProvider = statuses.values.contains { $0["ok"] as? Bool == true }
                        let failedProviders = statuses.filter { $0.value["ok"] as? Bool != true }.map(\.key).sorted()
                        let warnings = (root["warnings"] as? [String] ?? [])
                            + failedProviders.map { "provider_failed:\($0)" }
                        let partial = root["partial"] as? Bool == true || !failedProviders.isEmpty
                        return (
                            mediaType,
                            hasHealthyProvider || !rows.isEmpty || statuses.isEmpty,
                            Self.mapResults(rows, requestedMediaType: mediaType),
                            partial,
                            warnings
                        )
                    } catch {
                        return (mediaType, false, [], true, ["request_failed"])
                    }
                }
            }
            var output: [(String, Bool, [TMDBSearchResult], Bool, [String])] = []
            for await result in group { output.append(result) }
            return output
        }

        // Search is multi-type: one provider family (for example Anime)
        // may be temporarily unavailable while Movies/TV still return valid
        // results. Preserve partial/error diagnostics with the merged results.
        let succeeded = responses.contains { $0.1 }
        let failedMediaTypes = responses.filter { !$0.1 }.map { $0.0 }.sorted()
        let warnings = Array(Set(responses.flatMap { $0.4 })).sorted()
        let isPartial = responses.contains { $0.3 } || !failedMediaTypes.isEmpty
        lastSearchSucceeded = succeeded
        var merged: [String: TMDBSearchResult] = [:]
        for (_, _, rows, _, _) in responses {
            for row in rows {
                let key = row.stableIdentity
                if let existing = merged[key] {
                    let source = existing.catalogSource
                    let nextSource = row.catalogSource
                    let combinedSource: VerifiedCatalogSource?
                    if let source, let nextSource { combinedSource = source.merged(with: nextSource) }
                    else { combinedSource = source ?? nextSource }
                    let mergedGenreIDs = Set(existing.genreIds ?? []).union(Set(row.genreIds ?? [])).sorted()
                    let mergedMetadataPending = Set(existing.metadataPending ?? []).union(Set(row.metadataPending ?? [])).sorted()
                    let mergedPopularity = max(existing.popularity, row.popularity)
                    let mergedAnimeHint = existing.isAnimeHint == true || row.isAnimeHint == true
                    let mergedServerVerified = existing.isServerCatalogueVerified || row.isServerCatalogueVerified

                    let mergedID: Int = existing.id
                    let mergedMediaType: String = existing.mediaType
                    let mergedTitle: String? = existing.title ?? row.title
                    let mergedName: String? = existing.name ?? row.name
                    let mergedOriginalName: String? = existing.originalName ?? row.originalName
                    let mergedOverview: String? = existing.overview ?? row.overview
                    let mergedPosterPath: String? = existing.posterPath ?? row.posterPath
                    let mergedPosterURL: String? = existing.posterURL ?? row.posterURL
                    let mergedHeroArtworkURL: String? = existing.heroArtworkURL ?? row.heroArtworkURL
                    let mergedTitleLogoURL: String? = existing.titleLogoURL ?? row.titleLogoURL
                    let mergedDatabaseID: String? = existing.databaseId ?? row.databaseId
                    let mergedTMDBID: Int? = existing.catalogueTMDBID ?? row.catalogueTMDBID
                    let mergedSeasons = (existing.catalogueSeasons?.isEmpty == false)
                        ? existing.catalogueSeasons : row.catalogueSeasons
                    let mergedEpisodes = (existing.catalogueEpisodes?.isEmpty == false)
                        ? existing.catalogueEpisodes : row.catalogueEpisodes
                    let mergedEpisodeSourceOnly = existing.catalogueEpisodeSourceOnly ?? row.catalogueEpisodeSourceOnly
                    let mergedMetadataJSON = existing.catalogueMetadataJSON ?? row.catalogueMetadataJSON
                    let mergedBackdropPath: String? = existing.backdropPath ?? row.backdropPath
                    let mergedReleaseDate: String? = existing.releaseDate ?? row.releaseDate
                    let mergedFirstAirDate: String? = existing.firstAirDate ?? row.firstAirDate
                    let mergedVoteAverage: Double? = existing.voteAverage ?? row.voteAverage
                    let mergedAdult: Bool? = existing.adult ?? row.adult
                    let mergedOriginalLanguage: String? = existing.originalLanguage ?? row.originalLanguage
                    let mergedOriginCountry: [String]? = existing.originCountry ?? row.originCountry
                    let mergedVoteCount: Int? = existing.voteCount ?? row.voteCount
                    let mergedMinimumVoteAverage: Double? = existing.minimumVoteAverage ?? row.minimumVoteAverage
                    let mergedTitlelessPosterURL: String? = existing.titlelessPosterURL ?? row.titlelessPosterURL
                    let mergedAgeRating: String? = existing.ageRating ?? row.ageRating
                    let mergedRuntimeMinutes: Int? = existing.runtimeMinutes ?? row.runtimeMinutes
                    let mergedRuntimeMinMinutes: Int? = existing.runtimeMinMinutes ?? row.runtimeMinMinutes
                    let mergedRuntimeMaxMinutes: Int? = existing.runtimeMaxMinutes ?? row.runtimeMaxMinutes
                    let mergedProductionCompanies = Array(Set((existing.productionCompanies ?? []) + (row.productionCompanies ?? [])))
                    let mergedProductionNetworks = Array(Set((existing.productionNetworks ?? []) + (row.productionNetworks ?? [])))
                    let mergedProductionCreators = Array(Set((existing.productionCreators ?? []) + (row.productionCreators ?? [])))
                    let mergedProductionStudios = Array(Set((existing.productionStudios ?? []) + (row.productionStudios ?? [])))
                    let mergedProductionChecked = existing.productionMetadataChecked == true || row.productionMetadataChecked == true

                    let mergedResult = TMDBSearchResult(
                        id: mergedID,
                        mediaType: mergedMediaType,
                        title: mergedTitle,
                        name: mergedName,
                        originalName: mergedOriginalName,
                        overview: mergedOverview,
                        posterPath: mergedPosterPath,
                        posterURL: mergedPosterURL,
                        heroArtworkURL: mergedHeroArtworkURL,
                        titleLogoURL: mergedTitleLogoURL,
                        backdropPath: mergedBackdropPath,
                        releaseDate: mergedReleaseDate,
                        firstAirDate: mergedFirstAirDate,
                        voteAverage: mergedVoteAverage,
                        popularity: mergedPopularity,
                        adult: mergedAdult,
                        genreIds: mergedGenreIDs,
                        originalLanguage: mergedOriginalLanguage,
                        originCountry: mergedOriginCountry,
                        voteCount: mergedVoteCount,
                        minimumVoteAverage: mergedMinimumVoteAverage,
                        isAnimeHint: mergedAnimeHint,
                        titlelessPosterURL: mergedTitlelessPosterURL,
                        catalogSource: combinedSource,
                        serverCatalogueVerified: mergedServerVerified,
                        metadataPending: mergedMetadataPending,
                        ageRating: mergedAgeRating,
                        runtimeMinutes: mergedRuntimeMinutes,
                        runtimeMinMinutes: mergedRuntimeMinMinutes,
                        runtimeMaxMinutes: mergedRuntimeMaxMinutes,
                        productionCompanies: mergedProductionCompanies,
                        productionNetworks: mergedProductionNetworks,
                        productionCreators: mergedProductionCreators,
                        productionStudios: mergedProductionStudios,
                        productionMetadataChecked: mergedProductionChecked,
                        databaseId: mergedDatabaseID,
                        catalogueTMDBID: mergedTMDBID,
                        catalogueSeasons: mergedSeasons,
                        catalogueEpisodes: mergedEpisodes,
                        catalogueEpisodeSourceOnly: mergedEpisodeSourceOnly,
                        catalogueMetadataJSON: mergedMetadataJSON
                    )
                    merged[key] = mergedResult
                } else {
                    merged[key] = row
                }
            }
        }
        return EclipseServerSearchResponse(
            results: merged.values.sorted { $0.popularity > $1.popularity },
            succeeded: succeeded,
            isPartial: isPartial,
            warnings: warnings,
            failedMediaTypes: failedMediaTypes
        )
    }

    func browse(mediaType: String, page: Int, filters: [String: Any]) async -> EclipseServerBrowseResponse? {
        // Anime and TV are database-owned catalogue types. The app sends genre
        // selections to the Database API and displays its rows without applying
        // a second local eligibility filter. Eclipse Server remains the
        // supplementary metadata service; movies continue through its TMDB path.
        if mediaType == "anime" || mediaType == "series" {
            return await browseDatabaseCatalogue(mediaType: mediaType, page: page, filters: filters)
        }

        Task { await self.refreshManifestIfNeeded() }
        let browseStartedAt = ProcessInfo.processInfo.systemUptime
        let preferences = await Self.currentPreferences()
        let profileScope = await MainActor.run {
            ProfileManager.shared.activeProfileID.uuidString.lowercased()
        }
        let requestSignature: String = {
            let payload: [String: Any] = ["preferences": preferences, "filters": filters]
            guard JSONSerialization.isValidJSONObject(payload),
                  let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
                return profileScope + "|" + mediaType
            }
            return profileScope + "|" + mediaType + "|" + data.base64EncodedString()
        }()
        let cursorKey = requestSignature
        if page <= 1 {
            providerCursorsByRequest[cursorKey] = [:]
            providerPageByRequest[cursorKey] = 1
            providerOffsetByRequest[cursorKey] = 0
        }
        let serverPage = providerPageByRequest[cursorKey] ?? max(1, page)
        let serverOffset = providerOffsetByRequest[cursorKey] ?? 0
        do {
            var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/catalog/discover"))
            request.httpMethod = "POST"
            request.timeoutInterval = 35
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let body: [String: Any] = [
                "mediaType": mediaType,
                "query": "",
                "page": serverPage,
                "pageSize": 50,
                "offset": serverOffset,
                "preferenceVersion": "ios-settings-\(self.launchGeneration)",
                "preferences": preferences,
                "providerCursors": providerCursorsByRequest[cursorKey] ?? [:],
                "browseFilters": filters
            ]
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                lastSearchSucceeded = false
                Logger.shared.log("Server browse returned a non-HTTP response for \(mediaType).", type: "Catalog")
                return nil
            }
            guard (200..<300).contains(http.statusCode) else {
                lastSearchSucceeded = false
                let body = String(data: Data(data.prefix(900)), encoding: .utf8) ?? ""
                Logger.shared.log("Server browse HTTP \(http.statusCode) for \(mediaType): \(body)", type: "Catalog")
                return nil
            }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  root["mediaType"] as? String == mediaType,
                  ((root["page"] as? Int).map { $0 == serverPage } ?? true),
                  ((root["pageSize"] as? Int).map { (1...50).contains($0) } ?? true),
                  ((root["offset"] as? Int).map { $0 == serverOffset } ?? true),
                  let rows = root["results"] as? [[String: Any]] else {
                lastSearchSucceeded = false
                let version = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["serverVersion"] as? String ?? "unknown"
                Logger.shared.log("Server browse response contract mismatch for \(mediaType), page \(serverPage), offset \(serverOffset), version \(version).", type: "Catalog")
                return nil
            }
            let statuses = root["providerStatus"] as? [String: [String: Any]] ?? [:]
            let failedProviders = statuses.filter { $0.value["ok"] as? Bool != true }.map(\.key)
            lastSearchSucceeded = statuses.values.contains { $0["ok"] as? Bool == true } || !rows.isEmpty || statuses.isEmpty
            let warnings = Array(Set(
                (root["warnings"] as? [String] ?? []) + failedProviders.map { "provider_failed:\($0)" }
            )).sorted()
            let isPartial = root["partial"] as? Bool == true || !failedProviders.isEmpty
            if isPartial {
                Logger.shared.log("Server browse returned partial catalogue data: \(warnings.joined(separator: ", "))", type: "Catalog")
            }
            let hasMore = root["hasMore"] as? Bool ?? false
            let nextOffset = root["nextOffset"] as? Int
            let nextOffsetPage = root["nextOffsetPage"] as? Int
            let nextPage = root["nextPage"] as? Int
            let nextCursors = root["nextProviderCursors"] as? [String: String] ?? [:]
            if let nextOffset, let nextOffsetPage, nextOffsetPage > serverPage {
                providerPageByRequest[cursorKey] = nextOffsetPage
                providerOffsetByRequest[cursorKey] = nextOffset
                providerCursorsByRequest[cursorKey] = nextCursors
            } else if let nextOffset {
                providerOffsetByRequest[cursorKey] = nextOffset
            } else if let nextPage, nextPage > serverPage {
                providerPageByRequest[cursorKey] = nextPage
                providerOffsetByRequest[cursorKey] = 0
                providerCursorsByRequest[cursorKey] = nextCursors
            } else {
                providerOffsetByRequest[cursorKey] = 0
                providerCursorsByRequest[cursorKey] = [:]
                if hasMore { providerPageByRequest[cursorKey] = serverPage + 1 }
            }
            let mappedResults = Self.mapResults(rows, requestedMediaType: mediaType)
            let elapsedMs = Int((ProcessInfo.processInfo.systemUptime - browseStartedAt) * 1_000)
            Logger.shared.log(
                "Server browse " + mediaType + " page=" + String(page)
                    + " mapped=" + String(mappedResults.count) + "/" + String(rows.count)
                    + " elapsedMs=" + String(elapsedMs) + " hasMore=" + String(hasMore),
                type: "Catalog"
            )
            return EclipseServerBrowseResponse(results: mappedResults, hasMore: hasMore, isPartial: isPartial, warnings: warnings)
        } catch {
            lastSearchSucceeded = false
            Logger.shared.log("Server browse request failed for \(mediaType): \(error.localizedDescription)", type: "Catalog")
            return nil
        }
    }

    private func browseDatabaseCatalogue(
        mediaType: String,
        page: Int,
        filters: [String: Any]
    ) async -> EclipseServerBrowseResponse? {
        // BrowseFilterPreferences is persisted per profile separately from the
        // transient view filters. Merge the active profile's saved TV/anime
        // configuration into every database request so the DB receives the
        // actual selections even when the view model supplies an empty filter map.
        let savedConfiguration: [String: Any] = await MainActor.run {
            guard let saved = BrowseFilterPreferences.load(profile: ProfileManager.shared.activeProfileID),
                  let data = try? JSONEncoder().encode(saved),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let configurations = root["configurationsByMediaType"] as? [String: Any] else {
                return [:]
            }
            let keys = mediaType == "anime" ? ["anime"] : ["series", "tv", "tvShows"]
            guard let stored = keys.compactMap({ configurations[$0] as? [String: Any] }).first else {
                return [:]
            }
            var configuration = stored
            let selectedGenres = stored["selectedGenreKeys"] as? [String] ?? []
            let excludedGenres = stored["excludedGenreKeys"] as? [String] ?? []
            if mediaType == "anime" {
                if configuration["animeGenres"] == nil { configuration["animeGenres"] = selectedGenres }
                if configuration["excludedAnimeGenres"] == nil { configuration["excludedAnimeGenres"] = excludedGenres }
            } else {
                if configuration["includedGenreNames"] == nil { configuration["includedGenreNames"] = selectedGenres }
                if configuration["excludedGenreNames"] == nil { configuration["excludedGenreNames"] = excludedGenres }
            }
            if configuration["selectedYears"] == nil { configuration["selectedYears"] = stored["selectedYears"] }
            if configuration["excludedYears"] == nil { configuration["excludedYears"] = stored["excludedYears"] }
            if configuration["originCountries"] == nil { configuration["originCountries"] = stored["selectedCountryCodes"] }
            if configuration["browseAgeRating"] == nil { configuration["browseAgeRating"] = stored["ageRatingRawValue"] }
            if configuration["voteAverageGte"] == nil { configuration["voteAverageGte"] = stored["minimumRating"] }
            if mediaType == "anime" {
                if configuration["animeSort"] == nil { configuration["animeSort"] = stored["sortRawValue"] }
            } else if configuration["sortBy"] == nil {
                configuration["sortBy"] = stored["sortRawValue"]
            }
            return configuration
        }
        var effectiveFilters = filters
        for (key, value) in savedConfiguration {
            let current = effectiveFilters[key]
            let currentIsEmpty = (current as? [Any])?.isEmpty == true
                || (current as? String)?.isEmpty == true
            if current == nil || currentIsEmpty {
                effectiveFilters[key] = value
            }
        }

        if effectiveFilters["upcomingOnly"] as? Bool == true {
            return await browseUpcomingFromTMDB(mediaType: mediaType, page: page, filters: effectiveFilters)
        }

        let databaseType = mediaType == "anime" ? "anime" : "tv"
        let selectedGenres = mediaType == "anime"
            ? (((effectiveFilters["animeGenres"] as? [String]) ?? []) + ((effectiveFilters["animeKeywords"] as? [String]) ?? []))
            : ((effectiveFilters["includedGenreNames"] as? [String]) ?? [])
        let excludedGenres = mediaType == "anime"
            ? (((effectiveFilters["excludedAnimeGenres"] as? [String]) ?? []) + ((effectiveFilters["excludedAnimeKeywords"] as? [String]) ?? []))
            : ((effectiveFilters["excludedGenreNames"] as? [String]) ?? [])
        let aliases: [String: [String]] = [
            "Action": ["Action", "Accion", "Action & Adventure"], "Adventure": ["Adventure", "Aventura", "Action & Adventure"],
            "Animation": ["Animation", "Animacion"], "Comedy": ["Comedy", "Comedia"],
            "Crime": ["Crime", "Crimen"], "Drama": ["Drama"], "Family": ["Family", "Familia"],
            "Mystery": ["Mystery", "Misterio"], "Fantasy": ["Fantasy", "Fantasia", "Sci-Fi & Fantasy"],
            "Sci-Fi": ["Sci-Fi", "Science Fiction", "Ciencia Ficcion", "Ciencia Ficción", "Sci-Fi & Fantasy"],
            "Historical": ["Historical", "History", "Historico", "Histórico"],
            "Super Power": ["Super Power", "Superpowers", "Superpower"],
            "Slice of Life": ["Slice of Life", "Slice-of-Life"],
            "Boys' Love": ["Boys' Love", "Boys Love", "BL"],
            "Girls' Love": ["Girls' Love", "Girls Love", "GL"],
            "Avant Garde": ["Avant Garde", "Avant-Garde"],
            "Anime Movies": ["Anime Movies", "Movie"],
            "Horror": ["Horror"], "Mythology": ["Mythology", "Myth", "Folklore"],
            "Romance": ["Romance"], "Supernatural": ["Supernatural", "Paranormal"],
            "Superpowers": ["Superpowers", "Superpower"], "School": ["School", "School Life", "Escuela"],
            "War & Politics": ["War & Politics", "War", "Politics"], "Western": ["Western"]
        ]
        func expanded(_ values: [String]) -> [String] {
            var output: [String] = []
            for value in values {
                let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
                let candidates = aliases.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame })?.value ?? [key]
                for candidate in candidates where !candidate.isEmpty && !output.contains(where: { $0.caseInsensitiveCompare(candidate) == .orderedSame }) {
                    output.append(candidate)
                }
            }
            return output
        }
        func localObject(_ value: Any?) -> [String: Any] {
            if let object = value as? [String: Any] { return object }
            if let string = value as? String, let data = string.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return object }
            return [:]
        }
        func localStringValues(_ value: Any?) -> [String] {
            if let values = value as? [String] { return values }
            if let values = value as? [Any] {
                return values.compactMap { item in
                    if let value = item as? String { return value }
                    if let number = item as? NSNumber { return number.stringValue }
                    if let object = item as? [String: Any] {
                        return (object["name"] as? String) ?? (object["iso_3166_1"] as? String) ?? (object["key"] as? String)
                    }
                    return nil
                }
            }
            if let string = value as? String, let data = string.data(using: .utf8),
               let values = try? JSONSerialization.jsonObject(with: data) as? [Any] {
                return localStringValues(values)
            }
            return []
        }
        func localNumber(_ values: Any?...) -> Double? {
            for value in values {
                if let number = value as? NSNumber { return number.doubleValue }
                if let string = value as? String, let number = Double(string) { return number }
            }
            return nil
        }
        func localDate(_ row: [String: Any]) -> String {
            let metadata = localObject(row["metadata"])
            return (row["releaseDate"] as? String) ?? (row["release_date"] as? String)
                ?? (row["first_air_date"] as? String) ?? (metadata["releaseDate"] as? String)
                ?? (metadata["firstAirDate"] as? String) ?? ""
        }
        if (try? await EclipseLocalCatalogueDatabase.shared.mirrorIsComplete()) == true {
            do {
                let localType = mediaType == "anime" ? "anime" : "series"
                let allRows = try await EclipseLocalCatalogueDatabase.shared.loadAllTitles(mediaType: localType)
                let includes = Set(expanded(selectedGenres).map { $0.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current) })
                let excludes = Set(expanded(excludedGenres).map { $0.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current) })
                let years = Set((effectiveFilters["selectedYears"] as? [Int]) ?? [])
                let excludedYears = Set((effectiveFilters["excludedYears"] as? [Int]) ?? [])
                let countries = Set(((effectiveFilters["originCountries"] as? [String]) ?? []).map { $0.uppercased() })
                let minimumRating = max(6.0, localNumber(effectiveFilters["voteAverageGte"]) ?? 6.0)
                let minimumAge = (effectiveFilters["browseAgeRating"] as? String ?? "").lowercased()
                let contentPreferences = await Self.currentPreferences()
                let mediaPreferenceKey = mediaType == "anime" ? "anime" : "series"
                func preferenceObject(_ value: Any?) -> [String: Any] {
                    if let object = value as? [String: Any] { return object }
                    if let string = value as? String, let data = string.data(using: .utf8),
                       let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return object }
                    return [:]
                }
                let minimumAgeMap = preferenceObject(contentPreferences["minimumAgeRatingByMediaType"])
                let maximumAgeMap = preferenceObject(contentPreferences["maximumAgeRatingByMediaType"])
                let minimumAgeSetting = minimumAgeMap[mediaPreferenceKey] as? String
                    ?? contentPreferences["minimumAgeRating"] as? String ?? minimumAge
                let maximumAgeSetting = maximumAgeMap[mediaPreferenceKey] as? String
                    ?? contentPreferences["maximumAgeRating"] as? String ?? ""
                let minimumYearMap = preferenceObject(contentPreferences["minimumReleaseYearByMediaType"])
                let minimumYear = max(1994, Int(localNumber(minimumYearMap[mediaPreferenceKey]) ?? 1994))
                let minimumRuntimeMap = preferenceObject(contentPreferences["minimumRuntimeMinutesByMediaType"])
                let maximumRuntimeMap = preferenceObject(contentPreferences["maximumRuntimeMinutesByMediaType"])
                let minimumRuntime = localNumber(minimumRuntimeMap[mediaPreferenceKey], effectiveFilters["minimumRuntimeMinutes"])
                let maximumRuntime = localNumber(maximumRuntimeMap[mediaPreferenceKey], effectiveFilters["maximumRuntimeMinutes"])
                let requireVerifiedProduction = contentPreferences["includeFanmade"] as? Bool != true
                func ageRank(_ value: String) -> Int? {
                    let key = value.lowercased().replacingOccurrences(of: "+", with: "").trimmingCharacters(in: .whitespaces)
                    if let number = Int(key) { return number }
                    let map = ["g": 0, "tv-y": 0, "tv-y7": 7, "pg": 10, "tv-pg": 10, "pg-13": 13, "tv-14": 14, "r": 17, "tv-ma": 17, "nc-17": 18, "18": 18, "18a": 18]
                    return map[key]
                }
                let filteredRows = allRows.filter { row in
                    let metadata = row["metadata"] as? [String: Any] ?? [:]
                    let genreValues = localStringValues(row["genres"] ?? metadata["genres"])
                    let normalizedGenres = Set(genreValues.map { $0.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current) })
                    let genreIDs = Set(localStringValues(row["genre_ids"] ?? row["genreIds"] ?? metadata["genre_ids"]).map { $0.lowercased() })
                    func genreMatches(_ key: String) -> Bool {
                        if normalizedGenres.contains(key) || genreIDs.contains(key) { return true }
                        let tmdbID = key.replacingOccurrences(of: "tmdb-", with: "")
                        if Int(tmdbID) != nil && genreIDs.contains(tmdbID) { return true }
                        let slug = key.replacingOccurrences(of: "anime-genre-", with: "").replacingOccurrences(of: "-", with: " ")
                        return normalizedGenres.contains(slug)
                    }
                    if !includes.isEmpty && !includes.contains(where: genreMatches) { return false }
                    if excludes.contains(where: genreMatches) { return false }
                    let year = Int(String(localDate(row).prefix(4))) ?? localNumber(row["release_year"], row["releaseYear"]).map { Int($0) }
                    guard let year, year >= minimumYear else { return false }
                    if !years.isEmpty && !years.contains(year) { return false }
                    if excludedYears.contains(year) { return false }
                    let rowCountries = Set(localStringValues(row["origin_country"] ?? row["originCountries"] ?? row["originCountry"] ?? metadata["originCountries"]).map { $0.uppercased() })
                    if !countries.isEmpty && countries.isDisjoint(with: rowCountries) { return false }
                    guard let rating = localNumber(row["rating"], row["vote_average"], metadata["rating"]), rating >= minimumRating else { return false }
                    let ageValue = String(describing: row["age_rating"] ?? row["ageRating"] ?? metadata["ageRating"] ?? "")
                    if !minimumAgeSetting.isEmpty && minimumAgeSetting != "all" {
                        guard let requiredAge = ageRank(minimumAgeSetting), let actualAge = ageRank(ageValue), actualAge >= requiredAge else { return false }
                    }
                    if !maximumAgeSetting.isEmpty && maximumAgeSetting != "all" {
                        guard let maximumAgeRank = ageRank(maximumAgeSetting), let actualAge = ageRank(ageValue), actualAge <= maximumAgeRank else { return false }
                    }
                    let runtime = localNumber(row["shortestEpisodeRuntime"], row["shortest_episode_runtime"],
                        row["runtimeMinMinutes"], row["runtime_min_minutes"], row["runtimeMinutes"], row["runtime_minutes"],
                        metadata["shortestEpisodeRuntime"], metadata["episodeRuntimeMinutes"], metadata["runtimeMinutes"])
                    if let runtime {
                        if let minimumRuntime, runtime < minimumRuntime { return false }
                        if let maximumRuntime, runtime > maximumRuntime { return false }
                    }
                    if requireVerifiedProduction {
                        let productionChecked = (row["productionMetadataChecked"] as? Bool)
                            ?? (row["production_metadata_checked"] as? Bool)
                            ?? (metadata["productionMetadataChecked"] as? Bool)
                        let productionExempt = (row["productionFilterExempt"] as? Bool)
                            ?? (row["production_filter_exempt"] as? Bool)
                            ?? (metadata["productionFilterExempt"] as? Bool) ?? false
                        let production = localStringValues(row["productionCompanies"] ?? row["production_companies"]
                            ?? row["productionNetworks"] ?? row["production_networks"]
                            ?? row["productionStudios"] ?? row["production_studios"]
                            ?? metadata["productionCompanies"] ?? metadata["productionStudios"])
                        if !productionExempt && (productionChecked != true || production.isEmpty) { return false }
                    }
                    return true
                }
                let sortValue = mediaType == "anime"
                    ? (effectiveFilters["animeSort"] as? String ?? effectiveFilters["sortBy"] as? String)
                    : effectiveFilters["sortBy"] as? String
                switch sortValue?.lowercased() {
                case "rating", "top_rated":
                    filteredRows.sort { (localNumber($0["rating"], $0["vote_average"]) ?? 0) > (localNumber($1["rating"], $1["vote_average"]) ?? 0) }
                case "popular", "popularity":
                    filteredRows.sort { (localNumber($0["popularity"]) ?? 0) > (localNumber($1["popularity"]) ?? 0) }
                case "oldest", "release_date_asc":
                    filteredRows.sort { localDate($0) < localDate($1) }
                default:
                    filteredRows.sort { localDate($0) > localDate($1) }
                }
                let offset = max(0, page - 1) * 50
                let pageRows = Array(filteredRows.dropFirst(offset).prefix(50))
                let mapped = Self.mapResults(pageRows, requestedMediaType: mediaType)
                lastSearchSucceeded = true
                Logger.shared.log("Local SQLite browse \(mediaType) page=\(page) returned=\(mapped.count) total=\(filteredRows.count)", type: "Catalog")
                return EclipseServerBrowseResponse(results: mapped, hasMore: offset + pageRows.count < filteredRows.count, isPartial: false, warnings: [])
            } catch {
                Logger.shared.log("Local SQLite browse failed; falling back to catalogue API: \(error.localizedDescription)", type: "Catalog")
            }
        }
        // /api/v1/catalogue is the detail/listing gateway and does not apply
        // genre query parameters. The database's native filtered listing is
        // /api/v1/admin/titles; use it for catalogue pages, but keep detail
        // lookups on /api/v1/catalogue/{id}.
        var components = URLComponents(url: Self.databaseBrowseBaseURL.appendingPathComponent("api/v1/admin/titles"), resolvingAgainstBaseURL: false)
        var queryItems = [
            URLQueryItem(name: "type", value: databaseType),
            URLQueryItem(name: "page", value: String(max(1, page))),
            URLQueryItem(name: "limit", value: "50"),
            URLQueryItem(name: "status", value: "published"),
            URLQueryItem(name: "includeDetails", value: "0")
        ]
        queryItems += expanded(selectedGenres).map { URLQueryItem(name: "includeGenre", value: $0) }
        queryItems += expanded(excludedGenres).map { URLQueryItem(name: "excludeGenre", value: $0) }

        // Keep catalogue preferences in the database query rather than
        // applying a second eligibility filter to the returned catalogue page.
        let sortValue = mediaType == "anime"
            ? (effectiveFilters["animeSort"] as? String ?? effectiveFilters["sortBy"] as? String)
            : effectiveFilters["sortBy"] as? String
        if let sortValue, !sortValue.isEmpty {
            queryItems.append(URLQueryItem(name: "sortBy", value: sortValue))
        }
        let selectedYears = effectiveFilters["selectedYears"] as? [Int] ?? []
        let excludedYears = effectiveFilters["excludedYears"] as? [Int] ?? []
        queryItems += selectedYears.map { URLQueryItem(name: "year", value: String($0)) }
        queryItems += excludedYears.map { URLQueryItem(name: "excludeYear", value: String($0)) }
        let countries = effectiveFilters["originCountries"] as? [String] ?? []
        queryItems += countries.map { URLQueryItem(name: "country", value: $0) }
        if let rating = effectiveFilters["voteAverageGte"] as? NSNumber {
            queryItems.append(URLQueryItem(name: "ratingGte", value: rating.stringValue))
        } else if let rating = effectiveFilters["voteAverageGte"] as? Double {
            queryItems.append(URLQueryItem(name: "ratingGte", value: String(rating)))
        }
        if let minimumVotes = effectiveFilters["minimumVoteCount"] as? Int {
            queryItems.append(URLQueryItem(name: "minimumVoteCount", value: String(minimumVotes)))
        }
        if let ageRating = effectiveFilters["browseAgeRating"] as? String, ageRating != "all" {
            queryItems.append(URLQueryItem(name: "ageRating", value: ageRating))
        }
        components?.queryItems = queryItems
        guard let url = components?.url else { return nil }
        do {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 25
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = root["items"] as? [[String: Any]] else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let body = String(data: Data(data.prefix(900)), encoding: .utf8) ?? ""
                Logger.shared.log("Database catalogue HTTP \(status) for \(databaseType): \(body)", type: "Catalog")
                lastSearchSucceeded = false
                return nil
            }
            var mapped = Self.mapResults(rows, requestedMediaType: mediaType)
            // A missing thumbnail is filled only with an English title-bearing
            // Full-HD TMDB poster. Do not substitute AniList/Kitsu covers or
            // unlabelled TMDB artwork for catalogue cards.
            let posterFallbacks: [(index: Int, tmdbID: Int, resourceType: String)] =
                mapped.enumerated().compactMap { index, result in
                    guard result.posterURL == nil, let tmdbID = result.catalogueTMDBID,
                          tmdbID > 0 else { return nil }
                    var metadata: [String: Any] = [:]
                    if let raw = result.catalogueMetadataJSON?.data(using: .utf8),
                       let parsed = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] {
                        metadata = parsed
                    }
                    let sourceType = String(describing: metadata["tmdbMediaType"] ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let resourceType = sourceType == "movie" ? "movie" : "tv"
                    return (index, tmdbID, resourceType)
                }
            if !posterFallbacks.isEmpty {
                await withTaskGroup(of: (Int, String?).self) { group in
                    for fallback in posterFallbacks {
                        group.addTask {
                            let artwork = await TMDBService.shared.getEnglishFullHDTitlePoster(
                                id: fallback.tmdbID, mediaType: fallback.resourceType
                            )
                            return (fallback.index, artwork)
                        }
                    }
                    for await (index, artwork) in group {
                        guard let artwork else { continue }
                        mapped[index] = mapped[index].withAnimeArtworkURL(artwork.url)
                        if let databaseID = mapped[index].databaseId {
                            let localMediaType = mapped[index].mediaType == "anime" ? "anime" : "series"
                            try? await EclipseLocalCatalogueDatabase.shared.updateTitlePoster(
                                databaseID: databaseID, mediaType: localMediaType,
                                posterURL: artwork.url, width: artwork.width, height: artwork.height
                            )
                        }
                    }
                }
            }
            let total = (root["total"] as? NSNumber)?.intValue ?? (root["total"] as? Int ?? mapped.count)
            let currentPage = (root["page"] as? NSNumber)?.intValue ?? (root["page"] as? Int ?? max(1, page))
            let limit = (root["limit"] as? NSNumber)?.intValue ?? (root["limit"] as? Int ?? 50)
            let hasMore = currentPage * max(1, limit) < total
            lastSearchSucceeded = true
            Logger.shared.log(
                "Database browse " + databaseType + " page=" + String(currentPage)
                    + " mapped=" + String(mapped.count) + "/" + String(rows.count)
                    + " total=" + String(total) + " includeGenres=" + String(expanded(selectedGenres).count)
                    + " excludeGenres=" + String(expanded(excludedGenres).count),
                type: "Catalog"
            )
            return EclipseServerBrowseResponse(results: mapped, hasMore: hasMore, isPartial: false, warnings: [])
        } catch {
            lastSearchSucceeded = false
            Logger.shared.log("Database catalogue request failed for \(databaseType): \(error.localizedDescription)", type: "Catalog")
            return nil
        }
    }

    private func browseUpcomingFromTMDB(
        mediaType: String,
        page: Int,
        filters: [String: Any]
    ) async -> EclipseServerBrowseResponse? {
        do {
            let isAnime = mediaType == "anime"
            // Upcoming is a distinct TMDB discovery source for both categories.
            // It intentionally bypasses the imported database and all catalogue
            // filters except the user's configured age-rating preferences.
            let shows = try await TMDBService.shared.getUpcomingTVShows(
                page: page,
                animeOnly: isAnime
            )
            var results = shows.map { show -> TMDBSearchResult in
                let result = show.asSearchResult
                guard isAnime else { return result }
                return TMDBSearchResult(
                    id: result.id, mediaType: result.mediaType, title: result.title, name: result.name,
                    originalName: result.originalName, overview: result.overview, posterPath: result.posterPath,
                    posterURL: result.posterURL, heroArtworkURL: result.heroArtworkURL, titleLogoURL: result.titleLogoURL,
                    backdropPath: result.backdropPath, releaseDate: result.releaseDate, firstAirDate: result.firstAirDate,
                    voteAverage: result.voteAverage, popularity: result.popularity, adult: result.adult,
                    genreIds: result.genreIds, genreNames: result.genreNames, originalLanguage: result.originalLanguage,
                    originCountry: result.originCountry, voteCount: result.voteCount, isAnimeHint: true
                )
            }

            // Apply the user's genre preferences locally for Upcoming. TMDB
            // remains the source for discovery, but its results are not genre-
            // filtered server-side. This keeps Upcoming independent of the
            // imported database while preserving the same genre selections.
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
            func normalizedGenre(_ value: String) -> String {
                value.trimmingCharacters(in: .whitespacesAndNewlines)
                    .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            }
            let includedGenres = isAnime
                ? ((filters["animeGenres"] as? [String]) ?? [])
                : ((filters["includedGenreNames"] as? [String]) ?? [])
            let excludedGenres = isAnime
                ? ((filters["excludedAnimeGenres"] as? [String]) ?? [])
                : ((filters["excludedGenreNames"] as? [String]) ?? [])
            let includedKeywords = isAnime ? ((filters["animeKeywords"] as? [String]) ?? []) : []
            let excludedKeywords = isAnime ? ((filters["excludedAnimeKeywords"] as? [String]) ?? []) : []
            let includeGenreKeys = includedGenres.map(normalizedGenre).filter { !$0.isEmpty }
            let excludeGenreKeys = excludedGenres.map(normalizedGenre).filter { !$0.isEmpty }
            let includeKeywordKeys = includedKeywords.map(normalizedGenre).filter { !$0.isEmpty }
            let excludeKeywordKeys = excludedKeywords.map(normalizedGenre).filter { !$0.isEmpty }

            if !includeGenreKeys.isEmpty || !excludeGenreKeys.isEmpty
                || !includeKeywordKeys.isEmpty || !excludeKeywordKeys.isEmpty {
                results = results.filter { result in
                    let names = (result.genreIds ?? []).compactMap { genreNamesByTMDBID[$0] }
                        .map(normalizedGenre)
                    let searchableText = normalizedGenre([
                        result.displayTitle, result.originalName ?? "", result.overview ?? ""
                    ].joined(separator: " "))
                    let matchesIncludedGenre = includeGenreKeys.contains(where: { key in
                        names.contains(where: { $0 == key || $0.contains(key) || key.contains($0) })
                    })
                    let matchesIncludedKeyword = includeKeywordKeys.contains(where: { searchableText.contains($0) })
                    if (!includeGenreKeys.isEmpty || !includeKeywordKeys.isEmpty)
                        && !matchesIncludedGenre && !matchesIncludedKeyword {
                        return false
                    }
                    if excludeGenreKeys.contains(where: { key in
                        names.contains(where: { $0 == key || $0.contains(key) || key.contains($0) })
                    }) { return false }
                    if excludeKeywordKeys.contains(where: searchableText.contains) {
                        return false
                    }
                    return true
                }
            }

            // Resolve TMDB TV certifications in batches before applying the
            // only allowed Upcoming filter. Anime uses the anime-specific age
            // preference threshold, but still obtains its age data from TMDB.
            await TMDBMaturityRatingStore.shared.resolve(
                results.map { (isMovie: false, id: $0.id) }
            )
            let defaults = ProfileSettingsStore.active
            let hideAllAges = defaults.bool(forKey: isAnime
                ? "catalogHideAllAgesAnime" : "catalogHideAllAgesSeries")
            let hideBelowMinimum: Bool
            if isAnime {
                hideBelowMinimum = defaults.bool(forKey: "catalogHideBelowPG13Anime")
            } else {
                let key = "catalogHideBelowTV14Shows"
                hideBelowMinimum = (defaults.object(forKey: key) as? Bool)
                    ?? true
            }
            let minimum: MaturityRating? = hideBelowMinimum
                ? (isAnime ? .teen : .age14) : nil
            let mediaTypeKey = isAnime ? "anime" : "series"
            let selectedAgeRaw = BrowseFilterPreferences.load(
                profile: ProfileManager.shared.activeProfileID
            )?.configurationsByMediaType[mediaTypeKey]?.ageRatingRawValue
            let selectedAge = BrowseAgeRating(rawValue: selectedAgeRaw ?? "") ?? .all

            results = results.filter { result in
                guard let rating = TMDBMaturityRatingStore.shared.rating(
                    isMovie: false,
                    id: result.id
                ), rating != .unknown else {
                    // A missing certification is not proof of eligibility when
                    // an age preference is active. With no age restrictions,
                    // keep the announced title visible.
                    return minimum == nil && !hideAllAges && selectedAge == .all
                }
                if hideAllAges && rating == .general { return false }
                if let minimum, rating < minimum { return false }
                return BrowsePendingAgeRatingPolicy.shouldInclude(
                    rating: rating,
                    isAdult: result.adult == true,
                    selected: selectedAge
                )
            }

            lastSearchSucceeded = true
            return EclipseServerBrowseResponse(
                results: results,
                hasMore: shows.count >= 20,
                isPartial: false,
                warnings: []
            )
        } catch {
            lastSearchSucceeded = false
            Logger.shared.log("TMDB upcoming browse failed for \(mediaType): \(error.localizedDescription)", type: "Catalog")
            return nil
        }
    }

    /// Fetches the server-owned schedule. All provider aggregation and
    /// eligibility filtering happen before these rows reach the iOS client.
    func schedule(
        mediaTypes: [String],
        dayCount: Int,
        timezone: String,
        dateKind: String,
        anilistID: Int? = nil,
        malID: Int? = nil,
        libraryAnimeHints: [EclipseServerLibraryAnimeHint] = [],
        maxPages: Int = 1
    ) async -> EclipseServerScheduleResponse? {
        // Schedule uses a versioned endpoint contract and does not depend on
        // the advisory manifest. Never block its first response on the cold
        // manifest request (which has a 12-second timeout).
        guard !mediaTypes.isEmpty else {
            return EclipseServerScheduleResponse(rows: [], isPartial: false, warnings: [], pagesFetched: 0, successfulSources: [], authoritativeSources: [], episodeEvidence: [], verificationPending: false)
        }
        let preferences = await Self.currentPreferences()
        let preferencesData = try? JSONSerialization.data(withJSONObject: preferences, options: [.sortedKeys])
        let preferencesJSON = preferencesData.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let scheduleTimeZone = TimeZone(identifier: timezone) ?? .current
        formatter.timeZone = scheduleTimeZone
        formatter.dateFormat = "yyyy-MM-dd"
        let today = formatter.string(from: Date())
        var scheduleCalendar = Calendar(identifier: .gregorian)
        scheduleCalendar.timeZone = scheduleTimeZone
        let end = scheduleCalendar.date(byAdding: .day, value: max(1, min(dayCount, 62)) - 1, to: formatter.date(from: today) ?? Date()) ?? Date()
        let to = formatter.string(from: end)
        var page = 1
        var output: [[String: Any]] = []
        var episodeEvidence: [[String: Any]] = []
        var verificationPending = false
        var isPartial = false
        var warnings = Set<String>()
        var pagesFetched = 0
        var successfulSourceNames = Set<String>()
        var authoritativeSourceNames = Set<String>()
        repeat {
            var components = URLComponents(url: baseURL.appendingPathComponent("/api/v1/catalog/schedule"), resolvingAgainstBaseURL: false)
            var queryItems = [
                URLQueryItem(name: "from", value: today),
                URLQueryItem(name: "to", value: to),
                URLQueryItem(name: "timezone", value: timezone),
                URLQueryItem(name: "mediaType", value: mediaTypes.joined(separator: ",")),
                URLQueryItem(name: "languages", value: "en,es"),
                URLQueryItem(name: "dateKind", value: dateKind),
                URLQueryItem(name: "minYear", value: "1994"),
                URLQueryItem(name: "preferences", value: preferencesJSON),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "pageSize", value: "50")
            ]
            if let anilistID, anilistID > 0 {
                queryItems.append(URLQueryItem(name: "anilistId", value: String(anilistID)))
            }
            if let malID, malID > 0 {
                queryItems.append(URLQueryItem(name: "malId", value: String(malID)))
            }
            components?.queryItems = queryItems
            guard let url = components?.url else {
                if page == 1 { return nil }
                isPartial = true
                warnings.insert("pagination_incomplete")
                break
            }
            do {
                var request = URLRequest(url: url)
                request.httpMethod = libraryAnimeHints.isEmpty ? "GET" : "POST"
                request.timeoutInterval = 45
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                if !libraryAnimeHints.isEmpty {
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.httpBody = try JSONEncoder().encode(["libraryAnime": Array(libraryAnimeHints.prefix(40))])
                }
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    Logger.shared.log("Server schedule \(dateKind) returned a non-HTTP response.", type: "Catalog")
                    if page == 1 { return nil }
                    isPartial = true
                    warnings.insert("pagination_incomplete")
                    break
                }
                guard (200..<300).contains(http.statusCode) else {
                    let body = String(data: Data(data.prefix(900)), encoding: .utf8) ?? ""
                    Logger.shared.log("Server schedule \(dateKind) HTTP \(http.statusCode): \(body)", type: "Catalog")
                    if page == 1 { return nil }
                    isPartial = true
                    warnings.insert("pagination_incomplete")
                    break
                }
                guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rows = root["results"] as? [[String: Any]],
                      let pagination = root["pagination"] as? [String: Any],
                      ((pagination["page"] as? Int).map { $0 == page } ?? true),
                      ((pagination["pageSize"] as? Int).map { (1...50).contains($0) } ?? true) else {
                    let version = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["serverVersion"] as? String ?? "unknown"
                    Logger.shared.log("Server schedule \(dateKind) response contract mismatch on page \(page), version \(version).", type: "Catalog")
                    if page == 1 { return nil }
                    isPartial = true
                    warnings.insert("pagination_incomplete")
                    break
                }
                pagesFetched += 1
                output.append(contentsOf: rows)
                episodeEvidence.append(contentsOf: root["episodeEvidence"] as? [[String: Any]] ?? [])
                verificationPending = verificationPending || root["verificationPending"] as? Bool == true
                successfulSourceNames.formUnion(root["successfulSources"] as? [String] ?? [])
                authoritativeSourceNames.formUnion(root["authoritativeSources"] as? [String] ?? [])
                if root["partial"] as? Bool == true { isPartial = true }
                for warning in (root["warnings"] as? [String] ?? []) { warnings.insert(warning) }
                guard pagination["hasMore"] as? Bool == true else { break }
                // Schedule renders the first 50 results for each media type
                // immediately. Do not block the calendar while chasing an
                // expanding provider total across many sequential pages.
                if pagesFetched >= max(1, min(maxPages, 10)) {
                    isPartial = true
                    warnings.insert("pagination_deferred")
                    break
                }
                guard page < 100, !rows.isEmpty else {
                    isPartial = true
                    warnings.insert("pagination_incomplete")
                    break
                }
                let nextPage = pagination["nextPage"] as? Int ?? (page + 1)
                guard nextPage > page, nextPage <= 100 else {
                    isPartial = true
                    warnings.insert("pagination_incomplete")
                    break
                }
                page = nextPage
            } catch {
                Logger.shared.log("Server schedule \(dateKind) request failed: \(error.localizedDescription)", type: "Catalog")
                if page == 1 { return nil }
                isPartial = true
                warnings.insert("pagination_incomplete")
                break
            }
        } while true
        return EclipseServerScheduleResponse(
            rows: output,
            isPartial: isPartial,
            warnings: warnings.sorted(),
            pagesFetched: pagesFetched,
            successfulSources: successfulSourceNames,
            authoritativeSources: authoritativeSourceNames,
            episodeEvidence: episodeEvidence,
            verificationPending: verificationPending
        )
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

    /// Resolves anime age certification through the server-owned provider chain.
    func fetchAnimeAgeRating(anilistID: Int?, malID: Int?, title: String? = nil, year: Int? = nil) async -> MaturityRating? {
        let titleQuery = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard (anilistID ?? 0) > 0 || (malID ?? 0) > 0 || !titleQuery.isEmpty else { return nil }
        do {
            var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/provider/anime-age"))
            request.httpMethod = "POST"
            request.timeoutInterval = 12
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            var body: [String: Any] = [:]
            if let anilistID, anilistID > 0 { body["anilistID"] = anilistID }
            if let malID, malID > 0 { body["malID"] = malID }
            if !titleQuery.isEmpty { body["title"] = titleQuery }
            if let year, (1900...2100).contains(year) { body["year"] = year }
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let certification = root["ageRating"] as? String,
                  !certification.isEmpty else { return nil }
            return MaturityRating.ratingForFiltering(certification: certification)
        } catch {
            Logger.shared.log("Server anime age metadata unavailable: \(error.localizedDescription)", type: "Anime")
            return nil
        }
    }

    /// Inspect the opened database-owned title using the on-device maintenance worker.
    /// No remote maintenance process is invoked.
    func triggerEpisodeMaintenance(mediaType: String, databaseID: Int) async {
        guard ["anime", "series"].contains(mediaType), databaseID > 0 else { return }
        let succeeded = await EclipseInAppCatalogueMaintenance.shared.runBatch(
            limitPerMediaType: 1, targetMediaType: mediaType, targetTitleID: databaseID
        )
        Logger.shared.log(
            "On-device detail maintenance for \(mediaType):\(databaseID) \(succeeded ? "completed" : "will retry").",
            type: "Catalog"
        )
    }


    /// Resolve title-free detail hero artwork through the server-owned provider chain.
    func fetchTitlelessArtwork(mediaType: String, id: Int, title: String? = nil, malId: Int? = nil) async -> String? {
        guard ["movie", "series", "anime"].contains(mediaType), id > 0 else { return nil }
        do {
            var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/catalog/artwork"))
            request.httpMethod = "POST"
            request.timeoutInterval = 12
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            var body: [String: Any] = ["mediaType": mediaType, "id": id]
            if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { body["title"] = title }
            if let malId, malId > 0 { body["malId"] = malId }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  root["titleless"] as? Bool == true,
                  let raw = root["url"] as? String,
                  let url = URL(string: raw),
                  url.scheme?.lowercased() == "https",
                  url.host?.isEmpty == false else { return nil }
            return url.absoluteString
        } catch {
            Logger.shared.log("Server titleless artwork lookup failed: \(error.localizedDescription)", type: "TMDB")
            return nil
        }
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
            request.httpBody = try JSONSerialization.data(withJSONObject: ["type": mediaType, "id": id])
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            return data
        } catch { return nil }
    }

    func fetchTVMazeProvider(imdbID: String?, tvdbID: Int?) async -> Data? {
        var body: [String: Any] = [:]
        if let imdbID, imdbID.range(of: #"^tt[0-9]{7,12}$"#, options: .regularExpression) != nil {
            body["imdbID"] = imdbID
        } else if let tvdbID, tvdbID > 0 {
            body["tvdbID"] = tvdbID
        } else { return nil }
        do {
            var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/provider/tvmaze"))
            request.httpMethod = "POST"
            request.timeoutInterval = 12
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            return data
        } catch { return nil }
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

    /// Refresh the server manifest and immediately send the active profile's
    /// content and saved per-media Browse preferences after app launch/foreground.
    /// A short coalescing window prevents duplicate snapshots from onAppear and
    /// scenePhase callbacks for the same activation.
    func refreshOnAppLaunch() async {
        let now = Date()
        if let lastLaunchPreferenceSyncAt, now.timeIntervalSince(lastLaunchPreferenceSyncAt) < 5 {
            return
        }
        lastLaunchPreferenceSyncAt = now
        launchGeneration = UUID().uuidString
        let manifestRefresh = Task { await self.refreshManifestIfNeeded(force: true) }

        let preferences = await Self.currentPreferences()
        let browsingPreferences: [String: Any] = await MainActor.run {
            guard let saved = BrowseFilterPreferences.load(profile: ProfileManager.shared.activeProfileID),
                  let data = try? JSONEncoder().encode(saved),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return [:]
            }
            return object
        }
        let preferenceSnapshot: [String: Any] = [
            "preferences": preferences,
            "browsingPreferences": browsingPreferences
        ]

        do {
            var request = URLRequest(url: baseURL.appendingPathComponent("/api/v1/catalog/preferences"))
            request.httpMethod = "POST"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 12
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            request.httpBody = try JSONSerialization.data(withJSONObject: preferenceSnapshot, options: [.sortedKeys])
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               root["accepted"] as? Bool == true {
                let received = root["received"] as? [String: Any] ?? [:]
                let contentReceived = received["contentPreferences"] as? Bool == true
                let browsingReceived = received["browsingPreferences"] as? Bool == true
                Logger.shared.log(
                    "Server synchronized launch preferences: content=\(contentReceived), browsing=\(browsingReceived).",
                    type: "Catalog"
                )
            } else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                Logger.shared.log("Server did not accept the launch preference snapshot (HTTP \(status)); continuing with database persistence.", type: "Catalog")
            }
        } catch {
            Logger.shared.log("Server launch preference synchronization failed: \(error.localizedDescription)", type: "Catalog")
        }

        // Persist the same active profile snapshot in the database workspace.
        // The provider API has no DATABASE_URL in this deployment, while the
        // database browse service owns the shared PostgreSQL connection used
        // by the maintenance job.
        do {
            var databaseRequest = URLRequest(
                url: Self.databaseBrowseBaseURL.appendingPathComponent("/api/v1/catalogue/preferences")
            )
            databaseRequest.httpMethod = "POST"
            databaseRequest.cachePolicy = .reloadIgnoringLocalCacheData
            databaseRequest.timeoutInterval = 12
            databaseRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            databaseRequest.setValue("application/json", forHTTPHeaderField: "Accept")
            databaseRequest.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            databaseRequest.httpBody = try JSONSerialization.data(withJSONObject: preferenceSnapshot, options: [.sortedKeys])
            let (databaseData, databaseResponse) = try await URLSession.shared.data(for: databaseRequest)
            guard let databaseHTTP = databaseResponse as? HTTPURLResponse,
                  (200..<300).contains(databaseHTTP.statusCode),
                  let databaseRoot = try JSONSerialization.jsonObject(with: databaseData) as? [String: Any],
                  databaseRoot["accepted"] as? Bool == true,
                  databaseRoot["preferenceSnapshotPersisted"] as? Bool == true else {
                let status = (databaseResponse as? HTTPURLResponse)?.statusCode ?? 0
                Logger.shared.log("Database did not persist the launch preference snapshot (HTTP \(status)).", type: "Catalog")
                return
            }
            Logger.shared.log(
                "Database persisted launch preferences (revision \(databaseRoot["preferenceRevision"] ?? "unknown")).",
                type: "Catalog"
            )
        } catch {
            Logger.shared.log("Database launch preference persistence failed: \(error.localizedDescription)", type: "Catalog")
        }
        await manifestRefresh.value
    }

    private func refreshManifestIfNeeded(force: Bool = false) async {
        let interval = max(60, manifest?.refresh?.intervalSeconds ?? 300)
        if manifestRefreshInFlight { return }
        if !force, let manifestFetchedAt, Date().timeIntervalSince(manifestFetchedAt) < TimeInterval(interval), manifest != nil {
            return
        }
        manifestRefreshInFlight = true
        defer { manifestRefreshInFlight = false }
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
            let kidsMode = ProfileManager.shared.isKidsModeActive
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
            if kidsMode {
                ageRatings["movie"] = "PG-13"
                ageRatings["series"] = "PG-13"
                ageRatings["anime"] = "PG-13"
            }

            var excluded: [String] = []
            if defaults.bool(forKey: "catalogHideHentai") { excluded.append("hentai") }
            if defaults.bool(forKey: "catalogHideYuri") { excluded.append("yuri") }
            if defaults.bool(forKey: "catalogHideYaoi") { excluded.append("yaoi") }
            if TMDBContentFilter.shared.filterHorror { excluded.append("horror") }
            if kidsMode {
                excluded.append(contentsOf: ["horror", "thriller", "crime", "war", "mystery", "war politics"])
            }

            var preferences: [String: Any] = [
                "kidsMode": kidsMode,
                "audioLanguages": audioLanguages,
                "animeDubLanguages": selectedAudioLanguages,
                "minimumAgeRatingByMediaType": ageRatings,
                "includeSpecials": !defaults.bool(forKey: "catalogHideAnimeSpecialsAndOVAs"),
                "includeOVAs": !defaults.bool(forKey: "catalogHideAnimeSpecialsAndOVAs"),
                "includeFanmade": !defaults.bool(forKey: "catalogHideUnofficialContent"),
                "excludedCategories": excluded,
                // Upcoming titles are excluded by default. An explicit
                // per-catalogue Browse upcoming filter overrides this server-side.
                "includeUpcoming": false,
                "includeUpcomingByMediaType": [
                    "anime": false,
                    "movie": false,
                    "series": false
                ]
            ]
            // Enforce the catalogue-wide minimum independently of local
            // settings so every request uses the same release-year boundary.
            preferences["minimumReleaseYearByMediaType"] = [
                "anime": 1994,
                "movie": 1994,
                "series": 1994
            ]
            // Do not serialize legacy original-language preferences. The fixed
            // English/Spanish audio eligibility is independent from browse
            // origin-country selection, which is sent as originCountries.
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
        rows.compactMap { row -> TMDBSearchResult? in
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
            let sourceIDs = (row["sourceIds"] as? [String: Any])
                ?? (row["source_ids"] as? [String: Any])
                ?? (row["ids"] as? [String: Any])
                ?? [:]
            let sourceTMDBID = (sourceIDs["tmdb"] as? NSNumber)?.intValue
                ?? (sourceIDs["tmdb"] as? String).flatMap(Int.init)
            // The catalogue API may return metadata as JSONB or as a serialized JSON string.
            // Decode both before reading AniList IDs so the canonical mapping is not lost
            // merely because the database driver stringified the JSON column.
            let metadataIdentity: [String: Any] = {
                if let object = row["metadata"] as? [String: Any] { return object }
                if let raw = row["metadata"] as? String,
                   let data = raw.data(using: .utf8),
                   let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    return object
                }
                return [:]
            }()
            let metadataIDs = (metadataIdentity["ids"] as? [String: Any]) ?? [:]
            func sourceIdentifier(_ values: [String: Any], key: String) -> Int? {
                guard let value = values[key], !(value is NSNull) else { return nil }
                if let number = value as? NSNumber { return number.intValue }
                if let string = value as? String { return Int(string) }
                return nil
            }
            let sourceAniListFromSourceIDs = sourceIdentifier(sourceIDs, key: "anilist")
                ?? sourceIdentifier(sourceIDs, key: "anilist_id")
            let sourceAniListFromRow = sourceIdentifier(row, key: "anilistId")
                ?? sourceIdentifier(row, key: "anilist_id")
            let nestedAniList = (metadataIdentity["anilist"] as? [String: Any]) ?? [:]
            let sourceAniListFromMetadata = sourceIdentifier(metadataIDs, key: "anilist")
                ?? sourceIdentifier(metadataIDs, key: "anilistId")
                ?? sourceIdentifier(metadataIdentity, key: "anilistId")
                ?? sourceIdentifier(metadataIdentity, key: "anilist_id")
                ?? sourceIdentifier(nestedAniList, key: "id")
            let sourceAniListID = sourceAniListFromSourceIDs
                ?? sourceAniListFromRow
                ?? sourceAniListFromMetadata
            let sourceMALID = (sourceIDs["mal"] as? NSNumber)?.intValue
                ?? (sourceIDs["mal"] as? String).flatMap(Int.init)
                ?? (row["malId"] as? NSNumber)?.intValue
                ?? (row["mal_id"] as? String).flatMap(Int.init)
            let sourceKitsuID = (sourceIDs["kitsu"] as? NSNumber)?.intValue
                ?? (sourceIDs["kitsu"] as? String).flatMap(Int.init)
            let databaseID = string("databaseId", "database_id")
                ?? row["id"].map { String(describing: $0) }
            let rawID = integer("tmdbId", "tmdb_id") ?? sourceTMDBID ?? integer("id")
            let rawType = string("mediaType", "media_type", "type") ?? ""
            func catalogueInt(_ value: Any?) -> Int? {
                if let value = value as? Int { return value }
                if let value = value as? NSNumber { return value.intValue }
                if let value = value as? String { return Int(value) }
                return nil
            }
            func catalogueString(_ value: Any?) -> String? {
                guard let value, !(value is NSNull) else { return nil }
                return value as? String ?? String(describing: value)
            }
            let catalogueSeasonRows = (row["seasons"] as? [[String: Any]]) ?? []
            var catalogueEpisodeRows = (row["allEpisodes"] as? [[String: Any]])
                ?? (row["all_episodes"] as? [[String: Any]])
                ?? (row["episodes"] as? [[String: Any]])
                ?? []
            // Some database detail responses keep episode arrays nested under
            // each season instead of returning a flattened allEpisodes array.
            // Include those already-saved database rows as well, carrying down
            // their parent season number; never synthesize episodes from TMDB.
            for season in catalogueSeasonRows {
                let seasonNumber = catalogueInt(season["season_number"] ?? season["seasonNumber"] ?? season["season"])
                let nestedEpisodes = (season["episodes"] as? [[String: Any]])
                    ?? (season["allEpisodes"] as? [[String: Any]])
                    ?? (season["all_episodes"] as? [[String: Any]])
                    ?? []
                for var episode in nestedEpisodes {
                    if episode["season_number"] == nil && episode["seasonNumber"] == nil {
                        episode["season_number"] = seasonNumber
                    }
                    catalogueEpisodeRows.append(episode)
                }
            }
            var seenCatalogueEpisodeKeys = Set<String>()
            catalogueEpisodeRows = catalogueEpisodeRows.filter { episode in
                let season = catalogueInt(episode["season_number"] ?? episode["seasonNumber"]) ?? 0
                let number = catalogueInt(episode["episode_number"] ?? episode["episodeNumber"] ?? episode["number"] ?? episode["episode_no"] ?? episode["episodeNo"]) ?? 0
                let id = catalogueString(episode["id"]) ?? ""
                let key = season > 0 && number > 0 ? "\(season):\(number)" : "id:\(id)"
                return !key.hasSuffix(":0") && !key.isEmpty && seenCatalogueEpisodeKeys.insert(key).inserted
            }
            func nestedArtwork(_ value: Any?) -> [String: Any] {
                (value as? [String: Any]) ?? [:]
            }
            func catalogueArtworkURL(_ value: Any?, depth: Int = 0) -> String? {
                guard depth < 4, let value, !(value is NSNull) else { return nil }
                if let raw = value as? String {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return nil }
                    if let url = URL(string: trimmed),
                       ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                       url.host != nil { return url.absoluteString }
                    return nil
                }
                if let object = value as? [String: Any] {
                    for key in ["url", "signedUrl", "signed_url", "publicUrl", "public_url",
                                "downloadUrl", "download_url", "src", "uri", "href", "value"] {
                        if let resolved = catalogueArtworkURL(object[key], depth: depth + 1) { return resolved }
                    }
                }
                return nil
            }
            func firstCatalogueString(_ dictionaries: [[String: Any]], _ keys: String...) -> String? {
                for dictionary in dictionaries {
                    for key in keys {
                        if let value = catalogueArtworkURL(dictionary[key]), !value.isEmpty { return value }
                    }
                }
                return nil
            }
            let catalogueSeasons = catalogueSeasonRows.map { season in
                let seasonArtwork = nestedArtwork(season["artwork"])
                let seasonSources = nestedArtwork(season["sourceIds"] ?? season["source_ids"])
                let seasonMetadata = nestedArtwork(season["metadata"])
                return TMDBCatalogueSeason(
                    id: catalogueInt(season["id"]),
                    seasonNumber: catalogueInt(season["season_number"] ?? season["seasonNumber"] ?? season["season"]),
                    name: catalogueString(season["season_title"] ?? season["name"] ?? season["title"]),
                    episodeCount: catalogueInt(season["episode_count"] ?? season["episodeCount"] ?? season["episodesCount"] ?? season["totalEpisodes"]),
                    airDate: catalogueString(season["release_date"] ?? season["air_date"] ?? season["airDate"]),
                    runtimeMinutes: catalogueInt(season["runtime_minutes"] ?? season["runtimeMinutes"]),
                    posterURL: firstCatalogueString([season, seasonArtwork, seasonSources, seasonMetadata],
                        "posterURL", "posterUrl", "poster_url", "poster", "posterAsset", "poster_asset",
                        "seasonPosterURL", "seasonPosterUrl", "season_poster_url", "seasonPoster", "season_poster",
                        "thumbnailURL", "thumbnailUrl", "thumbnail", "imageURL", "imageUrl", "image", "url"),
                    heroURL: firstCatalogueString([season, seasonArtwork, seasonSources, seasonMetadata],
                        "heroURL", "heroUrl", "hero_url", "hero", "heroAsset", "hero_asset",
                        "backdropURL", "backdropUrl", "backdrop_url", "backdrop", "bannerURL", "bannerUrl", "banner")
                )
            }
            let catalogueEpisodes = catalogueEpisodeRows.map { episode in
                let episodeArtwork = nestedArtwork(episode["artwork"])
                let episodeSources = nestedArtwork(episode["sourceIds"] ?? episode["source_ids"])
                let episodeExternalIds = nestedArtwork(episode["external_ids"] ?? episode["externalIds"])
                let episodeMetadata = nestedArtwork(episode["metadata"])
                let episodeMetadataExternalIds = nestedArtwork(episodeMetadata["external_ids"] ?? episodeMetadata["externalIds"])
                return TMDBCatalogueEpisode(
                    id: catalogueInt(episode["id"]),
                    seasonNumber: catalogueInt(episode["season_number"] ?? episode["seasonNumber"] ?? episode["season"]),
                    episodeNumber: catalogueInt(episode["episode_number"] ?? episode["episodeNumber"] ?? episode["number"] ?? episode["episode_no"] ?? episode["episodeNo"]),
                    title: catalogueString(episode["title"] ?? episode["name"]),
                    synopsis: catalogueString(episode["synopsis"] ?? episode["overview"]),
                    airDate: catalogueString(episode["air_date"] ?? episode["airDate"]),
                    runtimeMinutes: catalogueInt(episode["runtime_minutes"] ?? episode["runtimeMinutes"]),
                    dubbed: episode["dubbed"] as? Bool,
                    dubProvider: catalogueString(episode["dub_provider"] ?? episode["dubProvider"]),
                    language: catalogueString(episode["language"]),
                    stillURL: firstCatalogueString([episode, episodeArtwork, episodeSources, episodeMetadata],
                        "stillURL", "stillUrl", "still_url", "still_url_signed", "still", "stillAsset", "still_asset",
                        "episodeStillURL", "episodeStillUrl", "episode_still_url", "episodeStill",
                        "imageURL", "imageUrl", "image", "thumbnail", "posterURL", "posterUrl", "poster_url", "url"),
                    thumbnailURL: firstCatalogueString([episode, episodeArtwork, episodeSources, episodeMetadata],
                        "thumbnailURL", "thumbnailUrl", "thumbnail_url", "thumbnail", "stillURL", "stillUrl", "still_url", "still"),
                    seasonPosterURL: firstCatalogueString([episode, episodeArtwork, episodeSources, episodeMetadata],
                        "seasonPosterURL", "seasonPosterUrl", "season_poster_url", "seasonPoster", "season_poster"),
                    seasonHeroURL: firstCatalogueString([episode, episodeArtwork, episodeSources, episodeMetadata],
                        "seasonHeroURL", "seasonHeroUrl", "season_hero_url", "seasonHero", "season_hero"),
                    imdbId: catalogueString(
                        episode["imdb_id"] ?? episode["imdbId"]
                            ?? episodeExternalIds["imdb_id"] ?? episodeExternalIds["imdbId"]
                            ?? episodeMetadata["imdb_id"] ?? episodeMetadata["imdbId"]
                            ?? episodeMetadataExternalIds["imdb_id"] ?? episodeMetadataExternalIds["imdbId"]
                            ?? episodeSources["imdb_id"] ?? episodeSources["imdbId"]
                    )
                )
            }
            let catalogueMetadataJSON: String? = {
                var metadata: [String: Any] = [:]
                if let raw = row["metadata"] as? String,
                   let data = raw.data(using: .utf8),
                   let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    metadata = parsed
                } else if let parsed = row["metadata"] as? [String: Any] {
                    metadata = parsed
                }
                // The database stores artwork separately from metadata. Fold
                // it into the detail payload so the app can use saved stills
                // without another provider lookup or exposing DB credentials.
                if let artwork = row["artwork"] as? [String: Any], !artwork.isEmpty {
                    metadata["artwork"] = artwork
                }
                for key in ["trailer", "trailerURL", "trailerUrl", "trailerKey", "trailerSite", "trailerName"] {
                    if metadata[key] == nil, let value = row[key], !(value is NSNull) {
                        metadata[key] = value
                    }
                }
                guard !metadata.isEmpty,
                      JSONSerialization.isValidJSONObject(metadata),
                      let data = try? JSONSerialization.data(withJSONObject: metadata, options: [.fragmentsAllowed, .sortedKeys]) else { return nil }
                return String(data: data, encoding: .utf8)
            }()

            let identityRow = (row["animeIdentitySeed"] as? [String: Any])
                ?? (row["anime_identity_seed"] as? [String: Any])
                ?? (metadataIdentity["animeIdentitySeed"] as? [String: Any])
                ?? (metadataIdentity["anime_identity_seed"] as? [String: Any])
            let format = identityRow?["format"] as? String
            let metadataMediaType = string("metadataMediaType", "metadata_media_type")
            let sourceText = (string("catalogSource", "catalog_source") ?? (sourceIDs["catalogSource"] as? String) ?? (sourceIDs["catalog_source"] as? String) ?? (sourceIDs["provider"] as? String) ?? "").lowercased()
            let isAnime = rawType.lowercased() == "anime"
                || sourceText.contains("anivault")
                || (rawType.isEmpty && (row["isAnime"] as? Bool == true || identityRow != nil))
            if requestedMediaType == "anime" && !isAnime { return nil }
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
            let mediaType = isAnime
                ? "anime"
                : (rawType == "movie" || format?.uppercased() == "MOVIE" || metadataMediaType == "movie" ? "movie" : "tv")
            let source: VerifiedCatalogSource?
            if sourceText.contains("anikoto") {
                source = .aniKoto
            } else if sourceText.contains("flixlatam") {
                source = .flixLatam
            } else if sourceText.contains("latam stream") || sourceText == "latam-stream" {
                source = .latamStream
            } else if sourceText.contains("ani") && sourceText.contains("english") {
                source = .aniDubEnglish
            } else if sourceText.contains("anime dbs") || sourceText.contains("animedbs") {
                source = .aniDubSpanish
            } else if sourceText.contains("anivault") {
                // Anivault is the active anime catalogue provider. Its IDs are
                // provider/AniList identities, never TMDB TV IDs.
                source = .aniDubEnglish
            } else if sourceText.contains("ani") && sourceText.contains("spanish") {
                source = .aniDubSpanish
            } else {
                source = nil
            }
            let genres = (row["genreIds"] as? [Int]) ?? (row["genre_ids"] as? [Int])
            let genreNames = (row["genres"] as? [String]) ?? (row["genreNames"] as? [String]) ?? []
            let animeSeed: AnimeMediaIdentitySeed? = isAnime ? { () -> AnimeMediaIdentitySeed? in
                let identity = identityRow ?? [:]
                let malId = sourceMALID ?? (identity["malId"] as? Int)
                let kitsuId = sourceKitsuID ?? (identity["kitsuId"] as? Int)
                // AniList is the canonical anime database key. Preserve its
                // exact stored ID even when older rows omit animeIdentitySeed.
                // Keep each fallback explicitly typed. The previous nil-coalescing
                // chain exceeded Swift's type-checking budget in Release archives.
                let franchiseRootAniListID: Int? = identity["franchiseRootId"] as? Int
                let storedAniListID: Int? = identity["anilistId"] as? Int
                let fallbackMALIdentity: Int? = malId.flatMap { value -> Int? in
                    guard value > 0 else { return nil }
                    return -value
                }
                let fallbackKitsuIdentity: Int? = kitsuId.flatMap { value -> Int? in
                    guard value > 0 else { return nil }
                    return -value
                }
                var anilistId: Int? = sourceAniListID
                if anilistId == nil { anilistId = franchiseRootAniListID }
                if anilistId == nil { anilistId = storedAniListID }
                if anilistId == nil { anilistId = fallbackMALIdentity }
                if anilistId == nil { anilistId = fallbackKitsuIdentity }
                guard let anilistId else { return nil }
                return AnimeMediaIdentitySeed(
                    anilistId: anilistId,
                    malId: malId,
                    kitsuId: kitsuId,
                    format: format,
                    animeTags: (identity["animeTags"] as? [String]) ?? (row["animeTags"] as? [String])
                )
            }() : nil
            let animeTags = isAnime ? ((row["animeTags"] as? [String]) ?? (identityRow?["animeTags"] as? [String])) : nil
            let metadataSources: [[String: Any]] = [
                metadataIdentity,
                metadataIdentity["tmdb"] as? [String: Any] ?? [:],
                metadataIdentity["tmdbMetadata"] as? [String: Any] ?? [:],
                metadataIdentity["tmdb_metadata"] as? [String: Any] ?? [:],
                metadataIdentity["details"] as? [String: Any] ?? [:],
                metadataIdentity["metadata"] as? [String: Any] ?? [:]
            ]
            func metadataString(_ keys: String...) -> String? {
                for source in metadataSources {
                    for key in keys {
                        if let value = source[key] as? String {
                            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty { return trimmed }
                        }
                    }
                }
                return nil
            }
            func metadataInteger(_ keys: String...) -> Int? {
                for source in metadataSources {
                    for key in keys {
                        if let value = source[key] as? Int { return value }
                        if let value = source[key] as? NSNumber { return value.intValue }
                        if let value = source[key] as? String, let parsed = Int(value) { return parsed }
                    }
                }
                return nil
            }
            func metadataDouble(_ keys: String...) -> Double? {
                for source in metadataSources {
                    for key in keys {
                        if let value = source[key] as? Double, value.isFinite { return value }
                        if let value = source[key] as? NSNumber, value.doubleValue.isFinite { return value.doubleValue }
                        if let value = source[key] as? String, let parsed = Double(value), parsed.isFinite { return parsed }
                    }
                }
                return nil
            }
            let metadataReleaseDate = metadataString(
                "releaseDate", "release_date", "firstAirDate", "first_air_date", "airDate", "air_date"
            )
            let releaseYear = integer("releaseYear", "release_year", "year")
                ?? metadataInteger("releaseYear", "release_year", "firstAirYear", "first_air_year", "year")
                ?? metadataReleaseDate.flatMap { Int($0.prefix(4)) }
            let rawCatalogueRating = double("voteAverage", "vote_average", "rating")
                ?? metadataDouble("voteAverage", "vote_average", "rating", "tmdbVoteAverage", "tmdb_vote_average")
            let catalogueRating = isAnime == true
                ? rawCatalogueRating.map { $0 > 10 && $0 <= 100 ? $0 / 10 : $0 }
                : rawCatalogueRating
            let countries = (row["originCountry"] as? [String]) ?? (row["origin_country"] as? [String])
            let artwork = (row["artwork"] as? [String: Any]) ?? [:]
            let metadataObject = metadataIdentity
            let metadataArtwork = nestedArtwork(metadataObject["artwork"])
            let artworkURL = artwork["url"] as? String
            let posterIsTitleless = (row["posterTitleless"] as? Bool == true)
                || (artwork["posterTitleless"] as? Bool == true)
                || (metadataArtwork["posterTitleless"] as? Bool == true)
                || (artwork["titleless"] as? Bool == true)
                || (metadataArtwork["titleless"] as? Bool == true)
                || (metadataObject["posterTitleless"] as? Bool == true)
                || (metadataObject["titleless"] as? Bool == true)
            func approvedArtworkHost(_ value: String?) -> Bool {
                guard let value, let components = URLComponents(string: value),
                      components.scheme?.lowercased() == "https",
                      let host = components.host?.lowercased() else { return false }
                return host == "image.tmdb.org" || host == "assets.fanart.tv"
                    || host == "fanart.tv" || host.hasSuffix(".fanart.tv")
            }
            func tmdbImagePath(_ value: String?, sizes: Set<String>) -> String? {
                guard let value,
                      let components = URLComponents(string: value),
                      components.scheme == "https",
                      components.host == "image.tmdb.org" else { return nil }
                let parts = components.path.split(separator: "/")
                guard parts.count >= 4,
                      parts[0] == "t",
                      parts[1] == "p",
                      sizes.contains(String(parts[2])) else { return nil }
                return "/" + parts.dropFirst(3).joined(separator: "/")
            }
            let fullHDPoster = nestedArtwork(nestedArtwork(metadataObject["englishFullHdArtwork"])["poster"])
            let posterLanguage = (catalogueString(artwork["posterLanguage"] ?? artwork["titleLanguage"]
                ?? metadataArtwork["posterLanguage"] ?? metadataArtwork["titleLanguage"]
                ?? metadataObject["animeArtworkAssetLanguage"] ?? metadataObject["posterLanguage"]) ?? "")
                .lowercased().split(separator: "-").first.map(String.init) ?? ""
            let posterSource = (catalogueString(artwork["titleLanguageSource"] ?? artwork["posterSource"]
                ?? metadataArtwork["titleLanguageSource"] ?? metadataObject["titleLanguageSource"]
                ?? metadataObject["animeArtworkAssetSource"] ?? fullHDPoster["source"]) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let posterVerified = artwork["titleLanguageVerified"] as? Bool == true
                || artwork["titleBearingPosterVerified"] as? Bool == true
                || metadataArtwork["titleLanguageVerified"] as? Bool == true
                || metadataObject["posterTitleLanguageVerified"] as? Bool == true
                || metadataObject["animeArtworkAssetVerified"] as? Bool == true
            let posterWidth = (artwork["posterWidth"] as? NSNumber)?.doubleValue
                ?? (fullHDPoster["width"] as? NSNumber)?.doubleValue
            let posterHeight = (artwork["posterHeight"] as? NSNumber)?.doubleValue
                ?? (fullHDPoster["height"] as? NSNumber)?.doubleValue
            let posterCandidate = firstCatalogueString([row, artwork, sourceIDs, metadataObject, metadataArtwork],
                "posterURL", "posterUrl", "poster_url", "imageURL", "imageUrl", "thumbnailURL", "thumbnailUrl", "thumbnail_asset")
                ?? artworkURL
            let posterURL = ["en", "eng"].contains(posterLanguage)
                && (posterSource.hasPrefix("tmdb") || posterSource.hasPrefix("fanart"))
                && posterVerified && !posterIsTitleless
                && (posterWidth ?? 0) >= 1080 && (posterHeight ?? 0) >= 1920
                && approvedArtworkHost(posterCandidate) ? posterCandidate : nil
            let titlelessPosterURL: String? = nil
            let heroSource = (catalogueString(artwork["heroArtworkSource"] ?? artwork["backdropSource"]
                ?? metadataArtwork["heroArtworkSource"] ?? metadataArtwork["backdropSource"]
                ?? nestedArtwork(nestedArtwork(metadataObject["englishFullHdArtwork"])["backdrop"])["source"]) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let heroTitleless = artwork["heroTitleless"] as? Bool == true
                || artwork["backdropTitleless"] as? Bool == true
                || metadataArtwork["heroTitleless"] as? Bool == true
                || metadataArtwork["backdropTitleless"] as? Bool == true
                || metadataObject["heroTitleless"] as? Bool == true
                || metadataObject["backdropTitleless"] as? Bool == true
            let fullHDBackdrop = nestedArtwork(nestedArtwork(metadataObject["englishFullHdArtwork"])["backdrop"])
            let heroWidth = (artwork["heroWidth"] as? NSNumber)?.doubleValue
                ?? (fullHDBackdrop["width"] as? NSNumber)?.doubleValue
            let heroHeight = (artwork["heroHeight"] as? NSNumber)?.doubleValue
                ?? (fullHDBackdrop["height"] as? NSNumber)?.doubleValue
            let heroCandidate = firstCatalogueString([row, artwork, sourceIDs, metadataObject, metadataArtwork],
                "heroURL", "heroUrl", "hero_asset", "hero_artwork_url", "backdropURL", "backdropUrl", "bannerURL", "bannerUrl")
            let heroArtworkURL = heroTitleless
                && (heroSource.hasPrefix("tmdb") || heroSource.hasPrefix("fanart"))
                && (heroWidth ?? 0) >= 1920 && (heroHeight ?? 0) >= 1080
                && approvedArtworkHost(heroCandidate) ? heroCandidate : nil
            let logoLanguage = (catalogueString(artwork["titleLogoLanguage"] ?? artwork["logoLanguage"]
                ?? metadataArtwork["titleLogoLanguage"] ?? metadataObject["titleLogoLanguage"]
                ?? metadataObject["logoLanguage"]) ?? "")
                .lowercased().split(separator: "-").first.map(String.init) ?? ""
            let logoSource = (catalogueString(artwork["titleLogoSource"] ?? metadataArtwork["titleLogoSource"]
                ?? metadataObject["titleLogoSource"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let logoCandidate = firstCatalogueString([row, artwork, sourceIDs, metadataObject, metadataArtwork],
                "titleLogoURL", "title_logo_url", "title_logo_asset", "titleLogoAsset", "titleLogo", "title_logo",
                "logoURL", "logoUrl", "logo_url", "logo_asset", "logoAsset", "logo", "clearLogo", "clear_logo")
            let titleLogoURL = ["en", "eng"].contains(logoLanguage)
                && (logoSource.hasPrefix("tmdb") || logoSource.hasPrefix("fanart"))
                && approvedArtworkHost(logoCandidate) ? logoCandidate : nil
            let posterPath = posterURL.flatMap { tmdbImagePath($0, sizes: ["w185", "w342", "w500", "original"]) }
            let backdropPath = heroArtworkURL.flatMap { tmdbImagePath($0, sizes: ["w780", "w1280", "original"]) }
            return TMDBSearchResult(
                id: id,
                mediaType: mediaType,
                title: string("title"),
                name: string("name") ?? (mediaType == "tv" ? string("title") : nil),
                originalName: string("originalName", "original_name"),
                overview: string("overview", "synopsis", "description"),
                posterPath: posterPath,
                posterURL: posterURL,
                heroArtworkURL: heroArtworkURL,
                titleLogoURL: titleLogoURL,
                backdropPath: backdropPath,
                releaseDate: string("releaseDate", "release_date") ?? (mediaType == "movie"
                    ? (string("browseReleaseDate", "browse_release_date") ?? metadataReleaseDate
                        ?? releaseYear.map { String(format: "%04d-01-01", $0) })
                    : nil),
                firstAirDate: string("firstAirDate", "first_air_date") ?? (mediaType == "tv"
                    ? (string("browseReleaseDate", "browse_release_date") ?? metadataReleaseDate
                        ?? releaseYear.map { String(format: "%04d-01-01", $0) })
                    : nil),
                voteAverage: catalogueRating,
                popularity: double("popularity") ?? 0,
                adult: row["adult"] as? Bool,
                genreIds: genres,
                genreNames: genreNames,
                originalLanguage: string("originalLanguage", "original_language"),
                originCountry: countries,
                voteCount: integer("voteCount", "vote_count"),
                minimumVoteAverage: double("minimumVoteAverage", "minimum_vote_average"),
                isAnimeHint: isAnime ? true : nil,
                animeIdentitySeed: animeSeed,
                animeArtworkURL: isAnime ? posterURL : nil,
                animeLogoURL: isAnime ? titleLogoURL : nil,
                animeTags: animeTags,
                tvMazePosterURL: nil,
                fanartTVPosterURL: posterURL.flatMap { value in
                    guard let host = URLComponents(string: value)?.host?.lowercased(),
                          host == "fanart.tv" || host == "assets.fanart.tv" || host.hasSuffix(".fanart.tv") else { return nil }
                    return value
                },
                titlelessPosterURL: titlelessPosterURL,
                catalogSource: source,
                serverCatalogueVerified: true,
                productionFilterExempt: (row["productionFilterExempt"] as? Bool)
                    ?? (row["production_filter_exempt"] as? Bool),
                metadataPending: (row["metadataPending"] as? [String])
                    ?? (row["metadata_pending"] as? [String]),
                ageRating: string("ageRating", "age_rating"),
                runtimeMinutes: integer("runtimeMinutes", "runtime_minutes"),
                runtimeMinMinutes: integer("runtimeMinMinutes", "runtime_min_minutes"),
                runtimeMaxMinutes: integer("runtimeMaxMinutes", "runtime_max_minutes"),
                productionCompanies: (row["productionCompanies"] as? [String])
                    ?? (row["production_companies"] as? [String])
                    ?? (metadataObject["productionCompanies"] as? [String])
                    ?? (metadataObject["production_companies"] as? [String]),
                productionNetworks: (row["productionNetworks"] as? [String])
                    ?? (row["production_networks"] as? [String])
                    ?? (metadataObject["productionNetworks"] as? [String])
                    ?? (metadataObject["production_networks"] as? [String]),
                productionCreators: (row["productionCreators"] as? [String])
                    ?? (row["production_creators"] as? [String])
                    ?? (metadataObject["productionCreators"] as? [String])
                    ?? (metadataObject["production_creators"] as? [String]),
                productionStudios: (row["productionStudios"] as? [String])
                    ?? (row["production_studios"] as? [String])
                    ?? (metadataObject["productionStudios"] as? [String])
                    ?? (metadataObject["production_studios"] as? [String]),
                productionMetadataChecked: (row["productionMetadataChecked"] as? Bool)
                    ?? (row["production_metadata_checked"] as? Bool)
                    ?? (metadataObject["productionMetadataChecked"] as? Bool)
                    ?? (metadataObject["production_metadata_checked"] as? Bool),
                databaseId: databaseID,
                catalogueTMDBID: sourceTMDBID ?? catalogueInt(row["tmdbId"] ?? row["tmdb_id"]),
                catalogueSeasons: catalogueSeasons,
                catalogueEpisodes: catalogueEpisodes,
                catalogueEpisodeSourceOnly: (row["catalogueEpisodeSourceOnly"] as? Bool)
                    ?? (row["catalogue_episode_source_only"] as? Bool),
                catalogueMetadataJSON: catalogueMetadataJSON
            )
        }
    }

    func fetchCatalogueDetail(databaseID: String, mediaType: String) async throws -> TMDBSearchResult {
        try await fetchCatalogueDetail(identifier: databaseID, idType: "database", mediaType: mediaType)
    }

    func fetchAnimeScheduleMetadataFromDatabase(anilistID: Int?, malID: Int?) async -> TMDBSearchResult? {
        let identifiers: [(Int, String)] = [
            (anilistID ?? 0, "anilist"),
            (malID ?? 0, "mal")
        ].filter { $0.0 > 0 }
        for (identifier, idType) in identifiers {
            let cacheKey = "\(idType):\(identifier)"
            if let cached = databaseAnimeScheduleMetadataCache[cacheKey] { return cached }
            if databaseAnimeScheduleMetadataMisses.contains(cacheKey) { continue }
            do {
                let detail = try await fetchCatalogueDetail(
                    identifier: String(identifier),
                    idType: idType,
                    mediaType: "anime"
                )
                databaseAnimeScheduleMetadataCache[cacheKey] = detail
                return detail
            } catch {
                databaseAnimeScheduleMetadataMisses.insert(cacheKey)
                Logger.shared.log("Database anime schedule metadata unavailable for \(idType) \(identifier): \(error.localizedDescription)", type: "Anime")
            }
        }
        return nil
    }


    /// Resolve a database row by its primary key or a supported external-ID
    /// crosswalk (AniList/MAL/Kitsu/TMDB).

    private func fetchCatalogueDetail(identifier: String, idType: String, mediaType: String) async throws -> TMDBSearchResult {
        let normalizedType = mediaType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedID = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedIDType = idType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["anime", "series"].contains(normalizedType),
              ["database", "anilist", "mal", "kitsu", "tmdb"].contains(normalizedIDType),
              let numericID = Int(normalizedID), numericID > 0 else {
            throw URLError(.badURL)
        }
        let databaseType = normalizedType == "anime" ? "anime" : "tv"
        var components = URLComponents(
            url: Self.databaseBaseURL.appendingPathComponent("api/v1/catalogue/\(numericID)"),
            resolvingAgainstBaseURL: false
        )
        // Primary-key lookups omit source; external AniList/MAL/Kitsu/TMDB
        // identifiers explicitly select their crosswalk namespace.
        var queryItems = [URLQueryItem(name: "type", value: databaseType)]
        if normalizedIDType != "database" {
            queryItems.append(URLQueryItem(name: "source", value: normalizedIDType))
        }
        components?.queryItems = queryItems
        guard let url = components?.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")

        let localMediaType = databaseType == "anime" ? "anime" : "series"
        let localItem: [String: Any]?
        if normalizedIDType == "database",
           (try? await EclipseLocalCatalogueDatabase.shared.mirrorIsComplete()) == true {
            localItem = try? await EclipseLocalCatalogueDatabase.shared.loadTitleDetail(
                mediaType: localMediaType, databaseID: numericID
            )
        } else {
            localItem = nil
        }

        let root: [String: Any]
        if let localItem {
            root = localItem
            Logger.shared.log("Local SQLite detail loaded for \(normalizedType)/\(numericID).", type: "Catalog")
        } else {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard (200..<300).contains(http.statusCode) else {
                let responseBody = String(data: Data(data.prefix(900)), encoding: .utf8) ?? ""
                Logger.shared.log(
                    "Database detail HTTP \(http.statusCode) for mediaType=\(normalizedType), idType=\(idType), id=\(normalizedID): \(responseBody)",
                    type: "Catalog"
                )
                throw URLError(http.statusCode == 404 ? .fileDoesNotExist : .badServerResponse)
            }
            guard let decoded = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                Logger.shared.log("Database detail response was not a JSON object for \(normalizedType)/\(idType)/\(normalizedID).", type: "Catalog")
                throw URLError(.cannotParseResponse)
            }
            root = decoded
        }
        // The live Database API returns the title object directly. Accept the
        // legacy { item: ... } / { result: ... } wrappers too, but do not
        // reject the canonical direct-object response.
        guard var item = (root["item"] as? [String: Any])
            ?? (root["result"] as? [String: Any])
            ?? (root["id"] != nil ? root : nil) else {
            Logger.shared.log("Database detail response omitted a title for \(normalizedType)/\(idType)/\(normalizedID).", type: "Catalog")
            throw URLError(.cannotParseResponse)
        }

        func object(_ value: Any?) -> [String: Any] {
            if let value = value as? [String: Any] { return value }
            if let value = value as? String,
               let data = value.data(using: .utf8),
               let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return decoded
            }
            return [:]
        }
        func integer(_ value: Any?) -> Int? {
            if let number = value as? NSNumber { return number.intValue }
            if let string = value as? String { return Int(string) }
            return nil
        }

        let sourceIDs = object(item["source_ids"] ?? item["sourceIds"])
        let metadata = object(item["metadata"])
        let identity = object(metadata["animeIdentitySeed"] ?? metadata["anime_identity_seed"])
        let canonicalID: Int?
        let contentID: String?
        if databaseType == "anime" {
            // TMDB is the canonical anime season/episode mapping namespace.
            // The database remains authoritative for which episode rows exist.
            canonicalID = integer(sourceIDs["tmdb"] ?? sourceIDs["tmdbId"] ?? sourceIDs["tmdb_id"])
                ?? integer(identity["tmdbId"] ?? identity["tmdb_id"])
                ?? integer(metadata["tmdbId"] ?? metadata["tmdb_id"])
            contentID = canonicalID.map { "tmdb:\($0)" }
        } else {
            canonicalID = integer(sourceIDs["tmdb"] ?? sourceIDs["tmdbId"] ?? sourceIDs["tmdb_id"])
                ?? integer(metadata["tmdbId"] ?? metadata["tmdb_id"])
                ?? (idType == "tmdb" ? numericID : nil)
            contentID = canonicalID.map { "tmdb:\($0)" }
        }

        func mapStoredEpisode(_ original: [String: Any]) -> [String: Any] {
            var episode = original
            guard let contentID,
                  let season = integer(episode["season_number"] ?? episode["seasonNumber"]),
                  let number = integer(episode["episode_number"] ?? episode["episodeNumber"]),
                  season >= 0, number > 0 else { return episode }
            let videoID = "\(contentID):\(season):\(number)"
            let streamURL = "https://pengu.uk/stream/series/\(videoID).json"
            var episodeSource = object(episode["source_ids"] ?? episode["sourceIds"])
            episodeSource["penguPlay"] = [
                "videoId": videoID,
                "contentId": contentID,
                "streamURL": streamURL
            ]
            episodeSource["penguPlayVideoId"] = videoID
            episodeSource["penguPlayContentId"] = contentID
            episodeSource["penguPlayStreamURL"] = streamURL
            episode["source_ids"] = episodeSource
            episode["sourceIds"] = episodeSource
            episode["penguPlayVideoId"] = videoID
            episode["penguPlayContentId"] = contentID
            episode["penguPlayStreamURL"] = streamURL
            return episode
        }

        // The Database API's databaseOnly mode guarantees that these arrays
        // contain only rows from catalogue_internal.episodes. Add PenguPlay's
        // deterministic identity to those rows; never synthesize an episode.
        let rawEpisodes = (root["allEpisodes"] as? [[String: Any]])
            ?? (root["episodes"] as? [[String: Any]])
            ?? (item["allEpisodes"] as? [[String: Any]])
            ?? (item["episodes"] as? [[String: Any]])
            ?? []
        let storedEpisodes = rawEpisodes.map(mapStoredEpisode)
        let rawSeasons = (root["seasons"] as? [[String: Any]]) ?? (item["seasons"] as? [[String: Any]]) ?? []
        let storedSeasons = rawSeasons.map { original -> [String: Any] in
            var season = original
            if let episodes = season["episodes"] as? [[String: Any]] {
                season["episodes"] = episodes.map(mapStoredEpisode)
            }
            return season
        }

        item["mediaType"] = normalizedType
        item["type"] = databaseType
        item["seasons"] = storedSeasons
        item["episodes"] = storedEpisodes
        item["allEpisodes"] = storedEpisodes
        // This flag means only episodes verified by a specific dub source, not database ownership.
        // Database ownership is tracked separately by serverCatalogueVerified.
        // Do not hide stored episodes merely because dubbed is false or unknown.
        guard var mapped = Self.mapResults([item], requestedMediaType: normalizedType).first else {
            let keys = item.keys.sorted().joined(separator: ", ")
            Logger.shared.log(
                "Database detail row could not be mapped for mediaType=\(normalizedType), idType=\(idType), id=\(normalizedID). keys=\(keys)",
                type: "Catalog"
            )
            throw URLError(.cannotDecodeContentData)
        }

        // Local SQLite detail rows may be behind the live TMDB inventory.
        // Fill only missing seasons/episodes from the exact stored TMDB ID;
        // never fuzzy-search by title and never overwrite verified catalogue rows.
        let tmdbID = integer(sourceIDs["tmdb"] ?? sourceIDs["tmdbId"] ?? sourceIDs["tmdb_id"]
            ?? metadata["tmdbId"] ?? metadata["tmdb_id"] ?? identity["tmdbId"] ?? item["tmdb_id"])
        let tmdbResourceType = ((metadata["tmdbMediaType"] as? String)
            ?? (sourceIDs["tmdbMediaType"] as? String)
            ?? (identity["tmdbMediaType"] as? String) ?? "tv")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let tmdbID, tmdbID > 0, tmdbResourceType != "movie" {
            do {
                let show = try await TMDBService.shared.getTVShowWithSeasons(
                    id: tmdbID, forSchedule: false, forEpisodeRecovery: true
                )
                var seasons = mapped.catalogueSeasons ?? []
                var episodes = mapped.catalogueEpisodes ?? []
                var episodeKeys = Set(episodes.compactMap { episode -> String? in
                    guard let season = episode.seasonNumber, let number = episode.episodeNumber else { return nil }
                    return "\(season):\(number)"
                })
                let storedSeasonNumbers = Set(seasons.compactMap(\.seasonNumber))
                for season in show.seasons where season.seasonNumber >= 0 {
                    try Task.checkCancellation()
                    let existingCount = episodes.filter { $0.seasonNumber == season.seasonNumber }.count
                    if storedSeasonNumbers.contains(season.seasonNumber)
                        && existingCount >= season.episodeCount { continue }
                    let detail = try await TMDBService.shared.getSeasonDetails(
                        tvShowId: tmdbID, seasonNumber: season.seasonNumber,
                        forSchedule: false, forEpisodeRecovery: true
                    )
                    if !storedSeasonNumbers.contains(season.seasonNumber) {
                        seasons.append(TMDBCatalogueSeason(
                            id: season.id, seasonNumber: season.seasonNumber, name: season.name,
                            episodeCount: detail.episodes.count, airDate: season.airDate,
                            runtimeMinutes: nil, posterURL: season.fullPosterURL, heroURL: nil
                        ))
                    }
                    for episode in detail.episodes where episode.episodeNumber > 0 {
                        let key = "\(episode.seasonNumber):\(episode.episodeNumber)"
                        guard episodeKeys.insert(key).inserted else { continue }
                        episodes.append(TMDBCatalogueEpisode(
                            id: episode.id, seasonNumber: episode.seasonNumber,
                            episodeNumber: episode.episodeNumber, title: episode.name,
                            synopsis: episode.overview, airDate: episode.airDate,
                            runtimeMinutes: episode.runtime, dubbed: nil, dubProvider: nil,
                            language: nil, stillURL: episode.stillURL, thumbnailURL: episode.stillURL,
                            seasonPosterURL: season.fullPosterURL
                        ))
                    }
                }
                mapped.catalogueSeasons = seasons.sorted {
                    ($0.seasonNumber ?? -1) < ($1.seasonNumber ?? -1)
                }
                mapped.catalogueEpisodes = episodes.sorted {
                    (($0.seasonNumber ?? 0), ($0.episodeNumber ?? 0))
                      < (($1.seasonNumber ?? 0), ($1.episodeNumber ?? 0))
                }
                Logger.shared.log(
                    "TMDB detail hydration for \(normalizedType)/\(normalizedID): seasons=\(seasons.count), episodes=\(episodes.count)",
                    type: "Catalog"
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Logger.shared.log(
                    "TMDB detail hydration failed for \(normalizedType)/\(normalizedID): \(error.localizedDescription)",
                    type: "TMDB"
                )
            }
        }
        return mapped
    }
}
