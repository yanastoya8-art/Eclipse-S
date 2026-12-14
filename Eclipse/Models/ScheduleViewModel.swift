//
//  ScheduleViewModel.swift
//  Eclipse
//
//  Created by Soupy-dev
//

import Foundation

enum AnimeOriginalLanguagePolicy {
    // AniList exposes countryOfOrigin rather than an audio-language field.
    // Only map countries with a strong English/Spanish production-language signal.
    static func languageCode(forCountry country: String?) -> String? {
        switch country?.uppercased() {
        case "US", "GB", "AU", "NZ", "IE":
            return "en"
        case "ES", "MX", "AR", "CL", "CO", "PE", "VE", "UY", "BO", "PY",
             "CR", "PA", "GT", "HN", "SV", "NI", "DO", "CU", "EC", "PR":
            return "es"
        default:
            return nil
        }
    }
}

enum AnimeScheduleLanguageLookupPolicy {
    static func shouldFetchNativeLanguageSchedule(selectedLanguages: Set<String>) -> Bool {
        !selectedLanguages.isEmpty
    }

    static func nativeLanguageEntries(
        _ entries: [ScheduleEntry],
        selectedLanguages: Set<String>
    ) -> [ScheduleEntry] {
        guard !selectedLanguages.isEmpty else { return entries }
        return entries.filter { entry in
            let languages = entry.airingLanguages.union(Set([entry.dubLanguage].compactMap { $0?.lowercased() }))
            if languages.contains(where: { $0 == "en" || $0.hasPrefix("en-") || $0 == "es" || $0.hasPrefix("es-") }) {
                return true
            }
            return ScheduleAudioLanguagePolicy.matches(
                originalLanguage: entry.originalLanguage,
                selectedLanguages: selectedLanguages
            )
        }
    }
}

/// Schedule runtime eligibility is evaluated on-device from each schedule row.
/// Unknown runtime is not evidence that an episode satisfies the minimum.
enum AnimeScheduleRuntimeFilterPolicy {
    static func resolvedRuntime(providerRuntimeMinutes: Int?, nativeRuntimeMinutes: Int?) -> Int? {
        providerRuntimeMinutes ?? nativeRuntimeMinutes
    }

    static func shouldInclude(runtimeMinutes: Int?, enabled: Bool) -> Bool {
        guard enabled else { return true }
        guard let runtimeMinutes, runtimeMinutes > 0 else { return false }
        return runtimeMinutes >= 20
    }
}

enum AnimeScheduleProviderLanguagePolicy {
    /// Returns nil for providers whose eligibility is decided by the verified
    /// title-level dub index instead of a provider-specific language timetable.
    static func includes(
        provider: ScheduleProvider,
        originalLanguage: String?,
        selectedLanguages: Set<String>
    ) -> Bool? {
        switch provider {
        case .nativeLanguage:
            return ScheduleAudioLanguagePolicy.matches(
                originalLanguage: originalLanguage,
                selectedLanguages: selectedLanguages
            )
        case .aiSpanishDub:
            return selectedLanguages.contains(MyDubListLanguage.spanish.rawValue)
        case .dubOnly, .tsuzuki, .seaDub:
            return selectedLanguages.contains(MyDubListLanguage.english.rawValue)
        default:
            return nil
        }
    }
}

enum ScheduleAiringTimePresentation {
    static func fallback(isMovie: Bool, hasKnownTime: Bool = false) -> String? {
        guard !hasKnownTime else { return nil }
        return isMovie ? "All day" : "Time TBA"
    }
}

enum ScheduleMode: String, CaseIterable, Identifiable, Sendable {
    case anime
    case western
    case movies
    case combined

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .anime:
            return "Anime"
        case .western:
            return "Series"
        case .movies:
            return "Movies"
        case .combined:
            return "Combined"
        }
    }

    var description: String? {
        switch self {
        case .anime:
            return nil
        case .western:
            return "Upcoming TV and streaming series episodes."
        case .movies:
            return "Upcoming non-anime movie releases, including selected dubbed-language dates."
        case .combined:
            return "Anime, TV series and movie releases together."
        }
    }

    static func sanitized(_ rawValue: String?) -> ScheduleMode {
        ScheduleMode(rawValue: rawValue ?? "") ?? .combined
    }

    static func sanitizedRawValue(_ rawValue: String?) -> String {
        sanitized(rawValue).rawValue
    }
}

enum ScheduleWindow: Int, CaseIterable, Identifiable, Sendable {
    case sevenDays = 7
    case fourteenDays = 14
    case twentyOneDays = 21
    case thirtyDays = 30

    static let storageKey = "scheduleWindowDays"
    static let defaultValue = ScheduleWindow.sevenDays

    var id: Int { rawValue }

    var displayName: String { "\(rawValue) Days" }

    var description: String {
        switch self {
        case .sevenDays:
            return "Default · Fastest loading"
        case .fourteenDays:
            return "Two weeks of upcoming episodes"
        case .twentyOneDays:
            return "Three weeks · More schedule data"
        case .thirtyDays:
            return "Longest range · Heaviest loading"
        }
    }

    static func sanitized(_ rawValue: Int?) -> ScheduleWindow {
        ScheduleWindow(rawValue: rawValue ?? 0) ?? defaultValue
    }

    static func sanitizedDays(_ rawValue: Int?) -> Int {
        sanitized(rawValue).rawValue
    }

    static var current: ScheduleWindow {
        sanitized(ProfileSettingsStore.active.object(forKey: storageKey) as? Int)
    }
}

enum ScheduleDateWindow {
    static func envelope(dayCount: Int, now: Date = Date(), localCalendar: Calendar = AppCalendar.current) -> DateInterval {
        let localCalendar = AppCalendar.gregorian(matching: localCalendar)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0) ?? localCalendar.timeZone
        let days = min(max(dayCount, 1), 366)
        let localStart = localCalendar.startOfDay(for: now)
        let utcStart = utc.startOfDay(for: now)
        let localEnd = localCalendar.date(byAdding: .day, value: days, to: localStart) ?? localStart
        let utcEnd = utc.date(byAdding: .day, value: days, to: utcStart) ?? utcStart
        return DateInterval(start: min(localStart, utcStart), end: max(localEnd, utcEnd))
    }
}

enum ScheduleProvider: String, Codable, Sendable {
    case aniList
    case animeSchedule
    case dubOnly
    case tsuzuki
    case seaDub
    case nativeLanguage
    case trakt
    case traktMovie
    case tvMaze
    case aiSpanishDub
    case tmdb

    func metadataCacheKey(mediaID: Int, tmdbID: Int?, entryID: String) -> String {
        if let tmdbID, tmdbID > 0 {
            return rawValue == "traktMovie" ? "tmdb-movie-\(tmdbID)" : "tmdb-tv-\(tmdbID)"
        }
        return mediaID > 0 ? "\(rawValue)-\(mediaID)" : "\(rawValue)-entry-\(entryID)"
    }
}

/// Exact per-episode dub visibility policy reserved for the detail page.
/// Schedule lists themselves are filtered by the server before pagination.
enum ScheduleEpisodeDubVerificationPolicy {
    static func shouldInclude(episode: Int, verifiedEpisodes: Set<Int>?) -> Bool {
        guard episode > 0 else { return false }
        guard let verifiedEpisodes else { return true }
        return verifiedEpisodes.contains(episode)
    }
}

enum ScheduleSource: Hashable, Sendable {
    case anime
    case western
    case movies

    var displayName: String {
        switch self {
        case .anime:
            return "Anime"
        case .western:
            return "Series"
        case .movies:
            return "Movies"
        }
    }
}

struct NotificationScheduleSnapshot {
    let entries: [ScheduleEntry]
    let dayCount: Int
    let successfulSources: Set<ScheduleSource>
    let authoritativeSources: Set<ScheduleSource>
}

private struct ScheduleLoadResult {
    let entries: [ScheduleEntry]
    let successfulSources: Set<ScheduleSource>
    let authoritativeSources: Set<ScheduleSource>
    var notice: String? = nil
}

private struct AnimeScheduleLoadResult {
    let entries: [ScheduleEntry]
    let isAuthoritativeForNotifications: Bool
    var notice: String? = nil
}

private enum ScheduleSourceLoadError: LocalizedError {
    case retryDeferred(String)
    case languageMetadataUnavailable

    var errorDescription: String? {
        switch self {
        case .retryDeferred(let sourceName):
            return "\(sourceName) schedule refresh is waiting briefly after a provider failure."
        case .languageMetadataUnavailable:
            return "The selected dub-language data could not be verified. Check your connection and try again."
        }
    }
}

struct ScheduleEntry: Identifiable, Sendable {
    var id: String
    let source: ScheduleSource
    var provider: ScheduleProvider
    let sourceMediaId: Int
    let title: String
    var airingAt: Date
    let episode: Int
    let season: Int?
    var coverImage: String?
    let englishTitle: String?
    let romajiTitle: String?
    let nativeTitle: String?
    let format: String?
    var isDubbedRelease = false
    var dubLanguage: String? = nil
    var dubReleaseStatus: String? = nil
    /// Requested audio languages confirmed to air at this exact schedule date/time.
    var airingLanguages: Set<String> = []
    /// Provider-confirmed number of dubbed episodes, when the schedule source reports it.
    var dubbedEpisodes: Int? = nil
    /// Exact episode numbers verified for the selected schedule audio option.
    var verifiedDubbedEpisodes: Set<Int>? = nil
    /// Exact episode-level evidence for every dubbed language included in a server row.
    /// Dictionary presence distinguishes an explicit empty list from missing evidence.
    var verifiedDubbedEpisodesByLanguage: [String: Set<Int>] = [:]
    let overview: String?
    var metadataTags: [String]
    var hasKnownAiringTime: Bool
    var isStreamingRelease: Bool
    var tmdbId: Int?
    var originalLanguage: String?
    var originCountryCodes: [String] = []
    var scheduleSourceURL: String? = nil
    let releaseYear: Int?
    var runtimeMinutes: Int?
    var productionCompanyNames: [String] = []
    var productionMetadataChecked = false
    var rating: Double? = nil
    var isAdultContent: Bool? = nil
    // Raw MaturityRating value resolved from MAL or the database for anime
    // schedule eligibility; nil means the rating is still unknown.
    var verifiedMaturityRatingValue: Int? = nil
    let animeMALID: Int?
    let airingTimeWithdrawn: Bool
    let isMovie: Bool

    var animeMediaIDs: Set<Int> {
        guard source == .anime else { return [] }
        var ids: Set<Int> = sourceMediaId == 0 ? [] : [sourceMediaId]
        if let animeMALID, animeMALID > 0 { ids.insert(-animeMALID) }
        return ids
    }

    func isSameEpisode(as other: ScheduleEntry) -> Bool {
        guard source == other.source, episode == other.episode else { return false }
        if source == .anime {
            guard season == nil || other.season == nil || season == other.season else { return false }
            return !animeMediaIDs.isDisjoint(with: other.animeMediaIDs)
        }
        return id == other.id
    }

