import XCTest
@testable import Eclipse

final class BrowseFilterPreferencesPersistenceTests: XCTestCase {
    func testLegacyDisplayLabelKeysRestoreAnimeAlongsideMovieAndTV() throws {
        let json = """
        {
          "mediaTypeRawValue": "Anime",
          "configurationsByMediaType": {
            "Movies": {
              "selectedGenreKeys": ["tmdb-14"],
              "excludedGenreKeys": [],
              "selectedYears": [2024],
              "excludedYears": [],
              "selectedCountryCodes": ["US"],
              "sortRawValue": "newest",
              "minimumRating": 6,
              "ageRatingRawValue": "all"
            },
            "TV Shows": {
              "selectedGenreKeys": ["tmdb-18"],
              "excludedGenreKeys": [],
              "selectedYears": [2023],
              "excludedYears": [],
              "selectedCountryCodes": ["KR"],
              "sortRawValue": "popularity.desc",
              "minimumRating": 0,
              "ageRatingRawValue": "all"
            },
            "Anime": {
              "selectedGenreKeys": ["keyword-romance"],
              "excludedGenreKeys": ["keyword-harem"],
              "selectedYears": [2022],
              "excludedYears": [2021],
              "selectedCountryCodes": ["JP"],
              "sortRawValue": "vote_average.desc",
              "minimumRating": 7,
              "ageRatingRawValue": "teen"
            }
          }
        }
        """.data(using: .utf8)!

        let restored = try JSONDecoder().decode(BrowseFilterPreferences.self, from: json)

        XCTAssertEqual(restored.mediaTypeRawValue, "anime")
        XCTAssertEqual(Set(restored.configurationsByMediaType.keys), Set(["movie", "tv", "anime"]))
        XCTAssertEqual(restored.configurationsByMediaType["movie"]?.selectedGenreKeys, ["tmdb-14"])
        XCTAssertEqual(restored.configurationsByMediaType["tv"]?.selectedGenreKeys, ["tmdb-18"])
        XCTAssertEqual(restored.configurationsByMediaType["anime"]?.selectedGenreKeys, ["keyword-romance"])
        XCTAssertEqual(restored.configurationsByMediaType["anime"]?.excludedGenreKeys, ["keyword-harem"])
        XCTAssertEqual(restored.configurationsByMediaType["anime"]?.selectedCountryCodes, ["JP"])
        XCTAssertEqual(restored.configurationsByMediaType["anime"]?.minimumRating, 7)
    }

    func testCanonicalCategoryKeysSurviveEncodeAndDecode() throws {
        let configuration = BrowseFilterConfiguration(
            selectedGenreKeys: ["keyword-isekai"],
            excludedGenreKeys: ["keyword-harem"],
            selectedYears: [2025],
            excludedYears: [2020],
            selectedCountryCodes: ["JP"],
            sortRawValue: "newest",
            minimumRating: 7.5,
            ageRatingRawValue: "teen"
        )
        let preferences = BrowseFilterPreferences(
            mediaTypeRawValue: "anime",
            configurationsByMediaType: [
                "movie": BrowseFilterConfiguration(
                    selectedGenreKeys: [], excludedGenreKeys: [], selectedYears: [],
                    excludedYears: [], selectedCountryCodes: [], sortRawValue: "newest",
                    minimumRating: 6, ageRatingRawValue: "all"
                ),
                "tv": BrowseFilterConfiguration(
                    selectedGenreKeys: [], excludedGenreKeys: [], selectedYears: [],
                    excludedYears: [], selectedCountryCodes: [], sortRawValue: "newest",
                    minimumRating: 0, ageRatingRawValue: "all"
                ),
                "anime": configuration
            ]
        )

        let encoded = try JSONEncoder().encode(preferences)
        let restored = try JSONDecoder().decode(BrowseFilterPreferences.self, from: encoded)

        XCTAssertEqual(restored.configurationsByMediaType["anime"], configuration)
        XCTAssertEqual(Set(restored.configurationsByMediaType.keys), Set(["movie", "tv", "anime"]))
    }
    func testHaremKeywordFilterIsSentThroughAniListTagIncludeAndExclude() {
        let included = AniListAnimeCatalogFilterBuilder.arguments(
            filters: ["animeKeywords": ["Harem"]],
            defaults: UserDefaults(suiteName: "harem-include-test")!
        )
        XCTAssertTrue(included.contains("tag_in: [\\"Harem\\"]"))

        let excluded = AniListAnimeCatalogFilterBuilder.arguments(
            filters: ["excludedAnimeKeywords": ["Harem"]],
            defaults: UserDefaults(suiteName: "harem-exclude-test")!
        )
        XCTAssertTrue(excluded.contains("tag_not_in:"))
        XCTAssertTrue(excluded.contains("\\"Harem\\""))
    }

