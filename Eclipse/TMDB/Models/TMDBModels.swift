//
//  TMDBModels.swift
//  Sora
//
//  Created by Francesco on 07/08/25.
//

import Foundation

enum ImageDataSaverSettings {
    static let enabledKey = "imageDataSaverEnabled"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    static func preferredURL(
        large: String?,
        medium: String?,
        dataSaverEnabled: Bool = ImageDataSaverSettings.isEnabled()
    ) -> String? {
        let candidates = dataSaverEnabled ? [medium, large] : [large, medium]
        return candidates.compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

enum TMDBImageRequestPolicy {
    enum Kind {
        case poster
        case backdrop
        case still
        case artwork
        case profile

        var reducedSize: String {
            switch self {
            case .poster: return "w342"
            case .backdrop: return "w780"
            case .still: return "w300"
            case .artwork: return "w500"
            case .profile: return "w185"
            }
        }

        // In normal mode request the provider's native rendition. The
        // previous fixed widths silently downscaled poster art before it
        // reached the image pipeline; data-saver mode still uses reduced sizes.
        var standardSize: String { "original" }
    }

    static func originalURLString(for path: String) -> String {
        let original = path.lowercased().hasPrefix("https://")
            ? path
            : "https://image.tmdb.org/t/p/original\(path.hasPrefix("/") ? path : "/" + path)"
        guard let components = URLComponents(string: original),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "image.tmdb.org",
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              !components.path.lowercased().hasSuffix(".svg") else { return original }
        return components.string ?? original
    }

    static func urlString(
        for path: String,
        kind: Kind,
        dataSaverEnabled: Bool = ImageDataSaverSettings.isEnabled()
    ) -> String {
        let original: String
        if path.lowercased().hasPrefix("http://") || path.lowercased().hasPrefix("https://") {
            original = path
        } else {
            original = "https://image.tmdb.org/t/p/original\(path)"
        }
        let targetSize = dataSaverEnabled ? kind.reducedSize : kind.standardSize
        guard var components = URLComponents(string: original),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "image.tmdb.org",
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              !components.path.lowercased().hasSuffix(".svg") else { return original }
        let parts = components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[1] == "t", parts[2] == "p", !parts[4].isEmpty else {
            return original
        }
        let size = String(parts[3])
        if targetSize != "original", size != "original" {
            guard size.hasPrefix("w"), let width = Int(size.dropFirst()),
                  let targetWidth = Int(targetSize.dropFirst()),
                  width > targetWidth else { return original }
        }
        components.percentEncodedPath = "/t/p/\(targetSize)/\(parts[4])"
        return components.string ?? original
    }
}

private struct TMDBLossyDecodableArray<Element: Decodable>: Decodable {
    let elements: [Element]
    let skippedCount: Int

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var elements: [Element] = []
        var skippedCount = 0

        while !container.isAtEnd {
            let value = try container.decode(TMDBLossyDecodableValue<Element>.self)
            if let element = value.element {
                elements.append(element)
            } else {
                skippedCount += 1
            }
        }

        self.elements = elements
        self.skippedCount = skippedCount
    }
}

private struct TMDBLossyDecodableValue<Element: Decodable>: Decodable {
    let element: Element?

    init(from decoder: Decoder) throws {
        element = try? Element(from: decoder)
    }
}

struct TMDBSearchResponse: Decodable {
    let page: Int
    let results: [TMDBSearchResult]
    let totalPages: Int
    let totalResults: Int
    let skippedResultCount: Int

    enum CodingKeys: String, CodingKey {
        case page, results
        case totalPages = "total_pages"
        case totalResults = "total_results"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let lossyResults = try container.decodeIfPresent(TMDBLossyDecodableArray<TMDBSearchResult>.self, forKey: .results)

        page = try container.decodeIfPresent(Int.self, forKey: .page) ?? 1
        results = lossyResults?.elements ?? []
        totalPages = try container.decodeIfPresent(Int.self, forKey: .totalPages) ?? 1
        totalResults = try container.decodeIfPresent(Int.self, forKey: .totalResults) ?? results.count
        skippedResultCount = lossyResults?.skippedCount ?? 0
    }

    init(page: Int, results: [TMDBSearchResult], totalPages: Int, totalResults: Int, skippedResultCount: Int = 0) {
        self.page = page
        self.results = results
        self.totalPages = totalPages
        self.totalResults = totalResults
        self.skippedResultCount = skippedResultCount
    }
}

struct TMDBFindEpisodeResult: Codable, Sendable {
    let id: Int
    let showId: Int
    let seasonNumber: Int
    let episodeNumber: Int

    enum CodingKeys: String, CodingKey {
        case id
        case showId = "show_id"
        case seasonNumber = "season_number"
        case episodeNumber = "episode_number"
    }

    var isValid: Bool {
        RemoteMediaNumericBoundary.positiveIdentifier(id) != nil
            && RemoteMediaNumericBoundary.positiveIdentifier(showId) != nil
            && RemoteMediaNumericBoundary.seasonNumber(seasonNumber, allowsZero: false) != nil
            && RemoteMediaNumericBoundary.episodeNumber(episodeNumber) != nil
    }
}

struct TMDBFindResponse: Decodable {
    let movieResults: [TMDBMovie]
    let tvResults: [TMDBTVShow]
    let episodeResults: [TMDBFindEpisodeResult]

    enum CodingKeys: String, CodingKey {
        case movieResults = "movie_results"
        case tvResults = "tv_results"
        case episodeResults = "tv_episode_results"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        movieResults = (try container.decodeIfPresent(TMDBLossyDecodableArray<TMDBMovie>.self, forKey: .movieResults))?.elements ?? []
        tvResults = (try container.decodeIfPresent(TMDBLossyDecodableArray<TMDBTVShow>.self, forKey: .tvResults))?.elements ?? []
        episodeResults = (try container.decodeIfPresent(TMDBLossyDecodableArray<TMDBFindEpisodeResult>.self, forKey: .episodeResults))?.elements ?? []
    }
}

struct AnimeMediaIdentitySeed: Codable, Equatable, Sendable {
    let anilistId: Int
    let malId: Int?
    let kitsuId: Int?
    let format: String?
    let animeTags: [String]?

    init(
        anilistId: Int,
        malId: Int? = nil,
        kitsuId: Int? = nil,
        format: String? = nil,
        animeTags: [String]? = nil
    ) {
        self.anilistId = anilistId
        self.malId = malId
        self.kitsuId = kitsuId
        self.format = format
        self.animeTags = Self.sanitizedAnimeTags(animeTags)
    }

    /// Merge AniList and MAL identity evidence for a title that appears in
    /// both catalogues. Prefer a positive AniList ID while retaining the MAL
    /// ID so either provider can satisfy the selected dub-language filter.
    func merging(_ other: AnimeMediaIdentitySeed?) -> AnimeMediaIdentitySeed {
        guard let other else { return self }
        return AnimeMediaIdentitySeed(
            anilistId: anilistId > 0 ? anilistId : other.anilistId,
            malId: malId ?? other.malId,
            kitsuId: kitsuId ?? other.kitsuId,
            format: format ?? other.format,
            animeTags: animeTags ?? other.animeTags
        )
    }

    private static func sanitizedAnimeTags(_ values: [String]?) -> [String]? {
        guard let values, !values.isEmpty else { return nil }
        var seen = Set<String>()
        let result = values.prefix(256).compactMap { rawValue -> String? in
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.utf8.count <= 120 else { return nil }
            let key = value
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .joined()
            guard !key.isEmpty, seen.insert(key).inserted else { return nil }
            return value
        }.prefix(80)
        return result.isEmpty ? nil : Array(result)
    }

    var sanitizedForPersistence: AnimeMediaIdentitySeed? {
        let maximumIdentifier = ProgressPersistencePolicy.maximumIdentifier
        guard anilistId != 0,
              anilistId != Int.min,
              (-maximumIdentifier...maximumIdentifier).contains(anilistId) else {
            return nil
        }
        let safeMAL = malId.flatMap {
            ProgressPersistencePolicy.validPositiveIdentifier($0) ? $0 : nil
        }
        let safeKitsu = kitsuId.flatMap {
            ProgressPersistencePolicy.validPositiveIdentifier($0) ? $0 : nil
        }
        let safeFormat = format.flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return String(trimmed.prefix(64))
        }
        return AnimeMediaIdentitySeed(
            anilistId: anilistId,
            malId: safeMAL,
            kitsuId: safeKitsu,
            format: safeFormat,
            animeTags: animeTags
        )
    }

}

/// Shared format policy for anime catalogue and schedule surfaces. Unknown
/// formats remain visible rather than being guessed to be specials or OVAs.
enum AnimeSpecialFormatPolicy {
    static func shouldExclude(format: String?, enabled: Bool) -> Bool {
        guard enabled,
              let format else { return false }
        let normalized = format.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return normalized == "SPECIAL" || normalized == "OVA"
    }
}

enum VerifiedCatalogSource: String, Codable, Sendable {
    case soloLatino
    case aniKoto
    case aniDubEnglish
    case aniDubSpanish
    case aniDubBoth
    case flixLatam
    case latamStream

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        let normalized = String(raw.lowercased().filter { $0.isLetter || $0.isNumber })
        switch normalized {
        case "sololatino": self = .soloLatino
        case "anikoto", "anikotodub", "anikotoenglish": self = .aniKoto
        case "anidubenglish", "aniduben": self = .aniDubEnglish
        case "anidubspanish", "anidubes419", "anidubeses", "animedbs", "animedbsspanish":
            self = .aniDubSpanish
        case "anidubboth": self = .aniDubBoth
        case "flixlatam": self = .flixLatam
        case "latamstream": self = .latamStream
        default:
            if let value = Self(rawValue: raw) {
                self = value
            } else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Unknown verified catalogue source: \(raw)"
                )
            }
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    var coversEnglishDub: Bool {
        self == .aniKoto || self == .aniDubEnglish || self == .aniDubBoth
    }

    var coversSpanishDub: Bool {
        self == .aniDubSpanish || self == .aniDubBoth || self == .flixLatam || self == .latamStream
    }

    func merged(with other: VerifiedCatalogSource) -> VerifiedCatalogSource {
        if self == .aniDubBoth || other == .aniDubBoth { return .aniDubBoth }
        if (coversEnglishDub && other.coversSpanishDub)
            || (coversSpanishDub && other.coversEnglishDub) {
            return .aniDubBoth
        }
        // Keep the first provider's source when both verify the same language.
        return self
    }
}

struct TMDBCatalogueSeason: Codable, Hashable, Sendable {
    let id: Int?
    let seasonNumber: Int?
    let name: String?
    let episodeCount: Int?
    let airDate: String?
    let runtimeMinutes: Int?
    let posterURL: String?
    let heroURL: String?

    enum CodingKeys: String, CodingKey {
        case id, name, posterURL, heroURL
        case seasonNumber = "season_number"
        case episodeCount = "episode_count"
        case airDate = "air_date"
        case runtimeMinutes = "runtime_minutes"
    }

    private enum AlternateCodingKeys: String, CodingKey {
        case seasonNumber = "seasonNumber"
        case episodeCount = "episodeCount"
        case airDate = "airDate"
        case releaseDate = "release_date"
        case releaseDateCamel = "releaseDate"
        case runtimeMinutes = "runtimeMinutes"
        case seasonTitle = "season_title"
        case posterUrl = "posterUrl"
        case posterSnake = "poster_url"
        case heroUrl = "heroUrl"
        case backdropURL = "backdropURL"
        case backdropUrl = "backdropUrl"
    }

    init(
        id: Int?,
        seasonNumber: Int?,
        name: String?,
        episodeCount: Int?,
        airDate: String?,
        runtimeMinutes: Int?,
        posterURL: String? = nil,
        heroURL: String? = nil
    ) {
        self.id = id
        self.seasonNumber = seasonNumber
        self.name = name
        self.episodeCount = episodeCount
        self.airDate = airDate
        self.runtimeMinutes = runtimeMinutes
        self.posterURL = posterURL
        self.heroURL = heroURL
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let alternate = try decoder.container(keyedBy: AlternateCodingKeys.self)
        id = Self.decodeInteger(container, forKey: .id)
        seasonNumber = Self.decodeInteger(container, forKey: .seasonNumber)
            ?? Self.decodeInteger(alternate, forKey: .seasonNumber)
        name = try container.decodeIfPresent(String.self, forKey: .name)
            ?? alternate.decodeIfPresent(String.self, forKey: .seasonTitle)
        episodeCount = Self.decodeInteger(container, forKey: .episodeCount)
            ?? Self.decodeInteger(alternate, forKey: .episodeCount)
        let snakeAirDate = try container.decodeIfPresent(String.self, forKey: .airDate)
        let camelAirDate = try alternate.decodeIfPresent(String.self, forKey: .airDate)
        let releaseDate = try alternate.decodeIfPresent(String.self, forKey: .releaseDate)
        let camelReleaseDate = try alternate.decodeIfPresent(String.self, forKey: .releaseDateCamel)
        airDate = snakeAirDate ?? camelAirDate ?? releaseDate ?? camelReleaseDate
        runtimeMinutes = Self.decodeInteger(container, forKey: .runtimeMinutes)
            ?? Self.decodeInteger(alternate, forKey: .runtimeMinutes)
        posterURL = try container.decodeIfPresent(String.self, forKey: .posterURL)
            ?? alternate.decodeIfPresent(String.self, forKey: .posterUrl)
            ?? alternate.decodeIfPresent(String.self, forKey: .posterSnake)
        heroURL = try container.decodeIfPresent(String.self, forKey: .heroURL)
            ?? alternate.decodeIfPresent(String.self, forKey: .heroUrl)
            ?? alternate.decodeIfPresent(String.self, forKey: .backdropURL)
            ?? alternate.decodeIfPresent(String.self, forKey: .backdropUrl)
    }