    init(animeEntry: AniListAiringScheduleEntry) {
        id = "anime-media-\(animeEntry.mediaId)-episode-\(animeEntry.episode)"
        source = .anime
        provider = animeEntry.scheduleProvider ?? .aniList
        if [.dubOnly, .tsuzuki, .seaDub, .aiSpanishDub].contains(provider) {
            isDubbedRelease = true
            let language = provider == .aiSpanishDub ? "es" : "en"
            dubLanguage = language
            dubReleaseStatus = "confirmed"
            airingLanguages = [language]
        }
        sourceMediaId = animeEntry.mediaId
        title = animeEntry.title
        airingAt = animeEntry.airingAt
        episode = animeEntry.episode
        season = nil
        coverImage = animeEntry.coverImage
        englishTitle = animeEntry.englishTitle
        romajiTitle = animeEntry.romajiTitle
        nativeTitle = animeEntry.nativeTitle
        format = animeEntry.format
        overview = nil
        metadataTags = animeEntry.tags ?? []
        hasKnownAiringTime = animeEntry.hasKnownAiringTime
        isStreamingRelease = false
        tmdbId = nil
        animeMALID = animeEntry.malID
        airingTimeWithdrawn = animeEntry.airingTimeWithdrawn == true
        originalLanguage = animeEntry.originalLanguage
        releaseYear = animeEntry.releaseYear
        runtimeMinutes = animeEntry.runtimeMinutes
        scheduleSourceURL = animeEntry.sourceURL
        isMovie = false
    }

    init(serverRow row: [String: Any], dateKind: String) {
        let ids = row["ids"] as? [String: Any] ?? [:]
        let release = row["originalRelease"] as? [String: Any] ?? [:]
        let display = row["displayDate"] as? [String: Any] ?? [:]
        let audio = row["audio"] as? [[String: Any]] ?? []
        let airingLanguages = Set((row["airingLanguages"] as? [String] ?? []).map { $0.lowercased() })
        let sourceRows = row["sources"] as? [[String: Any]] ?? []
        let source = sourceRows.first ?? [:]
        let mediaType = (row["mediaType"] as? String ?? "series").lowercased()
        let dateText = display["date"] as? String ?? release["date"] as? String ?? ""
        let iso = ISO8601DateFormatter()
        let dayFormatter = DateFormatter()
        dayFormatter.calendar = Calendar(identifier: .gregorian)
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.timeZone = display["localDateOnly"] as? Bool == true ? .current : TimeZone(secondsFromGMT: 0)
        dayFormatter.dateFormat = "yyyy-MM-dd"
        let originalInstant = release["instant"] as? String
        let displayInstant = display["instant"] as? String
        let selectedInstant = dateKind == "original" ? (displayInstant ?? originalInstant) : displayInstant
        let preciseISO = ISO8601DateFormatter()
        preciseISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let parsedInstant = selectedInstant.flatMap {
            preciseISO.date(from: $0) ?? iso.date(from: $0)
        }
        if let parsedInstant {
            airingAt = parsedInstant
        } else {
            airingAt = dayFormatter.date(from: dateText) ?? Date()
        }
        // The server may place a non-English/Spanish original-language title
        // on its confirmed dub date even in the original-date query. Trust the
        // actual displayDate basis, not the request name, when selecting audio.
        let displayBasis = display["basis"] as? String ?? dateKind
        let selectedKind = displayBasis == "dub" ? "dub" : "native"
        let selectedAudio = audio.first { option in
            (option["kind"] as? String) == selectedKind
                && (option["releaseDate"] as? String) == (display["date"] as? String)
        } ?? audio.first { option in
            (option["kind"] as? String) == selectedKind
        }
        let sourceID = (selectedAudio?["source"] as? String ?? source["id"] as? String ?? "").lowercased()
        let audioLanguage = selectedAudio?["language"] as? String
        let anilist = ids["anilist"] as? Int
        let mal = ids["mal"] as? Int
        id = "server-\(row["key"] as? String ?? UUID().uuidString)-\(dateKind)"
        switch mediaType {
        case "anime": self.source = .anime
        case "movie": self.source = .movies
        default: self.source = .western
        }
        switch sourceID {
        case "anikoto", "anidub", "mydublist": provider = .dubOnly
        case "tsuzuki": provider = .tsuzuki
        case "seadub", "sea-dub": provider = .seaDub
        case "tvmaze": provider = .tvMaze
        case "trakt": provider = .trakt
        case "netflix-kdrama-spanish", "mydublist-spanish", "spanish-ai-schedule": provider = .aiSpanishDub
        default: provider = (selectedAudio?["kind"] as? String) == "dub" ? .dubOnly : .aniList
        }
        sourceMediaId = mediaType == "anime" ? (anilist ?? (mal.map { -$0 } ?? 0)) : (ids["tmdb"] as? Int ?? 0)
        title = row["title"] as? String ?? "Unknown"
        episode = row["episode"] as? Int ?? 0
        season = row["season"] as? Int
        coverImage = (row["artwork"] as? [String: Any])?["url"] as? String
        englishTitle = row["originalTitle"] as? String
        romajiTitle = nil
        nativeTitle = nil
        format = mediaType == "movie" ? "MOVIE" : nil
        // A dub badge is valid only when the server row contains a selected
        // dub audio option. The dateKind query alone is not audio evidence.
        isDubbedRelease = selectedKind == "dub" && (selectedAudio?["kind"] as? String == "dub")
        dubLanguage = audioLanguage ?? airingLanguages.sorted().first
        self.airingLanguages = airingLanguages
        dubReleaseStatus = selectedAudio?["releaseDateKnown"] as? Bool == true ? "confirmed" : nil
        dubbedEpisodes = selectedAudio?["dubbedEpisodes"] as? Int
        let verifiedEpisodeRows = audio.filter {
            ($0["kind"] as? String) == "dub"
                && (audioLanguage == nil || ($0["language"] as? String) == audioLanguage)
                && $0["verifiedEpisodes"] is [Int]
        }
        let verifiedEpisodeNumbers = verifiedEpisodeRows
            .flatMap { $0["verifiedEpisodes"] as? [Int] ?? [] }
            .filter { $0 > 0 }
        // An explicit empty list means no episode is verified; nil means the
        // selected schedule audio option did not supply episode-level evidence.
        verifiedDubbedEpisodes = verifiedEpisodeRows.isEmpty ? nil : Set(verifiedEpisodeNumbers)

        var verifiedByLanguage: [String: Set<Int>] = [:]
        for option in audio where (option["kind"] as? String) == "dub" {
            guard let language = (option["language"] as? String)?.lowercased(),
                  let episodeNumbers = option["verifiedEpisodes"] as? [Int] else { continue }
            verifiedByLanguage[language, default: []].formUnion(episodeNumbers.filter { $0 > 0 })
        }
        verifiedDubbedEpisodesByLanguage = verifiedByLanguage
        overview = row["overview"] as? String
        metadataTags = (row["genres"] as? [String] ?? []) + (row["tvMazeGenres"] as? [String] ?? [])
        hasKnownAiringTime = parsedInstant != nil
        isStreamingRelease = false
        tmdbId = ids["tmdb"] as? Int
        originalLanguage = row["originalLanguage"] as? String
        originCountryCodes = row["originCountries"] as? [String] ?? []
        let evidenceURLs = selectedAudio?["evidenceUrls"] as? [String] ?? []
        scheduleSourceURL = evidenceURLs.first ?? (source["url"] as? String)
        releaseYear = row["releaseYear"] as? Int
        runtimeMinutes = row["runtimeMinutes"] as? Int
        productionCompanyNames = row["productionCompanyNames"] as? [String] ?? []
        productionMetadataChecked = !productionCompanyNames.isEmpty
        rating = (row["rating"] as? NSNumber)?.doubleValue ?? (row["voteAverage"] as? NSNumber)?.doubleValue
        isAdultContent = row["adult"] as? Bool ?? row["isAdult"] as? Bool
        animeMALID = mal
        airingTimeWithdrawn = false
        isMovie = mediaType == "movie"
    }
}


enum ScheduleEntryMergePolicy {
    static func earliestByEpisode(_ entries: [ScheduleEntry]) -> [ScheduleEntry] {
        var merged: [ScheduleEntry] = []
        var animeAliasIndices: [String: Int] = [:]
        var nonAnimeIndices: [String: Int] = [:]

        for entry in entries {
            if entry.source == .anime {
                let aliases = entry.animeMediaIDs.map { "anime|\($0)|\(entry.episode)" }
                let matchingIndices = Set(aliases.compactMap { animeAliasIndices[$0] })
                guard let targetIndex = matchingIndices.min() else {
                    let index = merged.count
                    merged.append(entry)
                    for alias in aliases { animeAliasIndices[alias] = index }
                    continue
                }

                var preferred = merged[targetIndex]
                if shouldPrefer(entry, over: preferred) { preferred = entry }

                // An entry carrying both AniList and MAL IDs can bridge two
                // earlier rows that were initially known under only one ID.
                // Collapse those rows too, preserving the best confirmed date.
                for removedIndex in matchingIndices.sorted(by: >) where removedIndex != targetIndex {
                    let existing = merged[removedIndex]
                    if shouldPrefer(existing, over: preferred) { preferred = existing }
                    merged.remove(at: removedIndex)

                    for key in Array(animeAliasIndices.keys) {
                        guard let index = animeAliasIndices[key] else { continue }
                        if index == removedIndex {
                            animeAliasIndices[key] = targetIndex
                        } else if index > removedIndex {
                            animeAliasIndices[key] = index - 1
                        }
                    }
                    for key in Array(nonAnimeIndices.keys) {
                        guard let index = nonAnimeIndices[key], index > removedIndex else { continue }
                        nonAnimeIndices[key] = index - 1
                    }
                }

                merged[targetIndex] = preferred
                for alias in aliases { animeAliasIndices[alias] = targetIndex }
            } else {
                let key = [
                    entry.isMovie ? "movie" : "series",
                    entry.title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current),
                    String(entry.season ?? 0),
                    String(entry.episode)
                ].joined(separator: "|")
                if let index = nonAnimeIndices[key] {
                    if shouldPrefer(entry, over: merged[index]) { merged[index] = entry }
                } else {
                    let index = merged.count
                    merged.append(entry)
                    nonAnimeIndices[key] = index
                }
            }
        }

        return merged.sorted { $0.airingAt < $1.airingAt }
    }

    private static func shouldPrefer(_ candidate: ScheduleEntry, over existing: ScheduleEntry) -> Bool {
        ScheduleReleaseDatePolicy.shouldPrefer(
            candidateDate: candidate.airingAt,
            candidateIsConfirmed: ScheduleReleaseDatePolicy.isConfirmedReleaseDate(
                provider: candidate.provider,
                hasKnownAiringTime: candidate.hasKnownAiringTime,
                airingTimeWithdrawn: candidate.airingTimeWithdrawn
            ),
            over: existing.airingAt,
            existingIsConfirmed: ScheduleReleaseDatePolicy.isConfirmedReleaseDate(
                provider: existing.provider,
                hasKnownAiringTime: existing.hasKnownAiringTime,
                airingTimeWithdrawn: existing.airingTimeWithdrawn
            )
        )
    }
}

final class ScheduleViewModel: ObservableObject {
    static let shared = ScheduleViewModel()

    @Published var isLoading = true
    @Published var errorMessage: String?
    @Published private(set) var scheduleNotice: String?
    @Published var scheduleEntries: [ScheduleEntry] = [] {
        didSet { scheduleEntriesRevision &+= 1 }
    }

