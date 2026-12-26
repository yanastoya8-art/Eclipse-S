//
//  LibraryView.swift
//  Sora
//
//  Created by Francesco on 07/08/25.
//

import SwiftUI

private enum LibraryPosterArtwork {
    static func urls(for result: TMDBSearchResult) -> [String] {
        PosterArtworkURLResolver.libraryCandidates(for: result)
    }
}
import Kingfisher

#if !os(tvOS)
import UniformTypeIdentifiers

struct LibraryReorderDropDelegate: DropDelegate {
    let targetId: String
    let orderedIds: () -> [String]
    let draggingId: () -> String?
    let clearDragging: () -> Void
    let move: (_ from: Int, _ to: Int) -> Void

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func dropEntered(info: DropInfo) {
        guard let dragId = draggingId(), dragId != targetId else { return }
        let ids = orderedIds()
        guard let fromIndex = ids.firstIndex(of: dragId),
              let toIndex = ids.firstIndex(of: targetId) else { return }
        let destination = toIndex > fromIndex ? toIndex + 1 : toIndex
        withAnimation(.default) {
            move(fromIndex, destination)
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        clearDragging()
        return true
    }
}
#endif

struct LibraryView: View {
    @State private var showingCreateSheet = false
    @State private var kidsBlockedLibraryIds: Set<LibraryIdentity> = []

    @State private var kidsFilterResolved = false

    @State private var kidsFilterTask: Task<Void, Never>?

    private struct LibraryIdentity: Hashable {
        let isMovie: Bool
        let id: Int

        init(_ result: TMDBSearchResult) {
            self.isMovie = result.isMovie
            self.id = result.id
        }
    }

    private func visibleToProfile(_ items: [LibraryItem]) -> [LibraryItem] {
        guard ProfileManager.shared.isKidsModeActive else { return items }
        guard kidsFilterResolved else { return [] }
        return items.filter { !kidsBlockedLibraryIds.contains(LibraryIdentity($0.searchResult)) }
    }

    private func refreshKidsLibraryFilter() {
        kidsFilterTask?.cancel()
        guard ProfileManager.shared.isKidsModeActive else {
            kidsBlockedLibraryIds = []
            kidsFilterResolved = true
            return
        }
        kidsFilterResolved = false
        let results = libraryManager.collections.flatMap { $0.items.map(\.searchResult) }

        let initiatingProfileID = ProfileManager.shared.activeProfileID
        kidsFilterTask = Task { @MainActor in
            await TMDBContentFilter.shared.prepareMaturityRatings(for: results)
            guard !Task.isCancelled,
                  ProfileManager.shared.activeProfileID == initiatingProfileID else { return }
            let allowed = Set(TMDBContentFilter.shared.filterSearchResults(results).map(LibraryIdentity.init))
            kidsBlockedLibraryIds = Set(results.map(LibraryIdentity.init)).subtracting(allowed)
            kidsFilterResolved = true
        }
    }
    @State private var isEditing = false
    @State private var draggingId: String?
    @AppStorage(LibraryDisplaySettings.showBookmarksSectionKey)
    private var showsBookmarksSection = LibraryDisplaySettings.defaultShowBookmarksSection
    @AppStorage(LibraryDisplaySettings.collectionLayoutKey)
    private var collectionLayoutRaw = LibraryCollectionLayout.defaultValue.rawValue

#if os(tvOS)
    private enum TVCollectionFocus: Hashable {
        case open(UUID)
        case rename(UUID)
        case delete(UUID)
        case create
    }

    @FocusState private var tvCollectionFocus: TVCollectionFocus?

    @State private var tvCollectionPendingDeletion: LibraryCollection?
    @State private var tvCollectionPendingRename: LibraryCollection?
    @State private var tvRenameText = ""

