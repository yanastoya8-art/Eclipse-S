//
//  SearchView.swift
//  Sora
//
//  Created by Francesco on 07/08/25.
//

import SwiftUI

enum SearchGridLayoutPolicy {
    static func columnCount(_ storedCount: Int) -> Int {
        min(max(storedCount, 1), 10)
    }
}

enum BrowsePaginationPolicy {
    static let targetPageSize = 50
    static let animeTargetPageSize = 12
    static let maximumAutoFillBatches = 10

    static func shouldAutoFill(
        resultCount: Int,
        hasMore: Bool,
        completedBatches: Int,
        isAnime: Bool = false
    ) -> Bool {
        resultCount < (isAnime ? animeTargetPageSize : targetPageSize)
            && hasMore
            && completedBatches < maximumAutoFillBatches
    }
}


/// Cached catalogue index for Cuevana's public movie and series listings.
/// A complete listing crawl is required before a negative match is trusted.
actor CuevanaCatalogueIndex {
    static let shared = CuevanaCatalogueIndex()

    private struct CachedAvailability: Codable {
        let isAvailable: Bool
        let expiresAt: Date
    }

    private var cache: [String: CachedAvailability] = [:]
    private static let persistentCacheKey = "cuevanaAvailabilityCache.v4"
    private let baseURL = URL(string: "https://cuevan.net/")!
    private let positiveCacheLifetime: TimeInterval = 6 * 60 * 60
    private let negativeCacheLifetime: TimeInterval = 20 * 60
    private let requestTimeout: TimeInterval = 7
    private let maximumCacheEntries = 1_000

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.persistentCacheKey),
           let restored = try? JSONDecoder().decode([String: CachedAvailability].self, from: data) {
            let now = Date()
            cache = restored.filter { $0.value.expiresAt > now }
        }
    }

    private func storeAvailability(_ isAvailable: Bool, for key: String) {
        let lifetime = isAvailable ? positiveCacheLifetime : negativeCacheLifetime
        cache[key] = CachedAvailability(isAvailable: isAvailable, expiresAt: Date().addingTimeInterval(lifetime))
        if cache.count > maximumCacheEntries {
            let oldestKeys = cache.sorted { $0.value.expiresAt < $1.value.expiresAt }
                .prefix(cache.count - maximumCacheEntries).map(\.key)
            for key in oldestKeys { cache.removeValue(forKey: key) }
        }
        if let data = try? JSONEncoder().encode(cache) {
            UserDefaults.standard.set(data, forKey: Self.persistentCacheKey)
        }
    }

    func contains(
        titleCandidates: [String],
        mediaType: String,
        posterPath: String? = nil
    ) async -> Bool {
        let route = mediaType == "tv" ? "serie" : "pelicula"
        var seen = Set<String>()
        let candidates = titleCandidates.compactMap { rawValue -> String? in
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = Self.slug(value)
            guard !key.isEmpty, seen.insert(key).inserted else { return nil }
            return value
        }
        // Try the preferred title and one meaningful alternate sequentially.
        // Cross-title concurrency is bounded by the caller below.
        for title in candidates.prefix(2) {
            if await isAvailable(title: title, route: route, posterPath: posterPath) {
                return true
            }
        }
        return false
    }

    private func isAvailable(title: String, route: String, posterPath: String?) async -> Bool {
        let slug = Self.slug(title)
        guard !slug.isEmpty else { return false }
        let key = "\(route)/\(slug)"
        if let cached = cache[key], cached.expiresAt > Date() {
            return cached.isAvailable
        }

        // Cuevana detail routes commonly contain provider IDs and localized
        // slugs, so constructing a path from a TMDB title adds failed network
        // round-trips. Use the provider's title resolver directly.
        // Cuevana localizes many detail slugs into Spanish, so deriving a path
        // from TMDB's English/original title misses real catalogue entries.
        // Its public search endpoint resolves aliases to canonical detail links.
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("search"),
            resolvingAgainstBaseURL: false
        ) else { return false }
        components.queryItems = [URLQueryItem(name: "q", value: title)]
        guard let searchURL = components.url else { return false }
        // Cuevan's search endpoint sometimes responds with a temporary
        // anti-bot/interstitial page. Retry that response once and never cache
        // it as a negative title match.
        for attempt in 0..<2 {
            let request = Self.browserRequest(for: searchURL, timeout: requestTimeout)
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      data.count <= 4 * 1_024 * 1_024,
                      let html = String(data: data, encoding: .utf8) else {
                    if attempt == 0 { try? await Task.sleep(nanoseconds: 300_000_000) }
                    continue
                }
                let available = Self.searchResultsContainMatch(
                    html,
                    route: route,
                    queryTitle: title,
                    posterPath: posterPath
                )
                if available {
                    storeAvailability(true, for: key)
                    return true
                }
                let isInterstitial = html.localizedCaseInsensitiveContains("señal interceptada")
                    || html.localizedCaseInsensitiveContains("captcha")
                    || html.localizedCaseInsensitiveContains("cloudflare")
                if isInterstitial {
                    if attempt == 0 { try? await Task.sleep(nanoseconds: 300_000_000) }
                    continue
                }
                storeAvailability(false, for: key)
                return false
            } catch {
                if Task.isCancelled { return false }
                if attempt == 0 { try? await Task.sleep(nanoseconds: 300_000_000) }
            }
        }
        // A timeout, blocked response, or transport failure is not proof that
        // the title is absent. Leave the cache untouched so a later browse can retry.
        return false
    }

    private static func browserRequest(for url: URL, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("es-ES,es;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        request.setValue("https://cuevan.net/", forHTTPHeaderField: "Referer")
        return request
    }

    private static func directPageExists(_ url: URL, route: String, slug: String) async -> Bool {
        let request = browserRequest(for: url, timeout: 2.5)
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let finalURL = http.url,
                  ["www.cuevan.net", "cuevan.net"].contains(finalURL.host?.lowercased() ?? "") else { return false }
            let path = finalURL.path.lowercased()
            return path.hasPrefix("/\(route)/") && path.contains(slug.lowercased())
        } catch {
            return false
        }
    }

    private static func searchResultsContainMatch(
        _ html: String,
        route: String,
        queryTitle: String,
        posterPath: String?
    ) -> Bool {
        // Cuevan's current search cards use /series/<slug>/ and
        // /peliculas/<slug>/ routes. Some cards keep the title in an adjacent
        // heading rather than inside the anchor, so compare the URL slug too.
        let pattern = #"<a\b[^>]*href=["'](?:https?://(?:www\.)?cuevan\.net)?/(serie|series|pelicula|peliculas)/([^"'?#]+)["'][^>]*>([\s\S]*?)</a>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return false
        }
        let expectedRoute = route == "serie" ? Set(["serie", "series"]) : Set(["pelicula", "peliculas"])
        let expectedPoster = posterPath.map { URL(fileURLWithPath: $0).lastPathComponent.lowercased() }
        let queryTokens = Set(normalizedTitle(queryTitle).split(separator: " ").map(String.init))
        guard !queryTokens.isEmpty else { return false }

        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let routeRange = Range(match.range(at: 1), in: html),
                  let slugRange = Range(match.range(at: 2), in: html),
                  let bodyRange = Range(match.range(at: 3), in: html) else { continue }
            guard expectedRoute.contains(String(html[routeRange]).lowercased()) else { continue }

            let body = String(html[bodyRange])
            if let expectedPoster, !expectedPoster.isEmpty,
               body.lowercased().contains(expectedPoster) {
                return true
            }

            let titlePattern = #"<h[23]\b[^>]*>([\s\S]*?)</h[23]>"#
            let titleRegex = try? NSRegularExpression(pattern: titlePattern, options: [.caseInsensitive])
            let bodySearchRange = NSRange(body.startIndex..., in: body)
            let cardTitle: String
            if let titleMatch = titleRegex?.firstMatch(in: body, range: bodySearchRange),
               let valueRange = Range(titleMatch.range(at: 1), in: body) {
                cardTitle = String(body[valueRange])
            } else {
                cardTitle = body
            }

            let slugTitle = String(html[slugRange])
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")
            let titleCandidates = [cardTitle, slugTitle]
            for candidate in titleCandidates {
                let plainTitle = candidate
                    .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
                    .replacingOccurrences(of: "&amp;", with: "&")
                    .replacingOccurrences(of: "&#39;", with: "'")
                let resultTokens = Set(normalizedTitle(plainTitle).split(separator: " ").map(String.init))
                let overlap = queryTokens.intersection(resultTokens).count
                if overlap >= min(2, queryTokens.count) {
                    return true
                }
            }
        }
        return false
    }

    private static func normalizedTitle(_ title: String) -> String {
        let folded = title.folding(
            options: [.diacriticInsensitive, .caseInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        ).lowercased()
        return String(folded.filter { $0.isLetter || $0.isNumber || $0.isWhitespace })
    }

    private static func slug(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }
}

struct SearchView: View {
    @AppStorage("mediaColumnsPortrait") private var mediaColumnsPortrait: Int = 3
    @AppStorage("mediaColumnsLandscape") private var mediaColumnsLandscape: Int = 5
#if os(tvOS)
    @AppStorage("tvCardDensity") private var tvCardDensity = "standard"
#endif
    @AppStorage("tmdbLanguage") private var selectedLanguage = "en-US"
    @AppStorage("searchHistory") private var searchHistoryData: Data = Data()
    @AppStorage("searchHistorySavingEnabled") private var searchHistorySavingEnabled = false

    @State private var searchText = ""
    @State private var searchResults: [TMDBSearchResult] = []
    @State private var cachedCatalogResults: [TMDBSearchResult] = []
    @State private var filterRefreshRevision = 0
    @State private var lastContentFilterSettingsSignature = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var searchFilter: SearchFilter = .all
    @State private var searchHistory: [String] = []
    @State private var showingBrowse = false
    @State private var pendingSearchTask: Task<Void, Never>?
    @State private var activeSearchTask: Task<Void, Never>?
    @State private var lastSubmittedSearchQuery = ""
    @State private var searchRequestSerial = 0
#if os(tvOS)
    @FocusState private var tvFocusedResultID: String?
    @State private var tvSearchIsVisible = false
    @State private var tvSearchPresentationGeneration = UUID()
#endif

    @StateObject private var tmdbService = TMDBService.shared
    @StateObject private var contentFilter = TMDBContentFilter.shared
    @StateObject private var accentColorManager = AccentColorManager.shared
    @Environment(\.eclipseVerticalSizeClass) var verticalSizeClass

    enum SearchFilter: String, CaseIterable {
        case all = "All"
        case movies = "Movies"
        case tvShows = "TV Shows"
        case anime = "Anime"
    }

    var filteredResults: [TMDBSearchResult] {
        // SearchFilter is translated into mediaTypes before the server request.
        // The server owns media classification and eligibility; never post-filter
        // its returned rows by local TMDB genre/language heuristics.
        _ = filterRefreshRevision
        return cachedCatalogResults
    }

    private var columnsCount: Int {
#if os(tvOS)
        switch tvCardDensity {
        case "spacious": return 4
        case "compact": return 6
        default: return 5
        }
#elseif os(macOS)
        max(2, Int((EclipseViewport.bounds.width - 280) / 190))
#else
        if UIDevice.current.userInterfaceIdiom == .pad {
            let screenWidth = UIApplication.shared.connectedScenes
                .compactMap({ ($0 as? UIWindowScene)?.screen })
                .first?.bounds.width ?? 1024

            let isLandscape = screenWidth > (UIApplication.shared.connectedScenes
                .compactMap({ ($0 as? UIWindowScene)?.screen })
                .first?.bounds.height ?? 768)
            return isLandscape ? mediaColumnsLandscape : mediaColumnsPortrait
        } else {
            return verticalSizeClass == .compact ? mediaColumnsLandscape : mediaColumnsPortrait
        }
#endif
    }

    private var searchGridColumns: [GridItem] {
#if os(tvOS)
        Array(repeating: GridItem(.flexible(), spacing: 16), count: SearchGridLayoutPolicy.columnCount(columnsCount))
#elseif os(macOS)
        [GridItem(.adaptive(minimum: 154, maximum: 210), spacing: 20)]
#else
        if isIPad {
            return [GridItem(.adaptive(minimum: 154, maximum: 190), spacing: 24)]
        }
        return Array(repeating: GridItem(.flexible(), spacing: 16), count: SearchGridLayoutPolicy.columnCount(columnsCount))
#endif
    }

