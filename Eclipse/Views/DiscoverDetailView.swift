import SwiftUI
import Kingfisher

/// Tracks only successfully fetched pages. A failed request leaves the cursor
/// unchanged so Retry asks the provider for the same page again.
struct DiscoverPaginationCursor: Equatable {
    // TMDB caps Discover at 500 upstream pages and the server batches eight
    // pages at a time. Anime has its own AniList pagination. Keep scanning
    // through sparse filtered batches instead of declaring the catalogue empty
    // after four misses; the server's hasMore=false remains the real end signal.
    static let maximumConsecutiveEmptyPages = 100

    private(set) var currentPage = 1
    private(set) var consecutiveEmptyPages = 0
    private(set) var hasMorePages = true

    var nextPage: Int { currentPage + 1 }

    mutating func didLoadPage(hasUniqueItems: Bool) {
        currentPage = nextPage
        consecutiveEmptyPages = hasUniqueItems ? 0 : consecutiveEmptyPages + 1
        if consecutiveEmptyPages >= Self.maximumConsecutiveEmptyPages {
            hasMorePages = false
        }
    }

    mutating func reset() {
        currentPage = 1
        consecutiveEmptyPages = 0
        hasMorePages = true
    }

    mutating func refreshFirstPage() {
        consecutiveEmptyPages = 0
        hasMorePages = true
    }
}

struct DiscoverDetailView: View {
    let catalogID: String
    let title: String
    let initialItems: [TMDBSearchResult]
    var heroItem: TMDBSearchResult? = nil
    var loadMore: ((Int) async throws -> [TMDBSearchResult])? = nil
    var loadInitial: (() async -> [TMDBSearchResult])? = nil
    var allowsUpcomingContent: Bool = false

    @State private var items: [TMDBSearchResult] = []
    /// Keep the raw server snapshot so locally-pending rows can be re-evaluated
    /// when their device-side metadata lookup finishes, without restarting pagination.
    @State private var serverItemsSnapshot: [TMDBSearchResult] = []
    @State private var initialPageItemCount = 0
    @State private var paginationCursor = DiscoverPaginationCursor()
    @State private var paginationError: String?
    @State private var isLoadingMore = false
    @State private var isLoadingInitialServerPage = false
    @State private var hasCompletedInitialServerPage = false
    @State private var paginationSentinelVisible = false
    @State private var activePaginationSentinelID: String?
    @State private var loadGeneration = UUID()
    private var displayedItems: [TMDBSearchResult] { items }
    /// Apply the device-side half of the hybrid catalogue policy before a
    /// server page is published. This rechecks known runtime, age and producer
    /// values and starts bounded local enrichment for explicitly pending fields.
    private func locallyEligible(_ results: [TMDBSearchResult]) -> [TMDBSearchResult] {
        TMDBContentFilter.shared.filterSearchResults(
            results,
            allowUpcomingContent: allowsUpcomingContent,
            resolveMetadataInBackground: true,
            allowUnresolvedOptionalMetadata: false
        )
    }
    @Environment(\.heroNamespace) private var heroNamespace

    private var sectionIdentity: String {
        "\(catalogID)|\(title)"
    }

    // Start fetching before the user reaches the final card. Lazy grids do not
    // always re-fire the last visible card's onAppear after a page append,
    // which made Browse appear to stall until the user nudged the scroll view.
    private var paginationTriggerIdentity: String? {
        guard !displayedItems.isEmpty else { return nil }
        let triggerIndex = max(0, displayedItems.count - 6)
        return displayedItems[triggerIndex].stableIdentity
    }

    private func reloadAfterCataloguePreferenceChange() {
        guard let loadInitial else { return }
        loadGeneration = UUID()
        let generation = loadGeneration
        isLoadingInitialServerPage = true
        hasCompletedInitialServerPage = false
        isLoadingMore = false
        paginationCursor.reset()
        paginationError = nil
        paginationSentinelVisible = false
        activePaginationSentinelID = nil

        Task { @MainActor in
            let fetchedItems = await loadInitial()
            guard generation == loadGeneration else { return }
            serverItemsSnapshot = fetchedItems
            items = locallyEligible(fetchedItems)
            initialPageItemCount = fetchedItems.count
            isLoadingInitialServerPage = false
            hasCompletedInitialServerPage = true
            if items.isEmpty && paginationCursor.hasMorePages {
                loadNextPage()
            }
        }
    }

