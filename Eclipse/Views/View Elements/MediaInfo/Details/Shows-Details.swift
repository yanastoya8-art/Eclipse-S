//
//  ShowsDetails.swift
//  Sora
//
//  Created by Francesco on 07/08/25.
//

import SwiftUI
import Kingfisher
import AVKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct TVShowDetailsSection: View {
    let tvShow: TMDBTVShowWithSeasons?
    let ratingOverride: String?
    let fallbackGenres: [String]
    let fallbackAgeRating: String?
    var compactHeroMetadata: Bool
    @AppStorage(MediaDetailAgeRatingSettings.enabledKey) private var showsAgeRating = MediaDetailAgeRatingSettings.defaultEnabled

    init(
        tvShow: TMDBTVShowWithSeasons?,
        ratingOverride: String? = nil,
        fallbackGenres: [String] = [],
        fallbackAgeRating: String? = nil,
        compactHeroMetadata: Bool = false
    ) {
        self.tvShow = tvShow
        self.ratingOverride = ratingOverride
        self.fallbackGenres = fallbackGenres
        self.fallbackAgeRating = fallbackAgeRating
        self.compactHeroMetadata = compactHeroMetadata
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let tvShow {
                Text("Details")
                    .font(.title2)
                    .fontWeight(.bold)
                    .padding(.horizontal)
                    .padding(.top)
                    .foregroundColor(.white)

                VStack(spacing: 12) {
                    if let numberOfSeasons = tvShow.numberOfSeasons, numberOfSeasons > 0 {
                        DetailRow(title: "Seasons", value: "\(numberOfSeasons)")
                    }

                    if let numberOfEpisodes = tvShow.numberOfEpisodes, numberOfEpisodes > 0 {
                        DetailRow(title: "Episodes", value: "\(numberOfEpisodes)")
                    }

                    let genreNames = tvShow.genres.isEmpty ? fallbackGenres : tvShow.genres.map { $0.name }
                    if !compactHeroMetadata && !genreNames.isEmpty {
                        DetailRow(title: "Genres", value: genreNames.joined(separator: ", "))
                    }

                    if !compactHeroMetadata, let ratingOverride {
                        DetailRow(title: "Rating", value: ratingOverride)
                    } else if !compactHeroMetadata && tvShow.voteAverage > 0 {
                        DetailRow(title: "Rating", value: String(format: "%.1f/10", tvShow.voteAverage))
                    }

                    if showsAgeRating,
                       let ageRating = getAgeRating(from: tvShow.contentRatings)
                        ?? fallbackAgeRating?.trimmingCharacters(in: .whitespacesAndNewlines) {
                        DetailRow(title: "Age Rating", value: ageRating)
                    }

                    if !compactHeroMetadata, let firstAirDate = tvShow.firstAirDate, !firstAirDate.isEmpty {
                        DetailRow(title: "First aired", value: "\(firstAirDate)")
                    }

                    if !compactHeroMetadata, let lastAirDate = tvShow.lastAirDate, !lastAirDate.isEmpty {
                        DetailRow(title: "Last aired", value: "\(lastAirDate)")
                    }

                    if let status = tvShow.status {
                        DetailRow(title: "Status", value: status)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 16)
                .applyLiquidGlassBackground(cornerRadius: 16)
                .padding(.horizontal)
            }
        }
    }

    private func getAgeRating(from contentRatings: TMDBContentRatings?) -> String? {
        contentRatings?.preferredCertification?.displayValue
    }
}

#if os(iOS)
private struct ShowDetailsWindowSceneReader: UIViewRepresentable {
    let onResolve: (UIWindowScene) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onResolve = onResolve
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.onResolve = onResolve
        uiView.resolveIfAttached()
    }

    final class ProbeView: UIView {
        var onResolve: ((UIWindowScene) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            resolveIfAttached()
        }

        func resolveIfAttached() {
            guard let scene = window?.windowScene else { return }
            DispatchQueue.main.async { [weak self] in
                self?.onResolve?(scene)
            }
        }
    }
}
#endif

struct AnimeEpisodeContextIndex {
    struct Key: Hashable {
        let seasonNumber: Int
        let episodeNumber: Int
    }

    private let episodeByKey: [Key: AniListEpisode]
    private let absoluteNumberByKey: [Key: Int]
    private let episodesBySeason: [Int: [AniListEpisode]]

    init(episodes: [AniListEpisode]) {
        let ordered = episodes.sorted { lhs, rhs in
            if lhs.seasonNumber == rhs.seasonNumber {
                return lhs.number < rhs.number
            }
            return lhs.seasonNumber < rhs.seasonNumber
        }

        var episodeByKey: [Key: AniListEpisode] = [:]
        var absoluteNumberByKey: [Key: Int] = [:]
        var episodesBySeason: [Int: [AniListEpisode]] = [:]
        episodeByKey.reserveCapacity(ordered.count)
        absoluteNumberByKey.reserveCapacity(ordered.count)

        for (index, episode) in ordered.enumerated() {
            let key = Key(seasonNumber: episode.seasonNumber, episodeNumber: episode.number)

            if episodeByKey[key] == nil {
                episodeByKey[key] = episode
                absoluteNumberByKey[key] = index + 1
            }
            episodesBySeason[episode.seasonNumber, default: []].append(episode)
        }

        self.episodeByKey = episodeByKey
        self.absoluteNumberByKey = absoluteNumberByKey
        self.episodesBySeason = episodesBySeason
    }

    func episode(seasonNumber: Int, episodeNumber: Int) -> AniListEpisode? {
        episodeByKey[Key(seasonNumber: seasonNumber, episodeNumber: episodeNumber)]
    }

    func absoluteNumber(seasonNumber: Int, episodeNumber: Int) -> Int? {
        absoluteNumberByKey[Key(seasonNumber: seasonNumber, episodeNumber: episodeNumber)]
    }

    func episodes(seasonNumber: Int) -> [AniListEpisode] {
        episodesBySeason[seasonNumber] ?? []
    }

    func episodeCount(seasonNumber: Int) -> Int? {
        guard let count = episodesBySeason[seasonNumber]?.count, count > 0 else { return nil }
        return count
    }
}

enum AnimeDubEpisodeMetadataLoadingPolicy {
    static func shouldLoadMetadata(
        isAnime: Bool,
        hasSelectedLanguages: Bool,
        hasProviderIdentity: Bool
    ) -> Bool {
        isAnime && hasSelectedLanguages && hasProviderIdentity
    }

    static func shouldShowLoading(
        isAnime: Bool,
        hasSelectedLanguages: Bool,
        hasResolvedCounts: Bool,
        hasFailure: Bool = false
    ) -> Bool {
        isAnime && hasSelectedLanguages && !hasResolvedCounts && !hasFailure
    }

    static func shouldShowFailure(
        isAnime: Bool,
        hasSelectedLanguages: Bool,
        hasFailure: Bool
    ) -> Bool {
        isAnime && hasSelectedLanguages && hasFailure
    }

    static func hasUsableProviderResponse(
        taizenSucceeded: Bool,
        anidubSucceeded: Bool,
        selectedLanguages: Set<String>
    ) -> Bool {
        guard !selectedLanguages.isEmpty else { return true }
        if selectedLanguages.contains(MyDubListLanguage.english.rawValue) {
            return taizenSucceeded
        }
        return taizenSucceeded
            || (selectedLanguages.contains(MyDubListLanguage.spanish.rawValue) && anidubSucceeded)
    }
}

struct TVShowSeasonsSection<InsertedContent: View>: View {
    let tvShow: TMDBTVShowWithSeasons?
    let isAnime: Bool
    @Binding var selectedSeason: TMDBSeason?
    @Binding var seasonDetail: TMDBSeasonDetail?
    @Binding var selectedEpisodeForSearch: TMDBEpisode?
    @Binding var specialEpisodeContext: SpecialEpisodeListContext?
    let seasonSelectorInsertedContent: AnyView
    let hasSpecialEpisodeChoices: Bool
    var animeEpisodes: [AniListEpisode]? = nil
    let animeEpisodeContextIndex: AnimeEpisodeContextIndex
    var animeSeasonTitles: [Int: String]? = nil
    var animeSeasonRomajiTitles: [Int: String] = [:]
    var animeSeasonAniListIds: [Int: Int] = [:]
    var animeSeasonKitsuIds: [Int: Int] = [:]
    var animeProviderAliases: [Int: Int] = [:]
    let nextEpisodeNotificationRoute: UUID
    var showsMetadataDetails: Bool = true
    var showsInsertedContent: Bool = true
    var defersInitialSeasonLoad = false
    let tmdbService: TMDBService
    @ViewBuilder let insertedContent: () -> InsertedContent

    @State private var isLoadingSeason = false
    @State private var showingSearchResults = false
    @State private var selectedEpisodePlaybackContext: EpisodePlaybackContext?
    @StateObject private var autoModeRetrySession = AutoModeRetrySession()
#if !os(tvOS)
    @State private var showingDownloadSheet = false
    @State private var presentationSceneIdentifier: String?
    @State private var downloadEpisode: TMDBEpisode? = nil
    @State private var downloadEpisodePlaybackContext: EpisodePlaybackContext?
    @State private var downloadAllQueue: [TMDBEpisode] = []
    @State private var downloadAllSpecialContext: SpecialEpisodeListContext?
    @State private var isDownloadingAll = false
    @State private var downloadPreparationError: String?
    @State private var downloadAllGeneration = UUID()
    @State private var downloadAllOwner: UUID?
    @State private var downloadAllScopeGeneration: Int?
    @State private var downloadWasEnqueued = false
    @State private var downloadWasSkipped = false
    @State private var downloadFillerPreparationTask: Task<Void, Never>?
    @State private var downloadAllSkipFiller = false
#endif
    @State private var showingNoServicesAlert = false
    @State private var romajiTitle: String?
    @State private var currentSeasonTitle: String?
    @State private var seasonLoadTask: Task<Void, Never>?
    @State private var seasonLoadGeneration = 0
    @State private var selectedEpisodePageStartByKey: [String: Int] = [:]
    @State private var hydratedAnimeEpisodePageKeys = Set<String>()
    @State private var episodeClassificationsBySeason: [Int: AnimeEpisodeClassifications] = [:]
    @State private var episodeClassificationProviderIDs: [Int: Int] = [:]
    @State private var animeDubEpisodeCountsBySeason: [Int: [String: Set<Int>]] = [:]
    @State private var animeDubCheckedEpisodesBySeason: [Int: [String: Set<Int>]] = [:]
    @State private var animeDubCompleteLanguagesBySeason: [Int: Set<String>] = [:]
    @State private var animeDubEvidenceLanguagesBySeason: [Int: Set<String>] = [:]
    @State private var animeDubEpisodeMetadataFailuresBySeason: [Int: String] = [:]
    @State private var animeDubPremiereDatesBySeason: [Int: Date] = [:]
    @State private var animeDubFilterRevision = 0
    @State private var animeDubLanguagesBySeason: [Int: [Int: Set<String>]] = [:]
    // Explicit invalidation signal: provider evidence arriving asynchronously must
    // immediately recompute filtered episode pages, even if no toggle changed.
    @State private var dubEvidenceRevision = 0
    @State private var animeDubProviderStatusBySeason: [Int: (englishSucceeded: Bool, spanishSucceeded: Bool)] = [:]
    @State private var animeDubLoadGenerationBySeason: [Int: Int] = [:]
    @State private var cuevanaDubLanguagesBySeason: [Int: [Int: Set<String>]] = [:]
    @State private var cuevanaDubProviderStatusBySeason: [Int: Bool] = [:]
    @State private var cuevanaDubLoadGenerationBySeason: [Int: Int] = [:]
    @State private var showingEpisodeDubSettings = false

    @AppStorage("animeHideUndubbedEpisodes") private var hideUndubbedEpisodes = false
    @AppStorage("animeEnglishDubMarkerColorData") private var englishDubMarkerColorData = Data()
    @AppStorage("animeSpanishDubMarkerColorData") private var spanishDubMarkerColorData = Data()
    @AppStorage("tvHideUndubbedEpisodes") private var hideUndubbedTVEpisodes = false
    @AppStorage("tvSpanishDubMarkerColorData") private var tvSpanishDubMarkerColorData = Data()

