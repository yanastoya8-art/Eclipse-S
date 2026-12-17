//
//  SearchResultCard.swift
//  Sora
//
//  Created by Francesco on 07/08/25.
//

import SwiftUI
import Kingfisher

enum PosterArtworkURLResolver {
    /// Prefer provider artwork at its source resolution. TMDB's original-size
    /// path avoids smaller w342/w500 derivatives used by many catalog APIs.
    static func candidates(for result: TMDBSearchResult) -> [String] {
        var candidates: [String] = []

        // Anime cover services often provide sharper, cleaner source artwork
        // than TMDB's catalogue-sized poster. Prefer that artwork for anime,
        // while keeping Fanart.tv first for movies and TVMaze for live-action TV.
        let language = result.originalLanguage?.lowercased() ?? ""
        let asianAnimationCountries: Set<String> = ["JP", "CN", "KR", "TW"]
        let isAnime = result.animeIdentitySeed != nil
            || result.isAnimeHint == true
            || (result.genreIds?.contains(16) == true
                && (["ja", "zh", "ko"].contains(language)
                    || result.originCountry?.contains(where: { asianAnimationCountries.contains($0) }) == true))

        if isAnime, let fanart = result.fanartTVPosterURL, !fanart.isEmpty {
            candidates.append(fanart)
        }
        if isAnime, let anime = result.animeArtworkURL, !anime.isEmpty,
           let host = URL(string: anime)?.host?.lowercased(),
           (host == "taizen.moe" || host.hasSuffix(".taizen.moe")
                || host == "fanart.tv" || host.hasSuffix(".fanart.tv")) {
            // Do not use AniList/TMDB cover scans as a fallback here: many
            // have the series title baked into the image. Keep only the clean
            // Taizen/Fanart artwork so the transparent logo remains the sole
            // title treatment on Home and Browse poster cards.
            candidates.append(anime)
        }
        if !isAnime, result.isMovie, let fanart = result.fanartTVPosterURL, !fanart.isEmpty {
            candidates.append(fanart)
        }
        // TMDB poster artwork is deliberately excluded: it frequently
        // contains embedded title treatments. Keep only clean source artwork
        // from Fanart.tv, TVMaze and anime cover providers. The transparent
        // title-logo overlay is rendered separately by the card.
        if !isAnime, result.isTVShow, result.isServerCatalogueVerified {
            // Server catalogue TV results carry only artwork that passed the
            // titleless-image selection. Do not fall back to TMDB's localized
            // poster_path or unverified provider posters.
            if let databasePoster = result.posterURL,
               let url = URL(string: databasePoster),
               url.scheme?.lowercased() == "https", url.host != nil {
                candidates.append(url.absoluteString)
            } else if let cleanPoster = result.titlelessPosterURL, !cleanPoster.isEmpty {
                candidates.append(TMDBImageRequestPolicy.urlString(for: cleanPoster, kind: .poster))
            }
        } else {
            if !isAnime, let fanart = result.fanartTVPosterURL, !fanart.isEmpty {
                candidates.append(fanart)
            }
            if !isAnime, let tvMaze = result.tvMazePosterURL, !tvMaze.isEmpty {
                candidates.append(tvMaze)
            }
        }
        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }

    static func hasCleanPoster(for result: TMDBSearchResult) -> Bool {
        !candidates(for: result).isEmpty
    }

