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

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var decoded: [Element] = []
        var discarded = 0
        while !container.isAtEnd {
            let elementDecoder = try container.superDecoder()
            do {
                decoded.append(try Element(from: elementDecoder))
            } catch {
                discarded += 1
            }
        }
        elements = decoded
        discardedCount = discarded
    }
}

final class LibraryCollection: ObservableObject, Codable, Identifiable, Equatable {
    @Published var items: [LibraryItem] = []
    var id: UUID
    @Published var name: String
    var description: String?
    var createdAt: Date

    init(id: UUID = UUID(), name: String, items: [LibraryItem] = [], description: String? = nil, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.items = items
        self.description = description
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case items
        case description
        case createdAt
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(items, forKey: .items)
        try container.encode(description, forKey: .description)
        try container.encode(createdAt, forKey: .createdAt)
    }

    required convenience init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let name = try container.decode(String.self, forKey: .name)
        let decodedItems = try container.decodeIfPresent(LossyDecodableArray<LibraryItem>.self, forKey: .items)
        let items = decodedItems?.elements ?? []
        if let dropped = decodedItems?.discardedCount, dropped > 0 {
            Logger.shared.log(
                "LibraryCollection: skipped \(dropped) unreadable legacy item(s) in collection \(id); retained all readable items",
                type: "Error"
            )
        }
        let description = try container.decodeIfPresent(String.self, forKey: .description)
        let createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
            ?? items.map(\\.dateAdded).min()
            ?? Date()
        self.init(id: id, name: name, items: items, description: description, createdAt: createdAt)
    }

    static func == (lhs: LibraryCollection, rhs: LibraryCollection) -> Bool {
        lhs.id == rhs.id
    }
}
