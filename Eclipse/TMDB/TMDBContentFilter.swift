//
//  TMDBContentFilter.swift
//  Sora
//
//  Created by Francesco on 11/09/25.
//

import Combine
import Foundation

enum CatalogRuntimeFilterPolicy {
    static func shortestReportedRuntime(_ values: [Int]?) -> Int? {
        values?.filter { $0 > 0 }.min()
    }

    static func shouldInclude(runtimeMinutes: Int?, minimumMinutes: Int = 20) -> Bool {
        guard let runtimeMinutes, runtimeMinutes > 0 else { return false }
        return runtimeMinutes >= minimumMinutes
    }
}

/// The server is the sole authority for deciding which catalogue metadata
/// fields need a device-side completion check. Missing markers are not a
/// reason for the app to start speculative metadata lookups.
enum BrowsePendingAgeRatingPolicy {
    static func shouldInclude(
        rating: MaturityRating,
        isAdult: Bool,
        selected: BrowseAgeRating
    ) -> Bool {
        selected.includes(rating, hasExplicitContent: isAdult)
    }
}

enum CatalogServerPendingMetadataPolicy {
    static let allowedFields: Set<String> = ["production", "runtime", "ageRating", "rating"]

    static func fields(_ raw: [String]?) -> Set<String> {
        Set((raw ?? []).filter { allowedFields.contains($0) })
    }

    static func shouldResolve(_ raw: [String]?) -> Bool {
        !fields(raw).isEmpty
    }

    static func shouldInclude(fields: Set<String>, deadlineExpired: Bool) -> Bool {
        fields.isEmpty || !deadlineExpired
    }

    static func containsUnsupportedFields(_ raw: [String]?) -> Bool {
        (raw ?? []).contains { !allowedFields.contains($0) }
    }
}

enum CatalogNativeAudioPolicy {
    /// Only skip a dub lookup when the title's native language already
    /// satisfies the user's selected audio languages. An English or Spanish
    /// original must still be checked for the other selected language's dub.
    static func requiresDubVerification(
        originalLanguage: String?,
        selectedLanguages: Set<String>
    ) -> Bool {
        !ScheduleAudioLanguagePolicy.matches(
            originalLanguage: originalLanguage,
            selectedLanguages: selectedLanguages
        )
    }

    /// Compatibility helper used by the schedule policy tests and any callers
    /// that need to check whether native audio is English or Spanish.
    static func hasEnglishOrSpanishAudio(_ originalLanguage: String?) -> Bool {
        ScheduleAudioLanguagePolicy.matches(
            originalLanguage: originalLanguage,
            selectedLanguages: [MyDubListLanguage.english.rawValue, MyDubListLanguage.spanish.rawValue]
        )
    }
}

enum DubLanguageSelectionPolicy {
    /// Eclipse always uses both supported dub catalogues. There is no
    /// user-configurable off state.
    static let requiresEnglishSpanishAudio = true
    static let requiredLanguages: Set<String> = [
        MyDubListLanguage.english.rawValue,
        MyDubListLanguage.spanish.rawValue
    ]

    static func effectiveLanguages(
        selectedLanguages: Set<String>,
        requiresEnglishSpanishAudio: Bool
    ) -> Set<String> {
        // There is no preferred-language setting or opt-out. Always require
        // either supported audio language, with English and Spanish equal.
        requiredLanguages
    }
}

enum AnimeDubAudioSelectionPolicy {
    /// A title qualifies only when at least one of the user's selected
    /// languages has a confirmed dub. Spanish regional tags are one language.
    static func hasSelectedAudio(
        selectedLanguages: Set<String>,
        dubCountsByLanguage: [String: Int]
    ) -> Bool {
        if selectedLanguages.contains(MyDubListLanguage.english.rawValue),
           (dubCountsByLanguage["en"] ?? 0) > 0 {
            return true
        }
        if selectedLanguages.contains(MyDubListLanguage.spanish.rawValue),
           ["es", "es-419", "es-es"].contains(where: { (dubCountsByLanguage[$0] ?? 0) > 0 }) {
            return true
        }
        return false
    }
}

enum ScheduleAllAgesPolicy {
    /// Only an explicit general-audience classification is excluded. Missing
    /// or unknown ratings are not silently treated as All Ages.
    static func shouldExclude(rating: MaturityRating?, enabled: Bool) -> Bool {
        enabled && rating == .general
    }

    /// Exclude only entries with a known rating below the requested minimum.
    /// Missing/unknown certifications are not evidence that a title is too young;
    /// keeping them visible avoids emptying a schedule when a provider omits age data.
    static func shouldExclude(
        rating: MaturityRating?,
        minimum: MaturityRating?,
        hideAllAges: Bool
    ) -> Bool {
        if hideAllAges, rating == .general { return true }
        guard let minimum, let rating, rating != .unknown else { return false }
        return rating < minimum
    }
}

enum MyDubListLanguage: String, CaseIterable, Identifiable, Sendable {
    case english, spanish, german, french, italian, chinese, portuguese, korean
    case tagalog, arabic, polish, hindi, hungarian, hebrew, swedish, norwegian
    case dutch, thai, indonesian, russian, danish, finnish, turkish, catalan, vietnamese

    // Keep every language picker in sync with the two supported choices.
    static var allCases: [MyDubListLanguage] { [.english, .spanish] }

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .english: return "English"
        case .spanish: return "Spanish (Castellano o Latino)"
        case .german: return "German"
        case .french: return "French"
        case .italian: return "Italian"
        case .chinese: return "Chinese"
        case .portuguese: return "Portuguese"
        case .korean: return "Korean"
        case .tagalog: return "Tagalog"
        case .arabic: return "Arabic"
        case .polish: return "Polish"
        case .hindi: return "Hindi"
        case .hungarian: return "Hungarian"
        case .hebrew: return "Hebrew"
        case .swedish: return "Swedish"
        case .norwegian: return "Norwegian"
        case .dutch: return "Dutch"
        case .thai: return "Thai"
        case .indonesian: return "Indonesian"
        case .russian: return "Russian"
        case .danish: return "Danish"
        case .finnish: return "Finnish"
        case .turkish: return "Turkish"
        case .catalan: return "Catalan"
        case .vietnamese: return "Vietnamese"
        }
    }

    /// Taizen uses primary BCP-47 language subtags. Its catalogue currently
    /// combines regional Spanish variants into the single "es" entry.
    var taizenLanguageCode: String {
        switch self {
        case .english: return "en"
        case .spanish: return "es"
        case .german: return "de"
        case .french: return "fr"
        case .italian: return "it"
        case .chinese: return "zh"
        case .portuguese: return "pt"
        case .korean: return "ko"
        case .tagalog: return "tl"
        case .arabic: return "ar"
        case .polish: return "pl"
        case .hindi: return "hi"
        case .hungarian: return "hu"
        case .hebrew: return "he"
        case .swedish: return "sv"
        case .norwegian: return "no"
        case .dutch: return "nl"
        case .thai: return "th"
        case .indonesian: return "id"
        case .russian: return "ru"
        case .danish: return "da"
        case .finnish: return "fi"
        case .turkish: return "tr"
        case .catalan: return "ca"
        case .vietnamese: return "vi"
        }
    }

    /// Treat Castilian and Latin-American Spanish as one selected language.
    /// The generic "es" entry remains a fallback when a region is unknown.
    var episodeMetadataLanguageCodes: [String] {
        switch self {
        case .spanish: return ["es-419", "es-es", "es"]
        default: return [taizenLanguageCode]
        }
    }
}

enum MyDubListTitleEligibilityPolicy {
    /// A title qualifies when either the English or Spanish MyDubList dataset
    /// contains its exact MAL/AniList identity. Missing IDs never qualify.
    static func includes(
        anilistID: Int?,
        malID: Int?,
        englishAniListIDs: Set<Int>,
        spanishAniListIDs: Set<Int>,
        englishMALIDs: Set<Int>,
        spanishMALIDs: Set<Int>
    ) -> Bool {
        if let anilistID, anilistID > 0,
           englishAniListIDs.contains(anilistID) || spanishAniListIDs.contains(anilistID) {
            return true
        }
        if let malID, malID > 0,
           englishMALIDs.contains(malID) || spanishMALIDs.contains(malID) {
            return true
        }
        return false
    }
}

final class MyDubListDubFilter: @unchecked Sendable {
    static let shared = MyDubListDubFilter()
    static let selectedLanguagesKey = "myDubListSelectedLanguagesV1"
    static let didRefreshNotification = Notification.Name("myDubListDubFilterDidRefresh")
    private static let cachedLanguagesKey = "myDubListCachedLanguagesV1"
    private static let cachedMALIDsKey = "myDubListCachedMALIDsV1"
    private static let cachedAniListIDsKey = "myDubListCachedAniListIDsV1"
    private static let cachedEnglishMALIDsKey = "myDubListCachedEnglishMALIDsV1"
    private static let cachedEnglishAniListIDsKey = "myDubListCachedEnglishAniListIDsV1"
    private static let cachedSpanishMALIDsKey = "myDubListCachedSpanishMALIDsV1"
    private static let cachedSpanishAniListIDsKey = "myDubListCachedSpanishAniListIDsV1"

    private struct MyDubListLanguageIndex: Decodable {
        let available: Bool
        let malIds: [Int]
        let aniListIds: [Int]
    }

    private struct MyDubListLanguageIndexes: Decodable {
        let english: MyDubListLanguageIndex
        let spanish: MyDubListLanguageIndex
    }

    private struct MyDubListIndexResponse: Decodable {
        let source: String
        let mappingAvailable: Bool
        let languages: MyDubListLanguageIndexes
    }

    private let lock = NSLock()
    // Coalesce concurrent Home, Browse, and notification checks into one
    // language-index refresh instead of downloading the same datasets repeatedly.
    private var refreshTask: Task<Bool, Never>?
    private var refreshTaskLanguages: Set<String>?
    private var refreshTaskID: UUID?
    private var allowedMALIDs: Set<Int> = []
    private var allowedAniListIDs: Set<Int> = []
    private var allowedEnglishMALIDs: Set<Int> = []
    private var allowedEnglishAniListIDs: Set<Int> = []
    private var allowedSpanishMALIDs: Set<Int> = []
    private var allowedSpanishAniListIDs: Set<Int> = []
    private var loadedLanguages: Set<String> = []
    private var isLoaded = false

    static let supportedLanguages: Set<String> = [
        MyDubListLanguage.english.rawValue,
        MyDubListLanguage.spanish.rawValue
    ]

    var selectedLanguages: Set<String> {
        // Always include English and Spanish, regardless of legacy saved settings.
        Self.supportedLanguages
    }

    /// Loads the last verified language snapshot synchronously before a search or
    /// catalogue applies the dub gate. A cache miss is reported so callers can
    /// decide whether they need to await a network refresh.
    @discardableResult
    func prepareCachedSnapshot() -> Bool {
        let languages = selectedLanguagesIncludingCatalogAudioRequirement
        guard !languages.isEmpty else {
            clearSnapshot()
            return true
        }
        loadCachedSnapshot(for: languages)
        return hasSnapshot(for: languages)
    }

    var selectedLanguagesIncludingCatalogAudioRequirement: Set<String> {
        DubLanguageSelectionPolicy.effectiveLanguages(
            selectedLanguages: selectedLanguages,
            requiresEnglishSpanishAudio: DubLanguageSelectionPolicy.requiresEnglishSpanishAudio
        )
    }

    private func notifyRefreshObservers() {
        NotificationCenter.default.post(name: Self.didRefreshNotification, object: nil)
        NotificationCenter.default.post(name: TMDBContentFilter.catalogFiltersDidChangeNotification, object: nil)
    }

    func setSelectedLanguages(_ languages: Set<String>) {
        // Preserve compatibility with older callers while refusing to disable either dub.
        ProfileSettingsStore.active.set(Self.supportedLanguages.sorted(), forKey: Self.selectedLanguagesKey)
        lock.lock()
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskLanguages = nil
        refreshTaskID = nil
        isLoaded = false
        lock.unlock()
        notifyRefreshObservers()
    }

    private func cancelRefreshTask() {
        lock.lock()
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskLanguages = nil
        refreshTaskID = nil
        lock.unlock()
    }

    private func refreshTask(for languages: Set<String>) -> (Task<Bool, Never>, UUID) {
        lock.lock()
        defer { lock.unlock() }
        if let existingTask = refreshTask,
           refreshTaskLanguages == languages {
            return (existingTask, refreshTaskID ?? UUID())
        }

        refreshTask?.cancel()
        let taskID = UUID()
        refreshTaskLanguages = languages
        let createdTask = Task { await self.performRefresh(for: languages) }
        refreshTask = createdTask
        refreshTaskID = taskID
        return (createdTask, taskID)
    }