    @Published private(set) var scheduleEntriesRevision = 0
    @Published var dayBuckets: [DayBucket] = []
    @Published var currentDayAnchor = Date()
    private(set) var loadedScheduleMode: ScheduleMode?
    private(set) var loadedScheduleDayCount: Int?


    private var activeLoadID: UUID?
    private var activeLoadMode: ScheduleMode?
    private var activeLoadDayCount: Int?
    private var activePosterHydrationID: UUID?
    private var posterHydrationTask: Task<Void, Never>?
    private var posterHydrationAttemptedTMDBIDs = Set<Int>()
    private var moviePosterHydrationAttemptedTMDBIDs = Set<Int>()
    private var currentLocalTimeZone = true
    private var dailyCalendarRefreshInProgress = false

    init() {}

    /// Refreshes the visible calendar once per local day, retrying failures
    /// after a cooldown. iOS may suspend background work, so execution time
    /// remains controlled by the operating system.
    @MainActor
    func refreshCalendarIfNeeded(now: Date = Date()) async -> Bool {
        guard !dailyCalendarRefreshInProgress else { return true }
        let defaults = UserDefaults.standard
        let successKey = "animeCalendarLastAutomaticRefreshSuccessV1"
        let attemptKey = "animeCalendarLastAutomaticRefreshAttemptV1"
        let lastSuccess = defaults.object(forKey: successKey) as? Date
        let lastAttempt = defaults.object(forKey: attemptKey) as? Date
        guard DailyScheduleRefreshPolicy.shouldRefresh(
            now: now,
            lastSuccessfulRefresh: lastSuccess,
            lastAttempt: lastAttempt
        ) else {
            return true
        }

        dailyCalendarRefreshInProgress = true
        defer { dailyCalendarRefreshInProgress = false }
        defaults.set(now, forKey: attemptKey)
        let revisionBeforeRefresh = scheduleEntriesRevision
        let mode = loadedScheduleMode ?? .anime
        let requiredSources: Set<ScheduleSource> = [.anime, .western]
        let refreshedSnapshot = await notificationScheduleSnapshot(
            dayCount: ScheduleWindow.current.rawValue,
            requiredSources: requiredSources,
            forceRefreshSources: requiredSources
        )
        await loadSchedule(
            mode: mode,
            localTimeZone: currentLocalTimeZone,
            forceRefresh: false
        )

        let allSourcesAvailable = refreshedSnapshot.successfulSources.isSuperset(of: requiredSources)
        let didPublishFreshSchedule = allSourcesAvailable
            && scheduleEntriesRevision != revisionBeforeRefresh
            && !isLoading
            && errorMessage == nil
        if didPublishFreshSchedule {
            defaults.set(now, forKey: successKey)
            Logger.shared.log(
                "Schedule calendar: completed daily automatic refresh for anime and western sources",
                type: "Anime"
            )
            return true
        }

        let missingSources = requiredSources.subtracting(refreshedSnapshot.successfulSources)
            .map(\.displayName)
            .sorted()
            .joined(separator: ", ")
        let reason = errorMessage
            ?? (missingSources.isEmpty ? "No fresh schedule was published." : "Unavailable sources: \(missingSources).")
        Logger.shared.log(
            "Schedule calendar: automatic refresh failed; it will retry after the cooldown. \(reason)",
            type: "Anime"
        )
        return false
    }

    private static func enrichAnimeScheduleMetadata(
        _ entries: [ScheduleEntry],
        resolveRuntime: Bool,
        resolveAgeRating: Bool = false
    ) async -> [ScheduleEntry] {
        let animeEntries = entries.filter { $0.source == .anime }
        guard !animeEntries.isEmpty else { return entries }

        let anilistIDs = Array(Set(animeEntries.compactMap { entry -> Int? in
            guard entry.sourceMediaId > 0 else { return nil }
            return entry.sourceMediaId
        })).sorted()
        let aniListMetadata = await AniListService.shared.fetchAnimeScheduleMetadata(anilistIDs: anilistIDs)

        let allMALIDs = Array(Set(animeEntries.compactMap { entry -> Int? in
            let value = entry.animeMALID ?? (entry.sourceMediaId < 0 ? abs(entry.sourceMediaId) : nil)
            return value.flatMap { $0 > 0 ? $0 : nil }
        })).sorted()
        let malIDs = Array(Set(animeEntries.compactMap { entry -> Int? in
            let missingAniListGenres = entry.sourceMediaId <= 0
                || aniListMetadata[entry.sourceMediaId]?.genreLabels.isEmpty != false
            guard missingAniListGenres else { return nil }
            let value = entry.animeMALID ?? (entry.sourceMediaId < 0 ? abs(entry.sourceMediaId) : nil)
            return value.flatMap { $0 > 0 ? $0 : nil }
        })).sorted()
        var malLabels: [Int: [String]] = [:]
        var malAgeRatings: [Int: MaturityRating] = [:]
        if resolveAgeRating {
            for start in stride(from: 0, to: allMALIDs.count, by: 4) {
                let batch = Array(allMALIDs[start..<min(start + 4, allMALIDs.count)])
                await withTaskGroup(of: (Int, MaturityRating?).self) { group in
                    for malID in batch {
                        group.addTask {
                            (malID, await MALMetadataService.shared.fetchMaturityRating(malID: malID))
                        }
                    }
                    for await (malID, rating) in group {
                        if let rating, rating != .unknown { malAgeRatings[malID] = rating }
                    }
                }
            }
        }
        for malID in malIDs {
            let labels = await MALMetadataService.shared.fetchGenreLabels(malID: malID)
            if !labels.isEmpty { malLabels[malID] = labels }
        }

        // Fill missing schedule metadata from the same database record the
        // catalogue uses. AniList schedule rows frequently omit studios/runtime;
        // treating those omissions as definitive caused every result to be
        // removed by the user's production/runtime preferences.
        var lookupByIdentity: [String: (anilistID: Int?, malID: Int?)] = [:]
        for entry in animeEntries {
            let anilistID = entry.sourceMediaId > 0 ? entry.sourceMediaId : nil
            let malID = entry.animeMALID ?? (entry.sourceMediaId < 0 ? abs(entry.sourceMediaId) : nil)
            guard anilistID != nil || malID != nil else { continue }
            let key = anilistID.map { "a:\($0)" } ?? "m:\(malID!)"
            lookupByIdentity[key] = (anilistID, malID)
        }
        let identities = lookupByIdentity
            .filter { _, ids in
                let metadata = ids.anilistID.flatMap { aniListMetadata[$0] }
                // A schedule row is not eligible for the user's genre or
                // production rules until those fields have been resolved.
                // AniList can return studios while omitting genres (or vice
                // versa), so resolve the database record whenever either is
                // incomplete instead of checking only missing studios.
                let needsGenreFallback = metadata?.genreLabels.isEmpty != false
                let needsStudioFallback = metadata?.studioNames.isEmpty != false
                let needsRuntimeFallback = resolveRuntime && metadata?.kitsuID == nil
                let needsAgeFallback = resolveAgeRating
                return needsGenreFallback || needsStudioFallback || needsRuntimeFallback || needsAgeFallback
            }
            .sorted { $0.key < $1.key }
            .prefix(100)
        var databaseMetadataByIdentity: [String: TMDBSearchResult] = [:]
        for start in stride(from: 0, to: identities.count, by: 6) {
            let batch = Array(identities.dropFirst(start).prefix(6))
            await withTaskGroup(of: (String, TMDBSearchResult?).self) { group in
                for (key, ids) in batch {
                    group.addTask {
                        let detail = await EclipseServerCatalogService.shared.fetchAnimeScheduleMetadataFromDatabase(
                            anilistID: ids.anilistID,
                            malID: ids.malID
                        )
                        return (key, detail)
                    }
                }
                for await (key, detail) in group {
                    if let detail { databaseMetadataByIdentity[key] = detail }
                }
            }
        }

        var runtimeByAniListID: [Int: Int] = [:]
        if resolveRuntime {
            let runtimeMappings = aniListMetadata.compactMap { anilistID, metadata -> (Int, Int)? in
                guard let kitsuID = metadata.kitsuID else { return nil }
                return (anilistID, kitsuID)
            }.sorted { $0.0 < $1.0 }
            // Keep Kitsu traffic bounded while still resolving the full
            // schedule window instead of only the first provider page.
            for start in stride(from: 0, to: runtimeMappings.count, by: 4) {
                let chunk = Array(runtimeMappings[start..<min(start + 4, runtimeMappings.count)])
                await withTaskGroup(of: (Int, Int?).self) { group in
                    for (anilistID, kitsuID) in chunk {
                        group.addTask {
                            let runtime = await KitsuAnimeRuntimeService.shared
                                .shortestRegularEpisodeRuntimeMinutes(kitsuID: kitsuID)
                            return (anilistID, runtime)
                        }
                    }
                    for await (anilistID, runtime) in group {
                        if let runtime { runtimeByAniListID[anilistID] = runtime }
                    }
                }
            }
        }

        return entries.map { entry in
            guard entry.source == .anime else { return entry }
            var enriched = entry
            let metadata = entry.sourceMediaId > 0 ? aniListMetadata[entry.sourceMediaId] : nil
            let malID = entry.animeMALID ?? abs(entry.sourceMediaId)
            let identityKey = entry.sourceMediaId > 0 ? "a:\(entry.sourceMediaId)" : "m:\(malID)"
            let database = databaseMetadataByIdentity[identityKey]
            let labels = metadata?.genreLabels.isEmpty == false
                ? (metadata?.genreLabels ?? [])
                : (!(malLabels[malID] ?? []).isEmpty ? (malLabels[malID] ?? []) : (database?.genreNames ?? []))
            enriched.metadataTags = Array(Set(entry.metadataTags + labels)).sorted()

            let verifiedStudios = metadata?.studioNames.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? []
            let storedStudios = (database?.productionStudios ?? [])
                + (database?.productionCompanies ?? [])
                + (database?.productionNetworks ?? [])
                + (database?.productionCreators ?? [])
            let resolvedStudios = verifiedStudios.isEmpty ? Array(Set(storedStudios)).sorted() : verifiedStudios
            if !resolvedStudios.isEmpty {
                enriched.productionCompanyNames = resolvedStudios
            }
            enriched.productionMetadataChecked = !resolvedStudios.isEmpty || entry.productionMetadataChecked
            let databaseAgeRating = database?.ageRating.flatMap { raw -> MaturityRating? in
                let value = MaturityRating.ratingForFiltering(certification: raw)
                return value == .unknown ? nil : value
            }
            if let verifiedAgeRating = databaseAgeRating ?? malAgeRatings[malID] {
                enriched.verifiedMaturityRatingValue = verifiedAgeRating.rawValue
            }

            if let country = metadata?.countryOfOrigin?.trimmingCharacters(in: .whitespacesAndNewlines),
               !country.isEmpty {
                enriched.originCountryCodes = [country.uppercased()]
            } else if let countries = database?.originCountry, !countries.isEmpty {
                enriched.originCountryCodes = countries.map { $0.uppercased() }
            }
            if let rating = metadata?.rating ?? database?.voteAverage { enriched.rating = rating }
            if let isAdult = metadata?.isAdult ?? database?.adult { enriched.isAdultContent = isAdult }
            if let runtime = runtimeByAniListID[entry.sourceMediaId]
                ?? database?.runtimeMinMinutes
                ?? database?.runtimeMinutes {
                enriched.runtimeMinutes = runtime
            }
            return enriched
        }
    }