    @StateObject private var serviceManager = ServiceManager.shared
    @StateObject private var stremioManager = StremioAddonManager.shared
#if (os(iOS) && !targetEnvironment(macCatalyst)) || os(tvOS) || os(macOS)
    @StateObject private var skyStreamPluginManager = SkyStreamPluginManager.shared
    @StateObject private var nuvioPluginManager = NuvioPluginManager.shared
#endif
    @StateObject private var accentManager = AccentColorManager.shared
#if !os(tvOS)
    private let downloadManager = DownloadManager.shared
#endif
    @AppStorage(MediaDetailPlatformDefaults.horizontalEpisodeListKey) private var horizontalEpisodeList = MediaDetailPlatformDefaults.prefersHorizontalEpisodes
    @AppStorage(MediaDetailEpisodeVisibilitySettings.showUnairedEpisodesKey) private var showUnairedEpisodes = MediaDetailEpisodeVisibilitySettings.defaultShowUnairedEpisodes
#if !os(tvOS)
    @AppStorage("preferDownloadedMedia") private var preferDownloadedMedia: Bool = false
#endif
    private var isGroupedBySeasons: Bool {
        return tvShow?.seasons.filter { $0.seasonNumber > 0 }.count ?? 0 > 1
    }

    private var useSeasonMenu: Bool {
        MediaDetailPlatformDefaults.usesCompactSeasonMenu()
    }

    private func shouldShowSeasonSwitcher(for seasons: [TMDBSeason]) -> Bool {
        seasons.count > 1 || (isAnime && !seasons.isEmpty && (hasSpecialEpisodeChoices || specialEpisodeContext != nil))
    }

    private var hasActiveSources: Bool {
        !serviceManager.activeServices.isEmpty ||
        !stremioManager.activeAddons.isEmpty ||
        hasActiveSkyStreamSources ||
        hasActiveNuvioSources
    }

    private var hasActiveSkyStreamSources: Bool {
#if (os(iOS) && !targetEnvironment(macCatalyst)) || os(tvOS) || os(macOS)
        PlatformCapabilities.current.supportsSkyStreamPlugins
            && skyStreamPluginManager.providers.contains(where: \.isEnabled)
#else
        false
#endif
    }

    private var hasActiveNuvioSources: Bool {
#if (os(iOS) && !targetEnvironment(macCatalyst)) || os(tvOS) || os(macOS)
        PlatformCapabilities.current.supportsNuvioPlugins
            && !nuvioPluginManager.enabledRepositories.isEmpty
#else
        false
#endif
    }

    private var sourceMatchingYear: Int? {
        guard let firstAirDate = tvShow?.firstAirDate else { return nil }
        return Int(firstAirDate.prefix(4))
    }

    private var activeSeasonDetail: TMDBSeasonDetail? {
        specialEpisodeContext?.seasonDetail ?? seasonDetail
    }

    private var activeSeasonTitle: String? {
        specialEpisodeContext?.title ?? currentSeasonTitle
    }

    private var autoModeTargetToken: String {
        AutoModeMediaTargetToken.make(
            tmdbID: tvShow?.id ?? 0,
            isMovie: false,
            episode: selectedEpisodeForSearch,
            playbackContext: selectedEpisodePlaybackContext
        )
    }

    private struct EpisodeRenderItem: Identifiable {
        let id: String
        let index: Int
        let episode: TMDBEpisode
    }

    private struct EpisodePage: Identifiable {
        let startIndex: Int
        let endIndex: Int

        var id: Int { startIndex }
        var title: String { "\(startIndex + 1)-\(endIndex)" }
    }

    private let episodePageSize = 100

    private var englishDubMarkerColor: Binding<Color> {
        Binding(
            get: { Self.color(from: englishDubMarkerColorData) ?? .blue },
            set: { englishDubMarkerColorData = Self.archivedColorData($0) ?? englishDubMarkerColorData }
        )
    }

    private var spanishDubMarkerColor: Binding<Color> {
        Binding(
            get: { Self.color(from: spanishDubMarkerColorData) ?? .orange },
            set: { spanishDubMarkerColorData = Self.archivedColorData($0) ?? spanishDubMarkerColorData }
        )
    }

    private var tvSpanishDubMarkerColor: Binding<Color> {
        Binding(
            get: { Self.color(from: tvSpanishDubMarkerColorData) ?? .orange },
            set: { tvSpanishDubMarkerColorData = Self.archivedColorData($0) ?? tvSpanishDubMarkerColorData }
        )
    }

    private var episodeDubEvidenceLookupKey: String {
        guard let selectedSeason,
              let seasonDetail,
              selectedSeason.seasonNumber == seasonDetail.seasonNumber else { return "" }
        let episodeKey = seasonDetail.episodes
            .map(\.episodeNumber)
            .sorted()
            .map(String.init)
            .joined(separator: ",")
        return [
            String(tvShow?.id ?? 0),
            String(isAnime),
            String(selectedSeason.id),
            String(selectedSeason.seasonNumber),
            String(animeSeasonAniListIds[selectedSeason.seasonNumber] ?? 0),
            animeSeasonTitles?[selectedSeason.seasonNumber] ?? "",
            animeSeasonRomajiTitles[selectedSeason.seasonNumber] ?? "",
            romajiTitle ?? "",
            tvShow?.name ?? "",
            episodeKey
        ].joined(separator: "|")
    }

    private var requiresCuevanaTVDubMarking: Bool {
        guard !isAnime else { return false }
        return CuevanaTVOriginCountryPolicy.requiresCuevana(originCountries: tvShow?.originCountry)
    }

    private static func color(from data: Data) -> Color? {
        guard !data.isEmpty, let color = try? PortableColorArchive.color(from: data) else { return nil }
#if os(macOS)
        return Color(nsColor: color)
#else
        return Color(uiColor: color)
#endif
    }

    private static func archivedColorData(_ color: Color) -> Data? {
#if os(macOS)
        let platformColor = NSColor(color)
#else
        let platformColor = UIColor(color)
#endif
        return try? PortableColorArchive.data(for: platformColor)
    }