    private func finishRefreshTask(id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard refreshTaskID == id else { return }
        refreshTask = nil
        refreshTaskLanguages = nil
        refreshTaskID = nil
    }

    func refresh() async -> Bool {
        let languages = selectedLanguagesIncludingCatalogAudioRequirement
        guard !languages.isEmpty else {
            cancelRefreshTask()
            clearSnapshot()
            notifyRefreshObservers()
            return true
        }

        let (task, taskID) = refreshTask(for: languages)
        let result = await task.value
        finishRefreshTask(id: taskID)
        return result
    }

    private func performRefresh(for languages: Set<String>) async -> Bool {
        loadCachedSnapshot(for: languages)

        do {
            let payload = try await Self.fetchMyDubListIndex()
            guard payload.source == "MyDubList",
                  payload.languages.english.available,
                  payload.languages.spanish.available else {
                throw URLError(.cannotLoadFromNetwork)
            }

            // Download the English and Spanish MyDubList datasets directly.
            // Keep the language sets separate, then union them for OR eligibility.
            let englishMALIDs = Set(payload.languages.english.malIds.filter { $0 > 0 && $0 <= 100_000_000 })
            let spanishMALIDs = Set(payload.languages.spanish.malIds.filter { $0 > 0 && $0 <= 100_000_000 })
            let englishAniListIDs = Set(payload.languages.english.aniListIds.filter { $0 > 0 && $0 <= 100_000_000 })
            let spanishAniListIDs = Set(payload.languages.spanish.aniListIds.filter { $0 > 0 && $0 <= 100_000_000 })
            let malIDs = englishMALIDs.union(spanishMALIDs)
            let aniListIDs = englishAniListIDs.union(spanishAniListIDs)

            try Task.checkCancellation()
            guard languages == selectedLanguagesIncludingCatalogAudioRequirement else {
                return hasSnapshot(for: selectedLanguagesIncludingCatalogAudioRequirement)
            }
            publishSnapshot(
                malIDs: malIDs,
                aniListIDs: aniListIDs,
                englishMALIDs: englishMALIDs,
                englishAniListIDs: englishAniListIDs,
                spanishMALIDs: spanishMALIDs,
                spanishAniListIDs: spanishAniListIDs,
                languages: languages
            )

            let defaults = ProfileSettingsStore.active
            // MyDubList publishes MAL IDs directly. AniList crosswalk IDs are
            // optional; the device keeps the verified MAL sets even without them.
            defaults.set(languages.sorted(), forKey: Self.cachedLanguagesKey)
            defaults.set(malIDs.sorted(), forKey: Self.cachedMALIDsKey)
            defaults.set(aniListIDs.sorted(), forKey: Self.cachedAniListIDsKey)
            defaults.set(englishMALIDs.sorted(), forKey: Self.cachedEnglishMALIDsKey)
            defaults.set(englishAniListIDs.sorted(), forKey: Self.cachedEnglishAniListIDsKey)
            defaults.set(spanishMALIDs.sorted(), forKey: Self.cachedSpanishMALIDsKey)
            defaults.set(spanishAniListIDs.sorted(), forKey: Self.cachedSpanishAniListIDsKey)

            notifyRefreshObservers()
            Logger.shared.log(
                "MyDubList direct dataset: English MAL=\(englishMALIDs.count), Spanish MAL=\(spanishMALIDs.count), OR total=\(malIDs.count), AniList mappings=\(aniListIDs.count)",
                type: "Anime"
            )
            return true
        } catch {
            if !Task.isCancelled {
                Logger.shared.log("MyDubList direct dataset refresh failed: \(error.localizedDescription)", type: "Anime")
            }
            // Keep the last complete snapshot when the backend or either
            // language dataset is temporarily unavailable.
            return hasSnapshot(for: languages)
        }
    }

    private static func fetchMyDubListIDs(language: String) async throws -> [Int] {
        guard ["english", "spanish"].contains(language),
              let url = URL(string: "https://raw.githubusercontent.com/Joelis57/MyDubList/main/dubs/confidence/low/dubbed_\(language).json") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard data.count <= 8 * 1_024 * 1_024,
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawIDs = root["dubbed"] as? [Any] else {
            throw URLError(.cannotDecodeContentData)
        }
        return Array(Set(rawIDs.compactMap { value -> Int? in
            if let number = value as? NSNumber { return number.intValue }
            if let string = value as? String { return Int(string) }
            return nil
        }.filter { $0 > 0 && $0 <= 100_000_000 })).sorted()
    }

    private static func fetchMyDubListIndex() async throws -> MyDubListIndexResponse {
        async let englishIDs = fetchMyDubListIDs(language: "english")
        async let spanishIDs = fetchMyDubListIDs(language: "spanish")
        let english = try await englishIDs
        let spanish = try await spanishIDs
        return MyDubListIndexResponse(
            source: "MyDubList",
            mappingAvailable: false,
            languages: MyDubListLanguageIndexes(
                english: MyDubListLanguageIndex(available: true, malIds: english, aniListIds: []),
                spanish: MyDubListLanguageIndex(available: true, malIds: spanish, aniListIds: [])
            )
        )
    }

    func isReadyForCurrentSelection() -> Bool {
        let languages = selectedLanguagesIncludingCatalogAudioRequirement
        lock.lock()
        defer { lock.unlock() }
        return isLoaded && loadedLanguages == languages
    }

    func shouldInclude(_ result: TMDBSearchResult) -> Bool {
        // MyDubList is a strict title-level eligibility gate (English OR Spanish).
        // Once its snapshot is loaded, missing IDs and absent entries are excluded;
        // Aniweeb is deliberately not consulted here.
        let seed = result.animeIdentitySeed
        let aniListID = seed?.anilistId
        let malID = seed?.malId
        lock.lock()
        defer { lock.unlock() }
        guard isLoaded, loadedLanguages == selectedLanguagesIncludingCatalogAudioRequirement else {
            return false
        }
        return MyDubListTitleEligibilityPolicy.includes(
            anilistID: aniListID,
            malID: malID,
            englishAniListIDs: allowedEnglishAniListIDs,
            spanishAniListIDs: allowedSpanishAniListIDs,
            englishMALIDs: allowedEnglishMALIDs,
            spanishMALIDs: allowedSpanishMALIDs
        )
    }

    func shouldIncludeEnglishSchedule(anilistID: Int?, malID: Int?) -> Bool {
        let languages = selectedLanguagesIncludingCatalogAudioRequirement
        if languages.isEmpty { return true }
        guard languages.contains(MyDubListLanguage.english.rawValue) else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard isLoaded, loadedLanguages == languages else { return false }
        if let anilistID, anilistID > 0, allowedEnglishAniListIDs.contains(anilistID) { return true }
        if let malID, malID > 0, allowedEnglishMALIDs.contains(malID) { return true }
        return false
    }

    func shouldIncludeSpanishSchedule(anilistID: Int?, malID: Int?) -> Bool {
        let languages = selectedLanguagesIncludingCatalogAudioRequirement
        guard languages.contains(MyDubListLanguage.spanish.rawValue) else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard isLoaded, loadedLanguages == languages else { return false }
        if let anilistID, anilistID > 0, allowedSpanishAniListIDs.contains(anilistID) { return true }
        if let malID, malID > 0, allowedSpanishMALIDs.contains(malID) { return true }
        return false
    }

    func shouldInclude(anilistID: Int?, malID: Int?) -> Bool {
        let languages = selectedLanguagesIncludingCatalogAudioRequirement
        guard !languages.isEmpty else { return true }
        lock.lock()
        defer { lock.unlock() }
        guard isLoaded, loadedLanguages == languages else { return false }
        if let anilistID, anilistID > 0, allowedAniListIDs.contains(anilistID) { return true }
        if let malID, malID > 0, allowedMALIDs.contains(malID) { return true }
        return false
    }

    private func hasSnapshot(for languages: Set<String>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isLoaded && loadedLanguages == languages
    }

    private func clearSnapshot() {
        lock.lock()
        allowedMALIDs = []
        allowedAniListIDs = []
        allowedEnglishMALIDs = []
        allowedEnglishAniListIDs = []
        allowedSpanishMALIDs = []
        allowedSpanishAniListIDs = []
        loadedLanguages = []
        isLoaded = true
        lock.unlock()
    }

    private func publishSnapshot(
        malIDs: Set<Int>,
        aniListIDs: Set<Int>,
        englishMALIDs: Set<Int>,
        englishAniListIDs: Set<Int>,
        spanishMALIDs: Set<Int>,
        spanishAniListIDs: Set<Int>,
        languages: Set<String>
    ) {
        lock.lock()
        allowedMALIDs = malIDs
        allowedAniListIDs = aniListIDs
        allowedEnglishMALIDs = englishMALIDs
        allowedEnglishAniListIDs = englishAniListIDs
        allowedSpanishMALIDs = spanishMALIDs
        allowedSpanishAniListIDs = spanishAniListIDs
        loadedLanguages = languages
        isLoaded = true
        lock.unlock()
    }

    private func loadCachedSnapshot(for languages: Set<String>) {
        let defaults = ProfileSettingsStore.active
        let cachedLanguages = Set(defaults.stringArray(forKey: Self.cachedLanguagesKey) ?? [])
        guard cachedLanguages == languages else { return }
        let malIDs = Set((defaults.array(forKey: Self.cachedMALIDsKey) as? [Int] ?? []).filter { $0 > 0 })
        let aniListIDs = Set((defaults.array(forKey: Self.cachedAniListIDsKey) as? [Int] ?? []).filter { $0 > 0 })
        let englishMALIDs = Set((defaults.array(forKey: Self.cachedEnglishMALIDsKey) as? [Int] ?? []).filter { $0 > 0 })
        let englishAniListIDs = Set((defaults.array(forKey: Self.cachedEnglishAniListIDsKey) as? [Int] ?? []).filter { $0 > 0 })
        let spanishMALIDs = Set((defaults.array(forKey: Self.cachedSpanishMALIDsKey) as? [Int] ?? []).filter { $0 > 0 })
        let spanishAniListIDs = Set((defaults.array(forKey: Self.cachedSpanishAniListIDsKey) as? [Int] ?? []).filter { $0 > 0 })
        lock.lock()
        allowedMALIDs = malIDs
        allowedAniListIDs = aniListIDs
        allowedEnglishMALIDs = englishMALIDs
        allowedEnglishAniListIDs = englishAniListIDs
        allowedSpanishMALIDs = spanishMALIDs
        allowedSpanishAniListIDs = spanishAniListIDs
        loadedLanguages = languages
        isLoaded = true
        lock.unlock()
    }


}

struct KidsPolicyDetails: Codable, Hashable {
    let isAdult: Bool
    let genreIds: [Int]
    let overview: String?
}

class TMDBContentFilter: ObservableObject {
    static let shared = TMDBContentFilter()
    static let catalogFiltersDidChangeNotification = Notification.Name("catalogFiltersDidChange")

    /// Metadata completion changes local eligibility, not the user's saved
    /// preferences. Browse can re-filter its retained raw pages without
    /// issuing a new server request or resetting pagination.
    static func postCatalogMetadataDidResolve() {
        NotificationCenter.default.post(
            name: catalogFiltersDidChangeNotification,
            object: nil,
            userInfo: ["metadataOnly": true]
        )
    }

    @Published private(set) var maturityRatingRevision = 0

    private let animeEligibilityLock = NSLock()
    func isResolvingSelectedAudio(for results: [TMDBSearchResult]) -> Bool {
        let animeIDs = Set(results.compactMap { result -> Int? in
            guard Self.isAnimeResult(result),
                  let id = result.animeIdentitySeed?.anilistId,
                  id > 0 else { return nil }
            return id
        })
        let catalogKeys = Set(results.compactMap { result -> String? in
            guard !Self.isAnimeResult(result),
                  result.isMovie || result.isTVShow else { return nil }
            return catalogAudioAvailabilityKey(for: result)
        })
        animeEligibilityLock.lock()
        defer { animeEligibilityLock.unlock() }
        return !animeIDs.isDisjoint(with: animeAudioLoadingIDs)
            || !catalogKeys.isDisjoint(with: catalogAudioLoadingKeys)
    }

