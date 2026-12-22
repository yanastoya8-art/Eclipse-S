//
//  AddToCollectionView.swift
//  Sora
//
//  Created by Francesco on 08/09/25.
//

import SwiftUI

struct AddToCollectionView: View {
    let searchResult: TMDBSearchResult
    var trackerTargets: [TrackerCollectionTarget] = []
    @ObservedObject private var profiles = ProfileManager.shared
    @Environment(\\.dismiss) var dismiss

    @StateObject private var accentColorManager = AccentColorManager.shared
    @ObservedObject private var libraryManager = LibraryManager.shared
    @State private var showingCreateSheet = false
    @State private var authority = ProgressManager.shared.profileMutationAuthority()

    private var selectedCollectionIDs: Set<UUID> {
        let collections = libraryManager.collections
        let item = self.item
        let selectedIDs: [UUID] = collections.compactMap { collection in
            libraryManager.isItemInCollection(collection.id, item: item) ? collection.id : nil
        }
        return Set(selectedIDs)
    }

#if os(tvOS)
    private enum TVFocus: Hashable {
        case collection(UUID)
        case create
        case done
    }

    @FocusState private var tvFocus: TVFocus?
#endif

    var item: LibraryItem { LibraryItem(searchResult: searchResult) }

    var body: some View {
        NavigationView {
            VStack {
                List {
                    localCollectionsSection
                }

                Button("Create New Collection") {
                    guard authority.map(ProgressManager.shared.profileMutationAuthorityIsCurrent) == true else { return }
                    showingCreateSheet = true
                }
                .padding()
#if os(tvOS)
                .buttonStyle(.borderedProminent)
                .focused($tvFocus, equals: .create)
#endif

#if os(tvOS)
                Button("Done") {
                    dismiss()
                }
                .padding(.bottom)
                .buttonStyle(.bordered)
                .focused($tvFocus, equals: .done)
                .accessibilityIdentifier("tv.addToCollection.done")
#endif
            }
            .navigationTitle("Add to Collection")
#if !os(tvOS)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
#endif
        }
        .providerNavigationStyle()
        .disabled(profiles.isKidsModeActive)
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name.activeProfileDidChange)) { _ in dismiss() }
        .sheet(isPresented: $showingCreateSheet) {
            CreateCollectionView()
        }
#if os(tvOS)
        .onAppear {
            tvFocus = libraryManager.collections.first.map { .collection($0.id) } ?? .create
        }
        .onChange(of: showingCreateSheet) { _, isPresented in
            if !isPresented {
                tvFocus = .create
            }
        }
#endif
    }

    private var localCollectionsSection: some View {
        Section(header: Text("Local")) {
            ForEach(libraryManager.collections) { collection in
                collectionRow(collection)
            }
        }
    }

    private func collectionRow(_ collection: LibraryCollection) -> some View {
        let isSelected = selectedCollectionIDs.contains(collection.id)

        return Button {
            toggleMembership(in: collection)
        } label: {
            HStack {
                Image(systemName: collection.name == "Bookmarks" ? "bookmark.fill" : "folder")
                    .foregroundColor(collection.name == "Bookmarks" ? .yellow : .primary)

                VStack(alignment: .leading) {
                    Text(collection.name)
                        .fontWeight(collection.name == "Bookmarks" ? .semibold : .regular)

                    if let description = collection.description {
                        Text(description)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundColor(accentColorManager.currentAccentColor)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
#if os(tvOS)
        .buttonStyle(TVGlassRowButtonStyle())
        .focused($tvFocus, equals: .collection(collection.id))
#else
        .buttonStyle(.plain)
#endif
        .accessibilityLabel(collection.name)
        .accessibilityValue(isSelected ? "Included" : "Not included")
        .accessibilityHint("Toggles this title in the collection.")
    }

    private func toggleMembership(in collection: LibraryCollection) {
        guard authority.map(ProgressManager.shared.profileMutationAuthorityIsCurrent) == true else { return }

        let isSelected = selectedCollectionIDs.contains(collection.id)
        if isSelected {
            libraryManager.removeItem(from: collection.id, item: item)
        } else {
            libraryManager.addItem(to: collection.id, item: item)
        }
    }
}