    private static func decodeInteger<Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>,
        forKey key: Key
    ) -> Int? {
        if let value = try? container.decode(Int.self, forKey: key) { return value }
        if let value = try? container.decode(String.self, forKey: key) { return Int(value) }
        return nil
    }
}

struct TMDBCatalogueEpisode: Codable, Hashable, Sendable {
    let id: Int?
    let seasonNumber: Int?
    let episodeNumber: Int?
    let title: String?
    let synopsis: String?
    let airDate: String?
    let runtimeMinutes: Int?
    let dubbed: Bool?
    let dubProvider: String?
    let language: String?
    let stillURL: String?
    let thumbnailURL: String?
    let seasonPosterURL: String?
    let seasonHeroURL: String?
    let imdbId: String?

    enum CodingKeys: String, CodingKey {
        case id, title, synopsis, dubbed, language, stillURL, thumbnailURL, seasonPosterURL, seasonHeroURL
        case imdbId = "imdb_id"
        case seasonNumber = "season_number"
        case episodeNumber = "episode_number"
        case airDate = "air_date"
        case runtimeMinutes = "runtime_minutes"
        case dubProvider = "dub_provider"
    }

    private enum AlternateCodingKeys: String, CodingKey {
        case seasonNumber = "seasonNumber"
        case episodeNumber = "episodeNumber"
        case airDate = "airDate"
        case runtimeMinutes = "runtimeMinutes"
        case dubProvider = "dubProvider"
        case stillUrl = "stillUrl"
        case thumbnailUrl = "thumbnailUrl"
        case imageURL, imageUrl, episodePosterURL, posterURL, posterUrl
        case stillSnake = "still_url"
        case thumbnailSnake = "thumbnail_url"
        case seasonPosterSnake = "season_poster_url"
        case seasonHeroSnake = "season_hero_url"
        case seasonPosterUrl = "seasonPosterUrl"
        case seasonHeroUrl = "seasonHeroUrl"
        case imdbId = "imdbId"
        case imdbSnake = "imdb_id"
    }

    init(
        id: Int?,
        seasonNumber: Int?,
        episodeNumber: Int?,
        title: String?,
        synopsis: String?,
        airDate: String?,
        runtimeMinutes: Int?,
        dubbed: Bool?,
        dubProvider: String?,
        language: String?,
        stillURL: String? = nil,
        thumbnailURL: String? = nil,
        seasonPosterURL: String? = nil,
        seasonHeroURL: String? = nil,
        imdbId: String? = nil
    ) {
        self.id = id
        self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber
        self.title = title
        self.synopsis = synopsis
        self.airDate = airDate
        self.runtimeMinutes = runtimeMinutes
        self.dubbed = dubbed
        self.dubProvider = dubProvider
        self.language = language
        self.stillURL = stillURL
        self.thumbnailURL = thumbnailURL
        self.seasonPosterURL = seasonPosterURL
        self.seasonHeroURL = seasonHeroURL
        self.imdbId = imdbId
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let alternate = try decoder.container(keyedBy: AlternateCodingKeys.self)
        id = Self.decodeInteger(container, forKey: .id)
        seasonNumber = Self.decodeInteger(container, forKey: .seasonNumber)
            ?? Self.decodeInteger(alternate, forKey: .seasonNumber)
        episodeNumber = Self.decodeInteger(container, forKey: .episodeNumber)
            ?? Self.decodeInteger(alternate, forKey: .episodeNumber)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        synopsis = try container.decodeIfPresent(String.self, forKey: .synopsis)
        airDate = try container.decodeIfPresent(String.self, forKey: .airDate)
            ?? alternate.decodeIfPresent(String.self, forKey: .airDate)
        runtimeMinutes = Self.decodeInteger(container, forKey: .runtimeMinutes)
            ?? Self.decodeInteger(alternate, forKey: .runtimeMinutes)
        dubbed = try container.decodeIfPresent(Bool.self, forKey: .dubbed)
        dubProvider = try container.decodeIfPresent(String.self, forKey: .dubProvider)
            ?? alternate.decodeIfPresent(String.self, forKey: .dubProvider)
        language = try container.decodeIfPresent(String.self, forKey: .language)
        let directStillURL = try container.decodeIfPresent(String.self, forKey: .stillURL)
            ?? alternate.decodeIfPresent(String.self, forKey: .stillSnake)
        let legacyStillURL = try alternate.decodeIfPresent(String.self, forKey: .stillUrl)
        let imageURL = try alternate.decodeIfPresent(String.self, forKey: .imageURL)
        let legacyImageURL = try alternate.decodeIfPresent(String.self, forKey: .imageUrl)
        let episodePosterURL = try alternate.decodeIfPresent(String.self, forKey: .episodePosterURL)
        let posterURL = try alternate.decodeIfPresent(String.self, forKey: .posterURL)
        let legacyPosterURL = try alternate.decodeIfPresent(String.self, forKey: .posterUrl)
        stillURL = directStillURL ?? legacyStillURL ?? imageURL ?? legacyImageURL
            ?? episodePosterURL ?? posterURL ?? legacyPosterURL
        let directThumbnailURL = try container.decodeIfPresent(String.self, forKey: .thumbnailURL)
            ?? alternate.decodeIfPresent(String.self, forKey: .thumbnailSnake)
        let legacyThumbnailURL = try alternate.decodeIfPresent(String.self, forKey: .thumbnailUrl)
        thumbnailURL = directThumbnailURL ?? legacyThumbnailURL ?? stillURL
        seasonPosterURL = try container.decodeIfPresent(String.self, forKey: .seasonPosterURL)
            ?? alternate.decodeIfPresent(String.self, forKey: .seasonPosterSnake)
            ?? alternate.decodeIfPresent(String.self, forKey: .seasonPosterUrl)
        seasonHeroURL = try container.decodeIfPresent(String.self, forKey: .seasonHeroURL)
            ?? alternate.decodeIfPresent(String.self, forKey: .seasonHeroSnake)
            ?? alternate.decodeIfPresent(String.self, forKey: .seasonHeroUrl)
        imdbId = try container.decodeIfPresent(String.self, forKey: .imdbId)
            ?? alternate.decodeIfPresent(String.self, forKey: .imdbId)
            ?? alternate.decodeIfPresent(String.self, forKey: .imdbSnake)
    }

    private static func decodeInteger<Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>,
        forKey key: Key
    ) -> Int? {
        if let value = try? container.decode(Int.self, forKey: key) { return value }
        if let value = try? container.decode(String.self, forKey: key) { return Int(value) }
        return nil
    }
}

struct TMDBSearchResult: Codable, Identifiable, Sendable {
    let id: Int
    let mediaType: String
    let title: String?
    let name: String?
    let originalName: String?
    let overview: String?
    let posterPath: String?
    /// Full provider-native poster URL; may be hosted outside TMDB.
    let posterURL: String?
    /// Signed titleless hero artwork supplied by the Anime and Series database.
    let heroArtworkURL: String?
    let titleLogoURL: String?
    let backdropPath: String?
    let releaseDate: String?
    let firstAirDate: String?
    let voteAverage: Double?
    let popularity: Double
    let adult: Bool?
    let genreIds: [Int]?
    /// Human-readable genres supplied directly by the catalogue database.
    let genreNames: [String]?
    let originalLanguage: String?
    let originCountry: [String]?
    let voteCount: Int?
    /// Minimum score required by the active server-side Browse request, echoed
    /// only when rating metadata is pending and the client must recheck it.
    let minimumVoteAverage: Double?

    let isAnimeHint: Bool?

    let animeIdentitySeed: AnimeMediaIdentitySeed?
    let animeArtworkURL: String?
    let animeLogoURL: String?
    let animeTags: [String]?
    let tvMazePosterURL: String?
    let fanartTVPosterURL: String?
    /// Server-selected TMDB poster whose language metadata marks it as textless.
    let titlelessPosterURL: String?
    /// Set only when a result was actually supplied by a verified dub catalogue.
    let catalogSource: VerifiedCatalogSource?
    let serverCatalogueVerified: Bool?
    /// Server-side provider exemption from the unofficial-producer heuristic.
    /// This never waives the requirement for a verified production record.
    let productionFilterExempt: Bool?
    /// Metadata fields the server could not fully resolve within its response budget.
    /// The client may recheck only these optional policy fields; it never rechecks audio language.
    let metadataPending: [String]?
    // Raw policy metadata is retained so the client can independently re-check
    // server catalogue rows instead of trusting a missing pending marker.
    let ageRating: String?
    let runtimeMinutes: Int?
    let runtimeMinMinutes: Int?
    let runtimeMaxMinutes: Int?
    let productionCompanies: [String]?
    let productionNetworks: [String]?
    let productionCreators: [String]?
    let productionStudios: [String]?
    let productionMetadataChecked: Bool?
    let databaseId: String?
    /// Exact TMDB identity attached to a database-owned TV record; nil when the row only has a provider/database ID.
    let catalogueTMDBID: Int?
    var catalogueSeasons: [TMDBCatalogueSeason]?
    var catalogueEpisodes: [TMDBCatalogueEpisode]?
    /// Marks a Cuevana-verified title whose full season/episode inventory is still sourced from TMDB.
    let catalogueEpisodeSourceOnly: Bool?
    let catalogueMetadataJSON: String?
    /// Live status is fetched from TMDB when opening a TV/anime detail page;
    /// it is deliberately not persisted in the local catalogue.
    var tmdbStatus: String? = nil

    var isServerCatalogueVerified: Bool { serverCatalogueVerified == true }