    private var animeAgeRatingsByID: [Int: MaturityRating] = [:]
    // MAL-only schedule rows use a negative sourceMediaId, not an AniList ID.
    // Keep their resolved rating by stable schedule-entry ID so they still
    // participate in the All Ages calendar filter.
    private var scheduleAnimeAgeRatingsByEntryID: [String: MaturityRating] = [:]
    // TVMaze episode rows do not carry a TMDB ID. Resolve exact title matches
    // once per show so the Series All Ages filter can still use TMDB ratings.
    private var scheduleSeriesAgeRatingsByEntryID: [String: MaturityRating] = [:]
    private var scheduleSeriesTMDBIDsByTitle: [String: Int] = [:]
    private var animeAgeCheckedIDs: Set<Int> = []
    private var animeAgeLoadingIDs: Set<Int> = []
    private var animeAgeRetryAfterByID: [Int: Date] = [:]
    private var animeAudioEligibleIDs: Set<Int> = []
    private var animeAudioEligibilityLanguages: Set<String> = []
    private var animeAudioCheckedIDs: Set<Int> = []
    private var animeAudioLoadingIDs: Set<Int> = []
    private var animeAudioRetryAfterByID: [Int: Date] = [:]
    private var catalogAudioEligibleKeys: Set<String> = []
    private var catalogAudioCheckedKeys: Set<String> = []
    private var catalogAudioLoadingKeys: Set<String> = []
    private var catalogAudioRetryAfterByKey: [String: Date] = [:]
    @Published private(set) var catalogAudioRevision = 0
    private let runtimeMetadataLock = NSLock()
    private var runtimeMinutesByKey: [String: Int] = [:]
    private var ratingByKey: [String: Double] = [:]
    private var ratingCheckedKeys = Set<String>()
    private var runtimeCheckedKeys = Set<String>()
    private var runtimeLoadingKeys = Set<String>()
    private var productionCompaniesByKey: [String: [String]] = [:]
    private var productionMetadataCheckedKeys = Set<String>()
    private var productionMetadataLoadingKeys = Set<String>()
    private var productionMetadataRetryAfterByKey: [String: Date] = [:]
    /// Pending rows that missed the local two-second completion deadline.
    /// Late background results must not make those same rows reappear.
    private var localMetadataExpiredKeys = Set<String>()

    private var cancellables = Set<AnyCancellable>()

    @Published var filterHorror: Bool {
        didSet {
            ProfileSettingsStore.active.set(filterHorror, forKey: "filterHorror")
            // Re-filter the already loaded catalog snapshot. Reloading the
            // catalog here replaces SwiftUI rows while the user is scrolling,
            // which can reset the scroll position and flash the whole screen.
            NotificationCenter.default.post(
                name: Self.catalogFiltersDidChangeNotification,
                object: nil
            )
        }
    }

    @Published private(set) var isKidsProfileActive: Bool = ProfileManager.shared.isKidsModeActive

    private let horrorGenreIds = [27]

    private static let kidsBlockedGenreIds: Set<Int> = [27, 53, 80, 10752, 9648, 10768]

    private let explicitCatalogTitleDenylist: Set<String> = [
        "overflow"
    ]

    private static let kidsMetadataDenylist: Set<String> = [
        "blood",
        "brutal",
        "cannibal",
        "carnage",
        "decapitation",
        "demonic",
        "disturbing",
        "drug abuse",
        "drug addiction",
        "gore",
        "graphic violence",
        "grisly",
        "gruesome",
        "hard drugs",
        "homicide",
        "horror",
        "massacre",
        "mutilation",
        "prostitution",
        "psychological horror",
        "rape",
        "sadistic",
        "satanic",
        "self harm",
        "serial killer",
        "sexual assault",
        "slasher",
        "snuff",
        "suicide",
        "torture",
        "violent"
    ]
    private static let adultAnimeMetadataDenylist: Set<String> = [
        "adult animation",
        "adult anime",
        "adult cartoon",
        "adult film",
        "adult video",
        "ecchi",
        "ero anime",
        "eroge",
        "erotica",
        "erotic",
        "erotic animation",
        "erotic anime",
        "explicit sex",
        "explicit sexual",
        "female nudity",
        "hentai",
        "mature anime",
        "mild nudity",
        "nudity",
        "ova hentai",
        "pornographic",
        "pornography",
        "r 18",
        "r18",
        "sex comedy",
        "sexual content",
        "sexually explicit",
        "softcore",
        "uncensored"
    ]

    private init() {
        ProfileSettingsStore.active.register(defaults: [
            "catalogHideBelowPG13Movies": true,
            "catalogHideBelowTV14Shows": true,
            "catalogHideBelowPG13Anime": true,
            "catalogHideAllAgesMovies": true,
            "catalogHideAllAgesSeries": true,
            "catalogHideAllAgesAnime": true,
            "catalogHideHentai": true,
            "catalogHideYuri": true,
            "catalogHideYaoi": true,
            "catalogHideAnimeSpecialsAndOVAs": true,
            "catalogHideUnreleasedAnime": true,
            "catalogHideUnreleasedMovies": true,
            "catalogHideUnreleasedTVShows": true,
            "catalogHideUnofficialContent": true,
            "catalogHideUnder20MinuteContent": true
        ])
        self.filterHorror = ProfileSettingsStore.active.bool(forKey: "filterHorror")
        Task { _ = await MyDubListDubFilter.shared.refresh() }
        TMDBMaturityRatingStore.shared.$revision
            .receive(on: DispatchQueue.main)
            .sink { [weak self] revision in
                guard let self, self.isKidsProfileActive else { return }
                self.maturityRatingRevision = revision
                // Kids-profile ratings are resolved asynchronously. Reapply
                // the updated safety filter to the retained catalog snapshot
                // instead of forcing HomeView to reload and replace its rows.
                TMDBContentFilter.postCatalogMetadataDidResolve()
            }
            .store(in: &cancellables)
    }