    private func loadServerInitialItems() {
        guard let loadInitial, !isLoadingInitialServerPage else { return }
        let generation = loadGeneration
        isLoadingInitialServerPage = true
        Task { @MainActor in
            let fetchedItems = await loadInitial()
            guard generation == loadGeneration else { return }
            var known = Set(serverItemsSnapshot.map(\.stableIdentity))
            let uniqueRaw = fetchedItems.filter { known.insert($0.stableIdentity).inserted }
            if !uniqueRaw.isEmpty {
                serverItemsSnapshot.insert(contentsOf: uniqueRaw, at: 0)
            }
            items = locallyEligible(serverItemsSnapshot)
            initialPageItemCount = serverItemsSnapshot.count
            isLoadingInitialServerPage = false
            hasCompletedInitialServerPage = true
            if items.isEmpty && paginationCursor.hasMorePages {
                loadNextPage()
            }
        }
    }

    private var columns: [GridItem] {
#if os(tvOS)
        return [
            GridItem(.adaptive(minimum: 220, maximum: 280), spacing: 44, alignment: .top)
        ]
#else
        if isIPad {
            return [
                GridItem(.adaptive(minimum: 260, maximum: 360), spacing: 24, alignment: .top)
            ]
        }
        return [
            GridItem(.adaptive(minimum: 110, maximum: 180), spacing: 16)
        ]
#endif
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 0) {
                if let hero = heroItem,
                   displayedItems.contains(where: { $0.stableIdentity == hero.stableIdentity }) {
                    heroHeader(hero)
                }

                LazyVGrid(columns: columns, spacing: isTvOS ? 48 : (isIPad ? 30 : 20)) {
                    ForEach(displayedItems, id: \.stableIdentity) { item in
                        NavigationLink(destination: MediaDetailView(searchResult: item)
                            .heroDestination(id: "discover-\(item.stableIdentity)", namespace: heroNamespace)
                        ) {
                            discoverCard(item)
                        }
#if os(tvOS)
                        .buttonStyle(TVMediaCardButtonStyle())
#else
                        .buttonStyle(PlainButtonStyle())
#endif
                        .onAppear {
                            if item.stableIdentity == paginationTriggerIdentity {
                                loadNextPage()
                            }
                        }
                    }
                }
                .padding(.horizontal, isTvOS ? 60 : (isIPad ? 28 : 16))
                .padding(.top, heroItem != nil ? (isTvOS ? 40 : (isIPad ? 28 : 16)) : (isTvOS ? 24 : 8))

                // A dedicated sentinel keeps pagination moving when the last
                // card's onAppear is not re-fired after a page append.
                if loadMore != nil && hasCompletedInitialServerPage && paginationCursor.hasMorePages && paginationError == nil {
                    let sentinelID = "browse-pagination-\(items.count)-\(paginationCursor.currentPage)"
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: 1)
                        .id(sentinelID)
                        .onAppear {
                            activePaginationSentinelID = sentinelID
                            paginationSentinelVisible = true
                            loadNextPage()
                        }
                        .onDisappear {
                            // The old sentinel can disappear after its replacement
                            // appears. Never let that stale callback clear the new
                            // sentinel's visibility and strand pagination.
                            if activePaginationSentinelID == sentinelID {
                                paginationSentinelVisible = false
                                activePaginationSentinelID = nil
                            }
                        }
                }

                if isLoadingMore {
                    EclipseLoadingIndicator()
                        .padding(.vertical, 20)
                }