    /// Anime and episodic series with a database ID are owned by the catalogue API,
    /// even when older browse payloads omit the verified-dub flag. Their IDs are not TMDB IDs.
    var isDatabaseOwnedEpisodicMedia: Bool {
        guard !isMovie else { return false }
        let hasDatabaseID = !(databaseId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        // Older catalogue payloads can omit both database_id and the verified
        // flag while still carrying database-owned season/episode metadata.
        // Treat explicit catalogue payload markers as ownership signals so
        // their numeric row IDs are never sent to TMDB as TV IDs.
        let hasCataloguePayload = !(catalogueSeasons?.isEmpty ?? true)
            || !(catalogueEpisodes?.isEmpty ?? true)
            || catalogueEpisodeSourceOnly == true
            || !(catalogueMetadataJSON?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        // TMDB identifiers are signed 32-bit integers. Large 64-bit IDs
        // are catalogue/database row identifiers, never valid TMDB TV IDs.
        let hasNonTMDBRowID = id > Int(Int32.max)
        return isServerCatalogueVerified || hasDatabaseID || hasCataloguePayload || hasNonTMDBRowID
    }

    // Dub-provider provenance is not proof of official production.
    // Only an explicit, server-verified exemption may bypass this filter.
    var bypassesUnofficialProducerFilter: Bool {
        productionFilterExempt == true
    }

    enum CodingKeys: String, CodingKey {
        case id, overview, popularity, adult
        case mediaType = "media_type"
        case title, name
        case originalName = "original_name"
        case posterPath = "poster_path"
        case posterURL = "poster_url"
        case heroArtworkURL = "hero_artwork_url"
        case titleLogoURL = "title_logo_url"
        case backdropPath = "backdrop_path"
        case releaseDate = "release_date"
        case firstAirDate = "first_air_date"
        case voteAverage = "vote_average"
        case genreIds = "genre_ids"
        case genreNames = "genre_names"
        case originalLanguage = "original_language"
        case originCountry = "origin_country"
        case voteCount = "vote_count"
        case minimumVoteAverage = "minimum_vote_average"
        case isAnimeHint = "is_anime_hint"
        case animeIdentitySeed = "anime_identity_seed"
        case animeArtworkURL = "anime_artwork_url"
        case animeLogoURL = "anime_logo_url"
        case animeTags = "anime_tags"
        case tvMazePosterURL = "tvmaze_poster_url"
        case fanartTVPosterURL = "fanart_tv_poster_url"
        case titlelessPosterURL = "titleless_poster_url"
        case catalogSource = "catalog_source"
        case serverCatalogueVerified = "server_catalogue_verified"
        case productionFilterExempt = "production_filter_exempt"
        case metadataPending = "metadata_pending"
        case ageRating = "age_rating"
        case runtimeMinutes = "runtime_minutes"
        case runtimeMinMinutes = "runtime_min_minutes"
        case runtimeMaxMinutes = "runtime_max_minutes"
        case productionCompanies = "production_companies"
        case productionNetworks = "production_networks"
        case productionCreators = "production_creators"
        case productionStudios = "production_studios"
        case productionMetadataChecked = "production_metadata_checked"
        case databaseId = "database_id"
        case catalogueTMDBID = "tmdb_id"
        case catalogueSeasons = "seasons"
        case catalogueEpisodes = "episodes"
        case catalogueEpisodeSourceOnly = "catalogue_episode_source_only"
        case catalogueMetadataJSON = "catalogue_metadata_json"
    }

    private enum AlternateCodingKeys: String, CodingKey {
        case mediaType = "mediaType"
        case posterURL = "posterURL"
        case heroArtworkURL = "heroArtworkURL"
        case heroURL = "heroURL"
        case titleLogoURL = "titleLogoURL"
        case logoURL = "logoURL"
        case serverCatalogueVerified = "serverCatalogueVerified"
        case isAnimeHint = "isAnimeHint"
        case animeIdentitySeed = "animeIdentitySeed"
        case animeArtworkURL = "animeArtworkURL"
        case animeLogoURL = "animeLogoURL"
        case titlelessPosterURL = "titlelessPosterURL"
        case databaseId = "databaseId"
        case catalogueTMDBID = "tmdbId"
        case catalogueEpisodeSourceOnly = "catalogueEpisodeSourceOnly"
        case catalogueMetadataJSON = "catalogueMetadataJSON"
    }

    init(
        id: Int,
        mediaType: String,
        title: String?,
        name: String?,
        originalName: String? = nil,
        overview: String?,
        posterPath: String?,
        posterURL: String? = nil,
        heroArtworkURL: String? = nil,
        titleLogoURL: String? = nil,
        backdropPath: String?,
        releaseDate: String?,
        firstAirDate: String?,
        voteAverage: Double?,
        popularity: Double,
        adult: Bool?,
        genreIds: [Int]?,
        genreNames: [String]? = nil,
        originalLanguage: String? = nil,
        originCountry: [String]? = nil,
        voteCount: Int? = nil,
        minimumVoteAverage: Double? = nil,
        isAnimeHint: Bool? = nil,
        animeIdentitySeed: AnimeMediaIdentitySeed? = nil,
        animeArtworkURL: String? = nil,
        animeLogoURL: String? = nil,
        animeTags: [String]? = nil,
        tvMazePosterURL: String? = nil,
        fanartTVPosterURL: String? = nil,
        titlelessPosterURL: String? = nil,
        catalogSource: VerifiedCatalogSource? = nil,
        serverCatalogueVerified: Bool? = nil,
        productionFilterExempt: Bool? = nil,
        metadataPending: [String]? = nil,
        ageRating: String? = nil,
        runtimeMinutes: Int? = nil,
        runtimeMinMinutes: Int? = nil,
        runtimeMaxMinutes: Int? = nil,
        productionCompanies: [String]? = nil,
        productionNetworks: [String]? = nil,
        productionCreators: [String]? = nil,
        productionStudios: [String]? = nil,
        productionMetadataChecked: Bool? = nil,
        databaseId: String? = nil,
        catalogueTMDBID: Int? = nil,
        catalogueSeasons: [TMDBCatalogueSeason]? = nil,
        catalogueEpisodes: [TMDBCatalogueEpisode]? = nil,
        catalogueEpisodeSourceOnly: Bool? = nil,
        catalogueMetadataJSON: String? = nil
    ) {
        self.id = id
        self.mediaType = mediaType
        self.title = title
        self.name = name
        self.originalName = originalName
        self.overview = overview
        self.posterPath = posterPath
        self.posterURL = posterURL
        self.heroArtworkURL = Self.sanitizedDatabaseArtworkURL(heroArtworkURL)
        self.titleLogoURL = Self.sanitizedDatabaseArtworkURL(titleLogoURL)
        self.backdropPath = backdropPath
        self.releaseDate = releaseDate
        self.firstAirDate = firstAirDate
        self.voteAverage = voteAverage
        self.popularity = popularity
        self.adult = adult
        self.genreIds = genreIds
        self.genreNames = Self.sanitizedGenreNames(genreNames)
        self.originalLanguage = originalLanguage
        self.originCountry = originCountry
        self.voteCount = voteCount
        self.minimumVoteAverage = minimumVoteAverage.flatMap { $0.isFinite && (0...10).contains($0) ? $0 : nil }
        self.isAnimeHint = isAnimeHint
        self.animeIdentitySeed = animeIdentitySeed?.sanitizedForPersistence
        self.animeArtworkURL = Self.sanitizedAnimeArtworkURL(animeArtworkURL)
        self.animeLogoURL = Self.sanitizedAnimeArtworkURL(animeLogoURL)
        self.animeTags = Self.sanitizedAnimeTags(animeTags)
        self.tvMazePosterURL = Self.sanitizedTVMazePosterURL(tvMazePosterURL)
        self.fanartTVPosterURL = Self.sanitizedFanartTVPosterURL(fanartTVPosterURL)
        self.titlelessPosterURL = Self.sanitizedTitlelessPosterURL(titlelessPosterURL)
        self.catalogSource = catalogSource
        self.serverCatalogueVerified = serverCatalogueVerified
        self.productionFilterExempt = productionFilterExempt
        let allowedPendingFields: Set<String> = ["production", "ageRating", "rating", "runtime"]
        let pendingFields = (metadataPending ?? []).filter { allowedPendingFields.contains($0) }
        self.metadataPending = pendingFields.isEmpty ? nil : Array(Set(pendingFields)).sorted()
        self.ageRating = ageRating
        self.runtimeMinutes = runtimeMinutes.flatMap { $0 > 0 && $0 <= 1_000 ? $0 : nil }
        self.runtimeMinMinutes = runtimeMinMinutes.flatMap { $0 > 0 && $0 <= 1_000 ? $0 : nil }
        self.runtimeMaxMinutes = runtimeMaxMinutes.flatMap { $0 > 0 && $0 <= 1_000 ? $0 : nil }
        self.productionCompanies = productionCompanies
        self.productionNetworks = productionNetworks
        self.productionCreators = productionCreators
        self.productionStudios = productionStudios
        self.productionMetadataChecked = productionMetadataChecked
        self.databaseId = databaseId
        self.catalogueTMDBID = catalogueTMDBID.flatMap { $0 > 0 && $0 <= Int(Int32.max) ? $0 : nil }
        self.catalogueSeasons = catalogueSeasons
        self.catalogueEpisodes = catalogueEpisodes
        self.catalogueEpisodeSourceOnly = catalogueEpisodeSourceOnly
        self.catalogueMetadataJSON = catalogueMetadataJSON
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let alternate = try decoder.container(keyedBy: AlternateCodingKeys.self)
        let rawID: Int?
        if let numericID = try? container.decode(Int.self, forKey: .id) {
            rawID = numericID
        } else if let stringID = try? container.decode(String.self, forKey: .id) {
            rawID = Int(stringID)
        } else {
            rawID = nil
        }
        guard let rawID, let validatedID = RemoteMediaNumericBoundary.positiveIdentifier(rawID) else {
            throw DecodingError.dataCorruptedError(
                forKey: .id,
                in: container,
                debugDescription: "Catalogue search-result identifier is outside the supported range."
            )
        }
        id = validatedID
        let decodedTitle = try container.decodeIfPresent(String.self, forKey: .title)
        let decodedName = try container.decodeIfPresent(String.self, forKey: .name)
        let decodedAnimeHint = try container.decodeIfPresent(Bool.self, forKey: .isAnimeHint)
            ?? alternate.decodeIfPresent(Bool.self, forKey: .isAnimeHint)
        let hasAnimeIdentity = (try? container.decode(AnimeMediaIdentitySeed.self, forKey: .animeIdentitySeed)) != nil
            || (try? alternate.decode(AnimeMediaIdentitySeed.self, forKey: .animeIdentitySeed)) != nil
        let decodedMediaType = (try? container.decode(String.self, forKey: .mediaType))
            ?? (try? alternate.decode(String.self, forKey: .mediaType))
        if let decodedMediaType, !decodedMediaType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            mediaType = decodedMediaType
        } else if decodedAnimeHint == true || hasAnimeIdentity {
            mediaType = "anime"
        } else if decodedTitle != nil {
            mediaType = "movie"
        } else if decodedName != nil {
            mediaType = "tv"
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.mediaType,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Catalogue media type is missing and cannot be inferred from this item."
                )
            )
        }
        title = decodedTitle
        name = decodedName
        originalName = try container.decodeIfPresent(String.self, forKey: .originalName)
        overview = try container.decodeIfPresent(String.self, forKey: .overview)
        posterPath = try container.decodeIfPresent(String.self, forKey: .posterPath)
        posterURL = try container.decodeIfPresent(String.self, forKey: .posterURL)
            ?? alternate.decodeIfPresent(String.self, forKey: .posterURL)
        heroArtworkURL = Self.sanitizedDatabaseArtworkURL(
            try container.decodeIfPresent(String.self, forKey: .heroArtworkURL)
                ?? alternate.decodeIfPresent(String.self, forKey: .heroArtworkURL)
                ?? alternate.decodeIfPresent(String.self, forKey: .heroURL)
        )
        titleLogoURL = Self.sanitizedDatabaseArtworkURL(
            try container.decodeIfPresent(String.self, forKey: .titleLogoURL)
                ?? alternate.decodeIfPresent(String.self, forKey: .titleLogoURL)
                ?? alternate.decodeIfPresent(String.self, forKey: .logoURL)
        )
        backdropPath = try container.decodeIfPresent(String.self, forKey: .backdropPath)
        releaseDate = try container.decodeIfPresent(String.self, forKey: .releaseDate)
        firstAirDate = try container.decodeIfPresent(String.self, forKey: .firstAirDate)
        let decodedVoteAverage = try container.decodeIfPresent(Double.self, forKey: .voteAverage)
        guard decodedVoteAverage.map({ $0.isFinite && (0...10).contains($0) }) ?? true else {
            throw DecodingError.dataCorruptedError(
                forKey: .voteAverage,
                in: container,
                debugDescription: "TMDB search-result score is outside the supported range."
            )
        }
        voteAverage = decodedVoteAverage
        let decodedPopularity = try container.decodeIfPresent(Double.self, forKey: .popularity) ?? 0
        guard decodedPopularity.isFinite, decodedPopularity >= 0 else {
            throw DecodingError.dataCorruptedError(
                forKey: .popularity,
                in: container,
                debugDescription: "TMDB search-result popularity is outside the supported range."
            )
        }
        popularity = decodedPopularity
        adult = try container.decodeIfPresent(Bool.self, forKey: .adult)
        let decodedGenreIDs = try container.decodeIfPresent([Int].self, forKey: .genreIds)
        guard (decodedGenreIDs?.count ?? 0) <= 128,
              decodedGenreIDs?.allSatisfy({
                  RemoteMediaNumericBoundary.positiveIdentifier($0) != nil
              }) ?? true else {
            throw DecodingError.dataCorruptedError(
                forKey: .genreIds,
                in: container,
                debugDescription: "TMDB search-result genres contain unsupported identifiers."
            )
        }
        genreIds = decodedGenreIDs
        genreNames = Self.sanitizedGenreNames(try container.decodeIfPresent([String].self, forKey: .genreNames))
        originalLanguage = try container.decodeIfPresent(String.self, forKey: .originalLanguage)
        originCountry = try container.decodeIfPresent([String].self, forKey: .originCountry)
        let decodedVoteCount = try container.decodeIfPresent(Int.self, forKey: .voteCount)
        guard decodedVoteCount.map({
            (0...RemoteMediaNumericBoundary.maximumIdentifier).contains($0)
        }) ?? true else {
            throw DecodingError.dataCorruptedError(
                forKey: .voteCount,
                in: container,
                debugDescription: "TMDB search-result vote count is outside the supported range."
            )
        }
        voteCount = decodedVoteCount
        let decodedMinimumVoteAverage = try container.decodeIfPresent(Double.self, forKey: .minimumVoteAverage)
        guard decodedMinimumVoteAverage.map({ $0.isFinite && (0...10).contains($0) }) ?? true else {
            throw DecodingError.dataCorruptedError(
                forKey: .minimumVoteAverage,
                in: container,
                debugDescription: "Catalogue minimum score is outside the supported range."
            )
        }
        minimumVoteAverage = decodedMinimumVoteAverage
        isAnimeHint = try container.decodeIfPresent(Bool.self, forKey: .isAnimeHint)
            ?? alternate.decodeIfPresent(Bool.self, forKey: .isAnimeHint)
        animeIdentitySeed = (try container.decodeIfPresent(AnimeMediaIdentitySeed.self, forKey: .animeIdentitySeed)
            ?? alternate.decodeIfPresent(AnimeMediaIdentitySeed.self, forKey: .animeIdentitySeed))?
            .sanitizedForPersistence
        animeArtworkURL = Self.sanitizedAnimeArtworkURL(
            try container.decodeIfPresent(String.self, forKey: .animeArtworkURL)
                ?? alternate.decodeIfPresent(String.self, forKey: .animeArtworkURL)
        )
        animeLogoURL = Self.sanitizedAnimeArtworkURL(
            try container.decodeIfPresent(String.self, forKey: .animeLogoURL)
                ?? alternate.decodeIfPresent(String.self, forKey: .animeLogoURL)
        )
        animeTags = Self.sanitizedAnimeTags(try container.decodeIfPresent([String].self, forKey: .animeTags))
        tvMazePosterURL = Self.sanitizedTVMazePosterURL(try container.decodeIfPresent(String.self, forKey: .tvMazePosterURL))
        fanartTVPosterURL = Self.sanitizedFanartTVPosterURL(try container.decodeIfPresent(String.self, forKey: .fanartTVPosterURL))
        titlelessPosterURL = Self.sanitizedTitlelessPosterURL(
            try container.decodeIfPresent(String.self, forKey: .titlelessPosterURL)
                ?? alternate.decodeIfPresent(String.self, forKey: .titlelessPosterURL)
        )
        catalogSource = try? container.decode(VerifiedCatalogSource.self, forKey: .catalogSource)
        serverCatalogueVerified = try container.decodeIfPresent(Bool.self, forKey: .serverCatalogueVerified)
            ?? alternate.decodeIfPresent(Bool.self, forKey: .serverCatalogueVerified)
        productionFilterExempt = try container.decodeIfPresent(Bool.self, forKey: .productionFilterExempt)
        let allowedPendingFields: Set<String> = ["production", "ageRating", "rating", "runtime"]
        let decodedPendingFields = try container.decodeIfPresent([String].self, forKey: .metadataPending) ?? []
        metadataPending = Array(Set(decodedPendingFields.filter { allowedPendingFields.contains($0) })).sorted()
        ageRating = try container.decodeIfPresent(String.self, forKey: .ageRating)
        runtimeMinutes = try container.decodeIfPresent(Int.self, forKey: .runtimeMinutes).flatMap { $0 > 0 && $0 <= 1_000 ? $0 : nil }
        runtimeMinMinutes = try container.decodeIfPresent(Int.self, forKey: .runtimeMinMinutes).flatMap { $0 > 0 && $0 <= 1_000 ? $0 : nil }
        runtimeMaxMinutes = try container.decodeIfPresent(Int.self, forKey: .runtimeMaxMinutes).flatMap { $0 > 0 && $0 <= 1_000 ? $0 : nil }
        productionCompanies = try container.decodeIfPresent([String].self, forKey: .productionCompanies)
        productionNetworks = try container.decodeIfPresent([String].self, forKey: .productionNetworks)
        productionCreators = try container.decodeIfPresent([String].self, forKey: .productionCreators)
        productionStudios = try container.decodeIfPresent([String].self, forKey: .productionStudios)
        productionMetadataChecked = try container.decodeIfPresent(Bool.self, forKey: .productionMetadataChecked)
        databaseId = try container.decodeIfPresent(String.self, forKey: .databaseId)
            ?? alternate.decodeIfPresent(String.self, forKey: .databaseId)
        catalogueTMDBID = (try? container.decode(Int.self, forKey: .catalogueTMDBID))
            ?? (try? alternate.decode(Int.self, forKey: .catalogueTMDBID))
        catalogueSeasons = try container.decodeIfPresent([TMDBCatalogueSeason].self, forKey: .catalogueSeasons)
        catalogueEpisodes = try container.decodeIfPresent([TMDBCatalogueEpisode].self, forKey: .catalogueEpisodes)
        catalogueEpisodeSourceOnly = try container.decodeIfPresent(Bool.self, forKey: .catalogueEpisodeSourceOnly)
            ?? alternate.decodeIfPresent(Bool.self, forKey: .catalogueEpisodeSourceOnly)
        catalogueMetadataJSON = try container.decodeIfPresent(String.self, forKey: .catalogueMetadataJSON)
            ?? alternate.decodeIfPresent(String.self, forKey: .catalogueMetadataJSON)
        // Unknown/duplicate pending markers are ignored above. The persisted
        // library may contain a longer list from an older server; it must not
        // make an otherwise valid saved collection undecodable.
    }

    var displayTitle: String {
        return title ?? name ?? "Unknown Title"
    }

    var displayDate: String {
        return releaseDate ?? firstAirDate ?? ""
    }

    var isMovie: Bool {
        return mediaType == "movie"
    }

    var isTVShow: Bool {
        return mediaType == "tv"
    }

    /// Shared anime classification for catalogue presentation and filtering.
    /// Keep the same identity, explicit hint, and Asian-animation fallback used by detail artwork.
    var isAnime: Bool {
        let language = originalLanguage?.lowercased() ?? ""
        let asianAnimationCountries: Set<String> = ["JP", "CN", "KR", "TW"]
        // The server database emits media_type="anime" for authoritative
        // catalogue rows. Do not require a secondary hint or identity seed:
        // older/partial database rows may omit both, and falling through here
        // sends the provider row ID to TMDB as /tv/{id} when opening details.
        return mediaType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "anime"
            || animeIdentitySeed != nil
            || isAnimeHint == true
            || (genreIds?.contains(16) == true
                && (["ja", "zh", "ko"].contains(language)
                    || originCountry?.contains(where: { asianAnimationCountries.contains($0) }) == true))
    }

    /// Poster used only by catalogue/browse cards. These cards intentionally
    /// use the regular title-bearing TMDB poster; detail pages continue to use
    /// the separately validated titleless artwork pipeline.
    var cataloguePosterURL: String? {
        // Browse cards intentionally use the ordinary title-bearing TMDB
        // poster for every media type, including anime. The titleless artwork
        // pipeline is reserved for full detail-page hero backgrounds.
        if let posterURL, let url = URL(string: posterURL), url.scheme?.lowercased() == "https", url.host != nil {
            return url.absoluteString
        }
        if let posterPath, !posterPath.isEmpty {
            return TMDBImageRequestPolicy.urlString(for: posterPath, kind: .poster)
        }
        // Anivault is the active anime catalogue. Its title-bearing poster
        // is the Browse fallback when TMDB has no poster; detail heroes stay
        // on the separate titleless-artwork pipeline.
        if isAnime, isServerCatalogueVerified,
           (catalogSource == .aniKoto || catalogSource == .aniDubEnglish || catalogSource == .aniDubSpanish || catalogSource == .aniDubBoth || catalogSource == .flixLatam),
           let animeArtworkURL, !animeArtworkURL.isEmpty {
            return animeArtworkURL
        }
        if !isMovie, let backdropPath, !backdropPath.isEmpty {
            // Some verified TV catalogue rows have a usable TMDB backdrop but
            // no portrait poster. The server deliberately exposes that as the
            // final catalogue-card fallback rather than leaving a blank tile.
            return TMDBImageRequestPolicy.urlString(for: backdropPath, kind: .poster)
        }
        if isMovie { return fanartTVPosterURL }
        return tvMazePosterURL ?? fanartTVPosterURL
    }

    var fullPosterURL: String? {
        // Browse cards use title-bearing poster art. The separate detail-page
        // hero continues to use titlelessPosterURL / artwork.url.
        if let posterURL,
           let url = URL(string: posterURL),
           url.scheme?.lowercased() == "https",
           url.host != nil {
            return url.absoluteString
        }

        let language = originalLanguage?.lowercased() ?? ""
        let asianAnimationCountries: Set<String> = ["JP", "CN", "KR", "TW"]
        let isAnime = animeIdentitySeed != nil
            || isAnimeHint == true
            || (genreIds?.contains(16) == true
                && (["ja", "zh", "ko"].contains(language)
                    || originCountry?.contains(where: { asianAnimationCountries.contains($0) }) == true))

        if isAnime,
           let animeArtworkURL,
           let url = URL(string: animeArtworkURL),
           url.scheme?.lowercased() == "https",
           url.host != nil {
            return url.absoluteString
        }

        if let posterPath, !posterPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return TMDBImageRequestPolicy.urlString(for: posterPath, kind: .poster)
        }

        if isAnime {
            return fanartTVPosterURL
        }
        if isMovie {
            return fanartTVPosterURL
        }
        return tvMazePosterURL ?? fanartTVPosterURL
    }

    var fullBackdropURL: String? {
        if let heroArtworkURL, let url = URL(string: heroArtworkURL), url.scheme?.lowercased() == "https", url.host != nil {
            return url.absoluteString
        }
        guard let backdropPath else { return nil }
        return TMDBImageRequestPolicy.urlString(for: backdropPath, kind: .backdrop)
    }

    var isProviderOwnedAnime: Bool {
        guard isAnimeHint == true else { return false }
        return catalogSource == .aniKoto
            || catalogSource == .aniDubEnglish
            || catalogSource == .aniDubSpanish
            || catalogSource == .aniDubBoth
    }

    var stableIdentity: String {
        if isAnime {
            if let aniListID = animeIdentitySeed?.anilistId, aniListID > 0 {
                return "anime-anilist-\(aniListID)"
            }
            if let malID = animeIdentitySeed?.malId, malID > 0 {
                return "anime-mal-\(malID)"
            }
            if let kitsuID = animeIdentitySeed?.kitsuId, kitsuID > 0 {
                return "anime-kitsu-\(kitsuID)"
            }
        }
        guard isProviderOwnedAnime else { return "\(mediaType)-\(id)" }
        return "anime-provider-\(catalogSource?.rawValue ?? "verified")-\(id)"
    }

    /// User-controlled backups and peer/cloud payloads can persist this model
    /// without passing through TMDB's network decoder. Keep identity-sized
    /// integers within the range used by progress and episode-key arithmetic,
    /// while retaining an otherwise usable neighboring result.
    var sanitizedForPersistence: TMDBSearchResult? {
        guard ProgressPersistencePolicy.validPositiveIdentifier(id) else {
            return nil
        }
        let normalizedMediaType = mediaType
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard ["movie", "tv", "anime"].contains(normalizedMediaType),
              popularity.isFinite,
              popularity >= 0,
              voteAverage.map({ $0.isFinite && (0...10).contains($0) }) ?? true,
              voteCount.map({ (0...ProgressPersistencePolicy.maximumIdentifier).contains($0) }) ?? true else {
            return nil
        }
        let safeGenreIDs = genreIds.map { values in
            Array(values.filter(ProgressPersistencePolicy.validPositiveIdentifier).prefix(128))
        }
        return TMDBSearchResult(
            id: id,
            mediaType: normalizedMediaType,
            title: title,
            name: name,
            originalName: originalName,
            overview: overview,
            posterPath: posterPath,
            posterURL: posterURL,
            heroArtworkURL: heroArtworkURL,
            titleLogoURL: titleLogoURL,
            backdropPath: backdropPath,
            releaseDate: releaseDate,
            firstAirDate: firstAirDate,
            voteAverage: voteAverage,
            popularity: popularity,
            adult: adult,
            genreIds: safeGenreIDs,
            genreNames: genreNames,
            originalLanguage: originalLanguage,
            originCountry: originCountry,
            voteCount: voteCount,
            minimumVoteAverage: minimumVoteAverage,
            isAnimeHint: normalizedMediaType == "anime" ? true : isAnimeHint,
            animeIdentitySeed: animeIdentitySeed?.sanitizedForPersistence,
            animeArtworkURL: animeArtworkURL,
            animeLogoURL: animeLogoURL,
            animeTags: animeTags,
            tvMazePosterURL: tvMazePosterURL,
            fanartTVPosterURL: fanartTVPosterURL,
            titlelessPosterURL: titlelessPosterURL,
            catalogSource: catalogSource,
            serverCatalogueVerified: serverCatalogueVerified,
            productionFilterExempt: productionFilterExempt,
            metadataPending: metadataPending,
            ageRating: ageRating,
            runtimeMinutes: runtimeMinutes,
            runtimeMinMinutes: runtimeMinMinutes,
            runtimeMaxMinutes: runtimeMaxMinutes,
            productionCompanies: productionCompanies,
            productionNetworks: productionNetworks,
            productionCreators: productionCreators,
            productionStudios: productionStudios,
            productionMetadataChecked: productionMetadataChecked,
            databaseId: databaseId,
            catalogueTMDBID: catalogueTMDBID,
            catalogueSeasons: catalogueSeasons,
            catalogueEpisodes: catalogueEpisodes,
            catalogueEpisodeSourceOnly: catalogueEpisodeSourceOnly,
            catalogueMetadataJSON: catalogueMetadataJSON
        )
    }

    private static func sanitizedAnimeTags(_ values: [String]?) -> [String]? {
        guard let values, !values.isEmpty else { return nil }
        var seen = Set<String>()
        let result = values.prefix(256).compactMap { rawValue -> String? in
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.utf8.count <= 120 else { return nil }
            let key = value
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .joined()
            guard !key.isEmpty, seen.insert(key).inserted else { return nil }
            return value
        }.prefix(80)
        return result.isEmpty ? nil : Array(result)
    }

    private static func sanitizedGenreNames(_ values: [String]?) -> [String]? {
        guard let values else { return nil }
        var seen = Set<String>()
        let names = values.prefix(128).compactMap { raw -> String? in
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.utf8.count <= 100,
                  seen.insert(value.lowercased()).inserted else { return nil }
            return value
        }
        return names.isEmpty ? nil : Array(names)
    }

    private static func sanitizedDatabaseArtworkURL(_ rawValue: String?) -> String? {
        // The catalogue can store artwork on its own object storage or on
        // provider/CDN hosts (including TMDB and signed image CDNs). Restrict
        // to valid HTTPS URLs without embedded credentials, but do not discard
        // legitimate saved TV logos/backdrops merely because the host is not
        // storageapi.dev.
        guard let rawValue, rawValue.utf8.count <= 2_048,
              let components = URLComponents(string: rawValue),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return nil }
        return components.url?.absoluteString
    }

    private static func sanitizedAnimeArtworkURL(_ rawValue: String?) -> String? {
        guard let rawValue, rawValue.utf8.count <= 2048,
              let components = URLComponents(string: rawValue),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(),
              host == "storageapi.dev" || host.hasSuffix(".storageapi.dev")
                || host == "anilist.co" || host.hasSuffix(".anilist.co")
                || host == "taizen.moe" || host.hasSuffix(".taizen.moe")
                || host == "anikoto.cz" || host.hasSuffix(".anikoto.cz")
                || host == "anikoto.to" || host.hasSuffix(".anikoto.to")
                || host == "flixlatam.com" || host.hasSuffix(".flixlatam.com")
                || host == "image.tmdb.org"
                || host == "cdn.anipixcdn.co" || host.hasSuffix(".anipixcdn.co"),
              components.user == nil, components.password == nil else { return nil }
        return components.url?.absoluteString
    }

    private static func sanitizedTVMazePosterURL(_ rawValue: String?) -> String? {
        guard let rawValue, rawValue.utf8.count <= 2_048,
              let components = URLComponents(string: rawValue),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "static.tvmaze.com",
              components.user == nil, components.password == nil else { return nil }
        return components.url?.absoluteString
    }

    private static func sanitizedTitlelessPosterURL(_ rawValue: String?) -> String? {
        guard let rawValue, rawValue.utf8.count <= 2_048,
              let components = URLComponents(string: rawValue),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "image.tmdb.org",
              components.path.range(of: #"^/t/p/(?:w\d+|original)/[^?#]+$"#, options: .regularExpression) != nil,
              components.user == nil, components.password == nil else { return nil }
        return components.url?.absoluteString
    }

    private static func sanitizedFanartTVPosterURL(_ rawValue: String?) -> String? {
        guard let rawValue, rawValue.utf8.count <= 2_048,
              let components = URLComponents(string: rawValue),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "assets.fanart.tv",
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil,
              components.fragment == nil else { return nil }
        return components.url?.absoluteString
    }

    func withCatalogSource(
        _ source: VerifiedCatalogSource,
        releaseYear: Int? = nil
    ) -> TMDBSearchResult {
        let catalogueYearDate = releaseYear.map { String(format: "%04d-01-01", $0) }
        return TMDBSearchResult(
            id: id,
            mediaType: mediaType,
            title: title,
            name: name,
            originalName: originalName,
            overview: overview,
            posterPath: posterPath,
            posterURL: posterURL,
            heroArtworkURL: heroArtworkURL,
            titleLogoURL: titleLogoURL,
            backdropPath: backdropPath,
            releaseDate: releaseDate ?? (mediaType == "movie" ? catalogueYearDate : nil),
            firstAirDate: firstAirDate ?? (mediaType == "tv" ? catalogueYearDate : nil),
            voteAverage: voteAverage,
            popularity: popularity,
            adult: adult,
            genreIds: genreIds,
            genreNames: genreNames,
            originalLanguage: originalLanguage,
            originCountry: originCountry,
            voteCount: voteCount,
            minimumVoteAverage: minimumVoteAverage,
            isAnimeHint: isAnimeHint,
            animeIdentitySeed: animeIdentitySeed,
            animeArtworkURL: animeArtworkURL,
            animeLogoURL: animeLogoURL,
            animeTags: animeTags,
            tvMazePosterURL: tvMazePosterURL,
            fanartTVPosterURL: fanartTVPosterURL,
            titlelessPosterURL: titlelessPosterURL,
            catalogSource: source,
            serverCatalogueVerified: serverCatalogueVerified,
            productionFilterExempt: productionFilterExempt,
            metadataPending: metadataPending,
            ageRating: ageRating,
            runtimeMinutes: runtimeMinutes,
            runtimeMinMinutes: runtimeMinMinutes,
            runtimeMaxMinutes: runtimeMaxMinutes,
            productionCompanies: productionCompanies,
            productionNetworks: productionNetworks,
            productionCreators: productionCreators,
            productionStudios: productionStudios,
            productionMetadataChecked: productionMetadataChecked,
            databaseId: databaseId,
            catalogueTMDBID: catalogueTMDBID,
            catalogueSeasons: catalogueSeasons,
            catalogueEpisodes: catalogueEpisodes,
            catalogueEpisodeSourceOnly: catalogueEpisodeSourceOnly,
            catalogueMetadataJSON: catalogueMetadataJSON
        )
    }

    func withFanartTVPosterURL(_ url: String?) -> TMDBSearchResult {
        TMDBSearchResult(
            id: id,
            mediaType: mediaType,
            title: title,
            name: name,
            originalName: originalName,
            overview: overview,
            posterPath: posterPath,
            posterURL: posterURL,
            heroArtworkURL: heroArtworkURL,
            titleLogoURL: titleLogoURL,
            backdropPath: backdropPath,
            releaseDate: releaseDate,
            firstAirDate: firstAirDate,
            voteAverage: voteAverage,
            popularity: popularity,
            adult: adult,
            genreIds: genreIds,
            genreNames: genreNames,
            originalLanguage: originalLanguage,
            originCountry: originCountry,
            voteCount: voteCount,
            minimumVoteAverage: minimumVoteAverage,
            isAnimeHint: isAnimeHint,
            animeIdentitySeed: animeIdentitySeed,
            animeArtworkURL: animeArtworkURL,
            animeLogoURL: animeLogoURL,
            animeTags: animeTags,
            tvMazePosterURL: tvMazePosterURL,
            fanartTVPosterURL: url,
            titlelessPosterURL: titlelessPosterURL,
            catalogSource: catalogSource,
            serverCatalogueVerified: serverCatalogueVerified,
            productionFilterExempt: productionFilterExempt,
            metadataPending: metadataPending,
            ageRating: ageRating,
            runtimeMinutes: runtimeMinutes,
            runtimeMinMinutes: runtimeMinMinutes,
            runtimeMaxMinutes: runtimeMaxMinutes,
            productionCompanies: productionCompanies,
            productionNetworks: productionNetworks,
            productionCreators: productionCreators,
            productionStudios: productionStudios,
            productionMetadataChecked: productionMetadataChecked,
            databaseId: databaseId,
            catalogueTMDBID: catalogueTMDBID,
            catalogueSeasons: catalogueSeasons,
            catalogueEpisodes: catalogueEpisodes,
            catalogueEpisodeSourceOnly: catalogueEpisodeSourceOnly,
            catalogueMetadataJSON: catalogueMetadataJSON
        )
    }

    func withAnimeArtworkURL(_ url: String?, englishTitle: String? = nil, anilistID: Int? = nil) -> TMDBSearchResult {
        let cleanedEnglishTitle = englishTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = cleanedEnglishTitle.flatMap { $0.isEmpty ? nil : $0 }
        let hasVerifiedRegularPoster: Bool = {
            guard let catalogueMetadataJSON,
                  let data = catalogueMetadataJSON.data(using: .utf8),
                  let metadata = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return false
            }
            let artwork = metadata["artwork"] as? [String: Any] ?? [:]
            let language = String(
                artwork["titleLanguage"] as? String
                    ?? metadata["artworkLanguage"] as? String
                    ?? metadata["titleLanguage"] as? String
                    ?? ""
            ).lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
            let source = artwork["titleLanguageSource"] as? String
                ?? metadata["titleLanguageSource"] as? String
                ?? ""
            let verified = artwork["titleLanguageVerified"] as? Bool == true
                || metadata["animeArtworkAssetVerified"] as? Bool == true
                || metadata["localizedPosterTitleLanguageVerified"] as? Bool == true
            let titleless = artwork["titleless"] as? Bool == true
                || artwork["posterTitleless"] as? Bool == true
                || metadata["posterTitleless"] as? Bool == true
            return verified && !source.isEmpty && ["en", "es"].contains(language) && !titleless
        }()
        // A non-empty legacy posterURL is not proof that its printed title is
        // English. Prefer AniList's mapped cover unless the database explicitly
        // verified its own regular English/Spanish poster.
        let preferredPoster = hasVerifiedRegularPoster
            ? (posterURL ?? url)
            : (url ?? posterURL)
        return TMDBSearchResult(
            id: id,
            mediaType: mediaType,
            title: displayTitle ?? title,
            name: displayTitle ?? name,
            originalName: originalName,
            overview: overview,
            posterPath: posterPath,
            posterURL: preferredPoster,
            heroArtworkURL: heroArtworkURL,
            titleLogoURL: titleLogoURL,
            backdropPath: backdropPath,
            releaseDate: releaseDate,
            firstAirDate: firstAirDate,
            voteAverage: voteAverage,
            popularity: popularity,
            adult: adult,
            genreIds: genreIds,
            genreNames: genreNames,
            originalLanguage: originalLanguage,
            originCountry: originCountry,
            voteCount: voteCount,
            minimumVoteAverage: minimumVoteAverage,
            isAnimeHint: isAnimeHint,
            animeIdentitySeed: anilistID.flatMap { $0 > 0 ? AnimeMediaIdentitySeed(anilistId: $0, malId: animeIdentitySeed?.malId, kitsuId: animeIdentitySeed?.kitsuId, format: animeIdentitySeed?.format, animeTags: animeIdentitySeed?.animeTags) : nil } ?? animeIdentitySeed,
            animeArtworkURL: url,
            animeLogoURL: animeLogoURL,
            animeTags: animeTags,
            tvMazePosterURL: tvMazePosterURL,
            fanartTVPosterURL: fanartTVPosterURL,
            titlelessPosterURL: titlelessPosterURL,
            catalogSource: catalogSource,
            serverCatalogueVerified: serverCatalogueVerified,
            productionFilterExempt: productionFilterExempt,
            metadataPending: metadataPending,
            ageRating: ageRating,
            runtimeMinutes: runtimeMinutes,
            runtimeMinMinutes: runtimeMinMinutes,
            runtimeMaxMinutes: runtimeMaxMinutes,
            productionCompanies: productionCompanies,
            productionNetworks: productionNetworks,
            productionCreators: productionCreators,
            productionStudios: productionStudios,
            productionMetadataChecked: productionMetadataChecked,
            databaseId: databaseId,
            catalogueTMDBID: catalogueTMDBID,
            catalogueSeasons: catalogueSeasons,
            catalogueEpisodes: catalogueEpisodes,
            catalogueEpisodeSourceOnly: catalogueEpisodeSourceOnly,
            catalogueMetadataJSON: catalogueMetadataJSON
        )
    }

    func withAnimeTags(_ tags: [String]?) -> TMDBSearchResult {
        TMDBSearchResult(
            id: id,
            mediaType: mediaType,
            title: title,
            name: name,
            originalName: originalName,
            overview: overview,
            posterPath: posterPath,
            posterURL: posterURL,
            heroArtworkURL: heroArtworkURL,
            titleLogoURL: titleLogoURL,
            backdropPath: backdropPath,
            releaseDate: releaseDate,
            firstAirDate: firstAirDate,
            voteAverage: voteAverage,
            popularity: popularity,
            adult: adult,
            genreIds: genreIds,
            genreNames: genreNames,
            originalLanguage: originalLanguage,
            originCountry: originCountry,
            voteCount: voteCount,
            minimumVoteAverage: minimumVoteAverage,
            isAnimeHint: isAnimeHint,
            animeIdentitySeed: animeIdentitySeed,
            animeArtworkURL: animeArtworkURL,
            animeLogoURL: animeLogoURL,
            animeTags: tags,
            tvMazePosterURL: tvMazePosterURL,
            fanartTVPosterURL: fanartTVPosterURL,
            titlelessPosterURL: titlelessPosterURL,
            catalogSource: catalogSource,
            serverCatalogueVerified: serverCatalogueVerified,
            productionFilterExempt: productionFilterExempt,
            metadataPending: metadataPending,
            ageRating: ageRating,
            runtimeMinutes: runtimeMinutes,
            runtimeMinMinutes: runtimeMinMinutes,
            runtimeMaxMinutes: runtimeMaxMinutes,
            productionCompanies: productionCompanies,
            productionNetworks: productionNetworks,
            productionCreators: productionCreators,
            productionStudios: productionStudios,
            productionMetadataChecked: productionMetadataChecked,
            databaseId: databaseId,
            catalogueTMDBID: catalogueTMDBID,
            catalogueSeasons: catalogueSeasons,
            catalogueEpisodes: catalogueEpisodes,
            catalogueEpisodeSourceOnly: catalogueEpisodeSourceOnly,
            catalogueMetadataJSON: catalogueMetadataJSON
        )
    }

    func mergingAnimeMetadata(
        genres: [String],
        tags: [String],
        studios: [String],
        ageRating: String?
    ) -> TMDBSearchResult {
        TMDBSearchResult(
            id: id,
            mediaType: mediaType,
            title: title,
            name: name,
            originalName: originalName,
            overview: overview,
            posterPath: posterPath,
            posterURL: posterURL,
            heroArtworkURL: heroArtworkURL,
            titleLogoURL: titleLogoURL,
            backdropPath: backdropPath,
            releaseDate: releaseDate,
            firstAirDate: firstAirDate,
            voteAverage: voteAverage,
            popularity: popularity,
            adult: adult,
            genreIds: genreIds,
            genreNames: Array(Set((genreNames ?? []) + genres)).sorted(),
            originalLanguage: originalLanguage,
            originCountry: originCountry,
            voteCount: voteCount,
            minimumVoteAverage: minimumVoteAverage,
            isAnimeHint: true,
            animeIdentitySeed: animeIdentitySeed,
            animeArtworkURL: animeArtworkURL,
            animeLogoURL: animeLogoURL,
            animeTags: Array(Set((animeTags ?? []) + tags)).sorted(),
            tvMazePosterURL: tvMazePosterURL,
            fanartTVPosterURL: fanartTVPosterURL,
            titlelessPosterURL: titlelessPosterURL,
            catalogSource: catalogSource,
            serverCatalogueVerified: serverCatalogueVerified,
            productionFilterExempt: productionFilterExempt,
            metadataPending: metadataPending,
            ageRating: ageRating ?? self.ageRating,
            runtimeMinutes: runtimeMinutes,
            runtimeMinMinutes: runtimeMinMinutes,
            runtimeMaxMinutes: runtimeMaxMinutes,
            productionCompanies: productionCompanies,
            productionNetworks: productionNetworks,
            productionCreators: productionCreators,
            productionStudios: Array(Set((productionStudios ?? []) + studios)).sorted(),
            productionMetadataChecked: productionMetadataChecked,
            databaseId: databaseId,
            catalogueTMDBID: catalogueTMDBID,
            catalogueSeasons: catalogueSeasons,
            catalogueEpisodes: catalogueEpisodes,
            catalogueEpisodeSourceOnly: catalogueEpisodeSourceOnly,
            catalogueMetadataJSON: catalogueMetadataJSON
        )
    }

    func withAnimeIdentitySeed(_ seed: AnimeMediaIdentitySeed?) -> TMDBSearchResult {
        TMDBSearchResult(
            id: id,
            mediaType: mediaType,
            title: title,
            name: name,
            originalName: originalName,
            overview: overview,
            posterPath: posterPath,
            posterURL: posterURL,
            heroArtworkURL: heroArtworkURL,
            titleLogoURL: titleLogoURL,
            backdropPath: backdropPath,
            releaseDate: releaseDate,
            firstAirDate: firstAirDate,
            voteAverage: voteAverage,
            popularity: popularity,
            adult: adult,
            genreIds: genreIds,
            genreNames: genreNames,
            originalLanguage: originalLanguage,
            originCountry: originCountry,
            voteCount: voteCount,
            minimumVoteAverage: minimumVoteAverage,
            isAnimeHint: isAnimeHint,
            animeIdentitySeed: seed?.sanitizedForPersistence,
            animeArtworkURL: animeArtworkURL,
            animeLogoURL: animeLogoURL,
            animeTags: animeTags ?? seed?.animeTags,
            tvMazePosterURL: tvMazePosterURL,
            fanartTVPosterURL: fanartTVPosterURL,
            titlelessPosterURL: titlelessPosterURL,
            catalogSource: catalogSource,
            serverCatalogueVerified: serverCatalogueVerified,
            productionFilterExempt: productionFilterExempt,
            metadataPending: metadataPending,
            ageRating: ageRating,
            runtimeMinutes: runtimeMinutes,
            runtimeMinMinutes: runtimeMinMinutes,
            runtimeMaxMinutes: runtimeMaxMinutes,
            productionCompanies: productionCompanies,
            productionNetworks: productionNetworks,
            productionCreators: productionCreators,
            productionStudios: productionStudios,
            productionMetadataChecked: productionMetadataChecked,
            databaseId: databaseId,
            catalogueTMDBID: catalogueTMDBID,
            catalogueSeasons: catalogueSeasons,
            catalogueEpisodes: catalogueEpisodes,
            catalogueEpisodeSourceOnly: catalogueEpisodeSourceOnly,
            catalogueMetadataJSON: catalogueMetadataJSON
        )
    }

    func withAnimeLogoURL(_ url: String?) -> TMDBSearchResult {
        TMDBSearchResult(
            id: id,
            mediaType: mediaType,
            title: title,
            name: name,
            originalName: originalName,
            overview: overview,
            posterPath: posterPath,
            posterURL: posterURL,
            heroArtworkURL: heroArtworkURL,
            titleLogoURL: titleLogoURL,
            backdropPath: backdropPath,
            releaseDate: releaseDate,
            firstAirDate: firstAirDate,
            voteAverage: voteAverage,
            popularity: popularity,
            adult: adult,
            genreIds: genreIds,
            genreNames: genreNames,
            originalLanguage: originalLanguage,
            originCountry: originCountry,
            voteCount: voteCount,
            minimumVoteAverage: minimumVoteAverage,
            isAnimeHint: isAnimeHint,
            animeIdentitySeed: animeIdentitySeed,
            animeArtworkURL: animeArtworkURL,
            animeLogoURL: url,
            animeTags: animeTags,
            tvMazePosterURL: tvMazePosterURL,
            fanartTVPosterURL: fanartTVPosterURL,
            titlelessPosterURL: titlelessPosterURL,
            catalogSource: catalogSource,
            serverCatalogueVerified: serverCatalogueVerified,
            productionFilterExempt: productionFilterExempt,
            metadataPending: metadataPending,
            ageRating: ageRating,
            runtimeMinutes: runtimeMinutes,
            runtimeMinMinutes: runtimeMinMinutes,
            runtimeMaxMinutes: runtimeMaxMinutes,
            productionCompanies: productionCompanies,
            productionNetworks: productionNetworks,
            productionCreators: productionCreators,
            productionStudios: productionStudios,
            productionMetadataChecked: productionMetadataChecked,
            databaseId: databaseId,
            catalogueTMDBID: catalogueTMDBID,
            catalogueSeasons: catalogueSeasons,
            catalogueEpisodes: catalogueEpisodes,
            catalogueEpisodeSourceOnly: catalogueEpisodeSourceOnly,
            catalogueMetadataJSON: catalogueMetadataJSON
        )
    }

    func withTVMazePosterURL(_ url: String?) -> TMDBSearchResult {
        TMDBSearchResult(
            id: id,
            mediaType: mediaType,
            title: title,
            name: name,
            originalName: originalName,
            overview: overview,
            posterPath: posterPath,
            posterURL: posterURL,
            heroArtworkURL: heroArtworkURL,
            titleLogoURL: titleLogoURL,
            backdropPath: backdropPath,
            releaseDate: releaseDate,
            firstAirDate: firstAirDate,
            voteAverage: voteAverage,
            popularity: popularity,
            adult: adult,
            genreIds: genreIds,
            genreNames: genreNames,
            originalLanguage: originalLanguage,
            originCountry: originCountry,
            voteCount: voteCount,
            minimumVoteAverage: minimumVoteAverage,
            isAnimeHint: isAnimeHint,
            animeIdentitySeed: animeIdentitySeed,
            animeArtworkURL: animeArtworkURL,
            animeLogoURL: animeLogoURL,
            animeTags: animeTags,
            tvMazePosterURL: url,
            fanartTVPosterURL: fanartTVPosterURL,
            titlelessPosterURL: titlelessPosterURL,
            catalogSource: catalogSource,
            serverCatalogueVerified: serverCatalogueVerified,
            productionFilterExempt: productionFilterExempt,
            metadataPending: metadataPending,
            ageRating: ageRating,
            runtimeMinutes: runtimeMinutes,
            runtimeMinMinutes: runtimeMinMinutes,
            runtimeMaxMinutes: runtimeMaxMinutes,
            productionCompanies: productionCompanies,
            productionNetworks: productionNetworks,
            productionCreators: productionCreators,
            productionStudios: productionStudios,
            productionMetadataChecked: productionMetadataChecked,
            databaseId: databaseId,
            catalogueTMDBID: catalogueTMDBID,
            catalogueSeasons: catalogueSeasons,
            catalogueEpisodes: catalogueEpisodes,
            catalogueEpisodeSourceOnly: catalogueEpisodeSourceOnly,
            catalogueMetadataJSON: catalogueMetadataJSON
        )
    }

    func withAnimeHint(_ value: Bool) -> TMDBSearchResult {
        TMDBSearchResult(
            id: id,
            mediaType: mediaType,
            title: title,
            name: name,
            originalName: originalName,
            overview: overview,
            posterPath: posterPath,
            posterURL: posterURL,
            heroArtworkURL: heroArtworkURL,
            titleLogoURL: titleLogoURL,
            backdropPath: backdropPath,
            releaseDate: releaseDate,
            firstAirDate: firstAirDate,
            voteAverage: voteAverage,
            popularity: popularity,
            adult: adult,
            genreIds: genreIds,
            genreNames: genreNames,
            originalLanguage: originalLanguage,
            originCountry: originCountry,
            voteCount: voteCount,
            minimumVoteAverage: minimumVoteAverage,
            isAnimeHint: value,
            animeIdentitySeed: animeIdentitySeed,
            animeArtworkURL: animeArtworkURL,
            animeLogoURL: animeLogoURL,
            animeTags: animeTags,
            tvMazePosterURL: tvMazePosterURL,
            fanartTVPosterURL: fanartTVPosterURL,
            titlelessPosterURL: titlelessPosterURL,
            catalogSource: catalogSource,
            serverCatalogueVerified: serverCatalogueVerified,
            productionFilterExempt: productionFilterExempt,
            metadataPending: metadataPending,
            ageRating: ageRating,
            runtimeMinutes: runtimeMinutes,
            runtimeMinMinutes: runtimeMinMinutes,
            runtimeMaxMinutes: runtimeMaxMinutes,
            productionCompanies: productionCompanies,
            productionNetworks: productionNetworks,
            productionCreators: productionCreators,
            productionStudios: productionStudios,
            productionMetadataChecked: productionMetadataChecked,
            databaseId: databaseId,
            catalogueTMDBID: catalogueTMDBID,
            catalogueSeasons: catalogueSeasons,
            catalogueEpisodes: catalogueEpisodes,
            catalogueEpisodeSourceOnly: catalogueEpisodeSourceOnly,
            catalogueMetadataJSON: catalogueMetadataJSON
        )
    }
}