    func activeProfileDidChange() {
        Task { await MyDubListDubFilter.shared.refresh() }

        let storedFilterHorror = ProfileSettingsStore.active.bool(forKey: "filterHorror")
        if storedFilterHorror != filterHorror {
            if Thread.isMainThread {
                filterHorror = storedFilterHorror
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.filterHorror = storedFilterHorror
                }
            }
        }
        let isKids = ProfileManager.shared.isKidsModeActive
        guard isKids != isKidsProfileActive else { return }
        if Thread.isMainThread {
            isKidsProfileActive = isKids
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.isKidsProfileActive = isKids
            }
        }
    }

    private var kidsModeEnabled: Bool { ProfileManager.shared.isKidsModeActive }

    func prepareMaturityRatings(for results: [TMDBSearchResult]) async {
        await resolveBrowseFilterMetadata(for: results, requiresAnimeAgeRating: true)
    }

    func resolveBrowseFilterMetadata(
        for results: [TMDBSearchResult],
        requiresAnimeAgeRating: Bool = false
    ) async {
        // Browse now uses TMDB/AniList directly. Missing metadata is therefore
        // resolved from the owning provider instead of waiting for server-side
        // metadata_pending markers (which direct provider results never carry).
        let pendingRows = results.filter { $0.id > 0 && ($0.isMovie || $0.isTVShow || Self.isAnimeResult($0)) }
        guard !pendingRows.isEmpty else { return }
        // Once a result misses its local deadline, repeated rendering or
        // duplicate filter calls must not restart its two-second allowance.
        // A later server response with no pending marker will be trusted.
        let productionRows = pendingRows.filter { !$0.bypassesUnofficialProducerFilter }
        let runtimeRows = pendingRows.filter { !Self.isAnimeResult($0) }
        let animeRuntimeRows = pendingRows.filter {
            Self.isAnimeResult($0) && ($0.animeIdentitySeed?.anilistId ?? 0) > 0
        }
        let ageRows = pendingRows
        let hasAnimeAgeRows = ageRows.contains(where: { Self.isAnimeResult($0) })
        let hasAnimeRuntimeRows = !animeRuntimeRows.isEmpty
        let ratingRows = pendingRows.filter { !Self.isAnimeResult($0) }

        // Start each independent metadata family immediately. The UI waits no
        // longer than two seconds; any lookup still unresolved continues in
        // the background and is retried after the metadata-change notification.
        Task { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: Void.self) { group in
                if !productionRows.isEmpty {
                    group.addTask { await self.resolveProductionMetadata(for: productionRows) }
                }
                if !runtimeRows.isEmpty {
                    group.addTask { await self.resolveRuntimeMetadata(for: runtimeRows) }
                }
                if !animeRuntimeRows.isEmpty {
                    group.addTask { await self.resolveAnimeRuntimeMetadata(for: animeRuntimeRows) }
                }
                if !ageRows.isEmpty {
                    let tmdbRows = ageRows.filter { !Self.isAnimeResult($0) }
                    if !tmdbRows.isEmpty {
                        group.addTask {
                            await TMDBMaturityRatingStore.shared.resolve(
                                tmdbRows.map { (isMovie: $0.isMovie, id: $0.id) }
                            )
                        }
                    }
                    let animeRows = ageRows.filter {
                        Self.isAnimeResult($0) && ($0.animeIdentitySeed?.anilistId ?? 0) > 0
                    }
                    if !animeRows.isEmpty {
                        group.addTask {
                            // Taizen exposes a multi-ID GraphQL query. Resolve the
                            // whole page in one request, then use Jikan only for
                            // entries without a usable Taizen classification.
                            let identities = animeRows.compactMap { row -> (TMDBSearchResult, AnimeMediaIdentitySeed)? in
                                guard let identity = row.animeIdentitySeed else { return nil }
                                return (row, identity)
                            }
                            let taizenRatings = (try? await TaizenAnimeAgeRatingService.shared.ratings(
                                anilistIDs: identities.map { $0.1.anilistId }
                            )) ?? [:]
                            for (_, identity) in identities {
                                if let rating = taizenRatings[identity.anilistId], rating != .unknown {
                                    self.storeAnimeAgeRating(rating, for: identity.anilistId)
                                }
                            }

                            let unresolved = identities.filter {
                                taizenRatings[$0.1.anilistId] == nil || taizenRatings[$0.1.anilistId] == .unknown
                            }
                            let malIDs = unresolved.compactMap { $0.1.malId }
                            let jikanRatings = await JikanAnimeAgeRatingService.shared.ratings(malIDs: malIDs)
                            for (row, identity) in unresolved {
                                if let malID = identity.malId,
                                   let rating = jikanRatings[malID], rating != .unknown {
                                    self.storeAnimeAgeRating(rating, for: identity.anilistId)
                                }
                            }

                            let stillUnresolved = unresolved.filter { row, identity in
                                guard let malID = identity.malId else { return true }
                                return jikanRatings[malID] == nil || jikanRatings[malID] == .unknown
                            }
                            if !stillUnresolved.isEmpty {
                                await TMDBMaturityRatingStore.shared.resolve(
                                    stillUnresolved.map { (isMovie: $0.0.isMovie, id: $0.0.id) }
                                )
                                for (row, identity) in stillUnresolved {
                                    if let rating = TMDBMaturityRatingStore.shared.rating(
                                        isMovie: row.isMovie,
                                        id: row.id
                                    ), rating != .unknown {
                                        self.storeAnimeAgeRating(rating, for: identity.anilistId)
                                    }
                                }
                            }
                        }
                    }
                }
                if !ratingRows.isEmpty {
                    group.addTask { await self.resolveRatingMetadata(for: ratingRows) }
                }
                for await _ in group {}
            }
            if hasAnimeAgeRows || hasAnimeRuntimeRows {
                // Publish one metadata-only refresh after all anime age/runtime
                // lookups have settled, rather than one reload per title/provider.
                Self.postCatalogMetadataDidResolve()
            }
        }

        let hasUnresolvedAnimeEligibilityMetadata = requiresAnimeAgeRating && pendingRows.contains { result in
            guard Self.isAnimeResult(result) else { return false }
            let ageMissing = cachedAnimeAgeRating(for: result).map { $0 == .unknown } ?? true
            let runtimeMissing = cachedRuntimeMinutes(for: Self.runtimeCacheKey(for: result)) == nil
            return ageMissing || runtimeMissing
        }
        if hasUnresolvedAnimeEligibilityMetadata {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        // Freeze eligibility at the two-second deadline only when required
        // anime age/runtime metadata was missing. Cached pages skip the fixed
        // wait entirely; unresolved rows remain excluded until a fresh response.
        let expiredKeys = pendingRows
            .filter { !shouldIncludeServerPendingMetadata($0, allowUnresolved: false) }
            .map { Self.runtimeCacheKey(for: $0) }
        runtimeMetadataLock.lock()
        localMetadataExpiredKeys.formUnion(expiredKeys)
        runtimeMetadataLock.unlock()
    }

    func filterSearchResultsResolvingRatings(
        _ results: [TMDBSearchResult],
        allowUpcomingContent: Bool = false
    ) async -> [TMDBSearchResult] {
        await resolveBrowseFilterMetadata(for: results, requiresAnimeAgeRating: true)
        return results.filter { shouldIncludeCatalogResult($0, allowUpcomingContent: allowUpcomingContent) }
    }

    func filterFastAnimeSearchResultsResolvingRatings(_ results: [TMDBSearchResult]) async -> [TMDBSearchResult] {
        results
    }

    func filterContinueWatchingResolvingRatings(
        _ items: [ContinueWatchingItem]
    ) async -> [ContinueWatchingItem] {
        // Local watch-state rows are not a catalogue source. Do not run a
        // second local age/Kids heuristic against metadata supplied by server.
        items
    }

    func filterSearchResults(
        _ results: [TMDBSearchResult],
        allowUpcomingContent: Bool = false,
        resolveMetadataInBackground: Bool = true,
        allowUnresolvedOptionalMetadata: Bool = false
    ) -> [TMDBSearchResult] {
        // The server owns language and primary catalogue eligibility. Start
        // the device-side fallback for explicitly pending metadata, then keep
        // unresolved rows out until the local check actually completes.
        if resolveMetadataInBackground {
            Task { [weak self] in
                guard let self else { return }
                await self.resolveBrowseFilterMetadata(for: results)
            }
        }
        return results.filter {
            shouldIncludeCatalogResult(
                $0,
                allowUpcomingContent: allowUpcomingContent,
                allowUnresolvedOptionalMetadata: allowUnresolvedOptionalMetadata
            )
        }
    }

    func filterAnimeBrowseResultsResolvingRatings(
        _ results: [TMDBSearchResult],
        allowUpcomingContent: Bool = false,
        ageRatingRawValue: String? = nil
    ) async -> [TMDBSearchResult] {
        await resolveBrowseFilterMetadata(for: results, requiresAnimeAgeRating: true)
        return filterAnimeBrowseResults(
            results,
            allowUpcomingContent: allowUpcomingContent,
            ageRatingRawValue: ageRatingRawValue
        )
    }

    func filterAnimeBrowseResults(
        _ results: [TMDBSearchResult],
        allowUpcomingContent: Bool = false,
        ageRatingRawValue: String? = nil
    ) -> [TMDBSearchResult] {
        let defaults = ProfileSettingsStore.active
        let selectedAge = BrowseAgeRating(rawValue: ageRatingRawValue ?? "all") ?? .all

        return results.filter { result in
            guard Self.isAnimeResult(result) else { return true }
            guard !shouldExcludeAnimeSpecialOrOVA(result, defaults: defaults),
                  shouldIncludeAnimeCategoryFilters(result) else { return false }

            let suppliedAgeRating = result.ageRating.map {
                MaturityRating.ratingForFiltering(certification: $0)
            }
            let resolvedAgeRating = suppliedAgeRating.flatMap { $0 == .unknown ? nil : $0 }
                ?? cachedAnimeAgeRating(for: result)
            // Anime with an unknown age rating or an All-Ages/child rating is
            // not eligible for this catalogue. Resolve the rating first; do
            // not silently treat missing metadata as an acceptable rating.
            guard let rating = resolvedAgeRating,
                  rating != .unknown,
                  rating >= .teen else { return false }
            if defaults.bool(forKey: "catalogHideAllAgesAnime") && rating == .general { return false }
            if defaults.bool(forKey: "catalogHideBelowPG13Anime") && rating < .teen { return false }
            if !selectedAge.includes(rating, hasExplicitContent: result.adult == true) { return false }

            // Anime runtime comes from the main AniList season record,
            // not TMDB's series average or special/OVA episode totals.
            let runtimeKey = Self.runtimeCacheKey(for: result)
            guard let mainSeasonEpisodeRuntime = cachedRuntimeMinutes(for: runtimeKey),
                  mainSeasonEpisodeRuntime >= 20 else { return false }
            if !shouldIncludeUnofficialProduction(
                title: result.displayTitle,
                overview: result.overview,
                result: result,
                allowUnresolvedMetadata: true
            ) { return false }
            if Self.shouldHideForReleaseDate(
                result,
                defaults: defaults,
                allowUpcomingContent: allowUpcomingContent
            ) { return false }
            if !shouldIncludeContent(genreIds: result.genreIds) { return false }
            if kidsModeEnabled && !shouldIncludeForKids(
                title: result.displayTitle,
                overview: result.overview,
                isMovie: result.isMovie,
                tmdbID: result.id,
                animeResult: result
            ) { return false }
            return true
        }
    }

    func filterFastAnimeSearchResults(_ results: [TMDBSearchResult]) -> [TMDBSearchResult] {
        // No local media classification or post-filtering of server results.
        results
    }

    /// Apply only the eligibility checks that TMDB's discover endpoint cannot
    /// express. Genre, year, origin country, rating, runtime and certification
    /// are sent to TMDB in the Browse request and must not be reimplemented here.
    /// Synopsis and a verified production record require detail metadata, so
    /// those are resolved locally and unknown values fail closed.
    func filterBrowseUnsupportedMetadata(_ results: [TMDBSearchResult]) async -> [TMDBSearchResult] {
        let tmdbRows = results.filter { $0.id > 0 && ($0.isMovie || $0.isTVShow) }
        await resolveProductionMetadata(for: tmdbRows)

        return results.filter { result in
            guard result.isMovie || result.isTVShow else { return true }
            guard let overview = result.overview?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !overview.isEmpty else { return false }

            let key = Self.runtimeCacheKey(for: result)
            runtimeMetadataLock.lock()
            let checked = productionMetadataCheckedKeys.contains(key)
                || result.productionMetadataChecked == true
            let cachedNames = productionCompaniesByKey[key] ?? []
            runtimeMetadataLock.unlock()

            let suppliedNames = [
                result.productionCompanies ?? [],
                result.productionNetworks ?? [],
                result.productionCreators ?? [],
                result.productionStudios ?? []
            ].flatMap { $0 }
            let names = suppliedNames.isEmpty ? cachedNames : suppliedNames
            guard checked, !names.isEmpty else { return false }

            guard !Self.isUnofficialCreatorContent(
                title: result.displayTitle,
                overview: overview,
                productionCompanies: names
            ) else { return false }
            return true
        }
    }

    func filterMovies(_ movies: [TMDBMovie]) -> [TMDBMovie] {
        // All movie eligibility is decided by Eclipse Server Catalogue.
        movies
    }

    func filterTVShows(_ tvShows: [TMDBTVShow]) -> [TMDBTVShow] {
        // All TV eligibility is decided by Eclipse Server Catalogue.
        tvShows
    }

    private func shouldExcludeAnimeSpecialOrOVA(
        _ result: TMDBSearchResult,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard Self.isAnimeResult(result) else { return false }
        return AnimeSpecialFormatPolicy.shouldExclude(
            format: result.animeIdentitySeed?.format,
            enabled: defaults.bool(forKey: "catalogHideAnimeSpecialsAndOVAs")
        )
    }

    private func shouldIncludeSelectedAnimeDub(
        _ result: TMDBSearchResult,
        allowUnresolvedOptionalMetadata: Bool = false
    ) -> Bool {
        // Every anime result must have an exact MyDubList English OR Spanish
        // title match. Aniweeb is never part of catalogue eligibility.
        _ = allowUnresolvedOptionalMetadata
        return MyDubListDubFilter.shared.shouldInclude(result)
    }

    private func shouldIncludeServerPendingMetadata(
        _ result: TMDBSearchResult,
        allowUnresolved: Bool
    ) -> Bool {
        // Apply the strict MyDubList title gate to every anime source, including
        // legacy verified rows. Aniweeb never participates in eligibility.
        if Self.isAnimeResult(result), !MyDubListDubFilter.shared.shouldInclude(result) {
            return false
        }
        // Live movie/TV browse results are fetched directly from TMDB and
        // fully filtered by browseUpcomingFromTMDB before they reach this
        // shared result pipeline. They intentionally have no server-catalogue
        // verification flag. Reject explicit unverified legacy server rows,
        // but accept native TMDB rows with no pending metadata marker.
        if result.serverCatalogueVerified == false { return false }
        if result.serverCatalogueVerified == nil {
            // Only native TMDB rows may use the direct-browse path. A legacy
            // provider row without explicit server verification must not slip
            // through merely because its pending-metadata array is empty.
            guard result.catalogSource == nil else { return false }
        }
        guard !CatalogServerPendingMetadataPolicy.containsUnsupportedFields(result.metadataPending) else {
            return false
        }
        let pending = CatalogServerPendingMetadataPolicy.fields(result.metadataPending)
        guard !pending.isEmpty else {
            // A fresh server-approved row has completed its pending checks;
            // clear its old local deadline so a future, newly marked response
            // can receive a new bounded completion attempt.
            let completedKey = Self.runtimeCacheKey(for: result)
            runtimeMetadataLock.lock()
            localMetadataExpiredKeys.remove(completedKey)
            runtimeMetadataLock.unlock()
            return true
        }

        let key = Self.runtimeCacheKey(for: result)
        runtimeMetadataLock.lock()
        let missedLocalDeadline = localMetadataExpiredKeys.contains(key)
        runtimeMetadataLock.unlock()
        guard CatalogServerPendingMetadataPolicy.shouldInclude(
            fields: pending,
            deadlineExpired: missedLocalDeadline
        ) else { return false }

        let defaults = ProfileSettingsStore.active
        let isAnime = Self.isAnimeResult(result)

        if pending.contains("production"), !result.bypassesUnofficialProducerFilter {
            let serverCompanies = [
                result.productionCompanies ?? [],
                result.productionNetworks ?? [],
                result.productionCreators ?? [],
                result.productionStudios ?? []
            ].flatMap { $0 }
            runtimeMetadataLock.lock()
            let locallyChecked = productionMetadataCheckedKeys.contains(key)
            let localCompanies = productionCompaniesByKey[key] ?? []
            runtimeMetadataLock.unlock()
            let companies = serverCompanies.isEmpty ? localCompanies : serverCompanies
            let metadataChecked = result.productionMetadataChecked == true || locallyChecked
            // A completed lookup without a verified producer record is still
            // unresolved and therefore fails closed after the 2-second budget.
            guard metadataChecked, !companies.isEmpty else { return false }
            if defaults.bool(forKey: "catalogHideUnofficialContent"),
               !result.bypassesUnofficialProducerFilter,
               Self.isUnofficialCreatorContent(
                    title: result.displayTitle,
                    overview: result.overview,
                    productionCompanies: companies
               ) { return false }
        }

        if pending.contains("runtime") {
            // A server marker requires a completed runtime lookup even if the
            // user changes the runtime toggle while the Browse response is in
            // flight. Apply the threshold only when that preference is active.
            let runtime = result.runtimeMinMinutes
                ?? result.runtimeMinutes
                ?? cachedRuntimeMinutes(for: key)
            guard let runtime, runtime > 0 else { return false }
            if defaults.bool(forKey: "catalogHideUnder20MinuteContent"),
               !CatalogRuntimeFilterPolicy.shouldInclude(runtimeMinutes: runtime) { return false }
        }

        if pending.contains("ageRating") {
            let hideAllAge = isAnime
                ? defaults.bool(forKey: "catalogHideAllAgesAnime")
                : defaults.bool(forKey: result.isMovie ? "catalogHideAllAgesMovies" : "catalogHideAllAgesSeries")
            let hideBelowAge = isAnime
                ? defaults.bool(forKey: "catalogHideBelowPG13Anime")
                : Self.ageFilterEnabled(
                    result.isMovie ? "catalogHideBelowPG13Movies" : "catalogHideBelowTV14Shows",
                    defaults: defaults
                )
            let rawRating = result.ageRating.map { MaturityRating.ratingForFiltering(certification: $0) }
            let cachedRating: MaturityRating? = isAnime
                ? cachedAnimeAgeRating(for: result)
                : TMDBMaturityRatingStore.shared.rating(isMovie: result.isMovie, id: result.id)
            guard let rating = rawRating.flatMap({ $0 == .unknown ? nil : $0 }) ?? cachedRating,
                  rating != .unknown else { return false }
            if hideAllAge && rating == .general { return false }
            if hideBelowAge && rating < (isAnime ? .teen : (result.isMovie ? .teen : .age14)) {
                return false
            }
            // Mirror the selected Browse age ceiling when the server explicitly
            // marks age metadata pending. Legacy safety toggles above remain an
            // additional minimum-age floor, exactly as they are on the server.
            let mediaTypeKey = isAnime ? "anime" : (result.isMovie ? "movie" : "series")
            let storedBrowseAge = BrowseFilterPreferences.load(
                profile: ProfileManager.shared.activeProfileID
            )?.configurationsByMediaType[mediaTypeKey]?.ageRatingRawValue
            let selectedBrowseAge = BrowseAgeRating(rawValue: storedBrowseAge ?? "") ?? .all
            guard BrowsePendingAgeRatingPolicy.shouldInclude(
                rating: rating,
                isAdult: result.adult == true,
                selected: selectedBrowseAge
            ) else { return false }
        }

        if pending.contains("rating") {
            guard let minimum = result.minimumVoteAverage else { return false }
            runtimeMetadataLock.lock()
            let cachedRating = ratingByKey[key]
            runtimeMetadataLock.unlock()
            guard let rating = cachedRating ?? result.voteAverage else { return false }
            if rating < minimum { return false }
        }

        // The parameter remains for source compatibility, but unresolved
        // metadata is never permitted to pass the final Browse eligibility gate.
        _ = allowUnresolved
        return true
    }

    private func shouldIncludeCatalogResult(
        _ result: TMDBSearchResult,
        allowUpcomingContent: Bool = false,
        allowUnresolvedOptionalMetadata: Bool = false
    ) -> Bool {
        // Enforce the title-level MyDubList gate for every anime row,
        // including legacy cached rows, before any optional metadata checks.
        if Self.isAnimeResult(result), !MyDubListDubFilter.shared.shouldInclude(result) {
            return false
        }
        // Only explicitly pending optional metadata may be rechecked locally.
        if result.isServerCatalogueVerified {
            return shouldIncludeServerPendingMetadata(
                result,
                allowUnresolved: allowUnresolvedOptionalMetadata
            )
        }
        guard result.catalogSource != .soloLatino else { return false }
        guard !shouldExcludeAnimeSpecialOrOVA(result) else { return false }
        if Self.isAnimeResult(result), !shouldIncludeSelectedAnimeDub(
            result,
            allowUnresolvedOptionalMetadata: allowUnresolvedOptionalMetadata
        ) { return false }
        // Unknown synopsis/production is never eligible. Direct TMDB rows
        // resolve these fields locally; a failed provider lookup remains excluded.
        guard let overview = result.overview?.trimmingCharacters(in: .whitespacesAndNewlines),
              !overview.isEmpty else { return false }
        let metadataKey = Self.runtimeCacheKey(for: result)
        runtimeMetadataLock.lock()
        let productionWasChecked = productionMetadataCheckedKeys.contains(metadataKey)
            || result.productionMetadataChecked == true
        let productionNames = {
            let cached = productionCompaniesByKey[metadataKey] ?? []
            let supplied = [
                result.productionCompanies ?? [],
                result.productionNetworks ?? [],
                result.productionCreators ?? [],
                result.productionStudios ?? []
            ].flatMap { $0 }
            return supplied.isEmpty ? cached : supplied
        }()
        runtimeMetadataLock.unlock()
        if !result.bypassesUnofficialProducerFilter {
            guard productionWasChecked, !productionNames.isEmpty else { return false }
            if ProfileSettingsStore.active.bool(forKey: "catalogHideUnofficialContent"),
               Self.isUnofficialCreatorContent(
                   title: result.displayTitle,
                   overview: overview,
                   productionCompanies: productionNames
               ) { return false }
        }
        guard result.adult != true else { return false }
        if Self.isAnimeResult(result), !shouldIncludeAnimeCategoryFilters(result) { return false }
        // Ratings are required metadata, not an optional filter. Unknown age
        // certifications and scores must not leak into Browse.
        if Self.isAnimeResult(result) {
            guard let age = cachedAnimeAgeRating(for: result), age != .unknown else { return false }
        } else {
            let suppliedAge = result.ageRating.map { MaturityRating.ratingForFiltering(certification: $0) }
            guard let age = suppliedAge.flatMap({ $0 == .unknown ? nil : $0 })
                    ?? TMDBMaturityRatingStore.shared.rating(isMovie: result.isMovie, id: result.id),
                  age != .unknown else { return false }
        }
        let cachedScore: Double? = {
            runtimeMetadataLock.lock()
            defer { runtimeMetadataLock.unlock() }
            return ratingByKey[metadataKey]
        }()
        guard let score = cachedScore ?? result.voteAverage, score >= 6 else { return false }
        if ProfileSettingsStore.active.bool(forKey: "catalogHideUnder20MinuteContent") {
            guard let runtime = result.runtimeMinMinutes ?? result.runtimeMinutes
                    ?? cachedRuntimeMinutes(for: metadataKey),
                  CatalogRuntimeFilterPolicy.shouldInclude(runtimeMinutes: runtime) else { return false }
        }
        guard shouldIncludeForConfiguredAgeAndAudio(
            result,
            allowUpcomingContent: allowUpcomingContent,
            allowUnresolvedOptionalMetadata: allowUnresolvedOptionalMetadata
        ) else { return false }
        guard shouldIncludeCatalogTitle(result.displayTitle) else { return false }
        guard shouldIncludeForKids(
            title: result.displayTitle,
            overview: result.overview,
            isMovie: result.isMovie,
            tmdbID: result.id,
            animeResult: result
        ) else { return false }

        if kidsModeEnabled, Self.hasExplicitAnimeMetadata(result) { return false }

        if kidsModeEnabled,
           !Self.carriesFullKidsPolicySignals(result),
           TMDBMaturityRatingStore.shared.kidsDetailPolicyAllows(
            isMovie: result.isMovie,
            id: result.id
           ) == false {
            return false
        }
        return shouldIncludeContent(genreIds: result.genreIds)
    }

    private func shouldIncludeForKids(
        title: String,
        overview: String?,
        isMovie: Bool,
        tmdbID: Int,
        animeResult: TMDBSearchResult? = nil
    ) -> Bool {
        guard kidsModeEnabled else { return true }
        if let animeResult, Self.isAnimeResult(animeResult) {
            guard let anilistID = animeResult.animeIdentitySeed?.anilistId else { return false }
            animeEligibilityLock.lock()
            let animeRating = animeAgeRatingsByID[anilistID]
            animeEligibilityLock.unlock()
            guard let animeRating, !animeRating.isBlockedForKids else { return false }
        } else {
            guard TMDBMaturityRatingStore.shared.isAllowedForKids(isMovie: isMovie, id: tmdbID) else {
                return false
            }
        }
        let metadataText = [title, overview ?? ""].joined(separator: " ")
        if Self.containsBlockedCatalogText(metadataText, blockedTerms: Self.kidsMetadataDenylist) {
            return false
        }
        return !MaturityRating.containsMatureText(metadataText)
    }

    static func kidsDetailPolicyAllows(
        title: String,
        isAdult: Bool,
        genreIds: [Int],
        overview: String?
    ) -> Bool {
        if isAdult { return false }
        if genreIds.contains(where: kidsBlockedGenreIds.contains) { return false }
        return kidsTextHeuristicsAllow(title: title, overview: overview)
    }

    static func carriesFullKidsPolicySignals(_ result: TMDBSearchResult) -> Bool {
        result.adult != nil && result.genreIds != nil && result.overview != nil
    }

    static func kidsTextHeuristicsAllow(title: String, overview: String? = nil) -> Bool {
        let metadataText = [title, overview ?? ""].joined(separator: " ")
        if containsBlockedCatalogText(metadataText, blockedTerms: kidsMetadataDenylist) {
            return false
        }
        if containsBlockedCatalogText(metadataText, blockedTerms: adultAnimeMetadataDenylist) {
            return false
        }
        return !MaturityRating.containsMatureText(metadataText)
    }

    func kidsPolicyAllowsPlayback(
        isMovie: Bool,
        id: Int,
        title: String,
        persistedDetails: KidsPolicyDetails? = nil
    ) async -> Bool {
        guard kidsModeEnabled else { return true }
        await TMDBMaturityRatingStore.shared.resolve([(isMovie: isMovie, id: id)])
        guard TMDBMaturityRatingStore.shared.isAllowedForKids(isMovie: isMovie, id: id) else {
            return false
        }
        guard Self.kidsTextHeuristicsAllow(title: title) else { return false }

        var hasCompleteAllowedPolicy = false
        if let persistedDetails {
            guard Self.kidsDetailPolicyAllows(
                title: title,
                isAdult: persistedDetails.isAdult,
                genreIds: persistedDetails.genreIds,
                overview: persistedDetails.overview
            ) else { return false }
            hasCompleteAllowedPolicy = true
        }
        if let storedPolicy = TMDBMaturityRatingStore.shared.kidsDetailPolicyAllows(
            isMovie: isMovie,
            id: id
        ) {
            guard storedPolicy else { return false }
            hasCompleteAllowedPolicy = true
        }
        if hasCompleteAllowedPolicy { return true }

        let overview: String?
        let genreIds: [Int]
        let isAdult: Bool
        do {
            if isMovie {
                let detail = try await TMDBService.shared.getMovieDetails(id: id)
                overview = detail.overview
                genreIds = detail.genres.map(\.id)
                isAdult = detail.adult
            } else {
                let detail = try await TMDBService.shared.getTVShowDetails(id: id)
                overview = detail.overview
                genreIds = detail.genres.map(\.id)
                isAdult = detail.adult
            }
        } catch {

            if let persistedDetails {
                return Self.kidsDetailPolicyAllows(
                    title: title,
                    isAdult: persistedDetails.isAdult,
                    genreIds: persistedDetails.genreIds,
                    overview: persistedDetails.overview
                )
            }

            if let allowed = TMDBMaturityRatingStore.shared.kidsDetailPolicyAllows(isMovie: isMovie, id: id) {
                return allowed
            }

            if TMDBMaturityRatingStore.shared.rating(isMovie: isMovie, id: id) == .unknown {
                Logger.shared.log(
                    "Kids gate denied \(isMovie ? "movie" : "tv") \(id): unclassified with no stored policy and no details: \(error.localizedDescription)",
                    type: "Player"
                )
                return false
            }
            Logger.shared.log(
                "Kids gate could not fetch details for \(isMovie ? "movie" : "tv") \(id); the resolved certification stands: \(error.localizedDescription)",
                type: "Player"
            )
            return true
        }

        return Self.kidsDetailPolicyAllows(
            title: title,
            isAdult: isAdult,
            genreIds: genreIds,
            overview: overview
        )
    }

    private func shouldIncludeFastAnimeResult(_ result: TMDBSearchResult) -> Bool {
        result.isServerCatalogueVerified || !Self.hasExplicitAnimeMetadata(result)
    }

    static func hasExplicitAnimeMetadata(_ result: TMDBSearchResult) -> Bool {
        let metadataText = [result.displayTitle, result.overview ?? ""].joined(separator: " ")
        return containsBlockedCatalogText(metadataText, blockedTerms: adultAnimeMetadataDenylist)
    }

    private func storeAnimeAgeRating(_ rating: MaturityRating, for id: Int) {
        animeEligibilityLock.lock()
        animeAgeRatingsByID[id] = rating
        animeAgeLoadingIDs.remove(id)
        animeAgeRetryAfterByID.removeValue(forKey: id)
        animeAgeCheckedIDs.insert(id)
        animeEligibilityLock.unlock()
    }

    private func catalogAudioAvailabilityKey(for result: TMDBSearchResult) -> String {
        "\(result.isMovie ? "movie" : "tv")-\(result.id)"
    }

    private func hasVerifiedCatalogAudio(for result: TMDBSearchResult) -> Bool {
        let key = catalogAudioAvailabilityKey(for: result)
        animeEligibilityLock.lock()
        defer { animeEligibilityLock.unlock() }
        return catalogAudioEligibleKeys.contains(key)
    }

    private func hasResolvedCatalogAudio(for result: TMDBSearchResult) -> Bool {
        let key = catalogAudioAvailabilityKey(for: result)
        animeEligibilityLock.lock()
        defer { animeEligibilityLock.unlock() }
        return catalogAudioCheckedKeys.contains(key)
    }

    private func scheduleCatalogAudioAvailabilityResolutionIfNeeded(for results: [TMDBSearchResult]) {
        // Audio-language verification is server-owned; do not start client lookups.
    }

    /// Resolve non-anime native/dub audio eligibility before Browse publishes
    /// its filtered page. The normal catalogue path can schedule this work in
    /// the background, but Browse/Search use a cache-only predicate to avoid
    /// repeated task creation during SwiftUI redraws; without this awaited path,
    /// every non-native-language movie/TV result was rejected before its dub
    /// availability could ever be checked.
    private func resolveCatalogAudioAvailability(for results: [TMDBSearchResult]) async {
        // Native/dub language checks and their provider lookups belong to the server.
    }

    private func catalogAudioMatch(
        for result: TMDBSearchResult,
        selectedLanguages: Set<String>
    ) async -> Bool? {
        let originalLanguage: String?
        if let language = result.originalLanguage, !language.isEmpty {
            originalLanguage = language
        } else {
            // Search/discover summaries occasionally omit original_language.
            // Fetch the canonical detail once rather than treating an unknown
            // language as proof that no selected-language audio exists.
            do {
                if result.isMovie {
                    let details = try await TMDBService.shared.getMovieDetails(id: result.id)
                    originalLanguage = details.originalLanguage
                } else {
                    let details = try await TMDBService.shared.getTVShowDetails(id: result.id)
                    originalLanguage = details.originalLanguage
                }
            } catch {
                return nil
            }
        }
        return ScheduleAudioLanguagePolicy.hasNativeLanguageMatch(
            originalLanguage: originalLanguage,
            selectedLanguages: selectedLanguages
        )
    }

    private func storeAnimeAudioEligibility(
        _ isEligible: Bool,
        for id: Int,
        selectedLanguages: Set<String>
    ) {
        animeEligibilityLock.lock()
        defer { animeEligibilityLock.unlock() }
        guard animeAudioEligibilityLanguages == selectedLanguages else { return }
        animeAudioLoadingIDs.remove(id)
        animeAudioRetryAfterByID.removeValue(forKey: id)
        animeAudioCheckedIDs.insert(id)
        if isEligible {
            animeAudioEligibleIDs.insert(id)
        } else {
            animeAudioEligibleIDs.remove(id)
        }
    }

    private func cachedAnimeAgeRating(for result: TMDBSearchResult) -> MaturityRating? {
        guard let anilistID = result.animeIdentitySeed?.anilistId, anilistID != 0 else { return nil }
        animeEligibilityLock.lock()
        defer { animeEligibilityLock.unlock() }
        return animeAgeRatingsByID[anilistID]
    }

    private func shouldIncludeAnimeAgeRating(
        _ result: TMDBSearchResult,
        defaults: UserDefaults = .standard
    ) -> Bool {
        let hideBelowPG13 = defaults.bool(forKey: "catalogHideBelowPG13Anime")
        let hideAllAges = defaults.bool(forKey: "catalogHideAllAgesAnime")
        guard hideBelowPG13 || hideAllAges else { return true }
        // Anime uses its own AniList/Taizen age classification, never TMDB.
        guard let rating = cachedAnimeAgeRating(for: result), rating != .unknown else {
            // The existing minimum-age filter fails closed for missing ratings.
            return !hideBelowPG13
        }
        if hideAllAges && rating == .general { return false }
        return !hideBelowPG13 || rating >= .teen
    }

    private func shouldIncludeTMDBAgeRating(isMovie: Bool, id: Int, enabled: Bool) -> Bool {
        let hideAllAges = ProfileSettingsStore.active.bool(
            forKey: isMovie ? "catalogHideAllAgesMovies" : "catalogHideAllAgesSeries"
        )
        guard enabled || hideAllAges else { return true }
        let rating = TMDBMaturityRatingStore.shared.rating(isMovie: isMovie, id: id)
        let minimum = enabled ? (isMovie ? MaturityRating.teen : .age14) : nil
        return CatalogAgeRatingFilterPolicy.shouldInclude(
            rating: rating,
            minimum: minimum,
            hideAllAges: hideAllAges
        )
    }

    private static func runtimeCacheKey(for result: TMDBSearchResult) -> String {
        "\(result.isMovie ? "movie" : "tv")-\(result.id)"
    }
    private func shouldIncludeUnofficialProduction(
        title: String,
        overview: String?,
        result: TMDBSearchResult,
        allowUnresolvedMetadata: Bool = false
    ) -> Bool {
        guard ProfileSettingsStore.active.bool(forKey: "catalogHideUnofficialContent") else { return true }
        if Self.isUnofficialCreatorContent(title: title, overview: overview) { return false }

        let suppliedCompanies = result.productionStudios ?? []
        if !suppliedCompanies.isEmpty {
            return !Self.isUnofficialCreatorContent(
                title: title,
                overview: overview,
                productionCompanies: suppliedCompanies
            )
        }
        let key = Self.runtimeCacheKey(for: result)
        runtimeMetadataLock.lock()
        let isChecked = productionMetadataCheckedKeys.contains(key)
        let companyNames = productionCompaniesByKey[key] ?? []
        runtimeMetadataLock.unlock()

        // Unknown producer metadata remains eligible while AniList/Jikan
        // enrichment is pending; explicit fan-made titles are rejected above.
        guard isChecked else { return allowUnresolvedMetadata }
        return !Self.isUnofficialCreatorContent(
            title: title,
            overview: overview,
            productionCompanies: companyNames
        )
    }

    private static func fetchTMDBProductionNames(for result: TMDBSearchResult) async throws -> [String] {
        if result.isMovie {
            let detail = try await TMDBService.shared.getMovieDetails(id: result.id)
            return detail.productionCompanies?.map(\.name) ?? []
        }
        let detail = try await TMDBService.shared.getTVShowDetails(id: result.id)
        return (detail.productionCompanies ?? []).map(\.name)
            + (detail.networks ?? []).map(\.name)
            + (detail.createdBy ?? []).map(\.name)
    }

    private static func fetchAniListStudioNames(for result: TMDBSearchResult) async -> [String]? {
        guard Self.isAnimeResult(result),
              let anilistID = result.animeIdentitySeed?.anilistId else { return nil }
        return await AniListService.shared.fetchAnimeStudioNames(anilistID: anilistID)
    }

    /// Combine independent production sources concurrently. Anime studio data
    /// falls back from AniList to Jikan/MyAnimeList, so a temporary failure in
    /// one catalogue does not silently mark the title as fully checked.
    private static func fetchProductionMetadata(for result: TMDBSearchResult) async throws -> (names: [String], complete: Bool) {
        async let aniListNamesTask = Self.fetchAniListStudioNames(for: result)
        var names: [String] = []
        if !Self.isAnimeResult(result) {
            names = try await Self.fetchTMDBProductionNames(for: result)
        }
        var animeStudioMetadataResolved = false

        if let studios = await aniListNamesTask, !studios.isEmpty {
            names.append(contentsOf: studios)
            animeStudioMetadataResolved = true
        } else if Self.isAnimeResult(result),
                  let malID = result.animeIdentitySeed?.malId,
                  malID > 0,
                  let studios = await JikanAnimeAgeRatingService.shared.studioNames(malID: malID),
                  !studios.isEmpty {
            names.append(contentsOf: studios)
            animeStudioMetadataResolved = true
        }

        let complete = !Self.isAnimeResult(result) || animeStudioMetadataResolved
        return (Array(Set(names)).sorted(), complete)
    }

    private func resolveProductionMetadata(for results: [TMDBSearchResult]) async {
        let candidates = results.filter { result in
            if Self.isAnimeResult(result) { return result.animeIdentitySeed != nil }
            return result.id > 0 && (result.isMovie || result.isTVShow)
        }
        var pending: [TMDBSearchResult] = []
        runtimeMetadataLock.lock()
        for result in candidates {
            let key = Self.runtimeCacheKey(for: result)
            if productionMetadataCheckedKeys.contains(key) || productionMetadataLoadingKeys.contains(key) {
                continue
            }
            if let retryAfter = productionMetadataRetryAfterByKey[key], retryAfter > Date() {
                continue
            }
            productionMetadataLoadingKeys.insert(key)
            pending.append(result)
        }
        runtimeMetadataLock.unlock()
        guard !pending.isEmpty else { return }

        await withTaskGroup(of: (String, [String]?, Bool).self) { group in
            var iterator = pending.makeIterator()
            for _ in 0..<min(6, pending.count) {
                guard let result = iterator.next() else { continue }
                group.addTask {
                    let key = Self.runtimeCacheKey(for: result)
                    do {
                        let metadata = try await Self.fetchProductionMetadata(for: result)
                        return (key, metadata.names, metadata.complete)
                    } catch {
                        return (key, nil, false)
                    }
                }
            }

            var didResolveAny = false
            while let (key, names, succeeded) = await group.next() {
                runtimeMetadataLock.lock()
                productionMetadataLoadingKeys.remove(key)
                if succeeded, let names {
                    productionCompaniesByKey[key] = names
                    productionMetadataCheckedKeys.insert(key)
                    productionMetadataRetryAfterByKey.removeValue(forKey: key)
                    didResolveAny = true
                } else {
                    productionMetadataRetryAfterByKey[key] = Date().addingTimeInterval(5 * 60)
                }
                runtimeMetadataLock.unlock()

                if let result = iterator.next() {
                    group.addTask {
                        let nextKey = Self.runtimeCacheKey(for: result)
                        do {
                            let metadata = try await Self.fetchProductionMetadata(for: result)
                            return (nextKey, metadata.names, metadata.complete)
                        } catch {
                            return (nextKey, nil, false)
                        }
                    }
                }
            }
            if didResolveAny {
                TMDBContentFilter.postCatalogMetadataDidResolve()
            }
        }
    }


    private func cachedRuntimeMinutes(for key: String) -> Int? {
        runtimeMetadataLock.lock()
        defer { runtimeMetadataLock.unlock() }
        return runtimeMinutesByKey[key]
    }

    private func resolveAnimeRuntimeMetadata(for results: [TMDBSearchResult]) async {
        let candidates = results.filter { Self.isAnimeResult($0) && ($0.animeIdentitySeed?.anilistId ?? 0) > 0 }
        var pending: [(result: TMDBSearchResult, key: String, anilistID: Int)] = []
        runtimeMetadataLock.lock()
        for result in candidates {
            let key = Self.runtimeCacheKey(for: result)
            guard !runtimeCheckedKeys.contains(key), !runtimeLoadingKeys.contains(key),
                  let anilistID = result.animeIdentitySeed?.anilistId else { continue }
            runtimeLoadingKeys.insert(key)
            pending.append((result, key, anilistID))
        }
        runtimeMetadataLock.unlock()
        guard !pending.isEmpty else { return }

        // AniList accepts aliased Media lookups in one GraphQL operation. Runtime
        // is a strict eligibility gate, so batching preserves the exact same
        // per-title values while avoiding six concurrent round trips per page.
        if let runtimes = try? await AniListService.shared.fetchAnimeRuntimeMinutes(
            anilistIDs: pending.map(\.anilistID)
        ) {
            runtimeMetadataLock.lock()
            for item in pending {
                runtimeLoadingKeys.remove(item.key)
                runtimeCheckedKeys.insert(item.key)
                if let runtime = runtimes[item.anilistID], runtime > 0 {
                    runtimeMinutesByKey[item.key] = runtime
                }
            }
            runtimeMetadataLock.unlock()
            return
        }

        // Keep the previous bounded per-title fallback if AniList rejects or
        // throttles the batch request; one transient batch failure must not
        // prevent otherwise resolvable anime from qualifying.
        await withTaskGroup(of: (String, Int?, Bool).self) { group in
            var iterator = pending.makeIterator()
            for _ in 0..<min(6, pending.count) {
                guard let item = iterator.next() else { continue }
                group.addTask {
                    do {
                        let runtime = try await AniListService.shared.fetchAnimeRuntimeMinutes(anilistID: item.anilistID)
                        return (item.key, runtime, true)
                    } catch {
                        return (item.key, nil, false)
                    }
                }
            }
            while let (key, runtime, succeeded) = await group.next() {
                runtimeMetadataLock.lock()
                runtimeLoadingKeys.remove(key)
                if succeeded {
                    runtimeCheckedKeys.insert(key)
                    if let runtime, runtime > 0 { runtimeMinutesByKey[key] = runtime }
                }
                runtimeMetadataLock.unlock()
                if let next = iterator.next() {
                    group.addTask {
                        do {
                            let runtime = try await AniListService.shared.fetchAnimeRuntimeMinutes(anilistID: next.anilistID)
                            return (next.key, runtime, true)
                        } catch {
                            return (next.key, nil, false)
                        }
                    }
                }
            }
        }
    }

    private func resolveRuntimeMetadata(for results: [TMDBSearchResult]) async {
        let candidates = results.filter { $0.id > 0 && ($0.isMovie || $0.isTVShow) }
        var pending: [(result: TMDBSearchResult, key: String)] = []
        runtimeMetadataLock.lock()
        for result in candidates {
            let key = Self.runtimeCacheKey(for: result)
            if runtimeCheckedKeys.contains(key) || runtimeLoadingKeys.contains(key) { continue }
            runtimeLoadingKeys.insert(key)
            pending.append((result, key))
        }
        runtimeMetadataLock.unlock()
        guard !pending.isEmpty else { return }

        await withTaskGroup(of: (String, Int?, Bool).self) { group in
            var iterator = pending.makeIterator()
            for _ in 0..<min(6, pending.count) {
                guard let item = iterator.next() else { continue }
                group.addTask {
                    await Self.fetchRuntimeMetadata(for: item.result, key: item.key)
                }
            }

            var didResolveAny = false
            while let (key, runtime, succeeded) = await group.next() {
                runtimeMetadataLock.lock()
                runtimeLoadingKeys.remove(key)
                if succeeded {
                    runtimeCheckedKeys.insert(key)
                    if let runtime, runtime > 0 {
                        runtimeMinutesByKey[key] = runtime
                    }
                    didResolveAny = true
                }
                runtimeMetadataLock.unlock()

                if let next = iterator.next() {
                    group.addTask {
                        await Self.fetchRuntimeMetadata(for: next.result, key: next.key)
                    }
                }
            }
            if didResolveAny {
                TMDBContentFilter.postCatalogMetadataDidResolve()
            }
        }
    }

    private static func fetchRuntimeMetadata(
        for result: TMDBSearchResult,
        key: String
    ) async -> (String, Int?, Bool) {
        if result.isMovie {
            do {
                let detail = try await TMDBService.shared.getMovieDetails(id: result.id)
                return (key, detail.runtime, true)
            } catch {
                return (key, nil, false)
            }
        }
        do {
            let detail = try await TMDBService.shared.getTVShowDetails(id: result.id)
            let shortestReportedEpisode = CatalogRuntimeFilterPolicy.shortestReportedRuntime(detail.episodeRunTime)
            guard let shortestReportedEpisode else { return (key, nil, true) }
            return (key, shortestReportedEpisode, true)
        } catch {
            return (key, nil, false)
        }
    }

    private func resolveRatingMetadata(for results: [TMDBSearchResult]) async {
        let candidates = results.filter { $0.id > 0 && ($0.isMovie || $0.isTVShow) }
        var pending: [TMDBSearchResult] = []
        runtimeMetadataLock.lock()
        for result in candidates {
            let key = Self.runtimeCacheKey(for: result)
            if !ratingCheckedKeys.contains(key) { pending.append(result) }
        }
        runtimeMetadataLock.unlock()
        guard !pending.isEmpty else { return }

        await withTaskGroup(of: (String, Double?).self) { group in
            var iterator = pending.makeIterator()
            for _ in 0..<min(6, pending.count) {
                guard let result = iterator.next() else { continue }
                group.addTask {
                    let key = Self.runtimeCacheKey(for: result)
                    if result.isMovie {
                        guard let detail = try? await TMDBService.shared.getMovieDetails(id: result.id) else {
                            return (key, nil)
                        }
                        return (key, detail.voteAverage)
                    }
                    guard let detail = try? await TMDBService.shared.getTVShowDetails(id: result.id) else {
                        return (key, nil)
                    }
                    return (key, detail.voteAverage)
                }
            }
            var resolvedAny = false
            while let (key, rating) = await group.next() {
                runtimeMetadataLock.lock()
                if let rating, rating.isFinite, (0...10).contains(rating) {
                    ratingByKey[key] = rating
                    ratingCheckedKeys.insert(key)
                    resolvedAny = true
                }
                runtimeMetadataLock.unlock()
                if let result = iterator.next() {
                    group.addTask {
                        let nextKey = Self.runtimeCacheKey(for: result)
                        if result.isMovie {
                            guard let detail = try? await TMDBService.shared.getMovieDetails(id: result.id) else {
                                return (nextKey, nil)
                            }
                            return (nextKey, detail.voteAverage)
                        }
                        guard let detail = try? await TMDBService.shared.getTVShowDetails(id: result.id) else {
                            return (nextKey, nil)
                        }
                        return (nextKey, detail.voteAverage)
                    }
                }
            }
            if resolvedAny {
                TMDBContentFilter.postCatalogMetadataDidResolve()
            }
        }
    }

    private static func ageFilterEnabled(_ key: String, defaults: UserDefaults = .standard) -> Bool {
        guard let storedValue = defaults.object(forKey: key) as? Bool else {
            // Keep the requested 13+ movie and TV baseline for fresh installs.
            return key == "catalogHideBelowPG13Movies" || key == "catalogHideBelowTV14Shows"
        }
        return storedValue
    }

    private func shouldIncludeForConfiguredAgeAndAudio(
        _ result: TMDBSearchResult,
        allowUpcomingContent: Bool = false,
        allowUnresolvedOptionalMetadata: Bool = false
    ) -> Bool {
        let defaults = ProfileSettingsStore.active
        let isAnime = Self.isAnimeResult(result)
        if defaults.bool(forKey: "catalogHideUnder20MinuteContent") {
            // Do not show an item while its runtime is unknown. The async
            // metadata resolver will publish a filter-change notification
            // when the runtime is available, and the catalog will re-evaluate.
            let runtime = cachedRuntimeMinutes(for: Self.runtimeCacheKey(for: result))
            if let runtime {
                guard CatalogRuntimeFilterPolicy.shouldInclude(runtimeMinutes: runtime) else {
                    return false
                }
            } else if !allowUnresolvedOptionalMetadata {
                return false
            }
        }

        if isAnime {
            // Anikoto's /filter request carries the selected anime maturity
            // ratings before results reach Eclipse. Do not run a second
            // AniList/TMDB age-rating gate on those same rows: missing
            // cross-provider rating metadata must not hide verified English
            // dubs and non-catalogue rows retain app-side checks.
            if result.catalogSource != .aniKoto {
                guard shouldIncludeAnimeAgeRating(result, defaults: defaults) else { return false }
            }
        } else {
            let hideBelowMinimum = result.isMovie
                ? Self.ageFilterEnabled("catalogHideBelowPG13Movies", defaults: defaults)
                : Self.ageFilterEnabled("catalogHideBelowTV14Shows", defaults: defaults)
            let hideAllAges = result.isMovie
                ? defaults.bool(forKey: "catalogHideAllAgesMovies")
                : defaults.bool(forKey: "catalogHideAllAgesSeries")
            let minimum: MaturityRating? = hideBelowMinimum
                ? (result.isMovie ? .teen : .age14)
                : nil
            let rating = TMDBMaturityRatingStore.shared.rating(isMovie: result.isMovie, id: result.id)
            guard CatalogAgeRatingFilterPolicy.shouldInclude(
                rating: rating,
                minimum: minimum,
                hideAllAges: hideAllAges
            ) else { return false }
        }

        if Self.shouldHideForReleaseDate(
            result,
            defaults: defaults,
            allowUpcomingContent: allowUpcomingContent
        ) { return false }

        // Catalogue audio eligibility is exclusively server-owned. This
        // does not change the separate detail-page per-episode dub verification
        // policy in ScheduleEpisodeDubVerificationPolicy / AnimeScheduleService.

        return true
    }

    private func shouldIncludeAnimeCategoryFilters(_ result: TMDBSearchResult) -> Bool {
        !Self.shouldExcludeAnimeCategory(
            title: result.displayTitle,
            overview: result.overview,
            tags: result.animeTags ?? result.animeIdentitySeed?.animeTags ?? [],
            defaults: ProfileSettingsStore.active
        )
    }

    static func shouldExcludeAnimeCategory(
        title: String,
        overview: String? = nil,
        tags: [String] = [],
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard defaults.bool(forKey: "catalogHideHentai")
                || defaults.bool(forKey: "catalogHideYuri")
                || defaults.bool(forKey: "catalogHideYaoi") else { return false }
        let metadata = ([title, overview ?? ""] + tags).joined(separator: " ")
        if defaults.bool(forKey: "catalogHideHentai"),
           containsBlockedCatalogText(metadata, blockedTerms: [
                "hentai", "ova hentai", "adult anime", "adult animation",
                "r18", "r 18", "pornographic", "pornography"
           ]) {
            return true
        }
        if defaults.bool(forKey: "catalogHideYuri"),
           containsBlockedCatalogText(metadata, blockedTerms: [
                "yuri", "girls love", "girl love", "shoujo ai", "shojo ai"
           ]) {
            return true
        }
        if defaults.bool(forKey: "catalogHideYaoi"),
           containsBlockedCatalogText(metadata, blockedTerms: [
                "yaoi", "boys love", "boy love", "shounen ai", "shonen ai"
           ]) {
            return true
        }
        return false
    }

    private static func isAnimeResult(_ result: TMDBSearchResult) -> Bool {
        result.animeIdentitySeed != nil
            || result.isAnimeHint == true
            || (result.genreIds?.contains(16) == true
                && (["ja", "zh", "ko"].contains(result.originalLanguage?.lowercased() ?? "")
                    || result.originCountry?.contains(where: { ["JP", "CN", "KR", "TW"].contains($0) }) == true))
    }

    private static func shouldHideForReleaseDate(
        _ result: TMDBSearchResult,
        defaults: UserDefaults,
        allowUpcomingContent: Bool = false
    ) -> Bool {
        shouldHideForReleaseDate(
            rawDate: result.isMovie ? result.releaseDate : (result.firstAirDate ?? result.releaseDate),
            isAnime: isAnimeResult(result),
            isMovie: result.isMovie,
            defaults: defaults,
            allowUpcomingContent: allowUpcomingContent
        )
    }

    private static func shouldHideForReleaseDate(
        rawDate: String?,
        isAnime: Bool,
        isMovie: Bool,
        defaults: UserDefaults,
        allowUpcomingContent: Bool = false
    ) -> Bool {
        guard let rawDate, rawDate.count >= 10, !rawDate.hasPrefix("0001-") else { return false }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        guard let releaseDate = formatter.date(from: String(rawDate.prefix(10))) else { return false }
        let unreleasedKey = isAnime ? "catalogHideUnreleasedAnime"
            : (isMovie ? "catalogHideUnreleasedMovies" : "catalogHideUnreleasedTVShows")
        // The catalogue has a permanent minimum release year; this is not a
        // user-toggleable preference.
        if Calendar(identifier: .gregorian).component(.year, from: releaseDate) < 1994 {
            return true
        }
        let calendar = Calendar.current
        return !allowUpcomingContent
            && defaults.bool(forKey: unreleasedKey)
            && calendar.startOfDay(for: releaseDate) > calendar.startOfDay(for: Date())
    }

    static func isUnofficialCreatorContent(
        title: String,
        overview: String?,
        productionCompanies: [String] = []
    ) -> Bool {
        let text = normalizedCatalogText([title, overview ?? ""].joined(separator: " "))
        let producerText = normalizedCatalogText(productionCompanies.joined(separator: " "))
        let producerPlatformIndicators = ["youtube", "youtube premium", "youtube red"]
        let indicators = [
            "fan made", "fanmade", "fan film", "fan films", "fan fiction", "fanfiction",
            "fan work", "fan works", "fan production", "fan productions", "fan project", "fan projects",
            "fan animation", "fan animations", "fan made anime", "fanmade anime", "fan made series",
            "fan made movie", "fan made film", "unofficial production", "unofficial creator",
            "unofficial series", "unofficial film", "unofficial movie", "youtube original",
            "youtube series", "youtuber", "youtubers", "made for youtube", "creator made",
            "creator made series", "independent web series", "independent web animation",
            "independent animation", "independent anime", "youtube channel", "youtube studio",
            "youtube studios", "content creator", "creator studio", "creator studios",
            "fan studio", "fan studios", "fanmade studio", "fanmade studios",
            "unofficial studio", "unofficial studios", "youtube originals",
            "youtuber studio", "youtuber studios", "youtuber production",
            "web creator", "video creator", "creator production",
            "dhar mann", "mrbeast", "smosh", "the try guys", "watcher entertainment",
            "markiplier", "jacksepticeye", "logan paul", "jake paul", "sidemen",
            "sssniperwolf", "the stokes twins", "ben azelart", "brent rivera",
            "prestonplayz", "unspeakable", "the royalty family", "zach king",
            "ryan trahan", "airrack", "lexi rivera", "vlad and niki",
            "like nastya", "kids diana show",
            "rooster teeth", "jubilee media", "dude perfect", "the soul publishing",
            "alan chikin chow", "studio71", "jellysmack", "mythical entertainment"
        ]
        func containsIndicator(_ indicator: String, in normalizedText: String) -> Bool {
            let token = normalizedCatalogText(indicator)
            return normalizedText.range(of: " " + token + " ") != nil
                || normalizedText.hasPrefix(token + " ")
                || normalizedText.hasSuffix(" " + token)
                || normalizedText == token
        }
        let hasTextIndicator = indicators.contains { containsIndicator($0, in: text) }
        // Production-company metadata must be checked against the complete
        // unofficial/creator vocabulary too, not only the YouTube platform
        // subset. Otherwise "Fan Made Studio", "Creator Studio" and
        // "Independent Web Animation" incorrectly pass the enabled filter.
        let hasUnofficialProducer = indicators.contains { containsIndicator($0, in: producerText) }
        let hasProducerPlatform = producerPlatformIndicators.contains {
            containsIndicator($0, in: producerText)
        }
        return hasTextIndicator || hasUnofficialProducer || hasProducerPlatform
    }

    private func shouldIncludeCatalogTitle(_ title: String) -> Bool {
        let normalized = Self.normalizedCatalogText(title)
        return !explicitCatalogTitleDenylist.contains(normalized)
    }

    private static func containsBlockedCatalogText(_ text: String, blockedTerms: Set<String>) -> Bool {
        let normalized = " \(normalizedCatalogText(text)) "
        return blockedTerms.contains { term in
            normalized.contains(" \(term) ")
        }
    }

    private static func normalizedCatalogText(_ text: String) -> String {
        text
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func shouldIncludeContent(genreIds: [Int]?) -> Bool {
        shouldIncludeContent(resolvedGenreIds: genreIds)
    }

    private func shouldIncludeContent(genres: [TMDBGenre]) -> Bool {
        shouldIncludeContent(resolvedGenreIds: genres.map(\.id))
    }

    private func shouldIncludeContent(resolvedGenreIds genreIds: [Int]?) -> Bool {
        let isKids = kidsModeEnabled
        guard let genreIds, !genreIds.isEmpty else { return true }

        if filterHorror || isKids {
            if genreIds.contains(where: horrorGenreIds.contains) {
                return false
            }
        }

        if isKids, genreIds.contains(where: Self.kidsBlockedGenreIds.contains) {
            return false
        }

        return true
    }
}