    private var tvDeleteConfirmationPresented: Binding<Bool> {
        Binding(
            get: { tvCollectionPendingDeletion != nil },
            set: { if !$0 { tvCollectionPendingDeletion = nil } }
        )
    }
#endif

    @StateObject private var accentColorManager = AccentColorManager.shared
    @ObservedObject private var libraryManager = LibraryManager.shared

    @ObservedObject private var contentFilter = TMDBContentFilter.shared
    @Environment(\.heroNamespace) private var heroNamespace

    var body: some View {
        gatedBody
            .onAppear { refreshKidsLibraryFilter() }
            .onDisappear { kidsFilterTask?.cancel() }
            .onChangeComp(of: libraryManager.collections.count) { _, _ in refreshKidsLibraryFilter() }
            .onChangeComp(of: contentFilter.isKidsProfileActive) { _, _ in refreshKidsLibraryFilter() }
            .onChangeComp(of: contentFilter.maturityRatingRevision) { _, _ in refreshKidsLibraryFilter() }

            .onReceive(NotificationCenter.default.publisher(for: .libraryDataDidChange)) { _ in
                refreshKidsLibraryFilter()
            }

            .onReceive(NotificationCenter.default.publisher(for: .activeProfileDidChange)) { _ in
                refreshKidsLibraryFilter()
            }
    }

    @ViewBuilder
    private var gatedBody: some View {
#if os(tvOS)
        libraryContent
#else
        if #available(iOS 16.0, *) {
            NavigationStack {
                libraryContent
            }
            .tint(accentColorManager.currentAccentColor)
        } else {
            NavigationView {
                libraryContent
            }
            .tint(accentColorManager.currentAccentColor)
            .providerNavigationStyle()
        }
#endif
    }

    private var libraryContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if showsBookmarksSection {
                    bookmarksSection
                }
                collectionsSection
            }
            .padding(.top)
        }
        .background(SettingsGradientBackground().ignoresSafeArea())
        .navigationTitle("Library")
        // Keep the large-title scroll-edge layout explicit. SwiftUI can otherwise
        // briefly place the title over the first row when this view is refreshed.
        .navigationBarTitleDisplayMode(.large)
        .toolbar(.visible, for: .navigationBar)

#if !os(tvOS)
        .toolbar {
            ToolbarItem(placement: .eclipseTrailing) {
                HStack(spacing: 18) {
                    if hasReorderableContent {
                        Button {
                            withAnimation { isEditing.toggle() }
                            if !isEditing { draggingId = nil }
                        } label: {
                            Image(systemName: isEditing ? "checkmark" : "arrow.up.arrow.down")
                                .foregroundColor(accentColorManager.currentAccentColor)
                        }
                        .help(isEditing ? "Finish reordering" : "Reorder collections")
                    }
                    Button { showingCreateSheet = true } label: {
                            Image(systemName: "plus").foregroundColor(accentColorManager.currentAccentColor)
                    }.help("Create collection")
                }
            }
        }