    static func fallbackTMDBPosterURL(for result: TMDBSearchResult) -> String? {
        if result.isTVShow, result.isServerCatalogueVerified {
            // A server TV poster is usable only when the server explicitly
            // returned the selected language-neutral artwork URL.
            if let poster = result.posterURL,
               let url = URL(string: poster),
               url.scheme?.lowercased() == "https", url.host != nil {
                return url.absoluteString
            }
            guard let cleanPoster = result.titlelessPosterURL else { return nil }
            return TMDBImageRequestPolicy.urlString(for: cleanPoster, kind: .poster)
        }
        guard let path = result.posterPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return nil }
        return TMDBImageRequestPolicy.urlString(for: path, kind: .poster)
    }

    static func libraryCandidates(for result: TMDBSearchResult) -> [String] {
        // Verified Browse results must use the server's ordinary title-bearing
        // catalogue poster (or its explicit backdrop fallback). Never promote
        // AniList's title-free cover image into a Browse thumbnail.
        if result.isServerCatalogueVerified {
            if let cataloguePoster = result.cataloguePosterURL, !cataloguePoster.isEmpty {
                return [cataloguePoster]
            }
            // Anime Browse must use its ordinary title-bearing catalogue poster.
            // If the server's normalized URL is absent but TMDB supplied a poster
            // path, recover that poster rather than showing the generic TV tile.
            if (result.isAnimeHint == true || result.animeIdentitySeed != nil) {
                // Browse thumbnails intentionally use TMDB's ordinary poster
                // (which carries the localized title), never the separate
                // titleless hero/banner asset.
                if let path = result.posterPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !path.isEmpty {
                    return [TMDBImageRequestPolicy.urlString(for: path, kind: .poster)]
                }
                if let poster = result.posterURL,
                   let url = URL(string: poster),
                   url.scheme?.lowercased() == "https", url.host != nil,
                   poster != result.titlelessPosterURL {
                    return [url.absoluteString]
                }
                if let artwork = result.animeArtworkURL,
                   !artwork.isEmpty,
                   artwork != result.titlelessPosterURL {
                    return [artwork]
                }
            }
            return []
        }
        // Prefer the OCR-verified English-title poster attached during
        // live TMDB browsing, including for AniMap-mapped anime.
        if let englishPoster = result.fanartTVPosterURL,
           !englishPoster.isEmpty {
            return [englishPoster]
        }
        if result.isAnimeHint == true {
            if let poster = result.posterURL,
               let url = URL(string: poster),
               url.scheme?.lowercased() == "https", url.host != nil {
                return [url.absoluteString]
            }
            if let path = result.posterPath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !path.isEmpty {
                return [TMDBImageRequestPolicy.urlString(for: path, kind: .poster)]
            }
            if let animeArtwork = result.animeArtworkURL, !animeArtwork.isEmpty {
                return [animeArtwork]
            }
        }
        var values = candidates(for: result)
        if let fallback = fallbackTMDBPosterURL(for: result) {
            values.append(fallback)
        }
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    static func libraryPosterURL(for result: TMDBSearchResult) -> String? {
        libraryCandidates(for: result).first
    }

    static func bestPosterURL(for result: TMDBSearchResult) -> String? {
        // Detail/Home hero logos are transparent overlays; keep their backdrop
        // free of TMDB artwork that may already contain a title treatment.
        candidates(for: result).first ?? result.fullPosterURL
    }
}

struct CenteredPosterTitleOverlay: View {
    let title: String
    let logoURL: String?
    var fontSize: CGFloat = 16
    var verticalPosition: Double = MediaDetailTitleLogoPositionSettings.defaultVerticalPosition
    /// Anime catalogue providers often have no transparent title logo. Browse
    /// still needs a visible title, so only anime cards opt into this fallback.
    var showsTextFallback: Bool = false