    var body: some View {
        Group {
#if os(tvOS)
            searchContent
#else
            if #available(iOS 16.0, *) {
                NavigationStack {
                    searchContent
                }
            } else {
                NavigationView {
                    searchContent
                }
                .providerNavigationStyle()
            }
#endif
        }
    }

    private var searchContent: some View {
        ScrollView {
#if os(tvOS)
            if !searchResults.isEmpty {
                HStack {
                    Spacer()
                    searchFilterMenu
                }
                .padding()
            }
#else
            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    SearchBarEclipse(text: $searchText) {
                        performSearch(force: true)
                    }

                    if !searchResults.isEmpty {
                        searchFilterMenu
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: searchResults.isEmpty)

                browseButton
            }
            .padding()
#endif

            if isLoading && searchResults.isEmpty {
                VStack {
                    EclipseLoadingIndicator()
                        .scaleEffect(1.2)

                    Text("Searching...")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.top, 8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage = errorMessage, searchResults.isEmpty {
                VStack {
                    Image(systemName: "exclamationmark.triangle")
                        .imageScale(.large)
                        .font(.system(size: 60))
                        .foregroundColor(.orange)

                    Text("Error")
                        .font(.title2)
                        .foregroundColor(.primary)
                        .padding(.top)

                    Text(errorMessage)
                        .font(.body)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)

                    Button("Try Again") {
                        performSearch(force: true)
                    }
                    .padding(.top)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if searchText.isEmpty {
                if searchHistory.isEmpty {
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("Recent Searches")
                                .font(.headline)
                                .foregroundColor(.primary)

                            Spacer()

                             Button("Clear") {
                                clearSearchHistory()
                            }
                            .font(isTvOS ? .system(size: 26) : .caption)
                        }
                        .padding(.horizontal)
                        .padding(.top)

                        VStack(spacing: 0) {
                            ForEach(Array(searchHistory.enumerated()), id: \.offset) { index, historyItem in
                                HStack(spacing: 12) {
                                    Button(action: {
                                        searchText = historyItem
                                        performSearch(force: true)
                                    }) {
                                        HStack {
                                            Image(systemName: "clock")
                                                .foregroundColor(.secondary)
                                                .font(.system(size: isTvOS ? 24 : 16))

                                            Text(historyItem)
                                                .foregroundColor(.primary)
                                                .font(.body)
                                                .multilineTextAlignment(.leading)

                                            Spacer()
                                        }
                                        .contentShape(Rectangle())
                                    }
#if os(tvOS)
                                    .buttonStyle(.bordered)
#else
                                    .buttonStyle(PlainButtonStyle())
#endif

                                    Button(action: {
                                        removeFromSearchHistory(at: index)
                                    }) {
                                        Image(systemName: "xmark")
                                            .foregroundColor(.secondary)
                                            .font(.system(size: isTvOS ? 24 : 14))
                                    }
#if os(tvOS)
                                    .buttonStyle(.bordered)
#else
                                    .buttonStyle(PlainButtonStyle())
#endif
                                }
                                .padding(.horizontal)
                                .padding(.vertical, 8)

                                if index < searchHistory.count - 1 {
                                    Divider()
                                        .padding(.leading, 40)
                                }
                            }
                        }
                        .clipped()

                        Spacer()
                    }
                }
            } else if filteredResults.isEmpty && !searchResults.isEmpty {
                VStack(spacing: 12) {
                    if contentFilter.isResolvingSelectedAudio(for: searchResults) {
                        EclipseLoadingIndicator()
                            .scaleEffect(1.15)
                        Text("Checking selected audio languages…")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    } else {
                        Image(systemName: "tv.and.hifispeaker.fill")
                            .imageScale(.large)
                            .font(.system(size: 60))
                            .foregroundColor(.secondary)

                        Text("No \(searchFilter.rawValue.lowercased()) found")
                            .font(.title2)
                            .foregroundColor(.secondary)
                            .padding()

                        Text("Try adjusting your filter or search for something else")
                            .font(.body)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if searchResults.isEmpty {
                VStack {
                    Image(systemName: "questionmark.circle")
                        .imageScale(.large)
                        .font(.system(size: 60))
                        .foregroundColor(.secondary)

                    Text("No results found")
                        .font(.title2)
                        .foregroundColor(.secondary)
                        .padding()

                    Text("Try searching for a different movie or TV show")
                        .font(.body)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                LazyVGrid(
                    columns: searchGridColumns,
                    spacing: isIPad ? 24 : 16
                ) {
                    ForEach(filteredResults, id: \.stableIdentity) { result in
                        SearchResultCard(result: result)
#if os(tvOS)
                            .focused($tvFocusedResultID, equals: result.stableIdentity)
                            .accessibilityIdentifier("tv.search.result.\(result.stableIdentity)")
#endif
                    }
                }
                .padding(.horizontal)
                .padding(.top)
            }

#if os(tvOS)
            VStack(spacing: 24) {
                browseButton
            }
            .padding()
#endif
        }
        .overlay(alignment: .bottom) {
            if !searchText.isEmpty && !filteredResults.isEmpty {
                if isLoading {
                    HStack(spacing: 10) {
                        EclipseLoadingIndicator()
                        Text("Updating results")
                            .font(.caption)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(24)
                    .allowsHitTesting(false)
                    .accessibilityLabel("Updating search results")
                } else if errorMessage != nil {
                    Label("Could not refresh results", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(24)
                        .allowsHitTesting(false)
                }
            }
        }
        .navigationTitle("Search")
#if os(tvOS)
        .searchable(text: $searchText, prompt: "Movies & TV Shows")
        .onSubmit(of: .search) {
            performSearch(force: true)
        }
#endif
        .onChangeComp(of: searchText) { _, newValue in
            scheduleSearch(for: newValue)
        }
        .eclipseBackground()
        .background {
            browseNavigationLink
        }
        .onChangeComp(of: searchFilter) { _, _ in
            if !searchText.isEmpty {
                performSearch(force: true)
            }
        }
        .onChangeComp(of: selectedLanguage) { _, _ in
            if !searchText.isEmpty && !searchResults.isEmpty {
                performSearch(force: true)
            }
        }
        .onChangeComp(of: contentFilter.filterHorror) { _, _ in
            if !searchText.isEmpty && !searchResults.isEmpty {
                performSearch(force: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: TMDBContentFilter.catalogFiltersDidChangeNotification)) { _ in
            handleCatalogFilterSettingsChange()
        }
        // Most filter switches are stored through AppStorage/UserDefaults and
        // do not emit catalogFiltersDidChangeNotification. Observe actual
        // defaults changes so Search cannot keep displaying its previous,
        // now-unfiltered result snapshot after returning from Settings.
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            let signature = contentFilterSettingsSignature
            guard signature != lastContentFilterSettingsSignature else { return }
            handleCatalogFilterSettingsChange()
        }
        .onAppear {
            lastContentFilterSettingsSignature = contentFilterSettingsSignature
#if os(tvOS)
            tvSearchIsVisible = true
            tvSearchPresentationGeneration = UUID()
#endif
            let settingsDomain = Bundle.main.bundleIdentifier ?? "app.Eclipse"
            let hasSavedHistoryPreference = UserDefaults.standard
                .persistentDomain(forName: settingsDomain)?["searchHistorySavingEnabled"] != nil
            if !hasSavedHistoryPreference, !searchHistoryData.isEmpty {
                searchHistorySavingEnabled = true
            }
            loadSearchHistory()
        }
        .onChangeComp(of: searchHistorySavingEnabled) { _, enabled in
            guard !enabled else { return }
            searchHistory.removeAll()
            searchHistoryData = Data()
        }

        .onReceive(NotificationCenter.default.publisher(for: .activeProfileDidChange)) { _ in
            reloadSearchResultsForProfileChange()
        }
        .onDisappear {
#if os(tvOS)
            tvSearchIsVisible = false
            tvSearchPresentationGeneration = UUID()
#endif
            pendingSearchTask?.cancel()
            activeSearchTask?.cancel()
            activeSearchTask = nil
        }
    }

    private var browseButton: some View {
        Group {
#if os(iOS)
            if UIDevice.current.userInterfaceIdiom == .pad {
                Button(action: { showingBrowse = true }) {
                    browseButtonContent
                }
            } else {
                NavigationLink(destination: BrowseMediaView()) {
                    browseButtonContent
                }
            }
#else
            NavigationLink(destination: BrowseMediaView()) {
                browseButtonContent
            }
#endif
        }
#if os(tvOS)
        .buttonStyle(TVMediaCardButtonStyle())
#else
        .buttonStyle(PlainButtonStyle())
#endif
    }

    private var searchFilterMenu: some View {
        Menu {
            ForEach(SearchFilter.allCases, id: \.self) { filter in
                Button(action: {
                    searchFilter = filter
                }) {
                    HStack {
                        Text(filter.rawValue)
                        if searchFilter == filter {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
#if os(tvOS)
            HStack(spacing: 10) {
                Image(systemName: searchFilter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                Text(searchFilter == .all ? "Filter" : searchFilter.rawValue)
            }
            .font(.system(size: 28, weight: .semibold))
            .foregroundColor(.primary)
#else
            Image(systemName: searchFilter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                .font(.system(size: 20))
                .foregroundColor(.primary)
#endif
        }
    }

    private var browseNavigationLink: some View {
        NavigationLink(
            destination: BrowseMediaView(),
            isActive: $showingBrowse
        ) {
            EmptyView()
        }
        .hidden()
    }

    private var browseButtonContent: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.grid.2x2.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 36, height: 36)
                .background(Color.accentColor.opacity(0.85))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text("Browse")
                    .font(.headline)
                    .foregroundColor(.primary)

                Text("Movies & TV Shows")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.secondary)
        }
        .padding(12)
        .background(Color.primary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func loadSearchHistory() {
        guard searchHistorySavingEnabled else {
            searchHistory.removeAll()
            searchHistoryData = Data()
            return
        }
        guard let decodedHistory = BackupSearchHistory.decodedQueries(from: searchHistoryData) else {
            searchHistory = []
            return
        }
        searchHistory = decodedHistory
        saveSearchHistory()
    }

    private func saveSearchHistory() {
        guard searchHistorySavingEnabled else {
            searchHistory.removeAll()
            searchHistoryData = Data()
            return
        }
#if DEBUG
        if ProcessInfo.processInfo.environment["ECLIPSE_UI_POSTER_AUDIT"] == "1" { return }
#endif
        searchHistory = BackupSearchHistory.sanitizedQueries(searchHistory)
        if let encodedHistory = try? JSONEncoder().encode(searchHistory),
           encodedHistory.count <= BackupSearchHistory.maximumEncodedBytes {
            searchHistoryData = encodedHistory
        }
    }

    private func addToSearchHistory(_ query: String) {
        guard searchHistorySavingEnabled else { return }
        guard let trimmedQuery = BackupSearchHistory.sanitizedQueries([query]).first else { return }

        searchHistory.removeAll { $0.lowercased() == trimmedQuery.lowercased() }
        searchHistory.insert(trimmedQuery, at: 0)

        saveSearchHistory()
    }

    private func removeFromSearchHistory(at index: Int) {
        guard index < searchHistory.count else { return }
        searchHistory.remove(at: index)
        saveSearchHistory()
    }

    private func clearSearchHistory() {
        searchHistory.removeAll()
        saveSearchHistory()
    }

    private var contentFilterSettingsSignature: String {
        let defaults = ProfileSettingsStore.active
        let keys = defaults.dictionaryRepresentation().keys
            .filter { $0.hasPrefix("catalog") || $0 == "filterHorror" }
            .sorted()
        let catalogValues = keys.map { key in
            "\(key)=\(String(describing: defaults.object(forKey: key) ?? "<unset>"))"
        }.joined(separator: "|")
        let dubLanguages = MyDubListDubFilter.shared.selectedLanguages.sorted().joined(separator: ",")
        // filterHorror is a content preference stored outside the catalog*
        // key namespace. Include it in the signature so a setting change
        // invalidates the in-memory Browse session and sends a fresh request.
        let filterHorror = TMDBContentFilter.shared.filterHorror
        let kidsMode = ProfileManager.shared.isKidsModeActive
        let profileID = ProfileManager.shared.activeProfileID
        let browsePreferences = BrowseFilterPreferences.load(profile: ProfileManager.shared.activeProfileID)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let browseFilterData = (try? encoder.encode(browsePreferences))?.base64EncodedString() ?? ""
        return "\(profileID)|\(catalogValues)|filterHorror=\(filterHorror)|kidsMode=\(kidsMode)|myDubListSelectedLanguages=\(dubLanguages)|browseFilters=\(browseFilterData)"
    }

    private func handleCatalogFilterSettingsChange() {
        let signature = contentFilterSettingsSignature
        let settingsChanged = signature != lastContentFilterSettingsSignature
        lastContentFilterSettingsSignature = signature
        if settingsChanged, !searchText.isEmpty {
            // Language/source changes require a fresh catalogue query, not
            // merely filtering the previous source's cached rows.
            performSearch(force: true)
        } else {
            refreshSearchResultsForFilterChange()
        }
    }

    private func refreshSearchResultsForFilterChange() {
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // The catalogue server owns search eligibility. A settings change must
        // issue a fresh request with the updated preferences; never post-filter
        // server results with the app's cached metadata or legacy policies.
        performSearch(force: true)
    }

    private func reloadSearchResultsForProfileChange() {
        pendingSearchTask?.cancel()
        pendingSearchTask = nil
        activeSearchTask?.cancel()
        activeSearchTask = nil

        searchRequestSerial += 1
        searchResults = []
        cachedCatalogResults = []
#if os(tvOS)
        tvFocusedResultID = nil
#endif
        errorMessage = nil
        isLoading = false
        lastSubmittedSearchQuery = ""
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        performSearch(force: true)
    }

    private func scheduleSearch(for value: String) {
        let query = value.trimmingCharacters(in: .whitespacesAndNewlines)

        // Do not cancel a request that is already resolving this exact query.
        // Previously every SwiftUI text refresh cancelled the active task,
        // then the debounce callback short-circuited in performSearch because
        // lastSubmittedSearchQuery already matched. That left Search stuck in
        // its loading state with no request capable of completing.
        if !query.isEmpty,
           query.caseInsensitiveCompare(lastSubmittedSearchQuery) == .orderedSame {
            pendingSearchTask?.cancel()
            pendingSearchTask = nil
            isLoading = activeSearchTask != nil
            return
        }

        pendingSearchTask?.cancel()
        activeSearchTask?.cancel()
        activeSearchTask = nil
        searchRequestSerial += 1

        guard !query.isEmpty else {
            searchResults = []
            cachedCatalogResults = []
#if os(tvOS)
            tvFocusedResultID = nil
#endif
            errorMessage = nil
            isLoading = false
            searchFilter = .all
            lastSubmittedSearchQuery = ""
            return
        }

        // Keep the previous result snapshot interactive while the next
        // query is debounced and resolved. Clearing it on every keystroke
        // caused the grid, category controls and navigation targets to be
        // rebuilt repeatedly, making the browser feel frozen and untappable.
        isLoading = true
        errorMessage = nil

        pendingSearchTask = Task { [query] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard searchText.trimmingCharacters(in: .whitespacesAndNewlines) == query else {
                    return
                }
                performSearch()
            }
        }
    }

    /// Search providers can return the same anime through multiple title/identity
    /// matches. Prefer canonical AniList/MAL identity, then normalized anime
    /// title, and collapse movie/TV aliases by their canonical TMDB ID.
    private static func deduplicatedSearchResults(_ results: [TMDBSearchResult]) -> [TMDBSearchResult] {
        var seenMediaIDs = Set<String>()
        var seenAnimeTitles = Set<String>()

        return results.filter { result in
            if result.isAnime {
                // An anime may also arrive through the generic TMDB TV lane.
                // Its TMDB show ID is still canonical across both search lanes.
                guard seenMediaIDs.insert("tv-\\(result.id)").inserted else { return false }

                let identityKey: String
                if let aniListID = result.animeIdentitySeed?.anilistId, aniListID > 0 {
                    identityKey = "anime-anilist-\\(aniListID)"
                } else if let malID = result.animeIdentitySeed?.malId, malID > 0 {
                    identityKey = "anime-mal-\\(malID)"
                } else if let kitsuID = result.animeIdentitySeed?.kitsuId, kitsuID > 0 {
                    identityKey = "anime-kitsu-\\(kitsuID)"
                } else {
                    identityKey = "anime-tmdb-\\(result.id)"
                }

                guard seenMediaIDs.insert(identityKey).inserted else { return false }

                let normalizedTitle = result.displayTitle
                    .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                    .components(separatedBy: CharacterSet.alphanumerics.inverted)
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                if !normalizedTitle.isEmpty,
                   !seenAnimeTitles.insert(normalizedTitle).inserted {
                    return false
                }
                return true
            }

            let mediaKind = result.isMovie ? "movie" : "tv"
            return seenMediaIDs.insert("\\(mediaKind)-\\(result.id)").inserted
        }
    }

    private func performSearch(force: Bool = false) {
        pendingSearchTask?.cancel()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        if !force && query.caseInsensitiveCompare(lastSubmittedSearchQuery) == .orderedSame { return }

        searchRequestSerial += 1
        let serial = searchRequestSerial
        lastSubmittedSearchQuery = query
        let mediaTypes: [String]
        switch searchFilter {
        case .all: mediaTypes = ["anime", "movie", "series"]
        case .movies: mediaTypes = ["movie"]
        case .tvShows: mediaTypes = ["series"]
        case .anime: mediaTypes = ["anime"]
        }
        isLoading = true
        errorMessage = nil
        activeSearchTask?.cancel()
        activeSearchTask = Task {
            let response = await EclipseServerCatalogService.shared.search(
                query: query,
                mediaTypes: mediaTypes
            )
            await MainActor.run {
                guard serial == searchRequestSerial else { return }
                // TMDB and AniList/MyDubList apply the active search eligibility
                // rules before the result page is presented.
                let uniqueResults = Self.deduplicatedSearchResults(response.results)
                self.searchResults = uniqueResults
                self.cachedCatalogResults = uniqueResults
                if response.isPartial {
                    Logger.shared.log(
                        "Search returned partial server catalogue data: \(response.warnings.joined(separator: ", "))",
                        type: "Catalog"
                    )
                }
                self.errorMessage = response.succeeded ? nil
                    : "TMDB or the anime metadata provider is temporarily unavailable. Try again shortly."
                self.isLoading = false
                self.activeSearchTask = nil
                if response.succeeded && !response.results.isEmpty { self.addToSearchHistory(query) }
            }
        }
    }

#if os(tvOS)
    private func restoredTVResultFocus(
        previousID: String?,
        previousResults: [TMDBSearchResult],
        nextResults: [TMDBSearchResult]
    ) -> String? {
        guard let previousID else { return nil }
        if nextResults.contains(where: { $0.stableIdentity == previousID }) {
            return previousID
        }
        guard !nextResults.isEmpty else { return nil }
        let previousIndex = previousResults.firstIndex(where: { $0.stableIdentity == previousID }) ?? 0
        return nextResults[min(previousIndex, nextResults.count - 1)].stableIdentity
    }
#endif
}

private enum BrowseMediaType: String, CaseIterable, Identifiable {
    case movie = "Movies"
    case tv = "TV Shows"
    case anime = "Anime"

    // Stable persistence identifiers must not depend on user-facing labels.
    var storageKey: String {
        switch self {
        case .movie: return "movie"
        case .tv: return "tv"
        case .anime: return "anime"
        }
    }

    static func fromStorageKey(_ value: String) -> BrowseMediaType? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "movie", "movies": return .movie
        case "tv", "tv shows", "series": return .tv
        case "anime", "animes": return .anime
        default: return nil
        }
    }

    static func available(hideMovies: Bool) -> [BrowseMediaType] {
        allCases.filter { !hideMovies || $0 != .movie }
    }

    var id: String { rawValue }

    var tmdbValue: String {
        switch self {
        case .movie:
            return "movie"
        case .tv, .anime:
            return "tv"
        }
    }

    var isAnime: Bool {
        self == .anime
    }

    var genres: [BrowseGenre] {
        switch self {
        case .movie:
            return BrowseGenre.movieGenres
        case .tv:
            return BrowseGenre.tvGenres
        case .anime:
            return BrowseGenre.animeGenres
        }
    }

    var countries: [BrowseCountry] {
        isAnime ? BrowseCountry.animeCountries : BrowseCountry.all
    }
}

private enum BrowseSort: String, CaseIterable, Identifiable {
    case popularity = "popularity.desc"
    case newest = "newest"
    case oldest = "oldest"
    case rank = "vote_average.desc"
    case title = "title.asc"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .popularity:
            return "Most Popular"
        case .newest:
            return "Newest"
        case .oldest:
            return "Oldest"
        case .rank:
            return "Rank"
        case .title:
            return "Title A-Z"
        }
    }

    func tmdbValue(for mediaType: BrowseMediaType) -> String {
        switch self {
        case .popularity:
            return "popularity.desc"
        case .newest:
            return mediaType.tmdbValue == "tv" ? "first_air_date.desc" : "primary_release_date.desc"
        case .oldest:
            return mediaType.tmdbValue == "tv" ? "first_air_date.asc" : "primary_release_date.asc"
        case .rank:
            return "vote_average.desc"
        case .title:
            return mediaType.tmdbValue == "tv" ? "name.asc" : "original_title.asc"
        }
    }

}

enum BrowseDiscoverRatingPolicy {
    static func minimumVoteCount(isRankSort: Bool, minimumRating _: Double) -> Int? {
        isRankSort ? 100 : nil
    }
}

enum BrowseAgeRating: String, Codable, CaseIterable, Identifiable {
    case all
    case general
    case teen
    case mature
    case adult

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            return "Any Age Rating"
        case .general:
            return "All Ages (G / U)"
        case .teen:
            return "Up to 14 (PG-13 / TV-14)"
        case .mature:
            return "Up to 17 (R / TV-MA)"
        case .adult:
            return "18+ Only"
        }
    }

    func includes(_ rating: MaturityRating?, hasExplicitContent: Bool = false) -> Bool {
        guard self != .all else { return true }
        if hasExplicitContent {
            guard rating == nil || rating == .unknown || rating == .adult else { return false }
            return self == .adult
        }
        guard let rating, rating != .unknown else { return false }

        switch self {
        case .all:
            return true
        case .general:
            return rating == .general
        case .teen:
            return rating <= .teen
        case .mature:
            return rating <= .mature
        case .adult:
            return rating == .adult
        }
    }
}

enum BrowseAnimeClassifier {
    private static let originCountries: Set<String> = ["JP", "CN", "KR", "TW"]
    private static let originalLanguages: Set<String> = ["ja", "zh", "ko"]

    private enum Classification: Equatable {
        case anime
        case nonAnime

        case unknownAnimation
    }

    static func isAnime(_ result: TMDBSearchResult) -> Bool {
        // Browse already queries TV animation with anime country/language
        // constraints. Some TMDB rows omit originCountry/originalLanguage;
        // classify those as unknown animation rather than silently dropping
        // every result from an otherwise valid Anime Browse page.
        classification(for: result) != .nonAnime
    }

    static func shouldIncludeInTV(_ result: TMDBSearchResult) -> Bool {
        // Do not discard animation rows from the TV catalog when TMDB omits
        // both originCountry and originalLanguage. Only exclude confirmed anime;
        // incomplete metadata must not collapse the TV catalog to a few titles.
        classification(for: result) != .anime
    }

    private static func classification(for result: TMDBSearchResult) -> Classification {
        if result.isAnimeHint == true {
            return .anime
        }
        guard result.mediaType == "tv" else { return .nonAnime }

        guard result.genreIds?.contains(16) == true else { return .nonAnime }

        if let origins = result.originCountry, !origins.isEmpty {
            return origins.contains(where: originCountries.contains) ? .anime : .nonAnime
        }

        if let language = result.originalLanguage?.lowercased(), !language.isEmpty {
            return originalLanguages.contains(language) ? .anime : .nonAnime
        }

        // TMDB often omits originCountry/originalLanguage. Keep the row
        // eligible for both browse surfaces until its origin is verified:
        // Anime Browse is already constrained to animation, while TV Browse
        // must not silently lose every metadata-incomplete animated series.
        return .unknownAnimation
    }
}

struct BrowseFilterConfiguration: Codable, Equatable {
    var selectedGenreKeys: [String]
    var excludedGenreKeys: [String]
    var selectedYears: [Int]
    var excludedYears: [Int]
    var selectedCountryCodes: [String]
    var sortRawValue: String
    var minimumRating: Double
    var ageRatingRawValue: String
    var showsUpcomingOnly: Bool? = nil

    func sanitized(
        validGenreKeys: Set<String>,
        validCountryCodes: Set<String>,
        validYearRange: ClosedRange<Int>
    ) -> BrowseFilterConfiguration {
        let selectedGenres = Set(selectedGenreKeys).intersection(validGenreKeys)
        let excludedGenres = Set(excludedGenreKeys)
            .intersection(validGenreKeys)
            .subtracting(selectedGenres)
        let selectedYearSet = Set(selectedYears.filter(validYearRange.contains))
        let excludedYearSet = Set(excludedYears.filter(validYearRange.contains))
            .subtracting(selectedYearSet)
        let countries = Set(selectedCountryCodes.map { $0.uppercased() })
            .intersection(validCountryCodes)
        let boundedMinimumRating = minimumRating.isFinite
            ? min(max(minimumRating, 0), 10)
            : 0

        return BrowseFilterConfiguration(
            selectedGenreKeys: selectedGenres.sorted(),
            excludedGenreKeys: excludedGenres.sorted(),
            selectedYears: selectedYearSet.sorted(),
            excludedYears: excludedYearSet.sorted(),
            selectedCountryCodes: countries.sorted(),
            sortRawValue: BrowseSort(rawValue: sortRawValue)?.rawValue ?? BrowseSort.popularity.rawValue,
            minimumRating: boundedMinimumRating,
            ageRatingRawValue: BrowseAgeRating(rawValue: ageRatingRawValue)?.rawValue ?? BrowseAgeRating.all.rawValue,
            showsUpcomingOnly: showsUpcomingOnly
        )
    }
}

struct BrowseFilterPreferences: Codable, Equatable {
    static let storageKey = "browseFilterPreferences"

    let mediaTypeRawValue: String
    let configurationsByMediaType: [String: BrowseFilterConfiguration]

    private enum CodingKeys: String, CodingKey {
        case mediaTypeRawValue
        case configurationsByMediaType
        case selectedGenreKeys
        case excludedGenreKeys
        case selectedYears
        case excludedYears
        case selectedCountryCode
        case sortRawValue
        case minimumRating
        case animeAgeRatingRawValue
    }

    init(
        mediaTypeRawValue: String,
        configurationsByMediaType: [String: BrowseFilterConfiguration]
    ) {
        self.mediaTypeRawValue = mediaTypeRawValue
        self.configurationsByMediaType = configurationsByMediaType
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let storedMediaType = try container.decodeIfPresent(String.self, forKey: .mediaTypeRawValue)
            ?? BrowseMediaType.movie.storageKey
        mediaTypeRawValue = BrowseMediaType.fromStorageKey(storedMediaType)?.storageKey
            ?? storedMediaType.lowercased()

        if let configurations = try container.decodeIfPresent(
            [String: BrowseFilterConfiguration].self,
            forKey: .configurationsByMediaType
        ) {
            // Migrate old display-label keys ("Movies", "TV Shows", "Anime")
            // to stable lowercase keys without losing any saved category.
            var normalized: [String: BrowseFilterConfiguration] = [:]
            for key in configurations.keys.sorted() {
                guard let configuration = configurations[key] else { continue }
                if let mediaType = BrowseMediaType.fromStorageKey(key) {
                    let canonical = mediaType.storageKey
                    if normalized[canonical] == nil || key == canonical {
                        normalized[canonical] = configuration
                    }
                } else {
                    normalized[key] = configuration
                }
            }
            configurationsByMediaType = normalized
            return
        }

        let legacyCountry = try container.decodeIfPresent(String.self, forKey: .selectedCountryCode) ?? ""
        let legacyAgeRating = try container.decodeIfPresent(String.self, forKey: .animeAgeRatingRawValue)
        let excludesAdultAnime = legacyAgeRating == "excludeAdults"
        let legacyMediaTypeKey = BrowseMediaType.fromStorageKey(mediaTypeRawValue)?.storageKey ?? mediaTypeRawValue
        var migrated: [String: BrowseFilterConfiguration] = [
            legacyMediaTypeKey: BrowseFilterConfiguration(
                selectedGenreKeys: try container.decodeIfPresent([String].self, forKey: .selectedGenreKeys) ?? [],
                excludedGenreKeys: try container.decodeIfPresent([String].self, forKey: .excludedGenreKeys) ?? [],
                selectedYears: try container.decodeIfPresent([Int].self, forKey: .selectedYears) ?? [],
                excludedYears: try container.decodeIfPresent([Int].self, forKey: .excludedYears) ?? [],
                selectedCountryCodes: legacyCountry.isEmpty ? [] : [legacyCountry],
                sortRawValue: try container.decodeIfPresent(String.self, forKey: .sortRawValue)
                    ?? BrowseSort.popularity.rawValue,
                minimumRating: try container.decodeIfPresent(Double.self, forKey: .minimumRating) ?? 0,
                ageRatingRawValue: legacyMediaTypeKey == BrowseMediaType.anime.storageKey && excludesAdultAnime
                    ? BrowseAgeRating.mature.rawValue
                    : BrowseAgeRating.all.rawValue
            )
        ]
        if excludesAdultAnime, legacyMediaTypeKey != BrowseMediaType.anime.storageKey {
            migrated[BrowseMediaType.anime.storageKey] = BrowseFilterConfiguration(
                selectedGenreKeys: [],
                excludedGenreKeys: [],
                selectedYears: [],
                excludedYears: [],
                selectedCountryCodes: ["JP"],
                sortRawValue: BrowseSort.popularity.rawValue,
                minimumRating: 0,
                ageRatingRawValue: BrowseAgeRating.mature.rawValue
            )
        }
        configurationsByMediaType = migrated
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mediaTypeRawValue, forKey: .mediaTypeRawValue)
        try container.encode(configurationsByMediaType, forKey: .configurationsByMediaType)
    }

    static func load(profile id: UUID) -> BrowseFilterPreferences? {
        guard let data = ProfileSettingsStore.shared.store(for: id).data(forKey: storageKey) else {
            return nil
        }
        return try? JSONDecoder().decode(BrowseFilterPreferences.self, from: data)
    }
}

private struct BrowseGenre: Identifiable, Hashable {
    let id: String
    let name: String
    let tmdbGenreID: Int?
    let keyword: String?

    init(id: Int, name: String) {
        self.id = "tmdb-\(id)"
        self.name = name
        self.tmdbGenreID = id
        self.keyword = nil
    }

    init(animeGenre name: String) {
        let key = name.lowercased().replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: "'", with: "")
        self.id = "anime-genre-\(key)"
        self.name = name
        self.tmdbGenreID = nil
        self.keyword = nil
    }

    // TMDB groups TV fantasy and science-fiction under genre 10765.
    // Keep the choices independently selectable in the Browse UI.
    init(tvGenre name: String, tmdbGenreID: Int? = 10765) {
        let key = name.lowercased().replacingOccurrences(of: " ", with: "-")
        self.id = "tv-genre-\(key)"
        self.name = name
        self.tmdbGenreID = tmdbGenreID
        self.keyword = nil
    }

    init(keyword: String, name: String) {
        self.id = "keyword-\(keyword)"
        self.name = name
        self.tmdbGenreID = nil
        self.keyword = keyword
    }

    static let movieGenres: [BrowseGenre] = [
        BrowseGenre(id: 28, name: "Action"),
        BrowseGenre(id: 12, name: "Adventure"),
        BrowseGenre(id: 16, name: "Animation"),
        BrowseGenre(id: 35, name: "Comedy"),
        BrowseGenre(id: 80, name: "Crime"),
        BrowseGenre(id: 99, name: "Documentary"),
        BrowseGenre(id: 18, name: "Drama"),
        BrowseGenre(id: 10751, name: "Family"),
        BrowseGenre(id: 14, name: "Fantasy"),
        BrowseGenre(id: 36, name: "History"),
        BrowseGenre(id: 27, name: "Horror"),
        BrowseGenre(id: 10402, name: "Music"),
        BrowseGenre(id: 9648, name: "Mystery"),
        BrowseGenre(id: 10749, name: "Romance"),
        BrowseGenre(id: 878, name: "Sci-Fi"),
        BrowseGenre(id: 10770, name: "TV Movie"),
        BrowseGenre(id: 53, name: "Thriller"),
        BrowseGenre(id: 10752, name: "War"),
        BrowseGenre(id: 37, name: "Western")
    ]

    static let tvGenres: [BrowseGenre] = [
        BrowseGenre(tvGenre: "Action", tmdbGenreID: nil),
        BrowseGenre(tvGenre: "Adventure", tmdbGenreID: nil),
        BrowseGenre(id: 16, name: "Animation"),
        BrowseGenre(id: 35, name: "Comedy"),
        BrowseGenre(id: 80, name: "Crime"),
        BrowseGenre(id: 99, name: "Documentary"),
        BrowseGenre(id: 18, name: "Drama"),
        BrowseGenre(id: 10751, name: "Family"),
        BrowseGenre(id: 10762, name: "Kids"),
        BrowseGenre(id: 9648, name: "Mystery"),
        BrowseGenre(id: 10763, name: "News"),
        BrowseGenre(id: 10764, name: "Reality"),
        BrowseGenre(tvGenre: "Fantasy"),
        BrowseGenre(tvGenre: "Sci-Fi"),
        BrowseGenre(id: 10766, name: "Soap"),
        BrowseGenre(id: 10767, name: "Talk"),
        BrowseGenre(id: 10768, name: "War & Politics"),
        BrowseGenre(tvGenre: "History", tmdbGenreID: nil),
        BrowseGenre(tvGenre: "Romance", tmdbGenreID: nil),
        BrowseGenre(id: 37, name: "Western")
    ]

    // Union of AniList genre taxonomy and MyAnimeList genre taxonomy.
    // These are matched only against AniList/MAL anime metadata on the server.
    static let animeGenres: [BrowseGenre] = [
        BrowseGenre(animeGenre: "Action"),
        BrowseGenre(animeGenre: "Adventure"),
        BrowseGenre(animeGenre: "Avant Garde"),
        BrowseGenre(animeGenre: "Award Winning"),
        BrowseGenre(animeGenre: "Boys' Love"),
        BrowseGenre(animeGenre: "Comedy"),
        BrowseGenre(animeGenre: "Drama"),
        BrowseGenre(animeGenre: "Ecchi"),
        BrowseGenre(animeGenre: "Fantasy"),
        BrowseGenre(animeGenre: "Girls' Love"),
        BrowseGenre(animeGenre: "Gourmet"),
        BrowseGenre(animeGenre: "Horror"),
        BrowseGenre(animeGenre: "Historical"),
        // AniList classifies Isekai as a tag rather than a genre. The keyword
        // initializer routes include/exclude selections to tag_in/tag_not_in.
        BrowseGenre(keyword: "Isekai", name: "Isekai"),
        BrowseGenre(keyword: "Harem", name: "Harem"),
        BrowseGenre(animeGenre: "Josei"),
        BrowseGenre(animeGenre: "Mahou Shoujo"),
        BrowseGenre(animeGenre: "Mythology"),
        BrowseGenre(animeGenre: "Mecha"),
        BrowseGenre(animeGenre: "Music"),
        BrowseGenre(animeGenre: "Mystery"),
        BrowseGenre(animeGenre: "Psychological"),
        BrowseGenre(animeGenre: "Romance"),
        BrowseGenre(animeGenre: "Sci-Fi"),
        BrowseGenre(animeGenre: "Slice of Life"),
        BrowseGenre(animeGenre: "Sports"),
        BrowseGenre(animeGenre: "Supernatural"),
        BrowseGenre(animeGenre: "Super Power"),
        BrowseGenre(animeGenre: "Shounen"),
        BrowseGenre(animeGenre: "School"),
        BrowseGenre(animeGenre: "Vampire"),
        BrowseGenre(animeGenre: "Anime Movies"),
        BrowseGenre(animeGenre: "Suspense"),
        BrowseGenre(animeGenre: "Thriller"),
    ]
}

