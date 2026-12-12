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
        case mediaItem
        case content
        case value
        case payload
        case data
    }

    private struct AnyCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int?
        init?(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
        init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
    }

    private static func decodeCatalogueRecord(from decoder: Decoder, depth: Int = 0) -> TMDBSearchResult? {
        if let result = try? TMDBSearchResult(from: decoder) { return result }
        guard depth < 3,
              let container = try? decoder.container(keyedBy: AnyCodingKey.self) else { return nil }
        for key in container.allKeys {
            guard let nested = try? container.superDecoder(forKey: key) else { continue }
            if let result = decodeCatalogueRecord(from: nested, depth: depth + 1) { return result }
        }
        return nil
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
            ?? (try? container.decode(TMDBSearchResult.self, forKey: .mediaItem))
            ?? (try? container.decode(TMDBSearchResult.self, forKey: .content))
            ?? (try? container.decode(TMDBSearchResult.self, forKey: .value))
            ?? (try? container.decode(TMDBSearchResult.self, forKey: .payload))
            ?? (try? container.decode(TMDBSearchResult.self, forKey: .data))
            // Search nested wrappers as well as root-level legacy records.
            ?? Self.decodeCatalogueRecord(from: decoder)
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