struct TMDBMovieSearchResponse: Decodable {
    let page: Int
    let results: [TMDBMovie]
    let totalPages: Int
    let totalResults: Int
    let skippedResultCount: Int

    enum CodingKeys: String, CodingKey {
        case page, results
        case totalPages = "total_pages"
        case totalResults = "total_results"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let lossyResults = try container.decodeIfPresent(TMDBLossyDecodableArray<TMDBMovie>.self, forKey: .results)

        page = try container.decodeIfPresent(Int.self, forKey: .page) ?? 1
        results = lossyResults?.elements ?? []
        totalPages = try container.decodeIfPresent(Int.self, forKey: .totalPages) ?? 1
        totalResults = try container.decodeIfPresent(Int.self, forKey: .totalResults) ?? results.count
        skippedResultCount = lossyResults?.skippedCount ?? 0
    }

    init(page: Int, results: [TMDBMovie], totalPages: Int, totalResults: Int, skippedResultCount: Int = 0) {
        self.page = page
        self.results = results
        self.totalPages = totalPages
        self.totalResults = totalResults
        self.skippedResultCount = skippedResultCount
    }
}

struct TMDBTVSearchResponse: Decodable {
    let page: Int
    let results: [TMDBTVShow]
    let totalPages: Int
    let totalResults: Int
    let skippedResultCount: Int