#endif
        .sheet(isPresented: $showingCreateSheet) {
            CreateCollectionView()
        }
    }

    private var hasReorderableContent: Bool {
        let bookmarks = showsBookmarksSection
            ? libraryManager.collections.first(where: { $0.name == "Bookmarks" })?.items.count ?? 0
            : 0
        let collections = libraryManager.collections.filter { $0.name != "Bookmarks" }.count
        return bookmarks > 1 || collections > 1
    }

    private var collectionLayout: LibraryCollectionLayout {
        LibraryCollectionLayout(rawValue: collectionLayoutRaw) ?? .defaultValue
    }

    private var reorderGripOverlay: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(.white)
            .padding(5)
            .background(Circle().fill(Color.black.opacity(0.55)))
            .padding(6)
    }

    private var bookmarksSection: some View {
        VStack(alignment: .leading, spacing: 12) {
#if os(tvOS)
            tvSectionHeader(
                title: "Bookmarks",
                count: libraryManager.collections
                    .first(where: { $0.name == "Bookmarks" })
                    .map { visibleToProfile($0.items).count }
            )
            .padding(.horizontal)
#else
            EclipseSectionHeader(
                title: "Bookmarks",
                count: libraryManager.collections
                    .first(where: { $0.name == "Bookmarks" })
                    .map { visibleToProfile($0.items).count }
            )
            .padding(.horizontal)
#endif

            if let bookmarksCollection = libraryManager.collections.first(where: { $0.name == "Bookmarks" }),
               !visibleToProfile(bookmarksCollection.items).isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: isTvOS ? 40 : 12) {

                        ForEach(visibleToProfile(bookmarksCollection.items), id: \.searchResult.stableIdentity) { item in
                            let heroID = "library-bookmark-\(item.searchResult.stableIdentity)"
#if !os(tvOS)
                            if isEditing {
                                BookmarkItemCard(item: item, heroID: heroID)
                                    .overlay(reorderGripOverlay, alignment: .topTrailing)
                                    .opacity(draggingId == item.searchResult.stableIdentity ? 0.4 : 1)
                                    .onDrag {
                                        draggingId = item.searchResult.stableIdentity
                                        return NSItemProvider(object: item.searchResult.stableIdentity as NSString)
                                    }
                                    .onDrop(of: [.text], delegate: LibraryReorderDropDelegate(
                                        targetId: item.searchResult.stableIdentity,
                                        orderedIds: { bookmarksCollection.items.map { $0.searchResult.stableIdentity } },
                                        draggingId: { draggingId },
                                        clearDragging: { draggingId = nil },
                                        move: { from, to in
                                            LibraryManager.shared.moveItem(in: bookmarksCollection.id, from: IndexSet(integer: from), to: to)
                                        }
                                    ))
                            } else {
                                NavigationLink(destination: MediaDetailView(searchResult: item.searchResult)
                                    .heroDestination(id: heroID, namespace: heroNamespace)
                                ) {
                                    BookmarkItemCard(item: item, heroID: heroID)
                                }
                                .buttonStyle(PlainButtonStyle())
                            }
#else
                            NavigationLink(destination: MediaDetailView(searchResult: item.searchResult)
                                .heroDestination(id: heroID, namespace: heroNamespace)
                            ) {
                                BookmarkItemCard(item: item, heroID: heroID)
                            }
                            .buttonStyle(TVMediaCardButtonStyle())
#endif
                        }
                    }
                    .padding(.horizontal)
                }
            } else {
#if os(tvOS)
                tvEmptyState(
                    icon: "bookmark",
                    title: "No bookmarks yet",
                    message: "Bookmark items to see them here."
                )
#else
                EclipseEmptyState(
                    icon: "bookmark",
                    title: "No bookmarks yet",
                    message: "Bookmark items to see them here."
                )
#endif
            }
        }
    }

    private var collectionsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
#if os(tvOS)
            tvSectionHeader(
                title: "Collections",
                count: libraryManager.collections.filter { $0.name != "Bookmarks" }.count
            )
            .padding(.horizontal)
#else
            EclipseSectionHeader(
                title: "Collections",
                count: libraryManager.collections.filter { $0.name != "Bookmarks" }.count
            )
            .padding(.horizontal)
#endif

#if os(tvOS)

            Button {
                showingCreateSheet = true
            } label: {
                Label("New Collection", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .focused($tvCollectionFocus, equals: .create)
            .accessibilityIdentifier("tv.library.newCollection")
            .padding(.horizontal)
#endif

            let nonBookmarkCollections = libraryManager.collections.filter { $0.name != "Bookmarks" }

            if !nonBookmarkCollections.isEmpty {
#if os(tvOS)
                if collectionLayout == .horizontal {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 40) {
                            ForEach(nonBookmarkCollections) { collection in
                                collectionCard(for: collection, among: nonBookmarkCollections)
                            }
                        }
                        .padding(.horizontal)
                    }
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 40)], alignment: .leading, spacing: 40) {
                        ForEach(nonBookmarkCollections) { collection in
                            collectionCard(for: collection, among: nonBookmarkCollections)
                        }
                    }
                    .padding(.horizontal)
                }