extension TMDBContentFilter {

    enum KidsAccessDecision {
        case allowed
        case denied
        case unresolved
    }

    static let kidsAccessResolveBudget: TimeInterval = 2

    func kidsAccessDecision(for result: TMDBSearchResult) -> KidsAccessDecision {
        guard kidsModeEnabled else { return .allowed }

        guard result.id > 0 else { return .denied }
        guard TMDBMaturityRatingStore.shared.rating(isMovie: result.isMovie, id: result.id) != nil else {
            return .unresolved
        }

        return shouldIncludeCatalogResult(result) ? .allowed : .denied
    }

    func resolveKidsAccess(for result: TMDBSearchResult) async -> KidsAccessDecision {
        let immediate = kidsAccessDecision(for: result)
        guard case .unresolved = immediate else { return immediate }

        Task {
            await TMDBMaturityRatingStore.shared.resolve([(isMovie: result.isMovie, id: result.id)])
        }

        let deadline = Date().addingTimeInterval(TMDBContentFilter.kidsAccessResolveBudget)
        while Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 80_000_000)
            let decision = kidsAccessDecision(for: result)
            if decision != .unresolved { return decision }
        }

        Logger.shared.log(
            "Kids gate: pending \(result.isMovie ? "movie" : "tv")/\(result.id) — certification unresolved after \(TMDBContentFilter.kidsAccessResolveBudget)s; keep pending and retry later",
            type: "TMDB"
        )
        return .unresolved
    }
}