    enum CodingKeys: String, CodingKey {
        case page, results
        case totalPages = "total_pages"
        case totalResults = "total_results"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let lossyResults = try container.decodeIfPresent(TMDBLossyDecodableArray<TMDBTVShow>.self, forKey: .results)

        page = try container.decodeIfPresent(Int.self, forKey: .page) ?? 1
        results = lossyResults?.elements ?? []
        totalPages = try container.decodeIfPresent(Int.self, forKey: .totalPages) ?? 1
        totalResults = try container.decodeIfPresent(Int.self, forKey: .totalResults) ?? results.count
        skippedResultCount = lossyResults?.skippedCount ?? 0
    }

    init(page: Int, results: [TMDBTVShow], totalPages: Int, totalResults: Int, skippedResultCount: Int = 0) {
        self.page = page
        self.results = results
        self.totalPages = totalPages
        self.totalResults = totalResults
        self.skippedResultCount = skippedResultCount
    }
}

struct TMDBMovie: Codable, Identifiable {
    let id: Int
    let title: String
    let overview: String?
    let posterPath: String?
    let backdropPath: String?
    let releaseDate: String?
    let voteAverage: Double
    let popularity: Double
    let adult: Bool?
    let genreIds: [Int]?
    let originalLanguage: String?
    let originCountry: [String]?