#else
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], alignment: .center, spacing: 12) {
                    ForEach(nonBookmarkCollections) { collection in
                        collectionCard(for: collection, among: nonBookmarkCollections)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal)
#endif
            } else {
#if os(tvOS)
                tvEmptyState(
                    icon: "folder.badge.plus",
                    title: "No collections yet",
                    message: "Create collections to organize your media."
                )
#else
                EclipseEmptyState(
                    icon: "folder.badge.plus",
                    title: "No collections yet",
                    message: "Create collections to organize your media."
                )
#endif
            }
        }
#if os(tvOS)
        .alert(
            "Delete Collection",
            isPresented: tvDeleteConfirmationPresented,
            presenting: tvCollectionPendingDeletion
        ) { collection in
            Button("Delete", role: .destructive) {
                deleteCollectionAndRestoreFocus(
                    collection,
                    from: libraryManager.collections.filter { $0.name != "Bookmarks" }
                )
            }
            Button("Cancel", role: .cancel) { }
        } message: { collection in
            Text("\"\(collection.name)\" and its saved items will be removed from your library.")
        }
        .sheet(item: $tvCollectionPendingRename) { collection in
            NavigationView {
                Form {
                    Section {
                        TextField("Collection Name", text: $tvRenameText)
                            .textFieldStyle(.plain)
                            .padding(12)
                            .background(Color.white.opacity(0.08))
                            .cornerRadius(8)
                            .accessibilityIdentifier("tv.library.renameCollection.name")
                    }

                    Section {
                        Button("Save") {
                            LibraryManager.shared.renameCollection(collection, name: tvRenameText)
                            tvCollectionPendingRename = nil
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(tvRenameText.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityIdentifier("tv.library.renameCollection.save")

                        Button("Cancel") { tvCollectionPendingRename = nil }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("tv.library.renameCollection.cancel")
                    }
                }
                .navigationTitle("Rename Collection")
            }
            .providerNavigationStyle()
        }
#endif
    }

    @ViewBuilder
    private func collectionCard(
        for collection: LibraryCollection,
        among collections: [LibraryCollection]
    ) -> some View {
#if os(tvOS)
        VStack(spacing: 10) {
            NavigationLink(destination: CollectionDetailView(collection: collection)) {
                CollectionCard(collection: collection, visibleItems: visibleToProfile)
            }
            .buttonStyle(TVMediaCardButtonStyle())
            .focused($tvCollectionFocus, equals: .open(collection.id))

            HStack(spacing: 12) {
                Button {
                    tvRenameText = collection.name
                    tvCollectionPendingRename = collection
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .focused($tvCollectionFocus, equals: .rename(collection.id))

                Button(role: .destructive) {
                    tvCollectionPendingDeletion = collection
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .focused($tvCollectionFocus, equals: .delete(collection.id))
            }
        }
#else
        if isEditing {
            CollectionCard(collection: collection, visibleItems: visibleToProfile)
                .overlay(reorderGripOverlay, alignment: .topTrailing)
                .opacity(draggingId == collection.id.uuidString ? 0.4 : 1)
                .onDrag {
                    draggingId = collection.id.uuidString
                    return NSItemProvider(object: collection.id.uuidString as NSString)
                }
                .onDrop(of: [.text], delegate: LibraryReorderDropDelegate(
                    targetId: collection.id.uuidString,
                    orderedIds: { libraryManager.collections.filter { $0.name != "Bookmarks" }.map { $0.id.uuidString } },
                    draggingId: { draggingId },
                    clearDragging: { draggingId = nil },
                    move: { from, to in
                        libraryManager.moveCollections(from: IndexSet(integer: from), to: to)
                    }
                ))
        } else {
            NavigationLink(destination: CollectionDetailView(collection: collection)) {
                CollectionCard(collection: collection, visibleItems: visibleToProfile, isLandscape: true)
            }
            .buttonStyle(PlainButtonStyle())
        }
#endif
    }

#if os(tvOS)
    private func tvSectionHeader(title: String, count: Int?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title)
                .font(.system(size: 34, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(1)

            if let count {
                Text("\(count)")
                    .font(.system(size: 27, weight: .semibold))
                    .foregroundColor(.white.opacity(0.6))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
            }

            Spacer(minLength: 0)
        }
    }

    private func tvEmptyState(icon: String, title: String, message: String) -> some View {
        VStack(spacing: 18) {
            Image(systemName: icon)
                .font(.system(size: 64, weight: .regular))
                .foregroundColor(.white.opacity(0.5))

            Text(title)
                .font(.system(size: 31, weight: .semibold))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)

            Text(message)
                .font(.system(size: 27))
                .foregroundColor(.white.opacity(0.6))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 60)
        .padding(.vertical, 40)
    }

    private func deleteCollectionAndRestoreFocus(
        _ collection: LibraryCollection,
        from collections: [LibraryCollection]
    ) {
        guard let removedIndex = collections.firstIndex(where: { $0.id == collection.id }) else { return }
        let survivingCollections = collections.filter { $0.id != collection.id }
        let nextFocus: TVCollectionFocus
        if survivingCollections.isEmpty {
            nextFocus = .create
        } else {
            let nearestCollectionID = survivingCollections[min(removedIndex, survivingCollections.count - 1)].id
            nextFocus = .open(nearestCollectionID)
        }

        LibraryManager.shared.deleteCollection(collection)

        DispatchQueue.main.async {
            tvCollectionFocus = nextFocus
        }
    }
#endif
}

struct BookmarkItemCard: View {
    let item: LibraryItem
    let heroID: String
    @Environment(\.heroNamespace) private var heroNamespace

    private var posterWidth: CGFloat { isTvOS ? 148 : 104 * iPadScale }
    private var cardWidth: CGFloat { isTvOS ? 360 : 270 * iPadScale }
    private var posterHeight: CGFloat { posterWidth * 1.5 }

    var body: some View {
        HStack(spacing: 12) {
            ResilientArtworkImage(
                urls: LibraryPosterArtwork.urls(for: item.searchResult),
                decodeSize: CGSize(width: 480, height: 720),
                contentMode: .fill
            ) {
                FallbackImageView(
                    isMovie: item.searchResult.isMovie,
                    size: CGSize(width: posterWidth, height: posterHeight),
                    expandsToFillContainer: true
                )
            }
            .aspectRatio(2 / 3, contentMode: .fill)
            .frame(width: posterWidth, height: posterHeight)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 5) {
                Text(item.searchResult.displayTitle)
                    .font(.system(size: isTvOS ? 20 : 14, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                Text(item.searchResult.isMovie ? "Movie" : "TV Series")
                    .font(.caption2.weight(.medium))
                    .foregroundColor(.white.opacity(0.62))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 10)
        }
        .frame(width: cardWidth, height: posterHeight, alignment: .leading)
        .padding(7)
        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
        .shadow(color: .black.opacity(0.20), radius: 7, x: 0, y: 3)
        .heroSource(id: heroID, namespace: heroNamespace)
    }
}

struct CollectionCard: View {
    @ObservedObject var collection: LibraryCollection
    let visibleItems: ([LibraryItem]) -> [LibraryItem]
    var isLandscape: Bool = false
    @State private var showingRenameAlert = false
    @State private var renameText = ""
    @State private var landscapeBackdropURL: String?

    private var previewItems: [LibraryItem] { visibleItems(collection.items) }
    private var featuredItem: LibraryItem? {
        if let coverItemID = collection.coverItemID,
           let selected = previewItems.first(where: { $0.id == coverItemID }) {
            return selected
        }
        return previewItems.sorted(by: { $0.dateAdded < $1.dateAdded }).last
    }
    private var cardSide: CGFloat { isTvOS ? 320 : 160 * iPadScale }
    private var previewTileSide: CGFloat { isTvOS ? 158 : 78 * iPadScale }
    private var landscapeHeight: CGFloat { cardSide * 0.72 }

    var body: some View {
        Group {
            if isLandscape {
                ZStack(alignment: .bottomLeading) {
                    landscapeArtwork
                    LinearGradient(colors: [.clear, .black.opacity(0.28), .black.opacity(0.84)], startPoint: .center, endPoint: .bottom)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(collection.name).font(.subheadline.weight(.bold)).foregroundColor(.white).lineLimit(1)
                        Text("\(previewItems.count) items").font(.caption2.weight(.medium)).foregroundColor(.white.opacity(0.82))
                    }
                    .padding(11)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold)).foregroundColor(.white)
                        .padding(8)
                        .background(Circle().fill(.ultraThinMaterial).overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 1)))
                        .padding(9)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }
                .frame(maxWidth: .infinity)
                .frame(height: landscapeHeight)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                .shadow(color: .black.opacity(0.22), radius: 8, x: 0, y: 4)
            } else {
                VStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 16).fill(Color.white.opacity(0.08))
                        .frame(width: cardSide, height: cardSide).overlay(collectionPreview)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    VStack(spacing: 4) {
                        Text(collection.name).font(.caption).fontWeight(.semibold).lineLimit(1)
                        Text("\(previewItems.count) items").font(.caption2).foregroundColor(.secondary)
                    }.frame(width: cardSide)
                }
            }
        }
        .task(id: featuredItem?.searchResult.stableIdentity) {
            guard isLandscape,
                  let featured = featuredItem,
                  let image = await TMDBService.shared.getTitlelessFullHDBackdrop(
                    id: featured.searchResult.id,
                    mediaType: featured.searchResult.isMovie ? "movie" : "tv",
                    isAnime: false
                  ) else { return }
            landscapeBackdropURL = image.url
        }
