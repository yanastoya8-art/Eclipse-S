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
        case search_result
        case dateAdded
        case date_added
        case media
        case result
        case item
    }

    init(searchResult: TMDBSearchResult, dateAdded: Date = Date()) {
        self.searchResult = searchResult
        self.dateAdded = dateAdded
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedResult =
            (try? container.decode(TMDBSearchResult.self, forKey: .searchResult))
            ?? (try? container.decode(TMDBSearchResult.self, forKey: .search_result))
            ?? (try? container.decode(TMDBSearchResult.self, forKey: .media))
            ?? (try? container.decode(TMDBSearchResult.self, forKey: .result))
            ?? (try? container.decode(TMDBSearchResult.self, forKey: .item))
            // Some early library exports stored the catalogue record directly,
            // rather than wrapping it in a "searchResult" property.
            ?? (try? TMDBSearchResult(from: decoder))
        guard let decodedResult else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Library item contains no decodable catalogue record in a supported legacy format."
                )
            )
        }
        searchResult = decodedResult
        // Older saved collections did not always persist dateAdded.
        dateAdded = (try? container.decode(Date.self, forKey: .dateAdded))
            ?? (try? container.decode(Date.self, forKey: .date_added))
            ?? .distantPast
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(searchResult, forKey: .searchResult)
        try container.encode(dateAdded, forKey: .dateAdded)
    }
}