private struct BrowseCountry: Identifiable, Hashable {
    let code: String
    let name: String

    var id: String { code }

    static let all: [BrowseCountry] = [
        BrowseCountry(code: "US", name: "United States"),
        BrowseCountry(code: "JP", name: "Japan"),
        BrowseCountry(code: "KR", name: "South Korea"),
        BrowseCountry(code: "GB", name: "United Kingdom"),
        BrowseCountry(code: "CA", name: "Canada"),
        BrowseCountry(code: "FR", name: "France"),
        BrowseCountry(code: "DE", name: "Germany"),
        BrowseCountry(code: "CN", name: "China"),
        BrowseCountry(code: "IN", name: "India"),
        BrowseCountry(code: "ES", name: "Spain"),
        BrowseCountry(code: "MX", name: "Mexico"),
        BrowseCountry(code: "BR", name: "Brazil"),
        BrowseCountry(code: "AU", name: "Australia"),
        BrowseCountry(code: "TH", name: "Thailand")
    ]

    static let animeCountries: [BrowseCountry] = [
        BrowseCountry(code: "JP", name: "Japan"),
        BrowseCountry(code: "CN", name: "China"),
        BrowseCountry(code: "KR", name: "South Korea"),
        BrowseCountry(code: "TW", name: "Taiwan")
    ]
}