    private static func applyLocalScheduleFilters(_ entries: [ScheduleEntry]) async -> [ScheduleEntry] {
        let settings = ProfileSettingsStore.active
        let selectedLanguages: Set<String> = [MyDubListLanguage.english.rawValue, MyDubListLanguage.spanish.rawValue]
        let hideShortRuntime = settings.bool(forKey: "catalogHideUnder20MinuteContent")
        let hideUnofficial = settings.bool(forKey: "catalogHideUnofficialContent")
        let hideAllAgesMovies = settings.bool(forKey: "catalogHideAllAgesMovies")
        let hideAllAgesSeries = settings.bool(forKey: "catalogHideAllAgesSeries")
        let hideBelowPG13Movies = settings.bool(forKey: "catalogHideBelowPG13Movies")
        let hideBelowTV14 = settings.bool(forKey: "catalogHideBelowTV14Shows")
        let hideAllAgesAnime = settings.bool(forKey: "catalogHideAllAgesAnime")
        let hideBelowPG13Anime = settings.bool(forKey: "catalogHideBelowPG13Anime")
        let minimumYear = 1994
        let blockedScheduleCategories: Set<String> = [
            "reality", "documentary", "talk", "talk show", "musical", "musicals",
            "news", "podcast", "podcasts"
        ]
        let currentDay = Calendar.current.startOfDay(for: Date())
        let browsePreferences = BrowseFilterPreferences.load(profile: ProfileManager.shared.activeProfileID)
        let animeBrowse = browsePreferences?.configurationsByMediaType["anime"]
        let tvBrowse = browsePreferences?.configurationsByMediaType["tv"]
        let movieBrowse = browsePreferences?.configurationsByMediaType["movie"]

        func normalizedGenreKey(_ value: String) -> String {
            value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                .replacingOccurrences(of: "&", with: "and")
                .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        }
        func matchesBrowseGenres(_ entry: ScheduleEntry, configuration: BrowseFilterConfiguration?) -> Bool {
            guard let configuration else { return true }
            let idNames: [String: String] = [
                "tmdb-16": "animation", "tmdb-35": "comedy", "tmdb-80": "crime",
                "tmdb-99": "documentary", "tmdb-18": "drama", "tmdb-10751": "family",
                "tmdb-9648": "mystery", "tmdb-10763": "news", "tmdb-10764": "reality",
                "tmdb-10767": "talk", "tmdb-10768": "war-and-politics",
                "tmdb-10766": "soap", "tmdb-10762": "kids", "tmdb-37": "western"
            ]
            let tags = Set(entry.metadataTags.map(normalizedGenreKey))
            func matches(_ key: String) -> Bool {
                let normalized = normalizedGenreKey(key)
                let candidate = idNames[normalized] ?? normalized
                let suffix = candidate
                    .replacingOccurrences(of: "anime-genre-", with: "")
                    .replacingOccurrences(of: "tv-genre-", with: "")
                    .replacingOccurrences(of: "keyword-", with: "")
                if tags.contains(candidate) || tags.contains(suffix) { return true }
                if (suffix == "action" || suffix == "adventure") && tags.contains("action-and-adventure") { return true }
                if (suffix == "fantasy" || suffix == "sci-fi") && tags.contains("sci-fi-and-fantasy") { return true }
                return false
            }
            let included = configuration.selectedGenreKeys
            let excluded = configuration.excludedGenreKeys
            if !included.isEmpty && !included.contains(where: matches) { return false }
            if excluded.contains(where: matches) { return false }
            if !configuration.selectedYears.isEmpty,
               let year = entry.releaseYear,
               !configuration.selectedYears.contains(year) { return false }
            if configuration.excludedYears.contains(where: { $0 == entry.releaseYear }) { return false }
            return true
        }

        var output: [ScheduleEntry] = []
        output.reserveCapacity(entries.count)
        for var entry in entries {
            let browseConfiguration = entry.source == .anime ? animeBrowse : (entry.isMovie ? movieBrowse : tvBrowse)
            if !matchesBrowseGenres(entry, configuration: browseConfiguration) { continue }
            if let year = entry.releaseYear, year < minimumYear { continue }
            if entry.releaseYear == nil, entry.source != .anime { /* Keep unknown year; do not infer one. */ }
            let categories = Set(entry.metadataTags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            if !categories.isDisjoint(with: blockedScheduleCategories) { continue }

            // Production metadata is mandatory for schedule eligibility.
            // The optional unofficial-producer preference is an additional
            // exclusion, not permission to include titles with unknown studios.
            guard entry.productionMetadataChecked, !entry.productionCompanyNames.isEmpty else { continue }
            if hideUnofficial && TMDBContentFilter.isUnofficialCreatorContent(
                title: entry.title,
                overview: entry.overview,
                productionCompanies: entry.productionCompanyNames
            ) { continue }

            if let browseConfiguration {
                if browseConfiguration.minimumRating > 0 {
                    guard let rating = entry.rating, rating >= browseConfiguration.minimumRating else { continue }
                }
                let selectedCountries = Set(browseConfiguration.selectedCountryCodes.map { $0.uppercased() })
                if !selectedCountries.isEmpty {
                    let entryCountries = Set(entry.originCountryCodes.map { $0.uppercased() })
                    guard !entryCountries.isEmpty, !entryCountries.isDisjoint(with: selectedCountries) else { continue }
                }
            }

            if hideShortRuntime && !AnimeScheduleRuntimeFilterPolicy.shouldInclude(runtimeMinutes: entry.runtimeMinutes, enabled: true) {
                continue
            }

            let ageFilter = BrowseAgeRating(rawValue: browseConfiguration?.ageRatingRawValue ?? BrowseAgeRating.all.rawValue) ?? .all
            if entry.source == .anime {
                let needsAnimeAgeRating = hideAllAgesAnime || hideBelowPG13Anime || ageFilter != .all
                if needsAnimeAgeRating {
                    let databaseMetadata = await EclipseServerCatalogService.shared.fetchAnimeScheduleMetadataFromDatabase(
                        anilistID: entry.sourceMediaId > 0 ? entry.sourceMediaId : nil,
                        malID: entry.animeMALID
                    )
                    let databaseRating = databaseMetadata?.ageRating.flatMap {
                        MaturityRating.ratingForFiltering(certification: $0)
                    }
                    let cachedRating = entry.verifiedMaturityRatingValue.flatMap(MaturityRating.init(rawValue:))
                    let rating = databaseRating.flatMap { $0 == .unknown ? nil : $0 } ?? cachedRating
                    if hideAllAgesAnime && rating == .general { continue }
                    if hideBelowPG13Anime && (rating == nil || rating == .unknown || rating! < .teen) { continue }
                    if ageFilter != .all && !ageFilter.includes(rating, hasExplicitContent: entry.isAdultContent ?? false) { continue }
                }
                let languageSet = entry.airingLanguages.union(Set([entry.dubLanguage].compactMap { $0?.lowercased() }))
                let hasSelectedDub = languageSet.contains { $0 == "en" || $0.hasPrefix("en-") || $0 == "es" || $0.hasPrefix("es-") }
                let nativeMatches = ScheduleAudioLanguagePolicy.matches(
                    originalLanguage: entry.originalLanguage,
                    selectedLanguages: selectedLanguages
                )
                if !hasSelectedDub && !nativeMatches { continue }
            } else if let tmdbID = entry.tmdbId, tmdbID > 0 {
                let rating = TMDBMaturityRatingStore.shared.rating(isMovie: entry.isMovie, id: tmdbID)
                if entry.isMovie {
                    if hideAllAgesMovies && rating == .general { continue }
                    if hideBelowPG13Movies && (rating == nil || rating == .unknown || rating.map { $0 < .teen } == true) { continue }
                } else {
                    if hideAllAgesSeries && rating == .general { continue }
                    if hideBelowTV14 && (rating == nil || rating == .unknown || rating.map { $0 < .age14 } == true) { continue }
                }
                if ageFilter != .all && !ageFilter.includes(rating, hasExplicitContent: entry.isAdultContent ?? false) { continue }
            } else if ageFilter != .all {
                // A selected age-rating filter cannot be verified without a
                // source ID and a resolved rating, so fail closed.
                continue
            }

            // Do not show releases whose date is in the future when the
            // matching schedule preference hides unreleased content.
            let hideUnreleasedKey = entry.isMovie ? "catalogHideUnreleasedMovies" : (entry.source == .anime ? "catalogHideUnreleasedAnime" : "catalogHideUnreleasedTVShows")
            if settings.bool(forKey: hideUnreleasedKey),
               Calendar.current.startOfDay(for: entry.airingAt) > currentDay { continue }
            output.append(entry)
        }
        return output
    }

    func loadSchedule(
        mode: ScheduleMode,
        localTimeZone: Bool,
        dayCount: Int? = nil,
        forceRefresh: Bool = false
    ) async {
        // Use the view's selected window when supplied. This avoids reading a
        // different UserDefaults suite/profile than ScheduleView's @AppStorage.
        let requestedDayCount = ScheduleWindow.sanitizedDays(dayCount ?? ScheduleWindow.current.rawValue)
        let loadID = UUID()
        let shouldStart = await MainActor.run { () -> Bool in
            if !forceRefresh,
               activeLoadID != nil,
               activeLoadMode == mode,
               activeLoadDayCount == requestedDayCount {
                return false
            }
            posterHydrationTask?.cancel()
            posterHydrationTask = nil
            activePosterHydrationID = nil
            activeLoadID = loadID
            activeLoadMode = mode
            activeLoadDayCount = requestedDayCount
            currentLocalTimeZone = localTimeZone
            // The server owns catalogue eligibility and preference changes.
            // Keep the previous server snapshot visible while the refreshed
            // server response is loading; never clear titles using local policy.
            if forceRefresh {
                posterHydrationAttemptedTMDBIDs.removeAll(keepingCapacity: true)
                moviePosterHydrationAttemptedTMDBIDs.removeAll(keepingCapacity: true)
                tmdbCache.removeAll(keepingCapacity: true)
                tmdbCacheGeneration = UUID()
            }
            isLoading = true
            errorMessage = nil
            scheduleNotice = nil
            return true
        }
        guard shouldStart else { return }

        do {
            let loadResult = try await entries(
                for: mode,
                dayCount: requestedDayCount,
                forceRefresh: forceRefresh
            )
            // Schedule content comes from TMDB/DubOnly-credited feeds, while
            // metadata is enriched in-app so saved preferences can be applied
            // without treating the database as a schedule source.
            let settings = ProfileSettingsStore.active
            let browsePreferences = BrowseFilterPreferences.load(profile: ProfileManager.shared.activeProfileID)
            let animeBrowse = browsePreferences?.configurationsByMediaType["anime"]
            let tvBrowse = browsePreferences?.configurationsByMediaType["tv"]
            let movieBrowse = browsePreferences?.configurationsByMediaType["movie"]
            let resolveAnimeRuntime = settings.bool(forKey: "catalogHideUnder20MinuteContent")
            let resolveAnimeAgeRating = settings.bool(forKey: "catalogHideAllAgesAnime")
                || settings.bool(forKey: "catalogHideBelowPG13Anime")
                || BrowseAgeRating(rawValue: animeBrowse?.ageRatingRawValue ?? BrowseAgeRating.all.rawValue) != .all
            let metadataEnrichedEntries = await Self.enrichAnimeScheduleMetadata(
                loadResult.entries,
                resolveRuntime: resolveAnimeRuntime,
                resolveAgeRating: resolveAnimeAgeRating
            )
            let animeAgeFilter = BrowseAgeRating(rawValue: animeBrowse?.ageRatingRawValue ?? BrowseAgeRating.all.rawValue) ?? .all
            let tvAgeFilter = BrowseAgeRating(rawValue: tvBrowse?.ageRatingRawValue ?? BrowseAgeRating.all.rawValue) ?? .all
            let movieAgeFilter = BrowseAgeRating(rawValue: movieBrowse?.ageRatingRawValue ?? BrowseAgeRating.all.rawValue) ?? .all
            let needsTVRatings = settings.bool(forKey: "catalogHideAllAgesSeries")
                || settings.bool(forKey: "catalogHideBelowTV14Shows")
                || tvAgeFilter != .all
            let needsMovieRatings = settings.bool(forKey: "catalogHideAllAgesMovies")
                || settings.bool(forKey: "catalogHideBelowPG13Movies")
                || movieAgeFilter != .all
            if needsTVRatings || needsMovieRatings {
                // TMDBMaturityRatingStore.resolve deduplicates these IDs internally.
                // Keep the compacted tuple array here: Swift does not make tuples
                // Hashable, so wrapping it in Set prevents the iOS archive compiling.
                let ratingIDs = metadataEnrichedEntries.compactMap { entry -> (isMovie: Bool, id: Int)? in
                    guard entry.source == .western, let id = entry.tmdbId, id > 0 else { return nil }
                    if entry.isMovie && needsMovieRatings { return (isMovie: true, id: id) }
                    if !entry.isMovie && needsTVRatings { return (isMovie: false, id: id) }
                    return nil
                }
                await TMDBMaturityRatingStore.shared.resolve(ratingIDs)
            }
            _ = animeAgeFilter
            let entries = await Self.applyLocalScheduleFilters(metadataEnrichedEntries)
            let didPublish = await MainActor.run { () -> Bool in
                guard activeLoadID == loadID else { return false }
                activeLoadID = nil
                activeLoadMode = nil
                activeLoadDayCount = nil
                isLoading = false
                scheduleEntries = entries
                scheduleNotice = loadResult.notice
                loadedScheduleMode = mode
                loadedScheduleDayCount = requestedDayCount
                currentDayAnchor = Date()
                updateBuckets(
                    with: entries,
                    localTimeZone: localTimeZone,
                    dayCount: requestedDayCount
                )
                startPosterHydrationIfNeeded(for: entries, loadID: loadID)
                return true
            }
            guard didPublish else { return }
#if os(iOS) || os(macOS)
            if mode != .movies {
                await LocalNotificationManager.shared.reconcileScheduleEntries(
                    entries.filter { !$0.isMovie },
                    successfulSources: loadResult.successfulSources.intersection([.anime, .western]),
                    authoritativeSources: loadResult.authoritativeSources.intersection([.anime, .western]),
                    coveredDayCount: requestedDayCount
                )
            }
#endif
        } catch {
            if Self.isIntentionalCancellation(error) {
                await MainActor.run {
                    guard activeLoadID == loadID else { return }
                    activeLoadID = nil
                    activeLoadMode = nil
                    activeLoadDayCount = nil
                    isLoading = false
                }
                return
            }
            await MainActor.run {
                guard activeLoadID == loadID else { return }
                activeLoadID = nil
                activeLoadMode = nil
                activeLoadDayCount = nil
                isLoading = false
                errorMessage = error.localizedDescription
            }
        }
    }

    @MainActor
    func notificationScheduleSnapshot(
        dayCount: Int,
        requiredSources: Set<ScheduleSource> = [.anime, .western],
        forceRefreshSources: Set<ScheduleSource> = [],
        requireAuthoritativeSources: Set<ScheduleSource> = []
    ) async -> NotificationScheduleSnapshot {
        do {
            // Fetch only the requested source families. Detail-page anime dub
            // verification asks for [.anime]; expanding that into a combined
            // 30-day anime + TV + movie refresh duplicated expensive TMDB and
            // provider work and could outlive the caller's request window.
            let requestedMode: ScheduleMode = {
                if requiredSources == [.anime] { return .anime }
                if requiredSources == [.western] { return .western }
                if requiredSources == [.movies] { return .movies }
                return .combined
            }()
            let result = try await entries(for: requestedMode, dayCount: dayCount, forceRefresh: !forceRefreshSources.isEmpty)
            let available = result.successfulSources.intersection(requiredSources)
            return NotificationScheduleSnapshot(
                entries: result.entries.filter { requiredSources.contains($0.source) },
                dayCount: dayCount,
                successfulSources: available,
                authoritativeSources: result.authoritativeSources.intersection(requiredSources)
            )
        } catch {
            Logger.shared.log("Schedule source unavailable for notifications: \(error.localizedDescription)", type: "Anime")
            return NotificationScheduleSnapshot(
                entries: [],
                dayCount: dayCount,
                successfulSources: [],
                authoritativeSources: []
            )
        }
    }

    @MainActor
    private func entries(
        for mode: ScheduleMode,
        dayCount: Int,
        forceRefresh: Bool
    ) async throws -> ScheduleLoadResult {
        let wantsAnime = mode == .anime || mode == .combined
        let wantsTV = mode == .western || mode == .combined
        let wantsMovies = mode == .movies || mode == .combined
        var combinedEntries: [ScheduleEntry] = []
        var successfulSources = Set<ScheduleSource>()
        var authoritativeSources = Set<ScheduleSource>()
        var notices: [String] = []

        if wantsAnime {
            let boundedDays = min(max(dayCount, 1), 30)
            // Start the three independent anime feeds together. AnimeSchedule's
            // rate-limited API can spend up to 45 seconds timing out; it must not
            // delay the fast SeaDub/TSUZUKI fallback feeds.
            async let primaryTask = try? await AnimeScheduleService.shared.fetchSchedule(
                daysAhead: boundedDays,
                preferredLanguageCode: "en"
            )
            async let tsuzukiTask = try? await TsuzukiAnimeDubScheduleService.shared.fetchSchedule(daysAhead: boundedDays)
            async let seaDubTask = try? await SeaDubAnimeDubScheduleService.shared.fetchSchedule(daysAhead: boundedDays)
            let (primaryResult, tsuzukiResult, seaDubResult) = await (primaryTask, tsuzukiTask, seaDubTask)
            var mergedAnimeResult = primaryResult
            if primaryResult == nil {
                Logger.shared.log("DubOnly primary anime timetable unavailable; using independent verified feeds.", type: "Anime")
            }

            // Every schedule source is optional. A blocked DubOnly/AnimeSchedule
            // endpoint must not prevent the independent TV or movie calendars
            // from loading in Combined mode.
            for fallback in [tsuzukiResult, seaDubResult].compactMap({ $0 }) where !fallback.entries.isEmpty {
                if let current = mergedAnimeResult {
                    mergedAnimeResult = AnimeScheduleFallback.mergeEnglishDubSchedules(primary: current, fallback: fallback)
                } else {
                    mergedAnimeResult = fallback
                }
            }

            if let animeResult = mergedAnimeResult, !animeResult.entries.isEmpty {
                combinedEntries.append(contentsOf: animeResult.entries.map(ScheduleEntry.init(animeEntry:)))
                let spanishDubEntries = await SpanishDubAIResearchService.shared.research(entries: animeResult.entries)
                combinedEntries.append(contentsOf: spanishDubEntries.map(ScheduleEntry.init(animeEntry:)))
                successfulSources.insert(.anime)
                if animeResult.isAuthoritativeForNotifications {
                    authoritativeSources.insert(.anime)
                }
                if let notice = animeResult.notice, !notice.isEmpty {
                    notices.append(notice)
                }
            } else {
                notices.append("Anime dub schedule is temporarily unavailable; other schedule sources can still load.")
                Logger.shared.log("No usable DubOnly, Tsuzuki or SeaDub anime schedule rows were returned.", type: "Anime")
            }
        }

        if wantsTV {
            do {
                let tvResult = try await fetchTMDBTVSchedule(dayCount: dayCount)
                combinedEntries.append(contentsOf: tvResult.entries)
                successfulSources.insert(.western)
                if tvResult.complete {
                    authoritativeSources.insert(.western)
                }
                if tvResult.entries.isEmpty {
                    notices.append("TMDB did not return TV episodes in the selected date window.")
                }
            } catch {
                notices.append("TV schedule is temporarily unavailable.")
                Logger.shared.log("TMDB TV schedule source failed; continuing with other schedule sources: \(error.localizedDescription)", type: "TMDB")
            }
        }

        if wantsMovies {
            do {
                let movieResult = try await fetchTMDBMovieSchedule(dayCount: dayCount)
                combinedEntries.append(contentsOf: movieResult.entries)
                successfulSources.insert(.movies)
                if movieResult.complete { authoritativeSources.insert(.movies) }
                if movieResult.entries.isEmpty {
                    notices.append("TMDB did not return movie releases in the selected date window.")
                }
            } catch {
                notices.append("TMDB movie schedule is temporarily unavailable.")
                Logger.shared.log("Client-side TMDB movie schedule failed; continuing with other schedule sources: \(error.localizedDescription)", type: "TMDB")
            }
        }

        return ScheduleLoadResult(
            entries: ScheduleEntryMergePolicy.earliestByEpisode(combinedEntries),
            successfulSources: successfulSources,
            authoritativeSources: authoritativeSources,
            notice: notices.isEmpty ? nil : notices.joined(separator: " · ")
        )
    }

    private func fetchTMDBMovieSchedule(dayCount: Int) async throws -> (entries: [ScheduleEntry], complete: Bool) {
        let service = TMDBService.shared
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: Date())
        guard let end = calendar.date(byAdding: .day, value: min(max(dayCount, 1), 30), to: start) else {
            throw URLError(.badServerResponse)
        }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"

        var candidatesByID: [Int: TMDBMovie] = [:]
        var failures = 0
        for page in 1...3 {
            do {
                let movies: [TMDBMovie]
                do {
                    movies = try await service.getUpcomingMovies(page: page)
                } catch {
                    // A brief proxy restart can surface as NSURLError -1011.
                    // Retry once before treating the whole page as unavailable.
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    movies = try await service.getUpcomingMovies(page: page)
                }
                for movie in movies {
                    guard let rawDate = movie.releaseDate,
                          let date = formatter.date(from: rawDate),
                          date >= start, date < end else { continue }
                    candidatesByID[movie.id] = movie
                }
            } catch {
                failures += 1
                Logger.shared.log("TMDB upcoming movie page \(page) failed after retry: \(error.localizedDescription)", type: "TMDB")
            }
        }
        guard !candidatesByID.isEmpty else {
            if failures > 0 { throw URLError(.badServerResponse) }
            return ([], true)
        }

        let movieIDs = candidatesByID.keys.sorted()
        let originCountriesByID = candidatesByID.mapValues { $0.originCountry ?? [] }
        var entries: [ScheduleEntry] = []
        var complete = failures == 0
        await withTaskGroup(of: (ScheduleEntry?, Bool).self) { group in
            var nextIndex = 0
            let concurrency = min(3, movieIDs.count)
            for _ in 0..<concurrency {
                let id = movieIDs[nextIndex]
                nextIndex += 1
                group.addTask {
                    await Self.fetchTMDBMovieScheduleEntry(
                        id: id,
                        originCountryCodes: originCountriesByID[id] ?? [],
                        start: start,
                        end: end
                    )
                }
            }
            while let result = await group.next() {
                if let entry = result.0 { entries.append(entry) }
                complete = complete && result.1
                if nextIndex < movieIDs.count {
                    let id = movieIDs[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await Self.fetchTMDBMovieScheduleEntry(
                            id: id,
                            originCountryCodes: originCountriesByID[id] ?? [],
                            start: start,
                            end: end
                        )
                    }
                }
            }
        }
        return (ScheduleEntryMergePolicy.earliestByEpisode(entries), complete)
    }