    private let logoSize = MediaDetailTitleLogoAppearanceSettings.defaultSize
    private let logoWeight = MediaDetailTitleLogoAppearanceSettings.defaultWeight

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if let logoURL, !logoURL.isEmpty {
                    logoImage
                        .frame(
                            maxWidth: min(geometry.size.width * 0.9 * CGFloat(logoSize), 900),
                            maxHeight: min(geometry.size.height * 0.34 * CGFloat(logoSize), 260)
                        )
                        .padding(.horizontal, 8)
                } else if showsTextFallback {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        Text(title)
                            .font(.system(size: fontSize, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                            .minimumScaleFactor(0.72)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity)
                            .background(
                                LinearGradient(
                                    colors: [.clear, .black.opacity(0.84)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .offset(y: geometry.size.height * CGFloat(verticalPosition - 0.5))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var logoImage: some View {
        if let logoURL, !logoURL.isEmpty {
            ResilientArtworkImage(
                urls: [logoURL],
                decodeSize: CGSize(width: 1200, height: 360),
                contentMode: .fit
            ) {
                Color.clear
            }
            // A subtle second pass thickens thin logo strokes without adding
            // a text fallback or altering the source artwork.
            .overlay {
                if logoWeight > 0.01 {
                    ResilientArtworkImage(
                        urls: [logoURL],
                        decodeSize: CGSize(width: 1200, height: 360),
                        contentMode: .fit
                    ) {
                        Color.clear
                    }
                    .offset(x: 0.6, y: 0)
                    .opacity(min(max(logoWeight, 0), 1) * 0.65)
                }
            }
        }
    }
}

actor SearchResultTitleLogoCache {
    static let shared = SearchResultTitleLogoCache()

    private struct LookupResult {
        let url: String?
        let succeeded: Bool
    }

    private var resolved: [String: String] = [:]
    private var attempted = Set<String>()
    private var pending: [String: Task<LookupResult, Never>] = [:]

    func prefetch(results: [TMDBSearchResult], limit: Int = 48) async {
        var seen = Set<String>()
        let candidates = Array(results.filter { seen.insert($0.stableIdentity).inserted }.prefix(max(0, limit)))
        await withTaskGroup(of: Void.self) { group in
            var iterator = candidates.makeIterator()
            for _ in 0..<min(4, candidates.count) {
                guard let result = iterator.next() else { continue }
                group.addTask { await Self.shared.prefetchOne(result) }
            }
            while await group.next() != nil {
                if let result = iterator.next() {
                    group.addTask { await Self.shared.prefetchOne(result) }
                }
            }
        }
    }

    private func prefetchOne(_ result: TMDBSearchResult) async {
        // Anikoto/Anime DBS IDs are not TMDB IDs. Do not query TMDB images
        // or Fanart fallbacks using a provider-owned anime identifier.
        guard !result.isProviderOwnedAnime else { return }
        let candidate = await logoURL(
            mediaType: result.isMovie ? "movie" : "tv",
            id: result.id
        )
        guard let candidate, let url = URL(string: candidate), url.scheme == "https" else { return }
        KingfisherManager.shared.retrieveImage(with: url, options: [.backgroundDecode]) { _ in }
    }

    func logoURL(mediaType: String, id: Int) async -> String? {
        guard id > 0, mediaType == "movie" || mediaType == "tv" else { return nil }
        let key = "\(mediaType):\(id):en-es"
        if attempted.contains(key) { return resolved[key] }
        if let task = pending[key] { return await task.value.url }

        let task = Task<LookupResult, Never> {
            func performLookup() async -> LookupResult {
                async let englishImages: TMDBImagesResponse? = {
                do {
                    return mediaType == "movie"
                        ? try await TMDBService.shared.getMovieImages(id: id, preferredLanguage: "en")
                        : try await TMDBService.shared.getTVShowImages(id: id, preferredLanguage: "en")
                } catch { return nil }
            }()
            async let spanishImages: TMDBImagesResponse? = {
                do {
                    return mediaType == "movie"
                        ? try await TMDBService.shared.getMovieImages(id: id, preferredLanguage: "es")
                        : try await TMDBService.shared.getTVShowImages(id: id, preferredLanguage: "es")
                } catch { return nil }
            }()
            let (english, spanish) = await (englishImages, spanishImages)
            let logos = (english?.logos ?? []) + (spanish?.logos ?? [])
            let ranked = logos.sorted { lhs, rhs in
                func languageRank(_ code: String?) -> Int {
                    switch code?.lowercased() {
                    case "en": return 0
                    case "es": return 1
                    case nil, "": return 2
                    default: return 3
                    }
                }
                let left = languageRank(lhs.iso6391)
                let right = languageRank(rhs.iso6391)
                if left != right { return left < right }
                if (lhs.voteCount ?? 0) != (rhs.voteCount ?? 0) {
                    return (lhs.voteCount ?? 0) > (rhs.voteCount ?? 0)
                }
                return (lhs.voteAverage ?? 0) > (rhs.voteAverage ?? 0)
            }
            // Never choose an unrelated-language logo merely to fill the slot.
            if let tmdbLogo = ranked.first(where: { $0.iso6391?.lowercased() == "en" })?.fullURL
                ?? ranked.first(where: { $0.iso6391?.lowercased() == "es" })?.fullURL
                ?? ranked.first(where: { $0.iso6391 == nil || $0.iso6391 == "" })?.fullURL {
                return LookupResult(url: tmdbLogo, succeeded: true)
            }

            // Some titles have no TMDB transparent logo. Use the same
            // language-filtered Fanart.tv fallback as Home and Detail rather
            // than leaving every Browse/Home poster without title artwork.
            if mediaType == "movie" {
                let details = try? await TMDBService.shared.getMovieDetails(id: id)
                let fanartLookup = await FanartTVLogoService.shared.lookup(
                    imdbID: details?.imdbId,
                    tvdbID: nil
                )
                return LookupResult(
                    url: fanartLookup.url,
                    succeeded: fanartLookup.url != nil
                        || (english != nil && spanish != nil && details != nil && fanartLookup.succeeded)
                )
            }

            let details = try? await TMDBService.shared.getTVShowWithSeasons(id: id)
            let fanartLookup = await FanartTVLogoService.shared.lookup(
                imdbID: nil,
                tvdbID: details?.externalIds?.tvdbId
            )
                return LookupResult(
                    url: fanartLookup.url,
                    succeeded: fanartLookup.url != nil
                        || (english != nil && spanish != nil && details != nil && fanartLookup.succeeded)
                )
            }

            var result = await performLookup()
            if !result.succeeded {
                try? await Task.sleep(nanoseconds: 600_000_000)
                if !Task.isCancelled {
                    result = await performLookup()
                }
            }
            return result
        }
        pending[key] = task
        let lookup = await task.value
        pending[key] = nil
        // Cache successful no-logo responses, but allow a failed network lookup
        // to retry on a later appearance instead of hiding a logo permanently.
        if lookup.succeeded {
            attempted.insert(key)
            if let url = lookup.url, !url.isEmpty { resolved[key] = url }
        }
        return lookup.url
    }
}

struct SearchResultCard: View {
    let result: TMDBSearchResult
    @Environment(\.heroNamespace) private var heroNamespace
    private var heroID: String { "search-\(result.stableIdentity)" }

    var body: some View {
        NavigationLink(destination: MediaDetailView(searchResult: result)
            .heroDestination(id: heroID, namespace: heroNamespace)
        ) {
            VStack(spacing: 8) {
                posterArtwork
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .shadow(color: .black.opacity(0.25), radius: 8, x: 0, y: 4)
                    .heroSource(id: heroID, namespace: heroNamespace)
                    .accessibilityLabel(result.displayTitle)
            }
            .frame(maxWidth: .infinity)
        }
#if os(tvOS)
        .buttonStyle(TVMediaCardButtonStyle())
#else
        .buttonStyle(PlainButtonStyle())
        .accessibilityIdentifier("media.search.result.\(result.stableIdentity)")
#endif
    }

    private var posterArtwork: some View {
        // Use the same width-derived 2:3 poster cell on every platform.
        // A fixed 180pt height on iPhone made the card geometry depend on the
        // current column count; when Browse changed orientation or appended a
        // page, SwiftUI had to reflow rows while remote artwork was still loading.
        GeometryReader { geometry in
            posterImage
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
        }
        .aspectRatio(2.0 / 3.0, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .clipped()
    }

    private var posterDecodeWidth: CGFloat {
        isTvOS ? 640 : (isIPad ? 480 : 320)
    }

    private var posterImage: some View {
        let posterURLs = PosterArtworkURLResolver.libraryCandidates(for: result)
        return ZStack {
            ResilientArtworkImage(
                urls: posterURLs,
                decodeSize: CGSize(width: posterDecodeWidth, height: posterDecodeWidth * 1.5),
                contentMode: .fill
            ) {
                FallbackImageView(
                    isMovie: result.isMovie,
                    size: CGSize(width: posterDecodeWidth, height: posterDecodeWidth * 1.5),
                    expandsToFillContainer: true
                )
            }

            // Catalogue provider posters already include their title. Do not add a
            // second logo or text layer over the artwork; use the neutral fallback tile
            // when the provider did not supply a poster.

        }
    }
}