#if !os(tvOS)
        .contextMenu {
            if collection.name != "Bookmarks" {
                if !previewItems.isEmpty {
                    Menu("Collection Cover") {
                        ForEach(previewItems) { item in
                            Button {
                                collection.coverItemID = item.id
                            } label: {
                                if collection.coverItemID == item.id {
                                    Label(item.searchResult.displayTitle, systemImage: "checkmark")
                                } else {
                                    Text(item.searchResult.displayTitle)
                                }
                            }
                        }
                    }
                }
                Button { renameText = collection.name; showingRenameAlert = true } label: { Label("Rename", systemImage: "pencil") }
                Button(role: .destructive) { LibraryManager.shared.deleteCollection(collection) } label: { Label("Delete", systemImage: "trash") }
            }
        }
        .modifier(CollectionRenameAlertModifier(isPresented: $showingRenameAlert, text: $renameText) {
            LibraryManager.shared.renameCollection(collection, name: renameText)
        })
#endif
    }

    @ViewBuilder
    private var landscapeArtwork: some View {
        if let featured = featuredItem {
            KFImage(URL(string: landscapeBackdropURL ?? LibraryPosterArtwork.urls(for: featured.searchResult).first ?? ""))
                .placeholder {
                    FallbackImageView(isMovie: featured.searchResult.isMovie, size: CGSize(width: cardSide, height: landscapeHeight), expandsToFillContainer: true)
                }
                .resizable().aspectRatio(contentMode: .fill)
                .frame(maxWidth: .infinity).frame(height: landscapeHeight).clipped()
        } else {
            RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white.opacity(0.10))
                .overlay(Image(systemName: "folder").font(.system(size: 30)).foregroundColor(.white.opacity(0.6)))
        }
    }

    @ViewBuilder
    @MainActor
    private var collectionPreview: some View {
        let recentItems = Array(previewItems.sorted(by: { $0.dateAdded < $1.dateAdded }).suffix(4))
        if recentItems.isEmpty {
            VStack {
                Image(systemName: "folder").font(.system(size: 40)).foregroundColor(.secondary)
                Text("Empty").font(.caption).foregroundColor(.secondary)
            }
        } else if recentItems.count == 1 {
            let single = recentItems[0]
            ResilientArtworkImage(urls: LibraryPosterArtwork.urls(for: single.searchResult), decodeSize: CGSize(width: 640, height: 640), contentMode: .fill) {
                FallbackImageView(isMovie: single.searchResult.isMovie, size: CGSize(width: cardSide, height: cardSide), expandsToFillContainer: true)
            }
            .aspectRatio(contentMode: .fill).frame(width: cardSide, height: cardSide).id(single.id)
        } else {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 2), spacing: 2) {
                ForEach(recentItems) { item in
                    ResilientArtworkImage(urls: LibraryPosterArtwork.urls(for: item.searchResult), decodeSize: CGSize(width: 320, height: 320), contentMode: .fill) {
                        FallbackImageView(isMovie: item.searchResult.isMovie, size: CGSize(width: previewTileSide, height: previewTileSide), expandsToFillContainer: true)
                    }
                    .aspectRatio(contentMode: .fill).frame(width: previewTileSide, height: previewTileSide).clipped().id(item.id)
                }
                ForEach(recentItems.count..<4, id: \.self) { _ in
                    Rectangle().fill(Color.gray.opacity(0.1)).frame(width: previewTileSide, height: previewTileSide)
                }
            }
        }
    }
}