    private static func fetchTMDBMovieScheduleEntry(
        id: Int,
        originCountryCodes: [String],
        start: Date,
        end: Date
    ) async -> (ScheduleEntry?, Bool) {
        do {
            let detail: TMDBMovieDetail
            do {
                detail = try await TMDBService.shared.getMovieDetails(id: id)
            } catch {
                try? await Task.sleep(nanoseconds: 350_000_000)
                detail = try await TMDBService.shared.getMovieDetails(id: id)
            }
            let formatter = DateFormatter()
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = "yyyy-MM-dd"
            guard let rawDate = detail.releaseDate,
                  let date = formatter.date(from: rawDate),
                  date >= start, date < end else { return (nil, true) }
            let companies = (detail.productionCompanies ?? []).map(\.name)
            let row: [String: Any] = [
                "mediaType": "movie",
                "ids": ["tmdb": id],
                "title": detail.title,
                "originalTitle": detail.originalTitle ?? detail.title,
                "genres": detail.genres.map(\.name),
                "originalLanguage": detail.originalLanguage ?? "",
                "originCountries": originCountryCodes,
                "releaseYear": Int(rawDate.prefix(4)) ?? 0,
                "artwork": ["url": detail.fullPosterURL ?? ""],
                "runtimeMinutes": detail.runtime ?? 0,
                "productionCompanyNames": companies,
                "productionMetadataChecked": !companies.isEmpty,
                "overview": detail.overview ?? "",
                "rating": detail.voteAverage,
                "adult": detail.adult,
                "displayDate": ["date": rawDate, "basis": "native", "localDateOnly": true],
                "originalRelease": ["date": rawDate],
                "sources": [["id": "tmdb", "url": "https://www.themoviedb.org/movie/\(id)"]]
            ]
            var entry = ScheduleEntry(serverRow: row, dateKind: "original")
            entry.provider = .tmdb
            return (entry, true)
        } catch {
            Logger.shared.log("TMDB movie detail lookup failed for \(id): \(error.localizedDescription)", type: "TMDB")
            return (nil, false)
        }
    }