    func testAniListBrowseTaxonomyParserSeparatesGenresFromTagsAndValidatesIDs() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "data": [
                "a0": [
                    "id": 101,
                    "idMal": 202,
                    "format": "TV",
                    "genres": ["Fantasy", "Adventure"],
                    "tags": [
                        ["name": "Harem", "rank": 90, "isMediaSpoiler": false],
                        ["name": "Spoiler Tag", "rank": 40, "isMediaSpoiler": true]
                    ]
                ],
                "a1": [
                    "id": 999,
                    "genres": ["Romance"],
                    "tags": []
                ]
            ]
        ])
        let seeds = try AniListService.parseAnimeBrowseIdentitySeeds(
            from: data,
            identifiers: [101, 102]
        )
        XCTAssertEqual(Set(seeds[101]?.animeGenres ?? []), Set(["Fantasy", "Adventure"]))
        XCTAssertEqual(seeds[101]?.animeTags, ["Harem"])
        XCTAssertNil(seeds[102], "A mismatched AniList ID must not attach metadata to another title")
    }

    func testAnimeIdentitySeedMergesFreshGenresAndTagsInsteadOfKeepingStalePartialData() {
        let cached = AnimeMediaIdentitySeed(
            anilistId: 101,
            malId: 202,
            animeTags: ["Isekai"]
        )
        let refreshed = AnimeMediaIdentitySeed(
            anilistId: 101,
            malId: 202,
            animeGenres: ["Fantasy", "Adventure"],
            animeTags: ["Harem"]
        )
        let merged = cached.merging(refreshed)
        XCTAssertEqual(Set(merged.animeGenres ?? []), Set(["Fantasy", "Adventure"]))
        XCTAssertEqual(Set(merged.animeTags ?? []), Set(["Isekai", "Harem"]))
    }

    func testAnimeGenreFilteringUsesGenreMetadataNotTagMetadata() {
        XCTAssertTrue(AnimeBrowseMetadataFilterPolicy.includes(
            selectedGenres: ["Fantasy"],
            excludedGenres: [],
            selectedTags: [],
            excludedTags: [],
            metadataGenres: ["Fantasy", "Adventure"],
            metadataTags: ["Isekai", "Magic"]
        ))
        XCTAssertFalse(AnimeBrowseMetadataFilterPolicy.includes(
            selectedGenres: ["Romance"],
            excludedGenres: [],
            selectedTags: [],
            excludedTags: [],
            metadataGenres: ["Fantasy"],
            metadataTags: ["Romance"]
        ))
        XCTAssertTrue(AnimeBrowseMetadataFilterPolicy.includes(
            selectedGenres: ["Fantasy"],
            excludedGenres: [],
            selectedTags: [],
            excludedTags: [],
            metadataGenres: nil,
            metadataTags: ["Magic"]
        ), "Missing genre metadata must defer to AniList's provider-side filter")
    }

    func testAnimeBrowseRejectsNonAnimeAndNonAnimationTMDBMappings() {
        XCTAssertTrue(AnimeBrowseEligibilityPolicy.includes(
            mediaType: "tv", genreIDs: [16, 18], hasAnimeIdentity: true
        ))
        XCTAssertFalse(AnimeBrowseEligibilityPolicy.includes(
            mediaType: "tv", genreIDs: [18, 10765], hasAnimeIdentity: true
        ))
        XCTAssertTrue(AnimeBrowseEligibilityPolicy.includes(
            mediaType: "movie", genreIDs: [16], hasAnimeIdentity: true
        ), "Verified AniList anime movies are valid anime results")
        XCTAssertFalse(AnimeBrowseEligibilityPolicy.includes(
            mediaType: "tv", genreIDs: [16], hasAnimeIdentity: false
        ))
    }

    func testAnimeAgeRatingUsesTMDBFirstAndAniListOnlyAsAdultFallback() {
        XCTAssertEqual(
            AnimeAgeRatingResolutionPolicy.resolvedRating(tmdbRating: .general, aniListIsAdult: true),
            .general,
            "TMDB remains authoritative even if AniList marks the title adult"
        )
        XCTAssertEqual(
            AnimeAgeRatingResolutionPolicy.resolvedRating(tmdbRating: .unknown, aniListIsAdult: true),
            .adult
        )
        XCTAssertEqual(
            AnimeAgeRatingResolutionPolicy.resolvedRating(tmdbRating: nil, aniListIsAdult: false),
            .unknown
        )
        XCTAssertFalse(AnimeAgeRatingResolutionPolicy.shouldInclude(.general))
        XCTAssertFalse(AnimeAgeRatingResolutionPolicy.shouldInclude(.age10))
        XCTAssertFalse(AnimeAgeRatingResolutionPolicy.shouldInclude(.unknown))
        XCTAssertTrue(AnimeAgeRatingResolutionPolicy.shouldInclude(.teen))
    }
}