struct BrowseMediaView: View {
    private let settingsOnly: Bool
    @AppStorage("mediaColumnsPortrait") private var mediaColumnsPortrait: Int = 3
    @AppStorage("mediaColumnsLandscape") private var mediaColumnsLandscape: Int = 5
#if os(tvOS)
    @AppStorage("tvCardDensity") private var tvCardDensity = "standard"
#endif
    @AppStorage("tmdbLanguage") private var selectedLanguage = "en-US"
    @AppStorage("hideMoviesBrowsingSection") private var hideMoviesBrowsingSection = false

    @State private var mediaType: BrowseMediaType
    @State private var filterConfigurations: [BrowseMediaType: BrowseFilterConfiguration]
    @State private var showingFilters = false
    @State private var expandedFilterMenu: String?
    @State private var results: [TMDBSearchResult] = []
    // Keep an independent in-memory session for each Browse category. Switching
    // TV/Anime/Movies restores already-loaded pages immediately instead of
    // issuing the same catalogue requests again.
    @StateObject private var browseSessionCache = BrowseSessionCache.shared
    // Retain server pages for pagination and per-category session caching.
    @State private var unfilteredResults: [TMDBSearchResult] = []
    @State private var currentPage = 1
    @State private var hasMorePages = true
    @State private var emptyAutoFillBatches = 0
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var requestSerial = 0
    @State private var loadTask: Task<Void, Never>?
    @State private var activeBrowseLoadPage: Int?
    @State private var activeBrowseLoadReplacesResults = false
    @State private var interruptedBrowseLoad: (page: Int, replacing: Bool)?
    @State private var failedBrowseLoad: (page: Int, replacing: Bool)?
    @State private var browseQueryGeneration = UUID()
    @State private var lastBrowseCatalogSettingsSignature = ""

    @State private var filterOwner: UUID

    @State private var profileAppliedMediaType: BrowseMediaType?

    @StateObject private var tmdbService = TMDBService.shared
    @StateObject private var contentFilter = TMDBContentFilter.shared
    @StateObject private var glassAppearance = LiquidGlassAppearanceSettings.shared
    @StateObject private var accentColorManager = AccentColorManager.shared
    @Environment(\.eclipseVerticalSizeClass) private var verticalSizeClass

    private struct RestoredBrowseFilters {
        let mediaType: BrowseMediaType
        let configurations: [BrowseMediaType: BrowseFilterConfiguration]
    }

    private struct BrowseSessionSnapshot {
        let signature: String
        let results: [TMDBSearchResult]
        let unfilteredResults: [TMDBSearchResult]
        let currentPage: Int
        let hasMorePages: Bool
    }

    @MainActor
    private final class BrowseSessionCache: ObservableObject {
        static let shared = BrowseSessionCache()
        @Published var sessions: [BrowseMediaType: BrowseSessionSnapshot] = [:]
    }

    private func browseSessionSignature(
        for mediaType: BrowseMediaType,
        configuration: BrowseFilterConfiguration
    ) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let filterData = (try? encoder.encode(configuration)).map {
            $0.base64EncodedString()
        } ?? ""
        return [
            ProfileManager.shared.activeProfileID.uuidString,
            mediaType.rawValue,
            selectedLanguage,
            browseCatalogSettingsSignature,
            filterData
        ].joined(separator: "|")
    }

    private func saveBrowseSession(for mediaType: BrowseMediaType) {
        let configuration = filterConfigurations[mediaType]
            ?? Self.defaultConfiguration(for: mediaType)
        guard !results.isEmpty || !unfilteredResults.isEmpty else { return }
        browseSessionCache.sessions[mediaType] = BrowseSessionSnapshot(
            signature: browseSessionSignature(for: mediaType, configuration: configuration),
            results: results,
            unfilteredResults: unfilteredResults,
            currentPage: currentPage,
            hasMorePages: hasMorePages
        )
    }

    private func restoreBrowseSession(for mediaType: BrowseMediaType) -> Bool {
        let configuration = filterConfigurations[mediaType]
            ?? Self.defaultConfiguration(for: mediaType)
        guard let cached = browseSessionCache.sessions[mediaType],
              cached.signature == browseSessionSignature(for: mediaType, configuration: configuration),
              !cached.results.isEmpty else {
            browseSessionCache.sessions.removeValue(forKey: mediaType)
            return false
        }

        results = cached.results
        unfilteredResults = cached.unfilteredResults
        currentPage = cached.currentPage
        hasMorePages = cached.hasMorePages
        isLoading = false
        errorMessage = nil
        failedBrowseLoad = nil
        interruptedBrowseLoad = nil
        return true
    }

    private var browseCatalogSettingsSignature: String {
        let defaults = ProfileSettingsStore.active
        let keys = defaults.dictionaryRepresentation().keys
            .filter { $0.hasPrefix("catalog") }
            .sorted()
        let catalogValues = keys.map { key in
            "\(key)=\(String(describing: defaults.object(forKey: key) ?? "<unset>"))"
        }.joined(separator: "|")
        let dubLanguages = MyDubListDubFilter.shared.selectedLanguages.sorted().joined(separator: ",")
        // These profile content settings are read by currentPreferences but
        // live outside the catalog* key namespace. Include them so changing
        // them invalidates the saved Browse session and forces a new request.
        let filterHorror = TMDBContentFilter.shared.filterHorror
        let kidsMode = ProfileManager.shared.isKidsModeActive
        let profileID = ProfileManager.shared.activeProfileID
        let browsePreferences = BrowseFilterPreferences.load(profile: ProfileManager.shared.activeProfileID)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let browseFilterData = (try? encoder.encode(browsePreferences))?.base64EncodedString() ?? ""
        return "\(profileID)|\(catalogValues)|filterHorror=\(filterHorror)|kidsMode=\(kidsMode)|myDubListSelectedLanguages=\(dubLanguages)|browseFilters=\(browseFilterData)"
    }

    private func handleBrowseCatalogSettingsChange(metadataOnly: Bool = false) {
        guard !settingsOnly else {
            lastBrowseCatalogSettingsSignature = browseCatalogSettingsSignature
            return
        }
        if metadataOnly {
            // A provider lookup completed after the initial metadata deadline.
            // Re-run the current page with warmed caches; this is not a user
            // preference change and must not be discarded by the signature guard.
            reloadResults()
            return
        }
        let signature = browseCatalogSettingsSignature
        guard signature != lastBrowseCatalogSettingsSignature else { return }
        lastBrowseCatalogSettingsSignature = signature

        // The Settings screen owns a separate BrowseMediaView instance. It
        // persists its TV/Anime genre selections and broadcasts a change, but
        // this already-open Browse view previously refreshed using its stale
        // in-memory filterConfigurations. Reload the profile snapshot before
        // issuing the live TMDB/AniList request so each media type sends its own latest
        // includeGenre/excludeGenre values to the provider.
        let restored = Self.restoredFilters(for: filterOwner)
        filterConfigurations = restored.configurations
        reloadResults()
    }

    private static func defaultConfiguration(for mediaType: BrowseMediaType) -> BrowseFilterConfiguration {
        let selectedGenres: [String]
        let excludedGenres: [String]
        switch mediaType {
        case .movie:
            selectedGenres = ["tmdb-14"] // Fantasy
            excludedGenres = ["tmdb-99", "tmdb-10402", "tmdb-37"] // Documentary, Music, Western
        case .tv:
            // Keep Browse broad by default. Genre constraints are user-selected
            // refinements, not mandatory defaults that hide most TMDB series.
            selectedGenres = []
            excludedGenres = []
        case .anime:
            // Harem is excluded by default to preserve the standing content
            // preference, but remains user-controllable through Include/Exclude.
            selectedGenres = []
            excludedGenres = ["keyword-harem"]
        }

        let defaultMinimumRating: Double
        switch mediaType {
        case .movie: defaultMinimumRating = 6
        case .tv, .anime: defaultMinimumRating = 0
        }

        return BrowseFilterConfiguration(
            selectedGenreKeys: selectedGenres,
            excludedGenreKeys: excludedGenres,
            selectedYears: [],
            excludedYears: [],
            selectedCountryCodes: [],
            sortRawValue: BrowseSort.newest.rawValue,
            minimumRating: defaultMinimumRating,
            ageRatingRawValue: BrowseAgeRating.all.rawValue
        )
    }

    private static func migratingPreviousDefault(
        _ configuration: BrowseFilterConfiguration,
        for mediaType: BrowseMediaType
    ) -> BrowseFilterConfiguration {
        let broadDefault = defaultConfiguration(for: mediaType)
        var previousDefault = broadDefault
        previousDefault.minimumRating = 6
        if mediaType == .tv {
            previousDefault.selectedGenreKeys = ["tmdb-10765"]
            previousDefault.excludedGenreKeys = [
                "tmdb-99", "tmdb-10762", "tmdb-10763",
                "tmdb-10764", "tmdb-10767", "tmdb-37"
            ]
        }
        if configuration == previousDefault { return broadDefault }

        // Migrate the restrictive defaults used by the previous Browse build.
        // They were automatically selected, not a user request to limit every
        // TV shelf to Fantasy+Sci-Fi or to hide Isekai/Slice-of-Life/Harem/Music.
        var migrated = configuration
        if mediaType == .tv,
           Set(configuration.selectedGenreKeys) == Set(["tmdb-14", "tmdb-878"]),
           Set(configuration.excludedGenreKeys) == Set(["tmdb-99", "tmdb-10762", "tmdb-10763"]) {
            // Preserve a user's year/country/rating/sort choices while removing
            // the old automatically-selected genre gates that hid most series.
            migrated.selectedGenreKeys = []
            migrated.excludedGenreKeys = []
        }
        if mediaType == .anime,
           configuration.selectedGenreKeys.isEmpty,
           Set(configuration.excludedGenreKeys) == Set([
               "tmdb-10762", "keyword-isekai", "keyword-slice of life",
               "keyword-harem", "keyword-music"
           ]) {
            // Remove the previous broad app-imposed exclusions while retaining
            // the user's standing Harem exclusion.
            migrated.excludedGenreKeys = ["keyword-harem"]
        }
        return migrated
    }

    private static func sanitizedConfiguration(
        _ configuration: BrowseFilterConfiguration,
        for mediaType: BrowseMediaType
    ) -> BrowseFilterConfiguration {
        return configuration.sanitized(
            validGenreKeys: Set(mediaType.genres.map(\.id)),
            validCountryCodes: Set(mediaType.countries.map(\.code)),
            validYearRange: AppCalendar.mediaYearRange()
        )
    }

    private static func restoredFilters(for profile: UUID) -> RestoredBrowseFilters {
        let preferences = BrowseFilterPreferences.load(profile: profile)
        let restoredMediaType = preferences
            .flatMap { BrowseMediaType.fromStorageKey($0.mediaTypeRawValue) }
            ?? .movie

        var configurations: [BrowseMediaType: BrowseFilterConfiguration] = [:]
        for mediaType in BrowseMediaType.allCases {
            let stored = preferences?.configurationsByMediaType[mediaType.storageKey]
                ?? preferences?.configurationsByMediaType[mediaType.rawValue]
                ?? defaultConfiguration(for: mediaType)
            let migrated = migratingPreviousDefault(stored, for: mediaType)
            configurations[mediaType] = sanitizedConfiguration(migrated, for: mediaType)
        }

        return RestoredBrowseFilters(
            mediaType: restoredMediaType,
            configurations: configurations
        )
    }

    init(settingsOnly: Bool = false, preloadMediaType: String? = nil) {
        self.settingsOnly = settingsOnly
        let owner = ProfileManager.shared.activeProfileID
        let restored = Self.restoredFilters(for: owner)
        let initialType = preloadMediaType.flatMap { BrowseMediaType.fromStorageKey($0) } ?? restored.mediaType

        _filterOwner = State(initialValue: owner)
        _mediaType = State(initialValue: initialType)
        _filterConfigurations = State(initialValue: restored.configurations)
    }

    private var currentFilters: BrowseFilterConfiguration {
        filterConfigurations[mediaType] ?? Self.defaultConfiguration(for: mediaType)
    }

    private var selectedGenreKeys: Set<String> { Set(currentFilters.selectedGenreKeys) }
    private var excludedGenreKeys: Set<String> { Set(currentFilters.excludedGenreKeys) }
    private var selectedYears: Set<Int> { Set(currentFilters.selectedYears) }
    private var excludedYears: Set<Int> { Set(currentFilters.excludedYears) }
    private var selectedCountryCodes: Set<String> { Set(currentFilters.selectedCountryCodes) }
    private var sort: BrowseSort { BrowseSort(rawValue: currentFilters.sortRawValue) ?? .popularity }

    /// Re-sort the complete set of pages already received by the client.
    /// A later page may contain a newer release than an earlier page, so the
    /// visible grid must not rely solely on provider page order.
    private var chronologicallyOrderedResults: [TMDBSearchResult] {
        guard sort == .newest || sort == .oldest else { return results }
        let ascending = (currentFilters.showsUpcomingOnly ?? false) || sort == .oldest
        return results.enumerated().sorted { left, right in
            func dateKey(_ result: TMDBSearchResult) -> String? {
                let raw = mediaType.tmdbValue == "tv" || mediaType.isAnime
                    ? (result.firstAirDate ?? result.releaseDate)
                    : (result.releaseDate ?? result.firstAirDate)
                guard let raw, raw.count >= 4 else { return nil }
                let key = String(raw.prefix(10))
                let pattern = key.count == 4 ? #"^\d{4}$"# : #"^\d{4}-\d{2}-\d{2}$"#
                return key.range(of: pattern, options: .regularExpression) == nil ? nil : key
            }
            let leftDate = dateKey(left.element)
            let rightDate = dateKey(right.element)
            switch (leftDate, rightDate) {
            case let (lhs?, rhs?) where lhs != rhs:
                return ascending ? lhs < rhs : lhs > rhs
            case (_?, nil): return true
            case (nil, _?): return false
            default: return left.offset < right.offset
            }
        }.map(\.element)
    }
    private var minimumRating: Double { currentFilters.minimumRating }
    private var ageRating: BrowseAgeRating {
        BrowseAgeRating(rawValue: currentFilters.ageRatingRawValue) ?? .all
    }

    private var columnsCount: Int {
#if os(tvOS)
        switch tvCardDensity {
        case "spacious": return 4
        case "compact": return 6
        default: return 5
        }
#elseif os(macOS)
        max(2, Int((EclipseViewport.bounds.width - 280) / 190))
#else
        if UIDevice.current.userInterfaceIdiom == .pad {
            let screen = UIApplication.shared.connectedScenes
                .compactMap({ ($0 as? UIWindowScene)?.screen })
                .first
            let width = screen?.bounds.width ?? 1024
            let height = screen?.bounds.height ?? 768
            return width > height ? mediaColumnsLandscape : mediaColumnsPortrait
        } else {
            return verticalSizeClass == .compact ? mediaColumnsLandscape : mediaColumnsPortrait
        }
#endif
    }

    private var gridColumns: [GridItem] {
#if os(tvOS)
        Array(repeating: GridItem(.flexible(), spacing: 16), count: SearchGridLayoutPolicy.columnCount(columnsCount))
#elseif os(macOS)
        [GridItem(.adaptive(minimum: 154, maximum: 210), spacing: 20)]
#else
        if isIPad {
            return [GridItem(.adaptive(minimum: 154, maximum: 190), spacing: 24)]
        }
        return Array(repeating: GridItem(.flexible(), spacing: 16), count: SearchGridLayoutPolicy.columnCount(columnsCount))
#endif
    }

    private var availableYears: [Int] {
        Array(AppCalendar.mediaYearRange().reversed())
    }

    private var selectedGenreName: String {
        let selectedNames = mediaType.genres
            .filter { selectedGenreKeys.contains($0.id) }
            .map(\.name)
        return selectionSummary(values: selectedNames, emptyTitle: mediaType.isAnime ? "Any Anime Genre" : "Any Genre")
    }

    private var excludedGenreName: String {
        let excludedNames = mediaType.genres
            .filter { excludedGenreKeys.contains($0.id) }
            .map(\.name)
        return selectionSummary(values: excludedNames, emptyTitle: "None")
    }

    private var selectedYearName: String {
        let years = selectedYears
            .sorted(by: >)
            .map(String.init)
        let summary = selectionSummary(values: years, emptyTitle: "Any Year")
        return currentFilters.showsUpcomingOnly == true ? "Upcoming" : summary
    }

    private var excludedYearName: String {
        let years = excludedYears
            .sorted(by: >)
            .map(String.init)
        return selectionSummary(values: years, emptyTitle: "None")
    }

    private var selectedCountryName: String {
        let countryNames = mediaType.countries
            .filter { selectedCountryCodes.contains($0.code) }
            .map(\.name)
        return selectionSummary(values: countryNames, emptyTitle: "Any Country")
    }

    private var hasActiveFilters: Bool {
        !selectedGenreKeys.isEmpty
            || !excludedGenreKeys.isEmpty
            || !selectedYears.isEmpty
            || !excludedYears.isEmpty
            || !selectedCountryCodes.isEmpty
            || sort != .popularity
            || minimumRating > 0
            || ageRating != .all
            || currentFilters.showsUpcomingOnly == true
    }

    private var activeFilterCount: Int {
        var count = 0
        if !selectedGenreKeys.isEmpty { count += 1 }
        if !excludedGenreKeys.isEmpty { count += 1 }
        if !selectedYears.isEmpty { count += 1 }
        if !excludedYears.isEmpty { count += 1 }
        if !selectedCountryCodes.isEmpty { count += 1 }
        if sort != .popularity { count += 1 }
        if minimumRating > 0 { count += 1 }
        if ageRating != .all { count += 1 }
        if currentFilters.showsUpcomingOnly == true { count += 1 }
        return count
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if settingsOnly {
                    filterPanel
                } else {
                    mediaTypeSelector
                }

                if !settingsOnly {
                    if isLoading && results.isEmpty {
                        loadingState
                    } else if let errorMessage, results.isEmpty {
                        errorState(errorMessage)
                    } else if results.isEmpty {
                        emptyState
                    } else {
                        resultsGrid
                    }
                }
            }
            .padding()
        }
        .navigationTitle(settingsOnly ? "Browsing Filters" : "Browse")