    enum CodingKeys: String, CodingKey {
        case id, title, overview, popularity, adult
        case posterPath = "poster_path"
        case backdropPath = "backdrop_path"
        case releaseDate = "release_date"
        case voteAverage = "vote_average"
        case genreIds = "genre_ids"
        case originalLanguage = "original_language"
        case originCountry = "origin_country"
    }

    var fullPosterURL: String? {
        guard let posterPath else { return nil }
        return TMDBImageRequestPolicy.urlString(for: posterPath, kind: .poster)
    }

    var fullBackdropURL: String? {
        guard let backdropPath else { return nil }
        return TMDBImageRequestPolicy.urlString(for: backdropPath, kind: .backdrop)
    }

    var asSearchResult: TMDBSearchResult {
        return TMDBSearchResult(
            id: id,
            mediaType: "movie",
            title: title,
            name: nil,
            overview: overview,
            posterPath: posterPath,
            backdropPath: backdropPath,
            releaseDate: releaseDate,
            firstAirDate: nil,
            voteAverage: voteAverage,
            popularity: popularity,
            adult: adult,
            genreIds: genreIds,
            originalLanguage: originalLanguage,
            originCountry: originCountry
        )
    }
}

struct TMDBTVShow: Codable, Identifiable {
    let id: Int
    let name: String
    let originalName: String?
    let overview: String?
    let posterPath: String?
    let backdropPath: String?
    let firstAirDate: String?
    let voteAverage: Double
    let popularity: Double
    let genreIds: [Int]?
    let adult: Bool?
    let originalLanguage: String?
    let originCountry: [String]?
    let voteCount: Int?

    enum CodingKeys: String, CodingKey {
        case id, name, overview, popularity, adult
        case originalName = "original_name"
        case posterPath = "poster_path"
        case backdropPath = "backdrop_path"
        case firstAirDate = "first_air_date"
        case voteAverage = "vote_average"
        case genreIds = "genre_ids"
        case originalLanguage = "original_language"
        case originCountry = "origin_country"
        case voteCount = "vote_count"
    }