/// The detail page may hide an episode only from exact episode numbers
/// returned by the server. Dubbed-episode counts are never proof.
enum AnimeDubEpisodeVisibilityPolicy {
    static func languageCodes(for selectedLanguage: String) -> Set<String> {
        let codes = MyDubListLanguage(rawValue: selectedLanguage)?.episodeMetadataLanguageCodes ?? [selectedLanguage]
        return Set(codes.map { $0.lowercased() }.filter { !$0.isEmpty })
    }

    static func hasCompleteLanguageEvidence(
        selectedLanguages: Set<String>,
        completeLanguages: Set<String>
    ) -> Bool {
        guard !selectedLanguages.isEmpty else { return true }
        return selectedLanguages.allSatisfy { language in
            languageCodes(for: language).allSatisfy { completeLanguages.contains($0) }
        }
    }

    /// Keep an episode visible when an exact provider has not checked it yet.
    /// Only an explicit negative flag, or a complete audit through that episode,
    /// may hide it. Positive exact evidence always wins across selected languages.
    static func includes(
        episodeNumber: Int,
        selectedLanguages: Set<String>,
        verifiedEpisodesByLanguage: [String: Set<Int>],
        checkedEpisodesByLanguage: [String: Set<Int>] = [:],
        completeLanguages: Set<String> = [],
        evidenceLanguages: Set<String>? = nil
    ) -> Bool {
        guard episodeNumber > 0 else { return false }
        guard !selectedLanguages.isEmpty else { return true }
        let selectedCodes = selectedLanguages.reduce(into: Set<String>()) { result, rawValue in
            result.formUnion(languageCodes(for: rawValue))
        }
        if selectedCodes.contains(where: { verifiedEpisodesByLanguage[$0]?.contains(episodeNumber) == true }) {
            return true
        }

        let languagesWithEvidence = evidenceLanguages
            ?? Set(verifiedEpisodesByLanguage.keys).union(checkedEpisodesByLanguage.keys)
        for code in selectedCodes where languagesWithEvidence.contains(code) {
            let checked = checkedEpisodesByLanguage[code] ?? []
            if completeLanguages.contains(code) {
                if !checked.contains(episodeNumber) { return true }
                continue
            }
            if !checked.contains(episodeNumber) {
                return true
            }
        }
        return false
    }
}