#if os(iOS)
        .navigationBarTitleDisplayMode(.large)
#endif
#if !os(tvOS)
        .sheet(isPresented: $showingFilters) {
            filterSheet
        }
#endif
        .eclipseBackground()
        .onAppear {
            let currentSignature = browseCatalogSettingsSignature
            let settingsChangedWhileAway = !lastBrowseCatalogSettingsSignature.isEmpty
                && lastBrowseCatalogSettingsSignature != currentSignature
            lastBrowseCatalogSettingsSignature = currentSignature
            if !settingsOnly, hideMoviesBrowsingSection, mediaType == .movie {
                mediaType = .tv
            }
            guard !settingsOnly else { return }
            // Content/production/age/runtime settings can be edited in another
            // Settings screen while Browse is off-screen. Some of those
            // profile-scoped UserDefaults writes do not emit the notification
            // observed below, so compare the saved signature on reappearance
            // before restoring the old Browse session.
            if settingsChangedWhileAway {
                reloadResults()
            } else if let interrupted = interruptedBrowseLoad {
                interruptedBrowseLoad = nil
                loadPage(interrupted.page, replacing: interrupted.replacing)
            } else if results.isEmpty && !isLoading {
                // A recreated Browse view may have lost its local @State while
                // the shared category snapshot is still valid. Restore it
                // before issuing another request; this avoids a blank grid
                // during tab/detail navigation and preserves the page cursor.
                if !restoreBrowseSession(for: mediaType) {
                    reloadResults()
                }
            }
        }
        .onDisappear {
            // Keep every category's complete loaded session in the shared
            // cache when leaving Browse for Details, Downloads, Settings or
            // another root section. Let the bounded in-flight server request
            // finish so navigation does not cancel it (HTTP 499) and discard
            // a page the user was already waiting for.
            saveBrowseSession(for: mediaType)
        }
        .onReceive(browseSessionCache.$sessions) { sessions in
            // A Browse view can be recreated while its previous instance is
            // still finishing a request. Publish that completed page into the
            // new view instead of leaving it stuck on the older cached batch.
            // A stale session snapshot must never cancel an active page request.
            // During pagination, another Browse instance can publish an older
            // snapshot with a larger count than the currently displayed batch.
            // Restoring it mid-request makes the newly loaded page disappear and
            // moves the visible catalogue back to its previous cursor.
            guard !isLoading, activeBrowseLoadPage == nil else { return }
            let configuration = filterConfigurations[mediaType]
                ?? Self.defaultConfiguration(for: mediaType)
            guard let cached = sessions[mediaType],
                  cached.signature == browseSessionSignature(for: mediaType, configuration: configuration),
                  cached.results.count > results.count else { return }
            loadTask?.cancel()
            requestSerial += 1
            loadTask = nil
            activeBrowseLoadPage = nil
            activeBrowseLoadReplacesResults = false
            results = cached.results
            unfilteredResults = cached.unfilteredResults
            currentPage = cached.currentPage
            hasMorePages = cached.hasMorePages
            isLoading = false
            errorMessage = nil
            failedBrowseLoad = nil
            interruptedBrowseLoad = nil
        }
        .onChangeComp(of: mediaType) { oldMediaType, newMediaType in
            if settingsOnly {
                persistFilters(filterConfigurations)
                return
            }
            // Snapshot the category being left before changing the active
            // selection. Completed pages remain available in memory.
            if let oldMediaType {
                saveBrowseSession(for: oldMediaType)
            }

            loadTask?.cancel()
            loadTask = nil
            activeBrowseLoadPage = nil
            requestSerial += 1
            browseQueryGeneration = UUID()
            isLoading = false
            errorMessage = nil
            failedBrowseLoad = nil
            interruptedBrowseLoad = nil

            if profileAppliedMediaType == newMediaType {
                profileAppliedMediaType = nil
                results.removeAll(keepingCapacity: true)
                unfilteredResults.removeAll(keepingCapacity: true)
                currentPage = 1
                hasMorePages = true
                reloadResults()
                return
            }

            persistFilters(filterConfigurations)
            if !restoreBrowseSession(for: newMediaType) {
                results.removeAll(keepingCapacity: true)
                unfilteredResults.removeAll(keepingCapacity: true)
                currentPage = 1
                hasMorePages = true
                reloadResults()
            }
        }
        .onChangeComp(of: selectedLanguage) { _, _ in
            reloadResults()
        }
        .onChangeComp(of: hideMoviesBrowsingSection) { _, hidden in
            guard !settingsOnly, hidden, mediaType == .movie else { return }
            mediaType = .tv
        }
        .onReceive(NotificationCenter.default.publisher(for: .activeProfileDidChange)) { _ in
            applyProfileChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: TMDBContentFilter.catalogFiltersDidChangeNotification)) { notification in
            handleBrowseCatalogSettingsChange(
                metadataOnly: notification.userInfo?["metadataOnly"] as? Bool == true
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            if !settingsOnly, hideMoviesBrowsingSection, mediaType == .movie {
                mediaType = .tv
            }
            handleBrowseCatalogSettingsChange()
        }
    }

    private var mediaTypeSelector: some View {
        Picker("Type", selection: $mediaType) {
            ForEach(settingsOnly ? BrowseMediaType.allCases : BrowseMediaType.available(hideMovies: hideMoviesBrowsingSection)) { type in
                Text(type.rawValue).tag(type)
            }
        }
        .pickerStyle(.segmented)
        .tint(accentColorManager.currentAccentColor)
        .padding(4)
        .background(
            glassAppearance.darkBarColor.opacity(0.42),
            in: Capsule()
        )
    }

    private var filterChipsGrid: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: isTvOS ? 420 : 132), spacing: isTvOS ? 20 : 10, alignment: .leading)],
                alignment: .leading,
                spacing: isTvOS ? 20 : 10
            ) {
                genreMenu
                excludedGenreMenu
                yearMenu
                excludedYearMenu
                countryMenu
                sortMenu
                ratingMenu
                ageRatingMenu

                if hasActiveFilters {
                    resetFiltersButton
                }
            }

            if let expandedFilterMenu {
                filterOptionsPanel(for: expandedFilterMenu)
                    .transition(
                        .opacity
                            .combined(with: .move(edge: .top))
                            .combined(with: .scale(scale: 0.98, anchor: .top))
                    )
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: expandedFilterMenu)
    }

    private func filterMenuButton(
        _ key: String,
        title: String,
        value: String,
        systemImage: String
    ) -> some View {
        Button {
            expandedFilterMenu = expandedFilterMenu == key ? nil : key
        } label: {
            filterChip(title: title, value: value, systemImage: systemImage)
                .overlay(alignment: .topTrailing) {
                    if expandedFilterMenu == key {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundColor(.accentColor)
                            .padding(7)
                    }
                }
        }
        .buttonStyle(PlainButtonStyle())
        .accessibilityAddTraits(expandedFilterMenu == key ? .isSelected : [])
    }

    @ViewBuilder
    private func filterOptionsPanel(for key: String) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                switch key {
                case "genres":
                    filterOption("Any Genre", selected: selectedGenreKeys.isEmpty) {
                        updateCurrentFilters { $0.selectedGenreKeys = [] }
                    }
                    ForEach(mediaType.genres) { genre in
                        filterOption(genre.name, selected: selectedGenreKeys.contains(genre.id)) {
                            toggleGenre(genre)
                        }
                    }
                case "excludedGenres":
                    filterOption("Exclude None", selected: excludedGenreKeys.isEmpty) {
                        updateCurrentFilters { $0.excludedGenreKeys = [] }
                    }
                    ForEach(mediaType.genres) { genre in
                        filterOption(genre.name, selected: excludedGenreKeys.contains(genre.id)) {
                            toggleGenre(genre, excluded: true)
                        }
                    }
                case "years":
                    filterOption("Any Year", selected: selectedYears.isEmpty && currentFilters.showsUpcomingOnly != true) {
                        updateCurrentFilters {
                            $0.selectedYears = []
                            $0.showsUpcomingOnly = false
                        }
                    }
                    filterOption("Upcoming (announced date)", selected: currentFilters.showsUpcomingOnly == true) {
                        updateCurrentFilters {
                            $0.selectedYears = []
                            $0.showsUpcomingOnly = true
                        }
                    }
                    ForEach(availableYears, id: \.self) { year in
                        filterOption(String(year), selected: selectedYears.contains(year)) {
                            toggleYear(year)
                        }
                    }
                case "excludedYears":
                    filterOption("Exclude None", selected: excludedYears.isEmpty) {
                        updateCurrentFilters { $0.excludedYears = [] }
                    }
                    ForEach(availableYears, id: \.self) { year in
                        filterOption(String(year), selected: excludedYears.contains(year)) {
                            toggleYear(year, excluded: true)
                        }
                    }
                case "countries":
                    filterOption("Any Country", selected: selectedCountryCodes.isEmpty) {
                        updateCurrentFilters { $0.selectedCountryCodes = [] }
                    }
                    ForEach(mediaType.countries) { country in
                        filterOption(country.name, selected: selectedCountryCodes.contains(country.code)) {
                            toggleCountry(country)
                        }
                    }
                case "sort":
                    ForEach(BrowseSort.allCases) { option in
                        filterOption(option.title, selected: sort == option) {
                            updateCurrentFilters { $0.sortRawValue = option.rawValue }
                        }
                    }
                case "rating":
                    filterOption("Any Rating", selected: minimumRating == 0) {
                        updateCurrentFilters { $0.minimumRating = 0 }
                    }
                    ForEach([5, 6, 7, 8, 9], id: \.self) { star in
                        filterOption("\(star)+ Stars", selected: Int(minimumRating) == star) {
                            updateCurrentFilters { $0.minimumRating = Double(star) }
                        }
                    }
                case "ageRating":
                    ForEach(BrowseAgeRating.allCases) { option in
                        filterOption(option.title, selected: ageRating == option) {
                            updateCurrentFilters { $0.ageRatingRawValue = option.rawValue }
                        }
                    }
                default:
                    EmptyView()
                }
            }
            .padding(8)
        }
        .frame(maxHeight: 280)
        .applyLiquidGlassBackground(
            cornerRadius: 14,
            fallbackFill: glassAppearance.browseFilterOptionsColor.opacity(0.48),
            glassTint: glassAppearance.browseFilterOptionsColor.opacity(0.34)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        }
        .accessibilityIdentifier("browse.filterOptions.\(key)")
    }

    private func filterOption(
        _ title: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(title)
                    .foregroundColor(.primary)
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.accentColor)
                }
            }
            .font(.subheadline)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }

    private var filterPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            mediaTypeSelector
            filterChipsGrid
        }
    }

    private var filterButton: some View {
        Button {
            showingFilters = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: hasActiveFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .font(.system(size: 16, weight: .semibold))

                Text("Filters")
                    .font(.subheadline.weight(.semibold))

                if activeFilterCount > 0 {
                    Text("\(activeFilterCount)")
                        .font(.caption2.weight(.bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor))
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.secondary)
            }
            .foregroundColor(.primary)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .background(glassAppearance.browseFilterButtonColor.opacity(0.46))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(PlainButtonStyle())
    }

    private var filterSheet: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    filterChipsGrid
                }
                .padding()
            }
            .navigationTitle("Filters")
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { showingFilters = false }
                }
            }
            .eclipseBackground()
        }