    private var episodeDubSettingsButton: some View {
        Button {
            showingEpisodeDubSettings = true
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.title3)
                .foregroundColor(.white)
        }
        .accessibilityLabel("Episode dub settings")
        .popover(isPresented: $showingEpisodeDubSettings) {
            VStack(alignment: .leading, spacing: 16) {
                if isAnime {
                    Toggle("Hide undubbed episodes", isOn: $hideUndubbedEpisodes)
                        .accessibilityIdentifier("mediaDetail.hideUndubbedEpisodes")
                    Divider()
                    ColorPicker("English dub marker", selection: englishDubMarkerColor, supportsOpacity: false)
                        .accessibilityIdentifier("mediaDetail.englishDubMarkerColor")
                    ColorPicker("Spanish dub marker", selection: spanishDubMarkerColor, supportsOpacity: false)
                        .accessibilityIdentifier("mediaDetail.spanishDubMarkerColor")
                } else if requiresCuevanaTVDubMarking {
                    // This is the single TV Cuevana visibility control. It is
                    // available only for non-anime shows outside the native-dub
                    // origin countries; native-origin TV shows have no Cuevana
                    // filtering setting or behavior.
                    Toggle("Hide episodes not present on Cuevana", isOn: $hideUndubbedTVEpisodes)
                        .accessibilityIdentifier("mediaDetail.hideUndubbedTVEpisodes")
                    Divider()
                    ColorPicker("Spanish dub marker", selection: tvSpanishDubMarkerColor, supportsOpacity: false)
                        .accessibilityIdentifier("mediaDetail.tvSpanishDubMarkerColor")
                }
            }
            .padding(18)
            .frame(width: 290)
        }
    }

    // The active TMDB or AniList season payload is the canonical episode list.
    private func visibleEpisodes(for detail: TMDBSeasonDetail) -> [TMDBEpisode] {
        Self.visibleEpisodes(
            detail.episodes,
            showUnairedEpisodes: showUnairedEpisodes,
            today: currentAirDateString()
        )
    }

    // Hide only episodes with a valid, known future air date. Unknown dates
    // remain visible so incomplete provider metadata cannot hide an episode.
    nonisolated static func visibleEpisodes(_ episodes: [TMDBEpisode], showUnairedEpisodes: Bool, today: String) -> [TMDBEpisode] {
        guard !showUnairedEpisodes else { return episodes }
        return episodes.filter { episode in
            guard let airDate = validatedAirDateString(episode.airDate) else { return true }
            return airDate <= today
        }
    }

    private nonisolated static func validatedAirDateString(_ airDate: String?) -> String? {
        guard let airDate = airDate?.prefix(10), airDate.count == 10 else {
            return nil
        }

        let dateString = String(airDate)
        let parts = dateString.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4,
              parts[1].count == 2,
              parts[2].count == 2,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]) else {
            return nil
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let components = DateComponents(year: year, month: month, day: day)
        guard let date = calendar.date(from: components) else { return nil }
        let normalized = calendar.dateComponents([.year, .month, .day], from: date)
        guard normalized.year == year, normalized.month == month, normalized.day == day else {
            return nil
        }

        return dateString
    }

    private func currentAirDateString() -> String {
        let formatter = AppCalendar.dateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    private func episodeRenderItems(for detail: TMDBSeasonDetail) -> [EpisodeRenderItem] {
        visibleEpisodes(for: detail).enumerated().map { index, episode in
            EpisodeRenderItem(
                id: "\(detail.seasonNumber)-\(episode.seasonNumber)-\(episode.episodeNumber)-\(episode.id)-\(index)",
                index: index,
                episode: episode
            )
        }
    }

    private func seasonDebugSummary(_ seasons: [TMDBSeason], limit: Int = 8) -> String {
        seasons.prefix(limit).map { season in
            "s\(season.seasonNumber):id\(season.id):eps\(season.episodeCount)"
        }.joined(separator: "|")
    }

    private func getSearchTitle() -> String {
        if let specialEpisodeContext {
            return specialEpisodeContext.title
        }
        if isAnime, let currentSeasonTitle, !currentSeasonTitle.isEmpty {
            return currentSeasonTitle
        }
        if isAnime, let seasonName = selectedSeason?.name, !seasonName.isEmpty {
            return seasonName
        }
        return tvShow?.name ?? "Unknown Show"
    }

    private func getOriginalTitle(for episode: TMDBEpisode?) -> String? {
        if let specialEpisodeContext {
            return specialEpisodeContext.alternateTitle ?? romajiTitle
        }
        if isAnime,
           let seasonNumber = episode?.seasonNumber ?? selectedSeason?.seasonNumber,
           let seasonRomaji = animeSeasonRomajiTitles[seasonNumber],
           !seasonRomaji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return seasonRomaji
        }
        return romajiTitle
    }

    private func playbackContext(for episode: TMDBEpisode) -> EpisodePlaybackContext? {
        if let specialEpisodeContext {
            return specialEpisodeContext.playbackContext(for: episode)
        }

        guard isAnime else { return nil }

        if PerformanceModeSettings.skipsAniListTraversalForAnimeDetails {
            return EpisodePlaybackContext(
                localSeasonNumber: episode.seasonNumber,
                localEpisodeNumber: episode.episodeNumber,
                anilistMediaId: nil,
                kitsuMediaId: nil,
                tmdbSeasonNumber: episode.seasonNumber,
                tmdbEpisodeNumber: episode.episodeNumber,
                tmdbEpisodeOffset: nil,
                animeAbsoluteEpisodeNumber: nil,
                animeSeasonEpisodeCount: nil,
                isSpecial: false,
                titleOnlySearch: false
            )
        }

        let aniEpisode = animeEpisodeContextIndex.episode(
            seasonNumber: episode.seasonNumber,
            episodeNumber: episode.episodeNumber
        )
        let absoluteEpisodeNumber = animeEpisodeContextIndex.absoluteNumber(
            seasonNumber: episode.seasonNumber,
            episodeNumber: episode.episodeNumber
        )

        guard aniEpisode != nil ||
              absoluteEpisodeNumber != nil ||
              animeSeasonAniListIds[episode.seasonNumber] != nil ||
              animeSeasonKitsuIds[episode.seasonNumber] != nil else {
            return nil
        }

        return EpisodePlaybackContext(
            localSeasonNumber: episode.seasonNumber,
            localEpisodeNumber: episode.episodeNumber,
            anilistMediaId: animeSeasonAniListIds[episode.seasonNumber],
            canonicalAniListMediaId: animeSeasonAniListIds[episode.seasonNumber].flatMap {
                let canonical = animeProviderAliases[$0] ?? $0
                return canonical > 0 ? canonical : nil
            },
            malMediaId: animeSeasonAniListIds[episode.seasonNumber].flatMap { providerID in
                if providerID < 0 {
                    return RemoteMediaNumericBoundary.positiveMagnitude(providerID)
                }
                let canonical = animeProviderAliases[providerID] ?? providerID
                return animeProviderAliases.first(where: {
                    $0.key < 0 && $0.value == canonical
                }).flatMap { RemoteMediaNumericBoundary.positiveMagnitude($0.key) }
            },
            kitsuMediaId: animeSeasonKitsuIds[episode.seasonNumber],
            tmdbSeasonNumber: aniEpisode?.tmdbSeasonNumber,
            tmdbEpisodeNumber: aniEpisode?.tmdbEpisodeNumber,
            tmdbEpisodeOffset: nil,
            animeAbsoluteEpisodeNumber: absoluteEpisodeNumber,
            animeSeasonEpisodeCount: animeEpisodeContextIndex.episodeCount(seasonNumber: episode.seasonNumber),
            isSpecial: false,
            titleOnlySearch: aniEpisode?.unitProjection?.edition == .feature,
            unitProjection: aniEpisode?.unitProjection
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let tvShow = tvShow {
                if showsMetadataDetails {
                    TVShowDetailsSection(tvShow: tvShow)
                }

                if showsInsertedContent {
                    insertedContent()
                }

                if !tvShow.seasons.isEmpty {
#if os(macOS)
                    macEpisodesContent(tvShow: tvShow)
#else
                    let regularSeasons = tvShow.seasons.filter { $0.seasonNumber > 0 }
                    let showSeasonSwitcher = shouldShowSeasonSwitcher(for: regularSeasons)
                    if showSeasonSwitcher && !useSeasonMenu {
                        HStack {
                            Text("Seasons")
                                .font(.title2)
                                .fontWeight(.bold)
                            Spacer()
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal)
                        .padding(.top)

                        seasonSelectorStyled
                        seasonSelectorInsertedContent

                        HStack {
                            Text(specialEpisodeContext?.title ?? "Episodes")
                                .font(.title2)
                                .fontWeight(.bold)

                            Spacer()

                            if isAnime || requiresCuevanaTVDubMarking {
                                episodeDubSettingsButton
                            }
                            if let activeSeasonDetail {
                                episodePageMenu(for: activeSeasonDetail)
                            }

#if !os(tvOS)
                            if activeSeasonDetail != nil && hasActiveSources {
                                Button(action: startDownloadAllSeason) {
                                    Image(systemName: "arrow.down.circle")
                                        .font(.title3)
                                        .foregroundColor(.white)
                                }
                                .disabled(isDownloadingAll)
                            }
#endif
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal)
                        .padding(.top)
                    } else {
                        episodesSectionHeader
                        seasonSelectorInsertedContent
                    }

                    episodeListSection
#endif
                } else {
                    EmptyView()
                }
            } else {
                EmptyView()
            }
        }
#if os(iOS)
        .background(
            ShowDetailsWindowSceneReader { scene in
                let identifier = scene.session.persistentIdentifier
                if presentationSceneIdentifier != identifier {
                    presentationSceneIdentifier = identifier
                }
            }
            .frame(width: 0, height: 0)
        )
#endif
        .onAppear {
            if let tvShow = tvShow, let selectedSeason = selectedSeason {
                if let seasonDetail, seasonDetail.seasonNumber == selectedSeason.seasonNumber {
                    loadEpisodeDubEvidence(for: seasonDetail, season: selectedSeason)
                }
                if !defersInitialSeasonLoad {
                    ensureSeasonDetailsLoaded(tvShowId: tvShow.id, season: selectedSeason, reason: "appear")
                }
                Task {
                    let romaji = await tmdbService.getRomajiTitle(for: "tv", id: tvShow.id)
                    await MainActor.run {
                        self.romajiTitle = romaji
                    }
                }
            }
        }
        .task(id: episodeDubEvidenceLookupKey) {
            guard let selectedSeason,
                  let seasonDetail,
                  seasonDetail.seasonNumber == selectedSeason.seasonNumber else { return }
            loadEpisodeDubEvidence(for: seasonDetail, season: selectedSeason)

            // Dub indexes can be populated gradually after the first response.
            // Recheck this season while its detail page remains active so late
            // episode markers appear without requiring the user to reopen it.
            for delay in [4, 6, 10] {
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      self.selectedSeason?.seasonNumber == selectedSeason.seasonNumber,
                      self.seasonDetail?.seasonNumber == selectedSeason.seasonNumber else { return }
                self.loadEpisodeDubEvidence(for: seasonDetail, season: selectedSeason)
            }
        }
        .onChangeComp(of: defersInitialSeasonLoad) { _, isDeferred in
            guard !isDeferred,
                  let tvShow,
                  let selectedSeason else { return }
            ensureSeasonDetailsLoaded(
                tvShowId: tvShow.id,
                season: selectedSeason,
                reason: "notification-route-finished"
            )
        }
        .onChangeComp(of: autoModeTargetToken) { _, newToken in
            if autoModeRetrySession.targetToken != newToken {
                autoModeRetrySession.reset(targetToken: newToken)
            }
        }
        .onChangeComp(of: selectedEpisodeForSearch?.id) { _, _ in
            revealSelectedEpisodePageIfNeeded()
        }
        .onChangeComp(of: activeSeasonDetail?.id) { _, _ in
            revealSelectedEpisodePageIfNeeded()
        }
        .onChangeComp(of: tvShow?.id) { _, _ in
            cuevanaDubLanguagesBySeason.removeAll()
            cuevanaDubProviderStatusBySeason.removeAll()
            cuevanaDubLoadGenerationBySeason.removeAll()
        }
        .onReceive(NotificationCenter.default.publisher(for: MyDubListDubFilter.didRefreshNotification)) { _ in
            // Invalidate stale counts synchronously with the language change so
            // the previous filter can never briefly render the wrong episode list.
            animeDubEpisodeCountsBySeason.removeAll()
            animeDubCheckedEpisodesBySeason.removeAll()
            animeDubCompleteLanguagesBySeason.removeAll()
            animeDubEvidenceLanguagesBySeason.removeAll()
            animeDubEpisodeMetadataFailuresBySeason.removeAll()
            animeDubPremiereDatesBySeason.removeAll()
            animeDubFilterRevision += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .activeProfileDidChange)) { _ in
            animeDubEpisodeCountsBySeason.removeAll()
            animeDubCheckedEpisodesBySeason.removeAll()
            animeDubCompleteLanguagesBySeason.removeAll()
            animeDubEvidenceLanguagesBySeason.removeAll()
            animeDubEpisodeMetadataFailuresBySeason.removeAll()
            animeDubPremiereDatesBySeason.removeAll()
            animeDubLanguagesBySeason.removeAll()
            animeDubProviderStatusBySeason.removeAll()
            animeDubLoadGenerationBySeason.removeAll()
            cuevanaDubLanguagesBySeason.removeAll()
            cuevanaDubProviderStatusBySeason.removeAll()
            cuevanaDubLoadGenerationBySeason.removeAll()
            animeDubFilterRevision += 1
            seasonLoadGeneration += 1
            seasonLoadTask?.cancel()
            seasonLoadTask = nil
            isLoadingSeason = false
#if !os(tvOS)
            cancelDownloadAll()
            showingDownloadSheet = false
#endif
        }
        .onDisappear {
#if !os(tvOS)
            if !showingDownloadSheet { cancelDownloadAll() }
#endif
            seasonLoadGeneration += 1
            seasonLoadTask?.cancel()
            seasonLoadTask = nil
        }
        .task(id: animeFillerRequestKey) {
            await loadFillerMarkersForSelectedSeason()
        }
        .sheet(isPresented: $showingSearchResults) {
            let featureMovieID = selectedEpisodePlaybackContext?.hasTrustedUnitProjection(showID: tvShow?.id ?? 0) == true
                ? selectedEpisodePlaybackContext?.unitProjection?.tmdbMovieID : nil
            let recoveryTargetToken = AutoModeMediaTargetToken.make(
                tmdbID: featureMovieID ?? tvShow?.id ?? 0,
                isMovie: featureMovieID != nil,
                episode: featureMovieID == nil ? selectedEpisodeForSearch : nil,
                playbackContext: selectedEpisodePlaybackContext
            )
            let recoveryIdentity = autoModeRetrySession.recoveryIdentity(for: recoveryTargetToken)
            let recoveryEpisode = selectedEpisodeForSearch
            let recoveryPlaybackContext = selectedEpisodePlaybackContext
            ModulesSearchResultsSheet(
                mediaTitle: featureMovieID == nil ? getSearchTitle() : selectedEpisodeForSearch?.name ?? getSearchTitle(),
                seasonTitleOverride: activeSeasonTitle,
                originalTitle: getOriginalTitle(for: selectedEpisodeForSearch),
                isMovie: featureMovieID != nil,
                isAnimeContent: isAnime,
                selectedEpisode: featureMovieID == nil ? selectedEpisodeForSearch : nil,
                tmdbId: featureMovieID ?? tvShow?.id ?? 0,
                mediaYear: featureMovieID == nil ? sourceMatchingYear : selectedEpisodeForSearch?.airDate.flatMap { Int($0.prefix(4)) },
                animeSeasonTitle: isAnime ? activeSeasonTitle : nil,
                posterPath: featureMovieID == nil ? specialEpisodeContext?.posterUrl ?? tvShow?.posterPath : selectedSeason?.posterPath,
                originalAudioLanguage: tvShow?.originalLanguage,
                imdbId: featureMovieID == nil ? specialEpisodeContext?.imdbId ?? tvShow?.externalIds?.imdbId : selectedEpisodePlaybackContext?.unitProjection?.featureIMDbID,
                originalTMDBSeasonNumber: selectedEpisodePlaybackContext?.resolvedTMDBSeasonNumber ?? originalTMDBNumbers?.season,
                originalTMDBEpisodeNumber: selectedEpisodePlaybackContext?.resolvedTMDBEpisodeNumber ?? originalTMDBNumbers?.episode,
                specialTitleOnlySearch: selectedEpisodePlaybackContext?.titleOnlySearch ?? false,
                episodePlaybackContext: selectedEpisodePlaybackContext,
                autoModeOnly: AutoModeSettings.isEnabled(),
                autoModeRetrySession: autoModeRetrySession,
                autoModeRecoveryIdentity: recoveryIdentity,
                onAutoModePlaybackFailure: { report, identity in
                    Task { @MainActor in
                        handleAutoModePlaybackFailure(
                            report,
                            identity: identity,
                            episode: recoveryEpisode,
                            playbackContext: recoveryPlaybackContext
                        )
                    }
                },
                nextEpisodeNotificationRoute: nextEpisodeNotificationRoute,
                isAnimationGenre16: tvShow?.genres.contains { $0.id == 16 } ?? false
            )
        }