                if let paginationError {
                    VStack(spacing: 10) {
                        Text(paginationError)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Retry") { loadNextPage() }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("discover.paginationRetryButton")
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                    .padding(.horizontal, 24)
                    .accessibilityIdentifier("discover.paginationRetry")
                } else if displayedItems.isEmpty && !paginationCursor.hasMorePages && !isLoadingMore {
                    Text("The server returned no results for this page.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                }

                Spacer(minLength: 80)
            }
        }
        .eclipseBackground()
        .navigationTitle(title)
#if os(iOS)
        .navigationBarTitleDisplayMode(.large)
#elseif os(tvOS)
        .eclipseHideTabBar()
#endif
        .onAppear {
            if serverItemsSnapshot.isEmpty {
                serverItemsSnapshot = initialItems
            }
            if items.isEmpty {
                items = locallyEligible(serverItemsSnapshot)
                initialPageItemCount = serverItemsSnapshot.count
                if items.isEmpty && loadInitial == nil {
                    loadNextPage()
                }
            }
            loadServerInitialItems()
        }
        // Content and per-media Browse settings post this notification when
        // their persisted values change. Reload page one from the server with
        // the updated request body; keeping the old detail-page snapshot here
        // left titles visible after users changed their eligibility filters.
        .onReceive(NotificationCenter.default.publisher(for: TMDBContentFilter.catalogFiltersDidChangeNotification)) { notification in
            if notification.userInfo?["metadataOnly"] as? Bool == true {
                // Metadata completion is not a preference change. Re-filter the
                // retained raw pages locally so pagination and scroll position stay intact.
                Task { @MainActor in
                    items = locallyEligible(serverItemsSnapshot)
                }
            } else {
                reloadAfterCataloguePreferenceChange()
            }
        }
        .onChangeComp(of: sectionIdentity) { _, _ in
            // The same navigation destination can be reused while switching
            // between Anime, Movies and Series. Invalidate any in-flight page
            // request and discard the previous catalog's tail before loading
            // the new category.
            loadGeneration = UUID()
            isLoadingInitialServerPage = false
            hasCompletedInitialServerPage = false
            serverItemsSnapshot = initialItems
            items = locallyEligible(serverItemsSnapshot)
            initialPageItemCount = serverItemsSnapshot.count
            paginationCursor.reset()
            paginationError = nil
            isLoadingMore = false
            loadServerInitialItems()
            if items.isEmpty {
                loadNextPage()
            }
        }
        .onChangeComp(of: initialItems.map(\.stableIdentity)) { _, _ in
            // The first-page snapshot may refresh after asynchronous maturity
            // metadata resolves. Replace only that page and keep already-loaded
            // pages/currentPage so the visible grid does not jump while browsing.
            let existingTail = initialPageItemCount < serverItemsSnapshot.count
                ? Array(serverItemsSnapshot.dropFirst(initialPageItemCount))
                : []
            var known = Set(initialItems.map(\.stableIdentity))
            serverItemsSnapshot = initialItems + existingTail.filter { known.insert($0.stableIdentity).inserted }
            items = locallyEligible(serverItemsSnapshot)
            initialPageItemCount = initialItems.count
            paginationCursor.refreshFirstPage()
            paginationError = nil
            if items.isEmpty {
                loadNextPage()
            }
        }
    }

    @ViewBuilder
    private func heroHeader(_ hero: TMDBSearchResult) -> some View {
        Group {
            if isIPad {
                ZStack(alignment: .bottomLeading) {
                    KFImage(URL(string: hero.fullBackdropURL ?? hero.cataloguePosterURL ?? ""))
                        .placeholder {
                            Rectangle()
                                .fill(Color.gray.opacity(0.2))
                                .aspectRatio(16/9, contentMode: .fit)
                        }
                        .resizable()
                        .aspectRatio(16/9, contentMode: .fit)

                    LinearGradient(
                        colors: [.clear, Color.black.opacity(0.12), EclipseTheme.shared.backgroundBase.opacity(0.86)],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    heroHeaderText(hero)
                        .padding(.horizontal, 22)
                        .padding(.bottom, 18)
                }
                .frame(maxWidth: 1080)
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .stroke(Color.white.opacity(0.12), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.30), radius: 20, x: 0, y: 12)
                .padding(.horizontal, 28)
                .padding(.top, 16)
                .frame(maxWidth: .infinity)
            } else {
                ZStack(alignment: .bottomLeading) {
                    KFImage(URL(string: hero.fullBackdropURL ?? hero.cataloguePosterURL ?? ""))
                        .placeholder {
                            Rectangle()
                                .fill(Color.gray.opacity(0.2))
                        }
                        .resizable()
                        .aspectRatio(16/9, contentMode: .fill)
                        .frame(height: 220)
                        .clipped()

                    LinearGradient(
                        colors: [.clear, EclipseTheme.shared.backgroundBase],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 100)

                    heroHeaderText(hero)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }
            }
        }
    }