#if os(iOS)
        .providerNavigationStyle()
#endif
    }

    private var genreMenu: some View {
        filterMenuButton("genres", title: mediaType.isAnime ? "Anime Genres" : "Genres", value: selectedGenreName, systemImage: "theatermasks.fill")
    }

    private var excludedGenreMenu: some View {
        filterMenuButton("excludedGenres", title: "Exclude Genres", value: excludedGenreName, systemImage: "theatermasks")
    }

    private var yearMenu: some View {
        filterMenuButton("years", title: "Year", value: selectedYearName, systemImage: "calendar")
    }

    private var excludedYearMenu: some View {
        filterMenuButton("excludedYears", title: "Exclude Years", value: excludedYearName, systemImage: "calendar.badge.minus")
    }

    private var countryMenu: some View {
        filterMenuButton("countries", title: "Countries", value: selectedCountryName, systemImage: "globe")
    }

    private var sortMenu: some View {
        filterMenuButton("sort", title: "Order", value: sort.title, systemImage: "arrow.up.arrow.down")
    }

    private var minimumRatingLabel: String {
        minimumRating > 0 ? "\(Int(minimumRating))+ Stars" : "Any Rating"
    }

    private var ratingMenu: some View {
        filterMenuButton("rating", title: "Rating", value: minimumRatingLabel, systemImage: "star.fill")
    }

    private var ageRatingMenu: some View {
        filterMenuButton("ageRating", title: "Age Rating", value: ageRating.title, systemImage: "18.circle")
    }

    private var resetFiltersButton: some View {
        Button(action: resetFilters) {
            Label("Reset", systemImage: "arrow.counterclockwise")
                .font(.subheadline.weight(.semibold))
#if !os(tvOS)
                .foregroundColor(.primary)
#endif
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
#if !os(tvOS)

                .background(Color.primary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
#endif
        }
#if os(tvOS)
        .buttonStyle(.bordered)
#else
        .buttonStyle(PlainButtonStyle())
#endif
    }

    private var loadingState: some View {
        VStack(spacing: 10) {
            EclipseLoadingIndicator()
                .scaleEffect(1.2)

            Text("Loading...")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .imageScale(.large)
                .font(.system(size: 52))
                .foregroundColor(.orange)

            Text("Unable to Load")
                .font(.title3.weight(.semibold))

            Text(message)
                .font(.body)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            Button("Try Again") {
                retryBrowseLoad()
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 70)
        .padding(.horizontal)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.grid.2x2")
                .imageScale(.large)
                .font(.system(size: 52))
                .foregroundColor(.secondary)

            Text("No Results")
                .font(.title3.weight(.semibold))
                .foregroundColor(.secondary)

        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }

    private var resultsGrid: some View {
        // Prefetch from the final visible cards only. Avoid a separate eager
        // sentinel that can start pagination while the grid is still at the top.
        VStack(spacing: 0) {
            LazyVGrid(columns: gridColumns, spacing: isIPad ? 24 : 16) {
                ForEach(chronologicallyOrderedResults, id: \.stableIdentity) { result in
                    SearchResultCard(result: result)
                        .onAppear {
                            // Start the next server batch before the user reaches the
                            // absolute end of a 50-title page. This avoids a dead pause
                            // while the final row is on screen and re-arms after each page.
                            if chronologicallyOrderedResults.count >= 6,
                               chronologicallyOrderedResults.suffix(6).contains(where: { $0.stableIdentity == result.stableIdentity }) {
                                loadNextPage()
                            }
                        }
                }
            }
            // Appending a page or replacing a poster with provider artwork must
            // not animate the grid's layout. Stable card IDs plus fixed poster
            // geometry keep the visible rows anchored while images resolve.
            .transaction { transaction in
                transaction.animation = nil
                transaction.disablesAnimations = true
            }

            // The final visible cards above are the sole prefetch trigger.
            // A separate eager Color.clear sentinel can receive onAppear while
            // the user is still at the top of a long grid, causing requests to
            // race through exhausted TMDB pages and briefly replace the grid
            // with an empty state.

            if isLoading && !results.isEmpty {
                HStack(spacing: 10) {
                    EclipseLoadingIndicator()
                    Text("Loading more titles…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Loading more Browse titles")
            }

            if let errorMessage {
                HStack(spacing: 10) {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button("Retry") { retryBrowseLoad() }
                        .font(.caption.weight(.semibold))
                        .disabled(isLoading || !hasMorePages)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 12)
            }

        }
        .padding(.top, 4)
    }

    private func filterChip(title: String, value: String, systemImage: String) -> some View {
        HStack(spacing: isTvOS ? 14 : 8) {
            Image(systemName: systemImage)
                .font(.system(size: isTvOS ? 26 : 13, weight: .semibold))

            VStack(alignment: .leading, spacing: isTvOS ? 4 : 1) {
                Text(title)
                    .font(isTvOS ? .system(size: 26) : .caption2)
                    .foregroundColor(.secondary)

                Text(value)
                    .font(isTvOS ? .system(size: 30, weight: .semibold) : .subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
            }

            Image(systemName: "chevron.down")
                .font(.system(size: isTvOS ? 18 : 10, weight: .bold))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, isTvOS ? 24 : 12)
        .frame(maxWidth: .infinity, minHeight: isTvOS ? 96 : 48, alignment: .leading)
        .background(glassAppearance.browseFilterChipColor.opacity(0.46))
        .clipShape(RoundedRectangle(cornerRadius: isTvOS ? 18 : 10, style: .continuous))
    }


    private func updateCurrentFilters(_ update: (inout BrowseFilterConfiguration) -> Void) {
        var updated = currentFilters
        update(&updated)
        updated = Self.sanitizedConfiguration(updated, for: mediaType)

        var nextConfigurations = filterConfigurations
        nextConfigurations[mediaType] = updated
        filterConfigurations = nextConfigurations
        persistFilters(nextConfigurations, saving: mediaType)
        // Settings-only Browse filters must also notify the active Browse
        // surfaces so their next server request carries the new configuration.
        NotificationCenter.default.post(name: TMDBContentFilter.catalogFiltersDidChangeNotification, object: nil)
        if !settingsOnly { reloadResults() }
    }

    private func resetFilters() {
        var nextConfigurations = filterConfigurations
        nextConfigurations[mediaType] = Self.defaultConfiguration(for: mediaType)
        filterConfigurations = nextConfigurations
        persistFilters(nextConfigurations, saving: mediaType)
        // Settings-only Browse filters must also notify the active Browse
        // surfaces so their next server request carries the new configuration.
        NotificationCenter.default.post(name: TMDBContentFilter.catalogFiltersDidChangeNotification, object: nil)
        if !settingsOnly { reloadResults() }
    }

    private func applyProfileChange() {
        let owner = ProfileManager.shared.activeProfileID
        guard owner != filterOwner else {
            if !settingsOnly { reloadResults() }
            return
        }
        filterOwner = owner
        let restored = Self.restoredFilters(for: owner)
        filterConfigurations = restored.configurations
        if mediaType != restored.mediaType {
            profileAppliedMediaType = restored.mediaType
            mediaType = restored.mediaType
        }
        if !settingsOnly { reloadResults() }
    }

    private func persistFilters(
        _ configurations: [BrowseMediaType: BrowseFilterConfiguration],
        saving changedCategory: BrowseMediaType? = nil
    ) {
        let owner = filterOwner
        let store = ProfileSettingsStore.shared.store(for: owner)
        // Merge with disk state rather than trusting a possibly stale SwiftUI
        // snapshot. An edit writes only its own category; all other categories
        // remain exactly as previously saved.
        var configurationsByMediaType = BrowseFilterPreferences.load(profile: owner)?.configurationsByMediaType ?? [:]
        for category in BrowseMediaType.allCases where configurationsByMediaType[category.storageKey] == nil {
            configurationsByMediaType[category.storageKey] =
                configurations[category] ?? Self.defaultConfiguration(for: category)
        }
        if let changedCategory, let changed = configurations[changedCategory] {
            configurationsByMediaType[changedCategory.storageKey] = changed
        }
        let preferences = BrowseFilterPreferences(
            mediaTypeRawValue: mediaType.storageKey,
            configurationsByMediaType: configurationsByMediaType
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(preferences) else { return }
        store.set(data, forKey: BrowseFilterPreferences.storageKey)
    }

    private func reloadResults() {
        // A deliberate refresh/filter change invalidates only this category.
        // Other category sessions remain reusable if their signatures match.
        browseSessionCache.sessions.removeValue(forKey: mediaType)
        interruptedBrowseLoad = nil
        failedBrowseLoad = nil
        requestSerial += 1
        browseQueryGeneration = UUID()
        currentPage = 1
        hasMorePages = true
        // Retain the last successful page while the new category/filter query
        // loads. Clearing both arrays here made category switches flash an
        // empty state and could make the segmented control feel unresponsive.
        // loadPage(replacing: true) replaces the retained content atomically
        // when the new response and filters are ready.
        errorMessage = nil
        loadPage(1, replacing: true)
    }

    private func cancelBrowseLoad() {
        if let page = activeBrowseLoadPage {
            // Browse cancels in-flight requests when navigating to a detail
            // page or another tab. Remember the exact page and whether it was
            // replacing the query so returning to Browse can resume without
            // silently leaving a partial/stale result set behind.
            interruptedBrowseLoad = (page, activeBrowseLoadReplacesResults)
        }
        activeBrowseLoadPage = nil
        requestSerial += 1
        browseQueryGeneration = UUID()
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
    }


    private func loadNextPage() {
        guard !isLoading, hasMorePages else { return }
        // A user-initiated retry/scroll gets a fresh bounded auto-fill budget.
        emptyAutoFillBatches = 0
        loadPage(currentPage + 1, replacing: false)
    }

    private func retryBrowseLoad() {
        guard !isLoading else { return }
        if let failedBrowseLoad {
            loadPage(failedBrowseLoad.page, replacing: failedBrowseLoad.replacing)
        } else {
            reloadResults()
        }
    }

    private func loadPage(_ page: Int, replacing: Bool) {
        requestSerial += 1
        let serial = requestSerial
        loadTask?.cancel()
        let browseMediaType = self.mediaType
        let mediaType = browseMediaType.tmdbValue
        let isAnime = browseMediaType.isAnime
        let selectedGenres = browseMediaType.genres.filter { selectedGenreKeys.contains($0.id) }
        let excludedGenres = browseMediaType.genres.filter { excludedGenreKeys.contains($0.id) }
        let years = selectedYears.sorted(by: >)
        let excludedYears = self.excludedYears
        let countries = selectedCountryCodes.sorted()
        let sort = self.sort
        let minimumRating = self.minimumRating
        let ageRating = self.ageRating
        let upcomingOnly = currentFilters.showsUpcomingOnly == true
        let existingRawResults = replacing ? [] : unfilteredResults
        activeBrowseLoadPage = page
        activeBrowseLoadReplacesResults = replacing
        failedBrowseLoad = nil
        if replacing {
            browseQueryGeneration = UUID()
            emptyAutoFillBatches = 0
        }
        let queryGeneration = browseQueryGeneration
        isLoading = true
        errorMessage = nil

        let task = Task {
            do {
                var accumulatedPageResults: [TMDBSearchResult] = []
                var lastSuccessfulPage = page - 1
                var nextPage = page
                var hasMoreAfterBatch = true
                var pagesScanned = 0
                var failedPage: Int?

                // Scan a bounded TMDB window before publishing a batch. This
                // matters most for anime, where exact AniList identity and
                // MyDubList qualification can reject many rows on each page.
                let maximumPagesPerTrigger = 3

                while pagesScanned < maximumPagesPerTrigger && hasMoreAfterBatch {
                    try Task.checkCancellation()
                    let pageResult: BrowsePageResult
                    do {
                        pageResult = try await fetchDiscoverPage(
                            mediaType: mediaType,
                            isAnime: isAnime,
                            genres: selectedGenres,
                            excludedGenres: excludedGenres,
                            years: years,
                            upcomingOnly: upcomingOnly,
                            excludedYears: excludedYears,
                            originCountries: countries,
                            sort: sort,
                            minimumRating: minimumRating,
                            page: nextPage,
                            ageRating: ageRating,
                            onPartialResults: { partialResults in
                                // English/Spanish TMDB results have already passed
                                // provider-side filters and unsupported metadata checks.
                                // Publish these verified rows while Cuevana resolves
                                // foreign-language candidates in the background.
                                guard serial == requestSerial else { return }
                                results = deduplicatedServerResults(results + partialResults)
                            }
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if pagesScanned == 0 { throw error }
                        failedPage = nextPage
                        break
                    }

                    pagesScanned += 1
                    lastSuccessfulPage = nextPage
                    accumulatedPageResults.append(contentsOf: pageResult.results)

                    // The website can return valid catalogue cards that
                    // fail TMDB identity matching. Trust its source-page
                    // continuation signal even when this mapped page is empty.
                    hasMoreAfterBatch = pageResult.hasMore

                    // TMDB returns 20 rows per page. Continue across a
                    // bounded three-page window so strict MyDubList title
                    // qualification does not make a Browse batch look empty
                    // or leave only one matching anime visible at a time.
                    if !hasMoreAfterBatch || accumulatedPageResults.count >= (isAnime ? 12 : 60) {
                        break
                    }
                    nextPage += 1
                }

                try Task.checkCancellation()
                let serverResults = deduplicatedServerResults(existingRawResults + accumulatedPageResults)
                let existingBrowseKeys = Set(existingRawResults.map { "\($0.mediaType):\($0.id)" })
                let newlyFetchedServerResults = serverResults.filter {
                    !existingBrowseKeys.contains("\($0.mediaType):\($0.id)")
                }
                // The live TMDB browse pipeline has already applied the user's
                // production, runtime, age, rating, year, country and genre rules
                // before returning this page. Do not pass these live TMDB/AniList
                // rows through the retired server-catalogue pending-metadata gate.
                let eligibleServerResults = deduplicatedServerResults(existingRawResults + newlyFetchedServerResults)

                await MainActor.run {
                    guard serial == requestSerial else { return }
                    loadTask = nil
                    activeBrowseLoadPage = nil

                    unfilteredResults = eligibleServerResults
                    results = eligibleServerResults

                    Task(priority: .utility) {
                        await SearchResultTitleLogoCache.shared.prefetch(results: accumulatedPageResults)
                    }

                    currentPage = lastSuccessfulPage
                    // Keep the server continuation cursor available for retry
                    // whenever another page exists.
                    hasMorePages = hasMoreAfterBatch
                    if let failedPage {
                        failedBrowseLoad = (page: failedPage, replacing: false)
                        errorMessage = "Couldn't load more results. Check your connection and try again."
                    } else {
                        failedBrowseLoad = nil
                        errorMessage = nil
                    }
                    saveBrowseSession(for: browseMediaType)
                    isLoading = false

                    if failedPage == nil,
                       BrowsePaginationPolicy.shouldAutoFill(
                         resultCount: results.count,
                         hasMore: hasMorePages,
                         completedBatches: emptyAutoFillBatches,
                         isAnime: browseMediaType.isAnime
                        ) {
                        // Fill the requested Browse page progressively.
                        // Publish every successful batch immediately, then fetch
                        // the next one in the background while results remain
                        // below the target. The server's hasMore flag is the
                        // authoritative end-of-catalogue signal.
                        emptyAutoFillBatches += 1
                        loadPage(currentPage + 1, replacing: false)
                    } else {
                        emptyAutoFillBatches = 0
                    }

                    // Canonical identity and artwork remain server-owned. The only local work
                    // above is the bounded completion of server-marked metadata fields.

                }
            } catch {
                await MainActor.run {
                    guard serial == requestSerial else { return }
                    loadTask = nil
                    activeBrowseLoadPage = nil
                    isLoading = false
                    guard !(error is CancellationError),
                          (error as? URLError)?.code != .cancelled else { return }
                    failedBrowseLoad = (page: page, replacing: replacing)
                    errorMessage = error.localizedDescription
                }
            }
        }
        loadTask = task
    }

    private func selectionSummary(values: [String], emptyTitle: String) -> String {
        guard let firstValue = values.first else {
            return emptyTitle
        }

        if values.count == 1 {
            return firstValue
        }

        if values.count == 2 {
            return "\(firstValue), \(values[1])"
        }

        return "\(firstValue) +\(values.count - 1)"
    }

    private func toggleGenre(_ genre: BrowseGenre) {
        toggleGenre(genre, excluded: false)
    }

    private func toggleGenre(_ genre: BrowseGenre, excluded: Bool) {
        let genreKey = genre.id
        updateCurrentFilters { filters in
            var selected = Set(filters.selectedGenreKeys)
            var excludedGenres = Set(filters.excludedGenreKeys)

            if excluded {
                if excludedGenres.contains(genreKey) {
                    excludedGenres.remove(genreKey)
                } else {
                    excludedGenres.insert(genreKey)
                    selected.remove(genreKey)
                }
            } else if selected.contains(genreKey) {
                selected.remove(genreKey)
            } else {
                selected.insert(genreKey)
                excludedGenres.remove(genreKey)
            }

            filters.selectedGenreKeys = selected.sorted()
            filters.excludedGenreKeys = excludedGenres.sorted()
        }
    }

    private func toggleYear(_ year: Int) {
        toggleYear(year, excluded: false)
    }

    private func toggleYear(_ year: Int, excluded: Bool) {
        updateCurrentFilters { filters in
            var selected = Set(filters.selectedYears)
            var excludedYearSet = Set(filters.excludedYears)

            if excluded {
                if excludedYearSet.contains(year) {
                    excludedYearSet.remove(year)
                } else {
                    excludedYearSet.insert(year)
                    selected.remove(year)
                }
            } else if selected.contains(year) {
                selected.remove(year)
            } else {
                selected.insert(year)
                excludedYearSet.remove(year)
            }

            filters.selectedYears = selected.sorted()
            filters.excludedYears = excludedYearSet.sorted()
            if !excluded {
                filters.showsUpcomingOnly = false
            }
        }
    }

    private func toggleCountry(_ country: BrowseCountry) {
        updateCurrentFilters { filters in
            var countries = Set(filters.selectedCountryCodes)
            if countries.contains(country.code) {
                countries.remove(country.code)
            } else {
                countries.insert(country.code)
            }
            filters.selectedCountryCodes = countries.sorted()
        }
    }

    private struct BrowsePageResult {
        let results: [TMDBSearchResult]
        let hasMore: Bool
    }

    private func fetchAnimeProviderBrowsePage(
        genres: [BrowseGenre],
        excludedGenres: [BrowseGenre],
        years: [Int],
        upcomingOnly: Bool,
        excludedYears: Set<Int>,
        originCountries: [String],
        sort: BrowseSort,
        minimumRating: Double,
        page: Int,
        ageRating: BrowseAgeRating,
        onPartialResults: (@MainActor ([TMDBSearchResult]) -> Void)? = nil
    ) async throws -> BrowsePageResult {
        // Anime Browse is sourced and filtered by the anime metadata provider.
        let selectedGenres = genres.filter { $0.keyword == nil }.map(\.name)
        let excludedGenreNames = excludedGenres.filter { $0.keyword == nil }.map(\.name)
        let selectedKeywords = genres.compactMap(\.keyword)
        let excludedKeywords = excludedGenres.compactMap(\.keyword)
        let countries = originCountries.isEmpty ? ["JP", "CN", "KR", "TW"] : originCountries

        let providerSort: String
        switch sort {
        case .popularity: providerSort = "POPULARITY_DESC"
        case .newest: providerSort = "START_DATE_DESC"
        case .oldest: providerSort = "START_DATE"
        case .rank: providerSort = "SCORE_DESC"
        case .title: providerSort = "TITLE_ROMAJI"
        }

        let filters: [String: Any] = [
            "animeGenres": selectedGenres,
            "excludedAnimeGenres": excludedGenreNames,
            "animeKeywords": selectedKeywords,
            "excludedAnimeKeywords": excludedKeywords,
            "selectedYears": years,
            "excludedYears": Array(excludedYears).sorted(),
            "originCountries": countries,
            "minimumReleaseYear": 1994,
            "minimumRating": max(6.0, minimumRating),
            "browseAgeRating": ageRating.rawValue,
            "upcomingOnly": upcomingOnly,
            "animeSort": providerSort,
            "minimumRuntimeMinutes": 20
        ]

        let kind: AniListService.AniListCatalogKind
        switch sort {
        case .rank: kind = .topRated
        case .newest, .oldest, .title: kind = .popular
        case .popularity: kind = .trending
        }

        // MyDubList is the title-level English/Spanish qualification gate only.
        // Refresh its snapshot concurrently with the anime provider request so
        // a cold launch does not pay for two serial network round trips.
        let animeBrowseStartedAt = ProcessInfo.processInfo.systemUptime
        let hasSnapshot = MyDubListDubFilter.shared.prepareCachedSnapshot()
        let myDubListRefreshStartedAt = ProcessInfo.processInfo.systemUptime
        let myDubListRefreshTask: Task<Bool, Never>? = hasSnapshot ? nil : Task {
            await MyDubListDubFilter.shared.refresh()
        }
        let providerStartedAt = ProcessInfo.processInfo.systemUptime
        async let providerPageRequest = AnimeMetadataService.shared.fetchAnimeCatalogPageWithMAL(
            kind, page: page, limit: 12, tmdbService: tmdbService, filters: filters
        )
        guard let providerPage = await providerPageRequest else {
            myDubListRefreshTask?.cancel()
            throw URLError(.cannotLoadFromNetwork)
        }
        let providerDuration = ProcessInfo.processInfo.systemUptime - providerStartedAt
        // Never hold the first page open for a cold MyDubList download.
        // Use the cached snapshot if present; otherwise the dub verdict is
        // unknown for this page while the refresh continues in the background.
        let myDubListSnapshotReady = hasSnapshot
            || MyDubListDubFilter.shared.isReadyForCurrentSelection()
        let myDubListRefreshDuration: TimeInterval = myDubListSnapshotReady && !hasSnapshot
            ? ProcessInfo.processInfo.systemUptime - myDubListRefreshStartedAt
            : 0

        let qualificationStartedAt = ProcessInfo.processInfo.systemUptime
        // AniList is the anime identity authority, but AniMap can resolve a
        // TMDB target with a stale or incorrect media mapping. Require a real
        // AniList ID and TMDB's Animation genre for every card before display.
        let qualified = providerPage.results
            .filter {
                AnimeBrowseEligibilityPolicy.includes(
                    mediaType: $0.mediaType,
                    genreIDs: $0.genreIds,
                    hasAnimeIdentity: ($0.animeIdentitySeed?.anilistId ?? 0) > 0
                )
            }
            .filter { !myDubListSnapshotReady || MyDubListDubFilter.shared.shouldInclude($0) }
            .map { $0.withAnimeHint(true) }
        let qualificationDuration = ProcessInfo.processInfo.systemUptime - qualificationStartedAt
        #if DEBUG
        let totalDuration = ProcessInfo.processInfo.systemUptime - animeBrowseStartedAt
        print("[AnimeBrowsePerformance] page=\(page) providerResults=\(providerPage.results.count) qualified=\(qualified.count) total=\(String(format: "%.2f", totalDuration))s provider=\(String(format: "%.2f", providerDuration))s myDubListRefresh=\(String(format: "%.2f", myDubListRefreshDuration))s qualification=\(String(format: "%.2f", qualificationDuration))s cacheSnapshot=\(hasSnapshot)")
        #endif
        return BrowsePageResult(results: qualified, hasMore: providerPage.hasMore)
    }

    private func fetchDiscoverPage(
        mediaType: String,
        isAnime: Bool,
        genres: [BrowseGenre],
        excludedGenres: [BrowseGenre],
        years: [Int],
        upcomingOnly: Bool,
        excludedYears: Set<Int>,
        originCountries: [String],
        sort: BrowseSort,
        minimumRating: Double,
        page: Int,
        ageRating: BrowseAgeRating,
        onPartialResults: (([TMDBSearchResult]) async -> Void)? = nil
    ) async throws -> BrowsePageResult {
        let browsePageStartedAt = Date()
        var cuevanaDuration: TimeInterval = 0
        var animeIdentityDuration: TimeInterval = 0
        var animeRatingDuration: TimeInterval = 0
        var earlyEligibleResults: [TMDBSearchResult] = []
        if isAnime {
            return try await fetchAnimeProviderBrowsePage(
                genres: genres, excludedGenres: excludedGenres, years: years,
                upcomingOnly: upcomingOnly, excludedYears: excludedYears,
                originCountries: originCountries, sort: sort,
                minimumRating: minimumRating, page: page, ageRating: ageRating
            )
        }

        // TMDB applies every discovery filter it supports. Only filters that
        // cannot be represented by a single discover request (for example,
        // selecting multiple individual years) are completed locally below.
        let directGenreIDs = genres.compactMap(\.tmdbGenreID)
        let directExcludedGenreIDs = excludedGenres.compactMap(\.tmdbGenreID)
        let requestedYears = years
        let effectiveCountries = originCountries
        let countriesForTMDB = effectiveCountries
        let requiredGenreIDs: [Int] = []
        let tmdbSortValue = sort.tmdbValue(for: mediaType == "tv" ? .tv : .movie)
        let voteCountFloor = upcomingOnly
            ? nil
            : BrowseDiscoverRatingPolicy.minimumVoteCount(
                isRankSort: sort == .rank,
                minimumRating: minimumRating
            )
        let ratingFloor: Double? = upcomingOnly || minimumRating <= 0 ? nil : minimumRating
        func discoverFromTMDB(
            originalLanguage: String?,
            excludedOriginalLanguages: [String] = []
        ) async throws -> (results: [TMDBSearchResult], hasMore: Bool) {
            try await tmdbService.discoverMedia(
                mediaType: mediaType,
                genreIds: Array(Set(directGenreIDs)).sorted(),
                requiredGenreIds: requiredGenreIDs,
                excludedGenreIds: Array(Set(directExcludedGenreIDs)).sorted(),
                year: requestedYears.count == 1 ? requestedYears.first : nil,
                dateGte: upcomingOnly ? Self.todayDateString() : "1994-01-01",
                originCountries: countriesForTMDB,
                originalLanguage: originalLanguage,
                excludedOriginalLanguages: excludedOriginalLanguages,
                withType: mediaType == "tv" ? "2|4" : nil,
                // TMDB owns all supported filters, including runtime and one
                // original language per request. English and Spanish are
                // unioned from two TMDB requests rather than filtered locally.
                minimumRuntimeMinutes: 20,
                certificationCountry: isAnime ? nil : "US",
                certificationGte: isAnime ? nil : Self.minimumTMDBCertification(mediaType: mediaType),
                certificationLte: isAnime ? nil : (mediaType == "tv" ? "TV-MA" : "NC-17"),
                sortBy: tmdbSortValue,
                minimumVoteCount: voteCountFloor,
                voteAverageGte: ratingFloor,
                page: page
            )
        }

        let discovered: (results: [TMDBSearchResult], hasMore: Bool)
        if !isAnime && !upcomingOnly {
            // Keep the native English/Spanish discovery requests and the
            // non-English/non-Spanish Cuevana-qualified request concurrent.
            async let english = discoverFromTMDB(originalLanguage: "en")
            async let spanish = discoverFromTMDB(originalLanguage: "es")
            async let otherLanguages = discoverFromTMDB(
                originalLanguage: nil,
                excludedOriginalLanguages: ["en", "es"]
            )
            let (englishPage, spanishPage) = try await (english, spanish)
            let earlyCombined = Self.sortTMDBBrowseResults(
                englishPage.results + spanishPage.results,
                mediaType: mediaType,
                sortBy: tmdbSortValue
            )
            let selectedYearSet = Set(requestedYears)
            let earlyFiltered = earlyCombined.filter { result in
                let rawDate = mediaType == "tv"
                    ? (result.firstAirDate ?? result.releaseDate)
                    : (result.releaseDate ?? result.firstAirDate)
                let releaseYear = rawDate.flatMap { Int($0.prefix(4)) }
                if !selectedYearSet.isEmpty, selectedYearSet.count > 1 {
                    guard let releaseYear, selectedYearSet.contains(releaseYear) else { return false }
                }
                if let releaseYear, excludedYears.contains(releaseYear) { return false }
                if mediaType == "tv", !BrowseAnimeClassifier.shouldIncludeInTV(result) {
                    return false
                }
                return true
            }
            earlyEligibleResults = await TMDBContentFilter.shared.filterBrowseUnsupportedMetadata(earlyFiltered)
            if !earlyEligibleResults.isEmpty {
                await onPartialResults?(earlyEligibleResults)
            }

            // Do not delay verified English/Spanish rows while checking the
            // additional foreign-language Cuevana-qualified candidates.
            let otherLanguagePage = try await otherLanguages

            // Cuevana is an additional title-level availability requirement
            // only for foreign-language TV/movies. If its catalogue cannot be
            // fetched, fail this page rather than silently showing unverified
            // foreign titles or treating a site outage as "not available".
            // Resolve foreign titles through Cuevana search. The bounded task
            // window and persistent availability cache limit duplicate work.
            let candidateSets = otherLanguagePage.results.map { result in
                [
                    result.title ?? "",
                    result.name ?? "",
                    result.originalName ?? "",
                    result.displayTitle
                ]
            }
            let cuevanaPosterPaths = otherLanguagePage.results.map(\.posterPath)
            let cuevanaStartedAt = Date()
            let matchedIndices = await withTaskGroup(of: Int.self, returning: Set<Int>.self) { group in
                // A rolling window prevents dozens of foreign-title checks from
                // competing for connections and causing provider throttling.
                let concurrencyLimit = 4
                var nextIndex = 0
                for _ in 0..<min(concurrencyLimit, candidateSets.count) {
                    let index = nextIndex
                    nextIndex += 1
                    group.addTask {
                        let found = await CuevanaCatalogueIndex.shared.contains(
                            titleCandidates: candidateSets[index],
                            mediaType: mediaType,
                            posterPath: cuevanaPosterPaths[index]
                        )
                        return found ? index : -1
                    }
                }

                var matches = Set<Int>()
                while let index = await group.next() {
                    if index >= 0 { matches.insert(index) }
                    guard nextIndex < candidateSets.count else { continue }
                    let scheduledIndex = nextIndex
                    nextIndex += 1
                    group.addTask {
                        let found = await CuevanaCatalogueIndex.shared.contains(
                            titleCandidates: candidateSets[scheduledIndex],
                            mediaType: mediaType,
                            posterPath: cuevanaPosterPaths[scheduledIndex]
                        )
                        return found ? scheduledIndex : -1
                    }
                }
                return matches
            }
            cuevanaDuration = Date().timeIntervalSince(cuevanaStartedAt)
            let cuevanaMatches = otherLanguagePage.results.enumerated().compactMap {
                matchedIndices.contains($0.offset) ? $0.element : nil
            }

            let combined = Self.sortTMDBBrowseResults(
                englishPage.results + spanishPage.results + cuevanaMatches,
                mediaType: mediaType,
                sortBy: tmdbSortValue
            )
            discovered = (
                combined,
                englishPage.hasMore || spanishPage.hasMore || otherLanguagePage.hasMore
            )
        } else {
            discovered = try await discoverFromTMDB(originalLanguage: nil)
        }

        let selectedYearSet = Set(requestedYears)
        var pageResults = discovered.results.filter { result in
            let rawDate = mediaType == "tv"
                ? (result.firstAirDate ?? result.releaseDate)
                : (result.releaseDate ?? result.firstAirDate)
            let releaseYear = rawDate.flatMap { Int($0.prefix(4)) }
            if !selectedYearSet.isEmpty, selectedYearSet.count > 1 {
                guard let releaseYear, selectedYearSet.contains(releaseYear) else { return false }
            }
            if let releaseYear, excludedYears.contains(releaseYear) { return false }
            if !isAnime, mediaType == "tv", !BrowseAnimeClassifier.shouldIncludeInTV(result) {
                return false
            }
            return true
        }

        if isAnime {
            // MyDubList is the only title-level English/Spanish qualification
            // source. Restore its cached snapshot first and refresh only on a
            // cache miss, so catalogue loading does not repeatedly redownload it.
            let hasSnapshot = MyDubListDubFilter.shared.prepareCachedSnapshot()
            if !hasSnapshot {
                guard await MyDubListDubFilter.shared.refresh() else {
                    throw URLError(.cannotLoadFromNetwork)
                }
            }

            func resolveAnimeIdentity(_ result: TMDBSearchResult) async -> TMDBSearchResult? {
                guard result.genreIds?.contains(16) == true else { return nil }

                // Prefer Soupy's AniMap crosswalk: TMDB title localization
                // can differ from AniList's title, while the mapping identifies
                // the exact AniList/MAL record for this TMDB show.
                let aniMap = await AniMapMappingService.shared.mappingsResult(forTMDBShowId: result.id)
                let mappedRows = aniMap.mappings.filter {
                    $0.tmdbShowId == result.id && ($0.anilistId ?? 0) > 0
                }
                let mappedIDs = Set(mappedRows.compactMap(\.anilistId))
                let preferredMapping = mappedRows.first(where: { $0.tmdbSeason == 1 })
                    ?? (mappedIDs.count == 1 ? mappedRows.first : nil)
                var seed: AnimeMediaIdentitySeed?
                if let mapping = preferredMapping, let aniListID = mapping.anilistId {
                    seed = AnimeMediaIdentitySeed(
                        anilistId: aniListID,
                        malId: mapping.malId,
                        kitsuId: mapping.kitsuId,
                        format: "TV",
                        animeTags: nil
                    )
                }

                // Fall back to exact AniList title resolution only when AniMap
                // has no unambiguous regular-season identity.
                if seed == nil {
                    let titleCandidates = [
                        result.displayTitle,
                        result.title ?? "",
                        result.name ?? "",
                        result.originalName ?? ""
                    ].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                     .filter { !$0.isEmpty }
                    var seenTitles = Set<String>()
                    for title in titleCandidates where seenTitles.insert(title.lowercased()).inserted {
                        if let exactSeed = await AniListService.shared.searchAnimeIdentity(title: title) {
                            seed = exactSeed
                            break
                        }
                    }
                }
                guard let seed else { return nil }

                return TMDBSearchResult(
                    id: result.id,
                    mediaType: "anime",
                    title: result.title,
                    name: result.name,
                    originalName: result.originalName,
                    overview: result.overview,
                    posterPath: result.posterPath,
                    posterURL: result.posterURL,
                    heroArtworkURL: result.heroArtworkURL,
                    titleLogoURL: result.titleLogoURL,
                    backdropPath: result.backdropPath,
                    releaseDate: result.releaseDate,
                    firstAirDate: result.firstAirDate,
                    voteAverage: result.voteAverage,
                    popularity: result.popularity,
                    adult: result.adult,
                    genreIds: result.genreIds,
                    genreNames: result.genreNames,
                    originalLanguage: result.originalLanguage,
                    originCountry: result.originCountry,
                    voteCount: result.voteCount,
                    isAnimeHint: true,
                    animeIdentitySeed: seed,
                    animeArtworkURL: result.animeArtworkURL,
                    animeLogoURL: result.animeLogoURL,
                    animeTags: seed.animeTags,
                    fanartTVPosterURL: result.fanartTVPosterURL,
                    titlelessPosterURL: result.titlelessPosterURL
                )
            }

            let animeIdentityStartedAt = Date()
            let identifiedResults = await withTaskGroup(of: TMDBSearchResult?.self) { group in
                var iterator = pageResults.makeIterator()
                for _ in 0..<min(4, pageResults.count) {
                    if let result = iterator.next() {
                        group.addTask { await resolveAnimeIdentity(result) }
                    }
                }
                var collected: [TMDBSearchResult] = []
                while let identified = await group.next() {
                    if let identified { collected.append(identified) }
                    if let next = iterator.next() {
                        group.addTask { await resolveAnimeIdentity(next) }
                    }
                }
                return collected
            }

            animeIdentityDuration = Date().timeIntervalSince(animeIdentityStartedAt)
            let identifiedAniListIDs = Array(Set(
                identifiedResults.compactMap { $0.animeIdentitySeed?.anilistId }
            )).sorted()
            let browseSeedsByAniListID = await AniListService.shared.fetchAnimeBrowseIdentitySeeds(
                anilistIDs: identifiedAniListIDs
            )
            let taggedResults = identifiedResults.map { result -> TMDBSearchResult in
                guard let seed = result.animeIdentitySeed,
                      let browseSeed = browseSeedsByAniListID[seed.anilistId] else { return result }
                return result.withAnimeIdentitySeed(seed.merging(browseSeed))
            }

            let forbiddenAnimeTags: Set<String> = ["hentai", "yuri", "yaoi"]
            let selectedAnimeGenres = genres.filter { $0.keyword == nil }.map(\.name)
            let excludedAnimeGenres = excludedGenres.filter { $0.keyword == nil }.map(\.name)
            let selectedAnimeTags = genres.compactMap(\.keyword)
            let excludedAnimeTags = excludedGenres.compactMap(\.keyword)
            let tagFilteredResults = taggedResults.filter { result in
                guard AnimeBrowseMetadataFilterPolicy.includes(
                    selectedGenres: selectedAnimeGenres,
                    excludedGenres: excludedAnimeGenres,
                    selectedTags: selectedAnimeTags,
                    excludedTags: excludedAnimeTags,
                    metadataGenres: result.genreNames,
                    metadataTags: result.animeTags
                ) else { return false }
                let tags = (result.animeTags ?? []).map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                }
                if !tags.isEmpty && tags.contains(where: forbiddenAnimeTags.contains) { return false }
                return MyDubListDubFilter.shared.shouldInclude(result)
            }
            let animeRatingStartedAt = Date()
            pageResults = await TMDBContentFilter.shared.filterAnimeBrowseResultsResolvingRatings(
                tagFilteredResults
            )
            animeRatingDuration = Date().timeIntervalSince(animeRatingStartedAt)
        }

        // TMDB has already applied genre/year/country/rating/runtime/
        // certification filters. The app only resolves fields TMDB cannot
        // filter at discovery time: synopsis and verified production records.
        let unsupportedMetadataStartedAt = Date()
        let earlyEligibleKeys = Set(earlyEligibleResults.map { "\($0.mediaType):\($0.id)" })
        let notYetResolved = pageResults.filter {
            !earlyEligibleKeys.contains("\($0.mediaType):\($0.id)")
        }
        let verifiedRemaining = await TMDBContentFilter.shared.filterBrowseUnsupportedMetadata(notYetResolved)
        pageResults = deduplicatedServerResults(earlyEligibleResults + verifiedRemaining)
        let unsupportedMetadataDuration = Date().timeIntervalSince(unsupportedMetadataStartedAt)
        #if DEBUG
        print("[BrowsePerformance] type=\(mediaType) anime=\(isAnime) page=\(page) results=\(pageResults.count) total=\(String(format: "%.2f", Date().timeIntervalSince(browsePageStartedAt)))s cuevana=\(String(format: "%.2f", cuevanaDuration))s animeIdentity=\(String(format: "%.2f", animeIdentityDuration))s animeRatings=\(String(format: "%.2f", animeRatingDuration))s unsupportedMetadata=\(String(format: "%.2f", unsupportedMetadataDuration))s")
        #endif
        return BrowsePageResult(results: pageResults, hasMore: discovered.hasMore)
    }

    private static func sortTMDBBrowseResults(
        _ results: [TMDBSearchResult],
        mediaType: String,
        sortBy: String
    ) -> [TMDBSearchResult] {
        var seen = Set<String>()
        let unique = results.filter { result in
            seen.insert("\(result.mediaType.lowercased()):\(result.id)").inserted
        }
        let components = sortBy.split(separator: ".", maxSplits: 1).map(String.init)
        let field = components.first ?? "popularity"
        let ascending = components.last?.lowercased() == "asc"
        return unique.sorted { lhs, rhs in
            let comparison: ComparisonResult
            switch field {
            case "vote_average":
                let left = lhs.voteAverage ?? -1
                let right = rhs.voteAverage ?? -1
                comparison = left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
            case "vote_count":
                let left = lhs.voteCount ?? -1
                let right = rhs.voteCount ?? -1
                comparison = left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
            case "primary_release_date", "first_air_date":
                let left = mediaType == "tv" ? (lhs.firstAirDate ?? "") : (lhs.releaseDate ?? "")
                let right = mediaType == "tv" ? (rhs.firstAirDate ?? "") : (rhs.releaseDate ?? "")
                comparison = left.compare(right, options: .numeric)
            case "title", "original_title", "name", "original_name":
                comparison = lhs.displayTitle.localizedStandardCompare(rhs.displayTitle)
            default:
                comparison = lhs.popularity == rhs.popularity
                    ? .orderedSame
                    : (lhs.popularity < rhs.popularity ? .orderedAscending : .orderedDescending)
            }
            if comparison == .orderedSame { return lhs.id < rhs.id }
            return ascending ? comparison == .orderedAscending : comparison == .orderedDescending
        }
    }

    private static func minimumTMDBCertification(mediaType: String) -> String {
        mediaType == "tv" ? "TV-14" : "PG-13"
    }

    private static func todayDateString() -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }


    private func deduplicatedServerResults(_ fetched: [TMDBSearchResult]) -> [TMDBSearchResult] {
        var seen = Set<String>()
        var seenAnimeTitles = Set<String>()
        var seenTMDBIdentities = Set<String>()
        return fetched.filter { result in
            // AniList/TMDB mapping can change the mediaType label while
            // enrichment is in flight. TMDB IDs are still canonical within
            // their movie-vs-TV namespace, so collapse that representation too.
            let tmdbIdentity = "\(result.isMovie ? "movie" : "tv"):\(result.id)"
            guard seenTMDBIdentities.insert(tmdbIdentity).inserted else { return false }
            // AniList is the preferred anime identity, with MAL and a
            // normalized exact title as fallbacks for provider rows whose
            // crosswalk has not arrived yet. Also collapse aliases that map
            // to the same TMDB show across Browse pages.
            let canonicalAnimeID = result.animeIdentitySeed?.anilistId
            let canonicalMALID = result.animeIdentitySeed?.malId
            let key: String
            if result.isAnime, let canonicalAnimeID, canonicalAnimeID > 0 {
                key = "anime:anilist:\(canonicalAnimeID)"
            } else if result.isAnime, let canonicalMALID, canonicalMALID > 0 {
                key = "anime:mal:\(canonicalMALID)"
            } else {
                key = result.stableIdentity
            }
            guard seen.insert(key).inserted else { return false }

            if result.isAnime {
                let title = (result.title ?? result.name ?? result.displayTitle)
                    .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                    .components(separatedBy: CharacterSet.alphanumerics.inverted)
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                if !title.isEmpty, !seenAnimeTitles.insert(title).inserted {
                    return false
                }
            }
            return true
        }
    }

}

struct SearchBarEclipse: View {
    @Binding var text: String
    var onSearchButtonClicked: () -> Void
    @StateObject private var glassAppearance = LiquidGlassAppearanceSettings.shared
#if os(macOS)
    @FocusState private var macSearchFocused: Bool
    @Environment(\.macSearchFocusRequest) private var macSearchFocusRequest
#endif

    var body: some View {
        HStack {
            TextField(LocalizedStringKey("Search Placeholder"), text: $text)
#if os(macOS)
                .focused($macSearchFocused)
                .accessibilityIdentifier("mac.media.search")
                .task(id: macSearchFocusRequest) {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    macSearchFocused = macSearchFocusRequest != 0
                }
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MacMediaFocusSearch"))) { _ in macSearchFocused = true }
#endif
                .submitLabel(.search)
                .onSubmit(onSearchButtonClicked)
                .padding(7)
                .padding(.horizontal, 25)
                .background(Color.clear)
                .contentShape(Rectangle())
                .overlay(
                    HStack {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(.secondary)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 8)

                        if !text.isEmpty {
                            Button(action: {
                                self.text = ""
                            }) {
                                Image(systemName: "multiply.circle.fill")
                                    .foregroundColor(.secondary)
                                    .padding(.trailing, 8)
                            }
                        }
                    }
                )
        }
#if !os(tvOS)
        // Tint only the actual pill surface. Applying glass to the TextField
        // itself let its expanding layout/background bleed into adjacent
        // search controls and the surrounding screen.
        .applyLiquidGlassBackground(
            cornerRadius: 12,
            fallbackFill: glassAppearance.lightBarColor.opacity(LiquidGlassAppearanceSettings.defaultLightBarOpacity),
            glassTint: glassAppearance.lightBarColor.opacity(LiquidGlassAppearanceSettings.defaultLightBarOpacity)
        )
#endif
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}


/// Keeps the TV and Anime Browse catalog sessions warm while the app is open.
/// These views use BrowseMediaView's normal filters, pagination and shared
/// session cache; they are removed while the player covers the app interface.
struct BrowseCatalogPreloadHost: View {
    var body: some View {
        ZStack {
            BrowseMediaView(preloadMediaType: "TV Shows")
                .id("browse-preload-tv")
            BrowseMediaView(preloadMediaType: "Anime")
                .id("browse-preload-anime")
        }
        .frame(width: 1, height: 1)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