    // TMDB occasionally returns null/missing numeric summary fields for an
    // otherwise valid TV result. A synthesized decoder rejects the whole row,
    // and TMDBLossyDecodableArray then silently removes the show from Search.
    // These fields are presentation/sort metadata, so use neutral zero values
    // rather than discarding a valid ID and title.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        originalName = try container.decodeIfPresent(String.self, forKey: .originalName)
        overview = try container.decodeIfPresent(String.self, forKey: .overview)
        posterPath = try container.decodeIfPresent(String.self, forKey: .posterPath)
        backdropPath = try container.decodeIfPresent(String.self, forKey: .backdropPath)
        firstAirDate = try container.decodeIfPresent(String.self, forKey: .firstAirDate)
        voteAverage = (try? container.decode(Double.self, forKey: .voteAverage))
            .flatMap { $0.isFinite && (0...10).contains($0) ? $0 : nil } ?? 0
        popularity = (try? container.decode(Double.self, forKey: .popularity))
            .flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 0
        genreIds = try container.decodeIfPresent([Int].self, forKey: .genreIds)
        adult = try container.decodeIfPresent(Bool.self, forKey: .adult)
        originalLanguage = try container.decodeIfPresent(String.self, forKey: .originalLanguage)
        originCountry = try container.decodeIfPresent([String].self, forKey: .originCountry)
        voteCount = try container.decodeIfPresent(Int.self, forKey: .voteCount)
    }

    var fullPosterURL: String? {
        guard let posterPath else { return nil }
        return TMDBImageRequestPolicy.urlString(for: posterPath, kind: .poster)
    }

    var fullBackdropURL: String? {
        guard let backdropPath else { return nil }
        return TMDBImageRequestPolicy.urlString(for: backdropPath, kind: .backdrop)
    }

    var asSearchResult: TMDBSearchResult {
        return TMDBSearchResult(
            id: id,
            mediaType: "tv",
            title: nil,
            name: name,
            originalName: originalName,
            overview: overview,
            posterPath: posterPath,
            backdropPath: backdropPath,
            releaseDate: nil,
            firstAirDate: firstAirDate,
            voteAverage: voteAverage,
            popularity: popularity,
            adult: adult,
            genreIds: genreIds,
            originalLanguage: originalLanguage,
            originCountry: originCountry,
            voteCount: voteCount
        )
    }
}

struct TMDBProductionCompany: Codable, Identifiable {
    let id: Int
    let name: String
    let originCountry: String?

    enum CodingKeys: String, CodingKey {
        case id, name
        case originCountry = "origin_country"
    }
}

struct TMDBCreator: Codable, Identifiable {
    let id: Int
    let name: String
    let creditID: String?

    enum CodingKeys: String, CodingKey {
        case id, name
        case creditID = "credit_id"
    }
}

struct TMDBProductionCountry: Codable, Sendable {
    let iso3166_1: String
    let name: String

    enum CodingKeys: String, CodingKey {
        case iso3166_1 = "iso_3166_1"
        case name
    }
}

struct TMDBSpokenLanguage: Codable, Sendable {
    let iso6391: String
    let englishName: String?
    let name: String?

    enum CodingKeys: String, CodingKey {
        case iso6391 = "iso_639_1"
        case englishName = "english_name"
        case name
    }
}

struct TMDBMovieDetail: Codable, Identifiable {
    let id: Int
    let title: String
    let overview: String?
    let posterPath: String?
    let backdropPath: String?
    let releaseDate: String?
    let voteAverage: Double
    let popularity: Double
    let runtime: Int?
    let genres: [TMDBGenre]
    let tagline: String?
    let status: String?
    let budget: Int?
    let revenue: Int?
    let imdbId: String?
    let originalLanguage: String?
    let originalTitle: String?
    let adult: Bool
    let voteCount: Int
    let releaseDates: TMDBReleaseDates?
    let productionCompanies: [TMDBProductionCompany]?
    let productionCountries: [TMDBProductionCountry]?
    let spokenLanguages: [TMDBSpokenLanguage]?

    enum CodingKeys: String, CodingKey {
        case id, title, overview, popularity, runtime, genres, tagline, status, budget, revenue, adult
        case spokenLanguages = "spoken_languages"
        case productionCountries = "production_countries"
        case posterPath = "poster_path"
        case backdropPath = "backdrop_path"
        case releaseDate = "release_date"
        case voteAverage = "vote_average"
        case imdbId = "imdb_id"
        case originalLanguage = "original_language"
        case originalTitle = "original_title"
        case voteCount = "vote_count"
        case releaseDates = "release_dates"
        case productionCompanies = "production_companies"
    }

    var fullPosterURL: String? {
        guard let posterPath else { return nil }
        return TMDBImageRequestPolicy.urlString(for: posterPath, kind: .poster)
    }

    var fullBackdropURL: String? {
        guard let backdropPath else { return nil }
        return TMDBImageRequestPolicy.urlString(for: backdropPath, kind: .backdrop)
    }

    var runtimeFormatted: String {
        guard let runtime = runtime, runtime > 0 else { return "Unknown" }
        let hours = runtime / 60
        let minutes = runtime % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else {
            return "\(minutes)m"
        }
    }

    var yearFromReleaseDate: String {
        guard let releaseDate = releaseDate, !releaseDate.isEmpty else { return "Unknown" }
        return String(releaseDate.prefix(4))
    }
}

struct TMDBExternalIds: Codable {
    let imdbId: String?
    let freebaseMid: String?
    let freebaseId: String?
    let tvdbId: Int?
    let tvrageId: Int?
    let facebookId: String?
    let instagramId: String?
    let twitterId: String?

    enum CodingKeys: String, CodingKey {
        case imdbId = "imdb_id"
        case freebaseMid = "freebase_mid"
        case freebaseId = "freebase_id"
        case tvdbId = "tvdb_id"
        case tvrageId = "tvrage_id"
        case facebookId = "facebook_id"
        case instagramId = "instagram_id"
        case twitterId = "twitter_id"
    }
}

struct TMDBTVShowDetail: Codable, Identifiable {
    let id: Int
    let name: String
    let overview: String?
    let posterPath: String?
    let backdropPath: String?
    let firstAirDate: String?
    let lastAirDate: String?
    let voteAverage: Double
    let popularity: Double
    let genres: [TMDBGenre]
    let tagline: String?
    let status: String?
    let originalLanguage: String?
    let originalName: String?
    let adult: Bool
    let voteCount: Int
    let numberOfSeasons: Int?
    let numberOfEpisodes: Int?
    let episodeRunTime: [Int]?
    let inProduction: Bool?
    let languages: [String]?
    let originCountry: [String]?
    let type: String?
    let contentRatings: TMDBContentRatings?
    let externalIds: TMDBExternalIds?
    let nextEpisodeToAir: TMDBEpisode?
    let productionCompanies: [TMDBProductionCompany]?
    let networks: [TMDBProductionCompany]?
    let createdBy: [TMDBCreator]?

    enum CodingKeys: String, CodingKey {
        case id, name, overview, popularity, genres, tagline, status, adult, languages, type
        case posterPath = "poster_path"
        case backdropPath = "backdrop_path"
        case firstAirDate = "first_air_date"
        case lastAirDate = "last_air_date"
        case voteAverage = "vote_average"
        case originalLanguage = "original_language"
        case originalName = "original_name"
        case voteCount = "vote_count"
        case numberOfSeasons = "number_of_seasons"
        case numberOfEpisodes = "number_of_episodes"
        case episodeRunTime = "episode_run_time"
        case inProduction = "in_production"
        case originCountry = "origin_country"
        case contentRatings = "content_ratings"
        case externalIds = "external_ids"
        case nextEpisodeToAir = "next_episode_to_air"
        case productionCompanies = "production_companies"
        case networks
        case createdBy = "created_by"
    }

    var fullPosterURL: String? {
        guard let posterPath else { return nil }
        return TMDBImageRequestPolicy.urlString(for: posterPath, kind: .poster)
    }

    var fullBackdropURL: String? {
        guard let backdropPath else { return nil }
        return TMDBImageRequestPolicy.urlString(for: backdropPath, kind: .backdrop)
    }

    var yearFromFirstAirDate: String {
        guard let firstAirDate = firstAirDate, !firstAirDate.isEmpty else { return "Unknown" }
        return String(firstAirDate.prefix(4))
    }

    var episodeRuntimeFormatted: String {
        guard let runtime = episodeRunTime?.first, runtime > 0 else { return "Unknown" }
        return "\(runtime)m"
    }

    var asSearchResult: TMDBSearchResult {
        TMDBSearchResult(
            id: id,
            mediaType: "tv",
            title: nil,
            name: name,
            originalName: originalName,
            overview: overview,
            posterPath: posterPath,
            backdropPath: backdropPath,
            releaseDate: nil,
            firstAirDate: firstAirDate,
            voteAverage: voteAverage,
            popularity: popularity,
            adult: adult,
            genreIds: genres.map(\.id),
            originalLanguage: originalLanguage,
            originCountry: originCountry,
            voteCount: voteCount
        )
    }
}

struct TMDBGenre: Codable, Identifiable {
    let id: Int
    let name: String
}

struct TMDBSeason: Codable, Identifiable {
    let id: Int
    let name: String
    let overview: String?
    let posterPath: String?
    var posterURL: String? = nil
    var heroURL: String? = nil
    let seasonNumber: Int
    let episodeCount: Int
    let airDate: String?

    enum CodingKeys: String, CodingKey {
        case id, name, overview
        case posterPath = "poster_path"
        case posterURL
        case heroURL
        case seasonNumber = "season_number"
        case episodeCount = "episode_count"
        case airDate = "air_date"
    }

    var fullPosterURL: String? {
        // Season artwork is authoritative from TMDB. Prefer its season poster
        // path over catalogue/AniList poster URL overrides.
        if let posterPath {
            return TMDBImageRequestPolicy.urlString(for: posterPath, kind: .poster)
        }
        if let posterURL, let url = URL(string: posterURL), url.scheme?.lowercased() == "https", url.host != nil {
            return url.absoluteString
        }
        return nil
    }
}

struct TMDBEpisode: Codable, Identifiable {
    let id: Int
    let name: String
    let overview: String?
    let stillPath: String?
    var stillURL: String? = nil
    let episodeNumber: Int
    let seasonNumber: Int
    let airDate: String?
    let runtime: Int?
    let voteAverage: Double
    let voteCount: Int

    enum CodingKeys: String, CodingKey {
        case id, name, overview, runtime
        case stillPath = "still_path"
        case stillURL
        case episodeNumber = "episode_number"
        case seasonNumber = "season_number"
        case airDate = "air_date"
        case voteAverage = "vote_average"
        case voteCount = "vote_count"
    }

    var fullStillURL: String? {
        if let stillURL, let url = URL(string: stillURL), url.scheme?.lowercased() == "https", url.host != nil { return url.absoluteString }
        if let stillPath, let url = URL(string: stillPath), url.scheme?.lowercased() == "https", url.host != nil { return url.absoluteString }
        guard let stillPath else { return nil }
        return TMDBImageRequestPolicy.urlString(for: stillPath, kind: .still)
    }

    var runtimeFormatted: String {
        guard let runtime = runtime, runtime > 0 else { return "Unknown" }
        return "\(runtime)m"
    }
}

struct TMDBSeasonDetail: Codable, Identifiable {
    let id: Int
    let name: String
    let overview: String?
    let posterPath: String?
    var posterURL: String? = nil
    var heroURL: String? = nil
    let seasonNumber: Int
    let airDate: String?
    let episodes: [TMDBEpisode]

    enum CodingKeys: String, CodingKey {
        case id, name, overview, episodes
        case posterPath = "poster_path"
        case posterURL
        case heroURL
        case seasonNumber = "season_number"
        case airDate = "air_date"
    }

    var fullPosterURL: String? {
        // Season artwork is authoritative from TMDB. Prefer its season poster
        // path over catalogue/AniList poster URL overrides.
        if let posterPath {
            return TMDBImageRequestPolicy.urlString(for: posterPath, kind: .poster)
        }
        if let posterURL, let url = URL(string: posterURL), url.scheme?.lowercased() == "https", url.host != nil {
            return url.absoluteString
        }
        return nil
    }
}

struct TMDBTVShowWithSeasons: Codable, Identifiable {
    let id: Int
    let name: String
    let overview: String?
    let posterPath: String?
    var posterURL: String? = nil
    let backdropPath: String?
    let firstAirDate: String?
    let lastAirDate: String?
    let voteAverage: Double
    let popularity: Double
    let genres: [TMDBGenre]
    let tagline: String?
    let status: String?
    let originalLanguage: String?
    let originalName: String?
    let adult: Bool
    let voteCount: Int
    let numberOfSeasons: Int?
    let numberOfEpisodes: Int?
    let episodeRunTime: [Int]?
    let inProduction: Bool?
    let languages: [String]?
    let originCountry: [String]?
    let type: String?
    let seasons: [TMDBSeason]
    let contentRatings: TMDBContentRatings?
    let externalIds: TMDBExternalIds?

    enum CodingKeys: String, CodingKey {
        case id, name, overview, popularity, genres, tagline, status, adult, languages, type, seasons
        case posterPath = "poster_path"
        case posterURL
        case backdropPath = "backdrop_path"
        case firstAirDate = "first_air_date"
        case lastAirDate = "last_air_date"
        case voteAverage = "vote_average"
        case originalLanguage = "original_language"
        case originalName = "original_name"
        case voteCount = "vote_count"
        case numberOfSeasons = "number_of_seasons"
        case numberOfEpisodes = "number_of_episodes"
        case episodeRunTime = "episode_run_time"
        case inProduction = "in_production"
        case originCountry = "origin_country"
        case contentRatings = "content_ratings"
        case externalIds = "external_ids"
    }

    var fullPosterURL: String? {
        if let posterURL, let url = URL(string: posterURL), url.scheme?.lowercased() == "https", url.host != nil {
            return url.absoluteString
        }
        guard let posterPath else { return nil }
        return TMDBImageRequestPolicy.urlString(for: posterPath, kind: .poster)
    }

    var fullBackdropURL: String? {
        guard let backdropPath else { return nil }
        return TMDBImageRequestPolicy.urlString(for: backdropPath, kind: .backdrop)
    }

    var yearFromFirstAirDate: String {
        guard let firstAirDate = firstAirDate, !firstAirDate.isEmpty else { return "Unknown" }
        return String(firstAirDate.prefix(4))
    }

    var episodeRuntimeFormatted: String {
        guard let runtime = episodeRunTime?.first, runtime > 0 else { return "Unknown" }
        return "\(runtime)m"
    }