    private func heroHeaderText(_ hero: TMDBSearchResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(hero.displayTitle)
                .font(isIPad ? .title2 : .headline)
                .fontWeight(.bold)
                .foregroundColor(.white)
                .lineLimit(1)

            HStack(spacing: 8) {
                if !hero.displayDate.isEmpty {
                    Text(hero.displayDate)
                        .font(isIPad ? .subheadline : .caption)
                        .foregroundColor(.white.opacity(0.72))
                }
                if let genres = hero.genreIds, let firstGenre = genres.first,
                   let genreName = WidgetGenre.active.first(where: { $0.id == firstGenre })?.name {
                    Text(genreName)
                        .font(isIPad ? .subheadline : .caption)
                        .foregroundColor(.white.opacity(0.72))
                }
            }
        }
    }

    @ViewBuilder
    private func iPadDiscoverCard(_ item: TMDBSearchResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            KFImage(item.cataloguePosterURL.flatMap(URL.init(string:)))
                .placeholder {
                    FallbackImageView(
                        isMovie: item.isMovie,
                        size: CGSize(width: 320, height: 180)
                    )
                }
                .resizable()
                .aspectRatio(16/9, contentMode: .fill)
                .frame(maxWidth: .infinity)
                .aspectRatio(16/9, contentMode: .fit)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Color.white.opacity(0.10), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.28), radius: 9, x: 0, y: 5)
                .heroSource(id: "discover-\(item.stableIdentity)", namespace: heroNamespace)

            Text(item.displayTitle)
                .font(.headline)
                .fontWeight(.semibold)
                .foregroundColor(.white)
                .lineLimit(1)

            HStack(spacing: 8) {
                if !item.displayDate.isEmpty {
                    Text(String(item.displayDate.prefix(4)))
                }

                if let vote = item.voteAverage, vote > 0 {
                    Label(String(format: "%.1f", vote), systemImage: "star.fill")
                        .labelStyle(.titleAndIcon)
                        .foregroundColor(.white.opacity(0.72))
                }
            }
            .font(.caption)
            .foregroundColor(.white.opacity(0.58))
        }
    }

    @ViewBuilder
    private func phoneDiscoverCard(_ item: TMDBSearchResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            KFImage(item.cataloguePosterURL.flatMap(URL.init(string:)))
                .placeholder {
                    FallbackImageView(
                        isMovie: item.isMovie,
                        size: CGSize(width: 120, height: 180)
                    )
                }
                .resizable()
                .aspectRatio(2/3, contentMode: .fill)
                .frame(minWidth: 0, maxWidth: .infinity)
                .aspectRatio(2/3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .shadow(color: .black.opacity(0.25), radius: 6, x: 0, y: 3)
                .heroSource(id: "discover-\(item.stableIdentity)", namespace: heroNamespace)

            Text(item.displayTitle)
                .font(.caption)
                .fontWeight(.medium)
                .foregroundColor(.white)
                .lineLimit(1)

            HStack(spacing: 4) {
                if !item.displayDate.isEmpty {
                    let date = item.displayDate
                    Text(String(date.prefix(4)))
                        .font(.caption2)
                        .foregroundColor(.white.opacity(0.6))
                }

                if let vote = item.voteAverage, vote > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: "star.fill")
                            .font(.system(size: 8))
                            .foregroundColor(.yellow)
                        Text(String(format: "%.1f", vote))
                            .font(.caption2)
                            .foregroundColor(.white.opacity(0.7))
                    }
                }
            }
        }
    }

