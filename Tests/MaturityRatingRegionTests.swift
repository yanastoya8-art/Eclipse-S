import XCTest
@testable import Eclipse

final class MaturityRatingRegionTests: XCTestCase {

    func testTaizenAgeRatingParserMapsAllAgesPGAndPG13ForScheduleFiltering() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "data": [
                "a0": ["id": 101, "ageRating": ["rating": "All Ages"]],
                "a1": ["id": 102, "ageRating": ["rating": "PG"]],
                "a2": ["id": 103, "ageRating": ["rating": "PG-13"]]
            ]
        ])

        let ratings = try TaizenAnimeAgeRatingService.parseRatings(
            from: data,
            identifiers: [101, 102, 103]
        )

        XCTAssertEqual(ratings[101], .general)
        XCTAssertEqual(ratings[102], .age10)
        XCTAssertEqual(ratings[103], .teen)
        XCTAssertTrue(ScheduleAllAgesPolicy.shouldExclude(rating: ratings[101], enabled: true))
        XCTAssertFalse(ScheduleAllAgesPolicy.shouldExclude(rating: ratings[102], enabled: true))
        XCTAssertFalse(ScheduleAllAgesPolicy.shouldExclude(rating: ratings[103], enabled: true))
    }

    func testTaizenAgeRatingParserFallsBackToRegionalCertificationWhenMALRatingIsMissing() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "data": [
                "a0": [
                    "id": 104,
                    "ageRating": [
                        "rating": NSNull(),
                        "certifications": [
                            ["region": "US", "rating": "TV-14"]
                        ]
                    ]
                ],
                "a1": [
                    "id": 105,
                    "ageRating": [
                        "rating": NSNull(),
                        "certifications": [
                            ["region": "US", "rating": "TV-MA"]
                        ]
                    ]
                ]
            ]
        ])

        let ratings = try TaizenAnimeAgeRatingService.parseRatings(
            from: data,
            identifiers: [104, 105]
        )

        XCTAssertEqual(ratings[104], .age14)
        XCTAssertEqual(ratings[105], .age17)
    }

    func testJikanAnimeRatingParserMapsAllOfficialMALAgeLabels() throws {
        let cases: [(String, MaturityRating)] = [
            ("G - All Ages", .general),
            ("PG - Children", .age10),
            ("PG-13 - Teens 13 or older", .teen),
            ("R - 17+ (violence & profanity)", .age17),
            ("R+ - Mild Nudity", .age17),
            ("Rx - Hentai", .adult)
        ]
        for (label, expected) in cases {
            let data = try JSONSerialization.data(withJSONObject: [
                "data": ["rating": label]
            ])
            XCTAssertEqual(
                JikanAnimeAgeRatingService.parseRating(from: data),
                expected,
                "Unexpected Jikan classification for \(label)"
            )
        }
    }

    func testJikanAnimeMetadataParserReturnsNormalizedStudioNames() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "data": [
                "studios": [
                    ["name": "Toei Animation"],
                    ["name": " Madhouse "],
                    ["name": "Toei Animation"],
                    ["name": ""]
                ]
            ]
        ])
        XCTAssertEqual(
            JikanAnimeAgeRatingService.parseStudioNames(from: data),
            ["Madhouse", "Toei Animation"]
        )
    }

    func testMALAnimeRatingParserKeepsPGSeparateFromAllAges() {
        XCTAssertEqual(MALMetadataService.parseMaturityRating("G - All Ages"), .general)
        XCTAssertEqual(MALMetadataService.parseMaturityRating("PG - Children"), .age10)
        XCTAssertEqual(MALMetadataService.parseMaturityRating("PG-13 - Teens 13 or older"), .teen)
    }

    func testTaizenAgeRatingParserRejectsMismatchedIDsAndKeepsMissingRatingsUnknown() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "data": [
                "a0": ["id": 999, "ageRating": ["rating": "All Ages"]],
                "a1": ["id": 102]
            ]
        ])

        let ratings = try TaizenAnimeAgeRatingService.parseRatings(
            from: data,
            identifiers: [101, 102]
        )

        XCTAssertEqual(ratings[101], .unknown)
        XCTAssertEqual(ratings[102], .unknown)
        XCTAssertFalse(ScheduleAllAgesPolicy.shouldExclude(rating: ratings[101], enabled: true))
    }

    func testIndianCBFCAdultsOnlyIsNotAllAges() {
        XCTAssertEqual(MaturityRating.classify(certification: "A", region: "IN"), .adult)
        XCTAssertTrue(MaturityRating.classify(certification: "A", region: "IN").isBlockedForKids)
    }

    func testDescriptiveAllAgesLabelsAreClassifiedAsGeneral() {
        for label in ["All Ages", "ALL AGES", "All-Ages", "G - All Ages", "General Audience", "Everyone"] {
            XCTAssertEqual(
                MaturityRating.classify(certification: label),
                .general,
                "\(label) must be treated as an explicit All Ages rating"
            )
        }
        XCTAssertTrue(ScheduleAllAgesPolicy.shouldExclude(
            rating: MaturityRating.classify(certification: "All Ages"),
            enabled: true
        ))
    }

    func testScheduleMinimumAgePolicyUsesDifferentMovieAndTVThresholds() {
        XCTAssertTrue(ScheduleAllAgesPolicy.shouldExclude(
            rating: .general, minimum: .teen, hideAllAges: false
        ))
        XCTAssertTrue(ScheduleAllAgesPolicy.shouldExclude(
            rating: .age12, minimum: .teen, hideAllAges: false
        ))
        XCTAssertFalse(ScheduleAllAgesPolicy.shouldExclude(
            rating: .teen, minimum: .teen, hideAllAges: false
        ))

        XCTAssertTrue(ScheduleAllAgesPolicy.shouldExclude(
            rating: .teen, minimum: .age14, hideAllAges: false
        ))
        XCTAssertFalse(ScheduleAllAgesPolicy.shouldExclude(
            rating: .age14, minimum: .age14, hideAllAges: false
        ))
    }

    func testCatalogMinimumAgePolicyRejectsMissingAndUnknownRatings() {
        XCTAssertFalse(CatalogAgeRatingFilterPolicy.shouldInclude(
            rating: nil, minimum: .age14, hideAllAges: false
        ))
        XCTAssertFalse(CatalogAgeRatingFilterPolicy.shouldInclude(
            rating: .unknown, minimum: .age14, hideAllAges: false
        ))
        XCTAssertFalse(CatalogAgeRatingFilterPolicy.shouldInclude(
            rating: .teen, minimum: .age14, hideAllAges: false
        ))
        XCTAssertTrue(CatalogAgeRatingFilterPolicy.shouldInclude(
            rating: .age14, minimum: .age14, hideAllAges: false
        ))
        XCTAssertFalse(CatalogAgeRatingFilterPolicy.shouldInclude(
            rating: .general, minimum: nil, hideAllAges: true
        ))
        XCTAssertTrue(CatalogAgeRatingFilterPolicy.shouldInclude(
            rating: .unknown, minimum: nil, hideAllAges: true
        ))
    }

    func testScheduleUnknownRatingsRemainVisibleForMinimumAgeRules() {
        XCTAssertFalse(ScheduleAllAgesPolicy.shouldExclude(
            rating: nil, minimum: .teen, hideAllAges: false
        ))
        XCTAssertFalse(ScheduleAllAgesPolicy.shouldExclude(
            rating: .unknown, minimum: .age14, hideAllAges: false
        ))
        XCTAssertFalse(ScheduleAllAgesPolicy.shouldExclude(
            rating: nil, minimum: nil, hideAllAges: true
        ))
        XCTAssertFalse(ScheduleAllAgesPolicy.shouldExclude(
            rating: .unknown, minimum: nil, hideAllAges: true
        ))
        XCTAssertTrue(ScheduleAllAgesPolicy.shouldExclude(
            rating: .general, minimum: nil, hideAllAges: true
        ))
    }

    func testAllAgesBoardsKeepTheirMeaning() {
        for region in ["ES", "SE", "JP"] {
            XCTAssertEqual(
                MaturityRating.classify(certification: "A", region: region), .general,
                "\(region) uses A for all ages; a global adult mapping would over-block it"
            )
        }

        XCTAssertEqual(MaturityRating.classify(certification: "A"), .general)
    }

    func testIndianParentalGuidanceAndRestrictedTiers() {
        XCTAssertEqual(MaturityRating.classify(certification: "UA", region: "IN"), .age12)
        XCTAssertEqual(MaturityRating.classify(certification: "S", region: "IN"), .adult)
        XCTAssertEqual(MaturityRating.classify(certification: "U", region: "IN"), .general)
    }

    func testGroupedClassificationUsesTheIssuingRegion() {

        XCTAssertEqual(MaturityRating.classify(certificationsByRegion: ["IN": ["A"]]), .adult)
    }

    func testWorldwideFallbackStillClassifiesPerRegion() {

        let preferred = Set(MaturityRating.preferredRegions)
        guard let adultsOnlyRegion = ["IN", "CA"].first(where: { !preferred.contains($0) }),
              let allAgesRegion = ["ES", "SE", "JP"].first(where: { !preferred.contains($0) }) else {
            return XCTFail("no unpreferred board left to pin the fallback on this host")
        }
        XCTAssertEqual(
            MaturityRating.classify(certificationsByRegion: [adultsOnlyRegion: ["A"]]), .adult
        )
        XCTAssertEqual(
            MaturityRating.classify(
                certificationsByRegion: [adultsOnlyRegion: ["A"], allAgesRegion: ["A"]]
            ), .adult,
            "the strictest reading across regions wins once no preferred region rated it"
        )
    }

    func testPreferredRegionWinsOverAStricterForeignBoard() {

        let preferred = MaturityRating.preferredRegions
        guard let localRegion = preferred.first,
              let foreignRegion = ["IN", "CA"].first(where: { !preferred.contains($0) }) else {
            return XCTFail("no unpreferred strict board left to contrast on this host")
        }
        XCTAssertEqual(
            MaturityRating.classify(
                certificationsByRegion: [localRegion: ["G"], foreignRegion: ["A"]]
            ), .general
        )
    }

    func testGulfStylePGTiersReadTheirAgeNotTheBarePrefix() {

        XCTAssertEqual(MaturityRating.classify(certification: "PG18"), .adult)
        XCTAssertEqual(MaturityRating.classify(certification: "PG15"), .mature)
        XCTAssertEqual(MaturityRating.classify(certification: "PG13"), .teen)
        XCTAssertEqual(MaturityRating.classify(certification: "PG12"), .age12)
    }

    func testBarePGIsStillGeneral() {
        XCTAssertEqual(MaturityRating.classify(certification: "PG"), .general)
        XCTAssertEqual(MaturityRating.classify(certification: "TV-PG"), .general)
    }

    func testPG13AndTV14MeetTeenCatalogThreshold() {
        XCTAssertEqual(MaturityRating.classify(certification: "PG-13"), .teen)
        XCTAssertEqual(MaturityRating.classify(certification: "TV-14"), .age14)
        XCTAssertEqual(MaturityRating.classify(certification: "PG"), .general)
        XCTAssertEqual(MaturityRating.classify(certification: "TV-PG"), .general)
        XCTAssertEqual(MaturityRating.classify(certification: "G"), .general)
        XCTAssertEqual(MaturityRating.classify(certification: "NR"), .unknown)
    }

    func testMyAnimeListPG13ThresholdUsesItsOwnRatingScale() {
        XCTAssertEqual(MaturityRating.classify(certification: "G"), .general)
        XCTAssertEqual(MaturityRating.classify(certification: "PG"), .general)
        XCTAssertEqual(MaturityRating.classify(certification: "PG-13"), .teen)
        XCTAssertEqual(MaturityRating.classify(certification: "R"), .age17)
        XCTAssertEqual(MaturityRating.classify(certification: "R+"), .age17)
        XCTAssertEqual(MaturityRating.classify(certification: "Rx"), .adult)
    }

    func testPGTiersAgreeWithTheBareAgeBoards() {

        XCTAssertEqual(
            MaturityRating.classify(certification: "PG15"),
            MaturityRating.classify(certification: "15")
        )
    }

    func testCommonBoardsAreUnaffectedByTheRegionParameter() {
        XCTAssertEqual(MaturityRating.classify(certification: "TV-MA", region: "US"), .age17)
        XCTAssertEqual(MaturityRating.classify(certification: "R", region: "US"), .age17)
        XCTAssertEqual(MaturityRating.classify(certification: "NC-17", region: "US"), .adult)
        XCTAssertEqual(MaturityRating.classify(certification: "18", region: "GB"), .adult)
        XCTAssertEqual(MaturityRating.classify(certification: "U", region: "GB"), .general)
    }

    func testStrictestWithinOneRegionStillWins() {

        XCTAssertEqual(
            MaturityRating.classify(certifications: ["TV-14", "TV-MA"], region: "US"), .age17
        )
    }

    func testDisplayedCertificationMatchesPreferredRegionFilter() throws {
        let certifications = ["US": ["TV-MA"], "GB": ["18"], "JP": ["15"]]
        let selected = try XCTUnwrap(MaturityRating.preferredCertification(
            certificationsByRegion: certifications,
            regions: ["GB", "US"]
        ))

        XCTAssertEqual(selected.value, "18")
        XCTAssertEqual(selected.region, "GB")
        XCTAssertTrue(BrowseAgeRating.adult.includes(selected.rating))

        let japanese = try XCTUnwrap(MaturityRating.preferredCertification(
            certificationsByRegion: certifications,
            regions: ["JP", "US", "GB"]
        ))
        XCTAssertEqual(japanese.value, "15")
        XCTAssertFalse(BrowseAgeRating.adult.includes(japanese.rating))
    }

    func testCertificationDisplayUsesStrictestKnownRatingWithinSelectedRegion() throws {
        let certifications = ["US": ["NR", "TV-14", "TV-MA", " "], "GB": ["18"]]
        let selected = try XCTUnwrap(MaturityRating.preferredCertification(
            certificationsByRegion: certifications,
            regions: ["US", "GB"]
        ))

        XCTAssertEqual(selected.value, "TV-MA")
        XCTAssertEqual(selected.rating, .age17)
        XCTAssertFalse(BrowseAgeRating.adult.includes(selected.rating))
    }

    func testCertificationFallbackUsesIssuingRegionAndKeepsUnknownFailClosed() throws {
        let selected = try XCTUnwrap(MaturityRating.preferredCertification(
            certificationsByRegion: ["US": ["NR"], "ES": ["A"], "IN": ["A"]],
            regions: ["US", "GB"]
        ))
        XCTAssertEqual(selected.region, "IN")
        XCTAssertEqual(selected.rating, .adult)

        let unknown = try XCTUnwrap(MaturityRating.preferredCertification(
            certificationsByRegion: ["US": ["NR"], "GB": ["  "]],
            regions: ["US", "GB"]
        ))
        XCTAssertEqual(unknown.value, "NR")
        XCTAssertEqual(unknown.rating, .unknown)
        XCTAssertFalse(BrowseAgeRating.adult.includes(unknown.rating))
        XCTAssertTrue(unknown.rating.isBlockedForKids)
    }

    func testMovieAndTelevisionCertificationAdaptersShareFilterVerdict() throws {
        let movieData = try JSONSerialization.data(withJSONObject: [
            "results": [
                ["iso_3166_1": "US", "release_dates": [
                    ["certification": "PG-13", "release_date": "2026-01-01", "type": 3],
                    ["certification": "NC-17", "release_date": "2026-02-01", "type": 4]
                ]],
                ["iso_3166_1": "US", "release_dates": [
                    ["certification": "R", "release_date": "2026-03-01", "type": 3]
                ]]
            ]
        ])
        let movie = try JSONDecoder().decode(TMDBReleaseDates.self, from: movieData)
        let television = TMDBContentRatings(results: [
            TMDBContentRating(descriptors: nil, iso31661: "US", rating: "TV-MA"),
            TMDBContentRating(descriptors: nil, iso31661: "GB", rating: "12"),
            TMDBContentRating(descriptors: nil, iso31661: "DE", rating: "16")
        ])

        XCTAssertEqual(movie.certificationsByRegion["US"]?.count, 3)
        XCTAssertEqual(movie.preferredCertification?.value, "NC-17")
        XCTAssertEqual(
            movie.preferredCertification?.rating,
            MaturityRating.classify(certificationsByRegion: movie.certificationsByRegion)
        )
        XCTAssertEqual(television.preferredCertification?.value, "12")
        XCTAssertEqual(television.preferredCertification?.region, "GB")
        XCTAssertNil(TMDBContentRatings(results: [
            TMDBContentRating(descriptors: nil, iso31661: "US", rating: "TV-MA")
        ]).preferredCertification, "TV age ratings must not fall back to a US provider")
        XCTAssertEqual(
            television.preferredCertification?.rating,
            MaturityRating.preferredEuropeanCertification(certificationsByRegion: television.certificationsByRegion)?.rating
        )
    }


    func testUnknownRatingsDoNotPassThirteenPlusCatalogFilters() {
        let unknown = MaturityRating.classify(certification: "NR", region: "GB")
        XCTAssertEqual(unknown, .unknown)
        XCTAssertFalse(unknown >= .teen)
        XCTAssertTrue(MaturityRating.classify(certification: "12", region: "GB") < .teen)
        XCTAssertTrue(MaturityRating.classify(certification: "13", region: "GB") >= .teen)
    }

    func testThirteenPlusThresholdDistinguishesTwelveFromThirteen() {
        XCTAssertLessThan(MaturityRating.age12, MaturityRating.teen)
        XCTAssertEqual(MaturityRating.classify(certification: "12", region: "GB"), .age12)
        XCTAssertEqual(MaturityRating.classify(certification: "13"), .teen)
        XCTAssertEqual(MaturityRating.classify(certification: "14"), .age14)
        XCTAssertEqual(MaturityRating.classify(certification: "7", region: "ES"), .age7)
        XCTAssertEqual(MaturityRating.classify(certification: "10", region: "FR"), .age10)
        XCTAssertEqual(MaturityRating.classify(certification: "11", region: "SE"), .age11)
        XCTAssertTrue(MaturityRating.age11.isBlockedForKids)
        XCTAssertTrue(MaturityRating.age12.isBlockedForKids)
        XCTAssertFalse(MaturityRating.teen.isBlockedForKids)
    }

    func testEveryEuropeanAgeBandBelowThirteenIsBlocked() {
        let belowThirteen: [MaturityRating] = [
            .general, .age6, .age7, .age8, .age9, .age10, .age11, .age12
        ]
        XCTAssertTrue(belowThirteen.allSatisfy(\.isBlockedForKids))
        XCTAssertFalse(MaturityRating.teen.isBlockedForKids)
        XCTAssertFalse(MaturityRating.age14.isBlockedForKids)
    }

    func testExplicitAllAgesDetectionDoesNotTreatPGTiersAsAllAges() {
        XCTAssertTrue(MaturityRating.isExplicitAllAgesCertification(certification: "TV-G", region: "US"))
        XCTAssertTrue(MaturityRating.isExplicitAllAgesCertification(certification: "All Ages"))
        XCTAssertFalse(MaturityRating.isExplicitAllAgesCertification(certification: "PG", region: "US"))
        XCTAssertFalse(MaturityRating.isExplicitAllAgesCertification(certification: "TV-PG", region: "US"))
        XCTAssertFalse(MaturityRating.isExplicitAllAgesCertification(certification: "TV-Y7", region: "US"))
    }

    func testPreferredParentalGuidanceRatingsRemainDistinctFromAllAges() {
        let movie = TMDBReleaseDates(results: [
            TMDBReleaseDateResult(iso31661: "US", releaseDates: [
                TMDBReleaseDate(
                    certification: "PG",
                    iso6391: "en",
                    note: nil,
                    releaseDate: "2026-01-01",
                    type: 3
                )
            ])
        ])
        XCTAssertEqual(movie.preferredCertification?.rating, .general)
        XCTAssertEqual(movie.filterRating, .age10)

        let television = TMDBContentRatings(results: [
            TMDBContentRating(descriptors: nil, iso31661: "GB", rating: "TV-PG")
        ])
        XCTAssertEqual(television.preferredCertification?.rating, .general)
        XCTAssertEqual(television.filterRating, .age10)

        let children = TMDBContentRatings(results: [
            TMDBContentRating(descriptors: nil, iso31661: "GB", rating: "TV-Y7")
        ])
        XCTAssertEqual(children.filterRating, .age7)
    }

    func testUSOnlyTVGFeedsAllAgesFilterWithoutReplacingEuropeanRatingPolicy() {
        let usOnlyTVG = TMDBContentRatings(results: [
            TMDBContentRating(descriptors: nil, iso31661: "US", rating: "TV-G")
        ])
        XCTAssertNil(usOnlyTVG.preferredCertification)
        XCTAssertEqual(usOnlyTVG.filterRating, .general)
        XCTAssertTrue(ScheduleAllAgesPolicy.shouldExclude(rating: usOnlyTVG.filterRating, enabled: true))

        let usOnlyTVMA = TMDBContentRatings(results: [
            TMDBContentRating(descriptors: nil, iso31661: "US", rating: "TV-MA")
        ])
        XCTAssertNil(usOnlyTVMA.preferredCertification)
        XCTAssertEqual(usOnlyTVMA.filterRating, .unknown)

        let parentalGuidance = TMDBContentRatings(results: [
            TMDBContentRating(descriptors: nil, iso31661: "US", rating: "TV-PG")
        ])
        XCTAssertEqual(parentalGuidance.filterRating, .unknown)

        let regionalOverride = TMDBContentRatings(results: [
            TMDBContentRating(descriptors: nil, iso31661: "US", rating: "TV-G"),
            TMDBContentRating(descriptors: nil, iso31661: "GB", rating: "15")
        ])
        XCTAssertEqual(regionalOverride.preferredCertification?.region, "GB")
        XCTAssertEqual(regionalOverride.filterRating, .mature)
    }

    func testTelevisionCertificationUsesEuropeanProvidersOnly() throws {
        let mixed = TMDBContentRatings(results: [
            TMDBContentRating(descriptors: nil, iso31661: "US", rating: "TV-MA"),
            TMDBContentRating(descriptors: nil, iso31661: "GB", rating: "12")
        ])
        let selected = try XCTUnwrap(mixed.preferredCertification)
        XCTAssertEqual(selected.region, "GB")
        XCTAssertEqual(selected.value, "12")
        XCTAssertNil(TMDBContentRatings(results: [
            TMDBContentRating(descriptors: nil, iso31661: "US", rating: "TV-MA")
        ]).preferredCertification)
    }

    func testFullKidsPolicyRejectsAdultAndBlockedGenreSignals() {
        XCTAssertFalse(
            TMDBContentFilter.kidsDetailPolicyAllows(
                title: "Innocent title",
                isAdult: true,
                genreIds: [],
                overview: nil
            )
        )
        XCTAssertFalse(
            TMDBContentFilter.kidsDetailPolicyAllows(
                title: "Innocent title",
                isAdult: false,
                genreIds: [53],
                overview: nil
            ),
            "a permissive certification must not override the persisted Thriller verdict"
        )
    }

    func testFullKidsPolicyAppliesOverviewAndAllowsBenignDetails() {
        XCTAssertFalse(
            TMDBContentFilter.kidsDetailPolicyAllows(
                title: "Innocent title",
                isAdult: false,
                genreIds: [16],
                overview: "A serial killer stalks the city."
            )
        )
        XCTAssertTrue(
            TMDBContentFilter.kidsDetailPolicyAllows(
                title: "A Friendly Adventure",
                isAdult: false,
                genreIds: [16, 10751],
                overview: "Friends travel together and learn to help one another."
            )
        )
    }

    func testBrowseAgeRatingUsesSharedMaturityTiersAndFailsClosedForUnknowns() {
        XCTAssertEqual(BrowseAgeRating.general.title, "All Ages (G / U)")
        XCTAssertEqual(BrowseAgeRating.teen.title, "Up to 14 (PG-13 / TV-14)")
        XCTAssertEqual(BrowseAgeRating.mature.title, "Up to 17 (R / TV-MA)")
        XCTAssertEqual(BrowseAgeRating.adult.title, "18+ Only")
        XCTAssertTrue(BrowseAgeRating.general.includes(.general))
        XCTAssertFalse(BrowseAgeRating.general.includes(.teen))
        XCTAssertTrue(BrowseAgeRating.teen.includes(.general))
        XCTAssertTrue(BrowseAgeRating.teen.includes(.teen))
        XCTAssertFalse(BrowseAgeRating.teen.includes(.mature))
        XCTAssertTrue(BrowseAgeRating.mature.includes(.mature))
        XCTAssertFalse(BrowseAgeRating.mature.includes(.adult))
        XCTAssertTrue(BrowseAgeRating.adult.includes(.adult))
        XCTAssertFalse(BrowseAgeRating.adult.includes(.mature))
        XCTAssertFalse(BrowseAgeRating.teen.includes(.unknown))
        XCTAssertFalse(BrowseAgeRating.teen.includes(nil))
        XCTAssertTrue(BrowseAgeRating.all.includes(nil))
    }

    func testExplicitAnimeDescriptionCannotPromoteAgeFifteenIntoAdultOnly() {
        let result = TMDBSearchResult(
            id: 1,
            mediaType: "tv",
            title: nil,
            name: "A Fictional School Comedy",
            overview: "An ecchi comedy about classmates.",
            posterPath: nil,
            backdropPath: nil,
            releaseDate: nil,
            firstAirDate: "2026-01-01",
            voteAverage: 7,
            popularity: 1,
            adult: false,
            genreIds: [16]
        )
        let hasExplicitContent = TMDBContentFilter.hasExplicitAnimeMetadata(result)
        XCTAssertTrue(hasExplicitContent)
        XCTAssertFalse(BrowseAgeRating.adult.includes(
            MaturityRating.classify(certification: "15", region: "GB"),
            hasExplicitContent: hasExplicitContent
        ))
        XCTAssertTrue(BrowseAgeRating.adult.includes(
            MaturityRating.classify(certification: "18", region: "GB"),
            hasExplicitContent: hasExplicitContent
        ))
        XCTAssertFalse(BrowseAgeRating.teen.includes(.general, hasExplicitContent: hasExplicitContent))
        XCTAssertFalse(BrowseAgeRating.mature.includes(.mature, hasExplicitContent: hasExplicitContent))
        XCTAssertTrue(BrowseAgeRating.adult.includes(nil, hasExplicitContent: hasExplicitContent))
        XCTAssertTrue(BrowseAgeRating.all.includes(.mature, hasExplicitContent: hasExplicitContent))
        XCTAssertFalse(TMDBContentFilter.kidsDetailPolicyAllows(
            title: result.displayTitle,
            isAdult: false,
            genreIds: result.genreIds ?? [],
            overview: result.overview
        ))
    }

    func testSearchGridBoundsRestoredColumnCountsBeforeAllocation() {
        XCTAssertEqual(SearchGridLayoutPolicy.columnCount(Int.min), 1)
        XCTAssertEqual(SearchGridLayoutPolicy.columnCount(-1), 1)
        XCTAssertEqual(SearchGridLayoutPolicy.columnCount(0), 1)
        XCTAssertEqual(SearchGridLayoutPolicy.columnCount(3), 3)
        XCTAssertEqual(SearchGridLayoutPolicy.columnCount(5), 5)
        XCTAssertEqual(SearchGridLayoutPolicy.columnCount(10), 10)
        XCTAssertEqual(SearchGridLayoutPolicy.columnCount(Int.max), 10)
    }

    func testLegacyBrowsePreferencesKeepAnimeAgeFilterOwnedByAnime() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "mediaTypeRawValue": "TV Shows",
            "selectedGenreKeys": ["tmdb-10765"],
            "excludedGenreKeys": ["tmdb-16"],
            "selectedYears": [2026],
            "excludedYears": [2025],
            "selectedCountryCode": "ES",
            "sortRawValue": "newest",
            "minimumRating": 6.0,
            "animeAgeRatingRawValue": "excludeAdults"
        ])

        let decoded = try JSONDecoder().decode(BrowseFilterPreferences.self, from: data)
        let television = try XCTUnwrap(decoded.configurationsByMediaType["TV Shows"])
        let anime = try XCTUnwrap(decoded.configurationsByMediaType["Anime"])

        XCTAssertEqual(television.selectedGenreKeys, ["tmdb-10765"])
        XCTAssertEqual(television.selectedCountryCodes, ["ES"])
        XCTAssertEqual(television.minimumRating, 6)
        XCTAssertEqual(television.ageRatingRawValue, BrowseAgeRating.all.rawValue)
        XCTAssertEqual(anime.selectedGenreKeys, [])
        XCTAssertEqual(anime.selectedCountryCodes, ["JP"])
        XCTAssertEqual(anime.minimumRating, 0)
        XCTAssertEqual(anime.ageRatingRawValue, BrowseAgeRating.mature.rawValue)
        XCTAssertNil(decoded.configurationsByMediaType["Movies"])
    }

    func testLegacyAnimePreferencesCombineFiltersAndAgeSelection() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "mediaTypeRawValue": "Anime",
            "selectedGenreKeys": ["keyword-isekai"],
            "selectedYears": [2026],
            "selectedCountryCode": "CN",
            "sortRawValue": "newest",
            "minimumRating": 7.0,
            "animeAgeRatingRawValue": "excludeAdults"
        ])

        let decoded = try JSONDecoder().decode(BrowseFilterPreferences.self, from: data)
        let anime = try XCTUnwrap(decoded.configurationsByMediaType["Anime"])

        XCTAssertEqual(decoded.configurationsByMediaType.count, 1)
        XCTAssertEqual(anime.selectedGenreKeys, ["keyword-isekai"])
        XCTAssertEqual(anime.selectedYears, [2026])
        XCTAssertEqual(anime.selectedCountryCodes, ["CN"])
        XCTAssertEqual(anime.minimumRating, 7)
        XCTAssertEqual(anime.ageRatingRawValue, BrowseAgeRating.mature.rawValue)
    }

    func testBrowsePreferencesRoundTripIndependentConfigurations() throws {
        let television = BrowseFilterConfiguration(
            selectedGenreKeys: ["tmdb-10765"],
            excludedGenreKeys: [],
            selectedYears: [2026],
            excludedYears: [],
            selectedCountryCodes: ["ES", "US"],
            sortRawValue: "newest",
            minimumRating: 6,
            ageRatingRawValue: BrowseAgeRating.teen.rawValue
        )
        let anime = BrowseFilterConfiguration(
            selectedGenreKeys: ["keyword-isekai"],
            excludedGenreKeys: [],
            selectedYears: [],
            excludedYears: [2025],
            selectedCountryCodes: ["JP"],
            sortRawValue: "popularity.desc",
            minimumRating: 8,
            ageRatingRawValue: BrowseAgeRating.mature.rawValue
        )
        let preferences = BrowseFilterPreferences(
            mediaTypeRawValue: "Anime",
            configurationsByMediaType: ["TV Shows": television, "Anime": anime]
        )

        let data = try JSONEncoder().encode(preferences)
        let decoded = try JSONDecoder().decode(BrowseFilterPreferences.self, from: data)

        XCTAssertEqual(decoded, preferences)
        XCTAssertEqual(decoded.configurationsByMediaType["TV Shows"]?.selectedCountryCodes, ["ES", "US"])
        XCTAssertEqual(decoded.configurationsByMediaType["Anime"]?.selectedCountryCodes, ["JP"])
    }

    func testBrowseConfigurationSanitizesSelectionsWithoutCrossContamination() {
        let configuration = BrowseFilterConfiguration(
            selectedGenreKeys: ["tv", "missing"],
            excludedGenreKeys: ["tv", "other"],
            selectedYears: [2026, 1949],
            excludedYears: [2026, 2025],
            selectedCountryCodes: ["us", "ES", "XX"],
            sortRawValue: "invalid",
            minimumRating: .infinity,
            ageRatingRawValue: "invalid"
        )

        let sanitized = configuration.sanitized(
            validGenreKeys: ["tv", "other"],
            validCountryCodes: ["US", "ES"],
            validYearRange: 1950...2026
        )

        XCTAssertEqual(sanitized.selectedGenreKeys, ["tv"])
        XCTAssertEqual(sanitized.excludedGenreKeys, ["other"])
        XCTAssertEqual(sanitized.selectedYears, [2026])
        XCTAssertEqual(sanitized.excludedYears, [2025])
        XCTAssertEqual(sanitized.selectedCountryCodes, ["ES", "US"])
        XCTAssertEqual(sanitized.sortRawValue, "popularity.desc")
        XCTAssertEqual(sanitized.minimumRating, 0)
        XCTAssertEqual(sanitized.ageRatingRawValue, BrowseAgeRating.all.rawValue)
    }

    func testDiscoverCountrySelectionUsesOneORQuery() {
        XCTAssertEqual(
            TMDBDiscoverFilterPolicy.originCountryQueryValue(["US", "es", "US"]),
            "ES|US"
        )
        XCTAssertNil(TMDBDiscoverFilterPolicy.originCountryQueryValue(["", "invalid"]))
    }

    func testMinimumUserRatingDoesNotImposeRankVoteCountFloor() {
        XCTAssertNil(
            BrowseDiscoverRatingPolicy.minimumVoteCount(
                isRankSort: false,
                minimumRating: 6
            )
        )
        XCTAssertEqual(
            BrowseDiscoverRatingPolicy.minimumVoteCount(
                isRankSort: true,
                minimumRating: 6
            ),
            100
        )
    }

    func testBrowseContinuesAfterDiscardingMalformedRows() throws {
        let televisionData = try JSONSerialization.data(withJSONObject: [
            "page": 1,
            "total_pages": 2,
            "results": [
                ["id": 1, "name": "Valid anime", "vote_average": 7.0, "popularity": 1.0],
                ["id": "invalid", "name": "Malformed anime"]
            ]
        ])
        let movieData = try JSONSerialization.data(withJSONObject: [
            "page": 1,
            "total_pages": 3,
            "results": [["id": "invalid", "title": "Malformed movie"]]
        ])
        let television = try JSONDecoder().decode(TMDBTVSearchResponse.self, from: televisionData)
        let movie = try JSONDecoder().decode(TMDBMovieSearchResponse.self, from: movieData)

        XCTAssertEqual(television.results.count, 1)
        XCTAssertEqual(television.skippedResultCount, 1)
        XCTAssertTrue(TMDBDiscoverFilterPolicy.hasMorePages(
            requestedPage: 1,
            totalPages: television.totalPages
        ))
        XCTAssertTrue(movie.results.isEmpty)
        XCTAssertEqual(movie.skippedResultCount, 1)
        XCTAssertTrue(TMDBDiscoverFilterPolicy.hasMorePages(requestedPage: 1, totalPages: movie.totalPages))
        XCTAssertFalse(TMDBDiscoverFilterPolicy.hasMorePages(requestedPage: 2, totalPages: television.totalPages))
        XCTAssertFalse(TMDBDiscoverFilterPolicy.hasMorePages(requestedPage: 3, totalPages: movie.totalPages))
        XCTAssertFalse(TMDBDiscoverFilterPolicy.hasMorePages(requestedPage: 1, totalPages: 0))
    }
    func testRegionalBoardsUseTheirOwnAgeScales() {
        XCTAssertEqual(MaturityRating.classify(certification: "12A", region: "GB"), .age12)
        XCTAssertEqual(MaturityRating.classify(certification: "15", region: "GB"), .mature)
        XCTAssertEqual(MaturityRating.classify(certification: "R18", region: "GB"), .adult)

        XCTAssertEqual(MaturityRating.classify(certification: "7", region: "ES"), .age7)
        XCTAssertEqual(MaturityRating.classify(certification: "16", region: "ES"), .age16)
        XCTAssertEqual(MaturityRating.classify(certification: "18", region: "ES"), .adult)

        XCTAssertEqual(MaturityRating.classify(certification: "PG12", region: "JP"), .age12)
        XCTAssertEqual(MaturityRating.classify(certification: "R15+", region: "JP"), .mature)
        XCTAssertEqual(MaturityRating.classify(certification: "R18+", region: "JP"), .adult)

        XCTAssertEqual(MaturityRating.classify(certification: "12", region: "DE"), .age12)
        XCTAssertEqual(MaturityRating.classify(certification: "16", region: "DE"), .age16)
        XCTAssertEqual(MaturityRating.classify(certification: "18", region: "DE"), .adult)

        XCTAssertEqual(MaturityRating.classify(certification: "PG13", region: "SG"), .teen)
        XCTAssertEqual(MaturityRating.classify(certification: "NC16", region: "SG"), .age16)
        XCTAssertEqual(MaturityRating.classify(certification: "R21", region: "SG"), .adult)
    }

    func testSoloLatinoAgeCertificationParserReadsVisibleAndStructuredLabels() {
        XCTAssertEqual(
            VerifiedDubCatalogueService.parseSoloLatinoAgeCertification(
                #"<div class="meta"><span>Clasificación</span><strong>B-15</strong></div>"#
            ),
            "B-15"
        )
        XCTAssertEqual(
            VerifiedDubCatalogueService.parseSoloLatinoAgeCertification(
                #"<meta itemprop="contentRating" content="TV-MA">"#
            ),
            "TV-MA"
        )
        XCTAssertNil(
            VerifiedDubCatalogueService.parseSoloLatinoAgeCertification(
                #"<div class="rating">6.2</div>"#
            )
        )
    }

    func testSoloLatinoMexicanAgeClassificationsUseTheirIssuingBoard() {
        XCTAssertEqual(MaturityRating.classify(certification: "AA", region: "MX"), .general)
        XCTAssertEqual(MaturityRating.classify(certification: "A", region: "MX"), .general)
        XCTAssertEqual(MaturityRating.classify(certification: "B", region: "MX"), .age12)
        XCTAssertEqual(MaturityRating.classify(certification: "B-15", region: "MX"), .mature)
        XCTAssertEqual(MaturityRating.classify(certification: "C", region: "MX"), .adult)
        XCTAssertEqual(MaturityRating.classify(certification: "D", region: "MX"), .adult)
        XCTAssertEqual(MaturityRating.classify(certification: "TV-MA", region: "MX"), .age17)
        XCTAssertEqual(MaturityRating.classify(certification: "TV-14", region: "MX"), .age14)
    }

    func testBulgarianNationalAgeCategoriesAreMappedCorrectly() {
        XCTAssertEqual(MaturityRating.classify(certification: "A", region: "BG"), .general)
        XCTAssertEqual(MaturityRating.classify(certification: "B", region: "BG"), .general)
        XCTAssertEqual(MaturityRating.classify(certification: "C", region: "BG"), .age12)
        XCTAssertEqual(MaturityRating.classify(certification: "C+", region: "BG"), .age14)
        XCTAssertEqual(MaturityRating.classify(certification: "D", region: "BG"), .age16)
        XCTAssertEqual(MaturityRating.classify(certification: "D+", region: "BG"), .age16)
        XCTAssertEqual(MaturityRating.classify(certification: "X", region: "BG"), .adult)
    }

    func testAgeCertificationDisplayIncludesIssuingRegionAndAgeBand() throws {
        let certification = try XCTUnwrap(MaturityRating.preferredCertification(
            certificationsByRegion: ["gb": ["15"]],
            regions: ["GB", "US"]
        ))
        XCTAssertEqual(certification.region, "GB")
        XCTAssertEqual(certification.ageBand, "15+")
        XCTAssertEqual(certification.displayValue, "15 · GB · 15+")
    }

    func testRegionalClassificationDoesNotLeakAcrossCountries() {
        XCTAssertEqual(MaturityRating.classify(certification: "A", region: "IN"), .adult)
        XCTAssertEqual(MaturityRating.classify(certification: "A", region: "ES"), .general)
        XCTAssertEqual(MaturityRating.classify(certification: "R", region: "US"), .age17)
        XCTAssertEqual(MaturityRating.classify(certification: "R", region: "CA"), .adult)
    }


    func testVerifiedDubCatalogueProvenanceSurvivesCopiesAndCodableRoundTrip() throws {
        let base = TMDBSearchResult(
            id: 9001,
            mediaType: "tv",
            title: "Catalogue Test Anime",
            name: nil,
            overview: "A test entry",
            posterPath: nil,
            backdropPath: nil,
            releaseDate: nil,
            firstAirDate: "2024-01-01",
            voteAverage: 8.0,
            popularity: 1.0,
            adult: false,
            genreIds: [16]
        )

        XCTAssertFalse(base.bypassesUnofficialProducerFilter)

        let soloLatino = base.withCatalogSource(.soloLatino).withAnimeHint(true)
        let anikoto = base.withCatalogSource(.aniKoto).withAnimeHint(true)
        XCTAssertTrue(soloLatino.bypassesUnofficialProducerFilter)
        XCTAssertTrue(anikoto.bypassesUnofficialProducerFilter)

        let mergedIdentity = AnimeMediaIdentitySeed(anilistId: 12345, format: "TV")
            .merging(AnimeMediaIdentitySeed(anilistId: -67890, malId: 67890, format: "TV"))
        XCTAssertEqual(mergedIdentity.anilistId, 12345)
        XCTAssertEqual(mergedIdentity.malId, 67890)

        let data = try JSONEncoder().encode(soloLatino)
        let decoded = try JSONDecoder().decode(TMDBSearchResult.self, from: data)
        XCTAssertEqual(decoded.catalogSource, .soloLatino)
        XCTAssertTrue(decoded.bypassesUnofficialProducerFilter)
    }

}