    private func fetchTMDBTVSchedule(dayCount: Int) async throws -> (entries: [ScheduleEntry], complete: Bool) {
        let service = TMDBService.shared
        var showsByID: [Int: TMDBTVShow] = [:]
        var requestFailures = 0
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: Date())
        guard let end = calendar.date(byAdding: .day, value: min(max(dayCount, 1), 30), to: start) else {
            throw URLError(.badServerResponse)
        }
        let dateFormatter = DateFormatter()
        dateFormatter.calendar = calendar
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = calendar.timeZone
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let startDate = dateFormatter.string(from: start)
        let endDate = dateFormatter.string(from: calendar.date(byAdding: .day, value: -1, to: end) ?? end)

        // Collect candidates from both the currently-airing feed and TMDB's
        // episode-air-date discovery window. The previous implementation used
        // only on-the-air + one popular page, which omitted series whose next
        // episode was outside the first week or whose first episode is upcoming.
        for page in 1...3 {
            do {
                for show in try await service.getOnTheAirTVShows(page: page) {
                    showsByID[show.id] = show
                }
            } catch {
                requestFailures += 1
                Logger.shared.log("TMDB on-the-air page \(page) failed: \(error.localizedDescription)", type: "TMDB")
            }
        }
        for page in 1...3 {
            do {
                for show in try await service.getTVShowsAiringBetween(startDate: startDate, endDate: endDate, page: page) {
                    showsByID[show.id] = show
                }
            } catch {
                requestFailures += 1
                Logger.shared.log("TMDB episode-date discovery page \(page) failed: \(error.localizedDescription)", type: "TMDB")
            }
        }
        do {
            for show in try await service.getPopularTVShows(page: 1) {
                showsByID[show.id] = show
            }
        } catch {
            requestFailures += 1
            Logger.shared.log("TMDB popular TV candidates failed: \(error.localizedDescription)", type: "TMDB")
        }

        guard !showsByID.isEmpty else { throw URLError(.badServerResponse) }

