//
//  LibraryCollection.swift
//  Sora
//

import Foundation
import Combine

/// Decodes a persisted array without allowing one malformed legacy element
/// to make every otherwise valid collection or library item disappear.
struct LossyDecodableArray<Element: Decodable>: Decodable {
    let elements: [Element]
    let discardedCount: Int
    let failureDetails: [String]

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var decoded: [Element] = []
        var discarded = 0
        var failures: [String] = []
        while !container.isAtEnd {
            let index = container.currentIndex
            let elementDecoder = try container.superDecoder()
            do {
                decoded.append(try Element(from: elementDecoder))
            } catch {
                discarded += 1
                failures.append("index=\(index): \(error.localizedDescription)")
            }
        }
        elements = decoded
        discardedCount = discarded
        failureDetails = Array(failures.prefix(12))
    }
}

private struct LossyLibraryItems: Decodable {
    let elements: [LibraryItem]
    let discardedCount: Int
    let failureDetails: [String]

    private struct AnyCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int?
        init?(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
        init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
    }

    init(from decoder: Decoder) throws {
        if let array = try? LossyDecodableArray<LibraryItem>(from: decoder) {
            elements = array.elements
            discardedCount = array.discardedCount
            failureDetails = array.failureDetails
            return
        }
        let container = try decoder.container(keyedBy: AnyCodingKey.self)
        var decoded: [LibraryItem] = []
        var discarded = 0
        var failures: [String] = []
        for key in container.allKeys {
            do {
                let item = try container.decode(LibraryItem.self, forKey: key)
                decoded.append(item)
            } catch {
                discarded += 1
                failures.append("key=\(key.stringValue): \(error.localizedDescription)")
            }
        }
        elements = decoded
        discardedCount = discarded
        failureDetails = Array(failures.prefix(12))
    }
}

final class LibraryCollection: ObservableObject, Codable, Identifiable, Equatable {
    @Published var items: [LibraryItem] = []
    var id: UUID
    @Published var name: String
    // LibraryItem.id is the stable TMDB media identity (String), not a UUID.
    @Published var coverItemID: String?
    var description: String?
    var createdAt: Date

    init(id: UUID = UUID(), name: String, items: [LibraryItem] = [], description: String? = nil, createdAt: Date = Date(), coverItemID: String? = nil) {
        self.id = id
        self.name = name
        self.coverItemID = coverItemID
        self.items = items
        self.description = description
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case coverItemID
        case items
        case libraryItems
        case entries
        case media
        case contents
        case description
        case createdAt
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(coverItemID, forKey: .coverItemID)
        try container.encode(items, forKey: .items)
        try container.encode(description, forKey: .description)
        try container.encode(createdAt, forKey: .createdAt)
    }

    required convenience init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let name = try container.decode(String.self, forKey: .name)
        let coverItemID = try container.decodeIfPresent(String.self, forKey: .coverItemID)
        let decodedItems =
            (try? container.decode(LossyLibraryItems.self, forKey: .items))
            ?? (try? container.decode(LossyLibraryItems.self, forKey: .libraryItems))
            ?? (try? container.decode(LossyLibraryItems.self, forKey: .entries))
            ?? (try? container.decode(LossyLibraryItems.self, forKey: .media))
            ?? (try? container.decode(LossyLibraryItems.self, forKey: .contents))
        let items = decodedItems?.elements ?? []
        if let dropped = decodedItems?.discardedCount, dropped > 0 {
            Logger.shared.log(
                "LibraryCollection: skipped \(dropped) unreadable legacy item(s) in collection \(id); details=\(decodedItems?.failureDetails.joined(separator: " | ") ?? "unavailable")",
                type: "Error"
            )
        }
        let description = try container.decodeIfPresent(String.self, forKey: .description)
        let createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
            ?? items.map(\.dateAdded).min()
            ?? Date()
        self.init(id: id, name: name, items: items, description: description, createdAt: createdAt, coverItemID: coverItemID)
    }

    static func == (lhs: LibraryCollection, rhs: LibraryCollection) -> Bool {
        lhs.id == rhs.id
    }
}