    /// Replaces TMDB's partial season index with the season metadata stored in
    /// the shared catalogue database when that richer index is available.
    func replacingCatalogueSeasons(
        _ catalogueSeasons: [TMDBCatalogueSeason],
        catalogueEpisodes: [TMDBCatalogueEpisode]? = nil
    ) -> TMDBTVShowWithSeasons {
        guard !catalogueSeasons.isEmpty else { return self }
        let mapped = catalogueSeasons.compactMap { row -> TMDBSeason? in
            guard let number = row.seasonNumber, number > 0 else { return nil }
            let savedSeasonEpisodes = (catalogueEpisodes ?? []).filter {
                $0.seasonNumber == number && ($0.episodeNumber ?? 0) > 0
            }
            let savedEpisodeCount = savedSeasonEpisodes.count
            let episodeSeasonPoster = savedSeasonEpisodes.compactMap(\.seasonPosterURL).first
            let episodeSeasonHero = savedSeasonEpisodes.compactMap(\.seasonHeroURL).first
            return TMDBSeason(
                id: row.id ?? number,
                name: row.name?.isEmpty == false ? row.name! : "Season \(number)",
                overview: nil,
                posterPath: nil,
                posterURL: row.posterURL ?? episodeSeasonPoster ?? posterURL,
                heroURL: row.heroURL ?? episodeSeasonHero,
                seasonNumber: number,
                episodeCount: max(max(0, row.episodeCount ?? 0), savedEpisodeCount),
                airDate: row.airDate
            )
        }.sorted { $0.seasonNumber < $1.seasonNumber }
        guard !mapped.isEmpty else { return self }
        let catalogueEpisodeCount = mapped.reduce(0) { $0 + $1.episodeCount }
        return TMDBTVShowWithSeasons(
            id: id,
            name: name,
            overview: overview,
            posterPath: posterPath,
            posterURL: posterURL,
            backdropPath: backdropPath,
            firstAirDate: firstAirDate,
            lastAirDate: lastAirDate,
            voteAverage: voteAverage,
            popularity: popularity,
            genres: genres,
            tagline: tagline,
            status: status,
            originalLanguage: originalLanguage,
            originalName: originalName,
            adult: adult,
            voteCount: voteCount,
            numberOfSeasons: mapped.count,
            numberOfEpisodes: catalogueEpisodeCount > 0 ? catalogueEpisodeCount : numberOfEpisodes,
            episodeRunTime: episodeRunTime,
            inProduction: inProduction,
            languages: languages,
            originCountry: originCountry,
            type: type,
            seasons: mapped,
            contentRatings: contentRatings,
            externalIds: externalIds
        )
    }
}

extension TMDBEpisode {
    var isValidRemotePayload: Bool {
        RemoteMediaNumericBoundary.positiveIdentifier(id) != nil
            && RemoteMediaNumericBoundary.seasonNumber(seasonNumber, allowsZero: true) != nil
            && RemoteMediaNumericBoundary.episodeNumber(episodeNumber) != nil
            && (runtime.map({ (0...24 * 60).contains($0) }) ?? true)
            && voteAverage.isFinite
            && (0...10).contains(voteAverage)
            && (0...RemoteMediaNumericBoundary.maximumIdentifier).contains(voteCount)
    }
}

extension TMDBSeasonDetail {
    var isValidRemotePayload: Bool {
        guard RemoteMediaNumericBoundary.positiveIdentifier(id) != nil,
              RemoteMediaNumericBoundary.seasonNumber(seasonNumber, allowsZero: true) != nil,
              episodes.count <= RemoteMediaNumericBoundary.maximumEpisodeCount else {
            return false
        }
        var seenEpisodeNumbers = Set<Int>()
        var seenEpisodeIDs = Set<Int>()
        for episode in episodes {
            guard episode.isValidRemotePayload,
                  episode.seasonNumber == seasonNumber,
                  seenEpisodeNumbers.insert(episode.episodeNumber).inserted,
                  seenEpisodeIDs.insert(episode.id).inserted else {
                return false
            }
        }
        return true
    }
}

extension TMDBSeason {
    var isValidRemotePayload: Bool {
        RemoteMediaNumericBoundary.positiveIdentifier(id) != nil
            && RemoteMediaNumericBoundary.seasonNumber(seasonNumber, allowsZero: true) != nil
            && (0...RemoteMediaNumericBoundary.maximumEpisodeCount).contains(episodeCount)
    }
}

extension TMDBTVShowDetail {
    var isValidRemotePayload: Bool {
        guard RemoteMediaNumericBoundary.positiveIdentifier(id) != nil,
              voteAverage.isFinite,
              (0...10).contains(voteAverage),
              popularity.isFinite,
              popularity >= 0,
              (0...RemoteMediaNumericBoundary.maximumIdentifier).contains(voteCount),
              genres.count <= 128,
              genres.allSatisfy({ RemoteMediaNumericBoundary.positiveIdentifier($0.id) != nil }),
              numberOfSeasons.map({
                  (0...RemoteMediaNumericBoundary.maximumSeasonNumber).contains($0)
              }) ?? true,
              numberOfEpisodes.map({
                  (0...RemoteMediaNumericBoundary.maximumTotalEpisodeCount).contains($0)
              }) ?? true,
              validRemoteEpisodeRuntimes(episodeRunTime),
              languages.map({ $0.count <= 128 }) ?? true,
              originCountry.map({ $0.count <= 128 }) ?? true,
              nextEpisodeToAir.map(\.isValidRemotePayload) ?? true else {
            return false
        }
        return true
    }
}

extension TMDBTVShowWithSeasons {
    var isValidRemotePayload: Bool {
        guard RemoteMediaNumericBoundary.positiveIdentifier(id) != nil,
              voteAverage.isFinite,
              (0...10).contains(voteAverage),
              popularity.isFinite,
              popularity >= 0,
              (0...RemoteMediaNumericBoundary.maximumIdentifier).contains(voteCount),
              genres.count <= 128,
              genres.allSatisfy({ RemoteMediaNumericBoundary.positiveIdentifier($0.id) != nil }),
              seasons.count <= RemoteMediaNumericBoundary.maximumSeasonNumber,
              numberOfSeasons.map({
                  (0...RemoteMediaNumericBoundary.maximumSeasonNumber).contains($0)
              }) ?? true,
              numberOfEpisodes.map({
                  (0...RemoteMediaNumericBoundary.maximumTotalEpisodeCount).contains($0)
              }) ?? true,
              validRemoteEpisodeRuntimes(episodeRunTime),
              languages.map({ $0.count <= 128 }) ?? true,
              originCountry.map({ $0.count <= 128 }) ?? true else {
            return false
        }

        var seenSeasonNumbers = Set<Int>()
        var seenSeasonIDs = Set<Int>()
        var representedEpisodes = 0
        for season in seasons {
            guard season.isValidRemotePayload,
                  seenSeasonNumbers.insert(season.seasonNumber).inserted,
                  seenSeasonIDs.insert(season.id).inserted,
                  season.episodeCount <= RemoteMediaNumericBoundary.maximumTotalEpisodeCount - representedEpisodes else {
                return false
            }
            representedEpisodes += season.episodeCount
        }
        return true
    }
}

private func validRemoteEpisodeRuntimes(_ values: [Int]?) -> Bool {
    guard let values else { return true }
    return values.count <= 64 && values.allSatisfy { (0...24 * 60).contains($0) }
}

struct TMDBAlternativeTitles: Codable {
    let id: Int
    let titles: [TMDBAlternativeTitle]
}

struct TMDBAlternativeTitle: Codable {
    let iso31661: String
    let title: String
    let type: String?

    enum CodingKeys: String, CodingKey {
        case title, type
        case iso31661 = "iso_3166_1"
    }
}

struct TMDBTVAlternativeTitles: Codable {
    let id: Int
    let results: [TMDBTVAlternativeTitle]
}

struct TMDBTVAlternativeTitle: Codable {
    let iso31661: String
    let title: String
    let type: String?

    enum CodingKeys: String, CodingKey {
        case title, type
        case iso31661 = "iso_3166_1"
    }
}

struct TMDBReleaseDates: Codable {
    let results: [TMDBReleaseDateResult]

    var certificationsByRegion: [String: [String]] {
        results.reduce(into: [:]) { grouped, result in
            grouped[result.iso31661, default: []].append(contentsOf: result.releaseDates.map(\.certification))
        }
    }

    var preferredCertification: MaturityRating.Certification? {
        MaturityRating.preferredCertification(certificationsByRegion: certificationsByRegion)
    }

    var filterRating: MaturityRating {
        if let preferredCertification {
            return MaturityRating.ratingForFiltering(
                certification: preferredCertification.value,
                region: preferredCertification.region
            )
        }
        let hasExplicitAllAgesRating = certificationsByRegion.contains { region, values in
            values.contains {
                MaturityRating.isExplicitAllAgesCertification(certification: $0, region: region)
            }
        }
        return hasExplicitAllAgesRating ? .general : .unknown
    }
}

struct TMDBReleaseDateResult: Codable {
    let iso31661: String
    let releaseDates: [TMDBReleaseDate]

    enum CodingKeys: String, CodingKey {
        case iso31661 = "iso_3166_1"
        case releaseDates = "release_dates"
    }
}

struct TMDBReleaseDate: Codable {
    let certification: String
    let iso6391: String?
    let note: String?
    let releaseDate: String
    let type: Int

    enum CodingKeys: String, CodingKey {
        case certification, note, type
        case iso6391 = "iso_639_1"
        case releaseDate = "release_date"
    }
}

struct TMDBContentRatings: Codable {
    let results: [TMDBContentRating]

    var certificationsByRegion: [String: [String]] {
        results.reduce(into: [:]) { grouped, result in
            grouped[result.iso31661, default: []].append(result.rating)
        }
    }

    var preferredCertification: MaturityRating.Certification? {
        MaturityRating.preferredEuropeanCertification(certificationsByRegion: certificationsByRegion)
    }

    /// TV-MA / TV-G from a non-preferred board must not replace a regional
    /// rating. However, when no preferred European board has rated a title,
    /// an explicit G / TV-G / All Ages result from another board is still
    /// sufficient for the dedicated All Ages filter.
    var filterRating: MaturityRating {
        if let preferredCertification {
            return MaturityRating.ratingForFiltering(
                certification: preferredCertification.value,
                region: preferredCertification.region
            )
        }
        let hasExplicitAllAgesRating = certificationsByRegion.contains { region, values in
            values.contains {
                MaturityRating.isExplicitAllAgesCertification(certification: $0, region: region)
            }
        }
        return hasExplicitAllAgesRating ? .general : .unknown
    }
}

struct TMDBContentRating: Codable {
    let descriptors: [String]?
    let iso31661: String
    let rating: String

    enum CodingKeys: String, CodingKey {
        case descriptors, rating
        case iso31661 = "iso_3166_1"
    }
}

struct TMDBImagesResponse: Codable {
    let id: Int
    let backdrops: [TMDBImage]?
    let logos: [TMDBImage]?
    let posters: [TMDBImage]?
}

struct TMDBImage: Codable {
    let aspectRatio: Double
    let height: Int
    let width: Int
    let filePath: String
    let iso6391: String?
    let voteAverage: Double?
    let voteCount: Int?

    enum CodingKeys: String, CodingKey {
        case height, width
        case aspectRatio = "aspect_ratio"
        case filePath = "file_path"
        case iso6391 = "iso_639_1"
        case voteAverage = "vote_average"
        case voteCount = "vote_count"
    }

    /// Original provider resolution; callers downsample at display size to
    /// retain sharp stills without decoding multi-megapixel images at full size.
    var fullURL: String {
        return TMDBImageRequestPolicy.originalURLString(for: filePath)
    }
}

struct TMDBVideosResponse: Codable {
    let id: Int
    let results: [TMDBVideo]
}

struct TMDBVideo: Codable, Identifiable {
    let id: String
    let iso6391: String?
    let iso31661: String?
    let name: String
    let key: String
    let site: String
    let size: Int?
    let type: String
    let official: Bool?
    let publishedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, name, key, site, size, type, official
        case iso6391 = "iso_639_1"
        case iso31661 = "iso_3166_1"
        case publishedAt = "published_at"
    }

    var isTrailerLike: Bool {
        let normalizedType = type.lowercased()
        return normalizedType == "trailer" || normalizedType == "teaser" || normalizedType.contains("clip")
    }

    var playbackURL: URL? {
        switch site.lowercased() {
        case "youtube":
            return URL(string: "https://www.youtube.com/watch?v=\(key)")
        case "vimeo":
            return URL(string: "https://vimeo.com/\(key)")
        default:
            return nil
        }
    }

    var thumbnailURL: URL? {
        guard site.lowercased() == "youtube" else { return nil }
        return URL(string: "https://img.youtube.com/vi/\(key)/hqdefault.jpg")
    }

    var thumbnailURLs: [String] {
        guard site.lowercased() == "youtube" else { return [] }
        return [
            "https://img.youtube.com/vi/\(key)/maxresdefault.jpg",
            "https://img.youtube.com/vi/\(key)/sddefault.jpg",
            "https://img.youtube.com/vi/\(key)/hqdefault.jpg"
        ]
    }
}

struct TMDBCreditsResponse: Codable {
    let id: Int
    let cast: [TMDBCastMember]
}

struct TMDBCastMember: Codable, Identifiable {
    let id: Int
    let name: String
    let character: String?
    let profilePath: String?
    let order: Int?
    let knownForDepartment: String?
    let popularity: Double?

    enum CodingKeys: String, CodingKey {
        case id, name, character, order, popularity
        case profilePath = "profile_path"
        case knownForDepartment = "known_for_department"
    }

    var fullProfileURL: String? {
        guard let profilePath else { return nil }
        return TMDBImageRequestPolicy.urlString(for: profilePath, kind: .profile)
    }
}