        var allEntries: [ScheduleEntry] = []
        var complete = requestFailures == 0
        let showIDs = showsByID.keys.sorted()
        await withTaskGroup(of: (entries: [ScheduleEntry], complete: Bool).self) { group in
            var nextIndex = 0
            let concurrency = min(3, showIDs.count)
            for _ in 0..<concurrency {
                let showID = showIDs[nextIndex]
                nextIndex += 1
                group.addTask {
                    await Self.fetchTMDBEpisodes(showID: showID, start: start, end: end)
                }
            }
            while let result = await group.next() {
                allEntries.append(contentsOf: result.entries)
                complete = complete && result.complete
                if nextIndex < showIDs.count {
                    let showID = showIDs[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await Self.fetchTMDBEpisodes(showID: showID, start: start, end: end)
                    }
                }
            }
        }
        return (ScheduleEntryMergePolicy.earliestByEpisode(allEntries), complete)
    }

    private static func fetchTMDBEpisodes(
        showID: Int,
        start: Date,
        end: Date
    ) async -> (entries: [ScheduleEntry], complete: Bool) {
        do {
            // The detail response contains next_episode_to_air and is the
            // minimum data needed for a useful schedule result. A failure in
            // the optional season-index request must not discard that result.
            let detail: TMDBTVShowDetail
            do {
                detail = try await TMDBService.shared.getTVShowDetails(id: showID)
            } catch {
                // Retry a transient proxy 502 / bad-server-response once.
                try? await Task.sleep(nanoseconds: 350_000_000)
                detail = try await TMDBService.shared.getTVShowDetails(id: showID)
            }
            let seasonIndex = try? await TMDBService.shared.getTVShowWithSeasons(id: showID)

            let latestRegularSeason = seasonIndex?.seasons
                .filter { $0.seasonNumber > 0 && $0.episodeCount > 0 }
                .map(\.seasonNumber)
                .max()
            var requestedSeasons = Set<Int>()
            if let nextSeason = detail.nextEpisodeToAir?.seasonNumber, nextSeason > 0 {
                requestedSeasons.insert(nextSeason)
            }
            if let latestRegularSeason {
                // A returning series may have future episodes in its latest
                // season even when TMDB omits next_episode_to_air.
                requestedSeasons.insert(latestRegularSeason)
            }

            let formatter = DateFormatter()
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = "yyyy-MM-dd"
            let calendar = Calendar(identifier: .gregorian)
            for season in seasonIndex?.seasons ?? [] where season.seasonNumber > 0 && season.episodeCount > 0 {
                guard let rawDate = season.airDate,
                      let seasonStart = formatter.date(from: rawDate),
                      seasonStart >= calendar.startOfDay(for: start),
                      seasonStart < end else { continue }
                requestedSeasons.insert(season.seasonNumber)
            }
            guard !requestedSeasons.isEmpty else { return ([], true) }
            var episodes: [TMDBEpisode] = []
            var complete = true
            for seasonNumber in requestedSeasons.sorted() {
                do {
                    do {
                        let season = try await TMDBService.shared.getSeasonDetails(
                            tvShowId: showID,
                            seasonNumber: seasonNumber
                        )
                        episodes.append(contentsOf: season.episodes)
                    } catch {
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        let season = try await TMDBService.shared.getSeasonDetails(
                            tvShowId: showID,
                            seasonNumber: seasonNumber
                        )
                        episodes.append(contentsOf: season.episodes)
                    }
                } catch {
                    complete = false
                    Logger.shared.log(
                        "TMDB schedule season lookup failed after retry for TV \(showID) S\(seasonNumber): \(error.localizedDescription)",
                        type: "TMDB"
                    )
                }
            }

            // TMDB occasionally rejects a season-detail request while
            // still providing a valid next_episode_to_air on the show detail.
            // Preserve that exact TMDB episode as a fallback; do not fabricate
            // episode numbers or dates.
            if let nextEpisode = detail.nextEpisodeToAir,
               requestedSeasons.contains(nextEpisode.seasonNumber),
               let rawDate = nextEpisode.airDate,
               let nextDate = formatter.date(from: rawDate),
               nextDate >= start, nextDate < end,
               !episodes.contains(where: {
                   $0.seasonNumber == nextEpisode.seasonNumber
                       && $0.episodeNumber == nextEpisode.episodeNumber
               }) {
                episodes.append(nextEpisode)
            }
            let airingEpisodes = episodes.filter { episode in
                guard let rawDate = episode.airDate, let date = formatter.date(from: rawDate) else {
                    return false
                }
                return date >= start && date < end
            }
            let poster = detail.fullPosterURL
            let genres = detail.genres.map(\.name)
            let companies = (detail.productionCompanies ?? []).map(\.name)
            let year = detail.firstAirDate.flatMap { Int($0.prefix(4)) }

            let entries = airingEpisodes.map { episode -> ScheduleEntry in
                var artwork: [String: Any] = [:]
                if let poster { artwork["url"] = poster }
                var row: [String: Any] = [
                    "mediaType": "series",
                    "ids": ["tmdb": showID],
                    "title": detail.name,
                    "episode": episode.episodeNumber,
                    "season": episode.seasonNumber,
                    "artwork": artwork,
                    "originalTitle": detail.originalName ?? detail.name,
                    "genres": genres,
                    "originalLanguage": detail.originalLanguage ?? "",
                    "originCountries": detail.originCountry ?? [],
                    "runtimeMinutes": episode.runtime ?? detail.episodeRunTime?.first ?? 0,
                    "productionCompanyNames": companies,
                    "overview": episode.overview ?? detail.overview ?? "",
                    "displayDate": ["date": episode.airDate ?? "", "basis": "native", "localDateOnly": true],
                    "originalRelease": ["date": episode.airDate ?? ""],
                    "sources": [["id": "tmdb", "url": "https://www.themoviedb.org/tv/\(showID)"]]
                ]
                if let year { row["releaseYear"] = year }
                row["rating"] = detail.voteAverage
                row["adult"] = detail.adult
                var entry = ScheduleEntry(serverRow: row, dateKind: "original")
                entry.provider = .tmdb
                return entry
            }
            return (ScheduleEntryMergePolicy.earliestByEpisode(entries), complete)
        } catch {
            Logger.shared.log("TMDB schedule lookup failed for TV \(showID): \(error.localizedDescription)", type: "TMDB")
            return ([], false)
        }
    }

    @MainActor
    private func serverEntries(
        for mode: ScheduleMode,
        dayCount: Int,
        forceRefresh: Bool
    ) async throws -> ScheduleLoadResult {
        let mediaTypes: [String]
        switch mode {
        case .anime: mediaTypes = ["anime"]
        case .western: mediaTypes = ["series"]
        case .movies: mediaTypes = ["movie"]
        case .combined: mediaTypes = ["anime", "series", "movie"]
        }
        // The schedule endpoint cannot see the local library. Send a compact
        // set of anime identities so dub discovery can explicitly prioritize
        // titles the user already follows, even when seasonal feeds omit them.
        var libraryHintsByIdentity: [String: EclipseServerLibraryAnimeHint] = [:]
        if mediaTypes.contains("anime") {
            for collection in LibraryManager.shared.collections {
                for item in collection.items {
                    let result = item.searchResult
                    guard result.mediaType == "anime" || result.isAnimeHint == true,
                          let seed = result.animeIdentitySeed else { continue }
                    let anilistID = seed.anilistId > 0 ? seed.anilistId : nil
                    let malID = seed.malId.flatMap { $0 > 0 ? $0 : nil }
                    guard anilistID != nil || malID != nil else { continue }
                    let title = [result.title, result.name, result.originalName]
                        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first { !$0.isEmpty } ?? ""
                    guard !title.isEmpty else { continue }
                    let date = result.firstAirDate ?? result.releaseDate ?? ""
                    let year = Int(date.prefix(4)).flatMap { (1940...2200).contains($0) ? $0 : nil }
                    let hint = EclipseServerLibraryAnimeHint(title: title, year: year, anilistId: anilistID, malId: malID)
                    let key = anilistID.map { "a:\($0)" } ?? "m:\(malID!)"
                    if libraryHintsByIdentity[key] == nil { libraryHintsByIdentity[key] = hint }
                }
            }
        }
        let libraryAnimeHints = Array(libraryHintsByIdentity.values.prefix(40))
        let timezone = TimeZone.current.identifier
        // Fetch each media type independently so a large anime timetable cannot
        // occupy the first 50 combined results and hide movies/TV behind many
        // sequential pages. Every endpoint response is capped at 50 titles.
        let mediaTypeGroups = mediaTypes.count > 1 ? mediaTypes.map { [$0] } : [mediaTypes]
        func loadDateKind(_ dateKind: String) async -> [EclipseServerScheduleResponse] {
            await withTaskGroup(of: EclipseServerScheduleResponse?.self) { group in
                for groupTypes in mediaTypeGroups {
                    group.addTask {
                        await EclipseServerCatalogService.shared.schedule(
                            mediaTypes: groupTypes,
                            dayCount: dayCount,
                            timezone: timezone,
                            dateKind: dateKind,
                            libraryAnimeHints: groupTypes.contains("anime") ? libraryAnimeHints : [],
                            maxPages: 10
                        )
                    }
                }
                var responses: [EclipseServerScheduleResponse] = []
                for await response in group {
                    if let response { responses.append(response) }
                }
                return responses
            }
        }
        async let originalRows = loadDateKind("original")
        async let dubRows = loadDateKind("dub")
        let (original, dubbed) = await (originalRows, dubRows)
        // Each media type and date-kind request is independent. Keep all rows
        // from every healthy first page; never wait for every continuation page.
        guard !original.isEmpty || !dubbed.isEmpty else {
            throw URLError(.badServerResponse)
        }
        for response in original + dubbed where response.isPartial {
            Logger.shared.log(
                "Server schedule returned a partial first page after \(response.pagesFetched) page(s): \(response.warnings.joined(separator: ", "))",
                type: "Anime"
            )
        }
        // Server filtering has already applied the requested languages, date
        // window, year floor, genres and provider eligibility. Do not run any
        // app-side schedule eligibility predicates over these returned rows.
        let serverEntries = original.flatMap { $0.rows }.map { ScheduleEntry(serverRow: $0, dateKind: "original") }
            + dubbed.flatMap { $0.rows }.map { ScheduleEntry(serverRow: $0, dateKind: "dub") }
        // Both date-kind requests can legitimately return the same episode
        // when the server selects a dub date for a non-English/Spanish native
        // title. Collapse only identical anime episode + airing instants; keep
        // separate later dates as separate schedule events.
        var entries: [ScheduleEntry] = []
        for candidate in serverEntries.sorted(by: { $0.airingAt < $1.airingAt }) {
            if let index = entries.firstIndex(where: {
                $0.isSameEpisode(as: candidate)
                    && abs($0.airingAt.timeIntervalSince(candidate.airingAt)) < 1
            }) {
                var preferred = candidate.isDubbedRelease ? candidate : entries[index]
                let other = candidate.isDubbedRelease ? entries[index] : candidate
                preferred.airingLanguages.formUnion(other.airingLanguages)
                if preferred.dubLanguage == nil { preferred.dubLanguage = other.dubLanguage }
                entries[index] = preferred
            } else {
                entries.append(candidate)
            }
        }
        // Exact per-episode dub evidence is enforced by the server before
        // schedule pagination. The app accepts every returned schedule row.
        let originalSuccessfulSources = original.reduce(into: Set<String>()) { $0.formUnion($1.successfulSources) }
        let dubbedSuccessfulSources = dubbed.reduce(into: Set<String>()) { $0.formUnion($1.successfulSources) }
        let successfulSourceNames = originalSuccessfulSources.union(dubbedSuccessfulSources)
        // A source is safe to replace in notification state only when both
        // original-date and dub-date requests completed authoritatively.
        // If either response is partial/missing, keep prior notifications.
        let originalAuthoritativeSources = original.reduce(into: Set<String>()) { $0.formUnion($1.authoritativeSources) }
        let dubbedAuthoritativeSources = dubbed.reduce(into: Set<String>()) { $0.formUnion($1.authoritativeSources) }
        let authoritativeSourceNames = originalAuthoritativeSources.intersection(dubbedAuthoritativeSources)
        func scheduleSources(_ names: Set<String>) -> Set<ScheduleSource> {
            Set(names.compactMap { name in
                switch name {
                case "anime": return .anime
                case "western": return .western
                case "movies": return .movies
                default: return nil
                }
            })
        }
        return ScheduleLoadResult(
            entries: entries,
            successfulSources: scheduleSources(successfulSourceNames),
            authoritativeSources: scheduleSources(authoritativeSourceNames)
        )
    }


    private func startPosterHydrationIfNeeded(for entries: [ScheduleEntry], loadID: UUID) {
        let tvEntries = entries.filter {
            guard $0.source == .western, !$0.isMovie,
                  let tmdbId = $0.tmdbId, $0.coverImage == nil else { return false }
            return !posterHydrationAttemptedTMDBIDs.contains(tmdbId)
        }
        let movieEntries = entries.filter {
            guard $0.isMovie, let tmdbId = $0.tmdbId, $0.coverImage == nil else { return false }
            return !moviePosterHydrationAttemptedTMDBIDs.contains(tmdbId)
        }
        guard !tvEntries.isEmpty || !movieEntries.isEmpty else { return }

        activePosterHydrationID = loadID
        posterHydrationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            async let tvDetailsTask = ScheduleArtworkService.shared.fetchTMDBDetails(for: tvEntries)
            async let moviePostersTask = ScheduleArtworkService.shared.fetchTMDBMoviePosters(for: movieEntries)
            let (details, moviePosters) = await (tvDetailsTask, moviePostersTask)
            guard !Task.isCancelled, self.activePosterHydrationID == loadID else { return }
            posterHydrationAttemptedTMDBIDs.formUnion(tvEntries.compactMap(\.tmdbId))
            moviePosterHydrationAttemptedTMDBIDs.formUnion(movieEntries.compactMap(\.tmdbId))

            var hydratedEntries = self.scheduleEntries
            for index in hydratedEntries.indices {
                guard let tmdbId = hydratedEntries[index].tmdbId else { continue }
                if hydratedEntries[index].isMovie, let poster = moviePosters[tmdbId] {
                    hydratedEntries[index].coverImage = poster
                } else if let detail = details[tmdbId] {
                    hydratedEntries[index].coverImage = detail.fullPosterURL
                }
            }
            scheduleEntries = hydratedEntries

            updateBuckets(
                with: hydratedEntries,
                localTimeZone: currentLocalTimeZone,
                dayCount: loadedScheduleDayCount ?? ScheduleWindow.current.rawValue
            )
            activePosterHydrationID = nil
            posterHydrationTask = nil
        }
    }

    /// Rebuilds day buckets from the server-owned schedule snapshot for display only.
    @MainActor
    func updateBuckets(with entries: [ScheduleEntry], localTimeZone: Bool, dayCount: Int) {
        let calendar = makeCalendar(localTimeZone: localTimeZone)
        let grouped = Dictionary(grouping: entries) { calendar.startOfDay(for: $0.airingAt) }
        let boundedDays = min(max(dayCount, 1), 366)
        let today = calendar.startOfDay(for: Date())
        let requestedDates = (0..<boundedDays).compactMap {
            calendar.date(byAdding: .day, value: $0, to: today)
        }
        // Keep empty dates in the selected window. Previously the calendar was
        // built only from dates that already had entries, so a sparse response
        // made a 7/14/30-day schedule look as if only today had loaded.
        let allDates = Array(Set(requestedDates).union(grouped.keys)).sorted()
        dayBuckets = allDates.map { date in
            DayBucket(date: date, items: (grouped[date] ?? []).sorted { $0.airingAt < $1.airingAt })
        }
        currentDayAnchor = today
    }

    @MainActor
    func regroupBuckets(localTimeZone: Bool) {
        currentLocalTimeZone = localTimeZone
        updateBuckets(
            with: scheduleEntries,
            localTimeZone: localTimeZone,
            dayCount: loadedScheduleDayCount ?? ScheduleWindow.current.rawValue
        )
    }

    @MainActor
    func handleDayChangeIfNeeded(mode: ScheduleMode, localTimeZone: Bool) async {
        let calendar = makeCalendar(localTimeZone: localTimeZone)
        let today = calendar.startOfDay(for: Date())
        guard !calendar.isDate(today, inSameDayAs: currentDayAnchor) else { return }
        await loadSchedule(mode: mode, localTimeZone: localTimeZone, forceRefresh: true)
    }

    private static func isIntentionalCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    private func makeCalendar(localTimeZone: Bool) -> Calendar {
        var calendar = AppCalendar.current
        calendar.timeZone = localTimeZone ? .current : (TimeZone(secondsFromGMT: 0) ?? calendar.timeZone)
        return calendar
    }

    private var tmdbCache: [String: TMDBSearchResult] = [:]
    private var tmdbCacheGeneration = UUID()

    @MainActor
    func lookupTMDBResult(for entry: ScheduleEntry) async -> TMDBSearchResult? {
        let cacheKey = entry.provider.metadataCacheKey(mediaID: entry.sourceMediaId, tmdbID: entry.tmdbId, entryID: entry.id)
        if let cached = tmdbCache[cacheKey] {
            return cached
        }

        let generation = tmdbCacheGeneration
        let result = await performTMDBLookup(for: entry)
        guard !Task.isCancelled, generation == tmdbCacheGeneration else { return nil }
        if let result {
            if tmdbCache.count >= 512 { tmdbCache.removeAll(keepingCapacity: true) }
            tmdbCache[cacheKey] = result
        }
        return result
    }

    private func performTMDBLookup(for entry: ScheduleEntry) async -> TMDBSearchResult? {
        if entry.isMovie {
            if let tmdbId = entry.tmdbId,
               let movies = try? await TMDBService.shared.searchMovies(query: entry.title),
               let exact = movies.first(where: { $0.id == tmdbId }) {
                return exact.asSearchResult
            }
        } else if let tmdbId = entry.tmdbId,
                  let detail = try? await TMDBService.shared.getTVShowDetails(id: tmdbId) {
            return tmdbSearchResult(from: detail)
        }

        func normalized(_ value: String) -> String {
            value.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
        }

        var seen = Set<String>()
        let titleCandidates = [entry.englishTitle, entry.romajiTitle, entry.nativeTitle]
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        let candidates = titleCandidates.isEmpty ? [entry.title] : titleCandidates
        let tmdbService = TMDBService.shared
        let preferAnimation = entry.source == .anime
        let isMovie = entry.isMovie || (preferAnimation && entry.format?.uppercased() == "MOVIE")

        for candidate in candidates {
            if isMovie {
                if let result = try? await tmdbService.searchMovies(query: candidate),
                   let best = bestMovieMatch(results: result, candidateKey: normalized(candidate)) {
                    return best.asSearchResult
                }
            } else {
                if let result = try? await tmdbService.searchTVShows(query: candidate),
                   let best = bestTVMatch(results: result, candidateKey: normalized(candidate), preferAnimation: preferAnimation) {
                    return best.asSearchResult
                }
            }
        }

        for candidate in candidates {
            if let results = try? await tmdbService.searchMulti(query: candidate, maxPages: 1),
               let best = bestMultiMatch(results: results, candidateKey: normalized(candidate), preferAnimation: preferAnimation) {
                return best
            }
        }

        guard entry.source == .anime, entry.sourceMediaId != 0 else {
            return nil
        }

        let parentCandidates = await AniListService.shared.fetchParentTitleCandidates(forMediaId: entry.sourceMediaId)
        for parent in parentCandidates {
            var parentSeen = Set<String>()
            let parentTitles = [parent.englishTitle, parent.romajiTitle, parent.nativeTitle]
                .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && parentSeen.insert($0).inserted }

            for candidate in parentTitles {
                if let results = try? await tmdbService.searchTVShows(query: candidate),
                   let best = bestTVMatch(results: results, candidateKey: normalized(candidate), preferAnimation: true) {
                    return best.asSearchResult
                }
                if let results = try? await tmdbService.searchMulti(query: candidate, maxPages: 1),
                   let best = bestMultiMatch(results: results, candidateKey: normalized(candidate), preferAnimation: true) {
                    return best
                }
            }
        }

        return nil
    }

    private func tmdbSearchResult(from detail: TMDBTVShowDetail) -> TMDBSearchResult {
        TMDBSearchResult(
            id: detail.id,
            mediaType: "tv",
            title: nil,
            name: detail.name,
            overview: detail.overview,
            posterPath: detail.posterPath,
            backdropPath: detail.backdropPath,
            releaseDate: nil,
            firstAirDate: detail.firstAirDate,
            voteAverage: detail.voteAverage,
            popularity: detail.popularity,
            adult: detail.adult,
            genreIds: detail.genres.map(\.id)
        )
    }

    private func bestTVMatch(results: [TMDBTVShow], candidateKey: String, preferAnimation: Bool) -> TMDBTVShow? {
        func normalized(_ value: String) -> String {
            value.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
        }
        guard !results.isEmpty else { return nil }

        let exactMatches = results.filter { normalized($0.name) == candidateKey }
        if !exactMatches.isEmpty {
            return bestTVResult(from: exactMatches, preferAnimation: preferAnimation)
        }

        let partialMatches = results.filter {
            let nameKey = normalized($0.name)
            return nameKey.contains(candidateKey) || candidateKey.contains(nameKey)
        }
        if !partialMatches.isEmpty {
            return bestTVResult(from: partialMatches, preferAnimation: preferAnimation)
        }

        return bestTVResult(from: results, preferAnimation: preferAnimation)
    }

    private func bestTVResult(from results: [TMDBTVShow], preferAnimation: Bool) -> TMDBTVShow? {
        results.min { a, b in
            let aAnim = a.genreIds?.contains(16) == true
            let bAnim = b.genreIds?.contains(16) == true
            if preferAnimation, aAnim != bAnim { return aAnim }
            return a.popularity > b.popularity
        }
    }

    private func bestMovieMatch(results: [TMDBMovie], candidateKey: String) -> TMDBMovie? {
        func normalized(_ value: String) -> String {
            value.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
        }
        guard !results.isEmpty else { return nil }

        let exactMatches = results.filter { normalized($0.title) == candidateKey }
        if !exactMatches.isEmpty {
            return bestMovieResult(from: exactMatches)
        }

        let partialMatches = results.filter {
            let nameKey = normalized($0.title)
            return nameKey.contains(candidateKey) || candidateKey.contains(nameKey)
        }
        if !partialMatches.isEmpty {
            return bestMovieResult(from: partialMatches)
        }

        return bestMovieResult(from: results)
    }

    private func bestMovieResult(from results: [TMDBMovie]) -> TMDBMovie? {
        results.min { a, b in
            let aAnim = a.genreIds?.contains(16) == true
            let bAnim = b.genreIds?.contains(16) == true
            if aAnim != bAnim { return aAnim }
            return a.popularity > b.popularity
        }
    }

    private func bestMultiMatch(results: [TMDBSearchResult], candidateKey: String, preferAnimation: Bool) -> TMDBSearchResult? {
        guard !results.isEmpty else { return nil }
        let filtered = results.filter { result in
            let nameKey = result.displayTitle.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
            return nameKey == candidateKey || nameKey.contains(candidateKey) || candidateKey.contains(nameKey)
        }
        let pool = filtered.isEmpty ? results : filtered
        return pool.min { a, b in
            let aAnim = a.genreIds?.contains(16) == true
            let bAnim = b.genreIds?.contains(16) == true
            if preferAnimation, aAnim != bAnim { return aAnim }
            return a.popularity > b.popularity
        }
    }
}