#if !os(tvOS)
        .alert("Episode details unavailable", isPresented: Binding(
            get: { downloadPreparationError != nil },
            set: { if !$0 { downloadPreparationError = nil } }
        )) {
            Button("OK", role: .cancel) { downloadPreparationError = nil }
        } message: {
            Text(downloadPreparationError ?? "")
        }
        .sheet(isPresented: $showingDownloadSheet, onDismiss: {
            if isDownloadingAll {
                if downloadWasEnqueued || downloadWasSkipped {

                    downloadWasEnqueued = false
                    downloadWasSkipped = false
                    if !downloadAllQueue.isEmpty {
                        let generation = downloadAllGeneration
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            guard generation == downloadAllGeneration, isDownloadAllCurrent else { return }
                            showNextDownloadSheet()
                        }
                    } else {
                        isDownloadingAll = false
                        downloadAllSpecialContext = nil
                        downloadEpisodePlaybackContext = nil
                    }
                } else {

                    downloadAllQueue.removeAll()
                    isDownloadingAll = false
                    downloadAllSpecialContext = nil
                    downloadEpisodePlaybackContext = nil
                }
            }
        }) {
            let featureContext = downloadEpisodePlaybackContext ?? selectedEpisodePlaybackContext
            let featureMovieID = featureContext?.hasTrustedUnitProjection(showID: tvShow?.id ?? 0) == true
                ? featureContext?.unitProjection?.tmdbMovieID : nil
            let featureEpisode = downloadEpisode ?? selectedEpisodeForSearch
            ModulesSearchResultsSheet(
                mediaTitle: featureMovieID == nil ? getSearchTitle() : featureEpisode?.name ?? getSearchTitle(),
                seasonTitleOverride: activeSeasonTitle,
                originalTitle: getOriginalTitle(for: downloadEpisode ?? selectedEpisodeForSearch),
                isMovie: featureMovieID != nil,
                isAnimeContent: isAnime,
                selectedEpisode: featureMovieID == nil ? featureEpisode : nil,
                tmdbId: featureMovieID ?? tvShow?.id ?? 0,
                mediaYear: featureMovieID == nil ? sourceMatchingYear : featureEpisode?.airDate.flatMap { Int($0.prefix(4)) },
                animeSeasonTitle: isAnime ? activeSeasonTitle : nil,
                posterPath: featureMovieID == nil ? downloadAllSpecialContext?.posterUrl ?? specialEpisodeContext?.posterUrl ?? tvShow?.posterPath : selectedSeason?.posterPath,
                originalAudioLanguage: tvShow?.originalLanguage,
                imdbId: featureMovieID == nil ? (downloadAllSpecialContext ?? specialEpisodeContext)?.imdbId
                    ?? tvShow?.externalIds?.imdbId : featureContext?.unitProjection?.featureIMDbID,
                originalTMDBSeasonNumber: downloadEpisodePlaybackContext?.resolvedTMDBSeasonNumber ?? selectedEpisodePlaybackContext?.resolvedTMDBSeasonNumber ?? originalTMDBNumbers?.season,
                originalTMDBEpisodeNumber: downloadEpisodePlaybackContext?.resolvedTMDBEpisodeNumber ?? selectedEpisodePlaybackContext?.resolvedTMDBEpisodeNumber ?? originalTMDBNumbers?.episode,
                specialTitleOnlySearch: (downloadEpisodePlaybackContext ?? selectedEpisodePlaybackContext)?.titleOnlySearch ?? false,
                episodePlaybackContext: downloadEpisodePlaybackContext ?? selectedEpisodePlaybackContext,
                downloadMode: true,
                autoModeOnly: AutoModeSettings.isEnabled(),
                onDownloadEnqueued: isDownloadingAll ? {
                    downloadWasEnqueued = true
                } : nil,
                onSkipRequested: isDownloadingAll ? {
                    downloadWasSkipped = true
                } : nil,
                isAnimationGenre16: tvShow?.genres.contains { $0.id == 16 } ?? false
            )
        }
#endif
        .alert("No Active Sources", isPresented: $showingNoServicesAlert) {
            Button("OK") { }
        } message: {
            Text("You don't have any active sources. Open Services settings to add or enable one.")
        }
    }

#if os(macOS)
    private func macEpisodesContent(tvShow: TMDBTVShowWithSeasons) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 24) {
                    macEpisodesTitle
                    Spacer(minLength: 16)
                    macEpisodeControls(tvShow: tvShow)
                }
                VStack(alignment: .leading, spacing: 14) {
                    macEpisodesTitle
                    macEpisodeControls(tvShow: tvShow)
                }
            }
            .padding(.horizontal, 16)

            if !useSeasonMenu {
                seasonSelectorStyled
            }
            seasonSelectorInsertedContent
            episodeListSection
        }
        .accessibilityIdentifier("mac.media.detail.episodes")
    }

    private var macEpisodesTitle: some View {
        Text(specialEpisodeContext?.title ?? String(localized: "Episodes"))
            .font(.system(size: 23, weight: .bold))
            .foregroundStyle(.white)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    private func macEpisodeControls(tvShow: TMDBTVShowWithSeasons) -> some View {
        HStack(spacing: 14) {
            if useSeasonMenu {
                seasonMenu(for: tvShow)
                    .lineLimit(1)
                    .frame(maxWidth: 200)
            }
            if let activeSeasonDetail {
                episodePageMenu(for: activeSeasonDetail)
                    .lineLimit(1)
            }
            if activeSeasonDetail != nil && hasActiveSources {
                Button(action: startDownloadAllSeason) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 17))
                }
                .disabled(isDownloadingAll)
                .help("Download Season")
                .accessibilityLabel("Download Season")
            }
            Picker("Episode Layout", selection: $horizontalEpisodeList) {
                Image(systemName: "rectangle.grid.1x2")
                    .help("Horizontal Episodes")
                    .accessibilityLabel("Horizontal Episodes")
                    .tag(true)
                Image(systemName: "square.grid.2x2")
                    .help("Episode Grid")
                    .accessibilityLabel("Episode Grid")
                    .tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 72)
            .accessibilityIdentifier("mac.media.detail.episodeLayout")
        }
        .controlSize(.regular)
        .font(.system(size: 13, weight: .medium))
    }