#if !os(tvOS)
private struct CollectionRenameAlertModifier: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var text: String
    let onSave: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.alert("Rename Collection", isPresented: $isPresented) {
                TextField("Collection Name", text: $text)
                Button("Cancel", role: .cancel) { }
                Button("Save", action: onSave)
            } message: {
                Text("Enter a new name for this collection.")
            }
        } else {
            content.background {
#if os(iOS)
                CollectionRenameAlertPresenter(isPresented: $isPresented, text: $text, onSave: onSave)
                    .frame(width: 0, height: 0)
#endif
            }
        }
    }
}

#if os(iOS)
private struct CollectionRenameAlertPresenter: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    @Binding var text: String
    let onSave: () -> Void

    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.request = self
        controller.isPresentationRequested = isPresented
        controller.initialText = text
        DispatchQueue.main.async { [weak controller] in
            controller?.updatePresentation()
        }
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.request = nil
        controller.alert?.dismiss(animated: false)
    }

    final class Controller: UIViewController {
        var request: CollectionRenameAlertPresenter?
        var isPresentationRequested = false
        var initialText = ""
        weak var alert: UIAlertController?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            updatePresentation()
        }

        func updatePresentation() {
            guard request != nil else { return }
            guard isPresentationRequested else {
                alert?.dismiss(animated: true)
                return
            }
            guard viewIfLoaded?.window != nil, presentedViewController == nil, alert == nil else { return }
            let alert = UIAlertController(
                title: "Rename Collection",
                message: "Enter a new name for this collection.",
                preferredStyle: .alert
            )
            alert.addTextField { [initialText] in
                $0.placeholder = "Collection Name"
                $0.text = initialText
            }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
                self?.request?.isPresented = false
            })
            alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak self, weak alert] _ in
                guard let request = self?.request else { return }
                request.text = alert?.textFields?.first?.text ?? request.text
                request.isPresented = false
                request.onSave()
            })
            self.alert = alert
            present(alert, animated: true)
        }
    }
}
#endif
#endif

#Preview {
    LibraryView()
}