struct DayBucket: Identifiable {
    let id = UUID()
    let date: Date
    let items: [ScheduleEntry]
}

private func hasDailyScheduleDensity(_ dates: [Date]) -> Bool {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
    let days = Set(dates.map { calendar.startOfDay(for: $0) }).sorted()
    guard days.count >= 4 else { return false }

    var lowerBound = 0
    for upperBound in days.indices {
        while lowerBound < upperBound,
              let windowEnd = calendar.date(
                  byAdding: .day,
                  value: 7,
                  to: days[lowerBound]
              ),
              days[upperBound] >= windowEnd {
            lowerBound += 1
        }
        if upperBound - lowerBound + 1 >= 4 {
            return true
        }
    }
    return false
}

/// Artwork hydration for server-owned schedule entries. TMDB requests are
/// routed through EclipseServerCatalogService by TMDBService.
private final class ScheduleArtworkService {
    static let shared = ScheduleArtworkService()
    private init() {}

    func fetchTMDBMoviePosters(for entries: [ScheduleEntry]) async -> [Int: String] {
        let candidates = entries.compactMap { entry -> (Int, String)? in
            guard let id = entry.tmdbId else { return nil }
            return (id, entry.title)
        }
        return await withTaskGroup(of: (Int, String?).self) { group in
            for (id, _) in candidates.prefix(80) {
                group.addTask {
                    // Resolve by the schedule's TMDB ID, not a localized title
                    // search. Search results can omit the exact ID when the
                    // schedule uses an alternate title, leaving a known poster blank.
                    guard let movie = try? await TMDBService.shared.getMovieDetails(id: id),
                          movie.id == id,
                          let posterPath = movie.posterPath, !posterPath.isEmpty else {
                        return (id, nil)
                    }
                    return (id, "https://image.tmdb.org/t/p/w500\(posterPath)")
                }
            }
            var posters: [Int: String] = [:]
            for await (id, poster) in group {
                if let poster { posters[id] = poster }
            }
            return posters
        }
    }

    func fetchTMDBDetails(for entries: [ScheduleEntry]) async -> [Int: TMDBTVShowDetail] {
        var seen = Set<Int>()
        let ids = entries.compactMap(\.tmdbId).filter { seen.insert($0).inserted }
        return await withTaskGroup(of: (Int, TMDBTVShowDetail?).self) { group in
            for id in ids.prefix(80) {
                group.addTask { (id, try? await TMDBService.shared.getTVShowDetails(id: id)) }
            }
            var details: [Int: TMDBTVShowDetail] = [:]
            for await (id, detail) in group {
                if let detail { details[id] = detail }
            }
            return details
        }
    }
}

enum ScheduleAudioLanguagePolicy {
    static func effectiveLanguageCodes(_ selectedLanguages: Set<String>) -> Set<String>? {
        let enabled = !selectedLanguages.isEmpty
            || UserDefaults.standard.bool(forKey: "catalogRequireEnglishSpanishAudio")
        guard enabled else { return nil }
        let effective = DubLanguageSelectionPolicy.effectiveLanguages(
            selectedLanguages: selectedLanguages,
            requiresEnglishSpanishAudio: UserDefaults.standard.bool(forKey: "catalogRequireEnglishSpanishAudio")
        )
        let codes = Set(effective.flatMap { raw in
            MyDubListLanguage(rawValue: raw)?.episodeMetadataLanguageCodes.map { $0.lowercased() } ?? []
        })
        return codes.isEmpty ? ["en", "es"] : codes
    }

    static func matches(originalLanguage: String?, selectedLanguages: Set<String>) -> Bool {
        guard let codes = effectiveLanguageCodes(selectedLanguages) else { return true }
        guard let raw = originalLanguage?.lowercased(), !raw.isEmpty else { return false }
        let code = raw.replacingOccurrences(of: "_", with: "-")
        return codes.contains(code)
            || codes.contains(where: { code.hasPrefix($0 + "-") })
            || ((code == "es" || code.hasPrefix("es-"))
                && codes.contains(where: { $0 == "es" || $0.hasPrefix("es-") }))
    }

    // No external audio-offer API is called. Unknown/non-native audio is
    // deliberately false so a missing provider never becomes a false positive.
    static func hasNativeLanguageMatch(
        originalLanguage: String?,
        selectedLanguages: Set<String>
    ) -> Bool? {
        matches(originalLanguage: originalLanguage, selectedLanguages: selectedLanguages)
    }

    static func filter(entries: [ScheduleEntry], selectedLanguages: Set<String>) -> [ScheduleEntry] {
        // Schedule language eligibility is server-owned; retain response order.
        entries
    }
}