#endif

    @ViewBuilder
    private var episodesSectionHeader: some View {
        let regularSeasons = tvShow?.seasons.filter { $0.seasonNumber > 0 } ?? []
        let showSeasonSwitcher = shouldShowSeasonSwitcher(for: regularSeasons)
        HStack {
            Text(specialEpisodeContext?.title ?? "Episodes")
                .font(.title2)
                .fontWeight(.bold)
                .foregroundColor(.white)

            Spacer()

            if isAnime || requiresCuevanaTVDubMarking {
                episodeDubSettingsButton
            }
            if let activeSeasonDetail {
                episodePageMenu(for: activeSeasonDetail)
            }

#if !os(tvOS)
            if activeSeasonDetail != nil && hasActiveSources {
                Button(action: startDownloadAllSeason) {
                    Image(systemName: "arrow.down.circle")
                        .font(.title3)
                        .foregroundColor(.white)
                }
                .disabled(isDownloadingAll)
            }
#endif

            if let tvShow = tvShow, showSeasonSwitcher && useSeasonMenu {
                seasonMenu(for: tvShow)
            }
        }
        .padding(.horizontal)
        .padding(.top)
    }

    @ViewBuilder
    private func seasonMenu(for tvShow: TMDBTVShowWithSeasons) -> some View {
        let seasons = tvShow.seasons.filter { $0.seasonNumber > 0 }

        if shouldShowSeasonSwitcher(for: seasons) {
            Menu {
                ForEach(seasons) { season in
                    Button(action: {
                        selectSeason(season, tvShowId: tvShow.id)
                    }) {
                        HStack {
                            Text(season.name)
                            if specialEpisodeContext == nil && selectedSeason?.id == season.id {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .accessibilityIdentifier("mediaDetail.season.\(season.seasonNumber)")
                }
            } label: {
                HStack(spacing: 4) {
                    Text(currentSeasonTitle ?? selectedSeason?.name ?? "Season 1")

                    Image(systemName: "chevron.down")
                }
                .foregroundColor(.white)
            }
            .accessibilityIdentifier("mediaDetail.seasonPicker")
        } else {
            EmptyView()
        }
    }

    @ViewBuilder
    private func episodePageMenu(for detail: TMDBSeasonDetail) -> some View {
        let pages = episodePages(for: detail)
        if pages.count > 1, let selectedPage = selectedEpisodePage(for: detail) {
            Menu {
                ForEach(pages) { page in
                    Button(action: {
                        selectEpisodePage(page, in: detail)
                    }) {
                        HStack {
                            Text(page.title)
                            if page.id == selectedPage.id {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(selectedPage.title)
                    Image(systemName: "chevron.down")
                        .font(.caption)
                }
                .foregroundColor(.white)
            }
        }
    }

    @ViewBuilder
    private var seasonSelectorStyled: some View {
        if let tvShow = tvShow {
            let seasons = tvShow.seasons.filter { $0.seasonNumber > 0 }
            if shouldShowSeasonSwitcher(for: seasons) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(seasons) { season in
                            seasonCard(season, tvShow: tvShow)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 6)
                }
            } else {
                EmptyView()
            }
        } else {
            EmptyView()
        }
    }

    @ViewBuilder
    private func seasonCard(_ season: TMDBSeason, tvShow: TMDBTVShowWithSeasons) -> some View {
        let isSelected = specialEpisodeContext == nil && selectedSeason?.id == season.id
        let accent = accentManager.currentAccentColor
        let cardWidth: CGFloat = isTvOS ? 190 : 96
        let posterHeight: CGFloat = isTvOS ? 285 : 144

        Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                selectSeason(season, tvShowId: tvShow.id)
            }
        } label: {
            VStack(spacing: 8) {
                ZStack(alignment: .bottom) {
                    KFImage(URL(string: season.fullPosterURL ?? tvShow.fullPosterURL ?? ""))
                        .placeholder {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: [accent.opacity(0.35), Color.black.opacity(0.35)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .frame(width: cardWidth, height: posterHeight)
                                .overlay(
                                    VStack(spacing: 4) {
                                        Image(systemName: "tv")
                                            .font(.title3)
                                        Text("S\(season.seasonNumber)")
                                            .font(.caption)
                                            .fontWeight(.bold)
                                    }
                                    .foregroundColor(.white.opacity(0.8))
                                )
                        }
                        .resizable()
                        .aspectRatio(2/3, contentMode: .fill)
                        .frame(width: cardWidth, height: posterHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                    LinearGradient(
                        colors: [.clear, Color.black.opacity(0.55)],
                        startPoint: .center,
                        endPoint: .bottom
                    )
                    .frame(width: cardWidth, height: posterHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .allowsHitTesting(false)

                    if season.episodeCount > 0 {
                        Text("\(season.episodeCount) EP")
                            .font(.system(size: isTvOS ? 20 : 10, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.bottom, 7)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(
                            isSelected ? accent : Color.white.opacity(0.08),
                            lineWidth: isSelected ? 2.5 : 1
                        )
                )
                .overlay(alignment: .topTrailing) {
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .heavy))
                            .foregroundColor(.white)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(accent))
                            .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: 1.5))
                            .padding(6)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .shadow(
                    color: isSelected ? accent.opacity(0.55) : Color.black.opacity(0.25),
                    radius: isSelected ? 12 : 5,
                    x: 0,
                    y: isSelected ? 6 : 3
                )
                .scaleEffect(isSelected ? 1.0 : 0.96)

                Text(season.name)
                    .font(isTvOS ? .system(size: 26) : .caption)
                    .fontWeight(isSelected ? .semibold : .medium)
                    .lineLimit(1)
                    .multilineTextAlignment(.center)
                    .frame(width: cardWidth)
                    .foregroundColor(isSelected ? .white : .white.opacity(0.65))
            }
#if os(tvOS)
            .padding(.vertical, 16)
#endif
        }
#if os(tvOS)
        .buttonStyle(TVMediaCardButtonStyle())
#else
        .buttonStyle(PlainButtonStyle())
#endif
        .accessibilityIdentifier("mediaDetail.season.\(season.seasonNumber)")
    }

    private var usesEpisodeGrid: Bool {
#if os(macOS)
        true
#else
        isIPad
#endif
    }

    private var selectedSeasonPremiereLabel: String? {
        let originalLanguage = tvShow?.originalLanguage?.lowercased() ?? ""
        let requiresDubPremiere = !originalLanguage.hasPrefix("en") && !originalLanguage.hasPrefix("es")
        let premiereDate = requiresDubPremiere
            ? animeDubPremiereDatesBySeason[selectedSeason?.seasonNumber ?? -1]
            : nil
        if let premiereDate {
            let formatter = DateFormatter()
            formatter.locale = Locale.current
            formatter.timeZone = TimeZone.current
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            return formatter.string(from: premiereDate)
        }
        guard !requiresDubPremiere,
              let raw = selectedSeason?.airDate ?? activeSeasonDetail?.airDate,
              raw.count >= 10 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: String(raw.prefix(10))) else { return nil }
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    @ViewBuilder
    private var episodeListSection: some View {
        Group {
            if selectedSeasonIsUpcoming {
                HStack(spacing: 8) {
                    Image(systemName: "calendar")
                    Text("Season premieres")
                    Spacer()
                    Text(selectedSeasonPremiereLabel ?? "TBA")
                        .fontWeight(.semibold)
                        .monospacedDigit()
                }
                .font(.subheadline)
                .foregroundColor(.white.opacity(0.82))
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal)
                .accessibilityIdentifier("mediaDetail.seasonPremiereDate")
            }
            if let detail = activeSeasonDetail {
                let episodeItems = visibleEpisodeRenderItems(for: detail)
                if episodeItems.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "calendar.badge.clock")
                            .font(.title2)
                            .foregroundColor(.secondary)
                        Text("No episodes available")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.secondary)
                            .accessibilityIdentifier("mediaDetail.noAiredEpisodes")
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                    .padding(.horizontal)
                } else if horizontalEpisodeList {
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 15) {
                                ForEach(episodeItems) { item in
                                    createEpisodeCell(episode: item.episode, index: item.index, playbackContext: playbackContext(for: item.episode))
                                        .id(episodeAnchor(item.episode))
                                }
                            }
                        }
                        .onChangeComp(of: selectedEpisodeForSearch?.id) { _, _ in
                            revealSelectedEpisodePageIfNeeded()
                            guard let selectedEpisodeForSearch else { return }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                                withAnimation(.easeInOut(duration: 0.32)) {
                                    proxy.scrollTo(episodeAnchor(selectedEpisodeForSearch), anchor: .center)
                                }
                            }
                        }
                    }
                    .padding(.horizontal)
                } else if usesEpisodeGrid {
                    LazyVGrid(
                        columns: [
                            GridItem(
                                .adaptive(minimum: 300, maximum: 420),
                                spacing: 22,
                                alignment: .top
                            )
                        ],
                        alignment: .leading,
                        spacing: 28
                    ) {
                        ForEach(episodeItems) { item in
                            createEpisodeCell(
                                episode: item.episode,
                                index: item.index,
                                playbackContext: playbackContext(for: item.episode)
                            )
                            .id(episodeAnchor(item.episode))
                        }
                    }
                    .padding(.horizontal, 24)
                } else {
                    LazyVStack(spacing: 15) {
                        ForEach(episodeItems) { item in
                            createEpisodeCell(episode: item.episode, index: item.index, playbackContext: playbackContext(for: item.episode))
                                .id(episodeAnchor(item.episode))
                        }
                    }
                    .padding(.horizontal)
                }
            } else if isLoadingSeason {
                VStack(spacing: 12) {
                    EclipseLoadingIndicator()
                        .scaleEffect(1.2)
                    Text("Loading episodes...")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
            } else {
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func createEpisodeCell(episode: TMDBEpisode, index: Int, playbackContext: EpisodePlaybackContext? = nil) -> some View {
        if let tvShow = tvShow {
            let progress = playbackContext?.unitProjection?.tmdbMovieID.map {
                ProgressManager.shared.getMovieProgress(movieId: $0, title: episode.name)
            } ?? ProgressManager.shared.getEpisodeProgress(
                showId: tvShow.id,
                seasonNumber: episode.seasonNumber,
                episodeNumber: episode.episodeNumber,
                playbackContext: playbackContext
            )
            let isSelected = selectedEpisodeForSearch?.id == episode.id
            let showTitle = specialEpisodeContext?.title ?? tvShow.name
            let posterURL = specialEpisodeContext?.posterUrl ?? tvShow.fullPosterURL

            EpisodeCell(
                episode: episode,
                showId: tvShow.id,
                showTitle: showTitle,
                showPosterURL: posterURL,
                progress: progress,
                isSelected: isSelected,
                onTap: { episodeTapAction(episode: episode, playbackContext: playbackContext) },
                onMarkWatched: { markAsWatched(episode: episode, playbackContext: playbackContext) },
                onResetProgress: { resetProgress(episode: episode, playbackContext: playbackContext) },
                onDownload: episodeDownloadAction(for: episode, playbackContext: playbackContext),
                playbackContext: playbackContext,
                isAnimeContent: isAnime,
                showsSpanishDubBadge: !isAnime && requiresCuevanaTVDubMarking,
                episodeClassification: classification(for: episode),
                showsWatchProgress: false,
                dubLanguages: dubLanguages(for: episode),
                englishDubColor: Self.color(from: englishDubMarkerColorData) ?? .blue,
                spanishDubColor: isAnime
                    ? (Self.color(from: spanishDubMarkerColorData) ?? .orange)
                    : (Self.color(from: tvSpanishDubMarkerColorData) ?? .orange)
            )
            .accessibilityIdentifier("mediaDetail.episode.s\(episode.seasonNumber).e\(episode.episodeNumber)")
        } else {
            EmptyView()
        }
    }

    private func classification(for episode: TMDBEpisode) -> AnimeEpisodeClassification {
        guard isAnime, specialEpisodeContext == nil,
              playbackContext(for: episode)?.supportsCanonicalEpisodeLookup != false,
              episodeClassificationProviderIDs[episode.seasonNumber] == animeSeasonAniListIds[episode.seasonNumber] else {
            return .unknown
        }
        return episodeClassificationsBySeason[episode.seasonNumber]?
            .classification(for: episode.episodeNumber) ?? .unknown
    }

    private var selectedSeasonIsUpcoming: Bool {
        let firstAirDate = Self.validatedAirDateString(selectedSeason?.airDate ?? activeSeasonDetail?.airDate)
        if let firstAirDate { return firstAirDate > currentAirDateString() }
        // TMDB commonly creates a season record before announcing its first
        // episode. A zero-episode season with no date is still unaired: show
        // TBA and do not start per-episode dub verification.
        return selectedSeason?.episodeCount == 0
    }

    private var animeFillerRequestKey: String {
        guard isAnime,
              specialEpisodeContext == nil,
              let seasonNumber = selectedSeason?.seasonNumber,
              animeEpisodeContextIndex.episodes(seasonNumber: seasonNumber).allSatisfy({ $0.unitProjection == nil }),
              let providerId = animeSeasonAniListIds[seasonNumber] else {
            return "none"
        }
        return "\(seasonNumber):\(providerId)"
    }

    @MainActor
    private func loadFillerMarkersForSelectedSeason() async {
        guard isAnime,
              specialEpisodeContext == nil,
              let seasonNumber = selectedSeason?.seasonNumber,
              animeEpisodeContextIndex.episodes(seasonNumber: seasonNumber).allSatisfy({ $0.unitProjection == nil }),
              let providerId = animeSeasonAniListIds[seasonNumber] else {
            return
        }

        if episodeClassificationsBySeason[seasonNumber] != nil,
           episodeClassificationProviderIDs[seasonNumber] == providerId { return }
        let owner = ProfileManager.shared.activeProfileID
        let scopeGeneration = ServiceStoreScope.generation
        let malId: Int?
        if providerId < 0 {
            malId = RemoteMediaNumericBoundary.positiveMagnitude(providerId)
        } else if let cached = TrackerManager.shared.cachedMyAnimeListAnimeId(fromAniListId: providerId) {
            malId = cached
        } else {
            malId = await TrackerManager.shared.resolveMyAnimeListAnimeId(fromAniListId: providerId)
        }

        guard !Task.isCancelled, let malId, malId > 0,
              owner == ProfileManager.shared.activeProfileID,
              scopeGeneration == ServiceStoreScope.generation else { return }

        do {
            let classifications = try await AnimeFillerService.shared.episodeClassifications(malId: malId)
            guard !Task.isCancelled,
                  owner == ProfileManager.shared.activeProfileID,
                  scopeGeneration == ServiceStoreScope.generation,
                  selectedSeason?.seasonNumber == seasonNumber,
                  animeSeasonAniListIds[seasonNumber] == providerId else { return }
            episodeClassificationsBySeason[seasonNumber] = classifications
            episodeClassificationProviderIDs[seasonNumber] = providerId
            Logger.shared.log(
                "AnimeFiller: loaded season=\(seasonNumber) malId=\(malId) fillerEpisodes=\(classifications.explicitFillerCount)",
                type: "AniList"
            )
        } catch is CancellationError {
            return
        } catch {
            Logger.shared.log(
                "AnimeFiller: failed season=\(seasonNumber) malId=\(malId) error=\(error.localizedDescription)",
                type: "Error"
            )
        }
    }

    private func episodeDownloadAction(
        for episode: TMDBEpisode,
        playbackContext: EpisodePlaybackContext?
    ) -> (() -> Void)? {
#if os(tvOS)
        nil
#else
        return {
            if hasActiveSources {
                downloadEpisode = episode
                selectedEpisodeForSearch = episode
                selectedEpisodePlaybackContext = playbackContext
                downloadEpisodePlaybackContext = playbackContext
                showingDownloadSheet = true
            } else {
                showingNoServicesAlert = true
            }
        }
#endif
    }

    private func episodeTapAction(episode: TMDBEpisode, playbackContext: EpisodePlaybackContext? = nil) {
        selectedEpisodeForSearch = episode
        selectedEpisodePlaybackContext = playbackContext
#if !os(tvOS)
        if preferDownloadedMedia,
           let item = downloadedItem(for: episode) {
            playDownloadedItem(
                item,
                canonicalPlaybackContext: playbackContext ?? self.playbackContext(for: episode)
            )
            return
        }
#endif
        searchInServicesForEpisode(episode: episode, playbackContext: playbackContext)
    }

#if !os(tvOS)
    private func downloadedItem(for episode: TMDBEpisode) -> DownloadItem? {
        guard let tvShow else { return nil }
        return downloadManager.completedEpisodeDownloadItem(
            tmdbId: tvShow.id,
            seasonNumber: episode.seasonNumber,
            episodeNumber: episode.episodeNumber,
            playbackContext: playbackContext(for: episode)
        )
    }

    private func playDownloadedItem(
        _ item: DownloadItem,
        from presenter: EclipsePresentationController? = nil,
        canonicalPlaybackContext: EpisodePlaybackContext? = nil
    ) {
        guard let fileURL = downloadManager.localFileURL(for: item) else {
            Logger.shared.log("Downloaded file not found for: \(item.id)", type: "Download")
            return
        }
        guard let originatingPresenter = presenter ?? downloadedPlaybackPresenter() else {
            Logger.shared.log("Downloaded playback has no presenter in its originating scene", type: "Player")
            return
        }

        let subtitles = downloadManager.localSubtitleURL(for: item).map { [$0.absoluteString] } ?? []
        let effectiveContext = canonicalPlaybackContext ?? item.episodePlaybackContext
        guard let effectiveMediaInfo = DownloadedAnimeUnitPlaybackPolicy.mediaInfo(for: item, context: effectiveContext) else { return }
        let nextEpisodeRequest: ((_ seasonNumber: Int, _ episodeNumber: Int) -> Void)? = item.isMovie ? nil : { [weak originatingPresenter] seasonNumber, episodeNumber in
            guard let originatingPresenter else { return }
            let nextContext = downloadedPlaybackContext(
                currentContext: effectiveContext,
                isAnimeRequest: isAnime || item.isAnime || effectiveContext?.hasAnimeMediaId == true,
                requestedSeasonNumber: seasonNumber,
                requestedEpisodeNumber: episodeNumber
            )
            guard let nextItem = nextDownloadedEpisode(
                for: item.tmdbId,
                requestedSeasonNumber: seasonNumber,
                requestedEpisodeNumber: episodeNumber,
                currentItemId: item.id,
                currentPlaybackContext: effectiveContext,
                allowNextAvailableFallback: false
            ) else {
                Logger.shared.log("NextEpisode: No downloaded next episode found for tmdbId=\(item.tmdbId) after \(item.id)", type: "Player")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self.playDownloadedItem(
                    nextItem,
                    from: originatingPresenter,
                    canonicalPlaybackContext: nextContext
                )
            }
        }
        let nextSeasonNumber = effectiveContext?.localSeasonNumber ?? item.seasonNumber ?? 0
        let nextEpisodeNumber = RemoteMediaNumericBoundary.adding(
            effectiveContext?.localEpisodeNumber ?? item.episodeNumber ?? 0,
            1
        ) ?? 0
        let localNextEpisode: DownloadItem? = item.isMovie ? nil : nextDownloadedEpisode(
            for: item.tmdbId,
            requestedSeasonNumber: nextSeasonNumber,
            requestedEpisodeNumber: nextEpisodeNumber,
            currentItemId: item.id,
            currentPlaybackContext: effectiveContext
        )
        let request = PlaybackRequest(
            url: fileURL,
            subtitles: subtitles,
            mediaInfo: effectiveMediaInfo,
            mediaYear: sourceMatchingYear,
            episodePlaybackContext: effectiveContext,
            title: item.playerTitleBase,
            subtitle: item.displayTitle,
            artworkURL: item.posterURL.flatMap(URL.init(string:)),
            isAnime: item.isAnime || effectiveContext?.hasAnimeMediaId == true,
            isAnimation: tvShow?.genres.contains { $0.id == 16 } ?? false,
            originalTMDBSeasonNumber: effectiveContext?.resolvedTMDBSeasonNumber,
            originalTMDBEpisodeNumber: effectiveContext?.resolvedTMDBEpisodeNumber,
            onRequestNextEpisode: nextEpisodeRequest,
            localNextEpisodeFallback: PlaybackEpisodeCoordinate(
                seasonNumber: localNextEpisode?.seasonNumber,
                episodeNumber: localNextEpisode?.episodeNumber
            )
        )
        PlaybackCoordinator.shared.present(request, from: originatingPresenter)
    }

    @MainActor
    private func downloadedPlaybackPresenter() -> EclipsePresentationController? {
#if os(macOS)
        return EclipsePresentation.current()
#else
        let activeScenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
        let scene: UIWindowScene?
        if let presentationSceneIdentifier {
            scene = activeScenes.first(where: {
                $0.session.persistentIdentifier == presentationSceneIdentifier
            })
        } else {
            scene = activeScenes.count == 1 ? activeScenes.first : nil
        }
        let window = scene?.windows.first(where: { $0.isKeyWindow && $0.rootViewController != nil })
            ?? scene?.windows.first(where: {
                !$0.isHidden && $0.alpha > 0 && $0.windowLevel == .normal && $0.rootViewController != nil
            })
        return window?.rootViewController?.topmostViewController()
#endif
    }
#endif

    private func pageSourceEpisodes(for detail: TMDBSeasonDetail) -> [TMDBEpisode] {
        // Read the revision as a SwiftUI dependency. Each provider publication
        // increments it so newly marked episodes are surfaced immediately.
        _ = dubEvidenceRevision
        // Pagination must use the exact same visibility rules as the rendered
        // rows. Applying dub/availability filtering only after slicing a page
        // can leave an apparently empty page when all rows on that page are
        // hidden, even though later pages contain eligible episodes.
        var episodes = visibleEpisodes(for: detail)
        guard specialEpisodeContext == nil else { return episodes }

        if isAnime, hideUndubbedEpisodes {
            episodes = episodes.filter { episode in
                let languages = animeDubLanguagesBySeason[detail.seasonNumber]?[episode.episodeNumber] ?? []
                return AnimeEpisodeDubVisibilityPolicy.shouldShowEpisode(
                    hideUndubbed: true,
                    hasEnglishEvidence: languages.contains("english"),
                    hasSpanishEvidence: languages.contains("spanish")
                )
            }
        } else if requiresCuevanaTVDubMarking, hideUndubbedTVEpisodes {
            episodes = episodes.filter { episode in
                let languages = cuevanaDubLanguagesBySeason[detail.seasonNumber]?[episode.episodeNumber] ?? []
                return CuevanaTVEpisodeDubVisibilityPolicy.shouldShowEpisode(
                    hideUndubbed: true,
                    providerSucceeded: true,
                    hasSpanishEvidence: languages.contains("spanish")
                )
            }
        }
        return episodes
    }

    private func episodePages(for detail: TMDBSeasonDetail) -> [EpisodePage] {
        let episodes = pageSourceEpisodes(for: detail)
        return stride(from: 0, to: episodes.count, by: episodePageSize).map { startIndex in
            EpisodePage(
                startIndex: startIndex,
                endIndex: min(startIndex + episodePageSize, episodes.count)
            )
        }
    }

    private func episodePageKey(for detail: TMDBSeasonDetail) -> String {
        if let specialEpisodeContext {
            return "special-\(specialEpisodeContext.id)"
        }
        return "season-\(detail.id)-\(detail.seasonNumber)"
    }

    private func selectedEpisodePage(for detail: TMDBSeasonDetail) -> EpisodePage? {
        let pages = episodePages(for: detail)
        let selectedStart = selectedEpisodePageStartByKey[episodePageKey(for: detail)] ?? 0
        return pages.first(where: { $0.startIndex == selectedStart }) ?? pages.first
    }

    private func selectEpisodePage(_ page: EpisodePage, in detail: TMDBSeasonDetail) {
#if !os(tvOS)
        if isDownloadingAll && !showingDownloadSheet {
            seasonLoadTask?.cancel()
            seasonLoadGeneration += 1
            seasonLoadTask = nil
            cancelDownloadAll()
            isLoadingSeason = false
        }
#endif
        let detailKey = episodePageKey(for: detail)
        let hydrationKey = "\(detailKey)-\(page.startIndex)"
        guard isAnime,
              specialEpisodeContext == nil,
              !hydratedAnimeEpisodePageKeys.contains(hydrationKey),
              let tvShow,
              let selectedSeason,
              page.startIndex < page.endIndex else {
            selectedEpisodePageStartByKey[detailKey] = page.startIndex
            return
        }

        let displayedEpisodes = pageSourceEpisodes(for: detail)
        guard page.endIndex <= displayedEpisodes.count else {
            selectedEpisodePageStartByKey[detailKey] = page.startIndex
            return
        }
        let pageEpisodeNumbers = Set(displayedEpisodes[page.startIndex..<page.endIndex].map(\.episodeNumber))
        let sourceEpisodes = animeEpisodeContextIndex
            .episodes(seasonNumber: selectedSeason.seasonNumber)
            .filter { pageEpisodeNumbers.contains($0.number) }
        guard !sourceEpisodes.isEmpty else {
            selectedEpisodePageStartByKey[detailKey] = page.startIndex
            return
        }

        seasonLoadTask?.cancel()
        seasonLoadGeneration += 1
        let generation = seasonLoadGeneration
        isLoadingSeason = true
        seasonLoadTask = Task {
            do {
                let hydrated = try await AniListService.shared.hydrateAnimeSeasonDetail(
                    tmdbShowId: tvShow.id,
                    season: selectedSeason,
                    episodes: sourceEpisodes,
                    tmdbService: tmdbService
                )
                let replacements = Dictionary(
                    hydrated.episodes.map { ($0.episodeNumber, $0) },
                    uniquingKeysWith: { existing, _ in existing }
                )
                let merged = TMDBSeasonDetail(
                    id: detail.id,
                    name: detail.name,
                    overview: detail.overview,
                    posterPath: detail.posterPath,
                    seasonNumber: detail.seasonNumber,
                    airDate: detail.airDate,
                    episodes: detail.episodes.map { replacements[$0.episodeNumber] ?? $0 }
                )
                await MainActor.run {
                    guard !Task.isCancelled,
                          generation == self.seasonLoadGeneration,
                          self.selectedSeason?.id == selectedSeason.id else { return }
                    self.seasonDetail = merged
                    self.hydratedAnimeEpisodePageKeys.insert(hydrationKey)
                    self.selectedEpisodePageStartByKey[detailKey] = page.startIndex
                    self.isLoadingSeason = false
                    self.seasonLoadTask = nil
                }
            } catch {
                await MainActor.run {
                    guard generation == self.seasonLoadGeneration else { return }
                    self.selectedEpisodePageStartByKey[detailKey] = page.startIndex
                    self.isLoadingSeason = false
                    self.seasonLoadTask = nil
                }
            }
        }
    }

    private func visibleEpisodeRenderItems(for detail: TMDBSeasonDetail) -> [EpisodeRenderItem] {
        let items = episodeRenderItems(for: detail)
        let pagedItems: [EpisodeRenderItem]
        if let page = selectedEpisodePage(for: detail), page.startIndex < page.endIndex {
            let source = pageSourceEpisodes(for: detail)
            guard page.endIndex <= source.count else { return [] }
            let identifiers = Set(source[page.startIndex..<page.endIndex].map { "\($0.seasonNumber):\($0.episodeNumber):\($0.id)" })
            pagedItems = items.filter { identifiers.contains("\($0.episode.seasonNumber):\($0.episode.episodeNumber):\($0.episode.id)") }
        } else {
            pagedItems = items
        }
        guard specialEpisodeContext == nil else { return pagedItems }
        if isAnime {
            guard hideUndubbedEpisodes else { return pagedItems }
            return pagedItems.filter { item in
                let languages = animeDubLanguagesBySeason[detail.seasonNumber]?[item.episode.episodeNumber] ?? []
                return AnimeEpisodeDubVisibilityPolicy.shouldShowEpisode(
                    hideUndubbed: true,
                    hasEnglishEvidence: languages.contains("english"),
                    hasSpanishEvidence: languages.contains("spanish")
                )
            }
        }
        guard requiresCuevanaTVDubMarking, hideUndubbedTVEpisodes else { return pagedItems }
        return pagedItems.filter { item in
            let languages = cuevanaDubLanguagesBySeason[detail.seasonNumber]?[item.episode.episodeNumber] ?? []
            return CuevanaTVEpisodeDubVisibilityPolicy.shouldShowEpisode(
                hideUndubbed: true,
                providerSucceeded: true,
                hasSpanishEvidence: languages.contains("spanish")
            )
        }
    }

    private func dubLanguages(for episode: TMDBEpisode) -> Set<String> {
        guard specialEpisodeContext == nil else { return [] }
        if isAnime {
            return animeDubLanguagesBySeason[episode.seasonNumber]?[episode.episodeNumber] ?? []
        }
        guard requiresCuevanaTVDubMarking else { return [] }
        return cuevanaDubLanguagesBySeason[episode.seasonNumber]?[episode.episodeNumber] ?? []
    }

    private func loadEpisodeDubEvidence(for detail: TMDBSeasonDetail, season: TMDBSeason) {
        if isAnime {
            loadAnimeDubEvidence(for: detail, season: season)
            return
        }
        guard requiresCuevanaTVDubMarking, specialEpisodeContext == nil,
              let tvShow else { return }

        let seasonNumber = season.seasonNumber
        let generation = (cuevanaDubLoadGenerationBySeason[seasonNumber] ?? 0) + 1
        cuevanaDubLoadGenerationBySeason[seasonNumber] = generation
        let showID = tvShow.id
        let titleCandidates = [tvShow.name, tvShow.originalName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let episodeNumbers = detail.episodes.map(\.episodeNumber).filter { $0 > 0 }

        Task(priority: .utility) {
            // Cuevana commonly uses Spanish-localized series names. Add TMDB's
            // Spanish-region alternate titles so the provider can find the right
            // series even when the app is displaying the English/original title.
            var providerTitleCandidates = titleCandidates
            if let alternatives = try? await tmdbService.getTVShowAlternativeTitles(id: showID) {
                let spanishTitles = alternatives.results
                    .filter { ["ES", "MX", "AR", "CU"].contains($0.iso31661.uppercased()) }
                    .map(\.title)
                providerTitleCandidates.append(contentsOf: spanishTitles)
            }
            var seenTitleKeys = Set<String>()
            providerTitleCandidates = Array(providerTitleCandidates.filter {
                seenTitleKeys.insert($0.lowercased()).inserted
            }.prefix(8))
            let result = await CuevanaTVEpisodeDubService.shared.dubEvidence(
                titleCandidates: providerTitleCandidates,
                seasonNumber: seasonNumber,
                episodeNumbers: episodeNumbers
            )
            var evidence: [Int: Set<String>] = [:]
            for number in result.episodeNumbers {
                evidence[number, default: []].insert("spanish")
            }

            await MainActor.run {
                guard generation == self.cuevanaDubLoadGenerationBySeason[seasonNumber],
                      self.tvShow?.id == showID,
                      self.selectedSeason?.seasonNumber == seasonNumber else { return }
                var mergedEvidence = self.cuevanaDubLanguagesBySeason[seasonNumber] ?? [:]
                for (episodeNumber, languages) in evidence {
                    mergedEvidence[episodeNumber, default: []].formUnion(languages)
                }
                self.cuevanaDubLanguagesBySeason[seasonNumber] = mergedEvidence
                self.cuevanaDubProviderStatusBySeason[seasonNumber] = result.succeeded
                self.dubEvidenceRevision &+= 1
            }
        }
    }

    private func loadAnimeDubEvidence(for detail: TMDBSeasonDetail, season: TMDBSeason) {
        guard isAnime, specialEpisodeContext == nil else { return }
        let seasonNumber = season.seasonNumber
        let generation = (animeDubLoadGenerationBySeason[seasonNumber] ?? 0) + 1
        animeDubLoadGenerationBySeason[seasonNumber] = generation
        let storedProviderID = animeSeasonAniListIds[seasonNumber] ?? 0
        let mappedAniListID = animeProviderAliases[storedProviderID] ?? storedProviderID
        let titleCandidates = [
            animeSeasonTitles?[seasonNumber] ?? "",
            animeSeasonRomajiTitles[seasonNumber] ?? "",
            romajiTitle ?? "",
            tvShow?.name ?? season.name,
            tvShow?.originalName ?? ""
        ].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let episodeNumbers = detail.episodes.map(\.episodeNumber).filter { $0 > 0 }
        let profileID = ProfileManager.shared.activeProfileID
        let scopeGeneration = ServiceStoreScope.generation

        Task {
            var resolvedAniListID = mappedAniListID > 0 ? mappedAniListID : nil
            // MAL-backed season entries may store a negative provider key.
            // Resolve every available title alias instead of trying only the
            // English display title, which often has no AniList crosswalk.
            if resolvedAniListID == nil {
                for title in titleCandidates {
                    if let identity = await AniListService.shared.searchAnimeIdentity(title: title),
                       identity.anilistId > 0 {
                        resolvedAniListID = identity.anilistId
                        break
                    }
                }
            }

            var spanishTitleCandidates = titleCandidates
            if let tvShow,
               let alternatives = try? await tmdbService.getTVShowAlternativeTitles(id: tvShow.id) {
                spanishTitleCandidates.append(contentsOf: alternatives.results
                    .filter { ["ES", "MX", "AR", "CU"].contains($0.iso31661.uppercased()) }
                    .map(\.title))
            }
            var seenSpanishTitles = Set<String>()
            spanishTitleCandidates = Array(spanishTitleCandidates.filter {
                seenSpanishTitles.insert($0.lowercased()).inserted
            }.prefix(12))

            let spanishTitlesForLookup = spanishTitleCandidates
            // Publish each provider as soon as it finishes. Waiting for the
            // slower Spanish site before showing a completed AniWeeb result
            // made English badges appear to be missing on first open.
            let retryDelays: [UInt64] = [4, 6, 10]
            for attempt in 0...retryDelays.count {
                await withTaskGroup(of: (String, Set<Int>, Bool).self) { group in
                    group.addTask {
                        let result = await AnikotoEpisodeDubService.shared.dubEvidence(
                            titleCandidates: spanishTitlesForLookup,
                            episodeNumbers: episodeNumbers
                        )
                        return ("english", result.episodeNumbers, result.succeeded)
                    }
                    group.addTask {
                        let result = await AnimeGratisEpisodeDubService.shared.dubEvidence(
                            titleCandidates: spanishTitlesForLookup,
                            episodeNumbers: episodeNumbers
                        )
                        return ("spanish", result.spanishEpisodeNumbers, result.succeeded)
                    }

                    for await (language, episodeSet, succeeded) in group {
                        await MainActor.run {
                            guard generation == self.animeDubLoadGenerationBySeason[seasonNumber],
                                  profileID == ProfileManager.shared.activeProfileID,
                                  scopeGeneration == ServiceStoreScope.generation,
                                  self.selectedSeason?.seasonNumber == seasonNumber else { return }

                            var mergedEvidence = self.animeDubLanguagesBySeason[seasonNumber] ?? [:]
                            for number in episodeSet {
                                mergedEvidence[number, default: []].insert(language)
                            }
                            self.animeDubLanguagesBySeason[seasonNumber] = mergedEvidence
                            // Publish each completed language independently. The revision
                            // is the signal that causes the active episode list and page
                            // count to recompute without waiting for another refresh cycle.
                            self.dubEvidenceRevision &+= 1

                            var status = self.animeDubProviderStatusBySeason[seasonNumber]
                                ?? (englishSucceeded: false, spanishSucceeded: false)
                            if language == "english" {
                                status.englishSucceeded = succeeded
                            } else {
                                status.spanishSucceeded = succeeded
                            }
                            self.animeDubProviderStatusBySeason[seasonNumber] = status
                        }
                    }
                }

                let status = await MainActor.run {
                    guard generation == self.animeDubLoadGenerationBySeason[seasonNumber],
                          profileID == ProfileManager.shared.activeProfileID,
                          scopeGeneration == ServiceStoreScope.generation,
                          self.selectedSeason?.seasonNumber == seasonNumber else {
                        return (englishSucceeded: true, spanishSucceeded: true)
                    }
                    return self.animeDubProviderStatusBySeason[seasonNumber]
                        ?? (englishSucceeded: false, spanishSucceeded: false)
                }
                if status.englishSucceeded && status.spanishSucceeded {
                    break
                }
                if attempt < retryDelays.count {
                    try? await Task.sleep(nanoseconds: retryDelays[attempt] * 1_000_000_000)
                }
            }
        }
    }

    private func revealSelectedEpisodePageIfNeeded() {
        guard let detail = activeSeasonDetail,
              let selectedEpisodeForSearch,
              let index = pageSourceEpisodes(for: detail).firstIndex(where: {
                  $0.seasonNumber == selectedEpisodeForSearch.seasonNumber
                      && $0.episodeNumber == selectedEpisodeForSearch.episodeNumber
              }) else { return }
        let pageStart = (index / episodePageSize) * episodePageSize
        let key = episodePageKey(for: detail)
        if selectedEpisodePageStartByKey[key] != pageStart {
            selectedEpisodePageStartByKey[key] = pageStart
        }
    }

    private func episodeAnchor(_ episode: TMDBEpisode) -> String {
        MediaDetailEpisodeAnchor.id(for: episode)
    }

#if !os(tvOS)
    private func nextDownloadedEpisode(
        for tmdbId: Int,
        requestedSeasonNumber: Int,
        requestedEpisodeNumber: Int,
        currentItemId: String,
        currentPlaybackContext: EpisodePlaybackContext? = nil,
        allowNextAvailableFallback: Bool = true
    ) -> DownloadItem? {
        let currentItem = downloadManager.completedDownloads.first { $0.id == currentItemId }
        let currentContext = currentPlaybackContext ?? currentItem?.episodePlaybackContext
        let isAnimeRequest = isAnime
            || currentItem?.isAnime == true
            || currentContext?.hasAnimeMediaId == true
        let requestedContext = downloadedPlaybackContext(
            currentContext: currentContext,
            isAnimeRequest: isAnimeRequest,
            requestedSeasonNumber: requestedSeasonNumber,
            requestedEpisodeNumber: requestedEpisodeNumber
        )

        if !isAnimeRequest || requestedContext != nil,
           let requested = downloadManager.completedEpisodeDownloadItem(
               tmdbId: tmdbId,
               seasonNumber: requestedSeasonNumber,
               episodeNumber: requestedEpisodeNumber,
               playbackContext: requestedContext
           ),
           requested.id != currentItemId {
            return requested
        }

        guard !isAnimeRequest else { return nil }
        let episodes = downloadManager.completedDownloads
            .filter {
                !$0.isMovie &&
                $0.tmdbId == tmdbId &&
                $0.seasonNumber != nil &&
                $0.episodeNumber != nil &&
                downloadManager.localFileURL(for: $0) != nil
            }
            .sorted {
                if $0.seasonNumber == $1.seasonNumber {
                    return ($0.episodeNumber ?? 0) < ($1.episodeNumber ?? 0)
                }
                return ($0.seasonNumber ?? 0) < ($1.seasonNumber ?? 0)
            }

        guard allowNextAvailableFallback else { return nil }

        guard let currentIndex = episodes.firstIndex(where: { $0.id == currentItemId }) else { return nil }
        let nextIndex = episodes.index(after: currentIndex)
        guard nextIndex < episodes.endIndex else { return nil }
        return episodes[nextIndex]
    }

    private func downloadedPlaybackContext(
        currentContext: EpisodePlaybackContext?,
        isAnimeRequest: Bool,
        requestedSeasonNumber: Int,
        requestedEpisodeNumber: Int
    ) -> EpisodePlaybackContext? {
        if let currentContext,
           currentContext.localSeasonNumber == requestedSeasonNumber {
            return currentContext.forEpisodeNumber(requestedEpisodeNumber)
        }
        guard isAnimeRequest,
              currentContext?.isSpecial != true else { return nil }
        let placeholder = TMDBEpisode(
            id: RemoteMediaNumericBoundary.syntheticIdentifier([
                (tvShow?.id ?? 0, 1_000_000),
                (requestedSeasonNumber, 10_000),
                (requestedEpisodeNumber, 1)
            ]),
            name: "Episode \(requestedEpisodeNumber)",
            overview: nil,
            stillPath: nil,
            episodeNumber: requestedEpisodeNumber,
            seasonNumber: requestedSeasonNumber,
            airDate: nil,
            runtime: nil,
            voteAverage: 0,
            voteCount: 0
        )
        return playbackContext(for: placeholder)
    }
#endif

    private var originalTMDBNumbers: (season: Int, episode: Int)? {
        guard isAnime,
              let ep = selectedEpisodeForSearch,
              let match = animeEpisodeContextIndex.episode(
                seasonNumber: ep.seasonNumber,
                episodeNumber: ep.episodeNumber
              ),
              let s = match.tmdbSeasonNumber,
              let e = match.tmdbEpisodeNumber
        else { return nil }
        return (s, e)
    }

    private func searchInServicesForEpisode(episode: TMDBEpisode, playbackContext: EpisodePlaybackContext? = nil) {
        guard (tvShow?.name) != nil else {
            return
        }

        if !hasActiveSources {
            showingNoServicesAlert = true
            return
        }

        selectedEpisodePlaybackContext = playbackContext
        let targetToken = AutoModeMediaTargetToken.make(
            tmdbID: tvShow?.id ?? 0,
            isMovie: false,
            episode: episode,
            playbackContext: playbackContext
        )
        autoModeRetrySession.reset(targetToken: targetToken)
        showingSearchResults = true
    }

    @MainActor
    private func handleAutoModePlaybackFailure(
        _ report: PlaybackFailureReport,
        identity: AutoModePlaybackRecoveryIdentity,
        episode: TMDBEpisode?,
        playbackContext: EpisodePlaybackContext?
    ) {
        guard report.context.autoMode,
              autoModeRetrySession.matches(identity),
              selectedEpisodeForSearch?.seasonNumber == episode?.seasonNumber,
              selectedEpisodeForSearch?.episodeNumber == episode?.episodeNumber else {
            return
        }
        autoModeRetrySession.recordPlaybackFailure(report)
        selectedEpisodePlaybackContext = playbackContext
        showingSearchResults = true
        Logger.shared.log(
            "TVShowSeasonsSection: Auto Mode playback failed source=\(report.context.sourceName) retry=\(autoModeRetrySession.retryCount); reopening remaining sources",
            type: "Player"
        )
    }

    private func markAsWatched(episode: TMDBEpisode, playbackContext: EpisodePlaybackContext? = nil) {
        guard let tvShow = tvShow else {
            return
        }
        guard playbackContext?.hasTrustedUnitProjection(showID: tvShow.id) != false else { return }
        if let movieID = playbackContext?.unitProjection?.tmdbMovieID {
            ProgressManager.shared.markMovieAsWatched(movieId: movieID, title: episode.name,
                posterURL: selectedSeason?.fullPosterURL ?? tvShow.fullPosterURL, playbackContext: playbackContext)
            return
        }
        ProgressManager.shared.markEpisodeAsWatched(
            showId: tvShow.id,
            seasonNumber: episode.seasonNumber,
            episodeNumber: episode.episodeNumber,
            playbackContext: playbackContext,
            isAnime: isAnime
        )
    }

    private func resetProgress(episode: TMDBEpisode, playbackContext: EpisodePlaybackContext? = nil) {
        guard let tvShow = tvShow else {
            return
        }
        guard playbackContext?.hasTrustedUnitProjection(showID: tvShow.id) != false else { return }
        if let movieID = playbackContext?.unitProjection?.tmdbMovieID {
            ProgressManager.shared.markMovieAsUnwatched(movieId: movieID, title: episode.name, posterURL: tvShow.fullPosterURL)
            return
        }
        ProgressManager.shared.resetEpisodeProgress(
            showId: tvShow.id,
            seasonNumber: episode.seasonNumber,
            episodeNumber: episode.episodeNumber,
            playbackContext: playbackContext
        )
    }

    private func selectSeason(_ season: TMDBSeason, tvShowId: Int) {
#if !os(tvOS)
        if !showingDownloadSheet { cancelDownloadAll() }
#endif
        let wasShowingSpecial = specialEpisodeContext != nil
        specialEpisodeContext = nil
        selectedEpisodePlaybackContext = nil
#if !os(tvOS)
        downloadEpisodePlaybackContext = nil
        downloadAllSpecialContext = nil
#endif
        selectedSeason = season
        if wasShowingSpecial {
            selectedEpisodeForSearch = seasonDetail.flatMap { visibleEpisodes(for: $0).first }
        }
        currentSeasonTitle = isAnime ? (animeSeasonTitles?[season.seasonNumber] ?? season.name) : nil
        loadSeasonDetails(tvShowId: tvShowId, season: season)
    }

    private func loadSeasonDetails(tvShowId: Int, season: TMDBSeason) {
        guard seasonDetail?.seasonNumber != season.seasonNumber || seasonDetail?.id != season.id else {
            currentSeasonTitle = isAnime ? (animeSeasonTitles?[season.seasonNumber] ?? season.name) : nil
            isLoadingSeason = false
            if specialEpisodeContext == nil, let detail = seasonDetail {
                selectedEpisodeForSearch = preferredEpisodeAfterSeasonLoad(detail)
            }
            return
        }
        seasonLoadTask?.cancel()
        seasonLoadGeneration += 1
        let generation = seasonLoadGeneration
        currentSeasonTitle = isAnime ? (animeSeasonTitles?[season.seasonNumber] ?? season.name) : nil
        isLoadingSeason = true
        seasonDetail = nil
        selectedEpisodeForSearch = nil
        selectedEpisodePlaybackContext = nil
#if !os(tvOS)
        downloadEpisodePlaybackContext = nil
#endif

        seasonLoadTask = Task {
            do {

                if isAnime, animeEpisodes != nil {
                    let seasonEpisodes = animeEpisodeContextIndex.episodes(seasonNumber: season.seasonNumber)
                    let detail = try await AniListService.shared.hydrateAnimeSeasonDetail(
                        tmdbShowId: tvShowId,
                        season: season,
                        episodes: seasonEpisodes,
                        tmdbService: tmdbService
                    )

                    await MainActor.run {
                        guard !Task.isCancelled,
                              generation == self.seasonLoadGeneration,
                              self.selectedSeason?.id == season.id else { return }
                        self.seasonDetail = detail
                        self.isLoadingSeason = false
                        self.seasonLoadTask = nil
                        if self.specialEpisodeContext == nil {
                            self.selectedEpisodeForSearch = self.preferredEpisodeAfterSeasonLoad(detail)
                            self.loadEpisodeDubEvidence(for: detail, season: season)
                        }
                    }
                } else {

                    let detail = try await tmdbService.getSeasonDetails(tvShowId: tvShowId, seasonNumber: season.seasonNumber)
                    await MainActor.run {
                        guard !Task.isCancelled,
                              generation == self.seasonLoadGeneration,
                              self.selectedSeason?.id == season.id else { return }
                        self.seasonDetail = detail
                        self.isLoadingSeason = false
                        self.seasonLoadTask = nil
                        if self.specialEpisodeContext == nil {
                            self.selectedEpisodeForSearch = self.preferredEpisodeAfterSeasonLoad(detail)
                            self.loadEpisodeDubEvidence(for: detail, season: season)
                        }
                    }
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard generation == self.seasonLoadGeneration else { return }
                    self.seasonLoadTask = nil
                    self.isLoadingSeason = false
                }
            } catch {
                await MainActor.run {
                    guard generation == self.seasonLoadGeneration else { return }
                    self.seasonLoadTask = nil
                    self.isLoadingSeason = false
                }
            }
        }
    }

    private func preferredEpisodeAfterSeasonLoad(_ detail: TMDBSeasonDetail) -> TMDBEpisode? {
        if let selectedEpisodeForSearch,
           selectedEpisodeForSearch.seasonNumber == detail.seasonNumber,
           let matching = visibleEpisodes(for: detail).first(where: {
               $0.episodeNumber == selectedEpisodeForSearch.episodeNumber
           }) {
            return matching
        }
        return visibleEpisodes(for: detail).first
    }

    private func ensureSeasonDetailsLoaded(tvShowId: Int, season: TMDBSeason, reason: String) {
        if let cachedDetail = seasonDetail,
           cachedDetail.seasonNumber == season.seasonNumber,
           cachedDetail.id == season.id {
            currentSeasonTitle = isAnime ? (animeSeasonTitles?[season.seasonNumber] ?? season.name) : nil
            isLoadingSeason = false
            loadEpisodeDubEvidence(for: cachedDetail, season: season)
            return
        }

        loadSeasonDetails(tvShowId: tvShowId, season: season)
    }

#if !os(tvOS)
    private func startDownloadAllSeason() {
        guard !isDownloadingAll, let detail = activeSeasonDetail else { return }
        downloadFillerPreparationTask?.cancel()
        downloadFillerPreparationTask = nil
        downloadAllSkipFiller = ProfileSettingsStore.active.bool(forKey: DownloadAllFillerPolicy.enabledKey)
        downloadAllGeneration = UUID()
        downloadAllOwner = ProfileManager.shared.activeProfileID
        downloadAllScopeGeneration = ServiceStoreScope.generation
        let downloadGeneration = downloadAllGeneration
        if isAnime,
           specialEpisodeContext == nil, !showUnairedEpisodes,
           detail.episodes.contains(where: { Self.validatedAirDateString($0.airDate) == nil }),
           let tvShow, let selectedSeason {
            let sourceEpisodes = animeEpisodeContextIndex.episodes(seasonNumber: selectedSeason.seasonNumber)
            guard !sourceEpisodes.isEmpty else {
                downloadPreparationError = "Eclipse could not load the episode air dates. Try again when episode details are available."
                return
            }
            seasonLoadTask?.cancel()
            seasonLoadGeneration += 1
            let generation = seasonLoadGeneration
            isLoadingSeason = true
            isDownloadingAll = true
            seasonLoadTask = Task {
                do {
                    var replacements: [Int: TMDBEpisode] = [:]
                    for start in stride(from: 0, to: sourceEpisodes.count, by: episodePageSize) {
                        try Task.checkCancellation()
                        let end = min(start + episodePageSize, sourceEpisodes.count)
                        let hydrated = try await AniListService.shared.hydrateAnimeSeasonDetail(
                            tmdbShowId: tvShow.id,
                            season: selectedSeason,
                            episodes: Array(sourceEpisodes[start..<end]),
                            tmdbService: tmdbService
                        )
                        for episode in hydrated.episodes { replacements[episode.episodeNumber] = episode }
                    }
                    let merged = TMDBSeasonDetail(
                        id: detail.id,
                        name: detail.name,
                        overview: detail.overview,
                        posterPath: detail.posterPath,
                        seasonNumber: detail.seasonNumber,
                        airDate: detail.airDate,
                        episodes: detail.episodes.map { replacements[$0.episodeNumber] ?? $0 }
                    )
                    await MainActor.run {
                        guard !Task.isCancelled, generation == self.seasonLoadGeneration,
                              downloadGeneration == self.downloadAllGeneration, self.isDownloadAllCurrent,
                              self.selectedSeason?.id == selectedSeason.id else { return }
                        self.seasonDetail = merged
                        self.isLoadingSeason = false
                        self.isDownloadingAll = false
                        self.seasonLoadTask = nil
                        self.prepareDownloadAllSeason(merged)
                    }
                } catch {
                    await MainActor.run {
                        guard generation == self.seasonLoadGeneration,
                              downloadGeneration == self.downloadAllGeneration, self.isDownloadAllCurrent else { return }
                        self.isLoadingSeason = false
                        self.isDownloadingAll = false
                        self.seasonLoadTask = nil
                        if !(error is CancellationError) {
                            self.downloadPreparationError = "Eclipse could not load the episode air dates. Nothing was queued. Please try again."
                        }
                    }
                }
            }
            return
        }
        prepareDownloadAllSeason(detail)
    }

    private func prepareDownloadAllSeason(_ detail: TMDBSeasonDetail) {
        guard isDownloadAllCurrent else { return }
        guard downloadAllSkipFiller, isAnime, specialEpisodeContext == nil else {
            beginDownloadAllSeason(detail)
            return
        }
        let generation = downloadAllGeneration
        let seasonID = selectedSeason?.id
        let providerID = animeSeasonAniListIds[detail.seasonNumber]
        isDownloadingAll = true
        downloadFillerPreparationTask = Task { @MainActor in
            await loadFillerMarkersForSelectedSeason()
            guard !Task.isCancelled, generation == downloadAllGeneration, isDownloadAllCurrent else { return }
            downloadFillerPreparationTask = nil
            guard selectedSeason?.id == seasonID,
                  animeSeasonAniListIds[detail.seasonNumber] == providerID,
                  specialEpisodeContext == nil else {
                cancelDownloadAll()
                return
            }
            beginDownloadAllSeason(detail)
        }
    }

    private func beginDownloadAllSeason(_ detail: TMDBSeasonDetail) {
        guard isDownloadAllCurrent else { return }
        let episodes = visibleEpisodes(for: detail)
        guard !episodes.isEmpty else {
            cancelDownloadAll()
            return
        }
        let episodesToDownload = episodes.filter { !shouldSkipDownloadAllEpisode($0) }
        guard let first = episodesToDownload.first else {
            isDownloadingAll = false
            downloadAllQueue.removeAll()
            downloadAllSpecialContext = nil
            downloadEpisodePlaybackContext = nil
            Logger.shared.log("Download All skipped: every episode is already downloaded, queued, or excluded as filler for \(activeSeasonTitle ?? "season")", type: "Download")
            return
        }

        isDownloadingAll = true
        downloadAllQueue = Array(episodesToDownload.dropFirst())
        downloadAllSpecialContext = specialEpisodeContext
        downloadEpisode = first
        selectedEpisodeForSearch = first
        let context = playbackContext(for: first)
        selectedEpisodePlaybackContext = context
        downloadEpisodePlaybackContext = context
        showingDownloadSheet = true
    }

    private func showNextDownloadSheet() {
        guard isDownloadingAll, isDownloadAllCurrent else { return }
        while !downloadAllQueue.isEmpty {
            let next = downloadAllQueue.removeFirst()
            guard !shouldSkipDownloadAllEpisode(next) else {
                continue
            }

            downloadEpisode = next
            selectedEpisodeForSearch = next
            let context = downloadAllSpecialContext?.playbackContext(for: next) ?? playbackContext(for: next)
            selectedEpisodePlaybackContext = context
            downloadEpisodePlaybackContext = context
            showingDownloadSheet = true
            return
        }

        isDownloadingAll = false
        downloadAllSpecialContext = nil
        downloadEpisodePlaybackContext = nil
    }

    private var isDownloadAllCurrent: Bool {
        downloadAllOwner == ProfileManager.shared.activeProfileID
            && downloadAllScopeGeneration == ServiceStoreScope.generation
    }

    private func cancelDownloadAll() {
        downloadFillerPreparationTask?.cancel()
        downloadFillerPreparationTask = nil
        downloadAllSkipFiller = false
        downloadAllGeneration = UUID()
        downloadAllOwner = nil
        downloadAllScopeGeneration = nil
        downloadAllQueue.removeAll()
        downloadAllSpecialContext = nil
        downloadEpisodePlaybackContext = nil
        downloadPreparationError = nil
        downloadWasEnqueued = false
        downloadWasSkipped = false
        isDownloadingAll = false
    }

    private func shouldSkipDownloadAllEpisode(_ episode: TMDBEpisode) -> Bool {
        if DownloadAllFillerPolicy.shouldSkip(classification(for: episode), enabled: downloadAllSkipFiller) {
            return true
        }
        guard let tvShow else { return false }
        let context = downloadAllSpecialContext?.playbackContext(for: episode)
            ?? playbackContext(for: episode)
        if downloadManager.completedEpisodeDownloadItem(
            tmdbId: tvShow.id,
            seasonNumber: episode.seasonNumber,
            episodeNumber: episode.episodeNumber,
            playbackContext: context
        ) != nil {
            return true
        }

        guard let item = downloadManager.activeEpisodeDownloadItem(
            tmdbId: tvShow.id,
            seasonNumber: episode.seasonNumber,
            episodeNumber: episode.episodeNumber,
            playbackContext: context
        ) else {
            return false
        }
        return item.status == .queued || item.status == .downloading || item.status == .paused
    }
#endif
}