enum TaizenAnimeAgeRatingError: Error, LocalizedError {
    case invalidURL
    case invalidResponse
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Taizen age-rating URL is invalid."
        case .invalidResponse: return "Taizen returned invalid anime age-rating metadata."
        case .http(let status): return "Taizen age-rating request failed (HTTP \(status))."
        }
    }
}

/// MyAnimeList age ratings are kept separate from TMDB national
/// certifications; the two rating systems are not interchangeable.
actor TaizenAnimeAgeRatingService {
    static let shared = TaizenAnimeAgeRatingService()

    private struct CachedRating {
        let fetchedAt: Date
        let rating: MaturityRating
    }

    private var cache: [Int: CachedRating] = [:]
    private let cacheLifetime: TimeInterval = 24 * 60 * 60
    private let unknownCacheLifetime: TimeInterval = 15 * 60
    private let maximumResponseBytes = 1 * 1_024 * 1_024

    static func parseRatings(from data: Data, identifiers: [Int]) throws -> [Int: MaturityRating] {
        guard data.count <= 1 * 1_024 * 1_024,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["errors"] as? [Any])?.isEmpty != false,
              let payload = root["data"] as? [String: Any] else {
            throw TaizenAnimeAgeRatingError.invalidResponse
        }

        var ratings: [Int: MaturityRating] = [:]
        for (index, id) in identifiers.enumerated() {
            guard (1...1_000_000_000).contains(id) else { continue }
            let rating: MaturityRating
            if let anime = payload["a\(index)"] as? [String: Any],
               let returnedID = anime["id"] as? NSNumber,
               returnedID.intValue == id,
               let age = anime["ageRating"] as? [String: Any] {
                if let raw = age["rating"] as? String {
                    let malRating = MaturityRating.ratingForFiltering(certification: raw)
                    if malRating != .unknown {
                        rating = malRating
                    } else {
                        rating = Self.certificationFallback(from: age)
                    }
                } else {
                    // MAL ratings are not imported for every anime. Taizen also
                    // exposes official regional TMDB certifications; use those
                    // only as a fallback so valid 13+/14+ titles do not vanish
                    // from Browse solely because the MAL field is null.
                    rating = Self.certificationFallback(from: age)
                }
            } else {
                rating = .unknown
            }
            ratings[id] = rating
        }
        return ratings
    }

    private static func certificationFallback(from age: [String: Any]) -> MaturityRating {
        let certifications = age["certifications"] as? [[String: Any]] ?? []
        var byRegion: [String: [String]] = [:]
        for certification in certifications {
            guard let region = certification["region"] as? String,
                  let value = certification["rating"] as? String,
                  !region.isEmpty, !value.isEmpty else { continue }
            byRegion[region, default: []].append(value)
        }
        return MaturityRating.classify(certificationsByRegion: byRegion)
    }

    func rating(anilistID: Int) async throws -> MaturityRating {
        try await ratings(anilistIDs: [anilistID])[anilistID] ?? .unknown
    }

    func ratings(anilistIDs: [Int]) async throws -> [Int: MaturityRating] {
        let identifiers = Array(Set(anilistIDs.filter { (1...1_000_000_000).contains($0) })).sorted()
        guard !identifiers.isEmpty else { return [:] }
        let now = Date()
        var resolved: [Int: MaturityRating] = [:]
        let missing = identifiers.filter { id in
            guard let cached = cache[id] else { return true }
            let lifetime = cached.rating == .unknown ? unknownCacheLifetime : cacheLifetime
            return now.timeIntervalSince(cached.fetchedAt) < 0
                || now.timeIntervalSince(cached.fetchedAt) >= lifetime
        }
        for id in identifiers where !missing.contains(id) {
            resolved[id] = cache[id]?.rating
        }
        guard !missing.isEmpty else { return resolved }

        // Query Taizen's native Anime.ageRating field directly. The old
        // implementation only tried AniMap -> Jikan and never used the
        // Taizen parser above, so titles without a MAL crosswalk stayed unrated.
        let selections = missing.enumerated().map { index, id in
            "a\(index): anime(id: \(id)) { id ageRating { rating certifications { region rating system descriptors } } }"
        }.joined(separator: "\n")
        let query = "query {\n\(selections)\n}"
        var components = URLComponents(string: "https://taizen.moe/api/graphql")
        components?.queryItems = [URLQueryItem(name: "query", value: query)]
        guard let url = components?.url else {
            throw TaizenAnimeAgeRatingError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw TaizenAnimeAgeRatingError.invalidResponse
        }
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count <= maximumResponseBytes else {
            throw TaizenAnimeAgeRatingError.invalidResponse
        }
        let fetched = try Self.parseRatings(from: data, identifiers: missing)
        for (id, rating) in fetched {
            cache[id] = CachedRating(fetchedAt: now, rating: rating)
            resolved[id] = rating
        }
        return resolved
    }
}


