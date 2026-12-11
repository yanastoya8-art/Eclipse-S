//
//  LibraryItem.swift
//  Sora
//
//  Created by Francesco on 08/09/25.
//

import Foundation

struct LibraryItem: Codable, Identifiable, Sendable {

    var id: String { searchResult.stableIdentity }
    let searchResult: TMDBSearchResult
    var dateAdded: Date = Date()

    private enum CodingKeys: String, CodingKey {
        case searchResult
        case dateAdded
    }

    init(searchResult: TMDBSearchResult, dateAdded: Date = Date()) {
        self.searchResult = searchResult
        self.dateAdded = dateAdded
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        searchResult = try container.decode(TMDBSearchResult.self, forKey: .searchResult)
        // Older saved collections did not always persist dateAdded.
        dateAdded = try container.decodeIfPresent(Date.self, forKey: .dateAdded) ?? .distantPast
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(searchResult, forKey: .searchResult)
        try container.encode(dateAdded, forKey: .dateAdded)
    }
}