#if os(tvOS)
    @ViewBuilder
    private func tvDiscoverCard(_ item: TMDBSearchResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            KFImage(URL(string: item.cataloguePosterURL ?? ""))
                .placeholder {
                    FallbackImageView(
                        isMovie: item.isMovie,
                        size: CGSize(width: 220, height: 330)
                    )
                }
                .resizable()
                .aspectRatio(2/3, contentMode: .fill)
                .frame(width: 220, height: 330)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            Text(item.displayTitle)
                .font(.system(size: 25, weight: .medium))
                .foregroundColor(.white)
                .lineLimit(1)
                .frame(width: 220, alignment: .leading)

            HStack(spacing: 8) {
                if !item.displayDate.isEmpty {
                    Text(String(item.displayDate.prefix(4)))
                }

                if let vote = item.voteAverage, vote > 0 {
                    Label(String(format: "%.1f", vote), systemImage: "star.fill")
                        .labelStyle(.titleAndIcon)
                }
            }
            .font(.system(size: 23))
            .foregroundColor(.white.opacity(0.6))
            .frame(width: 220, alignment: .leading)
        }
        .frame(width: 220)
        .padding(.vertical, 20)
    }
#endif

    @ViewBuilder
    private func discoverCard(_ item: TMDBSearchResult) -> some View {
#if os(tvOS)
        tvDiscoverCard(item)
#else
        if isIPad {
            iPadDiscoverCard(item)
        } else {
            phoneDiscoverCard(item)
        }
#endif
    }

    private func loadNextPage() {
        guard let loadMore = loadMore,
              (loadInitial == nil || hasCompletedInitialServerPage),
              !isLoadingMore,
              paginationCursor.hasMorePages else { return }
        isLoadingMore = true
        paginationError = nil
        let generation = UUID()
        loadGeneration = generation
        Task { @MainActor in
            // The server applies the primary catalogue filters. Recheck every
            // returned row locally as well: known runtime, age and production
            // mismatches must be removed before they enter the visible grid.
            // Pending metadata starts a local fallback and stays hidden until verified.
            let targetVisibleItems = 12
            let maximumPagesPerTrigger = 6
            var scannedPages = 0
            var visibleItemsAdded = 0
            while paginationCursor.hasMorePages,
                  paginationCursor.consecutiveEmptyPages < DiscoverPaginationCursor.maximumConsecutiveEmptyPages,
                  scannedPages < maximumPagesPerTrigger,
                  visibleItemsAdded < targetVisibleItems {
                scannedPages += 1
                let requestedPage = paginationCursor.nextPage
                do {
                    let newItems = try await loadMore(requestedPage)
                    guard generation == loadGeneration else { return }
                    var seenRawIDs = Set(serverItemsSnapshot.map { $0.stableIdentity })
                    let uniqueRaw = newItems.filter { seenRawIDs.insert($0.stableIdentity).inserted }
                    if !uniqueRaw.isEmpty {
                        serverItemsSnapshot.append(contentsOf: uniqueRaw)
                        let eligibleRaw = locallyEligible(uniqueRaw)
                        var seenVisibleIDs = Set(items.map { $0.stableIdentity })
                        let unique = eligibleRaw.filter { seenVisibleIDs.insert($0.stableIdentity).inserted }
                        if !unique.isEmpty {
                            items.append(contentsOf: unique)
                            visibleItemsAdded += unique.count
                        }
                    }
                    // Pagination progress is based on unique provider rows, not
                    // visible rows. Strict filters can legitimately empty several
                    // pages; they must not be mistaken for an exhausted catalogue.
                    paginationCursor.didLoadPage(hasUniqueItems: !uniqueRaw.isEmpty)
                } catch {
                    guard generation == loadGeneration else { return }
                    Logger.shared.log("DiscoverDetailView: page \(requestedPage) failed: \(error.localizedDescription)", type: "Browse")
                    paginationError = "Couldn't load more results. Check your connection and try again."
                    isLoadingMore = false
                    return
                }
            }
            guard generation == loadGeneration else { return }
            isLoadingMore = false

            // The sentinel can be recreated while this page is still loading.
            // Its onAppear then sees isLoadingMore == true and is ignored. If it
            // remains in the viewport, explicitly request the next page now that
            // the current request has released the loading gate.
            if paginationSentinelVisible,
               paginationCursor.hasMorePages,
               paginationError == nil {
                DispatchQueue.main.async {
                    self.loadNextPage()
                }
            }
        }
    }
}