/// Public Jikan fallback for MyAnimeList age classifications. Unlike the
/// authenticated MAL client this endpoint does not require an app client ID.
actor JikanAnimeAgeRatingService {
    static let shared = JikanAnimeAgeRatingService()

    private struct CachedRating {
        let fetchedAt: Date
        let rating: MaturityRating
        let studioNames: [String]?
    }

    private var cache: [Int: CachedRating] = [:]
    private var nextRequestAt = Date.distantPast
    private let cacheLifetime: TimeInterval = 24 * 60 * 60
    private let unknownCacheLifetime: TimeInterval = 15 * 60

    static func parseRating(from data: Data) -> MaturityRating {
        guard data.count <= 512 * 1_024,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let rawRating = payload["rating"] as? String else {
            return .unknown
        }
        let classification = rawRating
            .components(separatedBy: " - ")
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? rawRating
        switch classification.uppercased() {
        case "R", "R+": return .age17
        case "RX": return .adult
        default: return MaturityRating.ratingForFiltering(certification: classification)
        }
    }

    static func parseStudioNames(from data: Data) -> [String]? {
        guard data.count <= 512 * 1_024,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let studios = payload["studios"] as? [[String: Any]] else {
            return nil
        }
        let names = Array(Set(studios.compactMap { studio -> String? in
            guard let rawName = studio["name"] as? String else { return nil }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : name
        })).sorted()
        return names.isEmpty ? nil : names
    }

    func studioNames(malID: Int) async -> [String]? {
        if let cached = cache[malID], let names = cached.studioNames, !names.isEmpty {
            return names
        }
        _ = try? await rating(malID: malID)
        return cache[malID]?.studioNames
    }

    func ratings(malIDs: [Int]) async -> [Int: MaturityRating] {
        let identifiers = Array(Set(malIDs.filter { (1...1_000_000_000).contains($0) }))
        guard !identifiers.isEmpty else { return [:] }
        return await withTaskGroup(of: (Int, MaturityRating?).self) { group in
            for malID in identifiers {
                group.addTask {
                    do {
                        return (malID, try await self.rating(malID: malID))
                    } catch {
                        return (malID, nil)
                    }
                }
            }
            var resolved: [Int: MaturityRating] = [:]
            for await (malID, rating) in group {
                if let rating, rating != .unknown {
                    resolved[malID] = rating
                }
            }
            return resolved
        }
    }

    func rating(malID: Int) async throws -> MaturityRating {
        guard (1...1_000_000_000).contains(malID) else { return .unknown }
        if let cached = cache[malID] {
            let lifetime = cached.rating == .unknown ? unknownCacheLifetime : cacheLifetime
            if Date().timeIntervalSince(cached.fetchedAt) < lifetime {
                return cached.rating
            }
        }

        // Query Jikan directly. Anime age metadata no longer depends on the
        // any catalogue or maintenance backend.
        // Reserve a distinct request slot before suspending so concurrent
        // detail pages cannot all wake and hit Jikan at the same instant.
        let requestSlot = max(Date(), nextRequestAt)
        nextRequestAt = requestSlot.addingTimeInterval(0.35)
        let delay = requestSlot.timeIntervalSinceNow
        if delay > 0 {
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }

        guard let url = URL(string: "https://api.jikan.moe/v4/anime/\(malID)") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard data.count <= 512 * 1_024,
              let http = response as? HTTPURLResponse else {
            throw URLError(.cannotParseResponse)
        }
        guard http.statusCode == 200 else {
            throw URLError(http.statusCode == 429 ? .networkConnectionLost : .badServerResponse)
        }
        let rating = Self.parseRating(from: data)
        let studios = Self.parseStudioNames(from: data)
        cache[malID] = CachedRating(
            fetchedAt: Date(),
            rating: rating,
            studioNames: studios
        )
        return rating
    }
}


enum AnimeSpecialDubFilterPolicy {
    static func shouldInclude(
        selectedLanguages: Set<String>,
        isVerifiedForSelection: Bool
    ) -> Bool {
        selectedLanguages.isEmpty || isVerifiedForSelection
    }
}
