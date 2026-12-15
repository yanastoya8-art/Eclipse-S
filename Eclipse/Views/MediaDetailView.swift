//
//  MediaDetailView.swift
//  Sora
//
//  Created by Francesco on 07/08/25.
//

import SwiftUI
import Kingfisher
import AVKit
#if os(iOS)
import Photos
import UIKit
#endif

#if os(iOS)
/// Disables the backing scroll view's rubber-band bounce for immersive media
/// detail screens. SwiftUI's ScrollBounceBehavior has no `.never` case.
private struct MediaDetailNoBounceConfigurator: UIViewRepresentable {
    func makeUIView(context: Context) -> MediaDetailNoBounceView {
        MediaDetailNoBounceView(frame: .zero)
    }

    func updateUIView(_ uiView: MediaDetailNoBounceView, context: Context) {}
}

private final class MediaDetailNoBounceView: UIView {
    override func didMoveToWindow() {
        super.didMoveToWindow()
        disableAncestorScrollBounce()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        disableAncestorScrollBounce()
    }

    private func disableAncestorScrollBounce() {
        var ancestor = superview
        while let view = ancestor {
            if let scrollView = view as? UIScrollView {
                // SwiftUI can wrap the detail surface in more than one scroll
                // view (notably with nested readers/containers). Disabling only
                // the nearest one still lets the outer scroll view rubber-band,
                // pulling the hero away from the top edge and exposing a blank
                // gap. Disable bounce on every ancestor scroll surface.
                scrollView.bounces = false
                scrollView.alwaysBounceVertical = false
                scrollView.alwaysBounceHorizontal = false
                if #available(iOS 11.0, *) {
                    scrollView.contentInsetAdjustmentBehavior = .never
                }
            }
            ancestor = view.superview
        }
    }
}
#endif

private extension View {
    @ViewBuilder
    func mediaDetailNoBounce() -> some View {
        #if os(iOS)
        self.background(
            MediaDetailNoBounceConfigurator()
                .frame(width: 0, height: 0)
        )
        #else
        self
        #endif
    }
}

private struct ScrollClipModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, tvOS 17.0, macOS 14.0, *) {
            content.scrollClipDisabled()
        } else {
            content
        }
    }
}

struct MediaDetailInitialNotificationSelection: Equatable {
    enum Kind: Equatable {
        case episode
        case batch
        case season
    }

    let id: String
    let kind: Kind
    let source: LocalNotificationMediaSource?
    let sourceMediaID: Int?
    let seasonNumber: Int?
    let episodeNumber: Int?
    let isAnimeSpecial: Bool
    let seasonLabel: String?

#if !os(tvOS)
    init(_ target: LocalNotificationNavigationTarget) {
        id = target.id
        switch target.kind {
        case .episode, .scheduleFallback: kind = .episode
        case .batch: kind = .batch
        case .season: kind = .season
        }
        source = target.source
        sourceMediaID = target.sourceMediaID
        seasonNumber = target.seasonNumber
        episodeNumber = target.episodeNumber
        isAnimeSpecial = target.isAnimeSpecial
        seasonLabel = target.seasonLabel
    }
#endif
}

private struct MediaDetailHeroContentHeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

enum MediaDetailEpisodeAnchor {
    static func id(for episode: TMDBEpisode) -> String {
        "episode-\(episode.seasonNumber)-\(episode.episodeNumber)-\(episode.id)"
    }
}

#if os(iOS)
private struct StillPhotoSaveNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let offersSettings: Bool
}

private enum StillPhotoSaveError: LocalizedError {
    case invalidURL
    case invalidResponse
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "The still image URL is invalid."
        case .invalidResponse:
            return "The downloaded file was not a valid image."
        case .httpStatus(let status):
            return "The image server returned HTTP \(status)."
        }
    }
}
#endif

private final class MediaDetailCacheStore {
    static let shared = MediaDetailCacheStore()

    struct CachedDetail {
        let movieDetail: TMDBMovieDetail?
        let tvShowDetail: TMDBTVShowWithSeasons?
        let selectedSeason: TMDBSeason?
        let seasonDetail: TMDBSeasonDetail?
        let synopsis: String
        var romajiTitle: String?
        var logoURL: String?
        var alternatePosterURL: String?
        var optionalPresentationIsComplete = false
        var alternatePosterWasResolved = false
        let isAnimeShow: Bool
        let animeRating: AnimeMetadataRating?
        let animeGenres: [String]
        let anilistEpisodes: [AniListEpisode]?
        let animeSeasonTitles: [Int: String]?
        let animeSeasonRomajiTitles: [Int: String]
        let animeSeasonAniListIds: [Int: Int]
        let animeSeasonKitsuIds: [Int: Int]
        let animeProviderAliases: [Int: Int]
        let animeSpecialEntries: [AniListSpecialSearchEntry]
        let animeSpecialsAreComplete: Bool
        var castMembers: [TMDBCastMember]
        let timestamp: Date
    }

    private var cache: [String: CachedDetail] = [:]
    private var accessOrder: [String] = []
    private let lock = NSLock()
    private let ttl: TimeInterval = 300
    private let maximumEntryCount = 8
    private let maximumEpisodeCost = 3_000

    func get(key: String) -> CachedDetail? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = cache[key] else {
            return nil
        }
        guard Date().timeIntervalSince(entry.timestamp) < ttl else {
            cache[key] = nil
            accessOrder.removeAll { $0 == key }
            return nil
        }
        touch(key)
        return entry
    }

    func set(key: String, detail: CachedDetail) {
        lock.lock()
        defer { lock.unlock() }
        cache[key] = detail
        touch(key)
        evictIfNeeded()
    }

    func remove(key: String) {
        lock.lock()
        defer { lock.unlock() }
        cache[key] = nil
        accessOrder.removeAll { $0 == key }
    }

    func updateSpecialEntries(
        key: String,
        entries: [AniListSpecialSearchEntry],
        providerAliases: [Int: Int]
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard let existing = cache[key] else { return }
        cache[key] = CachedDetail(
            movieDetail: existing.movieDetail,
            tvShowDetail: existing.tvShowDetail,
            selectedSeason: existing.selectedSeason,
            seasonDetail: existing.seasonDetail,
            synopsis: existing.synopsis,
            romajiTitle: existing.romajiTitle,
            logoURL: existing.logoURL,
            alternatePosterURL: existing.alternatePosterURL,
            optionalPresentationIsComplete: existing.optionalPresentationIsComplete,
            alternatePosterWasResolved: existing.alternatePosterWasResolved,
            isAnimeShow: existing.isAnimeShow,
            animeRating: existing.animeRating,
            animeGenres: existing.animeGenres,
            anilistEpisodes: existing.anilistEpisodes,
            animeSeasonTitles: existing.animeSeasonTitles,
            animeSeasonRomajiTitles: existing.animeSeasonRomajiTitles,
            animeSeasonAniListIds: existing.animeSeasonAniListIds,
            animeSeasonKitsuIds: existing.animeSeasonKitsuIds,
            animeProviderAliases: providerAliases,
            animeSpecialEntries: entries,
            animeSpecialsAreComplete: true,
            castMembers: existing.castMembers,
            timestamp: Date()
        )
        touch(key)
        evictIfNeeded()
    }

    func updateOptionalPresentation(
        key: String,
        romajiTitle: String?,
        logoURL: String?,
        alternatePosterURL: String?,
        castMembers: [TMDBCastMember],
        isComplete: Bool,
        alternatePosterWasResolved: Bool
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard var existing = cache[key] else { return }
        if isComplete {
            existing.romajiTitle = romajiTitle
            existing.logoURL = logoURL
            existing.castMembers = castMembers
        } else {
            if let romajiTitle { existing.romajiTitle = romajiTitle }
            if let logoURL { existing.logoURL = logoURL }
            if !castMembers.isEmpty { existing.castMembers = castMembers }
        }
        existing.optionalPresentationIsComplete = existing.optionalPresentationIsComplete || isComplete
        if alternatePosterWasResolved || !existing.alternatePosterWasResolved {
            existing.alternatePosterURL = alternatePosterURL
            existing.alternatePosterWasResolved = alternatePosterWasResolved
        }
        cache[key] = existing
    }

    private func touch(_ key: String) {
        accessOrder.removeAll { $0 == key }
        accessOrder.append(key)
    }

    private func episodeCost(of detail: CachedDetail) -> Int {
        let regular = detail.anilistEpisodes?.count
            ?? detail.seasonDetail?.episodes.count
            ?? 0
        let specials = RemoteMediaNumericBoundary.saturatingNonnegativeSum(
            detail.animeSpecialEntries.map(\.episodeCount)
        )
        return RemoteMediaNumericBoundary.saturatingNonnegativeSum([regular, specials])
    }

    private func evictIfNeeded() {
        let cutoff = Date().addingTimeInterval(-ttl)
        let expiredKeys = cache.compactMap { element in
            element.value.timestamp < cutoff ? element.key : nil
        }
        for key in expiredKeys {
            cache[key] = nil
        }
        if !expiredKeys.isEmpty {
            let expired = Set(expiredKeys)
            accessOrder.removeAll { expired.contains($0) }
        }

        func totalEpisodeCost() -> Int {
            RemoteMediaNumericBoundary.saturatingNonnegativeSum(
                cache.values.map(episodeCost(of:))
            )
        }
        while accessOrder.count > 1,
              (cache.count > maximumEntryCount
                  || totalEpisodeCost() > maximumEpisodeCost),
              let oldest = accessOrder.first {
            accessOrder.removeFirst()
            cache[oldest] = nil
        }
    }
}

struct MediaDetailView: View {
    let searchResult: TMDBSearchResult
    private let preloadedArtworkURL: String?
    private let initialNotificationSelection: MediaDetailInitialNotificationSelection?
    private let trackerPlaybackIntent: TrackerLibraryPlaybackIntent?

    init(
        searchResult: TMDBSearchResult,
        preloadedArtworkURL: String? = nil,
        initialNotificationSelection: MediaDetailInitialNotificationSelection? = nil,
        trackerPlaybackIntent: TrackerLibraryPlaybackIntent? = nil
    ) {
        self.searchResult = searchResult
        self.preloadedArtworkURL = preloadedArtworkURL
        self.initialNotificationSelection = initialNotificationSelection
        self.trackerPlaybackIntent = trackerPlaybackIntent
    }

    var body: some View {
        MediaDetailContentView(
            searchResult: searchResult,
            preloadedArtworkURL: preloadedArtworkURL,
            initialNotificationSelection: initialNotificationSelection,
            trackerPlaybackIntent: trackerPlaybackIntent
        )
    }
}

struct MediaDetailContentView: View {
#if os(tvOS)
    private enum TVDetailFocus: Hashable {
        case loading
        case error
        case content
        case play
        case collection
        case bookmark
    }
#endif

    let searchResult: TMDBSearchResult
    let preloadedArtworkURL: String?
    private let initialNotificationSelection: MediaDetailInitialNotificationSelection?
    private let trackerPlaybackIntent: TrackerLibraryPlaybackIntent?

    @AppStorage("catalogHideUnairedEpisodes", store: .standard) private var hideUnairedEpisodes = true
    @StateObject private var tmdbService = TMDBService.shared
    @StateObject private var tmdbMaturityRatingStore = TMDBMaturityRatingStore.shared
    @StateObject private var trackerManager = TrackerManager.shared
    @State private var movieDetail: TMDBMovieDetail?
    @State private var tvShowDetail: TMDBTVShowWithSeasons?
    @State private var databaseCatalogueDetail: TMDBSearchResult?
    @State private var supplementalTMDBCatalogueEpisodes: [TMDBCatalogueEpisode] = []
    @State private var supplementalTMDBCatalogueSeasons: [TMDBCatalogueSeason] = []
    @State private var selectedSeason: TMDBSeason?
    @State private var seasonDetail: TMDBSeasonDetail?
    @State private var isLoading = true
    @State private var isShowingSearchResultPreview = false
    @State private var errorMessage: String?
    @State private var ambientColor: Color = Color.black
    @State private var scrollOffset: CGFloat = 0
    @State private var showFullSynopsis: Bool = false
    @State private var showFullMetadata: Bool = true
    @State private var synopsis: String = ""
    @State private var isBookmarked: Bool = false
    @State private var showingSearchResults = false
    @State private var nextEpisodePlaybackContextOverride: EpisodePlaybackContext?
    @State private var nextEpisodeResolvedTargetOverride: ResolvedNextEpisodeTarget?
    @State private var nextEpisodeNotificationRoute = UUID()
#if !os(tvOS)
    @State private var showingDownloadSheet = false
    @State private var showingNotificationOptions = false
#endif
    @State private var showingAddToCollection = false
    @State private var selectedEpisodeForSearch: TMDBEpisode?
    @State private var trackerPlaybackEpisode: TMDBEpisode?
    @State private var trackerPlaybackSpecial: SpecialEpisodeListContext?
    @State private var trackerPlaybackContext: EpisodePlaybackContext?
    @State private var trackerPlaybackMovieCaughtUp = false
    @State private var trackerPlaybackResolvedAt: Date?
    @State private var trackerPlaybackSnapshot: TrackerLibraryPlaybackSnapshot?
    @State private var trackerPlaybackLoading = false
    @State private var trackerPlaybackWaitingForMetadata = false
    @State private var trackerPlaybackNotice: String?
    @State private var showingTrackerPlaybackNotice = false
    @State private var trackerPlaybackTask: Task<Void, Never>?
    @State private var trackerPlaybackGeneration = UUID()
    @State private var trackerPlaybackPresentationGeneration = UUID()
    @State private var romajiTitle: String?
    @State private var logoURL: String?
    @State private var resolvedHeroBackdropURL: String?
    @AppStorage(MediaDetailRatingNotesPositionSettings.portraitOffsetKey)
    private var portraitRatingNotesOffset = MediaDetailRatingNotesPositionSettings.defaultPortraitOffset
    @AppStorage(MediaDetailRatingNotesPositionSettings.landscapeOffsetKey)
    private var landscapeRatingNotesOffset = MediaDetailRatingNotesPositionSettings.defaultLandscapeOffset
    @AppStorage(MediaDetailTitleLogoPositionSettings.verticalPositionKey)
    private var titleLogoVerticalPosition = MediaDetailTitleLogoPositionSettings.defaultVerticalPosition
    @AppStorage(MediaDetailTitleLogoAppearanceSettings.sizeKey)
    private var detailTitleLogoSize = MediaDetailTitleLogoAppearanceSettings.defaultSize
    @AppStorage(MediaDetailTitleLogoAppearanceSettings.weightKey)
    private var detailTitleLogoWeight = MediaDetailTitleLogoAppearanceSettings.defaultWeight
    @AppStorage(MediaDetailHeroContentPositionSettings.actionsOffsetKey)
    private var heroActionsVerticalOffset = MediaDetailHeroContentPositionSettings.defaultActionsOffset
    @AppStorage(MediaDetailHeroContentPositionSettings.synopsisOffsetKey)
    private var heroSynopsisVerticalOffset = MediaDetailHeroContentPositionSettings.defaultSynopsisOffset
    @AppStorage(LandscapeMediaDetailAppearanceSettings.logoPositionKey)
    private var landscapeTitleLogoVerticalPosition = LandscapeMediaDetailAppearanceSettings.defaultLogoPosition
    @AppStorage(LandscapeMediaDetailAppearanceSettings.logoHorizontalPositionKey)
    private var landscapeTitleLogoHorizontalPosition = LandscapeMediaDetailAppearanceSettings.defaultLogoHorizontalPosition
    @AppStorage(LandscapeMediaDetailAppearanceSettings.logoSizeKey)
    private var landscapeTitleLogoSize = LandscapeMediaDetailAppearanceSettings.defaultLogoSize
    @AppStorage(LandscapeMediaDetailAppearanceSettings.logoWeightKey)
    private var landscapeTitleLogoWeight = LandscapeMediaDetailAppearanceSettings.defaultLogoWeight
    @AppStorage(LandscapeMediaDetailAppearanceSettings.actionsOffsetKey)
    private var landscapeHeroActionsVerticalOffset = LandscapeMediaDetailAppearanceSettings.defaultActionsOffset
    @AppStorage(LandscapeMediaDetailAppearanceSettings.synopsisOffsetKey)
    private var landscapeHeroSynopsisVerticalOffset = LandscapeMediaDetailAppearanceSettings.defaultSynopsisOffset
    @AppStorage(LandscapeMediaDetailAppearanceSettings.contentHorizontalOffsetKey)
    private var landscapeContentHorizontalOffset = LandscapeMediaDetailAppearanceSettings.defaultContentHorizontalOffset
    @AppStorage("mediaDetailPortraitHeroBleedIntensity")
    private var portraitHeroBleedIntensity = 1.0
    @AppStorage("mediaDetailLandscapeHeroBleedIntensity")
    private var landscapeHeroBleedIntensity = LandscapeMediaDetailAppearanceSettings.defaultHeroBleedIntensity
    @AppStorage("mediaDetailLandscapeHeroHorizontalStretch")
    private var landscapeHeroHorizontalStretch = LandscapeMediaDetailAppearanceSettings.defaultHeroHorizontalStretch
    @AppStorage("mediaDetailLandscapeHeroVerticalStretch")
    private var landscapeHeroVerticalStretch = LandscapeMediaDetailAppearanceSettings.defaultHeroVerticalStretch

    private var activeTitleLogoPosition: Double {
        usesLandscapeDetailComposition ? landscapeTitleLogoVerticalPosition : titleLogoVerticalPosition
    }
    private var activeTitleLogoHorizontalPosition: Double {
        usesLandscapeDetailComposition ? landscapeTitleLogoHorizontalPosition : 0
    }
    private var activeTitleLogoSize: Double {
        usesLandscapeDetailComposition ? landscapeTitleLogoSize : detailTitleLogoSize
    }
    private var activeTitleLogoWeight: Double {
        usesLandscapeDetailComposition ? landscapeTitleLogoWeight : detailTitleLogoWeight
    }
    private var activeHeroActionsOffset: Double {
        usesLandscapeDetailComposition ? landscapeHeroActionsVerticalOffset : heroActionsVerticalOffset
    }
    private var activeHeroSynopsisOffset: Double {
        usesLandscapeDetailComposition ? landscapeHeroSynopsisVerticalOffset : heroSynopsisVerticalOffset
    }
    @State private var alternatePosterURL: String?
    @State private var tvMazePosterURL: String?
    @State private var isAnimeShow = false
    @State private var animeRating: AnimeMetadataRating?
    @State private var animeMetadata: AniListAnimeWithSeasons?
    @State private var animeAniListGenreLabels: [String] = []
    @State private var animeMALGenreLabels: [String] = []
    @State private var animeGenreLabels: [String] = []
    @State private var animeGenreLoadTask: Task<Void, Never>?
    @State private var animeGenreLoadID: Int?
    @State private var anilistEpisodes: [AniListEpisode]? = nil
    @State private var animeSeasonTitles: [Int: String]? = nil
    @State private var animeSeasonRomajiTitles: [Int: String] = [:]
    @State private var animeSeasonAniListIds: [Int: Int] = [:]
    @State private var animeSeasonKitsuIds: [Int: Int] = [:]
    @State private var animeProviderAliases: [Int: Int] = [:]
    @AppStorage("catalogHideAnimeSpecialsAndOVAs", store: .standard) private var hideAnimeSpecialsAndOVAs = true
    @State private var animeSpecialEntries: [AniListSpecialSearchEntry] = []
    @State private var isLoadingAnimeSpecials = false
    @State private var selectedSpecialEpisodeContext: SpecialEpisodeListContext?
    @State private var specialSearchRequest: AnimeSpecialSearchRequest?
    @State private var nextEpisodePresentationToken = 0
    @State private var playSheetRequestId = UUID()
    @StateObject private var autoModeRetrySession = AutoModeRetrySession()

    @State private var castMembers: [TMDBCastMember] = []
    @State private var detailStills: [TMDBImage] = []
#if os(iOS)
    @State private var savingStillURL: String?
    @State private var stillPhotoSaveNotice: StillPhotoSaveNotice?
#endif
    @State private var detailTrailers: [TMDBVideo] = []
    @State private var similarTitles: [TMDBSearchResult] = []
    @State private var isLoadingExperimentalExtras = false
    @State private var isLoadingSimilarTitles = false
    @State private var similarTitlesLoadFailed = false
    @State private var traktComments: [TraktCommentReview] = []
    @State private var traktRating: TraktMediaRating?
    @State private var animeAgeCertification: MaturityRating?
    @State private var animeAgeRatingRequestID = UUID()
    @State private var isLoadingTraktComments = false
    @State private var hasLoadedContent = false
    @State private var episodeMaintenanceTriggeredIdentity: String?
    @State private var detailViewportSize: CGSize = .zero
    @State private var measuredHeroHeaderContentHeight: CGFloat = 0
    @State private var isDetailVisible = false
    @State private var detailLoadedLanguage: String?
    @State private var detailLoadedIdentity: String?
    @State private var detailLoadTask: Task<Void, Never>?
    @State private var optionalPresentationTask: Task<Void, Never>?
    @State private var optionalPresentationGeneration = UUID()
    @State private var optionalPresentationIsComplete = false
    @State private var titleArtworkLookupComplete = false
    @State private var alternatePosterWasResolved = false
    @State private var optionalPresentationCacheWritable = false
#if DEBUG
    @State private var posterAuditSelectorIsPending = false
    @State private var posterAuditCacheHit = false
#endif
    @State private var specialsLoadTask: Task<Void, Never>?
    @State private var traktFeatureLoadTask: Task<Void, Never>?
    @State private var experimentalExtrasLoadTask: Task<Void, Never>?
    @State private var similarTitlesLoadTask: Task<Void, Never>?
    @State private var animeStructureRevalidationTask: Task<Void, Never>?
    @State private var specialsLoadGeneration = 0
    @State private var detailContentRefreshTick = 0
    @State private var handledNotificationSelectionID: String?
    @State private var notificationEpisodeScrollGeneration = 0
    @State private var scrollsToEpisodeSection = false
    @State private var trackerEpisodeChooserRevealed = false
    @State private var trackerEpisodeChooserGeneration = UUID()
    @State private var trackerEpisodeChooserTask: Task<Void, Never>?
    @State private var notificationRouteNotice: String?
#if os(tvOS)
    @Environment(\.resetFocus) private var resetTVFocus
    @FocusState private var tvDetailFocus: TVDetailFocus?
    @State private var showingTVNoSourcesGuidance = false
    @Namespace private var tvDetailFocusScope
    @Namespace private var tvEpisodeChooserFocusScope
    @FocusState private var tvFocusedCastIndex: Int?
    @FocusState private var tvFocusedStillIndex: Int?
    @FocusState private var tvFocusedTraktCommentID: Int?
#endif

    @StateObject private var serviceManager = ServiceManager.shared
    @StateObject private var stremioManager = StremioAddonManager.shared
#if (os(iOS) && !targetEnvironment(macCatalyst)) || os(tvOS) || os(macOS)
    @StateObject private var skyStreamPluginManager = SkyStreamPluginManager.shared
    @StateObject private var nuvioPluginManager = NuvioPluginManager.shared
#endif
#if !os(tvOS)
    private let downloadManager = DownloadManager.shared
    @ObservedObject private var downloadAvailability = DownloadManager.shared.availability
    @ObservedObject private var localNotificationManager = LocalNotificationManager.shared
#endif
    @ObservedObject private var libraryManager = LibraryManager.shared
    @ObservedObject private var theme = EclipseTheme.shared
    @StateObject private var accentManager = AccentColorManager.shared
    private let progressManager = ProgressManager.shared
    private static let notificationEpisodesAnchor = "media-detail-notification-episodes"

    @Environment(\.presentationMode) var presentationMode
    @Environment(\.eclipseVerticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase
#if os(macOS)
    @Environment(\.accessibilityReduceMotion) private var macReduceMotion
#endif
    @AppStorage("tmdbLanguage") private var selectedLanguage = "en-US"
    @AppStorage("mediaDetailElementOrder") private var mediaDetailElementOrder = MediaDetailElement.defaultOrderRawValue
    @AppStorage("mediaDetailHiddenElements") private var mediaDetailHiddenElements = ""
    @AppStorage("showCastSection") private var legacyShowCastSection = false
    @AppStorage(MediaDetailPlatformDefaults.seasonMenuKey) private var useSeasonMenu = MediaDetailPlatformDefaults.prefersCompactSeasonMenu
    @AppStorage(MediaDetailAgeRatingSettings.enabledKey) private var mediaDetailAgeRatingEnabled = MediaDetailAgeRatingSettings.defaultEnabled
    @AppStorage(MediaDetailSimilarTitlesSettings.enabledKey) private var mediaDetailSimilarTitlesEnabled = MediaDetailSimilarTitlesSettings.defaultEnabled
    @AppStorage(ExperimentalMediaDesignPreset.storageKey) private var experimentalDesignPreset = ExperimentalMediaDesignPreset.defaultValue.rawValue
    @AppStorage(ExperimentalHeroBleedLevel.storageKey) private var experimentalHeroBleedLevel = ExperimentalHeroBleedLevel.defaultValue.rawValue
    private let nextEpisodeSheetPresentationDelay: TimeInterval = 1.2

    init(
        searchResult: TMDBSearchResult,
        preloadedArtworkURL: String? = nil,
        initialNotificationSelection: MediaDetailInitialNotificationSelection? = nil,
        trackerPlaybackIntent: TrackerLibraryPlaybackIntent? = nil
    ) {
        self.searchResult = searchResult
        self.preloadedArtworkURL = preloadedArtworkURL
        self.initialNotificationSelection = initialNotificationSelection
        self.trackerPlaybackIntent = trackerPlaybackIntent
    }

    private var detailViewportHeight: CGFloat {
        detailViewportSize.height > 0 ? detailViewportSize.height : EclipseViewport.bounds.height
    }

    private var detailViewportWidth: CGFloat {
        detailViewportSize.width > 0 ? detailViewportSize.width : EclipseViewport.bounds.width
    }

    /// GeometryReader is hosted inside NavigationStack's safe-area layout,
    /// while the detail ScrollView deliberately extends under the status bar
    /// and across the landscape side insets. Measure the full container bounds
    /// so hero sizing and poster decoding use the same bounds as that
    /// edge-to-edge ScrollView.
    private func fullBleedViewportSize(for geometry: GeometryProxy) -> CGSize {
        let insets = geometry.safeAreaInsets
        return CGSize(
            width: geometry.size.width + insets.leading + insets.trailing,
            height: geometry.size.height + insets.top + insets.bottom
        )
    }

    private var usesLandscapeDetailComposition: Bool {
#if os(macOS)
        false
#else
        let viewport = detailViewportSize == .zero ? EclipseViewport.bounds.size : detailViewportSize
        return viewport.width > viewport.height
#endif
    }

    private var wideDetailContentMaxWidth: CGFloat {
        min(max(detailViewportWidth * 0.82, 640), 1_120)
    }

    private var usesWideDetailLayout: Bool {
#if os(macOS)
        (detailViewportSize == .zero ? EclipseViewport.bounds.size : detailViewportSize).width >= 1000
#else
        // Use the wide composition on iPad and whenever an iPhone is rotated
        // into landscape. GeometryReader updates this size on rotation.
        let viewport = detailViewportSize == .zero ? EclipseViewport.bounds.size : detailViewportSize
        return isIPad || viewport.width > viewport.height
#endif
    }

    private var atmosphereColor: Color {
        theme.atmosphereColor(dominant: ambientColor)
    }

    private var heroBlendColor: Color {
        theme.heroBlendColor(dominant: ambientColor)
    }

    private var heroBleedColor: Color? {
        EclipseTheme.usableDominant(ambientColor)
    }

    private var mediaDetailHeroBleedColor: Color? {
        // Use the same extracted artwork colour in both orientations. The
        // landscape layout must not substitute the theme's generic blend tint.
        heroBleedColor
    }

    private var mediaDetailHeroBleedTail: CGFloat {
        guard usesWideDetailLayout else { return heroSectionHeight * 0.62 }
        // Keep the colour bleed visible in landscape, but scale its tail to
        // the shorter viewport instead of forcing a 680pt minimum extension.
        if usesLandscapeDetailComposition {
            return min(max(detailViewportHeight * 0.84, 340), 600)
        }
        return min(max(detailViewportHeight * 0.78, 680), 900)
    }

    private var mediaDetailHeroBleedStrength: Double {
        let orientationIntensity = usesLandscapeDetailComposition
            ? landscapeHeroBleedIntensity
            : portraitHeroBleedIntensity
        let maximumIntensity = usesLandscapeDetailComposition ? 3.5 : 2.0
        let configuredStrength = min(max(orientationIntensity, 0), maximumIntensity)
        guard usesWideDetailLayout, configuredStrength > 0.001 else { return configuredStrength }
        return usesLandscapeDetailComposition
            ? min(max(configuredStrength * 1.48, 0), 4.2)
            : min(max(configuredStrength * 1.18, 0), 2.4)
    }

    private var designMetrics: ExperimentalMediaDesignMetrics {
        ExperimentalMediaDesignMetrics(
            preset: ExperimentalMediaDesignPreset(rawValue: experimentalDesignPreset) ?? ExperimentalMediaDesignPreset.defaultValue,
            heroBleedLevel: ExperimentalHeroBleedLevel(rawValue: experimentalHeroBleedLevel) ?? ExperimentalHeroBleedLevel.defaultValue
        )
    }

    private var backgroundScrollOffset: CGFloat {
#if os(iOS)
        usesWideDetailLayout ? 0 : scrollOffset
#else
        scrollOffset
#endif
    }

    private var scrollOffsetUpdateThreshold: CGFloat {
        ExperimentalFeatureState.isEnabledAtLaunch ? designMetrics.scrollOffsetThreshold : 8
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
        let date = searchResult.isMovie
            ? (movieDetail?.releaseDate ?? searchResult.releaseDate)
            : (tvShowDetail?.firstAirDate ?? searchResult.firstAirDate)
        guard let date else { return nil }
        return Int(date.prefix(4))
    }

    private var exactRegularAnimeSeedAniListId: Int? {
        if initialNotificationSelection?.source == .anime,
           initialNotificationSelection?.isAnimeSpecial != true,
           let seed = initialNotificationSelection?.sourceMediaID,
           seed != 0 {
            return seed
        }
        return nil
    }

    private var hasExactAnimeNavigationContext: Bool {
        exactRegularAnimeSeedAniListId != nil
            || searchResult.animeIdentitySeed != nil
            || initialNotificationSelection?.source == .anime
            || initialNotificationSelection?.isAnimeSpecial == true
    }

    private var exactSpecialAnimeSeedAniListId: Int? {
        if initialNotificationSelection?.isAnimeSpecial == true,
           let id = initialNotificationSelection?.sourceMediaID,
           id != 0 {
            return id
        }
        return nil
    }

    private var exactAnimeNavigationSeedAniListId: Int? {
        if initialNotificationSelection?.source == .anime,
           let id = initialNotificationSelection?.sourceMediaID,
           id != 0 {
            return id
        }
        if initialNotificationSelection?.isAnimeSpecial == true,
           let id = initialNotificationSelection?.sourceMediaID,
           id != 0 {
            return id
        }
        return nil
    }

    private static func animeProviderAliasMap(
        seasons: [AniListSeasonWithPoster],
        specials: [AniListSpecialSearchEntry] = []
    ) -> [Int: Int] {
        var aliases: [Int: Int] = [:]

        func register(rawID: Int, canonicalAniListID: Int?, malID: Int?) {
            guard let canonicalID = canonicalAniListID
                    ?? (rawID > 0 ? rawID : nil),
                  canonicalID > 0 else { return }
            aliases[canonicalID] = canonicalID
            aliases[rawID] = canonicalID
            if let providerID = RemoteMediaNumericBoundary.negativeProviderIdentifier(malID) {
                aliases[providerID] = canonicalID
            }
        }

        for season in seasons {
            register(
                rawID: season.anilistId,
                canonicalAniListID: season.canonicalAniListId,
                malID: season.malId
            )
        }
        for special in specials {
            register(
                rawID: special.id,
                canonicalAniListID: special.canonicalAniListId,
                malID: special.malId
            )
        }
        return aliases
    }

    private static func addingAnimeSpecialAliases(
        _ specials: [AniListSpecialSearchEntry],
        to existing: [Int: Int]
    ) -> [Int: Int] {
        var aliases = existing
        for special in specials {
            guard let canonicalID = special.canonicalAniListId
                    ?? (special.id > 0 ? special.id : nil),
                  canonicalID > 0 else {
                continue
            }
            aliases[canonicalID] = canonicalID
            aliases[special.id] = canonicalID
            if let providerID = RemoteMediaNumericBoundary.negativeProviderIdentifier(
                special.malId
            ) {
                aliases[providerID] = canonicalID
            }
        }
        return aliases
    }

    private func canonicalAnimeProviderID(_ id: Int) -> Int {
        Self.canonicalAnimeProviderID(id, aliases: animeProviderAliases)
    }

    private func animeProviderIDsMatch(_ lhs: Int, _ rhs: Int) -> Bool {
        canonicalAnimeProviderID(lhs) == canonicalAnimeProviderID(rhs)
    }

    private var collectionTrackerTargets: [TrackerCollectionTarget] {
        let kind: TrackerLibraryKind = searchResult.isMovie ? .movie : .show
        let seasons = animeSeasonAniListIds.keys.sorted()
        let targets = seasons.compactMap { number -> TrackerCollectionTarget? in
            guard let providerID = animeSeasonAniListIds[number] else { return nil }
            let canonicalID = canonicalAnimeProviderID(providerID)
            let malID = exactAnimeMALID(for: providerID)
                ?? trackerManager.cachedMyAnimeListAnimeId(fromAniListId: canonicalID)
            return TrackerCollectionTarget(title: animeSeasonTitles?[number] ?? "Season \(number)", kind: kind,
                aniListID: canonicalID > 0 ? canonicalID : nil, malID: malID, tmdbID: searchResult.id)
        }
        if !targets.isEmpty { return targets }
        let carried = trackerPlaybackIntent?.entry
        let providerID = exactAnimeNavigationSeedAniListId ?? searchResult.animeIdentitySeed?.anilistId
            ?? carried?.aniListID
        let canonicalID = providerID.map(canonicalAnimeProviderID)
        return [TrackerCollectionTarget(title: searchResult.displayTitle, kind: kind,
            aniListID: canonicalID, malID: exactAnimeMALID(for: providerID)
                ?? searchResult.animeIdentitySeed?.malId ?? carried?.malID,
            tmdbID: searchResult.id)]
    }

    private var ratingProviderID: Int? {
        if let special = selectedSpecialEpisodeContext { return special.canonicalAniListId ?? special.anilistId }
        if !searchResult.isMovie, let number = selectedSeason?.seasonNumber {
            return animeSeasonAniListIds[number]
        }
        return exactAnimeNavigationSeedAniListId ?? searchResult.animeIdentitySeed?.anilistId
            ?? trackerPlaybackIntent?.entry.aniListID
    }

    private var ratingAniListID: Int? {
        ratingProviderID.map(canonicalAnimeProviderID).flatMap { $0 > 0 ? $0 : nil }
    }

    private var ratingMALID: Int? {
        if let special = selectedSpecialEpisodeContext { return special.malId ?? exactAnimeMALID(for: special.anilistId) }
        if !searchResult.isMovie, let number = selectedSeason?.seasonNumber {
            return exactAnimeMALID(for: animeSeasonAniListIds[number])
                ?? ratingAniListID.flatMap { trackerManager.cachedMyAnimeListAnimeId(fromAniListId: $0) }
        }
        return exactAnimeMALID(for: ratingProviderID) ?? searchResult.animeIdentitySeed?.malId
            ?? trackerPlaybackIntent?.entry.malID
    }

    private func exactAnimeMALID(for providerID: Int?) -> Int? {
        guard let providerID else { return nil }
        if providerID < 0 {
            return RemoteMediaNumericBoundary.positiveMagnitude(providerID)
        }
        let canonicalID = canonicalAnimeProviderID(providerID)
        return animeProviderAliases.first(where: {
            $0.key < 0 && $0.value == canonicalID
        }).flatMap { RemoteMediaNumericBoundary.positiveMagnitude($0.key) }
    }

    private static func canonicalAnimeProviderID(
        _ id: Int,
        aliases: [Int: Int]
    ) -> Int {
        aliases[id] ?? id
    }

    private static func animeProviderIDsMatch(
        _ lhs: Int,
        _ rhs: Int,
        aliases: [Int: Int]
    ) -> Bool {
        canonicalAnimeProviderID(lhs, aliases: aliases)
            == canonicalAnimeProviderID(rhs, aliases: aliases)
    }

    private func notificationAnimeProviderIDs(for rawIDs: some Sequence<Int>) -> Set<Int> {
        let canonicalIDs = Set(rawIDs.map(canonicalAnimeProviderID))
        var result = Set(rawIDs)
        result.formUnion(canonicalIDs)
        result.formUnion(animeProviderAliases.compactMap { storedID, canonicalID in
            canonicalIDs.contains(canonicalID) ? storedID : nil
        })
        return result
    }

    private var notificationAnimeRegularMediaIDs: Set<Int> {
        notificationAnimeProviderIDs(for: animeSeasonAniListIds.values)
    }

    private var notificationAnimeSpecialMediaIDs: Set<Int> {
        notificationAnimeProviderIDs(for: animeSpecialEntries.map(\.id))
    }

    private var preferDownloadedMedia: Bool {
#if os(tvOS)
        false
#else
        ProfileSettingsStore.active.bool(forKey: "preferDownloadedMedia")
#endif
    }

#if !os(tvOS)
    private var notificationTitleAliases: [String] {
        var values = [
            searchResult.displayTitle,
            searchResult.title ?? "",
            searchResult.name ?? "",
            tvShowDetail?.name ?? "",
            tvShowDetail?.originalName ?? "",
            romajiTitle ?? ""
        ]
        if let animeSeasonTitles {
            values.append(contentsOf: animeSeasonTitles.values)
        }
        values.append(contentsOf: animeSeasonRomajiTitles.values)
        return values.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private var isFollowingLocalNotifications: Bool {
        guard !searchResult.isMovie else { return false }
        let source: LocalNotificationMediaSource = isAnimeShow ? .anime : .western
        guard let subscription = localNotificationManager.subscription(source: source, tmdbID: searchResult.id) else {
            return false
        }
        return subscription.episodeNotifications || subscription.futureSeasonNotifications
    }
#endif

    private var visibleMediaDetailElements: [MediaDetailElement] {
        MediaDetailElement.orderedElements(from: mediaDetailElementOrder).filter { element in
            if element == .episodes && trackerEpisodeChooserRevealed { return !searchResult.isMovie }
#if os(tvOS)
            guard element != .trailers else {
                return false
            }
#endif
            guard ExperimentalFeatureState.isEnabledAtLaunch || (element != .stills && element != .trailers) else {
                return false
            }
            guard element != .similarTitles || mediaDetailSimilarTitlesEnabled else {
                return false
            }
            guard MediaDetailElement.isVisible(
                element,
                hiddenRawValue: mediaDetailHiddenElements,
                legacyShowCastSection: legacyShowCastSection
            ) else {
                return false
            }
            return searchResult.isMovie ? element.appliesToMovies : element.appliesToSeries
        }
    }

    private var experimentalHeroElements: Set<MediaDetailElement> {
        [.actions, .overview, .details]
    }

    private var visibleHeroElements: Set<MediaDetailElement> {
        Set(visibleMediaDetailElements)
    }

    private var visibleBodyMediaDetailElements: [MediaDetailElement] {
        guard ExperimentalFeatureState.isEnabledAtLaunch else {
            return visibleMediaDetailElements
        }
        return visibleMediaDetailElements.filter { !experimentalHeroElements.contains($0) }
    }

    private var shouldShowHeroActions: Bool {
        visibleHeroElements.contains(.actions)
    }

    private var shouldShowHeroOverview: Bool {
        visibleHeroElements.contains(.overview) && currentOverviewText != nil
    }

    private var shouldShowHeroDetails: Bool {
        visibleHeroElements.contains(.details)
    }

    private var hasPlayableDownloadForMainButton: Bool {
#if os(tvOS)
        false
#else
        guard preferDownloadedMedia else { return false }
        if searchResult.isMovie {
            return downloadManager.completedDownloadItem(tmdbId: searchResult.id, isMovie: true) != nil
        }
        return downloadManager.completedDownloads.contains {
            !$0.isMovie && $0.tmdbId == searchResult.id && downloadManager.localFileURL(for: $0) != nil
        }
#endif
    }

    private var canUseMainPlayButton: Bool {
        hasActiveSources || hasPlayableDownloadForMainButton
    }

    private var headerHeight: CGFloat {
#if os(macOS)
        min(max(detailViewportHeight * 0.68, 340), 640)
#elseif os(tvOS)
        detailViewportHeight * 0.8
#else
        let portraitPosterHeight = EclipseViewport.bounds.width * 1.5
        // Landscape has a much shorter vertical viewport. Scale the hero to
        // that viewport instead of retaining the tall iPad/portrait banner,
        // which otherwise pushes actions and synopsis far below the fold.
        if usesLandscapeDetailComposition {
            return min(max(detailViewportHeight * 0.88, 320), 520)
        }
        if ExperimentalFeatureState.isEnabledAtLaunch {
            let measuredHeight = designMetrics.detailHeroHeight(
                screenHeight: detailViewportHeight,
                isIPad: usesWideDetailLayout
            )
            return usesWideDetailLayout
                ? min(measuredHeight, 640)
                : max(measuredHeight, portraitPosterHeight + 80)
        }
        let measuredHeight = min(max(detailViewportHeight * 0.76, 620), 780)
        return usesWideDetailLayout ? 640 : max(measuredHeight, portraitPosterHeight + 80)
#endif
    }

    /// The hero's artwork must cover both its reserved poster area and the
    /// overlaid metadata/actions. Previously the VStack's fixed spacer plus
    /// header content made the hero section taller than the image and bleed
    /// frames, exposing a hard horizontal seam below the poster.
    private var heroArtworkReservationHeight: CGFloat {
        guard ExperimentalFeatureState.isEnabledAtLaunch else { return headerHeight }
        if usesLandscapeDetailComposition {
            return min(max(headerHeight * 0.64, 210), 340)
        }
        return usesWideDetailLayout
            ? headerHeight * 0.78
            : min(EclipseViewport.bounds.width * 1.5, headerHeight - 40)
    }

    private var heroHeaderContentHeight: CGFloat {
        guard ExperimentalFeatureState.isEnabledAtLaunch else { return 0 }
        let fallback = usesLandscapeDetailComposition ? 250 : 260
        return measuredHeroHeaderContentHeight > 0
            ? measuredHeroHeaderContentHeight
            : CGFloat(fallback)
    }

    private var heroSectionHeight: CGFloat {
        guard ExperimentalFeatureState.isEnabledAtLaunch else { return headerHeight }
        return heroArtworkReservationHeight + heroHeaderContentHeight
    }

    private var minHeaderHeight: CGFloat {
#if os(macOS)
        min(headerHeight, 420)
#elseif os(tvOS)
        detailViewportHeight * 0.8
#else
        usesWideDetailLayout ? 520 : 420
#endif
    }

    private struct MainPlayEpisodeKey: Hashable {
        let seasonNumber: Int
        let episodeNumber: Int
    }

    private struct MainPlayEpisodeCandidate {
        let key: MainPlayEpisodeKey
        let episode: TMDBEpisode?
    }

    private var isAnimeTrackerMovieRoute: Bool {
        guard searchResult.isMovie, let entry = trackerPlaybackIntent?.entry else { return false }
        return entry.kind == .anime && (entry.service == .anilist || entry.service == .myAnimeList)
    }

    private var playButtonText: String {
        if trackerPlaybackIntent != nil, !searchResult.isMovie || isAnimeTrackerMovieRoute {
            if trackerPlaybackLoading || trackerPlaybackWaitingForMetadata || trackerPlaybackResolvedAt == nil { return "Loading tracker progress…" }
            if let episode = trackerPlaybackEpisode {
                if searchResult.isMovie { return "Play" }
                return "Play \(episodeLabel(seasonNumber: episode.seasonNumber, episodeNumber: episode.episodeNumber, forceEpisodeOnly: trackerPlaybackSpecial != nil))"
            }
            if searchResult.isMovie { return trackerPlaybackMovieCaughtUp ? "Rewatch" : "Choose Sources" }
            return "Choose Episode"
        }

        if searchResult.isMovie { return "Play" }

        if selectedSpecialEpisodeContext != nil, let selectedEpisode = selectedEpisodeForSearch {
            return "Play \(episodeLabel(seasonNumber: selectedEpisode.seasonNumber, episodeNumber: selectedEpisode.episodeNumber, forceEpisodeOnly: true))"
        }

        if let target = resolveMainPlayEpisodeTarget() {
            return "Play \(episodeLabel(seasonNumber: target.key.seasonNumber, episodeNumber: target.key.episodeNumber))"
        }

        if let selectedEpisode = selectedEpisodeForSearch {
            return "Play \(episodeLabel(seasonNumber: selectedEpisode.seasonNumber, episodeNumber: selectedEpisode.episodeNumber))"
        }

        return "Play"
    }

    private func episodeLabel(seasonNumber: Int, episodeNumber: Int, forceEpisodeOnly: Bool = false) -> String {
        if forceEpisodeOnly || isAnimeShow {
            return "E\(episodeNumber)"
        }
        return "S\(seasonNumber)E\(episodeNumber)"
    }

    var body: some View {
        GeometryReader { geometry in
        ZStack {
            EclipseTheme.shared.backgroundBase
                .ignoresSafeArea(.all)

            detailBackground
                .ignoresSafeArea(.all)

            if isLoading && !hasLoadedContent {
                // Paint the detail shell from the tapped catalog result immediately.
                // TMDB/provider enrichment continues independently and fills in the
                // remaining metadata without holding the hero behind a full-screen loader.
                mainScrollView
#if os(tvOS)
                    .focusable(!shouldShowHeroActions)
                    .focused($tvDetailFocus, equals: .content)
#endif
            } else if let errorMessage = errorMessage {
                errorView(errorMessage)
            } else {
                mainScrollView
#if os(tvOS)
                    .focusable(!shouldShowHeroActions)
                    .focused($tvDetailFocus, equals: .content)
#endif
            }
#if os(iOS)
            navigationOverlay
#endif
        }
        .onAppear { detailViewportSize = fullBleedViewportSize(for: geometry) }
        .task(id: exactAnimeNavigationSeedAniListId) {
            await loadAnimeAgeCertificationIfNeeded()
        }
        .task(id: searchResult.stableIdentity) {
            // Resolve the regional TMDB certification independently of the
            // larger detail payload. Browse often warmed this cache already;
            // otherwise the rating appears as soon as the lookup completes.
            await tmdbMaturityRatingStore.resolve([
                (isMovie: searchResult.isMovie, id: searchResult.id)
            ])
        }
        .task(id: titlelessHeroLookupKey) {
            await loadTitlelessHeroBackdrop()
        }
        .onChangeComp(of: isAnimeShow) { _, isAnime in
            guard isAnime else {
                animeAgeRatingRequestID = UUID()
                animeAgeCertification = nil
                return
            }
            Task { @MainActor in
                await loadAnimeAgeCertificationIfNeeded(preferredAniListID: animeMetadata?.id)
            }
        }
        .onChangeComp(of: geometry.size) { _, newSize in
            detailViewportSize = fullBleedViewportSize(for: geometry)
        }
        }
#if os(tvOS)
        .focusScope(tvDetailFocusScope)
        .defaultFocus($tvDetailFocus, preferredTVInitialFocus, priority: .userInitiated)
        .eclipseHideTabBar()
#endif
        .navigationBarHidden(true)
#if os(macOS)
        .navigationTitle(searchResult.displayTitle)
#endif
        .overlay(alignment: .top) {
            if let routeNotice = trackerPlaybackNotice ?? notificationRouteNotice {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: trackerPlaybackNotice == nil ? "bell.badge" : "play.circle")
                        .foregroundColor(.orange)
                    Text(routeNotice)
                        .accessibilityIdentifier(trackerPlaybackNotice == nil ? "notificationRouteNotice" : "trackerLibrary.playbackNotice")
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.white)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if trackerPlaybackNotice != nil { trackerPlaybackNotice = nil }
                            else { self.notificationRouteNotice = nil }
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.white.opacity(0.65))
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(trackerPlaybackNotice == nil ? "Dismiss notification navigation message" : "Dismiss tracker playback message")
                }
                .padding(12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 54)
                .padding(.top, 68)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
#if os(iOS)
        .simultaneousGesture(edgeBackSwipeGesture)
#elseif os(tvOS)
        .onExitCommand {
            presentationMode.wrappedValue.dismiss()
        }
#endif
        .alert("Tracker Playback", isPresented: $showingTrackerPlaybackNotice) {
            if isAnimeTrackerMovieRoute {
                Button(trackerPlaybackMovieCaughtUp ? "Rewatch" : "Choose Sources") {
                    presentTrackerMovieManually()
                }
            }
            Button("OK", role: .cancel) { }
        } message: {
            Text(trackerPlaybackNotice ?? "Choose an episode from the episode list.")
        }
        .onAppear {
            isDetailVisible = true
            if (searchResult.isAnime || searchResult.isDatabaseOwnedEpisodicMedia),
               !searchResult.isMovie,
               let databaseID = Int(searchResult.databaseId ?? ""),
               databaseID > 0,
               episodeMaintenanceTriggeredIdentity != searchResult.stableIdentity {
                episodeMaintenanceTriggeredIdentity = searchResult.stableIdentity
                let mediaType = searchResult.isAnime ? "anime" : "series"
                Task {
                    await EclipseServerCatalogService.shared.triggerEpisodeMaintenance(
                        mediaType: mediaType,
                        databaseID: databaseID
                    )
                }
            }
            startTrackerPlaybackPreparation()
            if !hasLoadedContent || detailLoadedLanguage != selectedLanguage || detailLoadedIdentity != searchResult.stableIdentity {
                loadMediaDetails()
            } else {
                startTraktFeatureLoad()
                startExperimentalExtrasLoadIfNeeded()
                startSimilarTitlesLoadIfNeeded()
                resumeAnimeSpecialsLoadIfNeeded()
                resumeOptionalPresentationIfNeeded()
            }
            updateBookmarkStatus()
            if hasLoadedContent {
                Task { await applyInitialNotificationSelectionIfNeeded() }
            }
        }
        .onDisappear {
            isDetailVisible = false
            trackerPlaybackGeneration = UUID()
            trackerPlaybackPresentationGeneration = UUID()
            trackerPlaybackTask?.cancel()
            trackerPlaybackTask = nil
            trackerPlaybackLoading = false
            trackerEpisodeChooserTask?.cancel()
            trackerEpisodeChooserTask = nil
            cancelOptionalPresentation()
            if let detailLoadTask {
                detailLoadTask.cancel()
                self.detailLoadTask = nil
            }
            if let specialsLoadTask {
                specialsLoadTask.cancel()
                self.specialsLoadTask = nil
            }
            if let traktFeatureLoadTask {
                Logger.shared.log("MediaDetail Trakt feature load task cancelled on disappear: id=\(searchResult.id)", type: "Tracker")
                traktFeatureLoadTask.cancel()
                self.traktFeatureLoadTask = nil
            }
            if let experimentalExtrasLoadTask {
                Logger.shared.log("MediaDetail experimental extras task cancelled on disappear: id=\(searchResult.id)", type: "TMDB")
                experimentalExtrasLoadTask.cancel()
                self.experimentalExtrasLoadTask = nil
            }
            if let similarTitlesLoadTask {
                Logger.shared.log("MediaDetail similar titles task cancelled on disappear: id=\(searchResult.id)", type: "TMDB")
                similarTitlesLoadTask.cancel()
                self.similarTitlesLoadTask = nil
            }
            if let animeStructureRevalidationTask {
                animeStructureRevalidationTask.cancel()
                self.animeStructureRevalidationTask = nil
            }
            specialsLoadGeneration += 1
        }
        .onChangeComp(of: searchResult.stableIdentity) { _, _ in
            // A reused detail view must not keep the previous title’s hero image.
            resolvedHeroBackdropURL = nil
            cancelOptionalPresentation()
            detailLoadTask?.cancel()
            detailLoadTask = nil
            if isDetailVisible { loadMediaDetails() }
        }
        .onChangeComp(of: selectedLanguage) { _, _ in
            cancelOptionalPresentation()
            detailLoadTask?.cancel()
            detailLoadTask = nil
            if isDetailVisible { loadMediaDetails() }
        }
        .onChangeComp(of: shouldAnalyzeAlternatePoster) { _, _ in
            cancelOptionalPresentation()
            if hasLoadedContent { resumeOptionalPresentationIfNeeded() }
        }
        .onChangeComp(of: trackerManager.trackerState.traktCommentsEnabled) { _, _ in
            if hasLoadedContent {
                startTraktFeatureLoad()
            }
        }
        .onChangeComp(of: mediaDetailElementOrder) { _, _ in
            handleMediaDetailLayoutPreferenceChange()
        }
        .onChangeComp(of: mediaDetailHiddenElements) { _, _ in
            handleMediaDetailLayoutPreferenceChange()
        }
        .onChangeComp(of: mediaDetailSimilarTitlesEnabled) { _, _ in
            handleMediaDetailLayoutPreferenceChange()
        }

        .onReceive(NotificationCenter.default.publisher(for: .animeMetadataDidEnrichFromSecondaryProvider)) { notification in
            guard let tmdbShowId = notification.userInfo?["tmdbShowId"] as? Int,
                  tmdbShowId == searchResult.id,
                  let enriched = notification.object as? AniListAnimeWithSeasons,
                  let current = animeMetadata,
                  current.id == enriched.id || current.malId == enriched.malId else {
                return
            }
            // The first provider remains the primary result. This notification
            // only supplies fields that were absent from that first response.
            animeMetadata = enriched
            if animeRating == nil, let rating = enriched.rating {
                animeRating = rating
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .activeProfileDidChange)) { _ in
            similarTitles = []
            similarTitlesLoadFailed = false
            startSimilarTitlesLoadIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .requestNextEpisode)) { notification in
            guard notification.object as? UUID == nextEpisodeNotificationRoute,
                  let userInfo = notification.userInfo,
                  let tmdbId = userInfo["tmdbId"] as? Int,
                  tmdbId == searchResult.id,
                  let seasonNumber = userInfo["seasonNumber"] as? Int,
                  let episodeNumber = userInfo["episodeNumber"] as? Int else {
                return
            }
            trackerPlaybackPresentationGeneration = UUID()
            let incomingResolvedTarget = userInfo["resolvedTarget"] as? ResolvedNextEpisodeTarget
            let incomingPlaybackContext = incomingResolvedTarget?.playbackContext
                ?? userInfo["playbackContext"] as? EpisodePlaybackContext
            let incomingIsAnime = incomingResolvedTarget?.isAnime
                ?? (userInfo["isAnime"] as? Bool == true)
            let incomingIsExactTarget = userInfo["exactTarget"] as? Bool == true
            nextEpisodePlaybackContextOverride = incomingPlaybackContext
            nextEpisodeResolvedTargetOverride = incomingResolvedTarget


            if incomingIsExactTarget, let incomingResolvedTarget {
                selectedSpecialEpisodeContext = nil
                selectedEpisodeForSearch = incomingResolvedTarget.episode
                showingSearchResults = false
                scheduleNextEpisodePresentation {
                    beginNewMainPlaybackSearchSession()
                    showingSearchResults = true
                }
                return
            }

            if incomingIsAnime, let incomingPlaybackContext {
                if let selection = canonicalRegularAnimeSelection(
                       for: incomingPlaybackContext
                   ) {
                    nextEpisodePlaybackContextOverride = selection.context
                    nextEpisodeResolvedTargetOverride = canonicalizedNextEpisodeTarget(
                        incomingResolvedTarget,
                        episode: selection.episode,
                        playbackContext: selection.context
                    )
                    selectedSpecialEpisodeContext = nil
                    selectedEpisodeForSearch = selection.episode
                    showingSearchResults = false
                    scheduleNextEpisodePresentation {
                        beginNewMainPlaybackSearchSession()
                        showingSearchResults = true
                    }
                    return
                }
                if let selection = canonicalSpecialAnimeSelection(
                       for: incomingPlaybackContext
                   ) {
                    nextEpisodePlaybackContextOverride = selection.playbackContext
                    nextEpisodeResolvedTargetOverride = canonicalizedNextEpisodeTarget(
                        incomingResolvedTarget,
                        episode: selection.episode,
                        playbackContext: selection.playbackContext
                    )
                    selectedSpecialEpisodeContext = selection.context
                    selectedEpisodeForSearch = selection.episode
                    scheduleNextEpisodePresentation {
                        beginSpecialSearch(
                            context: selection.context,
                            episode: selection.episode,
                            playbackContextOverride: selection.playbackContext
                        )
                    }
                    return
                }

                Logger.shared.log(
                    "NextEpisode: Could not resolve the exact canonical anime episode context",
                    type: "Player"
                )
                return
            } else if incomingIsAnime, incomingIsExactTarget {
                Logger.shared.log("NextEpisode: Exact anime target arrived without its mapping context", type: "Player")
                return
            }

            if let specialContext = selectedSpecialEpisodeContext,
               let nextSpecialEpisode = specialContext.episodes.first(where: { $0.seasonNumber == seasonNumber && $0.episodeNumber == episodeNumber }) {
                selectedEpisodeForSearch = nextSpecialEpisode
                scheduleNextEpisodePresentation {
                    beginSpecialSearch(context: specialContext, episode: nextSpecialEpisode)
                }
                return
            }

            if let episodes = seasonDetail?.episodes,
               let nextEp = episodes.first(where: { $0.seasonNumber == seasonNumber && $0.episodeNumber == episodeNumber }) {
                selectedEpisodeForSearch = nextEp
                showingSearchResults = false
                scheduleNextEpisodePresentation {
                    beginNewMainPlaybackSearchSession()
                    showingSearchResults = true
                }
            } else {
                Task { @MainActor in
                    if incomingIsExactTarget {
                        if let exactEpisode = await episodeForPlayback(
                            seasonNumber: seasonNumber,
                            episodeNumber: episodeNumber
                        ) {
                            selectedSpecialEpisodeContext = nil
                            selectedEpisodeForSearch = exactEpisode
                            showingSearchResults = false
                            scheduleNextEpisodePresentation {
                                beginNewMainPlaybackSearchSession()
                                showingSearchResults = true
                            }
                        } else {
                            Logger.shared.log(
                                "NextEpisode: Exact target S\(seasonNumber)E\(episodeNumber) could not be loaded for tmdbId=\(tmdbId)",
                                type: "Player"
                            )
                        }
                        return
                    }

                    if let specialContext = selectedSpecialEpisodeContext,
                       let currentIndex = specialContext.episodes.firstIndex(where: {
                           $0.seasonNumber == seasonNumber && $0.episodeNumber == episodeNumber - 1
                       }),
                       specialContext.episodes.indices.contains(currentIndex + 1) {
                        let next = specialContext.episodes[currentIndex + 1]
                        selectedEpisodeForSearch = next
                        scheduleNextEpisodePresentation {
                            beginSpecialSearch(context: specialContext, episode: next)
                        }
                        return
                    }

                    if isAnimeShow,
                       let orderedEpisodes = anilistEpisodes?.sorted(by: episodeSort),
                       let currentIndex = orderedEpisodes.firstIndex(where: {
                           $0.seasonNumber == seasonNumber && $0.number == episodeNumber - 1
                       }),
                       orderedEpisodes.indices.contains(currentIndex + 1) {
                        let next = tmdbEpisode(from: orderedEpisodes[currentIndex + 1])
                        selectedEpisodeForSearch = next
                        showingSearchResults = false
                        scheduleNextEpisodePresentation {
                            beginNewMainPlaybackSearchSession()
                            showingSearchResults = true
                        }
                        return
                    }

                    if let nextSeasonNumber = tvShowDetail?.seasons
                        .filter({ $0.seasonNumber > seasonNumber && $0.seasonNumber > 0 })
                        .map(\.seasonNumber)
                        .min(),
                       let next = await episodeForPlayback(seasonNumber: nextSeasonNumber, episodeNumber: 1) {
                        selectedEpisodeForSearch = next
                        showingSearchResults = false
                        scheduleNextEpisodePresentation {
                            beginNewMainPlaybackSearchSession()
                            showingSearchResults = true
                        }
                        return
                    }

                    Logger.shared.log("NextEpisode: Could not resolve an episode after S\(seasonNumber)E\(episodeNumber - 1) for tmdbId=\(tmdbId)", type: "Player")
                }
            }
        }
        .onChangeComp(of: libraryManager.collections) { _, _ in
            updateBookmarkStatus()
        }
        .onChangeComp(of: showingSearchResults) { _, newValue in
            if !newValue {
                refreshDetailContentLayout(reason: "play sheet dismissed")
            }
        }
        .onChangeComp(of: hasLoadedContent) { _, loaded in
            if loaded { startTrackerPlaybackPreparation() }
            if loaded {
                Task { await applyInitialNotificationSelectionIfNeeded() }
            }
        }
        .onChangeComp(of: hideAnimeSpecialsAndOVAs) { _, hidden in
            if hidden {
                specialsLoadTask?.cancel()
                specialsLoadTask = nil
                isLoadingAnimeSpecials = false
                animeSpecialEntries = []
                selectedSpecialEpisodeContext = nil
            } else {
                resumeAnimeSpecialsLoadIfNeeded()
            }
        }
        .onChangeComp(of: isLoadingAnimeSpecials) { _, loading in
            if !loading && trackerPlaybackWaitingForMetadata { startTrackerPlaybackPreparation(force: true) }
            if !loading {
                Task { await applyInitialNotificationSelectionIfNeeded() }
            }
        }
#if !os(tvOS)
        .onChangeComp(of: showingDownloadSheet) { _, newValue in
            if !newValue {
                refreshDetailContentLayout(reason: "download sheet dismissed")
            }
        }
#endif
        .onChangeComp(of: specialSearchRequest?.id) { _, newValue in
            if newValue == nil {
                refreshDetailContentLayout(reason: "special search sheet dismissed")
            }
        }
        .onChangeComp(of: scenePhase) { _, newPhase in
            if newPhase != .active { trackerPlaybackPresentationGeneration = UUID() }
            if newPhase == .active {
                updateBookmarkStatus()
            }
        }
#if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: .macMainWindowClosed)) { _ in
            trackerPlaybackPresentationGeneration = UUID()
        }
#endif
        .onReceive(NotificationCenter.default.publisher(for: .playerDidClose)) { notification in
            guard playerCloseNotificationMatchesDetail(notification) else { return }
            refreshDetailContentLayout(reason: "player closed")
        }
        .onDisappear {
            invalidatePendingNextEpisodePresentation()
        }
        .sheet(isPresented: $showingSearchResults, onDismiss: {
            nextEpisodePlaybackContextOverride = nil
            nextEpisodeResolvedTargetOverride = nil
        }) {
            let playbackContext = exactNextEpisodePlaybackContext(for: selectedEpisodeForSearch)
                ?? playbackContextForSearchSheet(selectedEpisodeForSearch)
            let playbackIsAnime = nextEpisodeResolvedTargetOverride?.isAnime
                ?? (playbackContext?.hasAnimeMediaId == true || isAnimeShow || isAnimeTrackerMovieRoute)
            let featureMovieID = playbackContext?.hasTrustedUnitProjection(showID: searchResult.id) == true
                ? playbackContext?.unitProjection?.tmdbMovieID : nil
            let recoveryTargetToken = AutoModeMediaTargetToken.make(
                tmdbID: featureMovieID ?? searchResult.id,
                isMovie: featureMovieID != nil || searchResult.isMovie,
                episode: featureMovieID == nil ? selectedEpisodeForSearch : nil,
                playbackContext: playbackContext
            )
            let recoveryIdentity = autoModeRetrySession.recoveryIdentity(for: recoveryTargetToken)
            let recoveryEpisode = selectedEpisodeForSearch
            let recoveryResolvedTarget = nextEpisodeResolvedTargetOverride
            ModulesSearchResultsSheet(
                mediaTitle: {
                    if featureMovieID != nil { return selectedEpisodeForSearch?.name ?? movieDetail?.title ?? searchResult.displayTitle }
                    if let target = nextEpisodeResolvedTargetOverride {
                        return target.seasonTitleOverride ?? target.mediaTitle
                    }
                    if isAnimeShow, let episode = selectedEpisodeForSearch,
                       let seasonTitle = animeSeasonTitles?[episode.seasonNumber] {
                        return seasonTitle
                    }
                    return searchResult.displayTitle
                }(),
                seasonTitleOverride: {
                    if let target = nextEpisodeResolvedTargetOverride {
                        return target.seasonTitleOverride
                    }
                    if isAnimeShow, let episode = selectedEpisodeForSearch,
                       let seasonTitle = animeSeasonTitles?[episode.seasonNumber] {
                        return seasonTitle
                    }
                    return nil
                }(),
                originalTitle: nextEpisodeResolvedTargetOverride?.originalTitle
                    ?? originalTitleForSearchSheet(selectedEpisodeForSearch),
                isMovie: featureMovieID != nil || searchResult.isMovie,
                isAnimeContent: playbackIsAnime,
                selectedEpisode: featureMovieID == nil ? selectedEpisodeForSearch : nil,
                tmdbId: featureMovieID ?? searchResult.id,
                mediaYear: featureMovieID == nil ? nextEpisodeResolvedTargetOverride?.mediaYear ?? sourceMatchingYear
                    : (selectedEpisodeForSearch?.airDate ?? movieDetail?.releaseDate).flatMap { Int($0.prefix(4)) },
                animeSeasonTitle: playbackIsAnime ? "anime" : nil,
                posterPath: featureMovieID == nil ? nextEpisodeResolvedTargetOverride?.posterURL
                    ?? (searchResult.isMovie ? movieDetail?.posterPath : tvShowDetail?.posterPath)
                    : nextEpisodeResolvedTargetOverride?.posterURL ?? selectedSeason?.posterPath ?? movieDetail?.posterPath,
                originalAudioLanguage: searchResult.originalLanguage ?? (searchResult.isMovie ? movieDetail?.originalLanguage : tvShowDetail?.originalLanguage),
                imdbId: featureMovieID == nil ? nextEpisodeResolvedTargetOverride?.imdbID
                    ?? (searchResult.isMovie ? movieDetail?.imdbId : tvShowDetail?.externalIds?.imdbId)
                    : playbackContext?.unitProjection?.featureIMDbID,
                originalTMDBSeasonNumber: playbackContext?.resolvedTMDBSeasonNumber,
                originalTMDBEpisodeNumber: playbackContext?.resolvedTMDBEpisodeNumber,
                specialTitleOnlySearch: playbackContext?.titleOnlySearch ?? false,
                episodePlaybackContext: playbackContext,
                autoModeOnly: AutoModeSettings.isEnabled(),
                autoModeRetrySession: autoModeRetrySession,
                autoModeRecoveryIdentity: recoveryIdentity,
                onAutoModePlaybackFailure: { report, identity in
                    Task { @MainActor in
                        handleMainAutoModePlaybackFailure(
                            report,
                            identity: identity,
                            episode: recoveryEpisode,
                            playbackContext: playbackContext,
                            resolvedTarget: recoveryResolvedTarget
                        )
                    }
                },
                nextEpisodeNotificationRoute: nextEpisodeNotificationRoute,
                isAnimationGenre16: nextEpisodeResolvedTargetOverride?.isAnimation
                    ?? detailGenres.contains { $0.id == 16 }
            )
            .id(playSheetRequestId)
        }
#if !os(tvOS)
        .sheet(isPresented: $showingDownloadSheet) {
            let playbackContext = playbackContextForSearchSheet(selectedEpisodeForSearch)
            let featureMovieID = playbackContext?.hasTrustedUnitProjection(showID: searchResult.id) == true
                ? playbackContext?.unitProjection?.tmdbMovieID : nil
            ModulesSearchResultsSheet(
                mediaTitle: {
                    if featureMovieID != nil { return selectedEpisodeForSearch?.name ?? movieDetail?.title ?? searchResult.displayTitle }
                    if isAnimeShow, let episode = selectedEpisodeForSearch,
                       let seasonTitle = animeSeasonTitles?[episode.seasonNumber] {
                        return seasonTitle
                    }
                    return searchResult.displayTitle
                }(),
                seasonTitleOverride: {
                    if isAnimeShow, let episode = selectedEpisodeForSearch,
                       let seasonTitle = animeSeasonTitles?[episode.seasonNumber] {
                        return seasonTitle
                    }
                    return nil
                }(),
                originalTitle: originalTitleForSearchSheet(selectedEpisodeForSearch),
                isMovie: featureMovieID != nil || searchResult.isMovie,
                isAnimeContent: playbackContext?.hasAnimeMediaId == true || isAnimeShow || isAnimeTrackerMovieRoute,
                selectedEpisode: featureMovieID == nil ? selectedEpisodeForSearch : nil,
                tmdbId: featureMovieID ?? searchResult.id,
                mediaYear: featureMovieID == nil ? sourceMatchingYear : (selectedEpisodeForSearch?.airDate ?? movieDetail?.releaseDate).flatMap { Int($0.prefix(4)) },
                animeSeasonTitle: isAnimeShow ? "anime" : nil,
                posterPath: featureMovieID == nil ? searchResult.isMovie ? movieDetail?.posterPath : tvShowDetail?.posterPath : selectedSeason?.posterPath ?? movieDetail?.posterPath,
                originalAudioLanguage: searchResult.originalLanguage ?? (searchResult.isMovie ? movieDetail?.originalLanguage : tvShowDetail?.originalLanguage),
                imdbId: featureMovieID == nil ? searchResult.isMovie ? movieDetail?.imdbId : tvShowDetail?.externalIds?.imdbId : playbackContext?.unitProjection?.featureIMDbID,
                originalTMDBSeasonNumber: playbackContext?.resolvedTMDBSeasonNumber,
                originalTMDBEpisodeNumber: playbackContext?.resolvedTMDBEpisodeNumber,
                episodePlaybackContext: playbackContext,
                downloadMode: true,
                autoModeOnly: AutoModeSettings.isEnabled(),
                isAnimationGenre16: detailGenres.contains { $0.id == 16 }
            )
        }
#endif
        .sheet(item: $specialSearchRequest, onDismiss: {
            nextEpisodePlaybackContextOverride = nil
            nextEpisodeResolvedTargetOverride = nil
        }) { request in
            let recoveryTargetToken = AutoModeMediaTargetToken.make(
                tmdbID: searchResult.id,
                isMovie: false,
                episode: request.episode,
                playbackContext: request.playbackContext
            )
            let recoveryIdentity = autoModeRetrySession.recoveryIdentity(for: recoveryTargetToken)
            let recoveryResolvedTarget = nextEpisodeResolvedTargetOverride
            ModulesSearchResultsSheet(
                mediaTitle: request.title,
                seasonTitleOverride: request.title,
                originalTitle: request.originalTitle,
                isMovie: false,
                isAnimeContent: true,
                selectedEpisode: request.episode,
                tmdbId: searchResult.id,
                mediaYear: nextEpisodeResolvedTargetOverride?.mediaYear ?? sourceMatchingYear,
                animeSeasonTitle: request.title,
                posterPath: request.posterUrl ?? tvShowDetail?.posterPath,
                originalAudioLanguage: searchResult.originalLanguage ?? tvShowDetail?.originalLanguage,
                imdbId: request.imdbId ?? tvShowDetail?.externalIds?.imdbId,
                originalTMDBSeasonNumber: request.originalSeasonNumber,
                originalTMDBEpisodeNumber: request.originalEpisodeNumber,
                specialTitleOnlySearch: request.titleOnly,
                episodePlaybackContext: request.playbackContext,
                autoModeOnly: AutoModeSettings.isEnabled(),
                autoModeRetrySession: autoModeRetrySession,
                autoModeRecoveryIdentity: recoveryIdentity,
                onAutoModePlaybackFailure: { report, identity in
                    Task { @MainActor in
                        handleSpecialAutoModePlaybackFailure(
                            report,
                            identity: identity,
                            request: request,
                            resolvedTarget: recoveryResolvedTarget
                        )
                    }
                },
                nextEpisodeNotificationRoute: nextEpisodeNotificationRoute,
                isAnimationGenre16: detailGenres.contains { $0.id == 16 }
            )
        }
        .sheet(isPresented: $showingAddToCollection) {
            AddToCollectionView(searchResult: searchResult, trackerTargets: collectionTrackerTargets)
        }
#if !os(tvOS)
        .sheet(isPresented: $showingNotificationOptions) {
            MediaNotificationOptionsView(
                source: isAnimeShow ? .anime : .western,
                tmdbID: searchResult.id,
                title: tvShowDetail?.name ?? searchResult.displayTitle,
                titleAliases: notificationTitleAliases,
                animeMediaIDs: notificationAnimeRegularMediaIDs,
                animeSpecialMediaIDs: notificationAnimeSpecialMediaIDs,
                westernSeasonIDs: Set((tvShowDetail?.seasons ?? []).filter { $0.seasonNumber > 0 }.map(\.id))
            )
        }
#endif
#if os(iOS)
        .alert(item: $stillPhotoSaveNotice) { notice in
            if notice.offersSettings {
                return Alert(
                    title: Text(notice.title),
                    message: Text(notice.message),
                    primaryButton: .default(Text("Open Settings")) {
                        EclipsePresentation.openSystemSettings()
                    },
                    secondaryButton: .cancel()
                )
            }
            return Alert(
                title: Text(notice.title),
                message: Text(notice.message),
                dismissButton: .default(Text("OK"))
            )
        }
#endif
    }

    @ViewBuilder
    private var detailBackground: some View {
#if os(macOS)
        AtmosphereBackdrop(
            input: theme.atmosphereInput(
                dominant: nil,
                hasHeroBleed: false,
                heroHeight: 0,
                fadeDistance: 0
            )
        )
#else
        if ExperimentalFeatureState.isEnabledAtLaunch {
            ZStack {
                AtmosphereBackdrop(
                    input: theme.atmosphereInput(
                        // Keep the page surface independent from artwork colour.
                        // The landscape hero owns its own clipped gradient; allowing
                        // AtmosphereBackdrop to consume the extracted colour here
                        // tints the entire scrolling page, including episode rows.
                        dominant: usesLandscapeDetailComposition ? nil : ambientColor,
                        hasHeroBleed: false,
                        heroHeight: usesLandscapeDetailComposition ? 0 : headerHeight,
                        fadeDistance: usesLandscapeDetailComposition ? 0 : headerHeight * 0.62
                    ),
                    scrollOffset: backgroundScrollOffset
                )
                if ProfileSettingsStore.active.object(forKey: AmbientBackgroundSettings.detailBackgroundKey) == nil
                    ? true : ProfileSettingsStore.active.bool(forKey: AmbientBackgroundSettings.detailBackgroundKey) {
                    EclipseIsolatedAmbientMotionBackground(
                        topClearance: 0,
                        ambientColor: nil,
                        accentColor: AccentColorManager.shared.currentAccentColor,
                        motionEnabled: true
                    )
                }
            }
        } else if theme.atmosphereStyle == .solid {
            atmosphereColor
        } else {
            LinearGradient(
                stops: [
                    .init(color: EclipseTheme.shared.backgroundBase, location: 0.0),
                    .init(color: ambientColor.opacity(0.74), location: 0.12),
                    .init(color: ambientColor.opacity(0.30), location: 0.34),
                    .init(color: EclipseTheme.shared.backgroundBase, location: 0.72)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
#endif
    }

    @ViewBuilder
    private var loadingView: some View {
        VStack {
            EclipseLoadingIndicator()
                .scaleEffect(1.5)
            Text("Loading...")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
#if os(tvOS)

        .focusable()
        .focused($tvDetailFocus, equals: .loading)
#endif
    }

    @ViewBuilder
    private func errorView(_ message: String) -> some View {
        VStack {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: isTvOS ? 90 : 60))
                .foregroundColor(.orange)

            Text("Error")
                .font(.title2)
                .padding(.top)

            Text(message)
                .font(.body)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            Button("Try Again") {
#if os(tvOS)

                tvDetailFocus = nil
#endif
                loadMediaDetails()
            }
            .padding(.top)
#if os(tvOS)
            .focused($tvDetailFocus, equals: .error)
#endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var navigationOverlay: some View {
        VStack {
            HStack {
                Button(action: {
                    presentationMode.wrappedValue.dismiss()
                }) {
                    Image(systemName: "chevron.backward")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(accentManager.currentAccentColor)
                        .frame(width: 44, height: 44)
                        .applyLiquidGlassBackground(
                            cornerRadius: 22,
                            fallbackFill: accentManager.currentAccentColor.opacity(0.18),
                            glassTint: accentManager.currentAccentColor.opacity(0.30)
                        )
                }
                .accessibilityLabel("Back")

                Spacer()
            }
            .padding(.horizontal, 16)

            Spacer()
        }
    }

#if !os(tvOS)
    private var edgeBackSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 18, coordinateSpace: .global)
            .onEnded { value in
                guard value.startLocation.x <= 32,
                      value.translation.width > 70,
                      abs(value.translation.height) < 70 else {
                    return
                }
                presentationMode.wrappedValue.dismiss()
            }
    }
#endif

    @ViewBuilder
    private var mainScrollView: some View {
        let _ = detailContentRefreshTick
#if os(macOS)
        macDetailLayout
#else
        if usesWideDetailLayout && !usesLandscapeDetailComposition {
            iPadImmersiveDetailLayout
        } else {
            // In landscape, keep the same hero/actions/synopsis composition as
            // portrait and let its content width expand to use the available space.
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        tvAwareHeroImageSection
                        contentContainer
                    }
                    .background(
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: ScrollOffsetPreferenceKey.self,
                                value: -geo.frame(in: .named("mediaDetailScroll")).origin.y
                            )
                        }
                    )
                    .heroBannerBleed(
                        // Match Home: keep the colour field behind the complete
                        // scroll content so its tail fades beneath the overview.
                        // Portrait retains its existing experimental behaviour.
                        // Landscape uses the single gradient painted over the
                        // hero artwork below. A second scroll-content bleed layer
                        // blended a different colour at the hero boundary and made
                        // the landscape transition look like a horizontal line.
                        color: usesLandscapeDetailComposition
                            ? nil
                            : (ExperimentalFeatureState.isEnabledAtLaunch ? mediaDetailHeroBleedColor : nil),
                        heroHeight: heroSectionHeight,
                        tail: mediaDetailHeroBleedTail,
                        strength: mediaDetailHeroBleedStrength
                    )
                }
                .coordinateSpace(name: "mediaDetailScroll")
                // Disable elastic overscroll on the detail surface. The hero is
                // edge-to-edge and should remain flush with the phone's top edge;
                // rubber-banding was exposing a blank strip above the artwork.
                .mediaDetailNoBounce()
                .modifier(ScrollClipModifier())
                // Apply edge-to-edge layout to the actual ScrollView, not only
                // its ScrollViewReader wrapper. This is the same arrangement
                // used by Home and removes the landscape content safe-area gutters.
                .ignoresSafeArea(edges: usesLandscapeDetailComposition ? [.top, .leading, .trailing] : .top)
                .onPreferenceChange(ScrollOffsetPreferenceKey.self) { newOffset in
                    guard abs(scrollOffset - newOffset) >= scrollOffsetUpdateThreshold else { return }
                    scrollOffset = newOffset
                }
                .onChangeComp(of: notificationEpisodeScrollGeneration) { _, _ in
                    withAnimation(.easeInOut(duration: 0.38)) {
                        if !scrollsToEpisodeSection, let selectedEpisodeForSearch {
                            proxy.scrollTo(
                                MediaDetailEpisodeAnchor.id(for: selectedEpisodeForSearch),
                                anchor: .center
                            )
                        } else {
                            proxy.scrollTo(Self.notificationEpisodesAnchor, anchor: .top)
                        }
                    }
                }
            }
            // The ScrollView above is the sole owner of the edge-to-edge
            // safe-area expansion; the reader wrapper stays layout-neutral.
        }
#endif
    }

#if os(macOS)
    private var macDetailLayout: some View {
        GeometryReader { geometry in
            let inset: CGFloat = geometry.size.width < 760 ? 24 : 40
            let contentWidth = min(max(geometry.size.width - inset * 2, 0), 1280)
            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        macDetailHero(contentWidth: contentWidth, viewportHeight: geometry.size.height)

                        VStack(alignment: .leading, spacing: max(28, designMetrics.sectionSpacing)) {
                            ForEach(visibleMediaDetailElements.filter { !experimentalHeroElements.contains($0) }) { element in
                                mediaDetailElementView(element)
                            }
                        }
                        .frame(width: contentWidth, alignment: .leading)
                        .padding(.top, 12)
                        .padding(.bottom, 48)
                        .frame(maxWidth: .infinity)
                    }
                }
                .accessibilityIdentifier("mac.media.detail.scroll")
                .onChangeComp(of: notificationEpisodeScrollGeneration) { _, _ in
                    withAnimation(macReduceMotion ? nil : .easeInOut(duration: 0.38)) {
                        if !scrollsToEpisodeSection, let selectedEpisodeForSearch {
                            scrollProxy.scrollTo(
                                MediaDetailEpisodeAnchor.id(for: selectedEpisodeForSearch),
                                anchor: .center
                            )
                        } else {
                            scrollProxy.scrollTo(Self.notificationEpisodesAnchor, anchor: .top)
                        }
                    }
                }
            }
        }
    }

    private func macDetailHero(contentWidth: CGFloat, viewportHeight: CGFloat) -> some View {
        let compact = contentWidth < 720
        let posterWidth: CGFloat = compact ? 128 : 184
        let heroHeight = min(max(viewportHeight * 0.56, 370), 480)
            * CGFloat(designMetrics.tuning.heroHeightScale)
        return HStack(alignment: .center, spacing: compact ? 24 : 36) {
            macDetailPoster(width: posterWidth)

            VStack(alignment: .leading, spacing: compact ? 14 : 18) {
                macDetailTitle(compact: compact)

                if shouldShowHeroDetails {
                    Text(detailMetadataValues.joined(separator: " · "))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.74))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    macDetailRatings
                }

                if shouldShowHeroActions {
                    macDetailActions
                        .padding(.top, 4)
                }

                if shouldShowHeroOverview, let overview = currentOverviewText {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(overview)
                            .font(.system(size: 14))
                            .foregroundStyle(.white.opacity(0.84))
                            .lineSpacing(3)
                            .lineLimit(showFullSynopsis ? nil : 3)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        if overview.count > 180 {
                            Button(showFullSynopsis ? "Show Less" : "Show More") {
                                withAnimation(macReduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                    showFullSynopsis.toggle()
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.plain)
                            .foregroundStyle(.white.opacity(0.72))
                        }
                    }
                }
            }
            .frame(maxWidth: 660, alignment: .leading)
            .shadow(color: .black.opacity(0.28), radius: 10, y: 2)

            Spacer(minLength: 0)
        }
        .frame(width: contentWidth, alignment: .leading)
        .padding(.vertical, compact ? 30 : 44)
        .frame(minHeight: max(340, heroHeight))
        .frame(maxWidth: .infinity)
        .background {
            macDetailHeroBackdrop
        }
        .accessibilityIdentifier("mac.media.detail.hero")
    }

    private var macDetailHeroBackdrop: some View {
        GeometryReader { geometry in
            let fadeStart = min(max(0.78 - 0.16 * designMetrics.tuning.heroFadeDistanceScale, 0.3), 0.82)
            let bleed = 1.0 // Detail-page bleed is controlled only by its orientation-specific settings.
            ZStack {
                ResilientArtworkImage(
                    urls: detailHeroImageURL.map { [$0] } ?? [],
                    decodeSize: mediaImageDecodeSize(width: geometry.size.width, height: geometry.size.height),
                    contentMode: .fill,
                    onImageLoaded: { color in ambientColor = color }
                ) {
                    Color.clear
                }
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topTrailing)
                .clipped()

                LinearGradient(
                    stops: [
                        .init(color: Color.black.opacity(0.90), location: 0),
                        .init(color: Color.black.opacity(0.73), location: 0.34),
                        .init(color: Color.black.opacity(0.36), location: 0.67),
                        .init(color: Color.black.opacity(0.12), location: 1)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )

                LinearGradient(
                    colors: [.clear, heroBlendColor.opacity(0.42 * bleed)],
                    startPoint: .center,
                    endPoint: .bottom
                )
            }
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .white, location: 0),
                        .init(color: .white, location: fadeStart),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func macDetailPoster(width: CGFloat) -> some View {
        let bestPoster = PosterArtworkURLResolver.bestPosterURL(for: searchResult)
        // Do not use TMDB detail.posterPath as a fallback: it can contain
        // a baked-in title. A clean provider poster or titleless backdrop is
        // the only acceptable artwork source here.
        let candidates: [String?] = searchResult.isMovie
            ? [bestPoster, movieDetail?.fullBackdropURL, searchResult.fullBackdropURL]
            : [bestPoster, tvShowDetail?.fullBackdropURL, searchResult.fullBackdropURL]
        return ResilientArtworkImage(
            urls: candidates.compactMap { $0 },
            decodeSize: mediaImageDecodeSize(width: width, height: width * 1.5),
            contentMode: .fill
        ) {
            Rectangle()
                .fill(.white.opacity(0.06))
                .overlay {
                    Image(systemName: searchResult.isMovie ? "film" : "tv")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.4))
                }
        }
        .frame(width: width, height: width * 1.5)
        .clipShape(RoundedRectangle(cornerRadius: min(designMetrics.cardRadius, 16)))
        .overlay {
            RoundedRectangle(cornerRadius: min(designMetrics.cardRadius, 16))
                .strokeBorder(.white.opacity(0.12), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func macDetailTitle(compact: Bool) -> some View {
        EmptyView()
    }

    private func macDetailTitleText(compact: Bool) -> some View {
        Text(searchResult.displayTitle)
            .font(.system(size: compact ? 30 : 42, weight: .bold))
            .foregroundStyle(.white)
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .accessibilityAddTraits(.isHeader)
    }

    private var macDetailRatings: some View {
        HStack(spacing: 16) {
            if let rating = detailVoteAverage, rating > 0 {
                macDetailRating(label: "TMDB", value: String(format: "%.1f", rating), tint: .cyan)
            }
            if let traktRating {
                macDetailRating(label: "Trakt", value: traktRating.displayText, tint: .red)
            }
            if isAnimeShow, let animeRating, animeRating.source == .myAnimeList {
                macDetailRating(label: "MAL", value: String(format: "%.1f", animeRating.value), tint: .blue)
            }
            if mediaDetailAgeRatingEnabled, let ageRating = detailAgeRating {
                macDetailRating(label: "Age", value: ageRating, tint: .orange)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func macDetailRating(label: String, value: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 10, weight: .heavy))
                .foregroundStyle(tint)
            Text(value)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private var macDetailActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                macDetailPlayButton
                macDetailUtilityActions
            }
            VStack(alignment: .leading, spacing: 12) {
                macDetailPlayButton
                macDetailUtilityActions
            }
        }
    }

    private var macDetailPlayButton: some View {
        Button(action: searchInServices) {
            Label(
                canUseMainPlayButton ? playButtonText : "No Sources",
                systemImage: canUseMainPlayButton ? "play.fill" : "exclamationmark.triangle"
            )
            .font(.system(size: 14, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 22)
            .frame(minWidth: 146, minHeight: 40)
            .foregroundStyle(.white)
            .background(
                canUseMainPlayButton ? accentManager.currentAccentColor : .white.opacity(0.1),
                in: RoundedRectangle(cornerRadius: 10)
            )
        }
        .buttonStyle(.plain)
        .disabled(!canUseMainPlayButton)
        .help(canUseMainPlayButton ? playButtonText : "No Sources")
        .accessibilityIdentifier("mac.media.detail.play")
    }

    private var macDetailUtilityActions: some View {
        HStack(spacing: 8) {
            macDetailAction(
                isBookmarked ? "Remove Bookmark" : "Bookmark",
                systemName: isBookmarked ? "heart.fill" : "heart",
                tint: isBookmarked ? accentManager.currentAccentColor : .white,
                action: toggleBookmark
            )
            macDetailAction("Add to Collection", systemName: "rectangle.stack.badge.plus") {
                showingAddToCollection = true
            }
            if searchResult.isMovie {
                macDetailAction("Download", systemName: downloadButtonIcon, tint: downloadButtonColor, action: downloadInServices)
                    .disabled(!hasActiveSources || isCurrentlyDownloading)
            } else {
                macDetailAction(
                    "Notifications",
                    systemName: isFollowingLocalNotifications ? "bell.fill" : "bell",
                    tint: isFollowingLocalNotifications ? accentManager.currentAccentColor : .white
                ) {
                    showingNotificationOptions = true
                }
                .accessibilityValue(isFollowingLocalNotifications ? Text("Following") : Text("Not following"))
            }
        }
    }

    private func macDetailAction(
        _ title: String,
        systemName: String,
        tint: Color = .white,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 40, height: 40)
                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .help(LocalizedStringKey(title))
        .accessibilityLabel(LocalizedStringKey(title))
    }
#endif

    private var iPadImmersiveSecondaryElements: [MediaDetailElement] {
        // Keep the synopsis in the normal app surface below the full-width hero.
        visibleMediaDetailElements.filter {
            $0 != .actions && $0 != .details && $0 != .episodes
        }
    }

    private var showsIPadImmersiveEpisodes: Bool {
        !searchResult.isMovie && visibleMediaDetailElements.contains(.episodes)
    }

    @ViewBuilder
    private var iPadImmersiveDetailLayout: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                detailBackground
                    .ignoresSafeArea()

                ScrollViewReader { scrollProxy in
                    ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 24) {
                            iPadImmersiveBackdrop(proxy: proxy)
                                .padding(.horizontal, -max(32, proxy.safeAreaInsets.leading + 28))

                            iPadImmersiveHeroCard

                            if !iPadImmersiveSecondaryElements.isEmpty {
                                VStack(alignment: .leading, spacing: max(20, designMetrics.sectionSpacing * 0.68)) {
                                    ForEach(iPadImmersiveSecondaryElements) { element in
                                        mediaDetailElementView(element)
                                    }
                                }
                                .frame(maxWidth: 900, alignment: .leading)
                            }

                            if showsIPadImmersiveEpisodes {
                                episodesSection
                                    .id(Self.notificationEpisodesAnchor)
                            }

                            Spacer(minLength: max(48, proxy.safeAreaInsets.bottom + 24))
                        }
                        .padding(.leading, max(32, proxy.safeAreaInsets.leading + 28))
                        .padding(.trailing, max(28, proxy.safeAreaInsets.trailing + 28))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .mediaDetailNoBounce()
                    .onChangeComp(of: notificationEpisodeScrollGeneration) { _, _ in
                        withAnimation(.easeInOut(duration: 0.38)) {
                            if !scrollsToEpisodeSection, let selectedEpisodeForSearch {
                                scrollProxy.scrollTo(
                                    MediaDetailEpisodeAnchor.id(for: selectedEpisodeForSearch),
                                    anchor: .center
                                )
                            } else {
                                scrollProxy.scrollTo(Self.notificationEpisodesAnchor, anchor: .top)
                            }
                        }
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func iPadImmersiveBackdrop(proxy: GeometryProxy) -> some View {
        // In landscape the artwork is a true edge-to-edge banner. The
        // synopsis and episode list remain on Eclipse's normal background below.
        let bannerHeight = min(max(proxy.size.height * 0.68, 300), 520)
        let bannerWidth = max(proxy.size.width, EclipseViewport.bounds.width)
        ZStack {
            ResilientArtworkImage(
                urls: detailHeroImageURL.map { [$0] } ?? [],
                decodeSize: mediaImageDecodeSize(width: bannerWidth, height: bannerHeight),
                contentMode: .fill,
                onImageLoaded: { color in ambientColor = color }
            ) {
                Rectangle().fill(EclipseTheme.shared.backgroundBase)
            }
            .frame(width: bannerWidth, height: bannerHeight)
            .clipped()

            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0.10), location: 0.00),
                    .init(color: Color.black.opacity(0.18), location: 0.40),
                    .init(color: heroBlendColor.opacity(0.52), location: 0.76),
                    .init(color: EclipseTheme.shared.backgroundBase, location: 1.00)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0.42), location: 0.00),
                    .init(color: Color.black.opacity(0.16), location: 0.48),
                    .init(color: .clear, location: 1.00)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )

            // Landscape hero logos use the same size control as the
            // portrait composition. Do not fall back to ordinary title text:
            // missing artwork should stay visually quiet rather than flash
            // a second title before the transparent logo resolves.
            Group {
                if let logoURL, !logoURL.isEmpty {
                    ResilientArtworkImage(
                        urls: [logoURL],
                        decodeSize: CGSize(
                            width: max(bannerWidth * 0.72 * CGFloat(activeTitleLogoSize), 1),
                            height: max(bannerHeight * 0.48 * CGFloat(activeTitleLogoSize), 1)
                        ),
                        contentMode: .fit
                    ) {
                        Color.clear
                    }
                    .frame(
                        maxWidth: min(bannerWidth * 0.62 * CGFloat(activeTitleLogoSize), bannerWidth * 0.94),
                        maxHeight: min(bannerHeight * 0.34 * CGFloat(activeTitleLogoSize), bannerHeight * 0.62)
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .padding(.horizontal, 28)
            .offset(x: bannerWidth * CGFloat(activeTitleLogoHorizontalPosition), y: bannerHeight * CGFloat(activeTitleLogoPosition - 0.5))
        }
        .frame(width: bannerWidth, height: bannerHeight)
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(searchResult.displayTitle)
    }

    @ViewBuilder
    private var iPadImmersiveHeroCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            if shouldShowHeroDetails {
                iPadImmersiveMetadata
            }

            if shouldShowHeroActions {
                iPadImmersiveActions
            }

            if shouldShowHeroDetails {
                detailRatingChips
                    .padding(.horizontal, -36)
            }
        }
        .padding(22)
        .frame(maxWidth: 620, alignment: .leading)
        .applyLiquidGlassBackground(
            cornerRadius: 28,
            fallbackFill: Color.black.opacity(0.22),
            fallbackMaterial: .ultraThinMaterial,
            glassTint: Color.white.opacity(0.025)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .stroke(Color.white.opacity(0.11), lineWidth: 1)
        }
    }

    @ViewBuilder
    private var iPadImmersiveTitle: some View {
        EmptyView()
    }

    private var iPadImmersiveTitleText: some View {
        Text(searchResult.displayTitle)
            .font(.system(size: 44, weight: .heavy))
            .foregroundColor(.white)
            .lineLimit(3)
            .multilineTextAlignment(.leading)
            .shadow(color: .black.opacity(0.55), radius: 7, x: 0, y: 3)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var iPadImmersiveMetadata: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 9) {
                ForEach(Array(detailMetadataValues.enumerated()), id: \.offset) { _, value in
                    iPadImmersiveMetadataChip(value)
                }
            }
            .padding(.horizontal, 1)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func iPadImmersiveMetadataChip(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundColor(.white.opacity(0.90))
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(Color.white.opacity(0.09), in: Capsule())
            .overlay {
                Capsule()
                    .stroke(Color.white.opacity(0.10), lineWidth: 1)
            }
    }

    @ViewBuilder
    private var iPadImmersiveActions: some View {
        HStack(spacing: 10) {
            Button(action: searchInServices) {
                Label(
                    canUseMainPlayButton ? playButtonText : "No Sources",
                    systemImage: canUseMainPlayButton ? "play.fill" : "exclamationmark.triangle"
                )
                .font(.headline)
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
            }
            .buttonStyle(.plain)
            .disabled(!canUseMainPlayButton)
            .applyLiquidGlassBackground(
                cornerRadius: 14,
                fallbackFill: canUseMainPlayButton ? Color.white.opacity(0.11) : Color.white.opacity(0.05),
                fallbackMaterial: .thinMaterial,
                glassTint: canUseMainPlayButton ? Color.white.opacity(0.025) : nil
            )

            iPadImmersiveActionButton(
                systemName: isBookmarked ? "heart.fill" : "heart",
                accessibilityTitle: "Bookmark",
                tint: isBookmarked ? accentManager.currentAccentColor : .white,
                action: toggleBookmark
            )

            iPadImmersiveActionButton(
                systemName: "rectangle.stack.badge.plus",
                accessibilityTitle: "Add to Collection"
            ) {
                showingAddToCollection = true
            }

#if !os(tvOS)
            if !searchResult.isMovie {
                iPadImmersiveActionButton(
                    systemName: isFollowingLocalNotifications ? "bell.fill" : "bell",
                    accessibilityTitle: "Notifications",
                    tint: isFollowingLocalNotifications ? accentManager.currentAccentColor : .white
                ) {
                    showingNotificationOptions = true
                }
            }

            if searchResult.isMovie {
                iPadImmersiveActionButton(
                    systemName: downloadButtonIcon,
                    accessibilityTitle: "Download",
                    tint: downloadButtonColor,
                    action: downloadInServices
                )
                .disabled(!hasActiveSources || isCurrentlyDownloading)
            }
#endif
        }
    }

    private func iPadImmersiveActionButton(
        systemName: String,
        accessibilityTitle: String,
        tint: Color = .white,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 19, weight: .semibold))
                .foregroundColor(tint)
                .frame(width: 48, height: 48)
        }
        .buttonStyle(.plain)
        .applyLiquidGlassBackground(
            cornerRadius: 14,
            fallbackFill: Color.white.opacity(0.08),
            fallbackMaterial: .thinMaterial,
            glassTint: Color.white.opacity(0.02)
        )
        .accessibilityLabel(accessibilityTitle)
    }

    private func refreshDetailContentLayout(reason: String) {
        guard hasLoadedContent, !isLoading else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard hasLoadedContent, !isLoading else { return }
            detailContentRefreshTick += 1
        }
    }

    private func handleMediaDetailLayoutPreferenceChange() {
        refreshDetailContentLayout(reason: "media-detail-layout-preferences")
        if hasLoadedContent {
            startExperimentalExtrasLoadIfNeeded()
            startSimilarTitlesLoadIfNeeded()
        }
    }

    private func playerCloseNotificationMatchesDetail(_ notification: Notification) -> Bool {
        guard let tmdbId = notification.userInfo?["tmdbId"] as? Int else {
            return true
        }
        return tmdbId == searchResult.id
    }

    @ViewBuilder
    private var heroImageSection: some View {
        if ExperimentalFeatureState.isEnabledAtLaunch {

            ZStack(alignment: .top) {
                heroBackdrop
                    .frame(height: heroSectionHeight)

                VStack(spacing: 0) {
                    // Reserve the artwork area, then measure the real metadata
                    // stack. The backdrop and colour bleed use their combined
                    // height so neither ends while the controls are still visible.
                    Spacer(minLength: 0)
                        .frame(height: heroArtworkReservationHeight)
                    headerSection
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.horizontal, usesLandscapeDetailComposition ? 0 : (usesWideDetailLayout ? 48 : 0))
                        .background {
                            GeometryReader { geometry in
                                Color.clear.preference(
                                    key: MediaDetailHeroContentHeightPreferenceKey.self,
                                    value: geometry.size.height
                                )
                            }
                        }
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .onPreferenceChange(MediaDetailHeroContentHeightPreferenceKey.self) { height in
                guard height.isFinite, height > 0,
                      abs(measuredHeroHeaderContentHeight - height) > 1 else { return }
                measuredHeroHeaderContentHeight = height
            }
        } else {
            ZStack(alignment: .bottom) {
                heroBackdrop
                headerSection
            }
        }
    }

    private var heroBackdrop: some View {
        ZStack(alignment: .bottom) {
            let image = StretchyHeaderView(
                backdropURL: detailHeroImageURL,
                isMovie: searchResult.isMovie,
                headerHeight: heroSectionHeight,
                minHeaderHeight: ExperimentalFeatureState.isEnabledAtLaunch
                    ? max(380, heroSectionHeight * 0.58)
                    : 300,
                onAmbientColorExtracted: { color in
                    ambientColor = color
                },
                imageDecodeSize: CGSize(
                    width: max(detailViewportWidth * EclipseViewport.scale, 1),
                    height: max(heroSectionHeight * EclipseViewport.scale, 1)
                ),
                placeholderColor: shouldAnalyzeAlternatePoster ? .clear : Color.gray.opacity(0.3),
                fallbackImageURLs: [],
                preservesArtworkComposition: false,
                showsBottomFade: true,
                // Keep the stretchy hero tied to the same coordinate space as
                // the detail ScrollView. Without this, upward overscroll moves
                // the page content but leaves the hero at its resting height,
                // exposing a blank strip above the artwork.
                scrollCoordinateSpaceName: "mediaDetailScroll"
            )
            // StretchyHeaderView offsets its artwork outside the original
            // GeometryReader bounds during top overscroll. Clipping here cuts
            // that translated artwork back to the unshifted frame and exposes
            // a blank strip above the hero. Let the parent ScrollView provide
            // the viewport clipping instead.
            .frame(maxWidth: .infinity)
#if DEBUG
            if ProcessInfo.processInfo.environment["ECLIPSE_UI_POSTER_AUDIT"] == "1" {
                let state = alternatePosterWasResolved ? "resolved" : posterAuditSelectorIsPending ? "pending" : "loading"
                let path = alternatePosterURL.flatMap { URL(string: $0)?.lastPathComponent } ?? ""
                image
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Poster audit")
                    .accessibilityIdentifier("mediaDetail.posterAudit")
                    .accessibilityValue("\(state);\(searchResult.isMovie ? "movie" : "tv"):\(searchResult.id);\(posterAuditCacheHit ? "cache" : "fresh");\(path.isEmpty ? "" : "/" + path)")
            } else {
                image
            }
#else
            image
#endif

            // Restore the dedicated landscape poster colour bleed. The
            // detail hero previously stopped at the opaque page colour in
            // landscape, removing the ambient wash that Home and the earlier
            // detail composition provided.
            if usesLandscapeDetailComposition {
                landscapeHeroFadeOverlay
            } else {
                gradientOverlay
            }

            // Use only transparent title artwork. Never synthesize ordinary
            // title text over a poster when a provider has no logo asset.
            if let logoURL, !logoURL.isEmpty {
                ResilientArtworkImage(
                    urls: [logoURL],
                    decodeSize: CGSize(
                        width: max(detailViewportWidth * EclipseViewport.scale * 0.9, 1),
                        height: max(headerHeight * EclipseViewport.scale * 0.3, 1)
                    ),
                    contentMode: .fit
                ) {
                    Color.clear
                }
                .frame(
                    width: min(
                        detailViewportWidth * 0.72 * CGFloat(activeTitleLogoSize),
                        detailViewportWidth * (usesLandscapeDetailComposition ? 1.15 : 0.92)
                    ),
                    height: min(
                        max(headerHeight * 0.26 * CGFloat(activeTitleLogoSize), 72),
                        headerHeight * (usesLandscapeDetailComposition ? 0.72 : 0.55)
                    )
                )
                .overlay {
                    if activeTitleLogoWeight > 0.01 {
                        ResilientArtworkImage(
                            urls: [logoURL],
                            decodeSize: CGSize(
                                width: max(detailViewportWidth * EclipseViewport.scale * 0.9, 1),
                                height: max(headerHeight * EclipseViewport.scale * 0.3, 1)
                            ),
                            contentMode: .fit
                        ) {
                            Color.clear
                        }
                        .offset(x: 0.6, y: 0)
                        .opacity(min(max(activeTitleLogoWeight, 0), 1) * 0.65)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                // The position is user-adjustable in Appearance → Detail Pages.
                .offset(x: detailViewportWidth * CGFloat(activeTitleLogoHorizontalPosition), y: headerHeight * CGFloat(activeTitleLogoPosition - 0.5))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        // Match Home's full-bleed colour transition. The gradient is anchored
        // to the hero's top edge, holds the extracted artwork colour through
        // the poster, then fades it out over a separate tail below the poster.
        // Keeping it behind the hero lets the content below blend smoothly
        // without painting an opaque strip over the artwork itself.
        .heroBannerBleed(
            // Landscape keeps one extended bleed background attached to the
            // hero artwork. The ScrollView-level modifier is disabled in this
            // orientation so the colour wash is not doubled. The separate
            // bottom fade above blends the image into this background.
            color: mediaDetailHeroBleedColor,
            heroHeight: heroSectionHeight,
            tail: mediaDetailHeroBleedTail,
            strength: mediaDetailHeroBleedStrength
        )
        // The containing ScrollView is the single owner of the edge-to-edge
        // safe-area extension. Extending this child again shifts the artwork
        // relative to its measured viewport (down in portrait and sideways in
        // landscape), which creates the persistent top/side gutters.
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var contentContainer: some View {
        VStack(spacing: 0) {
            VStack(
                alignment: .leading,
                spacing: ExperimentalFeatureState.isEnabledAtLaunch ? max(18, designMetrics.sectionSpacing * 0.62) : 16
            ) {
                ForEach(visibleBodyMediaDetailElements) { element in
                    mediaDetailElementView(element)
                }

                Spacer(minLength: 50)
            }
            .frame(maxWidth: usesLandscapeDetailComposition ? wideDetailContentMaxWidth : (usesWideDetailLayout ? 900 : .infinity))
            .background(
                detailContentBackground
            )
            .padding(.top, ExperimentalFeatureState.isEnabledAtLaunch ? max(18, designMetrics.sectionSpacing * 0.45) : 0)
            .padding(.bottom, ExperimentalFeatureState.isEnabledAtLaunch ? 28 : 0)
        }

    }

    @ViewBuilder
    private var detailContentBackground: some View {
        if usesLandscapeDetailComposition || ExperimentalFeatureState.isEnabledAtLaunch {
            // The landscape HeroBannerBleed behind the ScrollView owns the
            // transition; an opaque local background here would create a seam.
            Color.clear
        } else if theme.atmosphereStyle == .solid {
            atmosphereColor
        } else {
            LinearGradient(
                colors: [ambientColor, Color.clear, EclipseTheme.shared.backgroundBase],
                startPoint: .top,
                endPoint: UnitPoint(x: 0.5, y: 0.34)
            )
        }
    }

    private var landscapeHeroFadeOverlay: some View {
        let bleedColor = mediaDetailHeroBleedColor ?? heroBlendColor
        let strength = min(max(mediaDetailHeroBleedStrength, 0), 1)
        return LinearGradient(
            gradient: Gradient(stops: [
                .init(color: .clear, location: 0.0),
                .init(color: bleedColor.opacity(0.10 * strength), location: 0.18),
                .init(color: bleedColor.opacity(0.28 * strength), location: 0.42),
                .init(color: bleedColor.opacity(0.62 * strength), location: 0.72),
                .init(color: bleedColor.opacity(1.0 * strength), location: 1.0)
            ]),
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: min(max(heroSectionHeight * 0.42, 150), 260))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var gradientOverlay: some View {
        // Landscape bleed is drawn inside the hero artwork (rather than as a
        // scroll-content background), so apply the dedicated slider here.
        // Normalize against the default landscape strength to preserve the
        // existing appearance at the default value while allowing 0 to disable it.
        let defaultWideScale = usesLandscapeDetailComposition ? 1.48 : 1.18
        let baselineScale = usesWideDetailLayout ? defaultWideScale : 1.0
        let configuredBleedScale = min(max(mediaDetailHeroBleedStrength / baselineScale, 0), 2.0)
        // Experimental portrait mode applies its strength through the
        // scroll-content bleed modifier; avoid applying it a second time here.
        // The legacy gradient is rendered locally, so it must use the
        // portrait slider directly as well.
        let bleedScale = usesLandscapeDetailComposition || !ExperimentalFeatureState.isEnabledAtLaunch
            ? configuredBleedScale
            : 1.0

        if ExperimentalFeatureState.isEnabledAtLaunch {
            let bleedColor = mediaDetailHeroBleedColor ?? heroBlendColor
            // Keep the landscape fade on the poster/hero surface. It is
            // deliberately clipped to the hero bounds so it never follows
            // the scroll into the episode list.
            let gradientHeight = usesLandscapeDetailComposition
                ? heroSectionHeight
                : max(designMetrics.heroBottomFadeHeight + 90, usesWideDetailLayout ? 560 : 430)

            LinearGradient(
                gradient: Gradient(stops: usesLandscapeDetailComposition ? [
                    // Blend the poster into the page in stages: first pick up
                    // the artwork colour, then gently desaturate it into the
                    // actual page surface. Ending on an opaque base-colour stop
                    // prevents a visible horizontal seam at the hero boundary.
                    .init(color: .clear, location: 0.0),
                    .init(color: bleedColor.opacity(0.10 * bleedScale), location: 0.18),
                    .init(color: bleedColor.opacity(0.24 * bleedScale), location: 0.42),
                    .init(color: bleedColor.opacity(0.26 * bleedScale), location: 0.64),
                    .init(color: bleedColor.opacity(0.14 * bleedScale), location: 0.84),
                    .init(color: EclipseTheme.shared.backgroundBase, location: 1.0)
                ] : [
                    .init(color: .clear, location: 0.0),
                    .init(color: bleedColor.opacity(0.08 * bleedScale), location: 0.20),
                    .init(color: bleedColor.opacity(0.28 * bleedScale), location: 0.48),
                    .init(color: bleedColor.opacity(0.68 * bleedScale), location: 0.78),
                    .init(color: bleedColor.opacity(1.0 * bleedScale), location: 1.0)
                ]),
                startPoint: .top,
                endPoint: .bottom
            )
            // Anchor the fade to the bottom of the poster/hero so the extracted
            // colour sits behind the hero metadata without spilling into the
            // independently scrolling episode list.
            .frame(height: gradientHeight)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .allowsHitTesting(false)
        } else {
            // Keep the legacy landscape fade tied to the extracted poster
            // colour and scale it to the hero height instead of using the
            // portrait-sized fixed 120pt gradient.
            let legacyBleedColor = usesLandscapeDetailComposition
                ? (mediaDetailHeroBleedColor ?? atmosphereColor)
                : atmosphereColor
            let legacyGradientHeight = usesLandscapeDetailComposition
                ? heroSectionHeight
                : 120

            LinearGradient(
                gradient: Gradient(stops: usesLandscapeDetailComposition ? [
                    .init(color: legacyBleedColor.opacity(0.0), location: 0.0),
                    .init(color: legacyBleedColor.opacity(0.12 * bleedScale), location: 0.20),
                    .init(color: legacyBleedColor.opacity(0.28 * bleedScale), location: 0.44),
                    .init(color: legacyBleedColor.opacity(0.24 * bleedScale), location: 0.66),
                    .init(color: legacyBleedColor.opacity(0.10 * bleedScale), location: 0.86),
                    .init(color: EclipseTheme.shared.backgroundBase, location: 1.0)
                ] : [
                    .init(color: legacyBleedColor.opacity(0.0), location: 0.0),
                    .init(color: legacyBleedColor.opacity(0.16 * bleedScale), location: 0.20),
                    .init(color: legacyBleedColor.opacity(0.42 * bleedScale), location: 0.62),
                    .init(color: legacyBleedColor.opacity(1.0 * bleedScale), location: 1.0)
                ]),
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: legacyGradientHeight)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .allowsHitTesting(false)
        }
    }

    private var detailHeroImageURL: String? {
        // Hero banners must be landscape artwork. Never stretch a portrait
        // poster/cover into the banner: text can be baked into the image even
        // when the artwork provider reports a null language.
        return resolvedHeroBackdropURL ?? searchResult.heroArtworkURL
    }

    // Re-run the titleless-artwork lookup when detail metadata supplies IMDb or
    // TVDB identifiers. The initial search result often has neither, so tying
    // the task only to stableIdentity permanently cached a failed first attempt.
    private var titlelessHeroLookupKey: String {
        let identity = searchResult.stableIdentity
        let movieIMDbID = movieDetail?.imdbId ?? ""
        let showIMDbID = tvShowDetail?.externalIds?.imdbId ?? ""
        let tvdbID: String
        if let value = tvShowDetail?.externalIds?.tvdbId {
            tvdbID = String(value)
        } else {
            tvdbID = ""
        }
        let resolvedAniListID = searchResult.animeIdentitySeed?.anilistId ?? animeMetadata?.id
        let anilistID = resolvedAniListID.map { String($0) } ?? ""
        let malID = searchResult.animeIdentitySeed?.malId.map { String($0) } ?? ""
        let mediaKind = (isAnimeShow || searchResult.isAnimeHint == true || searchResult.animeIdentitySeed != nil) ? "anime" : "regular"

        var components: [String] = []
        components.append(identity)
        components.append(movieIMDbID)
        components.append(showIMDbID)
        components.append(tvdbID)
        components.append(anilistID)
        components.append(malID)
        components.append(mediaKind)
        return components.joined(separator: "|")
    }

    @MainActor
    private func loadTitlelessHeroBackdrop() async {
        let identity = searchResult.stableIdentity
        // Anime detail cards use the database row as their local UI identity.
        // Artwork providers must receive the canonical AniList ID instead.
        let id = searchResult.isAnime
            ? (searchResult.animeIdentitySeed?.anilistId ?? searchResult.id)
            : (searchResult.isDatabaseOwnedEpisodicMedia
                ? (searchResult.catalogueTMDBID ?? searchResult.id)
                : searchResult.id)
        let isMovie = searchResult.isMovie
        guard id > 0, resolvedHeroBackdropURL == nil, searchResult.heroArtworkURL == nil else { return }

        // Always resolve the landscape hero through the server. A titleless
        // poster from Browse is only a fallback and must not prevent a real
        // backdrop/banner lookup.
        let imdbID = isMovie ? movieDetail?.imdbId : tvShowDetail?.externalIds?.imdbId
        let tvdbID = isMovie ? nil : tvShowDetail?.externalIds?.tvdbId
        guard !Task.isCancelled, searchResult.stableIdentity == identity else { return }

        // The artwork service caches misses too. Include late-arriving external identifiers
        // so metadata retries do not reuse the initial empty lookup result.
        let animeIdentity = searchResult.animeIdentitySeed
        let resolvedAniListID = animeIdentity?.anilistId ?? animeMetadata?.id
        let anilistID = resolvedAniListID.map { String($0) } ?? ""
        let malID = animeIdentity?.malId.map { String($0) } ?? ""
        let resolvedIMDbID = imdbID ?? ""
        let resolvedTVDBID: String
        if let value = tvdbID {
            resolvedTVDBID = String(value)
        } else {
            resolvedTVDBID = ""
        }

        var artworkCacheComponents: [String] = []
        // Bump the local artwork cache namespace with the landscape-only
        // contract so an older cached portrait/title-bearing poster cannot
        // reappear after this update.
        artworkCacheComponents.append("landscape-v3")
        artworkCacheComponents.append(identity)
        artworkCacheComponents.append(resolvedIMDbID)
        artworkCacheComponents.append(resolvedTVDBID)
        artworkCacheComponents.append(anilistID)
        artworkCacheComponents.append(malID)
        let artworkCacheKey = artworkCacheComponents.joined(separator: "|")
        let candidate = await TitlelessHeroArtworkService.shared.firstTitlelessURL(
            cacheKey: artworkCacheKey,
            tmdbID: databaseCatalogueDetail?.catalogueTMDBID
                ?? searchResult.catalogueTMDBID
                ?? (searchResult.isAnime ? 0 : id),
            artworkLookupID: searchResult.isAnime
                ? id
                : (searchResult.isDatabaseOwnedEpisodicMedia
                    ? (Int(searchResult.databaseId ?? "") ?? id)
                    : id),
            backdropPath: searchResult.backdropPath,
            isMovie: isMovie,
            isAnime: searchResult.isAnimeHint == true || searchResult.animeIdentitySeed != nil || isAnimeShow,
            title: searchResult.displayTitle,
            anilistID: resolvedAniListID,
            malID: animeIdentity?.malId,
            imdbID: imdbID,
            tvdbID: tvdbID
        )
        guard !Task.isCancelled,
              searchResult.stableIdentity == identity,
              resolvedHeroBackdropURL == nil,
              let candidate else { return }
        resolvedHeroBackdropURL = candidate
        if let url = URL(string: candidate) {
            KingfisherManager.shared.retrieveImage(with: url, options: [.backgroundDecode]) { _ in }
        }
    }
    @ViewBuilder
    private var tvAwareHeroImageSection: some View {
#if os(tvOS)
        heroImageSection
            .padding(.horizontal, -Self.tvHorizontalSafeInset)
#else
        heroImageSection
#endif
    }

#if os(tvOS)
    private static var tvHorizontalSafeInset: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        let inset = window?.safeAreaInsets.left ?? 0
        return inset > 0 ? inset : 80
    }
#endif

    @ViewBuilder
    private var headerSection: some View {
        if ExperimentalFeatureState.isEnabledAtLaunch {
            experimentalHeaderSection
        } else {
            legacyHeaderSection
        }
    }

    @ViewBuilder
    private var legacyHeaderSection: some View {
        // The hero backdrop owns the single centered title/logo overlay.
        // Keep this spacer for the legacy layout's original vertical rhythm.
        Color.clear
            .frame(height: 1)
            .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var experimentalHeaderSection: some View {
        VStack(alignment: .center, spacing: isTvOS ? 20 : (usesWideDetailLayout ? 13 : 10)) {
            // Keep the genre/metadata line and action row in one positioned
            // group. Previously only the buttons received the offset, leaving
            // genres behind when users moved the actions slider.
            VStack(alignment: .center, spacing: isTvOS ? 20 : (usesWideDetailLayout ? 13 : 10)) {
                if shouldShowHeroDetails, let metadata = detailMetadataLine {
                    Text(metadata)
                        .font(.system(
                            size: isTvOS ? 29 : (usesWideDetailLayout ? 20 : (showFullMetadata ? 17 * 0.72 : 17)),
                            weight: .semibold
                        ))
                        .foregroundColor(.white.opacity(0.92))
                        .lineLimit(showFullMetadata ? nil : 1)
                        .minimumScaleFactor(showFullMetadata ? 1 : 0.72)
                        .fixedSize(horizontal: false, vertical: showFullMetadata)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, isTvOS ? 60 : (usesWideDetailLayout ? 36 : 20))
                        .shadow(color: .black.opacity(0.70), radius: 8, x: 0, y: 3)
                        .contentShape(Rectangle())
#if !os(tvOS)
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                showFullMetadata.toggle()
                            }
                        }
                        .accessibilityHint("Tap to expand or collapse media details")
#endif
                }

                if shouldShowHeroActions {
                    experimentalPlayAndBookmarkSection
                        .padding(.top, isTvOS ? 16 : (usesWideDetailLayout ? 6 : 2))
                }
            }
            .offset(y: CGFloat(activeHeroActionsOffset))

            // Ratings share the synopsis position, so changing the synopsis
            // offset moves both elements together in portrait and landscape.
            if shouldShowHeroOverview || shouldShowHeroDetails {
                VStack(alignment: .center, spacing: isTvOS ? 12 : (usesWideDetailLayout ? 8 : 6)) {
                    if shouldShowHeroOverview {
                        experimentalHeroSynopsisSection
                    }
                    if shouldShowHeroDetails {
                        detailRatingChips
                    }
                }
                .padding(.top, isTvOS ? 12 : (usesWideDetailLayout ? 2 : 0))
                .offset(y: CGFloat(activeHeroSynopsisOffset))
            }
        }
        .frame(
            maxWidth: usesLandscapeDetailComposition
                ? wideDetailContentMaxWidth
                : (usesWideDetailLayout ? 520 : .infinity),
            alignment: .center
        )
        .frame(maxWidth: .infinity, alignment: .center)
        .offset(x: usesLandscapeDetailComposition ? CGFloat(landscapeContentHorizontalOffset) : 0)
        .padding(.top, usesWideDetailLayout ? 52 : 64)
        .padding(.bottom, isTvOS ? 60 : (usesWideDetailLayout ? 30 : 42))
        .background {
            if usesWideDetailLayout && !usesLandscapeDetailComposition {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .stroke(Color.white.opacity(0.18), lineWidth: 1)
                    )
            }
        }
    }

    @ViewBuilder
    private var titleArtwork: some View {
        // The selected poster already carries its title treatment. Reuse it
        // rather than requesting a separate logo asset.
        EmptyView()
    }

    @ViewBuilder
    private var titleText: some View {
        Text(searchResult.displayTitle)
            .font(ExperimentalFeatureState.isEnabledAtLaunch ? .system(size: isTvOS ? 76 : (usesWideDetailLayout ? 44 : 40), weight: .heavy) : .largeTitle)
            .fontWeight(.bold)
            .foregroundColor(.white)
            .lineLimit(3)
            .multilineTextAlignment(.center)
            .shadow(color: .black.opacity(0.5), radius: 4, x: 0, y: 2)
            .frame(maxWidth: .infinity, alignment: .center)
    }

    private var detailMetadataLine: String? {
        detailMetadataValues.isEmpty ? nil : detailMetadataValues.joined(separator: " \u{00B7} ")
    }

    private var detailMetadataValues: [String] {
        var values: [String] = []

        if let detailDate, !detailDate.isEmpty {
            values.append(detailDate)
        }

        if searchResult.isMovie {
            if let runtime = movieDetail?.runtime, runtime > 0,
               let runtimeText = movieDetail?.runtimeFormatted,
               !runtimeText.isEmpty {
                values.append(runtimeText)
            }
            if let status = movieDetail?.status, !status.isEmpty {
                values.append(status)
            }
        } else if let tvShowDetail {
            if let episodes = tvShowDetail.numberOfEpisodes, episodes > 0 {
                values.append("\(episodes) EPS")
            }
            if let status = tvShowDetail.status, !status.isEmpty {
                values.append(status)
            }
        }

        if isAnimeShow, let animeMetadata {
            if let rating = animeMetadata.rating, rating.value > 0 {
                values.append(rating.displayText)
            }
            if let season = animeMetadata.season, let year = animeMetadata.seasonYear {
                values.append("\(season.capitalized) \(year)")
            } else if let year = animeMetadata.seasonYear {
                values.append(String(year))
            }
            if animeMetadata.isAdult == true {
                values.append("Adult")
            }
            if let format = animeMetadata.format, !format.isEmpty {
                values.append(format.replacingOccurrences(of: "_", with: " ").capitalized)
            }
            if let tags = animeMetadata.tags {
                values.append(contentsOf: tags
                    .filter { $0.isMediaSpoiler != true }
                    .sorted { ($0.rank ?? 0) > ($1.rank ?? 0) }
                    .prefix(3)
                    .map(\.name))
            }
            if let nextEpisode = animeMetadata.nextAiringEpisode?.episode, nextEpisode > 0 {
                values.append("Next EP \(nextEpisode)")
            }
        }

        values.append(contentsOf: detailGenres.prefix(5).map(\.name))
        return values
    }

    private var detailDate: String? {
        let rawDate = searchResult.isMovie
            ? (movieDetail?.releaseDate ?? searchResult.releaseDate)
            : (tvShowDetail?.firstAirDate ?? searchResult.firstAirDate)
        guard let rawDate, !rawDate.isEmpty else { return nil }
        return String(rawDate.prefix(10))
    }

    private var detailGenres: [TMDBGenre] {
        if isAnimeShow || animeMetadata != nil || searchResult.isAnimeHint == true || searchResult.animeIdentitySeed != nil {
            return Self.mergedAnimeDetailGenres(
                animeGenres: animeGenreLabels
            )
        }
        let resolved = searchResult.isMovie ? (movieDetail?.genres ?? []) : (tvShowDetail?.genres ?? [])
        if !resolved.isEmpty { return resolved }
        return Self.mergedAnimeDetailGenres(animeGenres: searchResult.genreNames ?? [])
    }

    /// Anime genre labels come exclusively from AniList and MAL. The helper is
    /// additive: AniList can render immediately, then MAL appends its missing labels.
    private static func mergedAnimeDetailGenres(animeGenres: [String]) -> [TMDBGenre] {
        var seen = Set<String>()
        let unique = animeGenres.compactMap { rawValue -> String? in
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = value.lowercased()
                .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .joined()
            guard !value.isEmpty, !key.isEmpty, seen.insert(key).inserted else { return nil }
            return value
        }
        return unique.enumerated().map { index, name in
            TMDBGenre(id: -2_000_000 - index, name: name)
        }
    }

    private func startAnimeMALGenreLoad(malId: Int?, routeIdentity: String) {
        guard let malId = RemoteMediaNumericBoundary.positiveIdentifier(malId),
              animeGenreLoadID != malId else { return }
        animeGenreLoadTask?.cancel()
        animeGenreLoadID = malId
        animeGenreLoadTask = Task {
            let labels = await EclipseServerCatalogService.shared.fetchAnimeGenres(malId: malId)
            guard !Task.isCancelled, !labels.isEmpty else { return }
            await MainActor.run {
                guard self.searchResult.stableIdentity == routeIdentity else { return }
                self.animeMALGenreLabels = labels
                self.animeGenreLabels = Self.mergedAnimeDetailGenres(
                    animeGenres: self.animeGenreLabels + labels
                ).map(\.name)
                Logger.shared.log("AnimeGenres: appended MAL genre labels malId=\(malId)", type: "AniList")
            }
        }
    }

    private var detailVoteAverage: Double? {
        searchResult.isMovie ? (movieDetail?.voteAverage ?? searchResult.voteAverage) : (tvShowDetail?.voteAverage ?? searchResult.voteAverage)
    }

    private var usesAnimeSpecificAgeRating: Bool {
        if isAnimeShow || searchResult.animeIdentitySeed != nil || searchResult.isAnimeHint == true {
            return true
        }
        guard searchResult.genreIds?.contains(16) == true else { return false }
        let language = searchResult.originalLanguage?.lowercased() ?? ""
        return ["ja", "zh", "ko"].contains(where: language.hasPrefix)
            || searchResult.originCountry?.contains(where: { ["JP", "CN", "KR", "TW"].contains($0) }) == true
    }

    private var detailAgeRating: String? {
        if usesAnimeSpecificAgeRating {
            guard let animeAgeCertification else {
                // Keep the age field visible after the detail payload is ready,
                // even when AniList/MAL rating metadata has no match. The chip
                // updates automatically if the independent lookup later succeeds.
                return hasLoadedContent ? "Not rated" : nil
            }
            return animeAgeCertification.ageBand
        }

        // Observe the store revision so a rating fetched independently of the
        // detail request updates this chip without requiring the page to reopen.
        let _ = tmdbMaturityRatingStore.revision
        let certification = searchResult.isMovie
            ? movieDetail?.releaseDates?.preferredCertification
            : tvShowDetail?.contentRatings?.preferredCertification
        if let certification { return certification.ageBand }
        if let databaseRating = searchResult.ageRating?.trimmingCharacters(in: .whitespacesAndNewlines),
           !databaseRating.isEmpty {
            return databaseRating
        }
        if let rating = tmdbMaturityRatingStore.rating(isMovie: searchResult.isMovie, id: searchResult.id) {
            return rating == .unknown ? "Not rated" : rating.ageBand
        }
        return hasLoadedContent ? "Not rated" : nil
    }

    @MainActor
    private func loadAnimeAgeCertificationIfNeeded(preferredAniListID: Int? = nil) async {
        let requestID = UUID()
        animeAgeRatingRequestID = requestID
        animeAgeCertification = nil
        guard usesAnimeSpecificAgeRating else { return }

        // A detail view can be reused while its media or language changes.
        // Never let an older metadata request publish into the new detail.
        let requestIdentity = searchResult.stableIdentity
        let requestLanguage = selectedLanguage
        let seededIdentity = searchResult.animeIdentitySeed
        var resolvedMALID = ratingMALID ?? seededIdentity?.malId
        let seededID = [
            preferredAniListID,
            exactAnimeNavigationSeedAniListId,
            seededIdentity?.anilistId
        ].compactMap { $0 }.first(where: { $0 > 0 })

        let anilistID: Int?
        if searchResult.isAnime {
            // The Anime and Series database owns anime identity and metadata.
            // Age-rating fallback is resolved server-side by MAL ID/title, never AniList.
            anilistID = nil
        } else if let seededID {
            anilistID = seededID
        } else {
            let resolvedIdentity = await AniListService.shared.searchAnimeIdentity(
                title: searchResult.displayTitle
            )
            resolvedMALID = resolvedMALID ?? resolvedIdentity?.malId
            let resolvedID = resolvedIdentity?.anilistId
            guard !Task.isCancelled,
                  animeAgeRatingRequestID == requestID,
                  searchResult.stableIdentity == requestIdentity,
                  selectedLanguage == requestLanguage else { return }
            if let resolvedID, resolvedID > 0 {
                // Exact, unambiguous title fallback also covers anime opened
                // before the catalogue has attached an AniList identity.
                anilistID = resolvedID
            } else if (resolvedMALID ?? 0) > 0 {
                // DubFinder may supply a verified MAL identity before an
                // AniList crosswalk is available. The server can query Jikan
                // directly with that MAL ID instead of incorrectly showing
                // "Not rated" merely because AniList did not match.
                anilistID = nil
            } else {
                // Keep the title-based lookup available when neither provider
                // has supplied a numeric crosswalk yet. The server accepts only
                // an exact Jikan title/alias match with a compatible release year.
                anilistID = nil
            }
        }

        let animeReleaseYear = searchResult.firstAirDate.flatMap { Int(String($0.prefix(4))) }
        let rating = await EclipseServerCatalogService.shared.fetchAnimeAgeRating(
            anilistID: anilistID,
            malID: resolvedMALID,
            title: searchResult.displayTitle,
            year: animeReleaseYear
        )
        guard !Task.isCancelled,
              animeAgeRatingRequestID == requestID,
              searchResult.stableIdentity == requestIdentity,
              selectedLanguage == requestLanguage else { return }
        animeAgeCertification = rating
    }

    @ViewBuilder
    private var detailRatingChips: some View {
        let tmdbRating = detailVoteAverage
        let ageRating = mediaDetailAgeRatingEnabled ? detailAgeRating : nil
        if (tmdbRating ?? 0) > 0 || traktRating != nil || (isAnimeShow && animeRating?.source == .myAnimeList) || ageRating != nil {
            HStack(spacing: isTvOS ? 24 : (usesWideDetailLayout ? 15 : 11)) {
                if let tmdbRating, tmdbRating > 0 {
                    ratingChip(label: "TMDB", value: String(format: "%.1f", tmdbRating), tint: .cyan)
                }

                if let traktRating {
                    ratingChip(label: "Trakt", value: traktRating.displayText, tint: .red)
                }

                if isAnimeShow, let animeRating, animeRating.source == .myAnimeList {
                    ratingChip(label: "MAL", value: String(format: "%.1f", animeRating.value), tint: .blue)
                }

                if let ageRating {
                    ratingChip(label: "Age", value: ageRating, tint: .orange)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.74)
            .padding(.horizontal, isTvOS ? 60 : (usesWideDetailLayout ? 36 : 24))
        }
    }

    private func ratingChip(label: String, value: String, tint: Color) -> some View {
        HStack(spacing: isTvOS ? 9 : 5) {
            Text(label)
                .font(.system(size: isTvOS ? 16 : (usesWideDetailLayout ? 12 : 10), weight: .heavy))
                .foregroundColor(label == "TMDB" ? .white : tint)
                .padding(.horizontal, isTvOS ? 9 : 4)
                .padding(.vertical, isTvOS ? 5 : 2)
                .background(
                    RoundedRectangle(cornerRadius: isTvOS ? 5 : 3, style: .continuous)
                        .fill(label == "TMDB" ? tint.opacity(0.42) : tint.opacity(0.22))
                )
            Text(value)
                .font(.system(size: isTvOS ? 30 : (usesWideDetailLayout ? 21 : 18), weight: .semibold))
                .foregroundColor(.white)
        }
        .shadow(color: .black.opacity(0.55), radius: 5, x: 0, y: 2)
    }

    @ViewBuilder
    private var synopsisSection: some View {
        if ExperimentalFeatureState.isEnabledAtLaunch {
            experimentalSynopsisSection
        } else {
            legacySynopsisSection
        }
    }

    @ViewBuilder
    private var legacySynopsisSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let overviewText = currentOverviewText {
                Text(showFullSynopsis ? overviewText : String(overviewText.prefix(200)) + (overviewText.count > 200 ? "..." : ""))
                    .font(.body)
                    .foregroundColor(.white)
                    .lineLimit(showFullSynopsis ? nil : 3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal)
#if !os(tvOS)
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.3)) {
                            showFullSynopsis.toggle()
                        }
                    }
#endif
#if os(tvOS)
                if overviewText.count > 200 {
                    tvSynopsisToggleButton
                        .padding(.top, 12)
                }
#endif
            }
        }
    }

    @ViewBuilder
    private var experimentalSynopsisSection: some View {
        if let overviewText = currentOverviewText {
            VStack(spacing: isTvOS ? 20 : 10) {
                Text(showFullSynopsis ? overviewText : String(overviewText.prefix(240)) + (overviewText.count > 240 ? "..." : ""))
                    .font(.system(size: isTvOS ? 29 : (usesWideDetailLayout ? 21 : 18), weight: .regular))
                    .foregroundColor(.white.opacity(0.90))
                    .lineLimit(showFullSynopsis ? nil : 4)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .shadow(color: .black.opacity(0.42), radius: 6, x: 0, y: 3)
#if !os(tvOS)
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.3)) {
                            showFullSynopsis.toggle()
                        }
                    }
#endif
#if os(tvOS)
                if overviewText.count > 240 {
                    tvSynopsisToggleButton
                }
#endif
            }
            .frame(maxWidth: .infinity)

            .padding(.horizontal, isTvOS ? 300 : (usesWideDetailLayout ? 80 : 28))
        }
    }

    @ViewBuilder
    private var experimentalHeroSynopsisSection: some View {
        if let overviewText = currentOverviewText {

            let canExpand = overviewText.count > 150
#if os(tvOS)
            VStack(spacing: 24) {
                Text(overviewText)
                    .font(.system(size: 29, weight: .regular))
                    .foregroundColor(.white.opacity(0.92))
                    .lineLimit(showFullSynopsis ? nil : 4)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                    .padding(.horizontal, 300)
                    .shadow(color: .black.opacity(0.60), radius: 7, x: 0, y: 3)

                if canExpand {
                    tvSynopsisToggleButton
                }
            }
#else
            Text(overviewText)
                .font(.system(size: usesWideDetailLayout ? 18 : 18, weight: .regular))
                .foregroundColor(.white.opacity(0.92))
                .lineLimit(showFullSynopsis ? nil : 4)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, usesWideDetailLayout ? 40 : 28)
                .shadow(color: .black.opacity(0.60), radius: 7, x: 0, y: 3)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard canExpand else { return }
                    withAnimation(.easeInOut(duration: 0.28)) {
                        showFullSynopsis.toggle()
                    }
                }
#endif
        }
    }

#if os(tvOS)
    private var tvSynopsisToggleButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.28)) {
                showFullSynopsis.toggle()
            }
        } label: {
            Label(
                showFullSynopsis ? "Show Less" : "Read More",
                systemImage: showFullSynopsis ? "chevron.up" : "chevron.down"
            )
        }

        .buttonStyle(.bordered)
    }
#endif

    private var currentOverviewText: String? {
        let trimmedSynopsis = synopsis.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSynopsis.isEmpty {
            return trimmedSynopsis
        }

        let overview = searchResult.isMovie ? movieDetail?.overview : tvShowDetail?.overview
        let trimmedOverview = overview?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmedOverview, !trimmedOverview.isEmpty else { return nil }
        return trimmedOverview
    }

    @ViewBuilder
    private var playAndBookmarkSection: some View {
        if ExperimentalFeatureState.isEnabledAtLaunch {
            experimentalPlayAndBookmarkSection
        } else {
            legacyPlayAndBookmarkSection
        }
    }

    @ViewBuilder
    private var legacyPlayAndBookmarkSection: some View {
        HStack(spacing: 8) {
            Button(action: {
                searchInServices()
            }) {
                HStack {
                    Image(systemName: canUseMainPlayButton ? "play.fill" : "exclamationmark.triangle")

                    Text(canUseMainPlayButton ? playButtonText : "No Sources")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .padding(.horizontal, 25)
                .applyLiquidGlassBackground(
                    cornerRadius: 12,
                    fallbackFill: canUseMainPlayButton ? Color.black.opacity(0.2) : Color.gray.opacity(0.3),
                    fallbackMaterial: canUseMainPlayButton ? .ultraThinMaterial : .thinMaterial,
                    glassTint: canUseMainPlayButton ? nil : Color.gray.opacity(0.3)
                )
                .foregroundColor(canUseMainPlayButton ? .white : .secondary)
                .cornerRadius(8)
            }
            .disabled(!canUseMainPlayButton)
#if os(tvOS)
            .focused($tvDetailFocus, equals: .play)
            .accessibilityIdentifier("tv.detail.play")
#endif

            Button(action: {
                toggleBookmark()
            }) {
                Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark")
                    .font(.title2)
                    .frame(width: 42, height: 42)
                    .applyLiquidGlassBackground(cornerRadius: 12)
                    .foregroundColor(isBookmarked ? .yellow : .white)
                    .cornerRadius(8)
            }
#if os(tvOS)
            .focused($tvDetailFocus, equals: .bookmark)
#endif

#if !os(tvOS)
            if !searchResult.isMovie {
                Button {
                    showingNotificationOptions = true
                } label: {
                    Image(systemName: isFollowingLocalNotifications ? "bell.fill" : "bell")
                        .font(.title2)
                        .frame(width: 42, height: 42)
                        .applyLiquidGlassBackground(cornerRadius: 12)
                        .foregroundColor(isFollowingLocalNotifications ? accentManager.currentAccentColor : .white)
                        .cornerRadius(8)
                }
                .accessibilityLabel("Notifications")
                .accessibilityValue(isFollowingLocalNotifications ? "Following" : "Not following")
            }

            if searchResult.isMovie {
                Button(action: {
                    downloadInServices()
                }) {
                    Image(systemName: downloadButtonIcon)
                        .font(.title2)
                        .frame(width: 42, height: 42)
                        .applyLiquidGlassBackground(
                            cornerRadius: 12,
                            glassTint: downloadButtonTint
                        )
                        .foregroundColor(downloadButtonColor)
                        .cornerRadius(8)
                }
                .disabled(!hasActiveSources || isCurrentlyDownloading)
            }
#endif

            Button(action: {
                showingAddToCollection = true
            }) {
                Image(systemName: "plus")
                    .font(.title2)
                    .frame(width: 42, height: 42)
                    .applyLiquidGlassBackground(cornerRadius: 12)
                    .foregroundColor(.white)
                    .cornerRadius(8)
            }
#if os(tvOS)
            .focused($tvDetailFocus, equals: .collection)
            .accessibilityIdentifier("tv.detail.collection")
#else
            .accessibilityLabel("Add to Collection")
#endif
        }
        .padding(.horizontal)
    }

    private var playButtonCornerRadius: CGFloat {
        isTvOS ? 26 : (usesWideDetailLayout ? 20 : 17)
    }

    @ViewBuilder
    private var experimentalPlayAndBookmarkSection: some View {
        VStack(spacing: isTvOS ? 30 : (usesWideDetailLayout ? 18 : 15)) {
            Button(action: {
#if os(tvOS)
                if canUseMainPlayButton {
                    searchInServices()
                } else {
                    showingTVNoSourcesGuidance = true
                }
#else
                searchInServices()
#endif
            }) {
                Text(canUseMainPlayButton ? playButtonText : "No Sources")
                    .font(.system(size: isTvOS ? 34 : (usesWideDetailLayout ? 25 : 22), weight: .bold))
                    .foregroundColor(canUseMainPlayButton ? .black : .white.opacity(0.62))
                    .lineLimit(1)
                    .minimumScaleFactor(0.76)
                    .frame(maxWidth: .infinity)
                    .frame(height: isTvOS ? 80 : (usesWideDetailLayout ? 58 : 52))
                    .background(
                        RoundedRectangle(cornerRadius: playButtonCornerRadius, style: .continuous)
                            .fill(canUseMainPlayButton ? Color.white.opacity(0.72) : Color.white.opacity(0.16))
                            .background(
                                RoundedRectangle(cornerRadius: playButtonCornerRadius, style: .continuous)
                                    .fill(.ultraThinMaterial)
                                    .opacity(0.72)
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: playButtonCornerRadius, style: .continuous)
                            .stroke(Color.white.opacity(0.32), lineWidth: 1)
                    )
            }
#if os(tvOS)
            .buttonStyle(TVMediaCardButtonStyle())
            .accessibilityLabel(canUseMainPlayButton ? playButtonText : "No playable source")
            .accessibilityHint(canUseMainPlayButton ? "Finds a stream and starts playback." : "Explains how to add a source.")
            .focused($tvDetailFocus, equals: .play)
            .accessibilityIdentifier("tv.detail.play")
            .alert("No Sources Installed", isPresented: $showingTVNoSourcesGuidance) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Eclipse ships without content sources. Add a Service, Stremio addon, or plugin in Settings › Services, then come back to play this title.")
            }
#else
            .buttonStyle(PlainButtonStyle())
            .disabled(!canUseMainPlayButton)
#endif

            HStack(spacing: isTvOS ? 44 : (usesWideDetailLayout ? 30 : 22)) {
                experimentalActionButton(
                    systemName: "rectangle.stack.badge.plus",
                    foregroundColor: .white,
                    title: "Add to Collection",
                    hint: "Opens the collection picker."
                ) {
                    showingAddToCollection = true
                }
#if os(tvOS)
                .focused($tvDetailFocus, equals: .collection)
                .accessibilityIdentifier("tv.detail.collection")
#endif

                experimentalActionButton(
                    systemName: isBookmarked ? "heart.fill" : "heart",
                    foregroundColor: .white,
                    title: "Bookmark",
                    hint: "Adds or removes this title from Bookmarks.",
                    selectionState: isBookmarked
                ) {
                    toggleBookmark()
                }
#if os(tvOS)
                .focused($tvDetailFocus, equals: .bookmark)
#endif

#if !os(tvOS)
                if !searchResult.isMovie {
                    experimentalActionButton(
                        systemName: isFollowingLocalNotifications ? "bell.fill" : "bell",
                        foregroundColor: isFollowingLocalNotifications ? accentManager.currentAccentColor : .white,
                        title: "Notifications",
                        hint: "Choose episode and future-season alerts.",
                        selectionState: isFollowingLocalNotifications
                    ) {
                        showingNotificationOptions = true
                    }
                }

                if searchResult.isMovie {
                    experimentalActionButton(
                        systemName: downloadButtonIcon,
                        foregroundColor: downloadButtonColor,
                        title: "Download",
                        hint: "Finds a downloadable stream."
                    ) {
                        downloadInServices()
                    }
                    .disabled(!hasActiveSources || isCurrentlyDownloading)
                }
#endif
            }
        }
        .padding(.horizontal, isTvOS ? 60 : (usesWideDetailLayout ? 36 : 28))

#if os(tvOS)
        .frame(maxWidth: 900)
#endif
    }

    private func experimentalActionButton(
        systemName: String,
        foregroundColor: Color,
        title: String,
        hint: String,
        selectionState: Bool? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: isTvOS ? 34 : (usesWideDetailLayout ? 26 : 22), weight: .semibold))
                .foregroundColor(foregroundColor)
                .frame(width: isTvOS ? 72 : (usesWideDetailLayout ? 54 : 48), height: isTvOS ? 72 : (usesWideDetailLayout ? 54 : 48))
                .shadow(color: .black.opacity(0.45), radius: 6, x: 0, y: 2)
                .contentShape(Circle())
        }
#if os(tvOS)
        .buttonStyle(TVMediaCardButtonStyle())
#else
        .buttonStyle(PlainButtonStyle())
#endif
        .accessibilityLabel(title)
        .accessibilityValue(selectionState.map { $0 ? "Selected" : "Not selected" } ?? "")
        .accessibilityHint(hint)
    }

#if os(tvOS)

    private var preferredTVInitialFocus: TVDetailFocus? {
        if isLoading { return .loading }
        if errorMessage != nil { return .error }
        guard shouldShowHeroActions else { return .content }
        if ExperimentalFeatureState.isEnabledAtLaunch || canUseMainPlayButton {
            return .play
        }
        return .collection
    }

#endif

    @ViewBuilder
    private var episodesSection: some View {
        if !searchResult.isMovie {
            TVShowSeasonsSection(
                tvShow: tvShowDetail,
                isAnime: isAnimeShow,
                selectedSeason: $selectedSeason,
                seasonDetail: $seasonDetail,
                selectedEpisodeForSearch: Binding(get: { selectedEpisodeForSearch }, set: {
                    trackerPlaybackPresentationGeneration = UUID()
                    selectedEpisodeForSearch = $0
                }),
                specialEpisodeContext: $selectedSpecialEpisodeContext,
                seasonSelectorInsertedContent: AnyView(specialsOVASection),
                hasSpecialEpisodeChoices: !hideAnimeSpecialsAndOVAs && !animeSpecialEntries.isEmpty,
                animeEpisodes: anilistEpisodes,
                catalogueEpisodes: activeCatalogueEpisodes,
                catalogueEpisodeSourceOnly: databaseCatalogueDetail?.catalogueEpisodeSourceOnly
                    ?? searchResult.catalogueEpisodeSourceOnly == true,
                // This entire detail route is database-owned, even when an older
                // browse payload omitted the server-verified marker. Never expand
                // the episode list from TMDB; use only persisted database episodes.
                databaseCatalogueIsAuthoritative: searchResult.isAnime || searchResult.isDatabaseOwnedEpisodicMedia,
                animeEpisodeContextIndex: AnimeEpisodeContextIndex(episodes: anilistEpisodes ?? []),
                animeSeasonTitles: animeSeasonTitles,
                animeSeasonRomajiTitles: animeSeasonRomajiTitles,
                animeSeasonAniListIds: animeSeasonAniListIds,
                animeSeasonKitsuIds: animeSeasonKitsuIds,
                animeProviderAliases: animeProviderAliases,
                nextEpisodeNotificationRoute: nextEpisodeNotificationRoute,
                showsMetadataDetails: false,
                showsInsertedContent: false,
                defersInitialSeasonLoad: initialNotificationSelection.map {
                    handledNotificationSelectionID != $0.id
                } ?? false,
                tmdbService: tmdbService
            ) {
                EmptyView()
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("mediaDetail.episodeChooser")
#if os(tvOS)
            .focusScope(tvEpisodeChooserFocusScope)
            .focusSection()
#endif
        }
    }

    @ViewBuilder
    private func mediaDetailElementView(_ element: MediaDetailElement) -> some View {
        Group {
        switch element {
        case .actions:
            playAndBookmarkSection
        case .overview:
            synopsisSection
        case .details:
            if searchResult.isMovie {
                MovieDetailsSection(
                    movie: movieDetail,
                    compactHeroMetadata: ExperimentalFeatureState.isEnabledAtLaunch
                )
            } else {
                TVShowDetailsSection(
                    tvShow: tvShowDetail,
                    ratingOverride: isAnimeShow ? animeRating?.displayText : nil,
                    fallbackGenres: searchResult.genreNames ?? [],
                    fallbackAgeRating: searchResult.ageRating,
                    compactHeroMetadata: ExperimentalFeatureState.isEnabledAtLaunch
                )
            }
        case .cast:
            if !castMembers.isEmpty {
                castSection
            }
        case .similarTitles:
            similarTitlesSection
        case .ratingNotes:
            StarRatingView(
                mediaId: searchResult.id,
                isMovie: searchResult.isMovie,
                isAnime: isAnimeShow,
                usesIPadAtmosphereStyle: ExperimentalFeatureState.isEnabledAtLaunch && usesWideDetailLayout,
                seasonNumber: selectedSpecialEpisodeContext?.localSeasonNumber ?? selectedSeason?.seasonNumber,
                seasonTitle: selectedSpecialEpisodeContext?.title ?? selectedSeason?.name,
                knownAniListID: ratingAniListID,
                knownMALID: ratingMALID,
                allowsTMDBSeasonScope: !isLoading && anilistEpisodes == nil && selectedSpecialEpisodeContext == nil
            )
            .offset(y: CGFloat(usesLandscapeDetailComposition ? landscapeRatingNotesOffset : portraitRatingNotesOffset))
        case .traktComments:
            traktCommentsSection
        case .episodes:
            episodesSection
                .id(Self.notificationEpisodesAnchor)
        case .stills:
            experimentalStillsSection
        case .trailers:
            experimentalTrailersSection
        }
        }
        .offset(x: usesLandscapeDetailComposition ? CGFloat(landscapeContentHorizontalOffset) : 0)
    }

    private func originalTitleForSearchSheet(_ episode: TMDBEpisode?) -> String? {
        guard isAnimeShow,
              let seasonNumber = episode?.seasonNumber,
              let seasonRomaji = animeSeasonRomajiTitles[seasonNumber],
              !seasonRomaji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return romajiTitle
        }
        return seasonRomaji
    }

    private func playbackContextForSearchSheet(_ episode: TMDBEpisode?) -> EpisodePlaybackContext? {
        if isAnimeTrackerMovieRoute {
            guard let intent = trackerPlaybackIntent, let snapshot = trackerPlaybackSnapshot,
                  trackerManager.libraryPlaybackSnapshotIsCurrent(snapshot, intent: intent),
                  let entry = snapshot.currentEntry, let movie = movieDetail,
                  let feature = TrackerLibraryPlaybackPolicy.verifiedAnimeFeatureEpisode(entry: entry, movie: movie) else { return nil }
            return trackerFeatureMovieContext(entry: entry, episode: feature)
        }
        guard isAnimeShow, let episode else { return nil }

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

        let aniEpisode = anilistEpisodes?.first {
            $0.seasonNumber == episode.seasonNumber && $0.number == episode.episodeNumber
        }
        let absoluteEpisodeNumber = animeAbsoluteEpisodeNumber(for: episode)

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
                let canonical = canonicalAnimeProviderID($0)
                return canonical > 0 ? canonical : nil
            },
            malMediaId: exactAnimeMALID(
                for: animeSeasonAniListIds[episode.seasonNumber]
            ),
            kitsuMediaId: animeSeasonKitsuIds[episode.seasonNumber],
            tmdbSeasonNumber: aniEpisode?.tmdbSeasonNumber,
            tmdbEpisodeNumber: aniEpisode?.tmdbEpisodeNumber,
            tmdbEpisodeOffset: nil,
            animeAbsoluteEpisodeNumber: absoluteEpisodeNumber,
            animeSeasonEpisodeCount: animeSeasonEpisodeCount(for: episode.seasonNumber),
            isSpecial: false,
            titleOnlySearch: aniEpisode?.unitProjection?.edition == .feature,
            unitProjection: aniEpisode?.unitProjection
        )
    }

    private func exactNextEpisodePlaybackContext(
        for episode: TMDBEpisode?
    ) -> EpisodePlaybackContext? {
        guard let context = nextEpisodePlaybackContextOverride,
              let episode,
              context.localSeasonNumber == episode.seasonNumber,
              context.localEpisodeNumber == episode.episodeNumber else {
            return nil
        }
        return context
    }

    private func animeAbsoluteEpisodeNumber(for episode: TMDBEpisode) -> Int? {
        guard let anilistEpisodes else { return nil }

        var absolute = 0
        for aniEpisode in anilistEpisodes.sorted(by: episodeSort) {
            absolute += 1
            if aniEpisode.seasonNumber == episode.seasonNumber && aniEpisode.number == episode.episodeNumber {
                return absolute
            }
        }

        return nil
    }

    private func animeSeasonEpisodeCount(for seasonNumber: Int) -> Int? {
        guard let anilistEpisodes else { return nil }
        let count = anilistEpisodes.filter { $0.seasonNumber == seasonNumber }.count
        return count > 0 ? count : nil
    }

    private func toggleBookmark() {
        withAnimation(.easeInOut(duration: 0.2)) {
            libraryManager.toggleBookmark(for: searchResult)
            updateBookmarkStatus()
        }
    }

    private var experimentalExtrasCardWidth: CGFloat {
        isTvOS ? 480 : (usesWideDetailLayout ? 330 : 250)
    }

    private var experimentalExtrasCardHeight: CGFloat {
        isTvOS ? 270 : (usesWideDetailLayout ? 186 : 142)
    }

    @ViewBuilder
    private var experimentalStillsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            experimentalSectionTitle("Stills", isLoading: isLoadingExperimentalExtras && detailStills.isEmpty)

            if detailStills.isEmpty && !isLoadingExperimentalExtras {
                experimentalEmptyCard(title: nil, message: "No stills available")
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(Array(detailStills.prefix(10).enumerated()), id: \.offset) { index, still in
                            ZStack(alignment: .topTrailing) {
                                KFImage(URL(string: still.fullURL))

                                    .setProcessor(DownsamplingImageProcessor(size: mediaImageDecodeSize(width: experimentalExtrasCardWidth, height: experimentalExtrasCardHeight)))
                                    .placeholder {
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .fill(Color.white.opacity(0.08))
                                    }
                                    .resizable()
                                    .aspectRatio(16/9, contentMode: .fill)
                                    .frame(width: experimentalExtrasCardWidth, height: experimentalExtrasCardHeight)
                                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .stroke(Color.white.opacity(0.08), lineWidth: 1)
                                    )

#if os(macOS)
                                MacArtworkActions(urlString: still.fullURL).padding(10)
#elseif os(iOS)
                                Button {
                                    saveStillToPhotos(still)
                                } label: {
                                    Group {
                                        if savingStillURL == still.fullURL {
                                            ProgressView()
                                                .tint(.white)
                                        } else {
                                            Image(systemName: "square.and.arrow.down")
                                        }
                                    }
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 38, height: 38)
                                    .background(.ultraThinMaterial, in: Circle())
                                }
                                .buttonStyle(.plain)
                                .disabled(savingStillURL != nil)
                                .padding(10)
                                .accessibilityLabel(savingStillURL == still.fullURL ? "Saving still" : "Save still to Photos")
#endif
                            }
#if os(iOS)
                            .contextMenu {
                                Button {
                                    saveStillToPhotos(still)
                                } label: {
                                    Label("Save to Photos", systemImage: "square.and.arrow.down")
                                }
                                .disabled(savingStillURL != nil)
                            }
#elseif os(tvOS)
                            .focusable()
                            .focused($tvFocusedStillIndex, equals: index)
                            .scaleEffect(tvFocusedStillIndex == index ? 1.05 : 1.0)
                            .animation(.easeOut(duration: 0.16), value: tvFocusedStillIndex)
#endif
                        }
                    }
                    .padding(.horizontal)
#if os(tvOS)
                    .padding(.vertical, 12)
#endif
                }
            }
        }
    }

#if os(iOS)
    @MainActor
    private func saveStillToPhotos(_ still: TMDBImage) {
        guard savingStillURL == nil else { return }
        let stillURLString = still.fullURL
        savingStillURL = stillURLString

        Task {
            do {
                let authorization = await photoAddAuthorizationStatus()
                guard authorization == .authorized || authorization == .limited else {
                    savingStillURL = nil
                    stillPhotoSaveNotice = StillPhotoSaveNotice(
                        title: "Photos Access Needed",
                        message: "Allow Eclipse to add photos in Settings, then try saving this still again.",
                        offersSettings: authorization == .denied || authorization == .restricted
                    )
                    return
                }

                guard let url = URL(string: stillURLString) else {
                    throw StillPhotoSaveError.invalidURL
                }
                let (data, response) = try await URLSession.shared.data(from: url)
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw StillPhotoSaveError.invalidResponse
                }
                guard (200...299).contains(httpResponse.statusCode) else {
                    throw StillPhotoSaveError.httpStatus(httpResponse.statusCode)
                }
                let mimeType = response.mimeType?.lowercased()
                guard !data.isEmpty,
                      mimeType == nil || mimeType?.hasPrefix("image/") == true else {
                    throw StillPhotoSaveError.invalidResponse
                }

                try await addStillDataToPhotos(data)
                savingStillURL = nil
                stillPhotoSaveNotice = StillPhotoSaveNotice(
                    title: "Saved to Photos",
                    message: "The full-resolution still was added to your photo library.",
                    offersSettings: false
                )
            } catch {
                savingStillURL = nil
                stillPhotoSaveNotice = StillPhotoSaveNotice(
                    title: "Couldn’t Save Still",
                    message: error.localizedDescription,
                    offersSettings: false
                )
                Logger.shared.log("Failed to save TMDB still to Photos: \(error.localizedDescription)", type: "Error")
            }
        }
    }

    private func photoAddAuthorizationStatus() async -> PHAuthorizationStatus {
        let currentStatus = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        guard currentStatus == .notDetermined else { return currentStatus }

        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status)
            }
        }
    }

    private func addStillDataToPhotos(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: nil)
            } completionHandler: { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: StillPhotoSaveError.invalidResponse)
                }
            }
        }
    }
#endif

    @ViewBuilder
    private var experimentalTrailersSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            experimentalSectionTitle("Trailers", isLoading: isLoadingExperimentalExtras && detailTrailers.isEmpty)

            if detailTrailers.isEmpty && !isLoadingExperimentalExtras {
                experimentalEmptyCard(title: nil, message: "No trailers available")
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(Array(detailTrailers.prefix(8).enumerated()), id: \.offset) { _, trailer in
                            if let destination = trailer.playbackURL {
                                Link(destination: destination) {
                                    experimentalTrailerCard(trailer)
                                }
#if os(tvOS)
                                .buttonStyle(TVMediaCardButtonStyle())
#else
                                .buttonStyle(.plain)
#endif
                            } else {
                                experimentalTrailerCard(trailer)
                            }
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }

    private func experimentalTrailerCard(_ trailer: TMDBVideo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                if !trailer.thumbnailURLs.isEmpty {
                    ResilientArtworkImage(
                        urls: trailer.thumbnailURLs,
                        decodeSize: mediaImageDecodeSize(width: experimentalExtrasCardWidth, height: experimentalExtrasCardHeight),
                        contentMode: .fill
                    ) {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                    }
                } else {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                }

                Circle()
                    .fill(Color.black.opacity(0.48))

                    .frame(width: isTvOS ? 88 : 48, height: isTvOS ? 88 : 48)
                    .overlay(
                        Image(systemName: "play.fill")
                            .font(.headline)
                            .foregroundColor(.white)
                            .offset(x: 1)
                    )
            }
            .frame(width: experimentalExtrasCardWidth, height: experimentalExtrasCardHeight)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            )

            Text(trailer.name)
                .font(.subheadline)
                .fontWeight(.medium)
                .foregroundColor(.white)
                .lineLimit(1)
                .frame(width: experimentalExtrasCardWidth, alignment: .leading)
        }

#if os(tvOS)
        .padding(.vertical, 20)
#endif
    }

    private func experimentalSectionTitle(_ title: String, isLoading: Bool) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.title2)
                .fontWeight(.bold)
                .foregroundColor(.white)

            if isLoading {
                EclipseLoadingIndicator()
                    .scaleEffect(0.75)
            }

            Spacer()
        }
        .padding(.horizontal)
    }

    private func experimentalEmptyCard(title: String?, message: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                Text(title)
                    .font(.title2)
                    .fontWeight(.bold)
                    .foregroundColor(.white)
            }

            HStack(spacing: 12) {
                Image(systemName: "rectangle.slash")
                    .font(.title3)
                    .foregroundColor(.white.opacity(0.5))

                Text(message)
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.62))

                Spacer()
            }
            .padding(16)
            .background(Color.white.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            )
        }
        .padding(.horizontal)
    }

    @ViewBuilder
    private var similarTitlesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            experimentalSectionTitle(similarTitlesSectionTitle, isLoading: isLoadingSimilarTitles && similarTitles.isEmpty)

            if similarTitles.isEmpty && !isLoadingSimilarTitles {
                experimentalEmptyCard(
                    title: nil,
                    message: similarTitlesLoadFailed ? "Similar titles unavailable" : "No similar titles available"
                )
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(Array(similarTitles.prefix(15)), id: \.stableIdentity) { item in
                            NavigationLink(destination: MediaDetailView(searchResult: item)) {
                                similarTitleCard(item)
                            }

#if os(tvOS)
                            .buttonStyle(TVMediaCardButtonStyle())
#else
                            .buttonStyle(PlainButtonStyle())
#endif
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(.top, 8)
    }

    private var similarTitlesSectionTitle: String {
        searchResult.isMovie ? "Similar Movies" : "Similar Shows"
    }

    private func similarTitleCard(_ item: TMDBSearchResult) -> some View {
        let posterWidth: CGFloat = isTvOS ? 180 : (usesWideDetailLayout ? 132 : 104)
        let posterHeight: CGFloat = posterWidth * 1.5

        return VStack(alignment: .leading, spacing: 8) {
            KFImage(URL(string: item.fullPosterURL ?? ""))
                .setProcessor(DownsamplingImageProcessor(size: mediaImageDecodeSize(width: posterWidth, height: posterHeight)))
                .placeholder {
                    FallbackImageView(
                        isMovie: item.isMovie,
                        size: CGSize(width: posterWidth, height: posterHeight)
                    )
                }
                .resizable()
                .aspectRatio(2/3, contentMode: .fill)
                .frame(width: posterWidth, height: posterHeight)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.24), radius: 8, x: 0, y: 4)

            Text(item.displayTitle)
                .font(.subheadline)
                .fontWeight(.medium)
                .foregroundColor(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: posterWidth, alignment: .leading)

            if let metadata = similarTitleMetadata(item) {
                Text(metadata)
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.58))
                    .lineLimit(1)
                    .frame(width: posterWidth, alignment: .leading)
            }
        }
        .frame(width: posterWidth, alignment: .leading)

#if os(tvOS)
        .padding(.vertical, 20)
#endif
    }

    private func similarTitleMetadata(_ item: TMDBSearchResult) -> String? {
        var parts: [String] = []
        if !item.displayDate.isEmpty {
            parts.append(String(item.displayDate.prefix(4)))
        }
        if let voteAverage = item.voteAverage, voteAverage > 0 {
            parts.append(String(format: "%.1f TMDB", voteAverage))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " - ")
    }

    @ViewBuilder
    private var castSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Cast")
                .font(.title2)
                .fontWeight(.bold)
                .foregroundColor(.white)
                .padding(.horizontal)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 16) {
                    ForEach(Array(castMembers.prefix(20).enumerated()), id: \.offset) { index, member in
                        VStack(spacing: 8) {
                            if let url = member.fullProfileURL {
                                KFImage(URL(string: url))

                                    .setProcessor(DownsamplingImageProcessor(size: mediaImageDecodeSize(width: isTvOS ? 140 : 80, height: isTvOS ? 140 : 80)))
                                    .placeholder {
                                        castPlaceholder
                                    }
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: isTvOS ? 140 : 80, height: isTvOS ? 140 : 80)
                                    .clipShape(Circle())
                            } else {
                                castPlaceholder
                            }

                            Text(member.name)
                                .font(isTvOS ? .system(size: 23) : .caption)
                                .fontWeight(.medium)
                                .foregroundColor(.white)
                                .lineLimit(1)

                            if let character = member.character, !character.isEmpty {
                                Text(character)
                                    .font(isTvOS ? .system(size: 23) : .caption2)
                                    .foregroundColor(.white.opacity(0.5))
                                    .lineLimit(1)
                            }
                        }
                        .frame(width: isTvOS ? 180 : 85)
#if os(tvOS)
                        .focusable()
                        .focused($tvFocusedCastIndex, equals: index)
                        .scaleEffect(tvFocusedCastIndex == index ? 1.1 : 1.0)
                        .animation(.easeOut(duration: 0.16), value: tvFocusedCastIndex)
#endif
                    }
                }
                .padding(.horizontal)
#if os(tvOS)
                .padding(.vertical, 12)
#endif
            }
        }
        .padding(.top, 8)
    }

    private var castPlaceholder: some View {
        Circle()
            .fill(Color.white.opacity(0.08))
            .frame(width: isTvOS ? 140 : 80, height: isTvOS ? 140 : 80)
            .overlay(
                Image(systemName: "person.fill")
                    .font(isTvOS ? .largeTitle : .title2)
                    .foregroundColor(.white.opacity(0.3))
            )
    }

    @ViewBuilder
    private var traktCommentsSection: some View {
        if trackerManager.trackerState.traktCommentsEnabled && (isLoadingTraktComments || !traktComments.isEmpty) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Text("Trakt Reviews")
                        .font(.title2)
                        .fontWeight(.bold)
                        .foregroundColor(.white)

                    if isLoadingTraktComments {
                        EclipseLoadingIndicator()
                            .scaleEffect(0.75)
                    }

                    Spacer()
                }
                .padding(.horizontal)

                if !traktComments.isEmpty {
                    VStack(spacing: 10) {
                        ForEach(traktComments.prefix(5)) { item in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(item.authorName)
                                        .font(.subheadline)
                                        .fontWeight(.semibold)
                                        .foregroundColor(.white)
                                        .lineLimit(1)

                                    if item.isReview {
                                        Text("Review")
                                            .font(.caption2)
                                            .fontWeight(.medium)
                                            .foregroundColor(.white.opacity(0.75))
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3)
                                            .background(Color.white.opacity(0.12))
                                            .clipShape(Capsule())
                                    }

                                    Spacer()

                                    Label("\(item.likes)", systemImage: "heart.fill")
                                        .font(.caption2)
                                        .foregroundColor(.white.opacity(0.55))
                                }

                                Text(item.comment)
                                    .font(.subheadline)
                                    .foregroundColor(.white.opacity(0.82))
                                    .lineLimit(6)
                                    .fixedSize(horizontal: false, vertical: true)

                                if let createdAt = formattedTraktDate(item.createdAt) {
                                    Text(createdAt)
                                        .font(.caption2)
                                        .foregroundColor(.white.opacity(0.45))
                                }
                            }
                            .padding(14)
                            .background(Color.white.opacity(0.08))
                            .cornerRadius(10)
#if os(tvOS)
                            .focusable()
                            .focused($tvFocusedTraktCommentID, equals: item.id)
                            .scaleEffect(tvFocusedTraktCommentID == item.id ? 1.02 : 1.0)
                            .animation(.easeOut(duration: 0.16), value: tvFocusedTraktCommentID)
#endif
                        }
                    }
                    .padding(.horizontal)
                }
            }
            .padding(.top, 8)
        }
    }

    @ViewBuilder
    private var specialsOVASection: some View {
        if !hideAnimeSpecialsAndOVAs && isAnimeShow && (isLoadingAnimeSpecials || !animeSpecialEntries.isEmpty) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text("Specials & OVAs")
                        .font(.title2)
                        .fontWeight(.bold)
                        .foregroundColor(.white)

                    if isLoadingAnimeSpecials {
                        EclipseLoadingIndicator()
                            .scaleEffect(0.75)
                            .padding(.leading, 2)
                    } else if !animeSpecialEntries.isEmpty {
                        Text("\(animeSpecialEntries.count)")
                            .font(.caption)
                            .fontWeight(.bold)
                            .foregroundColor(.white.opacity(0.85))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(.ultraThinMaterial, in: Capsule())
                    }

                    Spacer()
                }
                .padding(.horizontal)

                if !animeSpecialEntries.isEmpty {
                    if useSeasonMenu {
                        specialsOVAMenu
                            .padding(.horizontal)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 14) {
                                ForEach(animeSpecialEntries) { entry in
                                    specialEntryButton(entry)
                                }
                            }
                            .padding(.horizontal)
                            .padding(.vertical, 6)
                        }
                    }
                }
            }
            .padding(.top, 4)
        }
    }

    private var specialsOVAMenu: some View {
        Menu {
            ForEach(animeSpecialEntries) { entry in
                Button(action: {
                    selectSpecialEntry(entry)
                }) {
                    HStack {
                        Text("\(entry.preferredTitle) (\(entry.formatLabel))")
                        if selectedSpecialEpisodeContext?.id == entry.id {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Text(selectedSpecialEpisodeContext?.title ?? "Select Special or OVA")
                    .lineLimit(1)

                Spacer()

                Image(systemName: "chevron.down")
                    .font(.caption)
            }
            .foregroundColor(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .applyLiquidGlassBackground(cornerRadius: 12)
        }
    }

    @ViewBuilder
    private func specialEntryButton(_ entry: AniListSpecialSearchEntry) -> some View {
        let isSelected = selectedSpecialEpisodeContext?.id == entry.id
        let accent = accentManager.currentAccentColor

        let cardWidth: CGFloat = isTvOS ? 200 : 96
        let posterHeight: CGFloat = isTvOS ? 300 : 144

        let titleHeight: CGFloat = isTvOS ? 76 : 34
        let checkmarkDiameter: CGFloat = isTvOS ? 40 : 22

        Button(action: {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                selectSpecialEntry(entry)
            }
        }) {
            VStack(spacing: 8) {
                ZStack(alignment: .bottom) {
                    specialPoster(urlString: entry.posterUrl, fallbackText: entry.formatLabel, width: cardWidth, height: posterHeight)

                    LinearGradient(
                        colors: [.clear, Color.black.opacity(0.6)],
                        startPoint: .center,
                        endPoint: .bottom
                    )
                    .frame(width: cardWidth, height: posterHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .allowsHitTesting(false)

                    Text(entry.episodeCount == 1 ? entry.formatLabel : "\(entry.formatLabel) · \(entry.episodeCount)")

                        .font(isTvOS ? Font.caption.weight(.bold) : Font.system(size: 10, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .padding(.horizontal, isTvOS ? 14 : 7)
                        .padding(.vertical, isTvOS ? 6 : 3)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, isTvOS ? 14 : 7)
                        .frame(maxWidth: cardWidth - 12)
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
                            .font(isTvOS ? Font.caption.weight(.heavy) : Font.system(size: 11, weight: .heavy))
                            .foregroundColor(.white)
                            .frame(width: checkmarkDiameter, height: checkmarkDiameter)
                            .background(Circle().fill(accent))
                            .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: 1.5))
                            .padding(isTvOS ? 10 : 6)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .shadow(
                    color: isSelected ? accent.opacity(0.55) : Color.black.opacity(0.25),
                    radius: isSelected ? 12 : 5,
                    x: 0,
                    y: isSelected ? 6 : 3
                )

                .scaleEffect(isTvOS ? 1.0 : (isSelected ? 1.0 : 0.96))

                Text(entry.preferredTitle)
                    .font(.caption)
                    .fontWeight(isSelected ? .semibold : .medium)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(width: cardWidth, height: titleHeight, alignment: .top)
                    .foregroundColor(isSelected ? .white : .white.opacity(0.65))
            }

#if os(tvOS)
            .padding(.vertical, 20)
#endif
        }

#if os(tvOS)
        .buttonStyle(TVMediaCardButtonStyle())
#else
        .buttonStyle(PlainButtonStyle())
#endif
    }

    @ViewBuilder
    private func specialPoster(urlString: String?, fallbackText: String, width: CGFloat, height: CGFloat) -> some View {
        if let urlString, let url = URL(string: urlString) {
            KFImage(url)
                .setProcessor(DownsamplingImageProcessor(size: mediaImageDecodeSize(width: width, height: height)))
                .placeholder {
                    specialPosterPlaceholder(fallbackText, width: width, height: height)
                }
                .resizable()
                .aspectRatio(2/3, contentMode: .fill)
                .frame(width: width, height: height)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        } else {
            specialPosterPlaceholder(fallbackText, width: width, height: height)
        }
    }

    private func specialPosterPlaceholder(_ fallbackText: String, width: CGFloat, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [accentManager.currentAccentColor.opacity(0.35), Color.black.opacity(0.35)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .frame(width: width, height: height)
            .overlay(
                VStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.title2)
                    Text(fallbackText)
                        .font(.caption2)
                        .fontWeight(.bold)
                        .lineLimit(1)
                }
                .foregroundColor(.white.opacity(0.8))
            )
    }

    private func startAnimeSpecialsLoad(
        tmdbShowId: Int,
        fallbackPosterURL: String?,
        baseAniListIds: [Int] = [],
        detailCacheKey: String
    ) {
        guard isAnimeShow, !searchResult.isMovie, !searchResult.isProviderOwnedAnime,
              !searchResult.isDatabaseOwnedEpisodicMedia else {
            animeSpecialEntries = []
            isLoadingAnimeSpecials = false
            selectedSpecialEpisodeContext = nil
            return
        }
        guard !PerformanceModeSettings.skipsAniListTraversalForAnimeDetails else {
            animeSpecialEntries = []
            isLoadingAnimeSpecials = false
            selectedSpecialEpisodeContext = nil
            Logger.shared.log("MediaDetailView skipped anime specials because AniList traversal is disabled", type: "AniList")
            return
        }

        specialsLoadTask?.cancel()
        specialsLoadGeneration += 1
        let generation = specialsLoadGeneration
        if animeSpecialEntries.isEmpty {
            isLoadingAnimeSpecials = true
        }
        selectedSpecialEpisodeContext = nil

        specialsLoadTask = Task {
            let entries = await AniListService.shared.fetchSpecialSearchEntries(
                tmdbShowId: tmdbShowId,
                fallbackPosterURL: fallbackPosterURL,
                baseAniListIds: baseAniListIds,
                tmdbService: tmdbService
            )

            await MainActor.run {
                guard !Task.isCancelled,
                      generation == self.specialsLoadGeneration,
                      self.searchResult.id == tmdbShowId else { return }
                let providerAliases = Self.addingAnimeSpecialAliases(
                    entries,
                    to: self.animeProviderAliases
                )
                self.animeProviderAliases = providerAliases
                self.animeSpecialEntries = entries
                if let selected = self.selectedSpecialEpisodeContext, !entries.contains(where: { $0.id == selected.id }) {
                    self.selectedSpecialEpisodeContext = nil
                }
                self.isLoadingAnimeSpecials = false
                self.specialsLoadTask = nil

                MediaDetailCacheStore.shared.updateSpecialEntries(
                    key: detailCacheKey,
                    entries: entries,
                    providerAliases: providerAliases
                )
                if !entries.isEmpty {
                    self.reconcileLoadedAnimeSpecials(
                        entries,
                        providerAliases: providerAliases
                    )
                }
                Logger.shared.log("MediaDetailView loaded specials: tmdbId=\(tmdbShowId) count=\(entries.count)", type: "AniList")
            }
        }
    }

    private func detailCacheKeyForCurrentRoute() -> String {
        let base = PerformanceModeSettings.detailCacheKey(for: searchResult.stableIdentity)
        let routeSuffix = (searchResult.animeIdentitySeed?.anilistId).map { "anilist-\($0)" }
        return [base, "lang-\(selectedLanguage)", routeSuffix]
            .compactMap { $0 }
            .joined(separator: "|")
    }

    private func resumeAnimeSpecialsLoadIfNeeded() {
        guard !hideAnimeSpecialsAndOVAs,
              hasLoadedContent,
              isAnimeShow,
              isLoadingAnimeSpecials,
              specialsLoadTask == nil,
              let detail = tvShowDetail else {
            return
        }
        Logger.shared.log(
            "MediaDetailView resuming pending specials hydration: tmdbId=\(detail.id)",
            type: "AniList"
        )
        startAnimeSpecialsLoad(
            tmdbShowId: detail.id,
            fallbackPosterURL: detail.fullPosterURL,
            baseAniListIds: Array(animeSeasonAniListIds.values),
            detailCacheKey: detailCacheKeyForCurrentRoute()
        )
    }

    @MainActor
    private func reconcileLoadedAnimeSpecials(
        _ entries: [AniListSpecialSearchEntry],
        providerAliases: [Int: Int]
    ) {
        var regularSeasonByProviderID: [Int: Int] = [:]
        for (seasonNumber, storedID) in animeSeasonAniListIds {
            let canonicalID = providerAliases[storedID] ?? storedID
            regularSeasonByProviderID[storedID] = seasonNumber
            regularSeasonByProviderID[canonicalID] = seasonNumber
            for (alias, target) in providerAliases where target == canonicalID {
                regularSeasonByProviderID[alias] = seasonNumber
            }
        }

        var specialSeasonByProviderID: [Int: Int] = [:]
        var specialContexts: [EpisodePlaybackContext] = []
        for entry in entries {
            guard let context = SpecialEpisodeListContext(
                entry: entry,
                tmdbShowId: searchResult.id
            ) else { continue }
            let canonicalID = providerAliases[entry.id] ?? entry.id
            specialSeasonByProviderID[entry.id] = context.localSeasonNumber
            specialSeasonByProviderID[canonicalID] = context.localSeasonNumber
            for (alias, target) in providerAliases where target == canonicalID {
                specialSeasonByProviderID[alias] = context.localSeasonNumber
            }
            specialContexts.append(contentsOf: context.episodes.map {
                context.playbackContext(for: $0)
            })
        }

#if !os(tvOS)
        DownloadManager.shared.reconcileAnimeStructuralContexts(
            tmdbId: searchResult.id,
            canonicalContexts: specialContexts,
            canonicalProviderIDByStoredID: providerAliases
        )
#endif
        ProgressManager.shared.reconcileAnimeStructuralCoordinates(
            showId: searchResult.id,
            regularSeasonByAniListID: regularSeasonByProviderID,
            specialSeasonByAniListID: specialSeasonByProviderID,
            canonicalEpisodeContexts: specialContexts,
            canonicalProviderIDByStoredID: providerAliases
        )
#if !os(tvOS)
        LocalNotificationManager.shared.reconcileAnimeStructuralRoles(
            tmdbID: searchResult.id,
            regularMediaIDs: Set(regularSeasonByProviderID.keys),
            specialMediaIDs: Set(specialSeasonByProviderID.keys),
            canonicalProviderIDByStoredID: providerAliases
        )
#endif
    }

    private func selectSpecialEntry(_ entry: AniListSpecialSearchEntry) {
        guard let context = SpecialEpisodeListContext(entry: entry, tmdbShowId: searchResult.id) else {
            return
        }
        selectedSpecialEpisodeContext = context
        selectedEpisodeForSearch = context.episodes.first
        TrackerManager.shared.cacheAniListSeasonId(
            tmdbId: searchResult.id,
            seasonNumber: context.localSeasonNumber,
            anilistId: entry.canonicalAniListId ?? context.anilistId
        )
    }


    private func currentMainPlaybackContextForRecovery() -> EpisodePlaybackContext? {
        exactNextEpisodePlaybackContext(for: selectedEpisodeForSearch)
            ?? playbackContextForSearchSheet(selectedEpisodeForSearch)
    }

    private func mainAutoModeTargetToken() -> String {
        AutoModeMediaTargetToken.make(
            tmdbID: searchResult.id,
            isMovie: searchResult.isMovie,
            episode: selectedEpisodeForSearch,
            playbackContext: currentMainPlaybackContextForRecovery()
        )
    }

    private func beginNewMainPlaybackSearchSession() {
        trackerPlaybackPresentationGeneration = UUID()
        autoModeRetrySession.reset(targetToken: mainAutoModeTargetToken())
        playSheetRequestId = UUID()
    }

    private func animeSpecialContextIsCompatible(
        incoming: EpisodePlaybackContext,
        resolved: EpisodePlaybackContext
    ) -> Bool {
        guard resolved.isSpecial,
              animeProviderContextIsCompatible(
                  incoming: incoming,
                  resolved: resolved
              ) else {
            return false
        }
        return true
    }

    private func animeProviderContextIsCompatible(
        incoming: EpisodePlaybackContext,
        resolved: EpisodePlaybackContext
    ) -> Bool {
        AnimeEpisodeIdentityPolicy.isSameEpisode(
            incoming,
            resolved,
            providerAliases: animeProviderAliases
        )
    }

    private func canonicalRegularAnimeSelection(
        for incoming: EpisodePlaybackContext
    ) -> (episode: TMDBEpisode, context: EpisodePlaybackContext)? {
        var candidates: [AniListEpisode] = []
        if let tmdbSeason = incoming.resolvedTMDBSeasonNumber,
           let tmdbEpisode = incoming.resolvedTMDBEpisodeNumber {
            candidates = anilistEpisodes?.filter {
                $0.tmdbSeasonNumber == tmdbSeason
                    && $0.tmdbEpisodeNumber == tmdbEpisode
            } ?? []
        }
        candidates += anilistEpisodes?.filter {
            $0.seasonNumber == incoming.localSeasonNumber
                && $0.number == incoming.localEpisodeNumber
        } ?? []
        candidates += anilistEpisodes?.filter {
            $0.seasonNumber != incoming.localSeasonNumber
                && $0.number == incoming.localEpisodeNumber
        } ?? []
        for animeEpisode in candidates {
            let episode = tmdbEpisode(from: animeEpisode)
            guard let resolved = playbackContextForSearchSheet(episode),
                  animeProviderContextIsCompatible(
                      incoming: incoming,
                      resolved: resolved
                  ) else { continue }
            return (episode, resolved)
        }
        return nil
    }

    private func canonicalSpecialAnimeSelection(
        for incoming: EpisodePlaybackContext
    ) -> (context: SpecialEpisodeListContext, episode: TMDBEpisode, playbackContext: EpisodePlaybackContext)? {
        canonicalSpecialMatch(for: incoming)
    }

    private func canonicalizedNextEpisodeTarget(
        _ target: ResolvedNextEpisodeTarget?,
        episode: TMDBEpisode,
        playbackContext: EpisodePlaybackContext
    ) -> ResolvedNextEpisodeTarget? {
        guard let target else { return nil }
        return ResolvedNextEpisodeTarget(
            showID: target.showID,
            episode: episode,
            playbackContext: playbackContext,
            mediaTitle: target.mediaTitle,
            seasonTitleOverride: target.seasonTitleOverride,
            originalTitle: target.originalTitle,
            posterURL: target.posterURL,
            imdbID: target.imdbID,
            isAnime: target.isAnime,
            isAnimation: target.isAnimation,
            mediaYear: target.mediaYear
        )
    }

    private func exactSpecialSelection(
        for incoming: EpisodePlaybackContext
    ) -> (context: SpecialEpisodeListContext, episode: TMDBEpisode)? {
        guard let match = canonicalSpecialMatch(for: incoming),
              animeSpecialContextIsCompatible(
                  incoming: incoming,
                  resolved: match.playbackContext
              ) else { return nil }
        return (match.context, match.episode)
    }

    private func canonicalSpecialMatch(
        for incoming: EpisodePlaybackContext
    ) -> (context: SpecialEpisodeListContext, episode: TMDBEpisode, playbackContext: EpisodePlaybackContext)? {
        for entry in animeSpecialEntries {
            guard let context = SpecialEpisodeListContext(
                entry: entry,
                tmdbShowId: searchResult.id
            ) else { continue }
            var candidates: [TMDBEpisode] = []
            if let tmdbSeason = incoming.resolvedTMDBSeasonNumber,
               let tmdbEpisode = incoming.resolvedTMDBEpisodeNumber {
                candidates = context.episodes.filter {
                    let resolved = context.playbackContext(for: $0)
                    return resolved.resolvedTMDBSeasonNumber == tmdbSeason
                        && resolved.resolvedTMDBEpisodeNumber == tmdbEpisode
                }
            }
            candidates += context.episodes.filter { episode in
                episode.episodeNumber == incoming.localEpisodeNumber
                    && !candidates.contains(where: { $0.id == episode.id })
            }
            for episode in candidates {
                let resolved = context.playbackContext(for: episode)
                if animeProviderContextIsCompatible(
                    incoming: incoming,
                    resolved: resolved
                ) {
                    return (context, episode, resolved)
                }
            }
        }
        return nil
    }

    private func beginSpecialSearch(
        context: SpecialEpisodeListContext,
        episode: TMDBEpisode?,
        playbackContextOverride: EpisodePlaybackContext? = nil
    ) {
        guard hasActiveSources else { return }

        trackerPlaybackPresentationGeneration = UUID()
        let resolvedPlaybackContext = episode.map { context.playbackContext(for: $0) }
        let playbackContext = playbackContextOverride ?? resolvedPlaybackContext
        let request = AnimeSpecialSearchRequest(
            title: context.title,
            originalTitle: context.alternateTitle,
            episode: episode,
            originalSeasonNumber: playbackContext?.resolvedTMDBSeasonNumber,
            originalEpisodeNumber: playbackContext?.resolvedTMDBEpisodeNumber,
            imdbId: context.imdbId,
            posterUrl: context.posterUrl,
            titleOnly: playbackContext?.titleOnlySearch ?? true,
            playbackContext: playbackContext
        )
        let targetToken = AutoModeMediaTargetToken.make(
            tmdbID: searchResult.id,
            isMovie: false,
            episode: episode,
            playbackContext: playbackContext
        )
        autoModeRetrySession.reset(targetToken: targetToken)
        specialSearchRequest = request
    }

    @MainActor
    private func handleMainAutoModePlaybackFailure(
        _ report: PlaybackFailureReport,
        identity: AutoModePlaybackRecoveryIdentity,
        episode: TMDBEpisode?,
        playbackContext: EpisodePlaybackContext?,
        resolvedTarget: ResolvedNextEpisodeTarget?
    ) {
        guard report.context.autoMode,
              autoModeRetrySession.matches(identity),
              selectedEpisodeForSearch?.seasonNumber == episode?.seasonNumber,
              selectedEpisodeForSearch?.episodeNumber == episode?.episodeNumber else {
            return
        }
        autoModeRetrySession.recordPlaybackFailure(report)
        nextEpisodePlaybackContextOverride = playbackContext
        nextEpisodeResolvedTargetOverride = resolvedTarget
        playSheetRequestId = UUID()
        showingSearchResults = true
        Logger.shared.log(
            "MediaDetailView: Auto Mode playback failed source=\(report.context.sourceName) retry=\(autoModeRetrySession.retryCount); reopening remaining sources",
            type: "Player"
        )
    }

    @MainActor
    private func handleSpecialAutoModePlaybackFailure(
        _ report: PlaybackFailureReport,
        identity: AutoModePlaybackRecoveryIdentity,
        request: AnimeSpecialSearchRequest,
        resolvedTarget: ResolvedNextEpisodeTarget?
    ) {
        guard report.context.autoMode,
              autoModeRetrySession.matches(identity),
              selectedEpisodeForSearch?.seasonNumber == request.episode?.seasonNumber,
              selectedEpisodeForSearch?.episodeNumber == request.episode?.episodeNumber else {
            return
        }
        autoModeRetrySession.recordPlaybackFailure(report)
        nextEpisodePlaybackContextOverride = request.playbackContext
        nextEpisodeResolvedTargetOverride = resolvedTarget
        specialSearchRequest = request
        Logger.shared.log(
            "MediaDetailView: special Auto Mode playback failed source=\(report.context.sourceName) retry=\(autoModeRetrySession.retryCount); reopening remaining sources",
            type: "Player"
        )
    }

    private func scheduleNextEpisodePresentation(action: @escaping () -> Void) {

        autoModeRetrySession.reset(targetToken: mainAutoModeTargetToken())
        nextEpisodePresentationToken += 1
        let token = nextEpisodePresentationToken

        DispatchQueue.main.asyncAfter(deadline: .now() + nextEpisodeSheetPresentationDelay) {
            guard token == nextEpisodePresentationToken else { return }
            action()
        }
    }

    private func invalidatePendingNextEpisodePresentation() {
        nextEpisodePresentationToken += 1
    }

    private func updateBookmarkStatus() {
        isBookmarked = libraryManager.isBookmarked(searchResult)
    }

    private func resolveMainPlayEpisodeTarget() -> MainPlayEpisodeCandidate? {
        let candidates = mainPlayEpisodeCandidates()
        guard !candidates.isEmpty else { return nil }

        let progressByEpisode = episodeProgressByKey()
        let latestWatchedIndex = candidates.indices.last(where: { index in
            guard let progress = progressByEpisode[candidates[index].key] else { return false }
            return isWatchedForMainPlay(progress)
        })

        let inProgressIndices = candidates.indices.filter { index in
            guard let progress = progressByEpisode[candidates[index].key] else { return false }
            return hasResumeProgress(progress)
        }

        let eligibleInProgressIndices: [Int]
        if let latestWatchedIndex {
            eligibleInProgressIndices = inProgressIndices.filter { $0 > latestWatchedIndex }
        } else {
            eligibleInProgressIndices = inProgressIndices
        }

        if let index = eligibleInProgressIndices.last {
            return candidates[index]
        }

        if let latestWatchedIndex {
            let nextIndex = candidates.index(after: latestWatchedIndex)
            if nextIndex < candidates.endIndex {
                return candidates[nextIndex]
            }
        }

        if let index = inProgressIndices.last {
            return candidates[index]
        }

        return candidates.first
    }

    private func mainPlayEpisodeCandidates() -> [MainPlayEpisodeCandidate] {
        if isAnimeShow, let anilistEpisodes, !anilistEpisodes.isEmpty {
            return uniqueMainPlayCandidates(
                anilistEpisodes
                    .sorted(by: episodeSort)
                    .map {
                        MainPlayEpisodeCandidate(
                            key: .init(seasonNumber: $0.seasonNumber, episodeNumber: $0.number),
                            episode: nil
                        )
                    }
            )
        }

        if let tvShowDetail {
            let regularSeasons = tvShowDetail.seasons
                .filter { $0.seasonNumber > 0 }
                .sorted { $0.seasonNumber < $1.seasonNumber }

            var candidates: [MainPlayEpisodeCandidate] = []
            for season in regularSeasons {
                if let loadedSeason = seasonDetail, loadedSeason.seasonNumber == season.seasonNumber {
                    candidates.append(contentsOf: loadedSeason.episodes
                        .sorted { $0.episodeNumber < $1.episodeNumber }
                        .map {
                            MainPlayEpisodeCandidate(
                                key: .init(seasonNumber: $0.seasonNumber, episodeNumber: $0.episodeNumber),
                                episode: $0
                            )
                        }
                    )
                    continue
                }

                guard season.episodeCount > 0 else { continue }
                candidates.append(contentsOf: (1...season.episodeCount).map { episodeNumber in
                    MainPlayEpisodeCandidate(
                        key: .init(seasonNumber: season.seasonNumber, episodeNumber: episodeNumber),
                        episode: nil
                    )
                })
            }

            if !candidates.isEmpty {
                return uniqueMainPlayCandidates(candidates)
            }
        }

        if let seasonDetail {
            return uniqueMainPlayCandidates(
                seasonDetail.episodes
                    .sorted { $0.episodeNumber < $1.episodeNumber }
                    .map {
                        MainPlayEpisodeCandidate(
                            key: .init(seasonNumber: $0.seasonNumber, episodeNumber: $0.episodeNumber),
                            episode: $0
                        )
                    }
            )
        }

        return []
    }

    private func uniqueMainPlayCandidates(_ candidates: [MainPlayEpisodeCandidate]) -> [MainPlayEpisodeCandidate] {
        var indexesByKey: [MainPlayEpisodeKey: Int] = [:]
        var result: [MainPlayEpisodeCandidate] = []

        for candidate in candidates {
            if let index = indexesByKey[candidate.key] {
                if result[index].episode == nil, candidate.episode != nil {
                    result[index] = candidate
                }
                continue
            }

            indexesByKey[candidate.key] = result.count
            result.append(candidate)
        }

        return result
    }

    private func episodeProgressByKey() -> [MainPlayEpisodeKey: EpisodeProgressEntry] {
        let entries = progressManager.getProgressData().episodeProgress
        var result: [MainPlayEpisodeKey: EpisodeProgressEntry] = [:]

        for entry in entries where entry.showId == searchResult.id {
            let key = MainPlayEpisodeKey(seasonNumber: entry.seasonNumber, episodeNumber: entry.episodeNumber)
            if let existing = result[key], existing.lastUpdated >= entry.lastUpdated {
                continue
            }
            result[key] = entry
        }

        return result
    }

    private func isWatchedForMainPlay(_ entry: EpisodeProgressEntry) -> Bool {
        entry.isWatched || entry.progress >= 0.85
    }

    private func hasResumeProgress(_ entry: EpisodeProgressEntry) -> Bool {
        !isWatchedForMainPlay(entry) && (entry.currentTime > 0 || entry.progress > 0)
    }

    private enum TrackerPlaybackPreparation {
        case ready(TMDBEpisode, SpecialEpisodeListContext?, EpisodePlaybackContext?)
        case movieCaughtUp(EpisodePlaybackContext?)
        case notice(String)
        case waiting
    }

    private func startTrackerPlaybackPreparation(force: Bool = false, playWhenReady: Bool = false) {
        guard let intent = trackerPlaybackIntent, !searchResult.isMovie || isAnimeTrackerMovieRoute, hasLoadedContent,
              !trackerPlaybackLoading, force || trackerPlaybackResolvedAt == nil,
              trackerManager.librarySessionIsCurrent(intent.session) else { return }
        let token = UUID()
        trackerPlaybackGeneration = token
        let previous = trackerPlaybackEpisode
        let previousContext = trackerPlaybackContext
        let presentationToken = trackerPlaybackPresentationGeneration
        trackerPlaybackLoading = true
        trackerPlaybackWaitingForMetadata = false
        trackerPlaybackNotice = nil
        trackerPlaybackTask = Task { @MainActor in
            defer {
                if trackerPlaybackGeneration == token {
                    trackerPlaybackLoading = false
                    trackerPlaybackTask = nil
                }
            }
            do {
                var resolved: (TrackerLibraryPlaybackSnapshot, TrackerPlaybackPreparation)?
                for _ in 0..<2 {
                    let snapshot = try await trackerManager.fetchLibraryPlaybackTarget(intent)
                    guard trackerPlaybackIsCurrent(intent, token: token) else { return }
                    let prepared = await prepareTrackerPlayback(snapshot.target, intent: intent,
                        currentEntry: snapshot.currentEntry)
                    guard trackerPlaybackIsCurrent(intent, token: token) else { return }
                    guard trackerManager.libraryPlaybackSnapshotIsCurrent(snapshot, intent: intent) else { continue }
                    resolved = (snapshot, prepared)
                    break
                }
                guard let (snapshot, prepared) = resolved else { throw CancellationError() }
                trackerPlaybackEpisode = nil
                trackerPlaybackSpecial = nil
                trackerPlaybackContext = nil
                trackerPlaybackMovieCaughtUp = false
                trackerPlaybackResolvedAt = Date()
                trackerPlaybackSnapshot = snapshot
                switch prepared {
                case .ready(let episode, let special, let context):
                    trackerPlaybackEpisode = episode
                    trackerPlaybackSpecial = special
                    trackerPlaybackContext = context
                    if playWhenReady, trackerPlaybackCanPresent, trackerPlaybackPresentationGeneration == presentationToken, let previous {
                        if previous.id == episode.id && previous.seasonNumber == episode.seasonNumber && previous.episodeNumber == episode.episodeNumber
                            && previousContext == context {
                            trackerPlaybackLoading = false
                            await presentTrackerPlayback(presentationToken: presentationToken)
                        } else {
                            trackerPlaybackNotice = "Tracker progress changed. Play now continues with \(episodeLabel(seasonNumber: episode.seasonNumber, episodeNumber: episode.episodeNumber, forceEpisodeOnly: special != nil))."
                            showingTrackerPlaybackNotice = true
                        }
                    } else if playWhenReady, searchResult.isMovie, trackerPlaybackCanPresent,
                              trackerPlaybackPresentationGeneration == presentationToken {
                        trackerPlaybackLoading = false
                        await presentTrackerPlayback(presentationToken: presentationToken)
                    }
                case .notice(let message):
                    trackerPlaybackNotice = message
                    if playWhenReady && trackerPlaybackCanPresent && trackerPlaybackPresentationGeneration == presentationToken { showingTrackerPlaybackNotice = true }
                case .movieCaughtUp(let context):
                    trackerPlaybackContext = context
                    trackerPlaybackMovieCaughtUp = true
                    trackerPlaybackNotice = "The tracker has no unwatched episode available for this movie. Choose Rewatch to play it again."
                    if playWhenReady && trackerPlaybackCanPresent && trackerPlaybackPresentationGeneration == presentationToken { showingTrackerPlaybackNotice = true }
                case .waiting:
                    trackerPlaybackResolvedAt = nil
                    trackerPlaybackSnapshot = nil
                    trackerPlaybackWaitingForMetadata = true
                    trackerPlaybackNotice = "Anime episode details are still loading. Try Play again when they finish."
                }
            } catch {
                guard trackerPlaybackIsCurrent(intent, token: token) else { return }
                trackerPlaybackEpisode = nil
                trackerPlaybackSpecial = nil
                trackerPlaybackContext = nil
                trackerPlaybackMovieCaughtUp = false
                trackerPlaybackResolvedAt = Date()
                trackerPlaybackSnapshot = nil
                trackerPlaybackNotice = "Tracker progress could not be loaded. \(error.localizedDescription) Choose an episode from the episode list or reopen this title to retry."
                if playWhenReady && trackerPlaybackCanPresent && trackerPlaybackPresentationGeneration == presentationToken { showingTrackerPlaybackNotice = true }
            }
        }
    }

    private func trackerPlaybackIsCurrent(_ intent: TrackerLibraryPlaybackIntent, token: UUID? = nil) -> Bool {
        !Task.isCancelled && (token == nil || trackerPlaybackGeneration == token)
            && trackerPlaybackIntent == intent && trackerManager.librarySessionIsCurrent(intent.session)
    }

    private func trackerProviderOwnsAnimeEntry(_ entry: TrackerLibraryEntry, aniListID: Int?, malID: Int?) -> Bool {
        if let expected = entry.aniListID, let actual = aniListID, expected != actual { return false }
        if let expected = entry.malID, let actual = malID, expected != actual { return false }
        switch entry.service {
        case .anilist:
            return entry.aniListID == entry.mediaID && aniListID == entry.aniListID
        case .myAnimeList:
            return entry.malID == entry.mediaID && malID == entry.malID
        default:
            return false
        }
    }

    private func trackerFeatureMovieContext(entry: TrackerLibraryEntry, episode: AniListEpisode) -> EpisodePlaybackContext? {
        guard let projection = episode.unitProjection, projection.edition == .feature,
              projection.tmdbMovieID == searchResult.id else { return nil }
        let rawID = entry.service == .myAnimeList
            ? RemoteMediaNumericBoundary.negativeProviderIdentifier(entry.malID) : entry.aniListID
        let context = EpisodePlaybackContext(localSeasonNumber: episode.seasonNumber,
            localEpisodeNumber: episode.number, anilistMediaId: rawID,
            canonicalAniListMediaId: 170_935, malMediaId: entry.malID, kitsuMediaId: nil,
            tmdbSeasonNumber: nil, tmdbEpisodeNumber: nil, tmdbEpisodeOffset: nil,
            animeAbsoluteEpisodeNumber: nil, animeSeasonEpisodeCount: 1,
            isSpecial: false, titleOnlySearch: true, unitProjection: projection)
        return context.hasTrustedUnitProjection(showID: searchResult.id) ? context : nil
    }

    private func prepareTrackerMoviePlayback(nextCanonicalNumber: Int, entry: TrackerLibraryEntry) -> TrackerPlaybackPreparation {
        let missing = "The tracker’s next episode could not be matched safely. Choose Sources to select this movie manually."
        guard isAnimeTrackerMovieRoute, let movie = movieDetail, movie.id == searchResult.id else { return .notice(missing) }
        let episode: AniListEpisode
        let context: EpisodePlaybackContext?
        let sourceID: Int
        let canonicalAniListID: Int?
        if let feature = TrackerLibraryPlaybackPolicy.verifiedAnimeFeatureEpisode(entry: entry, movie: movie),
           let featureContext = trackerFeatureMovieContext(entry: entry, episode: feature) {
            episode = feature
            context = featureContext
            sourceID = 93_816
            canonicalAniListID = featureContext.positiveAniListMediaId
        } else {
            guard entry.format?.uppercased() == "MOVIE", entry.total == nil || entry.total == 1,
                  let seed = searchResult.animeIdentitySeed,
                  (entry.service == .anilist && entry.aniListID == entry.mediaID && seed.anilistId == entry.mediaID)
                    || (entry.service == .myAnimeList && entry.malID == entry.mediaID
                        && (seed.malId == entry.mediaID
                            || seed.anilistId == RemoteMediaNumericBoundary.negativeProviderIdentifier(entry.mediaID))),
                  movie.genres.contains(where: { $0.id == 16 }) else { return .notice(missing) }
            if nextCanonicalNumber == 2 { return .movieCaughtUp(nil) }
            episode = AniListEpisode(number: 1, title: movie.title, description: movie.overview,
                seasonNumber: 1, stillPath: movie.backdropPath, airDate: movie.releaseDate,
                runtime: movie.runtime, tmdbSeasonNumber: nil, tmdbEpisodeNumber: nil)
            context = nil
            sourceID = searchResult.id
            canonicalAniListID = entry.aniListID
        }
        switch TrackerLibraryPlaybackPolicy.resolveAnimeEpisode(nextCanonicalNumber: nextCanonicalNumber,
            service: entry.service, tmdbShowID: sourceID, aniListID: canonicalAniListID,
            malID: entry.malID, episodes: [episode]) {
        case .episode:
            return .ready(tmdbEpisode(from: episode), nil, context)
        case .caughtUp:
            return .movieCaughtUp(context)
        case .unaired:
            return .notice("This movie has not been released yet. Check again after its release.")
        case .unavailable:
            return .notice(missing)
        }
    }

    @MainActor
    private func prepareTrackerPlayback(_ target: TrackerLibraryPlaybackTarget,
                                        intent: TrackerLibraryPlaybackIntent,
                                        currentEntry: TrackerLibraryEntry?) async -> TrackerPlaybackPreparation {
        let missing = "The tracker’s next episode could not be matched safely. Choose an episode from the episode list."
        switch target {
        case .caughtUp:
            if searchResult.isMovie {
                let context = currentEntry.flatMap { entry in
                    movieDetail.flatMap { movie in
                        TrackerLibraryPlaybackPolicy.verifiedAnimeFeatureEpisode(entry: entry, movie: movie)
                            .flatMap { trackerFeatureMovieContext(entry: entry, episode: $0) }
                    }
                }
                return .movieCaughtUp(context)
            }
            return .notice("The tracker has no unwatched episode available for this title. Choose an episode to rewatch or check again later.")
        case .animeEpisode(let number):
            guard let currentEntry else { return .notice(missing) }
            if searchResult.isMovie {
                return prepareTrackerMoviePlayback(nextCanonicalNumber: number, entry: currentEntry)
            }
            guard isAnimeShow else { return .notice(missing) }
            let accepted = Set([currentEntry.aniListID, searchResult.animeIdentitySeed?.anilistId,
                                RemoteMediaNumericBoundary.negativeProviderIdentifier(currentEntry.malID)].compactMap { $0 }.map(canonicalAnimeProviderID))
            let providerIDs = animeSeasonAniListIds.mapValues(canonicalAnimeProviderID)
            let regular = providerIDs.filter { accepted.contains($0.value) }
            let special = animeSpecialEntries.filter { accepted.contains(canonicalAnimeProviderID($0.id)) || $0.canonicalAniListId.map({ accepted.contains(canonicalAnimeProviderID($0)) }) == true || $0.malId == currentEntry.malID && $0.malId != nil }
            guard regular.count + special.count == 1 else {
                return isLoadingAnimeSpecials && regular.isEmpty && special.isEmpty ? .waiting : .notice(missing)
            }
            if let season = TrackerLibraryPlaybackPolicy.uniqueSeason(providerIDs: providerIDs, acceptedIDs: accepted) {
                let ownedAniListID = providerIDs[season].flatMap { $0 > 0 ? $0 : nil }
                let ownedMALID = exactAnimeMALID(for: animeSeasonAniListIds[season])
                guard trackerProviderOwnsAnimeEntry(currentEntry, aniListID: ownedAniListID, malID: ownedMALID) else { return .notice(missing) }
                let episodes = (anilistEpisodes ?? []).filter { $0.seasonNumber == season }
                switch TrackerLibraryPlaybackPolicy.resolveAnimeEpisode(
                    nextCanonicalNumber: number, service: currentEntry.service,
                    tmdbShowID: searchResult.id, aniListID: currentEntry.aniListID ?? ownedAniListID,
                    malID: currentEntry.malID ?? ownedMALID, episodes: episodes
                ) {
                case .episode(let physicalNumber):
                    let matches = episodes.filter { $0.number == physicalNumber }
                    guard matches.count == 1, let episode = matches.first else { return .notice(missing) }
                    let mapped = tmdbEpisode(from: episode)
                    return .ready(mapped, nil, playbackContextForSearchSheet(mapped))
                case .caughtUp:
                    return .notice("The tracker has no unwatched episode available for this title. Choose an episode to rewatch or check again later.")
                case .unaired:
                    return .notice("The tracker’s next episode has not aired yet. Choose an available episode from the episode list.")
                case .unavailable:
                    return .notice(missing)
                }
            }
            guard let entry = special.first,
                  trackerProviderOwnsAnimeEntry(currentEntry,
                    aniListID: entry.canonicalAniListId ?? (entry.id > 0 ? entry.id : nil), malID: entry.malId),
                  let context = SpecialEpisodeListContext(entry: entry, tmdbShowId: searchResult.id) else { return .notice(missing) }
            let episodes = context.episodes.map { episode in
                let playbackContext = context.playbackContext(for: episode)
                return AniListEpisode(number: episode.episodeNumber, title: episode.name,
                    description: episode.overview, seasonNumber: episode.seasonNumber,
                    stillPath: episode.stillPath, airDate: episode.airDate ?? entry.releaseDate,
                    runtime: episode.runtime, tmdbSeasonNumber: playbackContext.resolvedTMDBSeasonNumber,
                    tmdbEpisodeNumber: playbackContext.resolvedTMDBEpisodeNumber,
                    unitProjection: playbackContext.unitProjection)
            }
            switch TrackerLibraryPlaybackPolicy.resolveAnimeEpisode(
                nextCanonicalNumber: number, service: currentEntry.service,
                tmdbShowID: searchResult.id, aniListID: currentEntry.aniListID ?? context.canonicalAniListId,
                malID: currentEntry.malID ?? context.malId, episodes: episodes
            ) {
            case .episode(let physicalNumber):
                let matches = context.episodes.filter { $0.episodeNumber == physicalNumber }
                guard matches.count == 1, let episode = matches.first else { return .notice(missing) }
                return .ready(episode, context, context.playbackContext(for: episode))
            case .caughtUp:
                return .notice("The tracker has no unwatched episode available for this title. Choose an episode to rewatch or check again later.")
            case .unaired:
                return .notice("The tracker’s next episode has not aired yet. Choose an available episode from the episode list.")
            case .unavailable:
                return .notice(missing)
            }
        case .traktEpisode(let season, let number, let tmdbID):
            if searchResult.isAnime || searchResult.isDatabaseOwnedEpisodicMedia || searchResult.isServerCatalogueVerified {
                guard let episode = databaseEpisode(seasonNumber: season, episodeNumber: number),
                      !TrackerLibraryPlaybackPolicy.isKnownFutureDate(episode.airDate) else {
                    return .notice(missing)
                }
                return .ready(episode, nil, nil)
            }
            if searchResult.catalogueEpisodeSourceOnly == true {
                guard let episode = catalogueEpisode(seasonNumber: season, episodeNumber: number),
                      !TrackerLibraryPlaybackPolicy.isKnownFutureDate(episode.airDate) else {
                    return .notice(missing)
                }
                return .ready(episode, nil, nil)
            }
            do {
                let detail = try await tmdbService.getSeasonDetails(tvShowId: searchResult.id, seasonNumber: season)
                guard trackerPlaybackIsCurrent(intent) else { return .notice(missing) }
                let episodes = detail.episodes.filter { $0.seasonNumber == season && $0.episodeNumber == number && (tmdbID == nil || $0.id == tmdbID) }
                guard episodes.count == 1, let episode = episodes.first else { return .notice(missing) }
                guard !TrackerLibraryPlaybackPolicy.isKnownFutureDate(episode.airDate) else { return .notice("The tracker’s next episode has not aired yet. Choose an available episode from the episode list.") }
                if isAnimeShow && !PerformanceModeSettings.skipsAniListTraversalForAnimeDetails {
                    let mapped = (anilistEpisodes ?? []).filter { $0.tmdbSeasonNumber == season && $0.tmdbEpisodeNumber == number }
                    guard mapped.count == 1, let anime = mapped.first,
                          !TrackerLibraryPlaybackPolicy.isKnownFutureDate(anime.airDate) else { return .notice(missing) }
                    let mappedEpisode = tmdbEpisode(from: anime)
                    return .ready(mappedEpisode, nil, playbackContextForSearchSheet(mappedEpisode))
                }
                return .ready(episode, nil, nil)
            } catch { return .notice("Episode details could not be loaded. Choose an episode from the episode list or reopen this title to retry.") }
        }
    }

    private var trackerPlaybackCanPresent: Bool {
        guard scenePhase == .active else { return false }
#if os(macOS)
        return MacWindowCoordinator.shared.isActive && MacWindowCoordinator.shared.mainWindow?.isVisible == true
            && MacWindowCoordinator.shared.mainWindow?.isMiniaturized != true
#else
        return true
#endif
    }

    @MainActor
    private func presentTrackerPlayback(presentationToken: UUID) async {
        guard trackerPlaybackCanPresent, trackerPlaybackPresentationGeneration == presentationToken,
              let intent = trackerPlaybackIntent, trackerPlaybackIsCurrent(intent) else { return }
        guard let snapshot = trackerPlaybackSnapshot,
              trackerManager.libraryPlaybackSnapshotIsCurrent(snapshot, intent: intent) else {
            startTrackerPlaybackPreparation(force: true, playWhenReady: true)
            return
        }
        guard let episode = trackerPlaybackEpisode else { return }
        if searchResult.isMovie {
            guard isAnimeTrackerMovieRoute else { return }
            presentTrackerMovieManually()
            return
        }
        let currentContext = trackerPlaybackSpecial?.playbackContext(for: episode)
            ?? playbackContextForSearchSheet(episode)
        guard currentContext == trackerPlaybackContext else {
            startTrackerPlaybackPreparation(force: true)
            trackerPlaybackNotice = "Episode details changed. Choose Play again when the tracker progress finishes loading."
            showingTrackerPlaybackNotice = true
            return
        }
        selectedEpisodeForSearch = episode
        selectedSpecialEpisodeContext = trackerPlaybackSpecial
        nextEpisodePlaybackContextOverride = trackerPlaybackContext
#if !os(tvOS)
        if preferDownloadedMedia, let item = downloadedItem(for: episode) {
            playDownloadedItem(item, canonicalPlaybackContext: trackerPlaybackContext)
            return
        }
#endif
        guard hasActiveSources else {
            trackerPlaybackNotice = "The tracker’s next episode is not downloaded. Connect a source or choose a downloaded episode."
            showingTrackerPlaybackNotice = true
            return
        }
        if let special = trackerPlaybackSpecial {
            beginSpecialSearch(context: special, episode: episode)
        } else {
            beginNewMainPlaybackSearchSession()
            showingSearchResults = true
        }
    }

    private func presentTrackerMovieManually() {
        guard isAnimeTrackerMovieRoute, trackerPlaybackCanPresent,
              let intent = trackerPlaybackIntent, trackerPlaybackIsCurrent(intent),
              !trackerPlaybackLoading else { return }
        guard let snapshot = trackerPlaybackSnapshot,
              trackerManager.libraryPlaybackSnapshotIsCurrent(snapshot, intent: intent),
              let resolvedAt = trackerPlaybackResolvedAt,
              (0..<30).contains(Date().timeIntervalSince(resolvedAt)) else {
            startTrackerPlaybackPreparation(force: true)
            trackerPlaybackNotice = "Tracker progress is being refreshed. Choose Sources or Rewatch again when it finishes loading."
            showingTrackerPlaybackNotice = true
            return
        }
        let playbackContext = playbackContextForSearchSheet(nil)
        guard let entry = snapshot.currentEntry else { return }
        if AnimeVerifiedEpisodeUnitPolicy.requiresVerifiedInventory(tmdbShowID: 93_816,
            aniListID: entry.aniListID, malID: entry.malID), playbackContext == nil {
            trackerPlaybackNotice = "The full movie edition could not be verified. Reopen this title from the tracker library to retry."
            showingTrackerPlaybackNotice = true
            return
        }
        guard playbackContext == trackerPlaybackContext else {
            startTrackerPlaybackPreparation(force: true)
            trackerPlaybackNotice = "Movie details changed. Choose Sources or Rewatch again when the tracker progress finishes loading."
            showingTrackerPlaybackNotice = true
            return
        }
        guard !TrackerLibraryPlaybackPolicy.isKnownFutureDate(movieDetail?.releaseDate ?? searchResult.releaseDate) else {
            trackerPlaybackNotice = "This movie has not been released yet. Check again after its release."
            showingTrackerPlaybackNotice = true
            return
        }
        selectedEpisodeForSearch = nil
        selectedSpecialEpisodeContext = nil
#if !os(tvOS)
        if preferDownloadedMedia,
           let item = downloadManager.completedDownloadItem(tmdbId: searchResult.id, isMovie: true) {
            playDownloadedItem(item, canonicalPlaybackContext: playbackContext)
            return
        }
#endif
        guard hasActiveSources else {
            trackerPlaybackNotice = "This movie is not downloaded. Connect a source to play it."
            showingTrackerPlaybackNotice = true
            return
        }
        beginNewMainPlaybackSearchSession()
        showingSearchResults = true
    }

    private func searchInServices() {
        if let intent = trackerPlaybackIntent {
            guard trackerManager.librarySessionIsCurrent(intent.session) else {
                trackerPlaybackNotice = "This profile or tracker account changed. Reopen the title from its tracker library."
                showingTrackerPlaybackNotice = true
                return
            }
            if !searchResult.isMovie || isAnimeTrackerMovieRoute {
                guard !trackerPlaybackLoading else { return }
                if !searchResult.isMovie, trackerPlaybackEpisode == nil, trackerPlaybackResolvedAt != nil {
                    revealTrackerEpisodeChooser()
                    return
                }
                guard let snapshot = trackerPlaybackSnapshot,
                      trackerManager.libraryPlaybackSnapshotIsCurrent(snapshot, intent: intent),
                      let date = trackerPlaybackResolvedAt, (0..<30).contains(Date().timeIntervalSince(date)) else {
                    startTrackerPlaybackPreparation(force: true, playWhenReady: true)
                    return
                }
                guard trackerPlaybackEpisode != nil else {
                    if searchResult.isMovie {
                        showingTrackerPlaybackNotice = true
                        return
                    }
                    revealTrackerEpisodeChooser()
                    return
                }
                if searchResult.isMovie {
                    let presentationToken = trackerPlaybackPresentationGeneration
                    Task { @MainActor in
                        await presentTrackerPlayback(presentationToken: presentationToken)
                    }
                    return
                }
            }
        }
        if searchResult.isMovie {
            selectedEpisodeForSearch = nil
#if !os(tvOS)
            if preferDownloadedMedia,
               let item = downloadManager.completedDownloadItem(tmdbId: searchResult.id, isMovie: true) {
                playDownloadedItem(item)
                return
            }
#endif

            guard hasActiveSources else { return }
            beginNewMainPlaybackSearchSession()
            showingSearchResults = true
            return
        }

        let presentationToken = trackerPlaybackPresentationGeneration
        Task { @MainActor in
            await prepareMainEpisodeAndPresent(trackerPresentationToken: presentationToken)
        }
    }

    @MainActor
    private func prepareMainEpisodeAndPresent(trackerPresentationToken: UUID) async {
        if trackerPlaybackIntent != nil {
            await presentTrackerPlayback(presentationToken: trackerPresentationToken)
            return
        }
        if let specialContext = selectedSpecialEpisodeContext {
            let episode = selectedEpisodeForSearch.flatMap { selected in
                specialContext.episodes.first(where: { $0.id == selected.id })
            } ?? specialContext.episodes.first
            selectedEpisodeForSearch = episode
#if !os(tvOS)
            if preferDownloadedMedia,
               let episode,
               let item = downloadedItem(for: episode) {
                playDownloadedItem(
                    item,
                    canonicalPlaybackContext: specialContext.playbackContext(for: episode)
                )
                return
            }
#endif
            guard hasActiveSources else { return }
            beginSpecialSearch(context: specialContext, episode: episode)
            return
        }

        let episode = await resolveContinueEpisodeForMainPlay()
        selectedEpisodeForSearch = episode

#if !os(tvOS)
        if preferDownloadedMedia,
           let episode,
           let item = downloadedItem(for: episode) {
            playDownloadedItem(
                item,
                canonicalPlaybackContext: playbackContextForSearchSheet(episode)
            )
            return
        }
        if preferDownloadedMedia,
           !hasActiveSources,
           let item = latestDownloadedItemForShow() {
            playDownloadedItem(item)
            return
        }
#endif

        guard hasActiveSources else { return }
        beginNewMainPlaybackSearchSession()
        showingSearchResults = true
    }

    @MainActor
    private func resolveContinueEpisodeForMainPlay() async -> TMDBEpisode? {
        if let target = resolveMainPlayEpisodeTarget() {
            let episode: TMDBEpisode?
            if let targetEpisode = target.episode {
                episode = targetEpisode
            } else {
                episode = await episodeForPlayback(
                    seasonNumber: target.key.seasonNumber,
                    episodeNumber: target.key.episodeNumber
                )
            }

            if let episode {
                Logger.shared.log("MediaDetailView main play using target episode: id=\(searchResult.id) S\(target.key.seasonNumber)E\(target.key.episodeNumber)", type: "Progress")
                return episode
            } else {
                Logger.shared.log("MediaDetailView main play target episode missing: id=\(searchResult.id) S\(target.key.seasonNumber)E\(target.key.episodeNumber)", type: "Progress")
            }
        }

        if let first = await firstPlayableEpisode() {
            Logger.shared.log("MediaDetailView main play defaulted first episode: id=\(searchResult.id) S\(first.seasonNumber)E\(first.episodeNumber)", type: "Progress")
            return first
        }

        Logger.shared.log("MediaDetailView main play found no episode: id=\(searchResult.id)", type: "Progress")
        return nil
    }

    @MainActor
    private func firstPlayableEpisode() async -> TMDBEpisode? {
        if let first = seasonDetail?.episodes.first {
            return first
        }

        if isAnimeShow, let first = anilistEpisodes?.sorted(by: episodeSort).first {
            return tmdbEpisode(from: first)
        }

        guard let tvShowDetail,
              let firstSeason = tvShowDetail.seasons.filter({ $0.seasonNumber > 0 }).sorted(by: { $0.seasonNumber < $1.seasonNumber }).first else {
            return nil
        }

        return await episodeForPlayback(seasonNumber: firstSeason.seasonNumber, episodeNumber: 1)
    }

    @MainActor
    private func applyInitialNotificationSelectionIfNeeded() async {
        guard hasLoadedContent,
              let selection = initialNotificationSelection,
              handledNotificationSelectionID != selection.id,
              !searchResult.isMovie else { return }

        let mappedAnimeSeasonNumber = selection.sourceMediaID.flatMap { sourceMediaID in
            animeSeasonAniListIds.first(where: {
                animeProviderIDsMatch($0.value, sourceMediaID)
            })?.key
        }
        let mappedAnimeSpecialEntry = selection.sourceMediaID.flatMap { sourceMediaID in
            animeSpecialEntries.first {
                animeProviderIDsMatch($0.id, sourceMediaID)
            }
        }

        if mappedAnimeSeasonNumber == nil,
           selection.isAnimeSpecial || mappedAnimeSpecialEntry != nil {
            guard !isLoadingAnimeSpecials else { return }
            if let entry = mappedAnimeSpecialEntry,
               let context = SpecialEpisodeListContext(entry: entry, tmdbShowId: searchResult.id) {
                selectedSpecialEpisodeContext = context
                selectedSeason = nil
                seasonDetail = nil
                if let episodeNumber = selection.episodeNumber {
                    if let episode = context.episodes.first(where: {
                        $0.episodeNumber == episodeNumber
                    }) {
                        selectedEpisodeForSearch = episode
                    } else {
                        selectedEpisodeForSearch = context.episodes.first
                        notificationRouteNotice = "Eclipse opened the correct special, but Episode \(episodeNumber) is not listed yet."
                    }
                } else {
                    selectedEpisodeForSearch = context.episodes.first
                }
                handledNotificationSelectionID = selection.id
                requestNotificationEpisodeScrollIfVisible()
                return
            }

            handledNotificationSelectionID = selection.id
            notificationRouteNotice = "Eclipse opened the show, but this special could not be matched safely on this device."
            return
        }

        var targetSeasonNumber = mappedAnimeSeasonNumber ?? selection.seasonNumber
        if isAnimeShow, let sourceMediaID = selection.sourceMediaID,
           mappedAnimeSeasonNumber == nil {

            targetSeasonNumber = animeSeasonAniListIds.first(where: {
                animeProviderIDsMatch($0.value, sourceMediaID)
            })?.key
        }

        guard let targetSeasonNumber,
              let detail = await notificationSeasonDetail(seasonNumber: targetSeasonNumber) else {
            handledNotificationSelectionID = selection.id
            if selection.kind == .season {
                let label = selection.seasonLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
                notificationRouteNotice = "\((label?.isEmpty == false ? label : nil) ?? "This season") is upcoming. Episode details are not available yet."
            } else {
                notificationRouteNotice = "Eclipse opened the show, but this episode could not be matched safely."
            }
            return
        }

        selectedSpecialEpisodeContext = nil
        if let episodeNumber = selection.episodeNumber {
            if let episode = detail.episodes.first(where: { $0.episodeNumber == episodeNumber }) {
                selectedEpisodeForSearch = episode
            } else {
                notificationRouteNotice = "Eclipse opened the correct season, but Episode \(episodeNumber) is not listed yet."
            }
        } else {
            selectedEpisodeForSearch = detail.episodes.first
        }
        handledNotificationSelectionID = selection.id
        requestNotificationEpisodeScrollIfVisible()
    }

    @MainActor
    private func notificationSeasonDetail(seasonNumber: Int) async -> TMDBSeasonDetail? {
        if let loaded = seasonDetail, loaded.seasonNumber == seasonNumber {
            if let season = tvShowDetail?.seasons.first(where: { $0.seasonNumber == seasonNumber }) {
                selectedSeason = season
            }
            return loaded
        }

        guard let show = tvShowDetail,
              let season = show.seasons.first(where: { $0.seasonNumber == seasonNumber }) else {
            return nil
        }

        if searchResult.isAnime || searchResult.isDatabaseOwnedEpisodicMedia || searchResult.isServerCatalogueVerified || searchResult.catalogueEpisodeSourceOnly == true {
            let episodes = (activeCatalogueEpisodes)
                .filter {
                    $0.seasonNumber == seasonNumber
                        && (searchResult.catalogueEpisodeSourceOnly != true || $0.dubbed == true)
                }
                .compactMap(tmdbEpisode(from:))
                .sorted { $0.episodeNumber < $1.episodeNumber }
            let detail = TMDBSeasonDetail(
                id: season.id,
                name: season.name,
                overview: season.overview ?? "",
                posterPath: season.posterPath,
                posterURL: season.posterURL,
                heroURL: season.heroURL,
                seasonNumber: season.seasonNumber,
                airDate: season.airDate,
                episodes: episodes
            )
            selectedSeason = season
            seasonDetail = detail
            return detail
        }

        if isAnimeShow, anilistEpisodes != nil {
            let episodes = (anilistEpisodes ?? [])
                .filter { $0.seasonNumber == seasonNumber }
                .sorted(by: episodeSort)
                .map(tmdbEpisode)
            let detail = TMDBSeasonDetail(
                id: season.id,
                name: season.name,
                overview: season.overview ?? "",
                posterPath: season.posterPath,
                posterURL: season.posterURL,
                heroURL: season.heroURL,
                seasonNumber: season.seasonNumber,
                airDate: season.airDate,
                episodes: episodes
            )
            selectedSeason = season
            seasonDetail = detail
            return detail
        }

        do {
            let detail = try await tmdbService.getSeasonDetails(
                tvShowId: searchResult.id,
                seasonNumber: seasonNumber
            )
            selectedSeason = season
            seasonDetail = detail
            return detail
        } catch {
            Logger.shared.log(
                "Notification route could not load tmdbId=\(searchResult.id) season=\(seasonNumber): \(error.localizedDescription)",
                type: "Error"
            )
            return nil
        }
    }

    @MainActor
    private func revealTrackerEpisodeChooser() {
        guard let intent = trackerPlaybackIntent, !searchResult.isMovie,
              trackerPlaybackCanPresent, trackerPlaybackIsCurrent(intent) else { return }
        trackerEpisodeChooserTask?.cancel()
        trackerPlaybackPresentationGeneration = UUID()
        trackerEpisodeChooserGeneration = UUID()
        let generation = trackerEpisodeChooserGeneration
        trackerEpisodeChooserRevealed = true
        scrollsToEpisodeSection = true
        showingTrackerPlaybackNotice = false
#if os(tvOS)
        tvDetailFocus = nil
#endif
        trackerEpisodeChooserTask = Task { @MainActor in
            defer {
                if trackerEpisodeChooserGeneration == generation { trackerEpisodeChooserTask = nil }
            }
            do {
                try await Task.sleep(nanoseconds: 200_000_000)
                guard trackerPlaybackCanPresent, trackerPlaybackIsCurrent(intent),
                      trackerEpisodeChooserGeneration == generation else { return }
                notificationEpisodeScrollGeneration &+= 1
#if os(tvOS)
                try await Task.sleep(nanoseconds: 400_000_000)
                guard trackerPlaybackCanPresent, trackerPlaybackIsCurrent(intent),
                      trackerEpisodeChooserGeneration == generation else { return }
                resetTVFocus(in: tvEpisodeChooserFocusScope)
#endif
            } catch {}
        }
    }

    @MainActor
    private func requestNotificationEpisodeScrollIfVisible() {
        scrollsToEpisodeSection = false
        guard visibleMediaDetailElements.contains(.episodes) else {
            if let episode = selectedEpisodeForSearch {
                let label = isAnimeShow
                    ? "Episode \(episode.episodeNumber)"
                    : "S\(episode.seasonNumber)E\(episode.episodeNumber)"
                notificationRouteNotice = "Opened \(label), but Episodes is hidden in Appearance settings."
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            notificationEpisodeScrollGeneration &+= 1
        }
    }

    @MainActor
    private func episodeForPlayback(seasonNumber: Int, episodeNumber: Int) async -> TMDBEpisode? {
        // Anime episodes are always database-authoritative. AniList can
        // supply identity and promotional metadata, never playable episode rows.
        if searchResult.isAnime {
            return databaseEpisode(seasonNumber: seasonNumber, episodeNumber: episodeNumber)
        }
        let aniEpisode = isAnimeShow ? anilistEpisodes?.first(where: {
            $0.seasonNumber == seasonNumber && $0.number == episodeNumber
        }) : nil
        guard !isAnimeShow || anilistEpisodes == nil || aniEpisode != nil else { return nil }
        if searchResult.isServerCatalogueVerified || searchResult.isDatabaseOwnedEpisodicMedia {
            return databaseEpisode(seasonNumber: seasonNumber, episodeNumber: episodeNumber)
        }
        if searchResult.catalogueEpisodeSourceOnly == true {
            return catalogueEpisode(seasonNumber: seasonNumber, episodeNumber: episodeNumber)
        }

        if let loaded = seasonDetail,
           loaded.seasonNumber == seasonNumber,
           let episode = loaded.episodes.first(where: { $0.episodeNumber == episodeNumber }) {
            return episode
        }

        if let aniEpisode {
            return tmdbEpisode(from: aniEpisode)
        }

        if let show = tvShowDetail,
           let season = show.seasons.first(where: { $0.seasonNumber == seasonNumber }) {
            do {
                let detail = try await tmdbService.getSeasonDetails(tvShowId: searchResult.id, seasonNumber: seasonNumber)
                selectedSeason = season
                seasonDetail = detail
                return detail.episodes.first(where: { $0.episodeNumber == episodeNumber })
            } catch {
                Logger.shared.log("MediaDetailView failed loading last watched season S\(seasonNumber): \(error.localizedDescription)", type: "Progress")
            }
        }

        return nil
    }

    private var activeCatalogueEpisodes: [TMDBCatalogueEpisode] {
        let databaseRows = (databaseCatalogueDetail?.catalogueEpisodes?.isEmpty == false)
            ? (databaseCatalogueDetail?.catalogueEpisodes ?? [])
            : (searchResult.catalogueEpisodes ?? [])
        func applyAirDateVisibility(_ rows: [TMDBCatalogueEpisode]) -> [TMDBCatalogueEpisode] {
            guard hideUnairedEpisodes else { return rows }
            let today = Calendar.current.startOfDay(for: Date())
            return rows.filter { episode in
                guard let rawDate = episode.airDate?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawDate.isEmpty else { return true }
                let parts = rawDate.split(separator: "-").compactMap { Int($0) }
                guard parts.count == 3,
                      let airDate = Calendar.current.date(from: DateComponents(
                        year: parts[0], month: parts[1], day: parts[2]
                      )) else { return true }
                return Calendar.current.startOfDay(for: airDate) <= today
            }
        }
        guard !supplementalTMDBCatalogueEpisodes.isEmpty else {
            return applyAirDateVisibility(databaseRows)
        }
        var merged = databaseRows
        var indexesByTMDBID = Dictionary(
            databaseRows.compactMap { row -> (Int, Int)? in
                guard let id = row.id, id > 0 else { return nil }
                return (id, databaseRows.firstIndex(where: { $0.id == id }) ?? 0)
            },
            uniquingKeysWith: { first, _ in first }
        )
        var indexesByCoordinate = Dictionary(
            databaseRows.enumerated().compactMap { index, row -> (String, Int)? in
                guard let season = row.seasonNumber, let episode = row.episodeNumber else { return nil }
                return ("\(season):\(episode)", index)
            },
            uniquingKeysWith: { first, _ in first }
        )
        var indexesByIMDbID = Dictionary(
            databaseRows.enumerated().compactMap { index, row -> (String, Int)? in
                guard let imdbId = row.imdbId?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !imdbId.isEmpty else { return nil }
                return (imdbId, index)
            },
            uniquingKeysWith: { first, _ in first }
        )
        for remote in supplementalTMDBCatalogueEpisodes {
            let match = remote.imdbId.flatMap { indexesByIMDbID[$0] }
                ?? remote.id.flatMap { indexesByTMDBID[$0] }
                ?? {
                    guard let season = remote.seasonNumber, let episode = remote.episodeNumber else { return nil }
                    return indexesByCoordinate["\(season):\(episode)"]
                }()
            if let match {
                let saved = merged[match]
                merged[match] = TMDBCatalogueEpisode(
                    id: remote.id ?? saved.id,
                    seasonNumber: remote.seasonNumber ?? saved.seasonNumber,
                    episodeNumber: remote.episodeNumber ?? saved.episodeNumber,
                    title: saved.title?.isEmpty == false ? saved.title : remote.title,
                    synopsis: saved.synopsis?.isEmpty == false ? saved.synopsis : remote.synopsis,
                    airDate: saved.airDate ?? remote.airDate,
                    runtimeMinutes: saved.runtimeMinutes ?? remote.runtimeMinutes,
                    dubbed: saved.dubbed,
                    dubProvider: saved.dubProvider,
                    language: saved.language,
                    stillURL: saved.stillURL ?? remote.stillURL,
                    thumbnailURL: saved.thumbnailURL ?? remote.thumbnailURL,
                    seasonPosterURL: saved.seasonPosterURL ?? remote.seasonPosterURL,
                    seasonHeroURL: saved.seasonHeroURL ?? remote.seasonHeroURL,
                    imdbId: saved.imdbId ?? remote.imdbId
                )
                if let id = remote.id { indexesByTMDBID[id] = match }
                if let imdbId = remote.imdbId { indexesByIMDbID[imdbId] = match }
                if let season = remote.seasonNumber, let episode = remote.episodeNumber {
                    indexesByCoordinate["\(season):\(episode)"] = match
                }
            } else {
                merged.append(remote)
                if let id = remote.id { indexesByTMDBID[id] = merged.count - 1 }
                if let season = remote.seasonNumber, let episode = remote.episodeNumber {
                    indexesByCoordinate["\(season):\(episode)"] = merged.count - 1
                }
            }
        }
        let ordered = merged.sorted {
            let left = ($0.seasonNumber ?? 0, $0.episodeNumber ?? 0)
            let right = ($1.seasonNumber ?? 0, $1.episodeNumber ?? 0)
            return left < right
        }
        return applyAirDateVisibility(ordered)
    }

    /// The catalogue is rendered first; TMDB then supplies missing episode inventory
    /// and season metadata. Existing database rows keep their dub/source evidence.
    private func startTMDBCatalogueSupplementLoad(
        tmdbID: Int?,
        routeIdentity: String,
        existingRows: [TMDBCatalogueEpisode],
        existingSeasons: [TMDBCatalogueSeason]
    ) {
        guard let tmdbID, tmdbID > 0 else {
            Logger.shared.log("TMDB detail supplement skipped: no linked TMDB show ID", type: "Catalogue")
            return
        }
        Task {
            do {
                let show = try await tmdbService.getTVShowWithSeasons(id: tmdbID, forEpisodeRecovery: true)
                // Include TMDB season zero (specials) and every regular season.
                let regularSeasons = show.seasons
                    .filter { $0.seasonNumber >= 0 }
                    .sorted { $0.seasonNumber < $1.seasonNumber }
                var remoteRows: [TMDBCatalogueEpisode] = []
                var imdbMappedCount = 0
                for season in regularSeasons {
                    try Task.checkCancellation()
                    let seasonDetail = try await tmdbService.getSeasonDetails(
                        tvShowId: tmdbID,
                        seasonNumber: season.seasonNumber,
                        forEpisodeRecovery: true
                    )
                    remoteRows.append(contentsOf: seasonDetail.episodes.compactMap { episode in
                        guard episode.isValidRemotePayload else { return nil }
                        return TMDBCatalogueEpisode(
                            id: episode.id,
                            seasonNumber: episode.seasonNumber,
                            episodeNumber: episode.episodeNumber,
                            title: episode.name,
                            synopsis: episode.overview,
                            airDate: episode.airDate,
                            runtimeMinutes: episode.runtime,
                            dubbed: nil,
                            dubProvider: nil,
                            language: nil,
                            stillURL: episode.fullStillURL,
                            thumbnailURL: episode.fullStillURL,
                            seasonPosterURL: season.posterURL,
                            seasonHeroURL: season.heroURL
                        )
                    })
                }

                for saved in existingRows {
                    guard let imdbId = saved.imdbId, !imdbId.isEmpty else { continue }
                    try Task.checkCancellation()
                    do {
                        guard let match = try await tmdbService.findEpisodeByIMDbId(imdbId),
                              match.showId == tmdbID,
                              match.isValid else { continue }
                        remoteRows.append(TMDBCatalogueEpisode(
                            id: match.id,
                            seasonNumber: match.seasonNumber,
                            episodeNumber: match.episodeNumber,
                            title: saved.title,
                            synopsis: saved.synopsis,
                            airDate: saved.airDate,
                            runtimeMinutes: saved.runtimeMinutes,
                            dubbed: saved.dubbed,
                            dubProvider: saved.dubProvider,
                            language: saved.language,
                            stillURL: saved.stillURL,
                            thumbnailURL: saved.thumbnailURL,
                            seasonPosterURL: saved.seasonPosterURL,
                            seasonHeroURL: saved.seasonHeroURL,
                            imdbId: imdbId
                        ))
                        imdbMappedCount += 1
                    } catch {
                        Logger.shared.log("IMDb episode crosswalk failed for \(imdbId): \(error.localizedDescription)", type: "Catalogue")
                    }
                }
                let tmdbInventoryRows = remoteRows.filter { $0.imdbId == nil }
                let imdbCrosswalkRows = remoteRows.filter { $0.imdbId != nil }
                remoteRows = imdbCrosswalkRows + tmdbInventoryRows

                let remoteSeasons = regularSeasons.map { season in
                    TMDBCatalogueSeason(
                        id: season.id,
                        seasonNumber: season.seasonNumber,
                        name: season.name,
                        episodeCount: season.episodeCount,
                        airDate: season.airDate,
                        runtimeMinutes: nil,
                        posterURL: season.posterURL,
                        heroURL: season.heroURL
                    )
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard self.searchResult.stableIdentity == routeIdentity else { return }
                    self.supplementalTMDBCatalogueEpisodes = remoteRows
                    self.supplementalTMDBCatalogueSeasons = remoteSeasons
                    if let current = self.tvShowDetail {
                        let mergedSeasons = Dictionary(
                            (existingSeasons + remoteSeasons).compactMap { season -> (Int, TMDBCatalogueSeason)? in
                                guard let number = season.seasonNumber else { return nil }
                                return (number, season)
                            },
                            uniquingKeysWith: { database, remote in
                                TMDBCatalogueSeason(
                                    id: database.id ?? remote.id,
                                    seasonNumber: database.seasonNumber,
                                    name: database.name ?? remote.name,
                                    episodeCount: max(database.episodeCount ?? 0, remote.episodeCount ?? 0),
                                    airDate: database.airDate ?? remote.airDate,
                                    runtimeMinutes: database.runtimeMinutes ?? remote.runtimeMinutes,
                                    posterURL: database.posterURL ?? remote.posterURL,
                                    heroURL: database.heroURL ?? remote.heroURL
                                )
                            }
                        ).values.sorted { ($0.seasonNumber ?? 0) < ($1.seasonNumber ?? 0) }
                        self.tvShowDetail = current.replacingCatalogueSeasons(
                            mergedSeasons,
                            catalogueEpisodes: self.activeCatalogueEpisodes
                        )
                        if self.selectedSeason == nil {
                            self.selectedSeason = self.tvShowDetail?.seasons.first(where: {
                                $0.seasonNumber > 0 && $0.episodeCount > 0
                            })
                        }
                    }
                    if let selected = self.selectedSeason,
                       let refreshed = self.tvShowDetail?.seasons.first(where: { $0.seasonNumber == selected.seasonNumber }) {
                        self.selectedSeason = refreshed
                        let rows = self.activeCatalogueEpisodes.filter { $0.seasonNumber == refreshed.seasonNumber }
                        self.seasonDetail = TMDBSeasonDetail(
                            id: refreshed.id,
                            name: refreshed.name,
                            overview: refreshed.overview ?? "",
                            posterPath: refreshed.posterPath,
                            posterURL: refreshed.posterURL,
                            heroURL: refreshed.heroURL,
                            seasonNumber: refreshed.seasonNumber,
                            airDate: refreshed.airDate,
                            episodes: rows.compactMap(self.tmdbEpisode(from:)).sorted { $0.episodeNumber < $1.episodeNumber }
                        )
                    }
                    Logger.shared.log(
                        "TMDB_DETAIL_SUPPLEMENT_COMPLETE: tmdbId=\(tmdbID) seasons=\(remoteSeasons.count) episodes=\(remoteRows.count) imdbMapped=\(imdbMappedCount) databaseEpisodes=\(existingRows.count)",
                        type: "Catalogue"
                    )
                }
            } catch {
                Logger.shared.log("TMDB detail supplement failed for \(tmdbID): \(error.localizedDescription)", type: "Catalogue")
            }
        }
    }

    /// Anime extras are delivered with the database detail payload (AniList
    /// trailer metadata plus persisted artwork). Decode them here rather than
    /// trying to treat AniList IDs as TMDB IDs.
    private func databaseAnimeExtras(
        from result: TMDBSearchResult,
        episodes: [TMDBCatalogueEpisode]
    ) -> (stills: [TMDBImage], trailers: [TMDBVideo]) {
        guard let raw = result.catalogueMetadataJSON,
              let data = raw.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let episodeStills = episodes.compactMap { $0.stillURL ?? $0.thumbnailURL }
            return (Self.catalogueImages(from: episodeStills), [])
        }
        let metadata = root["metadata"] as? [String: Any] ?? [:]
        let artwork = (root["artwork"] as? [String: Any])
            ?? (metadata["artwork"] as? [String: Any]) ?? [:]
        let anilist = (root["anilist"] as? [String: Any])
            ?? (root["aniList"] as? [String: Any])
            ?? (metadata["anilist"] as? [String: Any])
            ?? (metadata["aniList"] as? [String: Any]) ?? [:]
        let trailer = (root["trailer"] as? [String: Any])
            ?? (anilist["trailer"] as? [String: Any])
            ?? (metadata["trailer"] as? [String: Any])
        var trailerRows = (root["videos"] as? [[String: Any]])
            ?? (metadata["videos"] as? [[String: Any]]) ?? []
        if let trailer { trailerRows.insert(trailer, at: 0) }
        let trailers: [TMDBVideo] = trailerRows.compactMap { item in
            let site = (item["site"] as? String ?? "YouTube").lowercased()
            let key = (item["key"] as? String)
                ?? (item["id"] as? String)
                ?? (item["youtubeId"] as? String)
            guard site == "youtube", let key, !key.isEmpty else { return nil }
            let normalized: [String: Any] = [
                "id": item["id"] as? String ?? "anilist-\(key)",
                "name": item["name"] as? String ?? "Official Trailer",
                "key": key,
                "site": "YouTube",
                "type": item["type"] as? String ?? "Trailer",
                "official": item["official"] as? Bool ?? true
            ]
            guard let json = try? JSONSerialization.data(withJSONObject: normalized),
                  let video = try? JSONDecoder().decode(TMDBVideo.self, from: json) else { return nil }
            return video
        }
        var stillURLs: [String] = []
        for source in [root, artwork, anilist, metadata] {
            for key in ["stills", "images", "backdrops", "stillURLs", "still_urls"] {
                if let values = source[key] as? [String] { stillURLs.append(contentsOf: values) }
                if let values = source[key] as? [[String: Any]] {
                    stillURLs.append(contentsOf: values.compactMap {
                        ($0["url"] as? String) ?? ($0["file_path"] as? String) ?? ($0["stillURL"] as? String)
                    })
                }
            }
        }
        stillURLs.append(contentsOf: episodes.compactMap { $0.stillURL ?? $0.thumbnailURL })
        return (Self.catalogueImages(from: stillURLs), trailers)
    }

    private func databaseSavedTrailers(from result: TMDBSearchResult) -> [TMDBVideo] {
        guard let raw = result.catalogueMetadataJSON,
              let data = raw.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        let metadata = root["metadata"] as? [String: Any] ?? [:]
        let trailerURL = (root["trailerURL"] as? String)
            ?? (root["trailerUrl"] as? String)
            ?? (metadata["trailerURL"] as? String)
            ?? (metadata["trailerUrl"] as? String)
        let trailerKey = (root["trailerKey"] as? String)
            ?? (metadata["trailerKey"] as? String)
            ?? trailerURL.flatMap { value -> String? in
                guard let url = URLComponents(string: value) else { return nil }
                if let key = url.queryItems?.first(where: { $0.name == "v" })?.value { return key }
                if url.host?.contains("youtu.be") == true {
                    return url.path.split(separator: "/").first.map(String.init)
                }
                return nil
            }
        var rows = (root["videos"] as? [[String: Any]])
            ?? (metadata["videos"] as? [[String: Any]]) ?? []
        if let key = trailerKey, !key.isEmpty {
            rows.insert([
                "id": "database-trailer-\\(key)",
                "name": (root["trailerName"] as? String) ?? (metadata["trailerName"] as? String) ?? "Official Trailer",
                "key": key,
                "site": (root["trailerSite"] as? String) ?? (metadata["trailerSite"] as? String) ?? "YouTube",
                "type": "Trailer",
                "official": true
            ], at: 0)
        }
        var seen = Set<String>()
        return rows.compactMap { item in
            let key = item["key"] as? String
            let site = (item["site"] as? String ?? "YouTube").lowercased()
            guard site == "youtube", let key, !key.isEmpty, seen.insert(key).inserted,
                  let encoded = try? JSONSerialization.data(withJSONObject: [
                    "id": item["id"] as? String ?? "database-\\(key)",
                    "name": item["name"] as? String ?? "Official Trailer",
                    "key": key,
                    "site": "YouTube",
                    "type": item["type"] as? String ?? "Trailer",
                    "official": item["official"] as? Bool ?? true
                  ]),
                  let video = try? JSONDecoder().decode(TMDBVideo.self, from: encoded) else { return nil }
            return video
        }
    }

    private func databaseSavedStills(
        from result: TMDBSearchResult,
        episodes: [TMDBCatalogueEpisode]
    ) -> [TMDBImage] {
        var stillURLs: [String] = episodes.compactMap { $0.stillURL ?? $0.thumbnailURL }
        if let raw = result.catalogueMetadataJSON,
           let data = raw.data(using: .utf8),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let metadata = root["metadata"] as? [String: Any] ?? [:]
            let artwork = (root["artwork"] as? [String: Any])
                ?? (metadata["artwork"] as? [String: Any]) ?? [:]
            for source in [root, metadata, artwork] {
                for key in ["stills", "images", "backdrops", "stillURLs", "still_urls", "episodeStills"] {
                    if let values = source[key] as? [String] { stillURLs.append(contentsOf: values) }
                    if let values = source[key] as? [[String: Any]] {
                        stillURLs.append(contentsOf: values.compactMap {
                            ($0["url"] as? String) ?? ($0["stillURL"] as? String)
                                ?? ($0["stillUrl"] as? String) ?? ($0["file_path"] as? String)
                        })
                    }
                }
            }
        }
        return Self.catalogueImages(from: stillURLs)
    }

    private static func catalogueImages(from values: [String]) -> [TMDBImage] {
        var seen = Set<String>()
        return values.compactMap { raw in
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.lowercased().hasPrefix("https://"), seen.insert(value).inserted else { return nil }
            return TMDBImage(
                aspectRatio: 16.0 / 9.0,
                height: 1080,
                width: 1920,
                filePath: value,
                iso6391: nil,
                voteAverage: nil,
                voteCount: nil
            )
        }
    }

    private func databaseEpisode(seasonNumber: Int, episodeNumber: Int) -> TMDBEpisode? {
        guard let row = (databaseCatalogueDetail?.catalogueEpisodes ?? searchResult.catalogueEpisodes ?? []).first(where: {
            $0.seasonNumber == seasonNumber
                && $0.episodeNumber == episodeNumber
                && (searchResult.catalogueEpisodeSourceOnly != true || $0.dubbed == true)
        }) else { return nil }
        return tmdbEpisode(from: row)
    }

    private func catalogueEpisode(seasonNumber: Int, episodeNumber: Int) -> TMDBEpisode? {
        guard let row = (databaseCatalogueDetail?.catalogueEpisodes ?? searchResult.catalogueEpisodes ?? []).first(where: {
            $0.seasonNumber == seasonNumber && $0.episodeNumber == episodeNumber && $0.dubbed == true
        }) else { return nil }
        return tmdbEpisode(from: row)
    }

    private func tmdbEpisode(from row: TMDBCatalogueEpisode) -> TMDBEpisode? {
        guard let seasonNumber = row.seasonNumber,
              let episodeNumber = row.episodeNumber,
              seasonNumber > 0, episodeNumber > 0 else { return nil }
        return TMDBEpisode(
            id: row.id ?? RemoteMediaNumericBoundary.syntheticIdentifier([
                (searchResult.id, 1_000_000),
                (seasonNumber, 10_000),
                (episodeNumber, 1)
            ]),
            name: row.title?.isEmpty == false ? row.title! : "Episode \(episodeNumber)",
            overview: row.synopsis,
            stillPath: nil,
            stillURL: row.stillURL ?? row.thumbnailURL,
            episodeNumber: episodeNumber,
            seasonNumber: seasonNumber,
            airDate: row.airDate,
            runtime: row.runtimeMinutes,
            voteAverage: 0,
            voteCount: 0
        )
    }

    private func tmdbEpisode(from aniEpisode: AniListEpisode) -> TMDBEpisode {
        TMDBEpisode(
            id: RemoteMediaNumericBoundary.syntheticIdentifier([
                (searchResult.id, 1_000_000),
                (aniEpisode.seasonNumber, 10_000),
                (aniEpisode.number, 1)
            ]),
            name: aniEpisode.title,
            overview: aniEpisode.description,
            stillPath: aniEpisode.stillPath,
            episodeNumber: aniEpisode.number,
            seasonNumber: aniEpisode.seasonNumber,
            airDate: aniEpisode.airDate,
            runtime: aniEpisode.runtime,
            voteAverage: 0,
            voteCount: 0
        )
    }

    private func episodeSort(_ lhs: AniListEpisode, _ rhs: AniListEpisode) -> Bool {
        if lhs.seasonNumber == rhs.seasonNumber {
            return lhs.number < rhs.number
        }
        return lhs.seasonNumber < rhs.seasonNumber
    }

#if !os(tvOS)
    private func downloadedItem(for episode: TMDBEpisode) -> DownloadItem? {
        let context = selectedSpecialEpisodeContext?.playbackContext(for: episode)
            ?? playbackContextForSearchSheet(episode)
        return downloadManager.completedEpisodeDownloadItem(
            tmdbId: searchResult.id,
            seasonNumber: episode.seasonNumber,
            episodeNumber: episode.episodeNumber,
            playbackContext: context
        )
    }

    private func latestDownloadedItemForShow() -> DownloadItem? {

        guard !isAnimeShow else { return nil }
        return downloadManager.completedDownloads
            .filter { !$0.isMovie && $0.tmdbId == searchResult.id && downloadManager.localFileURL(for: $0) != nil }
            .sorted {
                let lhsDate = $0.dateCompleted ?? $0.dateAdded
                let rhsDate = $1.dateCompleted ?? $1.dateAdded
                return lhsDate > rhsDate
            }
            .first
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

        guard let originatingPresenter = presenter ?? EclipsePresentation.current() else {
            Logger.shared.log("Downloaded playback has no presenter", type: "Player")
            return
        }
        let subtitles = downloadManager.localSubtitleURL(for: item).map { [$0.absoluteString] } ?? []
        let effectiveContext = canonicalPlaybackContext ?? item.episodePlaybackContext
        guard let effectiveMediaInfo = DownloadedAnimeUnitPlaybackPolicy.mediaInfo(for: item, context: effectiveContext) else { return }
        let nextEpisodeRequest: ((_ seasonNumber: Int, _ episodeNumber: Int) -> Void)? = item.isMovie ? nil : { [weak originatingPresenter] seasonNumber, episodeNumber in
            guard let originatingPresenter else { return }
            let nextContext = downloadedPlaybackContext(
                currentContext: effectiveContext,
                isAnime: item.isAnime || effectiveContext?.hasAnimeMediaId == true,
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
            isAnimation: detailGenres.contains { $0.id == 16 },
            originalTMDBSeasonNumber: effectiveContext?.resolvedTMDBSeasonNumber,
            originalTMDBEpisodeNumber: effectiveContext?.resolvedTMDBEpisodeNumber,
            onRequestNextEpisode: nextEpisodeRequest,
            localNextEpisodeFallback: PlaybackEpisodeCoordinate(
                seasonNumber: localNextEpisode?.episodePlaybackContext?.localSeasonNumber ?? localNextEpisode?.seasonNumber,
                episodeNumber: localNextEpisode?.episodePlaybackContext?.localEpisodeNumber ?? localNextEpisode?.episodeNumber
            )
        )
        PlaybackCoordinator.shared.present(request, from: originatingPresenter)
    }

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
        let isAnimeRequest = currentItem?.isAnime == true
            || currentContext?.hasAnimeMediaId == true
        let requestedContext = downloadedPlaybackContext(
            currentContext: currentContext,
            isAnime: isAnimeRequest,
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
        isAnime: Bool,
        requestedSeasonNumber: Int,
        requestedEpisodeNumber: Int
    ) -> EpisodePlaybackContext? {
        if let currentContext,
           currentContext.localSeasonNumber == requestedSeasonNumber {
            return currentContext.forEpisodeNumber(requestedEpisodeNumber)
        }
        guard isAnime else { return nil }
        let placeholder = TMDBEpisode(
            id: RemoteMediaNumericBoundary.syntheticIdentifier([
                (searchResult.id, 1_000_000),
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
        return playbackContextForSearchSheet(placeholder)
    }

    private func downloadInServices() {
        if !searchResult.isMovie {
            if selectedEpisodeForSearch != nil {
            } else if let seasonDetail = seasonDetail, !seasonDetail.episodes.isEmpty {
                selectedEpisodeForSearch = seasonDetail.episodes.first
            } else {
                selectedEpisodeForSearch = nil
            }
        } else {
            selectedEpisodeForSearch = nil
        }

        showingDownloadSheet = true
    }

    private var isCurrentlyDownloading: Bool {
        if searchResult.isMovie {
            return DownloadManager.shared.isDownloading(tmdbId: searchResult.id, isMovie: true)
        } else if let ep = selectedEpisodeForSearch {
            let context = selectedSpecialEpisodeContext?.playbackContext(for: ep)
                ?? playbackContextForSearchSheet(ep)
            return DownloadManager.shared.activeEpisodeDownloadItem(
                tmdbId: searchResult.id,
                seasonNumber: ep.seasonNumber,
                episodeNumber: ep.episodeNumber,
                playbackContext: context
            ) != nil
        }
        return false
    }

    private var isAlreadyDownloaded: Bool {
        if searchResult.isMovie {
            return DownloadManager.shared.isDownloaded(tmdbId: searchResult.id, isMovie: true)
        } else if let ep = selectedEpisodeForSearch {
            return downloadedItem(for: ep) != nil
        }
        return false
    }

    private var downloadButtonIcon: String {
        if isAlreadyDownloaded {
            return "checkmark.circle.fill"
        } else if isCurrentlyDownloading {
            return "arrow.down.circle"
        }
        return "arrow.down.circle"
    }

    private var downloadButtonColor: Color {
        if isAlreadyDownloaded {
            return .green
        } else if isCurrentlyDownloading {
            return .blue
        }
        return .white
    }

    private var downloadButtonTint: Color? {
        if isAlreadyDownloaded {
            return Color.green.opacity(0.2)
        } else if isCurrentlyDownloading {
            return Color.blue.opacity(0.2)
        }
        return nil
    }
#endif

    private func startTraktFeatureLoad() {
        traktFeatureLoadTask?.cancel()
        guard !searchResult.isAnime, !searchResult.isDatabaseOwnedEpisodicMedia else {
            traktComments = []
            traktRating = nil
            isLoadingTraktComments = false
            traktFeatureLoadTask = nil
            return
        }

        let shouldLoadComments = trackerManager.trackerState.traktCommentsEnabled
            && MediaDetailElement.isVisible(
                .traktComments,
                hiddenRawValue: mediaDetailHiddenElements,
                legacyShowCastSection: legacyShowCastSection
            )

        guard shouldLoadComments || traktRating == nil else {
            traktComments = []
            isLoadingTraktComments = false
            return
        }

        isLoadingTraktComments = shouldLoadComments && traktComments.isEmpty

        let tmdbId = searchResult.id
        let isMovie = searchResult.isMovie
        traktFeatureLoadTask = Task {
            async let loadedComments: [TraktCommentReview] = shouldLoadComments
                ? TrackerManager.shared.fetchTraktComments(tmdbId: tmdbId, isMovie: isMovie)
                : []
            async let loadedRating: TraktMediaRating? = TrackerManager.shared.fetchTraktRating(tmdbId: tmdbId, isMovie: isMovie)

            guard !Task.isCancelled else { return }
            let comments = await loadedComments
            let rating = await loadedRating
            await MainActor.run {
                self.traktComments = comments
                self.traktRating = rating
                self.isLoadingTraktComments = false
                self.refreshDetailContentLayout(reason: "trakt-features")
            }
        }
    }

    private func startExperimentalExtrasLoadIfNeeded() {
        experimentalExtrasLoadTask?.cancel()
        // Database-owned anime remains exclusively database-backed. TV shows,
        // however, still use their exact linked TMDB identity for promotional
        // stills and trailers; their provider/database row ID must never be sent
        // to TMDB as though it were a TV ID.
        guard !searchResult.isAnime else {
            // Anime stills and trailers were decoded from the AniList/database
            // detail payload. Do not clear them when the TV/TMDB extras hook runs.
            isLoadingExperimentalExtras = false
            experimentalExtrasLoadTask = nil
            return
        }
        let isAnimeRoute = searchResult.isProviderOwnedAnime
            || searchResult.isAnimeHint == true
            || searchResult.animeIdentitySeed != nil
            || isAnimeShow
        guard !isAnimeRoute else {
            isLoadingExperimentalExtras = false
            experimentalExtrasLoadTask = nil
            return
        }

        // Catalogue-backed TV trailers are part of the server-owned detail
        // contract, not the experimental TMDB extras path. Keep the existing
        // feature gate for ordinary TMDB titles, but do not suppress trailers
        // for a database TV row when the user has enabled the section.
        guard ExperimentalFeatureState.isEnabledAtLaunch || searchResult.isDatabaseOwnedEpisodicMedia else {
            detailStills = []
            detailTrailers = []
            isLoadingExperimentalExtras = false
            return
        }

        let shouldLoadExtras = visibleMediaDetailElements.contains(.stills) || visibleMediaDetailElements.contains(.trailers)
        guard shouldLoadExtras else {
            detailStills = []
            detailTrailers = []
            isLoadingExperimentalExtras = false
            return
        }

        let routeIdentity = searchResult.stableIdentity
        let isMovie = searchResult.isMovie
        let resolvedTMDBID = isMovie
            ? searchResult.id
            : (searchResult.isDatabaseOwnedEpisodicMedia
                ? (databaseCatalogueDetail?.catalogueTMDBID ?? searchResult.catalogueTMDBID)
                : searchResult.id)
        guard let tmdbId = resolvedTMDBID, tmdbId > 0, tmdbId <= Int(Int32.max) else {
            detailStills = []
            detailTrailers = []
            isLoadingExperimentalExtras = false
            Logger.shared.log(
                "MediaDetailExtras: skipped TMDB stills/trailers because no exact TMDB identity is attached to database TV row \(searchResult.databaseId ?? "unknown").",
                type: "Catalog"
            )
            return
        }
        isLoadingExperimentalExtras = detailStills.isEmpty && detailTrailers.isEmpty

        experimentalExtrasLoadTask = Task(priority: .userInitiated) {
            func loadStills() async {
                let images: TMDBImagesResponse?
                if isMovie {
                    images = try? await tmdbService.getMovieImages(id: tmdbId, preferredLanguage: selectedLanguage)
                } else {
                    images = try? await tmdbService.getTVShowImages(id: tmdbId, preferredLanguage: selectedLanguage)
                }

                let tmdbStills = (images?.backdrops ?? [])
                    .sorted {
                        let lhsPixels = Double(max(0, $0.width)) * Double(max(0, $0.height))
                        let rhsPixels = Double(max(0, $1.width)) * Double(max(0, $1.height))
                        if lhsPixels != rhsPixels { return lhsPixels > rhsPixels }
                        let lhsVotes = $0.voteCount ?? 0
                        let rhsVotes = $1.voteCount ?? 0
                        if lhsVotes != rhsVotes { return lhsVotes > rhsVotes }
                        return ($0.voteAverage ?? 0) > ($1.voteAverage ?? 0)
                    }
                let databaseStills = isMovie ? [] : self.databaseSavedStills(
                    from: self.databaseCatalogueDetail ?? self.searchResult,
                    episodes: self.databaseCatalogueDetail?.catalogueEpisodes ?? self.searchResult.catalogueEpisodes ?? []
                )
                var seenStillURLs = Set<String>()
                let stills = (databaseStills + tmdbStills).filter { image in
                    seenStillURLs.insert(image.fullURL).inserted
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard !Task.isCancelled,
                          self.searchResult.stableIdentity == routeIdentity,
                          self.searchResult.isMovie == isMovie else { return }
                    self.detailStills = stills
                    self.refreshDetailContentLayout(reason: "experimental-stills")
                }
            }

            func loadTrailers() async {
                let videos: [TMDBVideo]?
                if isMovie {
                    videos = try? await tmdbService.getMovieVideos(id: tmdbId)
                } else {
                    videos = try? await tmdbService.getTVShowVideos(id: tmdbId)
                }
                let databaseTrailers = isMovie ? [] : self.databaseSavedTrailers(
                    from: self.databaseCatalogueDetail ?? self.searchResult
                )
                var seenTrailerKeys = Set<String>()
                let trailers = (databaseTrailers + (videos ?? []).filter {
                    $0.isTrailerLike && $0.playbackURL != nil
                }).filter { video in
                    seenTrailerKeys.insert(video.key).inserted
                }

                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard !Task.isCancelled,
                          self.searchResult.stableIdentity == routeIdentity,
                          self.searchResult.isMovie == isMovie else { return }
                    self.detailTrailers = trailers
                    self.refreshDetailContentLayout(reason: "experimental-trailers")
                }
            }

            async let stillsLoad: Void = loadStills()
            async let trailersLoad: Void = loadTrailers()
            await stillsLoad
            await trailersLoad

            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled,
                      self.searchResult.stableIdentity == routeIdentity,
                      self.searchResult.isMovie == isMovie else { return }
                self.isLoadingExperimentalExtras = false
                self.experimentalExtrasLoadTask = nil
                self.refreshDetailContentLayout(reason: "experimental-extras")
            }
        }
    }

    private func startSimilarTitlesLoadIfNeeded() {
        similarTitlesLoadTask?.cancel()
        guard !searchResult.isDatabaseOwnedEpisodicMedia, !searchResult.isProviderOwnedAnime else {
            similarTitles = []
            isLoadingSimilarTitles = false
            similarTitlesLoadFailed = false
            similarTitlesLoadTask = nil
            return
        }

        let similarElementVisible = mediaDetailSimilarTitlesEnabled && MediaDetailElement.isVisible(
            .similarTitles,
            hiddenRawValue: mediaDetailHiddenElements,
            legacyShowCastSection: legacyShowCastSection
        )

        guard similarElementVisible else {
            similarTitles = []
            isLoadingSimilarTitles = false
            similarTitlesLoadFailed = false
            similarTitlesLoadTask = nil
            return
        }

        let tmdbId = searchResult.id
        let isMovie = searchResult.isMovie
        isLoadingSimilarTitles = similarTitles.isEmpty
        similarTitlesLoadFailed = false

        similarTitlesLoadTask = Task {
            let loadedResults: [TMDBSearchResult]?
            if isMovie {
                loadedResults = (try? await tmdbService.getMovieRecommendations(id: tmdbId))?.map(\.asSearchResult)
            } else {
                loadedResults = (try? await tmdbService.getTVRecommendations(id: tmdbId))?.map(\.asSearchResult)
            }

            let filteredResults = await Self.filteredSimilarTitles(
                loadedResults ?? [],
                currentId: tmdbId,
                isMovie: isMovie
            )

            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled, self.searchResult.id == tmdbId, self.searchResult.isMovie == isMovie else { return }
                self.similarTitles = filteredResults
                self.similarTitlesLoadFailed = loadedResults == nil
                self.isLoadingSimilarTitles = false
                self.similarTitlesLoadTask = nil
                self.refreshDetailContentLayout(reason: "similar-titles")
            }
        }
    }

    private static func filteredSimilarTitles(
        _ results: [TMDBSearchResult],
        currentId: Int,
        isMovie: Bool
    ) async -> [TMDBSearchResult] {
        var seen = Set<String>()
        var candidates: [TMDBSearchResult] = []

        for result in results {
            guard result.id != currentId,
                  result.isMovie == isMovie,
                  result.adult != true,
                  seen.insert(result.stableIdentity).inserted else {
                continue
            }
            candidates.append(result)

            if candidates.count >= 40 { break }
        }

        // Similar-title candidates are already sourced from the server-backed TMDB service.
        // Do not run local catalogue eligibility or metadata-provider checks here.
        return Array(candidates.prefix(15))
    }

    private struct ResolvedAnimeDetailMetadata {
        let anime: AniListAnimeWithSeasons?
        let rating: AnimeMetadataRating?
        let specialEntries: [AniListSpecialSearchEntry]
        let shouldLoadSpecialsAfterReveal: Bool
        let initialSeasonNumber: Int?
        let initialSeasonDetail: TMDBSeasonDetail?
        let initialEpisodeNumber: Int?
        let initialSpecialID: Int?
        let initialRouteNotice: String?

        let needsBackgroundRevalidation: Bool
    }

    private func prefetchExactAnimeSnapshotIfNeeded(knownTMDBShowDetail: TMDBTVShowWithSeasons) async -> Bool {
        // Verified anime identity, seasons and episodes belong to the Anime and Series database.
        // Never call AniList GraphQL for database-owned catalogue rows.
        guard !searchResult.isMovie, !(searchResult.isDatabaseOwnedEpisodicMedia && searchResult.isAnime) else { return false }
        let catalogSeedID = searchResult.animeIdentitySeed?.anilistId
        let seedID = exactAnimeNavigationSeedAniListId ?? catalogSeedID
        if seedID == nil {
            let asianCountries: Set<String> = ["JP", "CN", "KR", "TW"]
            let asianLanguages: Set<String> = ["ja", "zh", "ko"]
            let looksLikeAnimeCard = searchResult.isAnimeHint == true
                || (searchResult.genreIds?.contains(16) == true
                    && (
                    searchResult.originCountry?.contains(where: asianCountries.contains) == true
                        || searchResult.originalLanguage.map(asianLanguages.contains) == true
                    ))
            guard looksLikeAnimeCard else { return false }
        }

        let allowStaleSnapshot = initialNotificationSelection == nil
        return await AniListService.shared.prefetchAnimeDetailSnapshot(
            tmdbShowId: searchResult.id,
            seedAniListId: seedID,
            seedMALId: searchResult.animeIdentitySeed?.malId,
            allowStaleSnapshot: allowStaleSnapshot,
            knownTMDBShowDetail: knownTMDBShowDetail
        )
    }

    private func resolveRequiredAnimeSpecials(
        for detail: TMDBTVShowWithSeasons,
        animeData: AniListAnimeWithSeasons,
        requiredSpecialAniListIDs: [Int]
    ) async throws -> [AniListSpecialSearchEntry] {
        if animeData.id < 0 {
            guard let rootMALID = RemoteMediaNumericBoundary.positiveIdentifier(animeData.malId)
                ?? RemoteMediaNumericBoundary.positiveMagnitude(animeData.id) else {
                return []
            }
            return try await AniListService.shared.fetchRequiredMALSpecialSearchEntries(
                tmdbShowId: detail.id,
                rootMalId: rootMALID,
                fallbackPosterURL: detail.fullPosterURL
            )
        }
        return try await AniListService.shared.fetchRequiredSpecialSearchEntries(
            tmdbShowId: detail.id,
            fallbackPosterURL: detail.fullPosterURL,
            baseAniListIds: animeData.seasons.map(\.anilistId),
            requiredSpecialAniListIds: requiredSpecialAniListIDs,
            tmdbService: tmdbService
        )
    }

    private func prepareInitialAnimeSeasonDetail(
        show: TMDBTVShowWithSeasons,
        animeData: AniListAnimeWithSeasons,
        localSeasonNumber: Int?,
        targetEpisodeNumber: Int?
    ) async throws -> TMDBSeasonDetail? {
        guard let localSeasonNumber,
              let animeSeason = animeData.seasons.first(where: { $0.seasonNumber == localSeasonNumber }) else {
            return nil
        }
        let projectedSeason = TMDBSeason(
            id: RemoteMediaNumericBoundary.syntheticIdentifier([
                (show.id, 1_000),
                (animeSeason.seasonNumber, 1)
            ]),
            name: animeSeason.title,
            overview: "",
            posterPath: animeSeason.posterUrl ?? show.posterPath,
            seasonNumber: animeSeason.seasonNumber,
            episodeCount: animeSeason.episodes.count,
            airDate: nil
        )

        if animeSeason.seasonNumber == animeData.seasons.first?.seasonNumber {
            let episodes = animeSeason.episodes.sorted(by: episodeSort).map { tmdbEpisode(from: $0) }
            var detail = TMDBSeasonDetail(
                id: projectedSeason.id,
                name: projectedSeason.name,
                overview: projectedSeason.overview ?? "",
                posterPath: projectedSeason.posterPath,
                seasonNumber: projectedSeason.seasonNumber,
                airDate: projectedSeason.airDate,
                episodes: episodes
            )

            if let targetEpisodeNumber,
               let targetIndex = animeSeason.episodes.firstIndex(where: { $0.number == targetEpisodeNumber }),
               animeSeason.episodes[targetIndex].airDate == nil {
                let pageSize = 100
                let pageStart = (targetIndex / pageSize) * pageSize
                let pageEnd = min(pageStart + pageSize, animeSeason.episodes.count)
                let hydratedPage = try await AniListService.shared.hydrateAnimeSeasonDetail(
                    tmdbShowId: show.id,
                    season: projectedSeason,
                    episodes: Array(animeSeason.episodes[pageStart..<pageEnd]),
                    tmdbService: tmdbService
                )
                let replacements = Dictionary(
                    hydratedPage.episodes.map { ($0.episodeNumber, $0) },
                    uniquingKeysWith: { existing, _ in existing }
                )
                detail = TMDBSeasonDetail(
                    id: detail.id,
                    name: detail.name,
                    overview: detail.overview,
                    posterPath: detail.posterPath,
                    seasonNumber: detail.seasonNumber,
                    airDate: detail.airDate,
                    episodes: detail.episodes.map { replacements[$0.episodeNumber] ?? $0 }
                )
            }
            return detail
        }

        return try await AniListService.shared.hydrateAnimeSeasonDetail(
            tmdbShowId: show.id,
            season: projectedSeason,
            episodes: animeSeason.episodes,
            tmdbService: tmdbService
        )
    }

    private func resolveAnimeDetailMetadata(
        for detail: TMDBTVShowWithSeasons,
        detectedAsAnime: Bool,
        performanceModeEnabled: Bool,
        skipAniListTraversal: Bool,
        prefetchedSeedHasRegularMapping: Bool,
        allowStaleRevalidation: Bool = false
    ) async throws -> ResolvedAnimeDetailMetadata {
        guard detectedAsAnime else {
            Logger.shared.log("MediaDetailView: Skipping AniList fetch - not detected as anime", type: "AniList")
            return ResolvedAnimeDetailMetadata(
                anime: nil,
                rating: nil,
                specialEntries: [],
                shouldLoadSpecialsAfterReveal: false,
                initialSeasonNumber: nil,
                initialSeasonDetail: nil,
                initialEpisodeNumber: nil,
                initialSpecialID: nil,
                initialRouteNotice: nil,
                needsBackgroundRevalidation: false
            )
        }


        if searchResult.isAnime {
            // The server catalogue is the source of truth for this anime's
            // season graph, episodes and artwork. Do not query AniList or TMDB
            // to reconstruct the same data; project the database rows directly.
            let catalogueRows = databaseCatalogueDetail?.catalogueEpisodes
                ?? searchResult.catalogueEpisodes
                ?? []
            let orderedSeasons = detail.seasons
                .filter { $0.seasonNumber > 0 }
                .sorted { $0.seasonNumber < $1.seasonNumber }
            let projectedSeasons: [AniListSeasonWithPoster] = orderedSeasons.map { season in
                let rows = catalogueRows
                    .filter { $0.seasonNumber == season.seasonNumber }
                    .sorted { ($0.episodeNumber ?? 0) < ($1.episodeNumber ?? 0) }
                let episodes = rows.compactMap { row -> AniListEpisode? in
                    guard let number = row.episodeNumber, number > 0 else { return nil }
                    return AniListEpisode(
                        number: number,
                        title: row.title?.isEmpty == false ? row.title! : "Episode \(number)",
                        description: row.synopsis,
                        seasonNumber: season.seasonNumber,
                        stillPath: row.stillURL ?? row.thumbnailURL,
                        airDate: row.airDate,
                        runtime: row.runtimeMinutes,
                        tmdbSeasonNumber: season.seasonNumber,
                        tmdbEpisodeNumber: number
                    )
                }
                return AniListSeasonWithPoster(
                    seasonNumber: season.seasonNumber,
                    anilistId: -(season.id > 0 ? season.id : season.seasonNumber),
                    canonicalAniListId: nil,
                    malId: nil,
                    kitsuId: nil,
                    title: season.name,
                    englishTitle: season.name,
                    romajiTitle: nil,
                    nativeTitle: nil,
                    episodes: episodes,
                    posterUrl: season.posterURL
                )
            }
            let totalEpisodes = projectedSeasons.reduce(0) { $0 + $1.episodes.count }
            let animeData = AniListAnimeWithSeasons(
                id: -(searchResult.id > 0 ? searchResult.id : 1),
                malId: searchResult.animeIdentitySeed?.malId,
                title: detail.name,
                genres: searchResult.genreNames,
                seasons: projectedSeasons,
                totalEpisodes: totalEpisodes,
                status: "UNKNOWN",
                rating: nil
            )
            let requestedSeasonNumber = initialNotificationSelection?.seasonNumber
            let initialSeasonNumber = requestedSeasonNumber.flatMap { requested in
                projectedSeasons.first(where: { $0.seasonNumber == requested })?.seasonNumber
            } ?? projectedSeasons.first?.seasonNumber
            let initialEpisodeNumber = initialNotificationSelection?.episodeNumber
            let selectedSeason = detail.seasons.first {
                $0.seasonNumber == initialSeasonNumber
            }
            let selectedRows = catalogueRows
                .filter { $0.seasonNumber == initialSeasonNumber }
                .sorted { ($0.episodeNumber ?? 0) < ($1.episodeNumber ?? 0) }
            let initialSeasonDetail = selectedSeason.map { season in
                TMDBSeasonDetail(
                    id: season.id,
                    name: season.name,
                    overview: season.overview ?? "",
                    posterPath: season.posterPath,
                    posterURL: season.posterURL,
                    heroURL: season.heroURL,
                    seasonNumber: season.seasonNumber,
                    airDate: season.airDate,
                    episodes: selectedRows.compactMap(tmdbEpisode(from:))
                )
            }
            let episodeExists = initialEpisodeNumber.map { target in
                initialSeasonDetail?.episodes.contains(where: { $0.episodeNumber == target }) == true
            } ?? true
            let routeNotice = initialEpisodeNumber != nil && !episodeExists
                ? "The database has not listed that episode in this season yet."
                : nil
            Logger.shared.log(
                "MediaDetailView: Loaded database-owned anime detail for \(detail.name): \(projectedSeasons.count) seasons, \(totalEpisodes) episodes; AniList skipped",
                type: "Anime"
            )
            return ResolvedAnimeDetailMetadata(
                anime: animeData,
                rating: nil,
                specialEntries: [],
                shouldLoadSpecialsAfterReveal: false,
                initialSeasonNumber: initialSeasonNumber,
                initialSeasonDetail: initialSeasonDetail,
                initialEpisodeNumber: initialEpisodeNumber,
                initialSpecialID: nil,
                initialRouteNotice: routeNotice,
                needsBackgroundRevalidation: false
            )
        }

        if skipAniListTraversal {
            Logger.shared.log(
                "MediaDetailView: Skipping AniList traversal for \(detail.name) because detail traversal performance mode is enabled",
                type: "AniList"
            )

            let rating = detail.voteAverage > 0
                ? AnimeMetadataRating(value: detail.voteAverage, source: .tmdb)
                : nil
            return ResolvedAnimeDetailMetadata(
                anime: nil,
                rating: rating,
                specialEntries: [],
                shouldLoadSpecialsAfterReveal: false,
                initialSeasonNumber: nil,
                initialSeasonDetail: nil,
                initialEpisodeNumber: nil,
                initialSpecialID: nil,
                initialRouteNotice: nil,
                needsBackgroundRevalidation: false
            )
        }

        let animeData: AniListAnimeWithSeasons
        var animeDataNeedsRevalidation = false
        do {
            try Task.checkCancellation()
            Logger.shared.log(
                "MediaDetailView: Starting AniMap-backed anime detail fetch for \(detail.name) (tmdbId=\(detail.id)) performanceMode=\(performanceModeEnabled)",
                type: "AniList"
            )
            let navigationSeed = exactAnimeNavigationSeedAniListId
                ?? searchResult.animeIdentitySeed?.anilistId
            let detailSeedAniListID = navigationSeed.flatMap { seed in
                seed < 0 || prefetchedSeedHasRegularMapping || searchResult.isProviderOwnedAnime ? seed : nil
            }

            if let fresh = await AniListService.shared.cachedAnimeDetailsForImmediateReveal(
                title: detail.name,
                tmdbShowId: detail.id,
                seedAniListId: detailSeedAniListID,
                seedMALId: searchResult.animeIdentitySeed?.malId
            ) {
                animeData = fresh
            } else if allowStaleRevalidation,

                      let stale = await AniListService.shared.staleAnimeDetailsForRevalidation(
                          title: detail.name,
                          tmdbShowId: detail.id,
                          seedAniListId: navigationSeed,
                          seedMALId: searchResult.animeIdentitySeed?.malId
                      ) {
                Logger.shared.log(
                    "MediaDetailView: revealing stale anime graph for tmdbId=\(detail.id); background revalidation will follow",
                    type: "AniList"
                )
                animeData = stale
                animeDataNeedsRevalidation = true
            } else {
                animeData = try await AniListService.shared.fetchAnimeDetailsWithEpisodes(
                    title: detail.name,
                    tmdbShowId: detail.id,
                    tmdbService: tmdbService,
                    tmdbShowPoster: detail.fullPosterURL,
                    token: nil,
                    seedAniListId: detailSeedAniListID,
                    seedMALId: searchResult.animeIdentitySeed?.malId,
                    hydrationPolicy: .initiallyVisible,
                    knownTMDBShowDetail: detail
                )
            }
            try Task.checkCancellation()
            Logger.shared.log(
                "MediaDetailView: Fetched AniList hybrid data for \(detail.name) with \(animeData.seasons.count) seasons, \(animeData.totalEpisodes) total episodes",
                type: "AniList"
            )

            let seasonMappings = animeData.seasons.map {
                (
                    seasonNumber: $0.seasonNumber,
                    anilistId: $0.canonicalAniListId ?? $0.anilistId
                )
            }
            TrackerManager.shared.registerAniListAnimeData(tmdbId: detail.id, seasons: seasonMappings)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            Logger.shared.log(
                "MediaDetailView: FAILED AniList fetch for \(detail.name): \(error.localizedDescription)",
                type: "Error"
            )
            throw error
        }

        try Task.checkCancellation()
        let regularProviderAliases = Self.animeProviderAliasMap(
            seasons: animeData.seasons
        )
        func regularProviderIDsMatch(_ lhs: Int, _ rhs: Int) -> Bool {
            Self.animeProviderIDsMatch(
                lhs,
                rhs,
                aliases: regularProviderAliases
            )
        }
        let notificationMappedSeason: AniListSeasonWithPoster? = initialNotificationSelection.flatMap { selection in
            guard selection.source == .anime,
                  let sourceMediaID = selection.sourceMediaID else { return nil }
            return animeData.seasons.first {
                regularProviderIDsMatch($0.anilistId, sourceMediaID)
            }
        }
        let notificationSpecialID: Int? = initialNotificationSelection.flatMap { selection in
            if selection.source == .anime, let sourceMediaID = selection.sourceMediaID {

                return notificationMappedSeason == nil ? sourceMediaID : nil
            }
            return selection.isAnimeSpecial ? selection.sourceMediaID : nil
        }


        let catalogSeedID = searchResult.animeIdentitySeed?.anilistId
        let catalogMALProviderID = RemoteMediaNumericBoundary.negativeProviderIdentifier(
            searchResult.animeIdentitySeed?.malId
        )
        let catalogProviderID = animeData.id < 0
            ? (catalogMALProviderID ?? catalogSeedID)
            : catalogSeedID
        let catalogRegularSeason = catalogProviderID.flatMap { id in
            animeData.seasons.first {
                regularProviderIDsMatch($0.anilistId, id)
            }
        }
        let catalogSpecialID = catalogRegularSeason == nil ? catalogProviderID : nil
        var initialSpecialID: Int?
        if initialNotificationSelection != nil {
            initialSpecialID = notificationSpecialID
        } else {
            initialSpecialID = catalogSpecialID
        }
        let initialEpisodeNumber = initialNotificationSelection?.episodeNumber

        var requestedSeason: AniListSeasonWithPoster?
        var initialRouteNotice: String?
        if let selection = initialNotificationSelection {
            if let notificationMappedSeason {
                requestedSeason = notificationMappedSeason
            } else if notificationSpecialID == nil {
                if selection.source == .anime, selection.sourceMediaID != nil {
                    initialRouteNotice = "Eclipse opened the show, but this anime target could not be matched safely on this device."
                } else if selection.isAnimeSpecial {
                    initialRouteNotice = "Eclipse opened the show, but this special could not be matched safely on this device."
                } else if let seasonNumber = selection.seasonNumber {
                    requestedSeason = animeData.seasons.first { $0.seasonNumber == seasonNumber }
                }
            }
            if notificationSpecialID == nil,
               requestedSeason == nil,
               initialRouteNotice == nil {
                if let seasonNumber = selection.seasonNumber {
                requestedSeason = animeData.seasons.first { $0.seasonNumber == seasonNumber }
                }
                if requestedSeason == nil {
                    initialRouteNotice = "Eclipse opened the show, but this anime season could not be matched safely on this device."
                }
            }
        } else if let catalogRegularSeason {
            requestedSeason = catalogRegularSeason
        }

        var initialSeasonNumber: Int? = initialSpecialID == nil
            ? (requestedSeason?.seasonNumber ?? animeData.seasons.first?.seasonNumber)
            : nil
        let initialSeasonNumberForHydration = initialSeasonNumber
        let initialEpisodeNumberForHydration = initialEpisodeNumber

        let requiredSpecialAniListIDs = [initialSpecialID].compactMap { $0 }

        let requiresSpecialsBeforeReveal = initialSpecialID != nil
        async let ratingTask = AniListService.shared.detailReadyAnimeRating(
            tmdbShowDetail: detail,
            animeData: animeData
        )
        async let specialsTask: [AniListSpecialSearchEntry] = {
            guard requiresSpecialsBeforeReveal else { return [] }
            return try await resolveRequiredAnimeSpecials(
                for: detail,
                animeData: animeData,
                requiredSpecialAniListIDs: requiredSpecialAniListIDs
            )
        }()
        async let initialSeasonDetailTask = prepareInitialAnimeSeasonDetail(
            show: detail,
            animeData: animeData,
            localSeasonNumber: initialSeasonNumberForHydration,
            targetEpisodeNumber: initialEpisodeNumberForHydration
        )
        let rating = await ratingTask
        // A MAL special graph is supplemental to the main anime record. MAL
        // can return a partial graph (or fail while hydrating one related
        // special); that must not turn a valid anime detail route into a full
        // page error. Keep the primary anime/season usable and show the normal
        // safe fallback notice when the requested special cannot be resolved.
        let specials: [AniListSpecialSearchEntry]
        do {
            specials = try await specialsTask
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            Logger.shared.log(
                "MediaDetailView: MAL/AniList special graph hydration failed for tmdbId=\(detail.id); retaining primary anime detail: \(error.localizedDescription)",
                type: "AniList"
            )
            specials = []
        }
        var initialSeasonDetail = try await initialSeasonDetailTask
        let providerAliases = Self.animeProviderAliasMap(
            seasons: animeData.seasons,
            specials: specials
        )


        if let requestedSpecialID = initialSpecialID,
           let matchedEntry = specials.first(where: {
               Self.animeProviderIDsMatch(
                   $0.id,
                   requestedSpecialID,
                   aliases: providerAliases
               )
           }) {
            initialSpecialID = matchedEntry.id
        }


        if let requestedSpecialID = initialSpecialID,
           !specials.contains(where: {
               Self.animeProviderIDsMatch(
                   $0.id,
                   requestedSpecialID,
                   aliases: providerAliases
               )
           }) {
            // Do not fail the whole detail page because a special could not
            // be hydrated or safely matched. Fall back to the main anime and
            // retain an explicit notice instead of opening the wrong special.
            initialRouteNotice = "Eclipse opened the anime, but its special could not be loaded. The main anime is shown instead."
            initialSpecialID = nil
            initialSeasonNumber = animeData.seasons.first?.seasonNumber
            initialSeasonDetail = try await prepareInitialAnimeSeasonDetail(
                show: detail,
                animeData: animeData,
                localSeasonNumber: initialSeasonNumber,
                targetEpisodeNumber: nil
            )
        }


        if let selection = initialNotificationSelection,
           let episodeNumber = selection.episodeNumber,
           initialRouteNotice == nil {
            if let initialSpecialID,
               let entry = specials.first(where: { $0.id == initialSpecialID }),
               !(1...max(1, entry.episodeCount)).contains(episodeNumber) {
                initialRouteNotice = "Eclipse opened the correct special, but Episode \(episodeNumber) is not listed yet."
            } else if initialSpecialID == nil,
                      let initialSeasonDetail,
                      !initialSeasonDetail.episodes.contains(where: { $0.episodeNumber == episodeNumber }) {
                initialRouteNotice = "Eclipse opened the correct season, but Episode \(episodeNumber) is not listed yet."
            }
        }
        try Task.checkCancellation()
        return ResolvedAnimeDetailMetadata(
            anime: animeData,
            rating: rating,
            specialEntries: specials,
            shouldLoadSpecialsAfterReveal: !requiresSpecialsBeforeReveal,
            initialSeasonNumber: initialSeasonNumber,
            initialSeasonDetail: initialSeasonDetail,
            initialEpisodeNumber: initialEpisodeNumber,
            initialSpecialID: initialSpecialID,
            initialRouteNotice: initialRouteNotice,
            needsBackgroundRevalidation: animeDataNeedsRevalidation
        )
    }

    private static func animeStructureMateriallyDiffers(
        _ lhs: AniListAnimeWithSeasons,
        _ rhs: AniListAnimeWithSeasons
    ) -> Bool {
        if lhs.id != rhs.id { return true }
        if lhs.malId != rhs.malId { return true }
        if lhs.seasons.count != rhs.seasons.count { return true }
        for (old, new) in zip(lhs.seasons, rhs.seasons) {
            if old.anilistId != new.anilistId
                || old.seasonNumber != new.seasonNumber
                || old.episodes.count != new.episodes.count
                || old.title != new.title {
                return true
            }

            if old.canonicalAniListId != new.canonicalAniListId
                || old.malId != new.malId
                || old.kitsuId != new.kitsuId {
                return true
            }

            for (oldEpisode, newEpisode) in zip(old.episodes, new.episodes) {
                if oldEpisode.number != newEpisode.number
                    || oldEpisode.seasonNumber != newEpisode.seasonNumber
                    || oldEpisode.tmdbSeasonNumber != newEpisode.tmdbSeasonNumber
                    || oldEpisode.tmdbEpisodeNumber != newEpisode.tmdbEpisodeNumber {
                    return true
                }
            }
        }
        return false
    }

    private func startAnimeStructureRevalidation(
        detail: TMDBTVShowWithSeasons,
        staleAnime: AniListAnimeWithSeasons,
        revealedInitialSeasonNumber: Int?,
        revealedInitialSpecialID: Int?,
        prefetchedSeedHasRegularMapping: Bool,
        performanceModeEnabled: Bool,
        detailCacheKey: String
    ) {
        animeStructureRevalidationTask?.cancel()
        animeStructureRevalidationTask = Task {
            let fresh: ResolvedAnimeDetailMetadata
            do {
                fresh = try await resolveAnimeDetailMetadata(
                    for: detail,
                    detectedAsAnime: true,
                    performanceModeEnabled: performanceModeEnabled,
                    skipAniListTraversal: false,
                    prefetchedSeedHasRegularMapping: prefetchedSeedHasRegularMapping,
                    allowStaleRevalidation: false
                )
            } catch {
                if !Task.isCancelled, !(error is CancellationError) {
                    Logger.shared.log(
                        "MediaDetailView: anime structure revalidation failed tmdbId=\(detail.id): \(error.localizedDescription)",
                        type: "AniList"
                    )
                }
                return
            }
            guard !Task.isCancelled, let freshAnime = fresh.anime else { return }
            await MainActor.run {
                guard !Task.isCancelled, self.searchResult.id == detail.id else { return }
                guard Self.animeStructureMateriallyDiffers(staleAnime, freshAnime) else {
                    Logger.shared.log(
                        "MediaDetailView: anime revalidation confirmed revealed graph tmdbId=\(detail.id)",
                        type: "AniList"
                    )
                    return
                }
#if os(tvOS)

                let downloadSheetIsClosed = true
#else
                let downloadSheetIsClosed = !self.showingDownloadSheet
#endif
                let selectionIsUntouched = self.selectedSpecialEpisodeContext == nil
                    && revealedInitialSpecialID == nil
                    && fresh.initialSpecialID == nil
                    && self.selectedSeason?.seasonNumber == revealedInitialSeasonNumber
                    && !self.showingSearchResults
                    && downloadSheetIsClosed
                    && self.specialSearchRequest == nil
                guard selectionIsUntouched else {

                    MediaDetailCacheStore.shared.remove(key: detailCacheKey)
                    Logger.shared.log(
                        "MediaDetailView: anime revalidation deferred, user is interacting tmdbId=\(detail.id)",
                        type: "AniList"
                    )
                    return
                }
                self.applyRevalidatedAnimeStructure(
                    detail: detail,
                    metadata: fresh,
                    detailCacheKey: detailCacheKey
                )
            }
        }
    }

    @MainActor
    private func applyRevalidatedAnimeStructure(
        detail: TMDBTVShowWithSeasons,
        metadata: ResolvedAnimeDetailMetadata,
        detailCacheKey: String
    ) {
        guard self.searchResult.id == detail.id,
              let candidate = metadata.anime,
              let primary = self.animeMetadata else { return }

        // Revalidation may race AniList and MAL again, but the detail page's
        // original winner remains authoritative. Never replace its ID, season
        // graph, episode numbering, or episode list with a later response.
        let sameAniListIdentity = primary.id > 0 && candidate.id == primary.id
        let sameMALIdentity = primary.malId.map { $0 > 0 && candidate.malId == $0 } ?? false
        guard sameAniListIdentity || sameMALIdentity else {
            Logger.shared.log(
                "MediaDetailView: ignored revalidation from a different anime identity tmdbId=\(detail.id)",
                type: "AniList"
            )
            return
        }

        let enriched = primary.enrichingMissingMetadata(from: candidate)
        self.animeMetadata = enriched
        if self.animeRating == nil {
            self.animeRating = metadata.rating ?? enriched.rating
        }

        Logger.shared.log(
            "MediaDetailView: enriched missing anime metadata without changing primary provider structure tmdbId=\(detail.id) cacheKey=\(detailCacheKey)",
            type: "AniList"
        )
    }

    private func formattedTraktDate(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = fractional.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
        guard let date else { return nil }

        let formatter = AppCalendar.dateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    private var shouldAnalyzeAlternatePoster: Bool {
#if os(iOS)
        false
#else
        false
#endif
    }

    @MainActor
    private func cancelOptionalPresentation() {
        optionalPresentationGeneration = UUID()
        optionalPresentationTask?.cancel()
        optionalPresentationTask = nil
    }

    @MainActor
    private func cacheOptionalPresentation(key: String) {
        guard optionalPresentationCacheWritable else { return }
        MediaDetailCacheStore.shared.updateOptionalPresentation(
            key: key,
            romajiTitle: romajiTitle,
            logoURL: logoURL,
            alternatePosterURL: alternatePosterURL,
            castMembers: castMembers,
            isComplete: optionalPresentationIsComplete,
            alternatePosterWasResolved: alternatePosterWasResolved
        )
    }

    @MainActor
    private func resumeOptionalPresentationIfNeeded() {
        if searchResult.isDatabaseOwnedEpisodicMedia {
            // Database-owned titles must use the transparent logo returned by
            // the catalogue API. Do not clear it or start a TMDB/AniList logo
            // lookup using a provider-specific numeric identifier.
            logoURL = searchResult.isAnime
                ? (databaseCatalogueDetail?.animeLogoURL
                    ?? searchResult.animeLogoURL
                    ?? databaseCatalogueDetail?.titleLogoURL
                    ?? searchResult.titleLogoURL)
                : (databaseCatalogueDetail?.titleLogoURL
                    ?? searchResult.titleLogoURL)
            titleArtworkLookupComplete = true
            optionalPresentationIsComplete = true
            return
        }
        guard hasLoadedContent, !isLoading, isDetailVisible, errorMessage == nil,
              detailLoadedLanguage == selectedLanguage,
              detailLoadedIdentity == searchResult.stableIdentity,
              searchResult.isMovie ? movieDetail?.id == searchResult.id : tvShowDetail?.id == searchResult.id,
              optionalPresentationTask == nil,
              !optionalPresentationIsComplete else { return }

        if searchResult.isAnime {
            // Anime uses AniList/MAL metadata and artwork;
            // querying TMDB credits/logos with its numeric provider ID causes 404s.
            logoURL = nil
            titleArtworkLookupComplete = true
            optionalPresentationIsComplete = true
            return
        }

        let generation = UUID()
        optionalPresentationGeneration = generation
        let identity = searchResult.stableIdentity
        let language = selectedLanguage
        let id = searchResult.id
        let isMovie = searchResult.isMovie
        let cacheKey = detailCacheKeyForCurrentRoute()
        let startedAt = ProcessInfo.processInfo.systemUptime
        optionalPresentationTask = Task { @MainActor in
            defer {
                if optionalPresentationGeneration == generation { optionalPresentationTask = nil }
            }

            // Enrich artwork after first paint. Always request English TMDB image
            // assets regardless of the UI language: TMDB otherwise omits English
            // logos for some non-English catalogue locales.
            async let romajiResult = tmdbService.getRomajiTitle(for: isMovie ? "movie" : "tv", id: id)
            async let creditsResult: TMDBCreditsResponse? = try? loadOptionalPresentationCredits(id: id, isMovie: isMovie)
            async let titleImagesResult: TMDBImagesResponse? = try? loadOptionalTitleArtworkImages(id: id, isMovie: isMovie, language: "en")
            async let spanishTitleImagesResult: TMDBImagesResponse? = try? loadOptionalTitleArtworkImages(id: id, isMovie: isMovie, language: "es")
            async let fanartLogoResult: String? = FanartTVLogoService.shared.logoURL(
                imdbID: isMovie ? movieDetail?.imdbId : nil,
                tvdbID: isMovie ? nil : tvShowDetail?.externalIds?.tvdbId
            )
            async let preloadedLogoResult: String? = SearchResultTitleLogoCache.shared.logoURL(
                mediaType: isMovie ? "movie" : "tv",
                id: id
            )
            // Browse prefetches the title-logo cache while cards are loading.
            // Publish that cached artwork immediately instead of waiting for the
            // slower credits, romaji, and TMDB image requests to all finish.
            let preloadedLogoURL = await preloadedLogoResult
            guard !Task.isCancelled, isDetailVisible, optionalPresentationGeneration == generation,
                  searchResult.stableIdentity == identity, selectedLanguage == language else { return }
            if let preloadedLogoURL {
                logoURL = preloadedLogoURL
                titleArtworkLookupComplete = true
            }

            let romaji = await romajiResult
            let credits = await creditsResult
            let titleImages = await titleImagesResult
            let spanishTitleImages = await spanishTitleImagesResult
            let fanartLogoURL = await fanartLogoResult
            let rankedLogos = ((titleImages?.logos ?? []) + (spanishTitleImages?.logos ?? [])).sorted { lhs, rhs in
                func languageRank(_ value: String?) -> Int {
                    switch value?.lowercased() {
                    case "en": return 0
                    case "es": return 1
                    case nil, "": return 2
                    default: return 3
                    }
                }
                let leftRank = languageRank(lhs.iso6391)
                let rightRank = languageRank(rhs.iso6391)
                if leftRank != rightRank { return leftRank < rightRank }
                if (lhs.voteCount ?? 0) != (rhs.voteCount ?? 0) {
                    return (lhs.voteCount ?? 0) > (rhs.voteCount ?? 0)
                }
                return (lhs.voteAverage ?? 0) > (rhs.voteAverage ?? 0)
            }
            // Do not use provider logos without a language tag for anime:
            // they can be Japanese/native-script artwork. Across every media
            // type, choose English first, Spanish second, then language-neutral.
            let selectedTMDBLogo = rankedLogos.first(where: { $0.iso6391?.lowercased() == "en" })?.fullURL
                ?? rankedLogos.first(where: { $0.iso6391?.lowercased() == "es" })?.fullURL
                ?? rankedLogos.first(where: { $0.iso6391 == nil || $0.iso6391 == "" })?.fullURL
            let resolvedLogoURL = selectedTMDBLogo ?? fanartLogoURL ?? preloadedLogoURL

            guard !Task.isCancelled, isDetailVisible, optionalPresentationGeneration == generation,
                  searchResult.stableIdentity == identity, selectedLanguage == language else { return }
            romajiTitle = romaji
            logoURL = resolvedLogoURL
            if let credits { castMembers = credits.cast }
            titleArtworkLookupComplete = true
            if let resolvedLogoURL, let url = URL(string: resolvedLogoURL) {
                KingfisherManager.shared.retrieveImage(with: url, options: [.backgroundDecode]) { _ in }
            }
            // A missing logo is not a successful lookup: keep the enrichment
            // retryable so transient provider/API failures do not become a
            // permanent cached "no logo" result.
            optionalPresentationIsComplete = credits != nil
                && (titleImages != nil || spanishTitleImages != nil)
                && resolvedLogoURL != nil
            cacheOptionalPresentation(key: cacheKey)

            let elapsedMs = Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000).rounded())
            Logger.shared.log(
                "MediaDetailTiming: tmdbId=\(id) stage=optional-presentation-ready elapsedMs=\(elapsedMs)",
                type: isAnimeShow ? "AniList" : "TMDB"
            )
        }
    }

    private func prefetchDetailHeroImage() {
        guard let imageURL = detailHeroImageURL,
              let url = URL(string: imageURL) else { return }
        let decodeSize = CGSize(
            width: max(EclipseViewport.bounds.width * EclipseViewport.scale, 1),
            height: max(heroSectionHeight * EclipseViewport.scale, 1)
        )
        KingfisherManager.shared.retrieveImage(
            with: url,
            options: [
                .processor(DownsamplingImageProcessor(size: decodeSize)),
                .scaleFactor(EclipseViewport.scale),
                .backgroundDecode
            ]
        ) { _ in }
    }

    private func loadOptionalPresentationCredits(id: Int, isMovie: Bool) async throws -> TMDBCreditsResponse {
        if isMovie { return try await tmdbService.getMovieCredits(id: id) }
        return try await tmdbService.getTVCredits(id: id)
    }

    private func loadOptionalTitleArtworkImages(id: Int, isMovie: Bool, language: String) async throws -> TMDBImagesResponse {
        if isMovie {
            return try await tmdbService.getMovieImages(id: id, preferredLanguage: language)
        }
        return try await tmdbService.getTVShowImages(id: id, preferredLanguage: language)
    }

    private func loadMediaDetails() {
        resolvedHeroBackdropURL = nil
        databaseCatalogueDetail = nil
        supplementalTMDBCatalogueEpisodes = []
        supplementalTMDBCatalogueSeasons = []
        errorMessage = nil
#if DEBUG
        posterAuditSelectorIsPending = false
        posterAuditCacheHit = false
#endif
        cancelOptionalPresentation()
        optionalPresentationIsComplete = false
        titleArtworkLookupComplete = false
        alternatePosterWasResolved = false
        optionalPresentationCacheWritable = false
        if let existingTask = detailLoadTask {
            existingTask.cancel()
            detailLoadTask = nil
        }
        if let specialsLoadTask {
            specialsLoadTask.cancel()
            self.specialsLoadTask = nil
        }
        if let traktFeatureLoadTask {
            Logger.shared.log("MediaDetail cancelling stale Trakt feature task before reload: id=\(searchResult.id)", type: "Tracker")
            traktFeatureLoadTask.cancel()
            self.traktFeatureLoadTask = nil
        }
        if let experimentalExtrasLoadTask {
            Logger.shared.log("MediaDetail cancelling stale experimental extras task before reload: id=\(searchResult.id)", type: "TMDB")
            experimentalExtrasLoadTask.cancel()
            self.experimentalExtrasLoadTask = nil
        }
        if let similarTitlesLoadTask {
            Logger.shared.log("MediaDetail cancelling stale similar titles task before reload: id=\(searchResult.id)", type: "TMDB")
            similarTitlesLoadTask.cancel()
            self.similarTitlesLoadTask = nil
        }
        if let animeStructureRevalidationTask {
            animeStructureRevalidationTask.cancel()
            self.animeStructureRevalidationTask = nil
        }
        specialsLoadGeneration += 1
        animeGenreLoadTask?.cancel()
        animeGenreLoadTask = nil
        animeGenreLoadID = nil
        animeAniListGenreLabels = []
        animeMALGenreLabels = []
        animeGenreLabels = []
        let catalogSeedID = searchResult.animeIdentitySeed?.anilistId
        let catalogRouteProviderIDs = Set([
            catalogSeedID,
            RemoteMediaNumericBoundary.negativeProviderIdentifier(
                searchResult.animeIdentitySeed?.malId
            )
        ].compactMap { $0 })
        let detailCacheKey = detailCacheKeyForCurrentRoute()
        let routeIdentity = searchResult.stableIdentity
        let detailLanguage = selectedLanguage

        if initialNotificationSelection == nil,
           !searchResult.isDatabaseOwnedEpisodicMedia,
           let cached = MediaDetailCacheStore.shared.get(key: detailCacheKey),
           exactRegularAnimeSeedAniListId.map({ requestedID in
               cached.animeSeasonAniListIds.values.contains { storedID in
                   Self.animeProviderIDsMatch(
                       storedID,
                       requestedID,
                       aliases: cached.animeProviderAliases
                   )
               }
           }) ?? true,
           exactSpecialAnimeSeedAniListId.map({ id in
               cached.animeSpecialEntries.contains(where: {
                   Self.animeProviderIDsMatch(
                       $0.id,
                       id,
                       aliases: cached.animeProviderAliases
                   )
               })
           }) ?? true,
           (catalogRouteProviderIDs.isEmpty || catalogRouteProviderIDs.contains(where: { id in
               cached.animeSeasonAniListIds.values.contains(where: {
                   Self.animeProviderIDsMatch(
                       $0,
                       id,
                       aliases: cached.animeProviderAliases
                   )
               }) || cached.animeSpecialEntries.contains(where: {
                   Self.animeProviderIDsMatch(
                       $0.id,
                       id,
                       aliases: cached.animeProviderAliases
                   )
               })
           })) {
            let shouldResumeAnimeSpecials = cached.isAnimeShow
                && !cached.animeSpecialsAreComplete

            detailLoadTask = Task { @MainActor in
                guard !Task.isCancelled,
                      self.searchResult.stableIdentity == routeIdentity,
                      self.selectedLanguage == detailLanguage else { return }
                self.detailLoadedIdentity = routeIdentity
                self.detailLoadedLanguage = detailLanguage
#if DEBUG
                self.posterAuditCacheHit = true
#endif
                self.movieDetail = cached.movieDetail
                self.tvShowDetail = cached.tvShowDetail
                self.selectedSeason = cached.selectedSeason
                self.seasonDetail = cached.seasonDetail
                self.synopsis = cached.synopsis
                self.romajiTitle = cached.romajiTitle
                // Older cache entries may contain a Japanese logo selected by
                // the previous fallback. Resolve an English-only TMDB logo
                // instead of reusing that unqualified cached artwork.
                self.logoURL = nil
                self.alternatePosterURL = cached.alternatePosterURL
                self.optionalPresentationIsComplete = false
                self.titleArtworkLookupComplete = false
                self.alternatePosterWasResolved = cached.alternatePosterWasResolved
                self.optionalPresentationCacheWritable = true
                self.isAnimeShow = cached.isAnimeShow
                self.animeRating = cached.animeRating
                self.animeMetadata = nil
                self.animeAniListGenreLabels = cached.animeGenres
                self.animeMALGenreLabels = []
                self.animeGenreLabels = cached.animeGenres
                self.animeGenreLoadID = nil
                self.startAnimeMALGenreLoad(malId: self.searchResult.animeIdentitySeed?.malId, routeIdentity: routeIdentity)
                self.anilistEpisodes = cached.anilistEpisodes
                self.animeSeasonTitles = cached.animeSeasonTitles
                self.animeSeasonRomajiTitles = cached.animeSeasonRomajiTitles
                self.animeSeasonAniListIds = cached.animeSeasonAniListIds
                self.animeSeasonKitsuIds = cached.animeSeasonKitsuIds
                self.animeProviderAliases = cached.animeProviderAliases
                self.animeSpecialEntries = cached.animeSpecialEntries
                self.castMembers = cached.castMembers
                if let requestedSpecialID = catalogRouteProviderIDs.first(where: { id in
                    !cached.animeSeasonAniListIds.values.contains(where: {
                        Self.animeProviderIDsMatch(
                            $0,
                            id,
                            aliases: cached.animeProviderAliases
                        )
                    }) && cached.animeSpecialEntries.contains(where: {
                        Self.animeProviderIDsMatch(
                            $0.id,
                            id,
                            aliases: cached.animeProviderAliases
                        )
                    })
                }),
                   let entry = cached.animeSpecialEntries.first(where: {
                       Self.animeProviderIDsMatch(
                           $0.id,
                           requestedSpecialID,
                           aliases: cached.animeProviderAliases
                       )
                   }),
                   let context = SpecialEpisodeListContext(entry: entry, tmdbShowId: searchResult.id) {
                    self.selectedSpecialEpisodeContext = context
                    self.selectedSeason = nil
                    self.seasonDetail = nil
                    self.selectedEpisodeForSearch = context.episodes.first
                } else {
                    self.selectedSpecialEpisodeContext = nil
                    self.selectedEpisodeForSearch = nil
                }
                self.isShowingSearchResultPreview = false
                self.isLoading = false
                self.hasLoadedContent = true
                self.isLoadingAnimeSpecials = shouldResumeAnimeSpecials
                self.startTraktFeatureLoad()
                self.startExperimentalExtrasLoadIfNeeded()
                self.startSimilarTitlesLoadIfNeeded()
                self.resumeOptionalPresentationIfNeeded()
                if shouldResumeAnimeSpecials {
                    Logger.shared.log(
                        "MediaDetailView cache hit has pending specials hydration: tmdbId=\(self.searchResult.id)",
                        type: "AniList"
                    )
                    self.startAnimeSpecialsLoad(
                        tmdbShowId: self.searchResult.id,
                        fallbackPosterURL: cached.tvShowDetail?.fullPosterURL,
                        baseAniListIds: Array(cached.animeSeasonAniListIds.values),
                        detailCacheKey: detailCacheKey
                    )
                }
            }
            return
        }

        isLoading = true
        isShowingSearchResultPreview = true
        synopsis = searchResult.overview ?? ""
#if os(iOS)
        romajiTitle = nil
        logoURL = nil
        castMembers = []
#endif
        seasonDetail = nil
        selectedEpisodeForSearch = nil
        animeRating = nil
        animeMetadata = nil
        animeAniListGenreLabels = []
        animeMALGenreLabels = []
        animeGenreLabels = []
        animeGenreLoadID = nil
        animeGenreLoadTask?.cancel()
        animeGenreLoadTask = nil
        animeSeasonRomajiTitles = [:]
        animeSeasonAniListIds = [:]
        animeSeasonKitsuIds = [:]
        animeProviderAliases = [:]
        animeSpecialEntries = []
        alternatePosterURL = nil
#if os(iOS)
        resumeOptionalPresentationIfNeeded()
#endif
        isLoadingAnimeSpecials = false
        traktComments = []
        traktRating = nil
        detailStills = []
        detailTrailers = []
        similarTitles = []
        similarTitlesLoadFailed = false
        isLoadingTraktComments = false
        isLoadingExperimentalExtras = false
        isLoadingSimilarTitles = false
        selectedSpecialEpisodeContext = nil
        let detailLoadStartedAt = ProcessInfo.processInfo.systemUptime
        titleArtworkLookupComplete = true
        prefetchDetailHeroImage()

        detailLoadTask = Task {
            do {
                if searchResult.isMovie && searchResult.isAnime {
                    // Provider-owned anime movies are not TMDB movies. Build a
                    // local movie-detail shell and keep the provider/AniList ID.
                    let detail = TMDBMovieDetail(
                        id: searchResult.id,
                        title: searchResult.displayTitle,
                        overview: searchResult.overview,
                        posterPath: searchResult.posterPath,
                        backdropPath: searchResult.backdropPath,
                        releaseDate: searchResult.releaseDate ?? searchResult.firstAirDate,
                        voteAverage: searchResult.voteAverage ?? 0,
                        popularity: searchResult.popularity,
                        runtime: nil,
                        genres: [],
                        tagline: nil,
                        status: nil,
                        budget: nil,
                        revenue: nil,
                        imdbId: nil,
                        originalLanguage: searchResult.originalLanguage,
                        originalTitle: searchResult.originalName,
                        adult: searchResult.adult ?? false,
                        voteCount: searchResult.voteCount ?? 0,
                        releaseDates: nil,
                        productionCompanies: nil
                    )
                    if Task.isCancelled { return }
                    await MainActor.run {
                        guard !Task.isCancelled,
                              self.searchResult.stableIdentity == routeIdentity,
                              self.selectedLanguage == detailLanguage else { return }
                        self.movieDetail = detail
                        self.synopsis = detail.overview ?? ""
                        self.isAnimeShow = true
                        self.isShowingSearchResultPreview = false
                        self.detailLoadedIdentity = routeIdentity
                        self.detailLoadedLanguage = detailLanguage
                        self.isLoading = false
                        self.hasLoadedContent = true
                        self.startAnimeMALGenreLoad(
                            malId: self.searchResult.animeIdentitySeed?.malId,
                            routeIdentity: routeIdentity
                        )
                        self.resumeOptionalPresentationIfNeeded()
                    }

                } else if searchResult.isMovie {
                    async let detailTask = tmdbService.getMovieDetails(id: searchResult.id)

                    let detail = try await detailTask
                    if Task.isCancelled { return }
                    await MainActor.run {
                        guard !Task.isCancelled,
                              self.searchResult.stableIdentity == routeIdentity,
                              self.selectedLanguage == detailLanguage else { return }
                        self.optionalPresentationCacheWritable = true
                        self.movieDetail = detail
                        self.synopsis = detail.overview ?? ""
                        self.isShowingSearchResultPreview = false
#if !os(iOS)
                        self.romajiTitle = nil
                        self.logoURL = nil
                        self.alternatePosterURL = nil
#endif
                        self.castMembers = []
                        self.animeRating = nil
                        self.animeMetadata = nil
                        self.animeSpecialEntries = []
                        self.isLoadingAnimeSpecials = false
                        self.selectedSpecialEpisodeContext = nil
                        self.detailLoadedIdentity = routeIdentity
                        self.detailLoadedLanguage = detailLanguage
                        self.isLoading = false
                        self.hasLoadedContent = true

                        MediaDetailCacheStore.shared.set(key: detailCacheKey, detail: .init(
                            movieDetail: detail,
                            tvShowDetail: nil,
                            selectedSeason: nil,
                            seasonDetail: nil,
                            synopsis: self.synopsis,
                            romajiTitle: self.romajiTitle,
                            logoURL: self.logoURL,
                            alternatePosterURL: self.alternatePosterURL,
                            optionalPresentationIsComplete: self.optionalPresentationIsComplete,
                            alternatePosterWasResolved: self.alternatePosterWasResolved,
                            isAnimeShow: false,
                            animeRating: nil,
                            animeGenres: [],
                            anilistEpisodes: nil,
                            animeSeasonTitles: nil,
                            animeSeasonRomajiTitles: [:],
                            animeSeasonAniListIds: [:],
                            animeSeasonKitsuIds: [:],
                            animeProviderAliases: [:],
                            animeSpecialEntries: [],
                            animeSpecialsAreComplete: true,
                            castMembers: [],
                            timestamp: Date()
                        ))
                        let elapsedMs = Int(
                            ((ProcessInfo.processInfo.systemUptime - detailLoadStartedAt) * 1_000).rounded()
                        )
                        Logger.shared.log(
                            "MediaDetailTiming: tmdbId=\(detail.id) medium=movie stage=first-render-ready elapsedMs=\(elapsedMs)",
                            type: "TMDB"
                        )
                        self.startTraktFeatureLoad()
                        self.startExperimentalExtrasLoadIfNeeded()
                        self.startSimilarTitlesLoadIfNeeded()
                        self.resumeOptionalPresentationIfNeeded()
                    }

                } else if searchResult.isAnime || searchResult.isDatabaseOwnedEpisodicMedia {
                    // The database row ID selects the detail record. Its stored
                    // AniList/TMDB crosswalks are used only for identity and
                    // provider mapping; neither provider may expand its episodes.
                    guard let databaseID = searchResult.databaseId,
                          let numericDatabaseID = Int(databaseID),
                          numericDatabaseID > 0 else {
                        throw URLError(.cannotFindHost)
                    }
                    let databaseDetail = try await EclipseServerCatalogService.shared.fetchCatalogueDetail(
                        databaseID: databaseID,
                        mediaType: searchResult.isAnime ? "anime" : "series"
                    )
                    // The database is the sole authority for stored seasons and
                    // episodes for both anime and TV. An empty database response
                    // stays empty; never borrow a partial browse payload or provider list.
                    let catalogueRows = databaseDetail.catalogueEpisodes ?? []
                    var catalogueSeasons = databaseDetail.catalogueSeasons ?? []
                    if catalogueSeasons.isEmpty {
                        let seasonNumbers = Set(catalogueRows.compactMap(\.seasonNumber)).filter { $0 > 0 }.sorted()
                        catalogueSeasons = seasonNumbers.map { number in
                            let rows = catalogueRows.filter { $0.seasonNumber == number }
                            return TMDBCatalogueSeason(
                                id: nil,
                                seasonNumber: number,
                                name: nil,
                                episodeCount: rows.count,
                                airDate: rows.compactMap(\.airDate).sorted().first,
                                runtimeMinutes: rows.compactMap(\.runtimeMinutes).min(),
                                posterURL: rows.compactMap(\.seasonPosterURL).first,
                                heroURL: rows.compactMap(\.seasonHeroURL).first
                            )
                        }
                    }
                    let localGenres = zip(databaseDetail.genreIds ?? [], databaseDetail.genreNames ?? [])
                        .map { TMDBGenre(id: $0.0, name: $0.1) }
                    // Fetch current status and other volatile show metadata from
                    // the exact linked TMDB ID on every detail open. This value
                    // is transient and is never written to the local catalogue.
                    let liveTMDBID = databaseDetail.catalogueTMDBID
                        ?? searchResult.catalogueTMDBID
                        ?? searchResult.id
                    let liveTMDBDetail = try? await tmdbService.getTVShowDetails(id: liveTMDBID)
                    var detail = TMDBTVShowWithSeasons(
                        id: liveTMDBID,
                        name: liveTMDBDetail?.name ?? databaseDetail.displayTitle,
                        overview: liveTMDBDetail?.overview ?? databaseDetail.overview,
                        posterPath: databaseDetail.posterPath,
                        backdropPath: liveTMDBDetail?.backdropPath ?? databaseDetail.backdropPath,
                        firstAirDate: liveTMDBDetail?.firstAirDate ?? databaseDetail.firstAirDate,
                        lastAirDate: liveTMDBDetail?.lastAirDate,
                        voteAverage: liveTMDBDetail?.voteAverage ?? databaseDetail.voteAverage ?? 0,
                        popularity: liveTMDBDetail?.popularity ?? databaseDetail.popularity,
                        genres: liveTMDBDetail?.genres ?? localGenres,
                        tagline: liveTMDBDetail?.tagline,
                        status: liveTMDBDetail?.status,
                        originalLanguage: liveTMDBDetail?.originalLanguage ?? searchResult.originalLanguage,
                        originalName: liveTMDBDetail?.originalName ?? searchResult.originalName,
                        adult: liveTMDBDetail?.adult ?? searchResult.adult ?? false,
                        voteCount: liveTMDBDetail?.voteCount ?? searchResult.voteCount ?? 0,
                        numberOfSeasons: liveTMDBDetail?.numberOfSeasons,
                        numberOfEpisodes: liveTMDBDetail?.numberOfEpisodes,
                        episodeRunTime: liveTMDBDetail?.episodeRunTime ?? searchResult.runtimeMinutes.map { [$0] },
                        inProduction: liveTMDBDetail?.inProduction,
                        languages: liveTMDBDetail?.languages,
                        originCountry: liveTMDBDetail?.originCountry ?? searchResult.originCountry,
                        type: liveTMDBDetail?.type,
                        seasons: [],
                        contentRatings: liveTMDBDetail?.contentRatings,
                        externalIds: liveTMDBDetail?.externalIds
                    )
                    if !catalogueSeasons.isEmpty {
                        detail = detail.replacingCatalogueSeasons(
                            catalogueSeasons,
                            catalogueEpisodes: catalogueRows
                        )
                    }
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard !Task.isCancelled,
                              self.searchResult.stableIdentity == routeIdentity,
                              self.selectedLanguage == detailLanguage else { return }
                        self.tvShowDetail = detail
                        self.databaseCatalogueDetail = databaseDetail
                        self.logoURL = self.searchResult.isAnime
                            ? (databaseDetail.animeLogoURL ?? self.searchResult.animeLogoURL ?? databaseDetail.titleLogoURL ?? self.searchResult.titleLogoURL)
                            : (databaseDetail.titleLogoURL ?? self.searchResult.titleLogoURL ?? databaseDetail.animeLogoURL ?? self.searchResult.animeLogoURL)
                        self.titleArtworkLookupComplete = true
                        self.optionalPresentationIsComplete = self.logoURL != nil
                        self.synopsis = detail.overview ?? ""
                        self.isAnimeShow = self.searchResult.isAnime
                        self.animeGenreLabels = self.searchResult.genreNames ?? []
                        self.selectedSeason = detail.seasons
                            .filter { $0.seasonNumber > 0 && $0.episodeCount > 0 }
                            .min { $0.seasonNumber < $1.seasonNumber }
                        self.seasonDetail = self.selectedSeason.map { season in
                            let rows = catalogueRows.filter {
                                $0.seasonNumber == season.seasonNumber
                                    && (databaseDetail.catalogueEpisodeSourceOnly != true || $0.dubbed == true)
                            }
                            return TMDBSeasonDetail(
                                id: season.id,
                                name: season.name,
                                overview: season.overview ?? "",
                                posterPath: season.posterPath,
                                posterURL: season.posterURL,
                                heroURL: season.heroURL,
                                seasonNumber: season.seasonNumber,
                                airDate: season.airDate,
                                episodes: rows.compactMap(self.tmdbEpisode(from:)).sorted { $0.episodeNumber < $1.episodeNumber }
                            )
                        }
                        self.selectedEpisodeForSearch = self.seasonDetail?.episodes.first
                        self.detailLoadedIdentity = routeIdentity
                        self.detailLoadedLanguage = detailLanguage
                        self.isShowingSearchResultPreview = false
                        self.isLoading = false
                        self.hasLoadedContent = true
                        self.isLoadingAnimeSpecials = false
                        self.animeSpecialEntries = []
                        self.anilistEpisodes = nil
                        if self.searchResult.isAnime {
                            let extras = self.databaseAnimeExtras(from: databaseDetail, episodes: catalogueRows)
                            self.detailStills = extras.stills
                            self.detailTrailers = extras.trailers
                        } else {
                            // Render already-saved database stills immediately;
                            // TMDB may add more later, but must not be required
                            // for persisted artwork to appear.
                            self.detailStills = self.databaseSavedStills(
                                from: databaseDetail,
                                episodes: catalogueRows
                            )
                            self.detailTrailers = self.databaseSavedTrailers(from: databaseDetail)
                        }
                        self.castMembers = []
                        Logger.shared.log(
                            "MediaDetailView: rendered database-owned detail with catalogue-owned seasons/episodes; id=\(self.searchResult.id) anime=\(self.searchResult.isAnime) seasons=\(detail.seasons.count) episodes=\(catalogueRows.count)",
                            type: "Catalogue"
                        )
                        // Database-owned TV returns before the normal TMDB detail
                        // pipeline. Start the optional TMDB trailer/still lookup here
                        // using the exact linked TMDB ID (never the database row ID).
                        self.startExperimentalExtrasLoadIfNeeded()
                        self.startTMDBCatalogueSupplementLoad(
                            tmdbID: databaseDetail.catalogueTMDBID ?? searchResult.catalogueTMDBID,
                            routeIdentity: routeIdentity,
                            existingRows: catalogueRows,
                            existingSeasons: catalogueSeasons
                        )
                    }
                    return
                } else {
                    var detail: TMDBTVShowWithSeasons
                    if searchResult.isAnime, let linkedTMDBID = searchResult.catalogueTMDBID {
                        // The stored anime identity is crosswalked to TMDB; use
                        // TMDB for live status and episode/season metadata.
                        detail = try await tmdbService.getTVShowWithSeasons(id: linkedTMDBID)
                    } else if searchResult.isAnime {
                        // Legacy provider-only rows without a TMDB crosswalk can
                        // render a shell, but cannot claim a TMDB status.
                        detail = TMDBTVShowWithSeasons(
                            id: searchResult.id,
                            name: searchResult.displayTitle,
                            overview: searchResult.overview,
                            posterPath: searchResult.posterPath,
                            backdropPath: searchResult.backdropPath,
                            firstAirDate: searchResult.firstAirDate,
                            lastAirDate: nil,
                            voteAverage: searchResult.voteAverage ?? 0,
                            popularity: searchResult.popularity,
                            genres: [],
                            tagline: nil,
                            status: nil,
                            originalLanguage: searchResult.originalLanguage,
                            originalName: searchResult.originalName,
                            adult: searchResult.adult ?? false,
                            voteCount: searchResult.voteCount ?? 0,
                            numberOfSeasons: nil,
                            numberOfEpisodes: nil,
                            episodeRunTime: nil,
                            inProduction: nil,
                            languages: nil,
                            originCountry: nil,
                            type: nil,
                            seasons: [],
                            contentRatings: nil,
                            externalIds: nil
                        )
                    } else {
                        async let detailTask = tmdbService.getTVShowWithSeasons(id: searchResult.id)
                        detail = try await detailTask
                    }
                    if let catalogueSeasons = searchResult.catalogueSeasons, !catalogueSeasons.isEmpty {
                        detail = detail.replacingCatalogueSeasons(catalogueSeasons)
                    }
                    guard !Task.isCancelled else { return }

                    // Reveal the TMDB-backed page immediately. Anime/provider enrichment can
                    // take several additional network round trips, so it must not gate first paint.
                    let primaryDetailElapsedMs = Int(
                        ((ProcessInfo.processInfo.systemUptime - detailLoadStartedAt) * 1_000).rounded()
                    )
                    await MainActor.run {
                        guard !Task.isCancelled,
                              self.searchResult.stableIdentity == routeIdentity,
                              self.selectedLanguage == detailLanguage else { return }
                        self.tvShowDetail = detail
                        self.synopsis = detail.overview ?? ""
                        self.isShowingSearchResultPreview = false
                        self.isAnimeShow = (detail.originCountry?.contains(where: { ["JP", "CN", "KR", "TW"].contains($0) }) ?? false)
                            && detail.genres.contains(where: { $0.id == 16 })
                        self.selectedSeason = detail.seasons
                            .filter { $0.seasonNumber > 0 && $0.episodeCount > 0 }
                            .min { $0.seasonNumber < $1.seasonNumber }
                        self.seasonDetail = nil
                        self.selectedEpisodeForSearch = nil
                        self.detailLoadedIdentity = routeIdentity
                        self.detailLoadedLanguage = detailLanguage
                        self.isLoading = false
                        self.hasLoadedContent = true
                        // Start title artwork as soon as the TMDB-backed detail
                        // shell is ready. Waiting for optional anime identity,
                        // season, and provider hydration made ordinary TV logos
                        // appear late or not at all when those providers stalled.
                        self.resumeOptionalPresentationIfNeeded()
                        Logger.shared.log(
                            "MediaDetailTiming: tmdbId=\(detail.id) medium=tv stage=tmdb-first-render-ready elapsedMs=\(primaryDetailElapsedMs)",
                            type: "TMDB"
                        )
                    }

                    async let animeSnapshotTask: Bool = searchResult.isAnime
                        ? true
                        : prefetchExactAnimeSnapshotIfNeeded(knownTMDBShowDetail: detail)

                    let asianAnimationCountries: Set<String> = ["JP", "CN", "KR", "TW"]
                    let isAsianAnimation = detail.originCountry?.contains(where: { asianAnimationCountries.contains($0) }) ?? false
                    let isAnimation = detail.genres.contains { $0.id == 16 }
                    let hasExactAnimeIdentity = hasExactAnimeNavigationContext
                    let detectedAsAnime = searchResult.isAnime || hasExactAnimeIdentity || (isAsianAnimation && isAnimation)
                    if detectedAsAnime {
                        await MainActor.run {
                            guard !Task.isCancelled, self.searchResult.stableIdentity == routeIdentity else { return }
                            self.isAnimeShow = true
                            self.startAnimeMALGenreLoad(malId: self.searchResult.animeIdentitySeed?.malId, routeIdentity: routeIdentity)
                        }
                    }
                    let performanceModeEnabled = PerformanceModeSettings.isEnabled
                    let skipAniListTraversal = PerformanceModeSettings.skipsAniListTraversalForAnimeDetails
                    Logger.shared.log("MediaDetailView: \(detail.name) - isAsianAnimation=\(isAsianAnimation) isAnimation=\(isAnimation) detectedAsAnime=\(detectedAsAnime) originCountry=\(detail.originCountry ?? []) genres=\(detail.genres.map { $0.id })", type: "AniList")

                    let initialSeasonWarmTask: Task<Void, Never>? = {
                        let seedID = exactAnimeNavigationSeedAniListId
                            ?? searchResult.animeIdentitySeed?.anilistId
                        guard detectedAsAnime,
                              !skipAniListTraversal,
                              seedID.map({ $0 > 0 }) == true,
                              let firstSeasonNumber = detail.seasons
                                .filter({ $0.seasonNumber > 0 && $0.episodeCount > 0 })
                                .map(\.seasonNumber)
                                .min() else { return nil }
                        return Task {
                            _ = try? await tmdbService.getSeasonDetails(
                                tvShowId: detail.id,
                                seasonNumber: firstSeasonNumber
                            )
                        }
                    }()

                    defer { initialSeasonWarmTask?.cancel() }
                    let prefetchedSeedHasRegularMapping = await animeSnapshotTask
                    if detectedAsAnime {
                        let elapsedMs = Int(
                            ((ProcessInfo.processInfo.systemUptime - detailLoadStartedAt) * 1_000).rounded()
                        )
                        Logger.shared.log(
                            "AnimeDetailTiming: tmdbId=\(detail.id) stage=detail-and-prefetch elapsedMs=\(elapsedMs) tmdbDetailMs=\(primaryDetailElapsedMs) seedRegular=\(prefetchedSeedHasRegularMapping)",
                            type: "AniList"
                        )
                    }
                    async let animeMetadataTask = resolveAnimeDetailMetadata(
                        for: detail,
                        detectedAsAnime: detectedAsAnime,
                        performanceModeEnabled: performanceModeEnabled,
                        skipAniListTraversal: skipAniListTraversal,
                        prefetchedSeedHasRegularMapping: prefetchedSeedHasRegularMapping,
                        allowStaleRevalidation: initialNotificationSelection == nil
                    )

                    let animeMetadata = try await animeMetadataTask
                    initialSeasonWarmTask?.cancel()
                    if detectedAsAnime {
                        let elapsedMs = Int(
                            ((ProcessInfo.processInfo.systemUptime - detailLoadStartedAt) * 1_000).rounded()
                        )
                        Logger.shared.log(
                            "AnimeDetailTiming: tmdbId=\(detail.id) stage=metadata-ready elapsedMs=\(elapsedMs) seasons=\(animeMetadata.anime?.seasons.count ?? 0)",
                            type: "AniList"
                        )
                    }
                    let animeData = animeMetadata.anime
                    if detectedAsAnime, let malId = animeData?.malId {
                        await MainActor.run {
                            self.startAnimeMALGenreLoad(malId: malId, routeIdentity: routeIdentity)
                            self.animeAniListGenreLabels = animeData?.genres ?? []
                            self.animeGenreLabels = Self.mergedAnimeDetailGenres(
                                animeGenres: self.animeGenreLabels + (animeData?.genres ?? [])
                            ).map(\.name)
                        }
                    }
                    let resolvedAnimeRating = animeMetadata.rating
                    let resolvedAnimeSpecials = animeMetadata.specialEntries
                    let shouldLoadAnimeSpecialsAfterReveal = animeMetadata.shouldLoadSpecialsAfterReveal

                    let romaji: String? = nil
                    let credits: TMDBCreditsResponse? = nil

                    let skippedTraversalInitialSeason: TMDBSeason?
                    let skippedTraversalInitialDetail: TMDBSeasonDetail?
                    if animeData == nil,
                       (detectedAsAnime && skipAniListTraversal) || initialNotificationSelection != nil {
                        let requestedTMDBSeasonNumber = initialNotificationSelection?.seasonNumber
                        let season = requestedTMDBSeasonNumber.flatMap { requested in
                            detail.seasons.first(where: { $0.seasonNumber == requested })
                        } ?? detail.seasons
                            .filter({ $0.seasonNumber > 0 })
                            .min(by: { $0.seasonNumber < $1.seasonNumber })
                        skippedTraversalInitialSeason = season
                        if let season {
                            skippedTraversalInitialDetail = try await tmdbService.getSeasonDetails(
                                tvShowId: detail.id,
                                seasonNumber: season.seasonNumber
                            )
                        } else {
                            skippedTraversalInitialDetail = nil
                        }
                    } else {
                        skippedTraversalInitialSeason = nil
                        skippedTraversalInitialDetail = nil
                    }
                    let skippedTraversalRouteNotice: String? = {
                        guard detectedAsAnime,
                              skipAniListTraversal,
                              let selection = initialNotificationSelection else { return nil }
                        if let requestedSeason = selection.seasonNumber,
                           skippedTraversalInitialSeason?.seasonNumber != requestedSeason {
                            return "Eclipse opened the show, but this anime season could not be matched safely on this device."
                        }
                        if let episodeNumber = selection.episodeNumber,
                           skippedTraversalInitialDetail?.episodes.contains(where: {
                               $0.episodeNumber == episodeNumber
                           }) != true {
                            return "Eclipse opened the correct season, but Episode \(episodeNumber) is not listed yet."
                        }
                        return nil
                    }()

                    if detectedAsAnime, !skipAniListTraversal, animeData == nil, !Task.isCancelled {
                        throw NSError(
                            domain: "AnimeDetail",
                            code: -1,
                            userInfo: [
                                NSLocalizedDescriptionKey: "Complete anime season mapping is temporarily unavailable. Please try again."
                            ]
                        )
                    }

                    if Task.isCancelled { return }
                    await MainActor.run {
                        guard !Task.isCancelled,
                              self.searchResult.stableIdentity == routeIdentity,
                              self.selectedLanguage == detailLanguage else { return }
                        self.synopsis = detail.overview ?? ""
#if !os(iOS)
                        self.romajiTitle = romaji
#endif
                        self.isAnimeShow = detectedAsAnime
                        if detectedAsAnime {
                            Task { @MainActor in
                                await self.loadAnimeAgeCertificationIfNeeded(preferredAniListID: animeData?.id)
                            }
                        }
                        self.animeRating = resolvedAnimeRating
                        self.animeSpecialEntries = resolvedAnimeSpecials
                        self.isLoadingAnimeSpecials = shouldLoadAnimeSpecialsAfterReveal
#if !os(iOS)
                        self.castMembers = credits?.cast ?? []
#endif

                        if let animeData = animeData {
                            Logger.shared.log("MediaDetailView: Using AniList structure - \(animeData.seasons.count) seasons", type: "AniList")

                            let aniSeasons: [TMDBSeason] = animeData.seasons.map { aniSeason in
                                var posterPath: String?
                                if let posterUrl = aniSeason.posterUrl {
                                    if posterUrl.contains("image.tmdb.org") {
                                        if let range = posterUrl.range(of: "/original") {
                                            posterPath = String(posterUrl[range.lowerBound...]).replacingOccurrences(of: "/original", with: "")
                                        }
                                    } else {
                                        posterPath = posterUrl
                                    }
                                } else {
                                    posterPath = detail.posterPath
                                }

                                return TMDBSeason(
                                    id: RemoteMediaNumericBoundary.syntheticIdentifier([
                                        (detail.id, 1_000),
                                        (aniSeason.seasonNumber, 1)
                                    ]),
                                    name: aniSeason.title,
                                    overview: "",
                                    posterPath: posterPath,
                                    seasonNumber: aniSeason.seasonNumber,
                                    episodeCount: aniSeason.episodes.count,
                                    airDate: nil
                                )
                            }

                            let detailWithAniSeasons = TMDBTVShowWithSeasons(
                                id: detail.id,
                                name: detail.name,
                                overview: detail.overview,
                                posterPath: detail.posterPath,
                                backdropPath: detail.backdropPath,
                                firstAirDate: detail.firstAirDate,
                                lastAirDate: detail.lastAirDate,
                                voteAverage: detail.voteAverage,
                                popularity: detail.popularity,
                                genres: Self.mergedAnimeDetailGenres(
                                    animeGenres: animeData.genres ?? []
                                ),
                                tagline: detail.tagline,
                                status: detail.status,
                                originalLanguage: detail.originalLanguage,
                                originalName: detail.originalName,
                                adult: detail.adult,
                                voteCount: detail.voteCount,
                                numberOfSeasons: animeData.seasons.count,
                                numberOfEpisodes: animeData.totalEpisodes,
                                episodeRunTime: detail.episodeRunTime,
                                inProduction: detail.inProduction,
                                languages: detail.languages,
                                originCountry: detail.originCountry,
                                type: detail.type,
                                seasons: aniSeasons,
                                contentRatings: detail.contentRatings,
                                externalIds: detail.externalIds
                            )

                            self.tvShowDetail = detailWithAniSeasons
                            self.animeMetadata = animeData
                            self.animeAniListGenreLabels = animeData.genres ?? []
                            self.animeGenreLabels = Self.mergedAnimeDetailGenres(
                                animeGenres: self.animeGenreLabels + (animeData.genres ?? [])
                            ).map(\.name)

                            var seasonTitles: [Int: String] = [:]
                            var seasonRomajiTitles: [Int: String] = [:]
                            var seasonAniListIds: [Int: Int] = [:]
                            var seasonKitsuIds: [Int: Int] = [:]
                            var allEpisodes: [AniListEpisode] = []
                            var canonicalEpisodeContexts: [EpisodePlaybackContext] = []
                            var absoluteEpisodeOffset = 0
                            for season in animeData.seasons {
                                seasonTitles[season.seasonNumber] = season.title
                                if let romaji = season.romajiTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
                                   !romaji.isEmpty {
                                    seasonRomajiTitles[season.seasonNumber] = romaji
                                }
                                seasonAniListIds[season.seasonNumber] = season.anilistId
                                if let kitsuId = season.kitsuId, kitsuId > 0 {
                                    seasonKitsuIds[season.seasonNumber] = kitsuId
                                }
                                allEpisodes.append(contentsOf: season.episodes)
                                canonicalEpisodeContexts.append(contentsOf: season.episodes.map { episode in
                                    EpisodePlaybackContext(
                                        localSeasonNumber: season.seasonNumber,
                                        localEpisodeNumber: episode.number,
                                        anilistMediaId: season.anilistId,
                                        canonicalAniListMediaId: season.canonicalAniListId
                                            ?? (season.anilistId > 0 ? season.anilistId : nil),
                                        malMediaId: season.malId,
                                        kitsuMediaId: season.kitsuId,
                                        tmdbSeasonNumber: episode.tmdbSeasonNumber,
                                        tmdbEpisodeNumber: episode.tmdbEpisodeNumber,
                                        tmdbEpisodeOffset: nil,
                                        animeAbsoluteEpisodeNumber: RemoteMediaNumericBoundary.adding(
                                            absoluteEpisodeOffset,
                                            episode.number
                                        ),
                                        animeSeasonEpisodeCount: season.episodes.count,
                                        isSpecial: false,
                                        titleOnlySearch: episode.unitProjection?.edition == .feature,
                                        unitProjection: episode.unitProjection
                                    )
                                })
                                absoluteEpisodeOffset = RemoteMediaNumericBoundary.adding(
                                    absoluteEpisodeOffset,
                                    season.episodes.count
                                ) ?? RemoteMediaNumericBoundary.maximumTotalEpisodeCount
                            }
                            self.animeSeasonTitles = seasonTitles
                            self.animeSeasonRomajiTitles = seasonRomajiTitles
                            self.animeSeasonAniListIds = seasonAniListIds
                            self.animeSeasonKitsuIds = seasonKitsuIds
                            self.anilistEpisodes = allEpisodes
                            let canonicalProviderIDByStoredID = Self.animeProviderAliasMap(
                                seasons: animeData.seasons,
                                specials: resolvedAnimeSpecials
                            )
                            self.animeProviderAliases = canonicalProviderIDByStoredID
                            let regularSeasonByAniListID = animeData.seasons.reduce(
                                into: [Int: Int]()
                            ) { result, season in
                                result[season.anilistId] = season.seasonNumber
                                if let canonicalID = season.canonicalAniListId {
                                    result[canonicalID] = season.seasonNumber
                                }
                                if let providerID = RemoteMediaNumericBoundary.negativeProviderIdentifier(
                                    season.malId
                                ) {
                                    result[providerID] = season.seasonNumber
                                }
                            }
                            let specialSeasonByAniListID = resolvedAnimeSpecials.reduce(
                                into: [Int: Int]()
                            ) { result, entry in
                                if let context = SpecialEpisodeListContext(
                                    entry: entry,
                                    tmdbShowId: detail.id
                                ) {
                                    result[entry.id] = context.localSeasonNumber
                                    if let canonicalID = entry.canonicalAniListId {
                                        result[canonicalID] = context.localSeasonNumber
                                    }
                                    if let providerID = RemoteMediaNumericBoundary.negativeProviderIdentifier(
                                        entry.malId
                                    ) {
                                        result[providerID] = context.localSeasonNumber
                                    }
                                }
                            }
                            for entry in resolvedAnimeSpecials {
                                guard let context = SpecialEpisodeListContext(
                                    entry: entry,
                                    tmdbShowId: detail.id
                                ) else { continue }
                                canonicalEpisodeContexts.append(contentsOf: context.episodes.map {
                                    context.playbackContext(for: $0)
                                })
                            }
#if !os(tvOS)
                            DownloadManager.shared.reconcileAnimeStructuralContexts(
                                tmdbId: detail.id,
                                canonicalContexts: canonicalEpisodeContexts,
                                canonicalProviderIDByStoredID: canonicalProviderIDByStoredID
                            )
#endif
                            ProgressManager.shared.reconcileAnimeStructuralCoordinates(
                                showId: detail.id,
                                regularSeasonByAniListID: regularSeasonByAniListID,
                                specialSeasonByAniListID: specialSeasonByAniListID,
                                canonicalEpisodeContexts: canonicalEpisodeContexts,
                                canonicalProviderIDByStoredID: canonicalProviderIDByStoredID
                            )
#if !os(tvOS)
                            LocalNotificationManager.shared.reconcileAnimeStructuralRoles(
                                tmdbID: detail.id,
                                regularMediaIDs: Set(regularSeasonByAniListID.keys),
                                specialMediaIDs: Set(specialSeasonByAniListID.keys),
                                canonicalProviderIDByStoredID: canonicalProviderIDByStoredID
                            )
#endif

                            if let specialID = animeMetadata.initialSpecialID,
                               let entry = resolvedAnimeSpecials.first(where: { $0.id == specialID }),
                               let context = SpecialEpisodeListContext(entry: entry, tmdbShowId: detail.id) {
                                self.selectedSpecialEpisodeContext = context
                                self.selectedSeason = nil
                                self.seasonDetail = nil
                                if let episodeNumber = animeMetadata.initialEpisodeNumber {
                                    self.selectedEpisodeForSearch = context.episodes.first(where: {
                                        $0.episodeNumber == episodeNumber
                                    })
                                } else {
                                    self.selectedEpisodeForSearch = context.episodes.first
                                }
                            } else if let initialSeasonNumber = animeMetadata.initialSeasonNumber,
                                      let initialSeason = aniSeasons.first(where: {
                                          $0.seasonNumber == initialSeasonNumber
                                      }) {
                                self.selectedSpecialEpisodeContext = nil
                                self.selectedSeason = initialSeason
                                self.seasonDetail = animeMetadata.initialSeasonDetail
                                if let episodeNumber = animeMetadata.initialEpisodeNumber {
                                    self.selectedEpisodeForSearch = animeMetadata.initialSeasonDetail?.episodes.first(where: {
                                        $0.episodeNumber == episodeNumber
                                    })
                                } else {
                                    self.selectedEpisodeForSearch = animeMetadata.initialSeasonDetail?.episodes.first
                                }
                            } else {
                                self.selectedSeason = nil
                                self.seasonDetail = nil
                                self.selectedEpisodeForSearch = nil
                            }

                            if let selection = self.initialNotificationSelection {
                                self.handledNotificationSelectionID = selection.id
                                self.notificationRouteNotice = animeMetadata.initialRouteNotice
                            }
                        } else {

                            Logger.shared.log("MediaDetailView: animeData is nil - falling back to pure TMDB seasons (\(detail.seasons.count) seasons)", type: "AniList")
                            self.tvShowDetail = detail
                            self.anilistEpisodes = nil
                            self.animeSeasonTitles = nil
                            self.animeSeasonRomajiTitles = [:]
                            self.animeSeasonAniListIds = [:]
                            self.animeSeasonKitsuIds = [:]
                            self.animeProviderAliases = [:]
                            if let firstSeason = skippedTraversalInitialSeason
                                ?? detail.seasons.first(where: { $0.seasonNumber > 0 }) {
                                self.selectedSeason = firstSeason
                            } else {
                                self.selectedSeason = nil
                            }
                            self.seasonDetail = skippedTraversalInitialDetail
                            let requestedEpisodeNumber = self.initialNotificationSelection?.episodeNumber
                            if let requestedEpisodeNumber {
                                self.selectedEpisodeForSearch = skippedTraversalInitialDetail?.episodes.first(where: {
                                    $0.episodeNumber == requestedEpisodeNumber
                                })
                            } else {
                                self.selectedEpisodeForSearch = skippedTraversalInitialDetail?.episodes.first
                            }
                            if let selection = self.initialNotificationSelection,
                               skippedTraversalRouteNotice != nil || (
                                self.selectedSeason?.seasonNumber == selection.seasonNumber
                                    && (selection.episodeNumber == nil || self.selectedEpisodeForSearch?.episodeNumber == selection.episodeNumber)
                               ) {
                                self.handledNotificationSelectionID = selection.id
                                self.notificationRouteNotice = skippedTraversalRouteNotice
                            }
                        }

#if !os(iOS)
                        self.logoURL = nil
                        self.alternatePosterURL = nil
#endif

                        self.optionalPresentationCacheWritable = self.initialNotificationSelection == nil
                            && !animeMetadata.needsBackgroundRevalidation
                        if self.initialNotificationSelection == nil,
                           !animeMetadata.needsBackgroundRevalidation {
                            MediaDetailCacheStore.shared.set(key: detailCacheKey, detail: .init(
                                movieDetail: nil,
                                tvShowDetail: self.tvShowDetail,
                                selectedSeason: self.selectedSeason,
                                seasonDetail: self.seasonDetail,
                                synopsis: self.synopsis,
                                romajiTitle: self.romajiTitle,
                                logoURL: self.logoURL,
                                alternatePosterURL: self.alternatePosterURL,
                                optionalPresentationIsComplete: self.optionalPresentationIsComplete,
                                alternatePosterWasResolved: self.alternatePosterWasResolved,
                                isAnimeShow: self.isAnimeShow,
                                animeRating: self.animeRating,
                                animeGenres: self.animeAniListGenreLabels,
                                anilistEpisodes: self.anilistEpisodes,
                                animeSeasonTitles: self.animeSeasonTitles,
                                animeSeasonRomajiTitles: self.animeSeasonRomajiTitles,
                                animeSeasonAniListIds: self.animeSeasonAniListIds,
                                animeSeasonKitsuIds: self.animeSeasonKitsuIds,
                                animeProviderAliases: self.animeProviderAliases,
                                animeSpecialEntries: self.animeSpecialEntries,
                                animeSpecialsAreComplete: !shouldLoadAnimeSpecialsAfterReveal,
                                castMembers: self.castMembers,
                                timestamp: Date()
                            ))
                        }
                        if !detectedAsAnime {
                            self.animeSpecialEntries = []
                            self.isLoadingAnimeSpecials = false
                            self.selectedSpecialEpisodeContext = nil
                        }
                        self.detailLoadedIdentity = routeIdentity
                        self.detailLoadedLanguage = detailLanguage
                        self.isLoading = false
                        self.hasLoadedContent = true
                        let elapsedMs = Int(
                            ((ProcessInfo.processInfo.systemUptime - detailLoadStartedAt) * 1_000).rounded()
                        )
                        Logger.shared.log(
                            "\(detectedAsAnime ? "AnimeDetailTiming" : "MediaDetailTiming"): tmdbId=\(detail.id) medium=tv stage=first-render-ready elapsedMs=\(elapsedMs)",
                            type: detectedAsAnime ? "AniList" : "TMDB"
                        )
                        if self.initialNotificationSelection != nil,
                           self.notificationRouteNotice == nil,
                           self.selectedEpisodeForSearch != nil {
                            self.requestNotificationEpisodeScrollIfVisible()
                        }
                        self.startTraktFeatureLoad()
                        self.startExperimentalExtrasLoadIfNeeded()
                        self.startSimilarTitlesLoadIfNeeded()
                        self.resumeOptionalPresentationIfNeeded()
                        if shouldLoadAnimeSpecialsAfterReveal, let animeData {
                            self.startAnimeSpecialsLoad(
                                tmdbShowId: detail.id,
                                fallbackPosterURL: detail.fullPosterURL,
                                baseAniListIds: animeData.seasons.map(\.anilistId),
                                detailCacheKey: detailCacheKey
                            )
                        }
                        if animeMetadata.needsBackgroundRevalidation, let animeData {
                            self.startAnimeStructureRevalidation(
                                detail: detail,
                                staleAnime: animeData,
                                revealedInitialSeasonNumber: animeMetadata.initialSeasonNumber,
                                revealedInitialSpecialID: animeMetadata.initialSpecialID,
                                prefetchedSeedHasRegularMapping: prefetchedSeedHasRegularMapping,
                                performanceModeEnabled: performanceModeEnabled,
                                detailCacheKey: detailCacheKey
                            )
                        }
                    }

                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, (error as? URLError)?.code != .cancelled else { return }
                await MainActor.run {
                    guard !Task.isCancelled,
                          self.searchResult.stableIdentity == routeIdentity,
                          self.selectedLanguage == detailLanguage else { return }
                    self.errorMessage = error.localizedDescription
                    self.isShowingSearchResultPreview = false
                    self.isLoading = false
                    self.hasLoadedContent = true
                }
            }
        }
    }

}

#if !os(tvOS)
private struct MediaNotificationOptionsView: View {
    let source: LocalNotificationMediaSource
    let tmdbID: Int
    let title: String
    let titleAliases: [String]
    let animeMediaIDs: Set<Int>
    let animeSpecialMediaIDs: Set<Int>
    let westernSeasonIDs: Set<Int>

    @StateObject private var manager = LocalNotificationManager.shared
    @AppStorage(ScheduleWindow.storageKey)
    private var scheduleWindowDays = ScheduleWindow.defaultValue.rawValue
    @Environment(\.presentationMode) private var presentationMode
    @State private var notice: LocalNotificationNotice?
    @State private var isUpdating = false

    private var subscription: LocalMediaNotificationSubscription? {
        manager.subscription(source: source, tmdbID: tmdbID)
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 20) {
                    VStack(spacing: 9) {
                        Image(systemName: subscription == nil ? "bell.badge" : "bell.badge.fill")
                            .font(.system(size: 42, weight: .semibold))
                            .foregroundColor(.orange)
                        Text(title)
                            .font(.title3.bold())
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                        Text("Choose what Eclipse should check for on this device.")
                            .font(.subheadline)
                            .foregroundColor(.white.opacity(0.58))
                            .multilineTextAlignment(.center)
                    }
                    .padding(.top, 12)

                    GlassSection(header: "Notify Me") {
                        VStack(spacing: 0) {
                            notificationOptionRow(
                                icon: "calendar",
                                title: "Upcoming Episodes",
                                detail: "Alerts for episodes in your rolling \(ScheduleWindow.sanitizedDays(scheduleWindowDays))-day Schedule range.",
                                isOn: subscription?.episodeNotifications == true
                            ) {
                                update(
                                    episodes: !(subscription?.episodeNotifications ?? false),
                                    seasons: subscription?.futureSeasonNotifications ?? false
                                )
                            }

                            GlassDivider(leadingInset: 16)

                            notificationOptionRow(
                                icon: "sparkles",
                                title: "Future Seasons",
                                detail: "Checks for newly announced seasons and known premiere dates when Eclipse refreshes.",
                                isOn: subscription?.futureSeasonNotifications == true
                            ) {
                                update(
                                    episodes: subscription?.episodeNotifications ?? false,
                                    seasons: !(subscription?.futureSeasonNotifications ?? false)
                                )
                            }
                        }
                    }

                    GlassSectionFooter("These are local reminders. Eclipse must be opened periodically to learn new or changed dates. “Aired” reflects the schedule, not guaranteed streaming availability.")

                    if source == .anime, !animeMediaIDs.contains(where: { $0 > 0 }) {
                        GlassSectionFooter("AniList identity is not available while Eclipse is using MyAnimeList fallback. Existing confirmed reminders are kept, but estimated schedule rows cannot create alerts and Future Seasons stays unavailable until AniList is restored.")
                    }
                }
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .navigationTitle("Notifications")
            .toolbar {
                ToolbarItem(placement: .eclipseTrailing) {
                    Button("Done") { presentationMode.wrappedValue.dismiss() }
                }
            }
            .background(SettingsGradientBackground().ignoresSafeArea())
            .eclipseDarkToolbar()
        }
        .preferredColorScheme(.dark)
        .alert(item: $notice) { notice in
            if notice.offersSettings {
                return Alert(
                    title: Text(notice.title),
                    message: Text(notice.message),
                    primaryButton: .default(Text("Open Settings")) {
                        EclipsePresentation.openSystemSettings()
                    },
                    secondaryButton: .cancel()
                )
            }
            return Alert(
                title: Text(notice.title),
                message: Text(notice.message),
                dismissButton: .default(Text("OK"))
            )
        }
    }

    private func notificationOptionRow(
        icon: String,
        title: String,
        detail: String,
        isOn: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundColor(.orange)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                    Text(detail)
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.55))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(isOn ? .orange : .white.opacity(0.28))
            }
            .padding(14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isUpdating)
        .opacity(isUpdating ? 0.72 : 1)
        .accessibilityValue(isOn ? "On" : "Off")
    }

    private func update(episodes: Bool, seasons: Bool) {
        guard !isUpdating else { return }
        isUpdating = true
        Task {
            let result = await manager.updateMediaSubscription(
                source: source,
                tmdbID: tmdbID,
                title: title,
                titleAliases: titleAliases,
                animeMediaIDs: animeMediaIDs,
                animeSpecialMediaIDs: animeSpecialMediaIDs,
                westernSeasonIDs: westernSeasonIDs,
                episodeNotifications: episodes,
                futureSeasonNotifications: seasons
            )
            notice = LocalNotificationNotice.from(result)
            isUpdating = false
        }
    }
}
#endif

struct SpecialEpisodeListContext: Identifiable {
    let id: Int
    let anilistId: Int
    let canonicalAniListId: Int?
    let malId: Int?
    let kitsuId: Int?
    let title: String
    let alternateTitle: String?
    let formatLabel: String
    let posterUrl: String?
    let localSeasonNumber: Int
    let mappedSeasonNumber: Int?
    let episodeOffset: Int?
    let imdbId: String?
    let episodes: [TMDBEpisode]
    private let exactTMDBSeasonByEpisode: [Int: Int]
    private let exactTMDBEpisodeByEpisode: [Int: Int]
    private let unitProjectionByEpisode: [Int: AnimeEpisodeUnitProjection]

    init?(entry: AniListSpecialSearchEntry, tmdbShowId: Int) {
        guard let localSeasonNumber = AnimeSyntheticSeasonKey.make(providerID: entry.id) else {
            return nil
        }
        let title = entry.preferredTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        self.id = entry.id
        self.anilistId = entry.id
        self.canonicalAniListId = entry.canonicalAniListId
            ?? (entry.id > 0 ? entry.id : nil)
        self.malId = entry.malId
        self.kitsuId = entry.kitsuId
        self.title = title
        self.alternateTitle = entry.alternateSearchTitle
        self.formatLabel = entry.formatLabel
        self.posterUrl = entry.posterUrl
        self.localSeasonNumber = localSeasonNumber
        self.mappedSeasonNumber = entry.tmdbSeasonNumber

        self.episodeOffset = nil
        self.imdbId = entry.imdbId
        self.exactTMDBSeasonByEpisode = Dictionary(
            entry.episodes.compactMap { episode in
                guard let season = episode.tmdbSeasonNumber else { return nil }
                return (episode.number, season)
            },
            uniquingKeysWith: { existing, _ in existing }
        )
        self.exactTMDBEpisodeByEpisode = Dictionary(
            entry.episodes.compactMap { episode in
                guard let number = episode.tmdbEpisodeNumber else { return nil }
                return (episode.number, number)
            },
            uniquingKeysWith: { existing, _ in existing }
        )
        self.unitProjectionByEpisode = Dictionary(entry.episodes.compactMap { episode in
            episode.unitProjection.map { (episode.number, $0) }
        }, uniquingKeysWith: { existing, _ in existing })

        let count = AnimeSeasonEpisodeHydrationPolicy.displayEpisodeCount(
            declaredCount: entry.episodeCount,
            remainingTMDBCount: 0,
            allowsOpenEndedRemainder: false,
            status: entry.status
        )
        self.episodes = (0..<count).map { offset in
            let episodeNumber = offset + 1
            let sourceEpisode = entry.episodes.first(where: { $0.number == episodeNumber })
            let resolvedEpisodeTitle: String
            if count == 1 {
                resolvedEpisodeTitle = title
            } else if let sourceTitle = sourceEpisode?.title.trimmingCharacters(in: .whitespacesAndNewlines),
                      !sourceTitle.isEmpty {
                resolvedEpisodeTitle = sourceTitle
            } else {
                resolvedEpisodeTitle = "Episode \(episodeNumber)"
            }
            return TMDBEpisode(
                id: RemoteMediaNumericBoundary.syntheticIdentifier([
                    (tmdbShowId, 1_000_000),
                    (entry.id, 100),
                    (episodeNumber, 1)
                ]),
                name: resolvedEpisodeTitle,
                overview: sourceEpisode?.description,
                stillPath: sourceEpisode?.stillPath,
                episodeNumber: episodeNumber,
                seasonNumber: localSeasonNumber,
                airDate: sourceEpisode?.airDate,
                runtime: sourceEpisode?.runtime,
                voteAverage: 0,
                voteCount: 0
            )
        }
    }

    var seasonDetail: TMDBSeasonDetail {
        TMDBSeasonDetail(
            id: id,
            name: title,
            overview: "",
            posterPath: posterUrl,
            seasonNumber: localSeasonNumber,
            airDate: nil,
            episodes: episodes
        )
    }

    func playbackContext(for episode: TMDBEpisode) -> EpisodePlaybackContext {
        let exactTMDBSeason = exactTMDBSeasonByEpisode[episode.episodeNumber]
        let exactTMDBEpisode = exactTMDBEpisodeByEpisode[episode.episodeNumber]
        return EpisodePlaybackContext(
            localSeasonNumber: localSeasonNumber,
            localEpisodeNumber: episode.episodeNumber,
            anilistMediaId: anilistId,
            canonicalAniListMediaId: canonicalAniListId,
            malMediaId: malId,
            kitsuMediaId: kitsuId,
            tmdbSeasonNumber: exactTMDBEpisode == nil ? nil : exactTMDBSeason,
            tmdbEpisodeNumber: exactTMDBEpisode,
            tmdbEpisodeOffset: nil,
            animeAbsoluteEpisodeNumber: nil,
            animeSeasonEpisodeCount: nil,
            isSpecial: true,
            titleOnlySearch: episodes.count == 1,
            unitProjection: unitProjectionByEpisode[episode.episodeNumber]
        )
    }
}

private struct AnimeSpecialSearchRequest: Identifiable {
    let id = UUID()
    let title: String
    let originalTitle: String?
    let episode: TMDBEpisode?
    let originalSeasonNumber: Int?
    let originalEpisodeNumber: Int?
    let imdbId: String?
    let posterUrl: String?
    let titleOnly: Bool
    let playbackContext: EpisodePlaybackContext?
}


