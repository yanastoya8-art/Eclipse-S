//
//  TMDBService.swift
//  Sora
//
//  Created by Francesco on 07/08/25.
//

import Foundation
import CoreGraphics
import ImageIO
import Vision
import CryptoKit
import CommonCrypto
#if canImport(zlib)
import zlib
#endif

struct TMDBPosterVisualFingerprint: Sendable {
    let grayscale: [UInt8]
    let aligned: [[UInt8]]
    let sourceSHA256: String?

    init(grayscale: [UInt8], aligned: [[UInt8]] = [], sourceSHA256: String? = nil) {
        self.grayscale = grayscale
        self.aligned = aligned
        self.sourceSHA256 = sourceSHA256
    }
}

enum TMDBAlternatePosterResolution {
    case selected(TMDBImage)
    case unmatched
    case unavailable

    var poster: TMDBImage? {
        if case .selected(let poster) = self { return poster }
        return nil
    }

    var isComplete: Bool {
        if case .unavailable = self { return false }
        return true
    }
}

enum TMDBAlternatePosterMediaType: Sendable {
    case movie
    case tv
}

actor TMDBPosterFingerprintCache {
    private var storage: [String: [UInt8]] = [:]
    private var visualStorage: [String: TMDBPosterVisualFingerprint] = [:]
    private var textPresence: [String: Bool] = [:]
    private let fingerprintLoads: TMDBPosterSharedLoads<TMDBPosterVisualFingerprint>
    private let textLoads: TMDBPosterSharedLoads<Bool>
    private var insertionOrder: [String] = []
    private var textInsertionOrder: [String] = []
    private let limit = 512

    init(maximumActiveLoads: Int = 4) {
        let gate = TMDBPosterAnalysisGate(limit: maximumActiveLoads)
        fingerprintLoads = TMDBPosterSharedLoads(gate: gate)
        textLoads = TMDBPosterSharedLoads(gate: gate)
    }

    func fingerprint(for filePath: String) -> [UInt8]? {
        storage[filePath]
    }

    func store(_ fingerprint: [UInt8], for filePath: String) {
        if storage[filePath] == nil {
            insertionOrder.append(filePath)
        }
        storage[filePath] = fingerprint
        while insertionOrder.count > limit {
            let evicted = insertionOrder.removeFirst()
            storage.removeValue(forKey: evicted)
            visualStorage.removeValue(forKey: evicted)
        }
    }

    func visualFingerprint(
        for filePath: String,
        load: @Sendable @escaping () async -> TMDBPosterVisualFingerprint?
    ) async -> TMDBPosterVisualFingerprint? {
        guard !Task.isCancelled else { return nil }
        if let cached = visualStorage[filePath] { return cached }
        let value = await fingerprintLoads.value(for: filePath) {
            if let cached = await self.cachedVisualFingerprint(for: filePath) { return cached }
            guard let value = await load(), !Task.isCancelled,
                  await self.storeVisualFingerprint(value, for: filePath) else { return nil }
            return value
        }
        guard !Task.isCancelled else { return nil }
        return value
    }

    private func cachedVisualFingerprint(for filePath: String) -> TMDBPosterVisualFingerprint? {
        visualStorage[filePath]
    }

    private func storeVisualFingerprint(_ value: TMDBPosterVisualFingerprint, for filePath: String) -> Bool {
        guard !Task.isCancelled else { return false }
        visualStorage[filePath] = value
        store(value.grayscale, for: filePath)
        return true
    }

    func containsText(for filePath: String) -> Bool? {
        textPresence[filePath]
    }

    func storeTextPresence(_ containsText: Bool, for filePath: String) {
        if textPresence[filePath] == nil {
            textInsertionOrder.append(filePath)
        }
        textPresence[filePath] = containsText
        while textInsertionOrder.count > limit {
            textPresence.removeValue(forKey: textInsertionOrder.removeFirst())
        }
    }

    func textPresence(
        for filePath: String,
        load: @Sendable @escaping () async -> Bool?
    ) async -> Bool? {
        guard !Task.isCancelled else { return nil }
        if let cached = textPresence[filePath] { return cached }
        let value = await textLoads.value(for: filePath) {
            if let cached = await self.containsText(for: filePath) { return cached }
            guard let value = await load(), !Task.isCancelled,
                  await self.storeLoadedTextPresence(value, for: filePath) else { return nil }
            return value
        }
        guard !Task.isCancelled else { return nil }
        return value
    }

    private func storeLoadedTextPresence(_ value: Bool, for filePath: String) -> Bool {
        guard !Task.isCancelled else { return false }
        storeTextPresence(value, for: filePath)
        return true
    }

#if DEBUG
    func waitForFingerprintWaiters(for filePath: String, count: Int) async {
        await fingerprintLoads.waitForWaiters(for: filePath, count: count)
    }

    func waitForTextWaiters(for filePath: String, count: Int) async {
        await textLoads.waitForWaiters(for: filePath, count: count)
    }
#endif
}

actor TMDBPosterInvocationFingerprintCache {
    private enum Entry: Sendable {
        case available(TMDBPosterVisualFingerprint)
        case unavailable

        var fingerprint: TMDBPosterVisualFingerprint? {
            if case .available(let value) = self { return value }
            return nil
        }
    }

    private var values: [String: Entry] = [:]
    private let loads = TMDBPosterSharedLoads<Entry>(gate: TMDBPosterAnalysisGate(limit: 4))

    func value(
        for filePath: String,
        load: @Sendable @escaping () async -> TMDBPosterVisualFingerprint?
    ) async -> TMDBPosterVisualFingerprint? {
        guard !Task.isCancelled else { return nil }
        if let cached = values[filePath] { return cached.fingerprint }
        let entry = await loads.value(for: filePath) {
            if let cached = await self.cachedEntry(for: filePath) { return cached }
            let fingerprint = await load()
            guard !Task.isCancelled else { return nil }
            let value = fingerprint.map(Entry.available) ?? .unavailable
            return await self.storeEntry(value, for: filePath) ? value : nil
        }
        return Task.isCancelled ? nil : entry?.fingerprint
    }

    private func cachedEntry(for filePath: String) -> Entry? {
        values[filePath]
    }

    private func storeEntry(_ value: Entry, for filePath: String) -> Bool {
        guard !Task.isCancelled else { return false }
        values[filePath] = value
        return true
    }
}

private actor TMDBPosterAnalysisGate {
    private let limit: Int
    private var active: Set<UUID> = []
    private var queued: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) {
        self.limit = min(4, max(1, limit))
    }

    func acquire(_ id: UUID) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                if active.count < limit {
                    active.insert(id)
                    continuation.resume(returning: true)
                } else {
                    queued.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelQueued(id) }
        }
    }

    private func cancelQueued(_ id: UUID) {
        guard let index = queued.firstIndex(where: { $0.id == id }) else { return }
        queued.remove(at: index).continuation.resume(returning: false)
    }

    func release(_ id: UUID) {
        guard active.remove(id) != nil else { return }
        while active.count < limit, !queued.isEmpty {
            let next = queued.removeFirst()
            active.insert(next.id)
            next.continuation.resume(returning: true)
        }
    }
}

private actor TMDBPosterSharedLoads<Value: Sendable> {
    private struct Job {
        let id: UUID
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<Value?, Never>]
    }

    private let gate: TMDBPosterAnalysisGate
    private var jobs: [String: Job] = [:]
#if DEBUG
    private var observers: [String: [(count: Int, continuation: CheckedContinuation<Void, Never>)]] = [:]
#endif

    init(gate: TMDBPosterAnalysisGate) {
        self.gate = gate
    }

    func value(for filePath: String, load: @Sendable @escaping () async -> Value?) async -> Value? {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                if var job = jobs[filePath] {
                    job.waiters[waiterID] = continuation
                    jobs[filePath] = job
                } else {
                    let jobID = UUID()
                    jobs[filePath] = Job(id: jobID, waiters: [waiterID: continuation])
                    let task = Task.detached(priority: .utility) { [gate] in
                        guard await gate.acquire(jobID) else {
                            await self.finish(filePath, id: jobID, value: nil)
                            return
                        }
                        let value = Task.isCancelled ? nil : await load()
                        await gate.release(jobID)
                        await self.finish(filePath, id: jobID, value: Task.isCancelled ? nil : value)
                    }
                    jobs[filePath]?.task = task
                }
#if DEBUG
                notifyObservers(filePath)
#endif
            }
        } onCancel: {
            Task { await self.cancelWaiter(filePath, id: waiterID) }
        }
    }

    private func cancelWaiter(_ filePath: String, id: UUID) {
        guard var job = jobs[filePath], let waiter = job.waiters.removeValue(forKey: id) else { return }
        waiter.resume(returning: nil)
        if job.waiters.isEmpty {
            jobs[filePath] = nil
            job.task?.cancel()
        } else {
            jobs[filePath] = job
        }
    }

    private func finish(_ filePath: String, id: UUID, value: Value?) {
        guard let job = jobs[filePath], job.id == id else { return }
        jobs[filePath] = nil
        for waiter in job.waiters.values { waiter.resume(returning: value) }
    }

#if DEBUG
    func waitForWaiters(for filePath: String, count: Int) async {
        guard (jobs[filePath]?.waiters.count ?? 0) < count else { return }
        await withCheckedContinuation { continuation in
            observers[filePath, default: []].append((count, continuation))
        }
    }

    private func notifyObservers(_ filePath: String) {
        let count = jobs[filePath]?.waiters.count ?? 0
        let pending = observers.removeValue(forKey: filePath) ?? []
        for observer in pending {
            if count >= observer.count {
                observer.continuation.resume()
            } else {
                observers[filePath, default: []].append(observer)
            }
        }
    }
#endif
}

enum TMDBDiscoverFilterPolicy {
    static func hasMorePages(requestedPage: Int, totalPages: Int) -> Bool {
        requestedPage > 0 && requestedPage < totalPages
    }

    static func originCountryQueryValue(_ countryCodes: [String]) -> String? {
        let normalized = Set(countryCodes.compactMap { code -> String? in
            let value = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard value.count == 2, value.unicodeScalars.allSatisfy(CharacterSet.letters.contains) else {
                return nil
            }
            return value
        })
        guard !normalized.isEmpty else { return nil }
        return normalized.sorted().joined(separator: "|")
    }
}

private struct TVMazeShowLookupResponse: Decodable {
    struct Artwork: Decodable {
        let original: String?
        let medium: String?
    }
    let image: Artwork?
}

class TMDBService: ObservableObject {
    static let shared = TMDBService()

    static let tmdbBaseURL = "https://api.themoviedb.org/3"
    static let tmdbImageBaseURL = "https://image.tmdb.org/t/p/original"

    private var apiKey: String {
        let raw = Bundle.main.object(forInfoDictionaryKey: "TMDBAPIKey") as? String ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.contains("$(") ? "" : trimmed
    }
    private let baseURL = tmdbBaseURL

    private let rateLimiter = TMDBRateLimiter(maxConcurrent: 4, minInterval: 0.05)

    private let storedDetailCache = TMDBDetailCache()
    private var detailCache: TMDBDetailCache {
#if DEBUG
        if let cache = AnimeMetadataLoadingValidation.tmdbCache { return cache }
#endif
        return storedDetailCache
    }
    private let seasonRequestCoordinator = TMDBSeasonRequestCoordinator()
    @MainActor private var fastAnimeAdultKeywordIDsCache: (language: String, ids: [Int])?
    @MainActor private var fastAnimeCatalogResultsCache: [String: [TMDBSearchResult]] = [:]
    @MainActor private var fastAnimeAdultKeywordIDsTask: (language: String, id: UUID, task: Task<[Int], Never>)?
    @MainActor private var keywordIDLookupCache: [String: KeywordIDCacheEntry] = [:]

    private struct KeywordIDCacheEntry {
        let id: Int?
        let expiresAt: Date
    }

    private static let keywordIDLookupCacheTTL: TimeInterval = 30 * 24 * 60 * 60

    private struct FastAnimeAdultKeywordCacheRecord: Codable {
        let version: Int
        let language: String
        let keywordNames: [String]
        let ids: [Int]
        let storedAt: TimeInterval
    }

    private struct FastAnimeAdultKeywordLookup: Sendable {
        let id: Int?
        let completed: Bool
    }

    private static let fastAnimeAdultKeywordCacheVersion = 1
    private static let fastAnimeAdultKeywordCacheKey = "tmdbFastAnimeAdultKeywordIDs.v1"
    private static let fastAnimeAdultKeywordCacheTTL: TimeInterval = 30 * 24 * 60 * 60
    private static let maximumJSONResponseBytes = 8 * 1_024 * 1_024

    private init() {}

    private var currentLanguage: String {
        return ProfileSettingsStore.active.string(forKey: "tmdbLanguage") ?? "en-US"
    }

    private func throttledData(from url: URL) async throws -> (Data, URLResponse) {
        guard !apiKey.isEmpty else {
            throw TMDBError.missingAPIKey
        }

        var configuredRequest = URLRequest(url: url)
        // URLSession's default request timeout is long enough to leave Browse
        // showing its loading state for close to a minute on a stalled TMDB
        // connection. Fail discover/keyword requests promptly so the UI can
        // show its retry state instead of appearing permanently stuck.
        configuredRequest.timeoutInterval = 15
        configuredRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        configuredRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
#if DEBUG
        if AnimeMetadataLoadingValidation.tmdbCache != nil {
            configuredRequest.cachePolicy = .reloadIgnoringLocalCacheData
        }
#endif
        let request = configuredRequest
        var session = URLSession.shared
#if DEBUG
        session = AnimeMetadataLoadingValidation.session ?? session
#endif
        let metadataSession = session
#if DEBUG
        let diagnosticRequestID = UUID().uuidString
#endif

        var received: (Data, URLResponse)?
        for attempt in 0..<2 {
#if DEBUG
            let gateStart = ProcessInfo.processInfo.systemUptime
#endif
            let result = try await rateLimiter.execute {
#if DEBUG
                let requestStart = ProcessInfo.processInfo.systemUptime
                await AnimeMetadataLoadingValidation.requestLedger?.recordEvent(
                    provider: "TMDB", stage: "gate-wait", operation: url.path,
                    requestID: diagnosticRequestID, startedAtUptime: gateStart,
                    durationSeconds: requestStart - gateStart, attempt: attempt + 1
                )
                await AnimeMetadataLoadingValidation.requestLedger?.record(provider: "TMDB")
#endif
                let result: (Data, URLResponse)
                do {
                    result = try await metadataSession.boundedData(
                        for: request,
                        maximumResponseBytes: Self.maximumJSONResponseBytes
                    )
#if DEBUG
                    let requestElapsed = ProcessInfo.processInfo.systemUptime - requestStart
                    await AnimeMetadataLoadingValidation.requestLedger?.recordDuration(provider: "TMDB", seconds: requestElapsed)
                    await AnimeMetadataLoadingValidation.requestLedger?.recordEvent(
                        provider: "TMDB", stage: "response", operation: url.path,
                        requestID: diagnosticRequestID, startedAtUptime: requestStart,
                        durationSeconds: requestElapsed, attempt: attempt + 1,
                        statusCode: (result.1 as? HTTPURLResponse)?.statusCode
                    )
#endif
                } catch {
#if DEBUG
                    let requestElapsed = ProcessInfo.processInfo.systemUptime - requestStart
                    let failure = error as NSError
                    await AnimeMetadataLoadingValidation.requestLedger?.recordDuration(provider: "TMDB", seconds: requestElapsed)
                    await AnimeMetadataLoadingValidation.requestLedger?.recordEvent(
                        provider: "TMDB", stage: "transport-error", operation: url.path,
                        requestID: diagnosticRequestID, startedAtUptime: requestStart,
                        durationSeconds: requestElapsed, attempt: attempt + 1,
                        errorDomain: failure.domain, errorCode: failure.code
                    )
#endif
                    throw error
                }
                if let response = result.1 as? HTTPURLResponse {
                    await self.rateLimiter.recordResponse(response)
#if DEBUG
                    if response.statusCode == 429 {
                        await AnimeMetadataLoadingValidation.requestLedger?.recordEvent(
                            provider: "TMDB", stage: "server-pause", operation: url.path,
                            requestID: diagnosticRequestID, startedAtUptime: ProcessInfo.processInfo.systemUptime,
                            durationSeconds: 0, attempt: attempt + 1, statusCode: response.statusCode,
                            retryDelaySeconds: AniListRateLimiter.boundedRetryAfter(response.value(forHTTPHeaderField: "Retry-After"))
                        )
                    }
#endif
                }
                return result
            }
            if (result.1 as? HTTPURLResponse)?.statusCode == 429, attempt == 0 {
                continue
            }
            received = result
            break
        }
        guard let result = received else { throw TMDBError.decodingError }
        let responseData = Self.normalizedResponseData(result.0, endpoint: url.path)
        guard responseData.count <= Self.maximumJSONResponseBytes else {
            throw BoundedURLSessionError.responseTooLarge(
                maximumBytes: Self.maximumJSONResponseBytes
            )
        }

        if let httpResponse = result.1 as? HTTPURLResponse,
           !(200..<300).contains(httpResponse.statusCode) {
            let message = Self.errorMessage(from: responseData)
            Logger.shared.log("TMDBService: HTTP \(httpResponse.statusCode) path=\(url.path) message=\(message ?? "nil") bytes=\(responseData.count)", type: "Error")
            throw TMDBError.httpError(statusCode: httpResponse.statusCode, path: url.path, message: message)
        }

        return (responseData, result.1)
    }

    private static func errorMessage(from data: Data) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = json["status_message"] as? String {
            return message
        }

        guard let body = String(data: data, encoding: .utf8) else { return nil }
        let cleaned = body
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(180))
    }

    private func decodeTMDBListResponse<Response: Decodable>(
        _ type: Response.Type,
        from data: Data,
        endpoint: String
    ) throws -> Response {
        do {
            let response = try JSONDecoder().decode(type, from: data)
            logSkippedListResults(response, endpoint: endpoint)
            return response
        } catch {
            Logger.shared.log(
                "TMDBService: decode failed endpoint=\(endpoint) error=\(Self.decodeErrorDescription(error)) bytes=\(data.count) sample=\(Self.responseBodySample(from: data))",
                type: "Error"
            )
            throw error
        }
    }

    private func logSkippedListResults(_ response: Any, endpoint: String) {
        let skipped: Int
        let decoded: Int
        let total: Int

        switch response {
        case let response as TMDBSearchResponse:
            skipped = response.skippedResultCount
            decoded = response.results.count
            total = response.totalResults
        case let response as TMDBMovieSearchResponse:
            skipped = response.skippedResultCount
            decoded = response.results.count
            total = response.totalResults
        case let response as TMDBTVSearchResponse:
            skipped = response.skippedResultCount
            decoded = response.results.count
            total = response.totalResults
        default:
            return
        }

        guard skipped > 0 else { return }
        Logger.shared.log(
            "TMDBService: skipped malformed list results endpoint=\(endpoint) skipped=\(skipped) decoded=\(decoded) total=\(total)",
            type: "TMDB"
        )
    }

    private static func decodeErrorDescription(_ error: Error) -> String {
        guard let decodingError = error as? DecodingError else {
            return error.localizedDescription
        }

        switch decodingError {
        case .typeMismatch(let type, let context):
            return "type mismatch \(type) at \(codingPathDescription(context.codingPath)): \(context.debugDescription)"
        case .valueNotFound(let type, let context):
            return "value not found \(type) at \(codingPathDescription(context.codingPath)): \(context.debugDescription)"
        case .keyNotFound(let key, let context):
            return "key not found \(key.stringValue) at \(codingPathDescription(context.codingPath)): \(context.debugDescription)"
        case .dataCorrupted(let context):
            return "data corrupted at \(codingPathDescription(context.codingPath)): \(context.debugDescription)"
        @unknown default:
            return error.localizedDescription
        }
    }

    private static func codingPathDescription(_ path: [CodingKey]) -> String {
        let pathDescription = path.map(\.stringValue).joined(separator: ".")
        return pathDescription.isEmpty ? "<root>" : pathDescription
    }

    private static func responseBodySample(from data: Data) -> String {
        let hex = data.prefix(16)
            .map { String(format: "%02X", $0) }
            .joined(separator: " ")

        let text = String(data: data.prefix(240), encoding: .utf8)?
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedText = text?.isEmpty == false ? text! : "<non-utf8>"
        let encodingHint: String
        if data.starts(with: [0x1f, 0x8b]) {
            encodingHint = "gzip"
        } else if data.starts(with: [0x78, 0x01]) || data.starts(with: [0x78, 0x9c]) || data.starts(with: [0x78, 0xda]) {
            encodingHint = "zlib"
        } else {
            encodingHint = "plain-or-unknown"
        }

        return "encodingHint=\(encodingHint) firstBytes=[\(hex)] textPrefix='\(String(cleanedText.prefix(180)))'"
    }

    private static func normalizedResponseData(_ data: Data, endpoint: String) -> Data {
        if data.starts(with: [0x1f, 0x8b]) {
            if let decompressed = inflateResponseData(data, windowBits: 15 + 16) {
                Logger.shared.log("TMDBService: decompressed gzip response endpoint=\(endpoint) compressedBytes=\(data.count) bytes=\(decompressed.count)", type: "TMDB")
                return decompressed
            }

            Logger.shared.log("TMDBService: gzip response decompression failed endpoint=\(endpoint) bytes=\(data.count)", type: "Error")
            return data
        }

        if data.starts(with: [0x78, 0x01]) || data.starts(with: [0x78, 0x9c]) || data.starts(with: [0x78, 0xda]) {
            if let decompressed = inflateResponseData(data, windowBits: 15) {
                Logger.shared.log("TMDBService: decompressed zlib response endpoint=\(endpoint) compressedBytes=\(data.count) bytes=\(decompressed.count)", type: "TMDB")
                return decompressed
            }

            Logger.shared.log("TMDBService: zlib response decompression failed endpoint=\(endpoint) bytes=\(data.count)", type: "Error")
        }

        return data
    }

    static func inflateResponseData(_ data: Data, windowBits: Int32) -> Data? {
#if canImport(zlib)
        guard !data.isEmpty else { return data }
        guard data.count <= maximumJSONResponseBytes else { return nil }

        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { return nil }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 64 * 1024

        return data.withUnsafeBytes { rawBuffer -> Data? in
            guard let baseAddress = rawBuffer.bindMemory(to: Bytef.self).baseAddress else {
                return nil
            }

            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: baseAddress)
            stream.avail_in = uInt(data.count)

            var status: Int32 = Z_OK
            var exceededOutputLimit = false
            repeat {
                var chunk = [UInt8](repeating: 0, count: chunkSize)
                chunk.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = inflate(&stream, Z_NO_FLUSH)

                    if status == Z_OK || status == Z_STREAM_END {
                        let written = chunkSize - Int(stream.avail_out)
                        if let baseAddress = buffer.baseAddress, written > 0 {
                            guard written <= maximumJSONResponseBytes - output.count else {
                                exceededOutputLimit = true
                                return
                            }
                            output.append(baseAddress, count: written)
                        }
                    }
                }
                if exceededOutputLimit { return nil }
            } while status == Z_OK

            return status == Z_STREAM_END ? output : nil
        }
#else
        return nil
#endif
    }

    private func searchEndpointURL(
        _ endpoint: String,
        query: String,
        page: Int? = nil,
        language: String? = nil
    ) -> URL? {
        guard var components = URLComponents(string: "\(baseURL)/search/\(endpoint)") else {
            return nil
        }
        var items = [
            URLQueryItem(name: "api_key", value: apiKey),
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "language", value: language ?? currentLanguage),
            URLQueryItem(name: "include_adult", value: "false")
        ]
        if let page {
            items.append(URLQueryItem(name: "page", value: String(page)))
        }
        components.queryItems = items
        return components.url
    }

    func searchMulti(
        query: String,
        languageOverride: String? = nil,
        maxPages: Int = 2
    ) async throws -> [TMDBSearchResult] {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedQuery.isEmpty, (1...10).contains(maxPages) else { return [] }

        func fetchPage(_ page: Int) async throws -> TMDBSearchResponse {
            guard let url = searchEndpointURL(
                "multi",
                query: normalizedQuery,
                page: page,
                language: languageOverride
            ) else { throw TMDBError.invalidURL }
            do {
                let (data, _) = try await throttledData(from: url)
                return try decodeTMDBListResponse(TMDBSearchResponse.self, from: data, endpoint: url.path)
            } catch {
                throw TMDBError.wrapping(error)
            }
        }

        // Fetch page one first so we can avoid needless requests for short
        // result sets. The old implementation fetched every page serially,
        // multiplying interactive search latency by as much as ten.
        let firstPage = try await fetchPage(1)
        let pageLimit = min(maxPages, max(firstPage.totalPages, 1))
        var pages: [(Int, [TMDBSearchResult])] = [
            (1, firstPage.results.filter { $0.mediaType == "movie" || $0.mediaType == "tv" })
        ]
        guard pageLimit > 1 else {
            return pages[0].1
        }

        await withTaskGroup(of: (Int, [TMDBSearchResult])?.self) { group in
            var nextPage = 2
            let initialBatchEnd = min(pageLimit, 5)
            while nextPage <= initialBatchEnd {
                let page = nextPage
                group.addTask {
                    do {
                        let response = try await fetchPage(page)
                        let filtered = response.results.filter { $0.mediaType == "movie" || $0.mediaType == "tv" }
                        return (page, filtered)
                    } catch {
                        // A transient failure on one later page must not erase
                        // the valid first page or every other successful page.
                        return nil
                    }
                }
                nextPage += 1
            }

            while let result = await group.next() {
                if let result { pages.append(result) }
                if nextPage <= pageLimit, !Task.isCancelled {
                    let page = nextPage
                    group.addTask {
                        do {
                            let response = try await fetchPage(page)
                            let filtered = response.results.filter { $0.mediaType == "movie" || $0.mediaType == "tv" }
                            return (page, filtered)
                        } catch {
                            return nil
                        }
                    }
                    nextPage += 1
                }
            }
        }
        try Task.checkCancellation()

        return pages.sorted { $0.0 < $1.0 }.flatMap { $0.1 }
    }

    func findByIMDbId(_ imdbId: String, preferredMediaType: String? = nil) async throws -> TMDBSearchResult? {
        let trimmedId = imdbId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { return nil }

        let encodedId = trimmedId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trimmedId
        let urlString = "\(baseURL)/find/\(encodedId)?api_key=\(apiKey)&language=\(currentLanguage)&external_source=imdb_id"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let response = try JSONDecoder().decode(TMDBFindResponse.self, from: data)
            let preferred = preferredMediaType?.lowercased()

            if preferred == "movie", let movie = response.movieResults.first {
                return movie.asSearchResult
            }

            if preferred == "tv", let show = response.tvResults.first {
                return show.asSearchResult
            }

            if let movie = response.movieResults.first {
                return movie.asSearchResult
            }

            return response.tvResults.first?.asSearchResult
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    struct EpisodeExternalIdentity: Decodable {
        let id: Int
        let imdbID: String?

        enum CodingKeys: String, CodingKey {
            case id
            case imdbID = "imdb_id"
        }

        static func decode(_ data: Data, expectedEpisodeID: Int) throws -> Self {
            guard data.count <= 512 * 1_024 else { throw TMDBError.decodingError }
            let value = try JSONDecoder().decode(Self.self, from: data)
            guard RemoteMediaNumericBoundary.positiveIdentifier(value.id) != nil,
                  value.id == expectedEpisodeID,
                  value.imdbID == nil || validatedIMDbID(value.imdbID) != nil else { throw TMDBError.decodingError }
            return value
        }

        static func validatedIMDbID(_ value: String?) -> String? {
            guard let value, (9...14).contains(value.count), value.hasPrefix("tt"),
                  value.dropFirst(2).utf8.allSatisfy({ (48...57).contains($0) }),
                  value.dropFirst(2).utf8.contains(where: { (49...57).contains($0) }) else { return nil }
            return value
        }
    }

    struct ExclusiveMovieIMDbMatch: Decodable {
        struct Entry: Decodable { let id: Int }
        let movieResults: [Entry]
        let tvResults: [Entry]
        let episodeResults: [Entry]
        let seasonResults: [Entry]

        enum CodingKeys: String, CodingKey {
            case movieResults = "movie_results"
            case tvResults = "tv_results"
            case episodeResults = "tv_episode_results"
            case seasonResults = "tv_season_results"
        }

        static func decode(_ data: Data, expectedMovieID: Int) throws -> Bool {
            guard data.count <= 512 * 1_024,
                  RemoteMediaNumericBoundary.positiveIdentifier(expectedMovieID) != nil else { throw TMDBError.decodingError }
            let value = try JSONDecoder().decode(Self.self, from: data)
            return value.movieResults.count == 1 && value.movieResults.first?.id == expectedMovieID
                && value.tvResults.isEmpty && value.episodeResults.isEmpty && value.seasonResults.isEmpty
        }
    }

    func getEpisodeExternalIdentity(
        tvShowId: Int, seasonNumber: Int, episodeNumber: Int, expectedEpisodeID: Int
    ) async throws -> EpisodeExternalIdentity {
        guard RemoteMediaNumericBoundary.positiveIdentifier(tvShowId) != nil,
              RemoteMediaNumericBoundary.seasonNumber(seasonNumber, allowsZero: true) != nil,
              RemoteMediaNumericBoundary.episodeNumber(episodeNumber) != nil,
              RemoteMediaNumericBoundary.positiveIdentifier(expectedEpisodeID) != nil else { throw TMDBError.invalidURL }
        let cacheKey = "episodeExternalIdentity_\(tvShowId)_\(seasonNumber)_\(episodeNumber)_\(expectedEpisodeID)"
        if let cached: EpisodeExternalIdentity = detailCache.get(key: cacheKey) { return cached }
        guard var components = URLComponents(string: "\(baseURL)/tv/\(tvShowId)/season/\(seasonNumber)/episode/\(episodeNumber)/external_ids") else { throw TMDBError.invalidURL }
        components.queryItems = [URLQueryItem(name: "api_key", value: apiKey)]
        guard let url = components.url else { throw TMDBError.invalidURL }
        let (data, _) = try await throttledData(from: url)
        try Task.checkCancellation()
        let identity = try EpisodeExternalIdentity.decode(data, expectedEpisodeID: expectedEpisodeID)
        detailCache.set(key: cacheKey, value: identity)
        return identity
    }

    func hasExclusiveMovieIMDbIdentity(_ imdbID: String, expectedMovieID: Int) async throws -> Bool {
        guard EpisodeExternalIdentity.validatedIMDbID(imdbID) != nil,
              RemoteMediaNumericBoundary.positiveIdentifier(expectedMovieID) != nil,
              var components = URLComponents(string: "\(baseURL)/find/\(imdbID)") else { throw TMDBError.invalidURL }
        let cacheKey = "exclusiveMovieIMDb_\(imdbID)_\(expectedMovieID)"
        if let cached: Bool = detailCache.get(key: cacheKey) { return cached }
        components.queryItems = [URLQueryItem(name: "api_key", value: apiKey),
            URLQueryItem(name: "external_source", value: "imdb_id")]
        guard let url = components.url else { throw TMDBError.invalidURL }
        let (data, _) = try await throttledData(from: url)
        try Task.checkCancellation()
        let verified = try ExclusiveMovieIMDbMatch.decode(data, expectedMovieID: expectedMovieID)
        detailCache.set(key: cacheKey, value: verified)
        return verified
    }

    func searchMovies(query: String) async throws -> [TMDBMovie] {
        guard !query.isEmpty else { return [] }

        guard let url = searchEndpointURL("movie", query: query) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let response = try decodeTMDBListResponse(TMDBMovieSearchResponse.self, from: data, endpoint: url.path)
            return response.results
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func searchTVShows(
        query: String,
        languageOverride: String? = nil,
        maxPages: Int = 1
    ) async throws -> [TMDBTVShow] {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedQuery.isEmpty, (1...10).contains(maxPages) else { return [] }

        func fetchPage(_ page: Int) async throws -> TMDBTVSearchResponse {
            guard let url = searchEndpointURL(
                "tv",
                query: normalizedQuery,
                page: page,
                language: languageOverride
            ) else { throw TMDBError.invalidURL }
            do {
                let (data, _) = try await throttledData(from: url)
                return try decodeTMDBListResponse(TMDBTVSearchResponse.self, from: data, endpoint: url.path)
            } catch {
                throw TMDBError.wrapping(error)
            }
        }

        // Resolve the first page before fan-out, then fetch up to four pages
        // concurrently. This preserves broad title coverage without making
        // the Search screen wait for ten serial network round trips.
        let firstPage = try await fetchPage(1)
        let pageLimit = min(maxPages, max(firstPage.totalPages, 1))
        guard pageLimit > 1 else {
            return firstPage.results
        }

        var pages: [(Int, [TMDBTVShow])] = [(1, firstPage.results)]
        await withTaskGroup(of: (Int, [TMDBTVShow])?.self) { group in
            var nextPage = 2
            let initialBatchEnd = min(pageLimit, 5)
            while nextPage <= initialBatchEnd {
                let page = nextPage
                group.addTask {
                    do {
                        let response = try await fetchPage(page)
                        return (page, response.results)
                    } catch {
                        // Preserve the first-page TV matches when a later
                        // page is rate-limited or temporarily unavailable.
                        return nil
                    }
                }
                nextPage += 1
            }

            while let result = await group.next() {
                if let result { pages.append(result) }
                if nextPage <= pageLimit, !Task.isCancelled {
                    let page = nextPage
                    group.addTask {
                        do {
                            let response = try await fetchPage(page)
                            return (page, response.results)
                        } catch {
                            return nil
                        }
                    }
                    nextPage += 1
                }
            }
        }
        try Task.checkCancellation()

        var seenIDs = Set<Int>()
        return pages.sorted { $0.0 < $1.0 }.flatMap { $0.1 }.filter {
            seenIDs.insert($0.id).inserted
        }
    }

    func getMovieDetails(id: Int) async throws -> TMDBMovieDetail {

        let language = currentLanguage
        if let cached: TMDBMovieDetail = detailCache.get(key: "movie_\(id)_\(language)") {
            return cached
        }

        let urlString = "\(baseURL)/movie/\(id)?api_key=\(apiKey)&language=\(language)&append_to_response=release_dates"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let movieDetail = try JSONDecoder().decode(TMDBMovieDetail.self, from: data)
            detailCache.set(key: "movie_\(id)_\(language)", value: movieDetail)
            return movieDetail
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getTVShowDetails(id: Int) async throws -> TMDBTVShowDetail {
        guard RemoteMediaNumericBoundary.positiveIdentifier(id) != nil else {
            throw TMDBError.invalidURL
        }
        let language = currentLanguage
        let cacheKey = "tv_\(id)_\(language)"
        if let cached: TMDBTVShowDetail = detailCache.get(key: cacheKey),
           cached.isValidRemotePayload {
            return cached
        }

        let urlString = "\(baseURL)/tv/\(id)?api_key=\(apiKey)&language=\(language)&append_to_response=content_ratings,external_ids"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let tvShowDetail = try JSONDecoder().decode(TMDBTVShowDetail.self, from: data)
            guard tvShowDetail.isValidRemotePayload else {
                throw TMDBError.decodingError
            }
            detailCache.set(key: cacheKey, value: tvShowDetail)
            return tvShowDetail
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getTVShowWithSeasons(id: Int) async throws -> TMDBTVShowWithSeasons {
        guard RemoteMediaNumericBoundary.positiveIdentifier(id) != nil else {
            throw TMDBError.invalidURL
        }
        let language = currentLanguage
        let cacheKey = "tvWithSeasons_\(id)_\(language)"
        if let cached: TMDBTVShowWithSeasons = detailCache.get(key: cacheKey),
           cached.isValidRemotePayload {
            return cached
        }

        let urlString = "\(baseURL)/tv/\(id)?api_key=\(apiKey)&language=\(language)&append_to_response=content_ratings,external_ids"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let tvShowDetail = try JSONDecoder().decode(TMDBTVShowWithSeasons.self, from: data)
            guard tvShowDetail.isValidRemotePayload else {
                throw TMDBError.decodingError
            }
            detailCache.set(key: cacheKey, value: tvShowDetail)
            return tvShowDetail
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getSeasonDetails(tvShowId: Int, seasonNumber: Int) async throws -> TMDBSeasonDetail {
        guard RemoteMediaNumericBoundary.positiveIdentifier(tvShowId) != nil,
              RemoteMediaNumericBoundary.seasonNumber(seasonNumber, allowsZero: true) != nil else {
            throw TMDBError.invalidURL
        }
        let language = currentLanguage
        let cacheKey = "season_\(tvShowId)_\(seasonNumber)_\(language)"
        if let cached: TMDBSeasonDetail = detailCache.get(key: cacheKey),
           cached.isValidRemotePayload {
            return cached
        }

        // TMDB's season-zero endpoint only exists when the show actually has
        // a Specials season. Some shows have no season 0 even though tracker
        // metadata can refer to a zero-based season; avoid a guaranteed 404.
        if seasonNumber == 0 {
            let show = try await getTVShowWithSeasons(id: tvShowId)
            let hasSpecialsSeason = show.seasons.contains { $0.seasonNumber == 0 }
            guard hasSpecialsSeason else {
                let emptySpecials = TMDBSeasonDetail(
                    id: tvShowId,
                    name: "Specials",
                    overview: nil,
                    posterPath: nil,
                    seasonNumber: 0,
                    airDate: nil,
                    episodes: []
                )
                detailCache.set(key: cacheKey, value: emptySpecials)
                return emptySpecials
            }
        }

        var requestKey = cacheKey
#if DEBUG
        if let namespace = AnimeMetadataLoadingValidation.requestNamespace {
            requestKey = "\(namespace):\(cacheKey)"
        }
#endif
        return try await seasonRequestCoordinator.value(for: requestKey) { [self] in
            if let cached: TMDBSeasonDetail = detailCache.get(key: cacheKey),
               cached.isValidRemotePayload {
                return cached
            }
            let urlString = "\(baseURL)/tv/\(tvShowId)/season/\(seasonNumber)?api_key=\(apiKey)&language=\(language)"
            guard let url = URL(string: urlString) else {
                throw TMDBError.invalidURL
            }

            do {
                let (data, _) = try await throttledData(from: url)
                let seasonDetail = try JSONDecoder().decode(TMDBSeasonDetail.self, from: data)
                guard seasonDetail.isValidRemotePayload,
                      seasonDetail.seasonNumber == seasonNumber else {
                    throw TMDBError.decodingError
                }

                // SoloLatino's title pages include episode titles, synopses and
                // air dates. Use those descriptive fields when a matching
                // episode row is available; TMDB remains the fallback for every
                // missing field and for seasons the site does not list.
                var resolvedSeasonDetail = seasonDetail
                if seasonNumber > 0,
                   let show = try? await getTVShowDetails(id: tvShowId),
                   let sourceMetadata = await VerifiedDubCatalogueService.shared.fetchFallbackMetadata(
                    title: show.name,
                    source: .soloLatino
                   ) {
                    let sourceEpisodes = sourceMetadata.episodes.filter { episode in
                        episode.seasonNumber == seasonNumber
                            || (episode.seasonNumber == nil && seasonNumber == 1)
                    }
                    if !sourceEpisodes.isEmpty {
                        let enrichedEpisodes = seasonDetail.episodes.map { episode in
                            guard let sourceEpisode = sourceEpisodes.first(where: {
                                $0.episodeNumber == episode.episodeNumber
                            }) else { return episode }
                            return TMDBEpisode(
                                id: episode.id,
                                name: sourceEpisode.title ?? episode.name,
                                overview: sourceEpisode.synopsis ?? episode.overview,
                                stillPath: episode.stillPath,
                                episodeNumber: episode.episodeNumber,
                                seasonNumber: episode.seasonNumber,
                                airDate: sourceEpisode.airDate ?? episode.airDate,
                                runtime: episode.runtime,
                                voteAverage: episode.voteAverage,
                                voteCount: episode.voteCount
                            )
                        }
                        resolvedSeasonDetail = TMDBSeasonDetail(
                            id: seasonDetail.id,
                            name: seasonDetail.name,
                            overview: seasonDetail.overview,
                            posterPath: seasonDetail.posterPath,
                            seasonNumber: seasonDetail.seasonNumber,
                            airDate: seasonDetail.airDate,
                            episodes: enrichedEpisodes
                        )
                    }
                }
                detailCache.set(key: cacheKey, value: resolvedSeasonDetail)
                return resolvedSeasonDetail
            } catch {
                throw TMDBError.wrapping(error)
            }
        }
    }

    func getMovieAlternativeTitles(id: Int) async throws -> TMDBAlternativeTitles {
        let cacheKey = "movieAltTitles_\(id)"
        if let cached: TMDBAlternativeTitles = detailCache.get(key: cacheKey) {
            return cached
        }

        let urlString = "\(baseURL)/movie/\(id)/alternative_titles?api_key=\(apiKey)"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let alternativeTitles = try JSONDecoder().decode(TMDBAlternativeTitles.self, from: data)
            detailCache.set(key: cacheKey, value: alternativeTitles)
            return alternativeTitles
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getTVShowAlternativeTitles(id: Int) async throws -> TMDBTVAlternativeTitles {
        let cacheKey = "tvAltTitles_\(id)"
        if let cached: TMDBTVAlternativeTitles = detailCache.get(key: cacheKey) {
            return cached
        }

        let urlString = "\(baseURL)/tv/\(id)/alternative_titles?api_key=\(apiKey)"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let alternativeTitles = try JSONDecoder().decode(TMDBTVAlternativeTitles.self, from: data)
            detailCache.set(key: cacheKey, value: alternativeTitles)
            return alternativeTitles
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getTrending(mediaType: String = "all", timeWindow: String = "week", page: Int = 1) async throws -> [TMDBSearchResult] {
        let urlString = "\(baseURL)/trending/\(mediaType)/\(timeWindow)?api_key=\(apiKey)&language=\(currentLanguage)&page=\(page)&include_adult=false"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let response = try decodeTMDBListResponse(TMDBSearchResponse.self, from: data, endpoint: url.path)
            return response.results
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getPopularMovies(page: Int = 1) async throws -> [TMDBMovie] {
        let urlString = "\(baseURL)/movie/popular?api_key=\(apiKey)&language=\(currentLanguage)&page=\(page)&include_adult=false"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let response = try decodeTMDBListResponse(TMDBMovieSearchResponse.self, from: data, endpoint: url.path)
            return response.results
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getNowPlayingMovies(page: Int = 1) async throws -> [TMDBMovie] {
        let urlString = "\(baseURL)/movie/now_playing?api_key=\(apiKey)&language=\(currentLanguage)&page=\(page)&include_adult=false"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let response = try decodeTMDBListResponse(TMDBMovieSearchResponse.self, from: data, endpoint: url.path)
            return response.results
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getUpcomingMovies(page: Int = 1) async throws -> [TMDBMovie] {
        let urlString = "\(baseURL)/movie/upcoming?api_key=\(apiKey)&language=\(currentLanguage)&page=\(page)&include_adult=false"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let response = try decodeTMDBListResponse(TMDBMovieSearchResponse.self, from: data, endpoint: url.path)
            return response.results
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getPopularTVShows(page: Int = 1) async throws -> [TMDBTVShow] {
        let urlString = "\(baseURL)/tv/popular?api_key=\(apiKey)&language=\(currentLanguage)&page=\(page)&include_adult=false"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let response = try decodeTMDBListResponse(TMDBTVSearchResponse.self, from: data, endpoint: url.path)
            return response.results
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getOnTheAirTVShows(page: Int = 1) async throws -> [TMDBTVShow] {
        let urlString = "\(baseURL)/tv/on_the_air?api_key=\(apiKey)&language=\(currentLanguage)&page=\(page)&include_adult=false"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let response = try decodeTMDBListResponse(TMDBTVSearchResponse.self, from: data, endpoint: url.path)
            return response.results
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getAiringTodayTVShows(page: Int = 1) async throws -> [TMDBTVShow] {
        let urlString = "\(baseURL)/tv/airing_today?api_key=\(apiKey)&language=\(currentLanguage)&page=\(page)&include_adult=false"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let response = try decodeTMDBListResponse(TMDBTVSearchResponse.self, from: data, endpoint: url.path)
            return response.results
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getUpcomingTVShows(page: Int = 1) async throws -> [TMDBTVShow] {
        let tomorrow = fastAnimeDateString(AppCalendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date())
        let url = try tmdbURL(path: "/discover/tv", queryItems: [
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "sort_by", value: "popularity.desc"),
            URLQueryItem(name: "first_air_date.gte", value: tomorrow),
            URLQueryItem(name: "include_adult", value: "false")
        ])

        do {
            let (data, _) = try await throttledData(from: url)
            let response = try decodeTMDBListResponse(TMDBTVSearchResponse.self, from: data, endpoint: url.path)
            guard let tomorrowDate = fastAnimeDate(from: tomorrow) else {
                return response.results
            }

            return response.results.filter { show in
                guard let firstAirDate = fastAnimeDate(from: show.firstAirDate) else {
                    return false
                }
                return firstAirDate >= tomorrowDate
            }
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getTopRatedMovies(page: Int = 1) async throws -> [TMDBMovie] {
        let urlString = "\(baseURL)/movie/top_rated?api_key=\(apiKey)&language=\(currentLanguage)&page=\(page)&include_adult=false"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let response = try decodeTMDBListResponse(TMDBMovieSearchResponse.self, from: data, endpoint: url.path)
            return response.results
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getTopRatedTVShows(page: Int = 1) async throws -> [TMDBTVShow] {
        let urlString = "\(baseURL)/tv/top_rated?api_key=\(apiKey)&language=\(currentLanguage)&page=\(page)&include_adult=false"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let response = try decodeTMDBListResponse(TMDBTVSearchResponse.self, from: data, endpoint: url.path)
            return response.results
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getPopularAnime(page: Int = 1) async throws -> [TMDBTVShow] {
        let urlString = "\(baseURL)/discover/tv?api_key=\(apiKey)&language=\(currentLanguage)&page=\(page)&with_genres=16&with_origin_country=JP&sort_by=popularity.desc&include_adult=false"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let response = try decodeTMDBListResponse(TMDBTVSearchResponse.self, from: data, endpoint: url.path)
            return response.results
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getTopRatedAnime(page: Int = 1) async throws -> [TMDBTVShow] {
        let urlString = "\(baseURL)/discover/tv?api_key=\(apiKey)&language=\(currentLanguage)&page=\(page)&with_genres=16&with_origin_country=JP&sort_by=vote_average.desc&vote_count.gte=100&include_adult=false"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let response = try decodeTMDBListResponse(TMDBTVSearchResponse.self, from: data, endpoint: url.path)
            return response.results
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    enum FastAnimeCatalogKind: String {
        case trending
        case popular
        case topRated
        case airing
    }

    func getFastAnimeCatalog(kind: FastAnimeCatalogKind, limit: Int = 20) async throws -> [TMDBSearchResult] {
        let boundedLimit = min(max(limit, 1), 100)
        let cacheKey = kind.rawValue + "|" + fastAnimeDateString(Date())
        if let cached = await cachedFastAnimeCatalog(for: cacheKey) {
            return Array(cached.prefix(boundedLimit))
        }

        let adultKeywordIDs = await fastAnimeAdultKeywordIDs()
        let results: [TMDBSearchResult]
        switch kind {
        case .trending:
            results = try await getFastTrendingAnime(limit: limit, adultKeywordIDs: adultKeywordIDs)
        case .popular:
            results = try await getFastAnimeDiscoverCatalog(
                sortBy: "popularity.desc",
                limit: limit,
                adultKeywordIDs: adultKeywordIDs
            )
        case .topRated:
            results = try await getFastAnimeDiscoverCatalog(
                sortBy: "vote_average.desc",
                limit: limit,
                adultKeywordIDs: adultKeywordIDs,
                extraQueryItems: [URLQueryItem(name: "vote_count.gte", value: "100")]
            )
        case .airing:
            let today = fastAnimeDateString(Date())
            let start = fastAnimeDateString(AppCalendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date())
            let end = fastAnimeDateString(AppCalendar.current.date(byAdding: .day, value: 7, to: Date()) ?? Date())
            results = try await getFastAnimeDiscoverCatalog(
                sortBy: "popularity.desc",
                limit: limit,
                adultKeywordIDs: adultKeywordIDs,
                extraQueryItems: [
                    URLQueryItem(name: "air_date.gte", value: start),
                    URLQueryItem(name: "air_date.lte", value: end),
                    URLQueryItem(name: "with_status", value: "0")
                ]
            ).filter { result in
                guard let firstAirDate = fastAnimeDate(from: result.firstAirDate) else { return true }
                guard let todayDate = fastAnimeDate(from: today) else { return true }
                return firstAirDate <= todayDate
            }

        }

        let deduplicated = deduplicatedFastAnimeResults(results)
        if !deduplicated.isEmpty {
            await storeFastAnimeCatalog(deduplicated, for: cacheKey)
        }
        return Array(deduplicated.prefix(boundedLimit))
    }

    @MainActor
    private func cachedFastAnimeCatalog(for key: String) -> [TMDBSearchResult]? {
        fastAnimeCatalogResultsCache[key]
    }

    @MainActor
    private func storeFastAnimeCatalog(_ results: [TMDBSearchResult], for key: String) {
        fastAnimeCatalogResultsCache[key] = results
        // Keep only the current day's four catalog variants in memory.
        if fastAnimeCatalogResultsCache.count > 4 {
            fastAnimeCatalogResultsCache = [key: results]
        }
    }

    private func getFastTrendingAnime(limit: Int, adultKeywordIDs: [Int]) async throws -> [TMDBSearchResult] {
        let trending: [TMDBSearchResult]
        do {
            trending = try await getTrending(mediaType: "tv", timeWindow: "week")
                .filter { self.isFastAnimeSearchResult($0) }
        } catch {
            // The trending endpoint is an optional seed, not the only Anime
            // provider. Fall back to the regional TV discover catalogs when
            // trending is unavailable so Anime Browse still has results.
            Logger.shared.log(
                "TMDB trending anime seed failed; using regional discover fallback: \(error.localizedDescription)",
                type: "AniList"
            )
            trending = []
        }

        guard trending.count < min(limit, 10) else {
            return deduplicatedFastAnimeResults(trending)
        }

        let fallback = try await getFastAnimeDiscoverCatalog(
            sortBy: "popularity.desc",
            limit: limit,
            adultKeywordIDs: adultKeywordIDs
        )
        return deduplicatedFastAnimeResults(trending + fallback)
    }

    private func getFastAnimeDiscoverCatalog(
        sortBy: String,
        limit: Int,
        adultKeywordIDs: [Int],
        extraQueryItems: [URLQueryItem] = []
    ) async throws -> [TMDBSearchResult] {
        // TMDB returns at most 20 results per page. Fetch every page needed
        // for the requested Browse window for each supported origin country;
        // always requesting page 1 made every later Browse page empty.
        let pageCount = max(1, Int(ceil(Double(limit) / 20.0)))
        let countryResults = await withTaskGroup(
            of: (Int, Int, [TMDBTVShow]).self,
            returning: [(Int, Int, [TMDBTVShow])].self
        ) { group in
            for (countryIndex, country) in Self.fastAnimeOriginCountries.enumerated() {
                for page in 1...pageCount {
                    group.addTask {
                        do {
                            let shows = try await self.discoverFastAnimeShows(
                                originCountry: country,
                                originalLanguage: Self.fastAnimeOriginalLanguageByCountry[country],
                                sortBy: sortBy,
                                page: page,
                                adultKeywordIDs: adultKeywordIDs,
                                extraQueryItems: extraQueryItems
                            )
                            return (countryIndex, page, shows)
                        } catch {
                            Logger.shared.log(
                                "TMDB anime catalog country \(country) page \(page) failed: \(error.localizedDescription)",
                                type: "AniList"
                            )
                            return (countryIndex, page, [])
                        }
                    }
                }
            }

            var loaded: [(Int, Int, [TMDBTVShow])] = []
            loaded.reserveCapacity(Self.fastAnimeOriginCountries.count * pageCount)
            for await result in group {
                loaded.append(result)
            }
            return loaded
        }

        let combined = countryResults
            .sorted {
                if $0.0 != $1.0 { return $0.0 < $1.0 }
                return $0.1 < $1.1
            }
            .flatMap { _, _, shows in
                shows.filter { self.isFastAnimeTVShow($0) }.map(\.asSearchResult)
            }
        return deduplicatedFastAnimeResults(combined)
    }

    private func discoverFastAnimeShows(
        originCountry: String,
        originalLanguage: String?,
        sortBy: String,
        page: Int,
        adultKeywordIDs: [Int],
        extraQueryItems: [URLQueryItem]
    ) async throws -> [TMDBTVShow] {
        var queryItems = [
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "with_genres", value: "16"),
            URLQueryItem(name: "with_origin_country", value: originCountry),
            URLQueryItem(name: "sort_by", value: sortBy),
            URLQueryItem(name: "include_adult", value: "false")
        ]
        if !adultKeywordIDs.isEmpty {
            queryItems.append(URLQueryItem(
                name: "without_keywords",
                value: adultKeywordIDs.map { String($0) }.joined(separator: "|")
            ))
        }
        if let originalLanguage {
            queryItems.append(URLQueryItem(name: "with_original_language", value: originalLanguage))
        }
        queryItems.append(contentsOf: extraQueryItems)
        let url = try tmdbURL(path: "/discover/tv", queryItems: queryItems)
        let (data, _) = try await throttledData(from: url)
        let response = try decodeTMDBListResponse(TMDBTVSearchResponse.self, from: data, endpoint: url.path)
        return response.results
    }

    private static let fastAnimeOriginCountries = ["JP", "CN", "KR", "TW"]
    private static let fastAnimeOriginalLanguageByCountry = [
        "JP": "ja",
        "CN": "zh",
        "KR": "ko",
        "TW": "zh"
    ]
    private static let fastAnimeOriginalLanguages: Set<String> = ["ja", "zh", "ko"]
    private static let fastAnimeAdultKeywordNames = [
        "adult animation",
        "adult anime",
        "adult cartoon",
        "adult film",
        "adult video",
        "ecchi",
        "ero anime",
        "eroge",
        "erotica",
        "erotic",
        "erotic animation",
        "erotic anime",
        "explicit sex",
        "explicit sexual",
        "female nudity",
        "hentai",
        "mature anime",
        "mild nudity",
        "nudity",
        "ova hentai",
        "pornographic",
        "pornography",
        "r 18",
        "r18",
        "sex comedy",
        "sexual content",
        "sexually explicit",
        "softcore",
        "uncensored"
    ]

    private func isFastAnimeTVShow(_ show: TMDBTVShow) -> Bool {
        guard show.genreIds?.contains(16) == true else { return false }
        guard Self.allowsFastAnimeOriginalLanguage(show.originalLanguage) else { return false }
        if let originCountry = show.originCountry, !originCountry.isEmpty {
            return originCountry.contains { Self.fastAnimeOriginCountries.contains($0) }
        }
        if let originalLanguage = show.originalLanguage?.lowercased(), !originalLanguage.isEmpty {
            return Self.fastAnimeOriginalLanguages.contains(originalLanguage)
        }
        return true
    }

    private func isFastAnimeSearchResult(_ result: TMDBSearchResult) -> Bool {
        guard result.mediaType == "tv",
              result.genreIds?.contains(16) == true else {
            return false
        }
        guard Self.allowsFastAnimeOriginalLanguage(result.originalLanguage) else { return false }
        if let originCountry = result.originCountry, !originCountry.isEmpty {
            return originCountry.contains { Self.fastAnimeOriginCountries.contains($0) }
        }
        if let originalLanguage = result.originalLanguage?.lowercased(), !originalLanguage.isEmpty {
            return Self.fastAnimeOriginalLanguages.contains(originalLanguage)
        }
        return false
    }

    private static func allowsFastAnimeOriginalLanguage(_ language: String?) -> Bool {
        guard let language = language?.lowercased(), !language.isEmpty else {
            return true
        }
        return fastAnimeOriginalLanguages.contains(language)
    }

    private func deduplicatedFastAnimeResults(_ results: [TMDBSearchResult]) -> [TMDBSearchResult] {
        var seen = Set<Int>()
        return results.filter { result in
            guard !result.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            return seen.insert(result.id).inserted
        }
    }

    @MainActor
    private func fastAnimeAdultKeywordIDs() async -> [Int] {
        let cacheLanguage = currentLanguage
        if let cached = fastAnimeAdultKeywordIDsCache, cached.language == cacheLanguage {
            return cached.ids
        }
        if let persisted = persistedFastAnimeAdultKeywordIDs(language: cacheLanguage) {
            fastAnimeAdultKeywordIDsCache = (cacheLanguage, persisted)
            return persisted
        }
        if let pending = fastAnimeAdultKeywordIDsTask, pending.language == cacheLanguage {
            return await pending.task.value
        }

        let requestID = UUID()
        let task = Task { [weak self] () -> [Int] in
            guard let self else { return [] }
            let result = await self.fetchFastAnimeAdultKeywordIDs(language: cacheLanguage)
            if result.completed, self.currentLanguage == cacheLanguage {
                self.persistFastAnimeAdultKeywordIDs(result.ids, language: cacheLanguage)
            }
            return result.ids
        }
        fastAnimeAdultKeywordIDsTask = (cacheLanguage, requestID, task)
        let ids = await task.value
        if fastAnimeAdultKeywordIDsTask?.id == requestID {
            fastAnimeAdultKeywordIDsCache = (cacheLanguage, ids)
            fastAnimeAdultKeywordIDsTask = nil
        }
        return ids
    }

    private func fetchFastAnimeAdultKeywordIDs(language: String) async -> (ids: [Int], completed: Bool) {
        await withTaskGroup(of: FastAnimeAdultKeywordLookup.self) { group in
            for keyword in Self.fastAnimeAdultKeywordNames {
                group.addTask { [weak self] in
                    guard let self else {
                        return FastAnimeAdultKeywordLookup(id: nil, completed: false)
                    }
                    return await self.fetchExactKeywordID(named: keyword, language: language)
                }
            }

            var ids = Set<Int>()
            var completedCount = 0
            for await lookup in group {
                if lookup.completed {
                    completedCount += 1
                }
                if let id = lookup.id {
                    ids.insert(id)
                }
            }
            return (ids.sorted(), completedCount == Self.fastAnimeAdultKeywordNames.count)
        }
    }

    private func fetchExactKeywordID(named keyword: String, language: String) async -> FastAnimeAdultKeywordLookup {
        do {
            let url = try tmdbURL(path: "/search/keyword", queryItems: [
                URLQueryItem(name: "query", value: keyword),
                URLQueryItem(name: "page", value: "1")
            ], language: language)
            let (data, _) = try await throttledData(from: url)
            let response = try JSONDecoder().decode(TMDBKeywordSearchResponse.self, from: data)
            let normalizedKeyword = Self.normalizedKeyword(keyword)
            let id = response.results.first { result in
                Self.normalizedKeyword(result.name) == normalizedKeyword
            }?.id
            return FastAnimeAdultKeywordLookup(id: id, completed: true)
        } catch {
            if case TMDBError.missingAPIKey = error {
                return FastAnimeAdultKeywordLookup(id: nil, completed: false)
            }
            Logger.shared.log(
                "TMDBService: fast anime keyword lookup failed for \(keyword): \(error.localizedDescription)",
                type: "TMDB"
            )
            return FastAnimeAdultKeywordLookup(id: nil, completed: false)
        }
    }

    private func persistedFastAnimeAdultKeywordIDs(language: String) -> [Int]? {
        guard let data = UserDefaults.standard.data(forKey: Self.fastAnimeAdultKeywordCacheKey),
              let record = try? JSONDecoder().decode(FastAnimeAdultKeywordCacheRecord.self, from: data),
              record.version == Self.fastAnimeAdultKeywordCacheVersion,
              record.language == language,
              record.keywordNames == Self.fastAnimeAdultKeywordNames else {
            return nil
        }

        let age = Date().timeIntervalSince1970 - record.storedAt
        guard age >= 0, age <= Self.fastAnimeAdultKeywordCacheTTL else {
            return nil
        }
        return Array(Set(record.ids.filter { $0 > 0 })).sorted()
    }

    private func persistFastAnimeAdultKeywordIDs(_ ids: [Int], language: String) {
        let record = FastAnimeAdultKeywordCacheRecord(
            version: Self.fastAnimeAdultKeywordCacheVersion,
            language: language,
            keywordNames: Self.fastAnimeAdultKeywordNames,
            ids: Array(Set(ids.filter { $0 > 0 })).sorted(),
            storedAt: Date().timeIntervalSince1970
        )
        guard let data = try? JSONEncoder().encode(record) else { return }
        UserDefaults.standard.set(data, forKey: Self.fastAnimeAdultKeywordCacheKey)
    }

    private static func normalizedKeyword(_ keyword: String) -> String {
        keyword
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func tmdbURL(path: String, queryItems: [URLQueryItem], language: String? = nil) throws -> URL {
        guard var components = URLComponents(string: "\(baseURL)\(path)") else {
            throw TMDBError.invalidURL
        }
        components.queryItems = [
            URLQueryItem(name: "api_key", value: apiKey),
            URLQueryItem(name: "language", value: language ?? currentLanguage)
        ] + queryItems
        guard let url = components.url else {
            throw TMDBError.invalidURL
        }
        return url
    }

    private func fastAnimeDateString(_ date: Date) -> String {
        let formatter = AppCalendar.dateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private func fastAnimeDate(from value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let formatter = AppCalendar.dateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: value)
    }

    func getRomajiTitle(for mediaType: String, id: Int) async -> String? {
        do {
            if mediaType == "movie" {
                let alternativeTitles = try await getMovieAlternativeTitles(id: id)
                return alternativeTitles.titles.first { title in
                    title.iso31661 == "JP" && (title.type?.lowercased().contains("romaji") == true || title.type?.lowercased().contains("romanized") == true)
                }?.title
            } else {
                let alternativeTitles = try await getTVShowAlternativeTitles(id: id)
                return alternativeTitles.results.first { title in
                    title.iso31661 == "JP" && (title.type?.lowercased().contains("romaji") == true || title.type?.lowercased().contains("romanized") == true)
                }?.title
            }
        } catch {
            return nil
        }
    }

    func keywordIDs(for keywordNames: [String]) async -> [String: Int] {
        let uniqueNames = Array(Set(keywordNames.filter { !$0.isEmpty })).sorted()
        guard !uniqueNames.isEmpty else { return [:] }
        let language = await MainActor.run { currentLanguage }
        let now = Date()

        // Browse resolves the same production/category keywords on every page.
        // Reuse successful and not-found lookups for 30 days rather than making
        // several extra TMDB requests before each discover request.
        let cached = await MainActor.run { () -> (values: [String: Int], missing: Set<String>) in
            var values: [String: Int] = [:]
            var missing = Set<String>()
            for name in uniqueNames {
                let key = "\(language.lowercased())|\(Self.normalizedKeyword(name))"
                if let entry = keywordIDLookupCache[key], entry.expiresAt > now {
                    if let id = entry.id { values[name] = id }
                } else {
                    keywordIDLookupCache[key] = nil
                    missing.insert(name)
                }
            }
            return (values, missing)
        }

        guard !cached.missing.isEmpty else { return cached.values }
        let lookups = await withTaskGroup(of: (String, FastAnimeAdultKeywordLookup).self) { group in
            for keywordName in cached.missing {
                group.addTask { [weak self] in
                    guard let self else {
                        return (keywordName, FastAnimeAdultKeywordLookup(id: nil, completed: false))
                    }
                    return (keywordName, await self.fetchExactKeywordID(named: keywordName, language: language))
                }
            }

            var values: [(String, FastAnimeAdultKeywordLookup)] = []
            for await value in group { values.append(value) }
            return values
        }

        return await MainActor.run {
            var resolved = cached.values
            for (name, lookup) in lookups where lookup.completed {
                let key = "\(language.lowercased())|\(Self.normalizedKeyword(name))"
                keywordIDLookupCache[key] = KeywordIDCacheEntry(
                    id: lookup.id,
                    expiresAt: now.addingTimeInterval(Self.keywordIDLookupCacheTTL)
                )
                if let id = lookup.id { resolved[name] = id }
            }
            return resolved
        }
    }

    func discoverMedia(
        mediaType: String,
        genreIds: [Int] = [],
        requiredGenreIds: [Int] = [],
        excludedGenreIds: [Int] = [],
        keywordIds: [Int] = [],
        excludedKeywordIds: [Int] = [],
        year: Int? = nil,
        dateGte: String? = nil,
        originCountries: [String] = [],
        originalLanguage: String? = nil,
        sortBy: String = "popularity.desc",
        minimumVoteCount: Int? = nil,
        voteAverageGte: Double? = nil,
        page: Int = 1
    ) async throws -> (results: [TMDBSearchResult], hasMore: Bool) {
        let normalizedMediaType = mediaType == "tv" ? "tv" : "movie"
        var queryItems = [
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "sort_by", value: sortBy),
            URLQueryItem(name: "include_adult", value: "false")
        ]

        if !genreIds.isEmpty || !requiredGenreIds.isEmpty {
            // Selected Browse genres are alternatives, while structural
            // constraints (such as Animation for Anime Browse) remain required.
            // TMDB uses "|" for OR and "," for AND, so compose both groups.
            let selectedGenreGroup = genreIds.map(String.init).joined(separator: "|")
            let requiredGenreGroup = requiredGenreIds.map(String.init).joined(separator: ",")
            let genreValue = [requiredGenreGroup, selectedGenreGroup]
                .filter { !$0.isEmpty }
                .joined(separator: ",")
            queryItems.append(URLQueryItem(name: "with_genres", value: genreValue))
        }

        if !excludedGenreIds.isEmpty {
            // Excluding several genres means excluding a title with any one
            // of them, so use the same OR semantics for the exclusion query.
            let genreValue = excludedGenreIds.map(String.init).joined(separator: "|")
            queryItems.append(URLQueryItem(name: "without_genres", value: genreValue))
        }

        if !keywordIds.isEmpty {
            let keywordValue = keywordIds.map(String.init).joined(separator: ",")
            queryItems.append(URLQueryItem(name: "with_keywords", value: keywordValue))
        }

        if !excludedKeywordIds.isEmpty {
            // Exclude a title when it has any one of the selected keywords.
            // TMDB uses "|" for OR semantics in without_keywords.
            let keywordValue = excludedKeywordIds.map(String.init).joined(separator: "|")
            queryItems.append(URLQueryItem(name: "without_keywords", value: keywordValue))
        }

        if let year {
            let yearKey = normalizedMediaType == "tv" ? "first_air_date_year" : "primary_release_year"
            queryItems.append(URLQueryItem(name: yearKey, value: "\(year)"))
        }

        if let dateGte, dateGte.count == 10 {
            let dateKey = normalizedMediaType == "tv" ? "first_air_date.gte" : "primary_release_date.gte"
            queryItems.append(URLQueryItem(name: dateKey, value: dateGte))
        }

        if let originCountryValue = TMDBDiscoverFilterPolicy.originCountryQueryValue(originCountries) {
            queryItems.append(URLQueryItem(name: "with_origin_country", value: originCountryValue))
        }

        if let originalLanguage, !originalLanguage.isEmpty {
            queryItems.append(URLQueryItem(name: "with_original_language", value: originalLanguage))
        }

        if let minimumVoteCount {
            queryItems.append(URLQueryItem(name: "vote_count.gte", value: "\(minimumVoteCount)"))
        }

        if let voteAverageGte, voteAverageGte > 0 {
            queryItems.append(URLQueryItem(name: "vote_average.gte", value: "\(voteAverageGte)"))
        }

        let url = try tmdbURL(path: "/discover/\(normalizedMediaType)", queryItems: queryItems)
        let (data, _) = try await throttledData(from: url)

        if normalizedMediaType == "tv" {
            let response = try decodeTMDBListResponse(TMDBTVSearchResponse.self, from: data, endpoint: url.path)
            return (
                response.results.map(\.asSearchResult),
                TMDBDiscoverFilterPolicy.hasMorePages(requestedPage: page, totalPages: response.totalPages)
            )
        } else {
            let response = try decodeTMDBListResponse(TMDBMovieSearchResponse.self, from: data, endpoint: url.path)
            return (
                response.results.map(\.asSearchResult),
                TMDBDiscoverFilterPolicy.hasMorePages(requestedPage: page, totalPages: response.totalPages)
            )
        }
    }

    func discoverByGenre(genreId: Int, mediaType: String = "movie", page: Int = 1) async throws -> [TMDBSearchResult] {
        let urlString = "\(baseURL)/discover/\(mediaType)?api_key=\(apiKey)&language=\(currentLanguage)&page=\(page)&with_genres=\(genreId)&sort_by=popularity.desc&include_adult=false"
        guard let url = URL(string: urlString) else { throw TMDBError.invalidURL }
        let (data, _) = try await throttledData(from: url)
        if mediaType == "movie" {
            let response = try decodeTMDBListResponse(TMDBMovieSearchResponse.self, from: data, endpoint: url.path)
            return response.results.map {
                TMDBSearchResult(id: $0.id, mediaType: "movie", title: $0.title, name: nil, overview: $0.overview, posterPath: $0.posterPath, backdropPath: $0.backdropPath, releaseDate: $0.releaseDate, firstAirDate: nil, voteAverage: $0.voteAverage, popularity: $0.popularity, adult: $0.adult, genreIds: $0.genreIds)
            }
        } else {
            let response = try decodeTMDBListResponse(TMDBTVSearchResponse.self, from: data, endpoint: url.path)
            return response.results.map {
                TMDBSearchResult(id: $0.id, mediaType: "tv", title: nil, name: $0.name, overview: $0.overview, posterPath: $0.posterPath, backdropPath: $0.backdropPath, releaseDate: nil, firstAirDate: $0.firstAirDate, voteAverage: $0.voteAverage, popularity: $0.popularity, adult: $0.adult, genreIds: $0.genreIds)
            }
        }
    }

    func discoverForKids(query: KidsDiscoverQuery, page: Int = 1) async throws -> [TMDBSearchResult] {
        guard var components = URLComponents(string: "\(baseURL)/discover/\(query.mediaType)") else {
            throw TMDBError.invalidURL
        }
        var items = [
            URLQueryItem(name: "api_key", value: apiKey),
            URLQueryItem(name: "language", value: currentLanguage),
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "sort_by", value: query.sort.rawValue),
            URLQueryItem(name: "include_adult", value: "false"),
            URLQueryItem(name: "without_genres", value: KidsDiscoverQuery.excludedGenreIDs
                .map(String.init)
                .joined(separator: ","))
        ]
        if !query.genreIDs.isEmpty {
            items.append(URLQueryItem(
                name: "with_genres",
                value: query.genreIDs.map(String.init).joined(separator: query.genreMatch.rawValue)
            ))
        }
        if let ceiling = query.certificationCeiling, query.mediaType == "movie" {
            items.append(URLQueryItem(name: "certification_country", value: "US"))
            items.append(URLQueryItem(name: "certification.lte", value: ceiling))
        }
        if let minimumVoteCount = query.minimumVoteCount {
            items.append(URLQueryItem(name: "vote_count.gte", value: String(minimumVoteCount)))
        }
        components.queryItems = items

        guard let url = components.url else { throw TMDBError.invalidURL }
        let (data, _) = try await throttledData(from: url)
        if query.mediaType == "movie" {
            let response = try decodeTMDBListResponse(TMDBMovieSearchResponse.self, from: data, endpoint: url.path)
            return response.results.map {
                TMDBSearchResult(id: $0.id, mediaType: "movie", title: $0.title, name: nil, overview: $0.overview, posterPath: $0.posterPath, backdropPath: $0.backdropPath, releaseDate: $0.releaseDate, firstAirDate: nil, voteAverage: $0.voteAverage, popularity: $0.popularity, adult: $0.adult, genreIds: $0.genreIds, originalLanguage: $0.originalLanguage, originCountry: $0.originCountry)
            }
        }
        let response = try decodeTMDBListResponse(TMDBTVSearchResponse.self, from: data, endpoint: url.path)
        return response.results.map {
            TMDBSearchResult(id: $0.id, mediaType: "tv", title: nil, name: $0.name, overview: $0.overview, posterPath: $0.posterPath, backdropPath: $0.backdropPath, releaseDate: nil, firstAirDate: $0.firstAirDate, voteAverage: $0.voteAverage, popularity: $0.popularity, adult: $0.adult, genreIds: $0.genreIds)
        }
    }

    func discoverByNetwork(networkId: Int, page: Int = 1) async throws -> [TMDBSearchResult] {
        let urlString = "\(baseURL)/discover/tv?api_key=\(apiKey)&language=\(currentLanguage)&page=\(page)&with_networks=\(networkId)&sort_by=popularity.desc&include_adult=false"
        guard let url = URL(string: urlString) else { throw TMDBError.invalidURL }
        let (data, _) = try await throttledData(from: url)
        let response = try decodeTMDBListResponse(TMDBTVSearchResponse.self, from: data, endpoint: url.path)
        return response.results.map {
            TMDBSearchResult(id: $0.id, mediaType: "tv", title: nil, name: $0.name, overview: $0.overview, posterPath: $0.posterPath, backdropPath: $0.backdropPath, releaseDate: nil, firstAirDate: $0.firstAirDate, voteAverage: $0.voteAverage, popularity: $0.popularity, adult: $0.adult, genreIds: $0.genreIds)
        }
    }

    func discoverByCompany(companyId: Int, mediaType: String = "movie", page: Int = 1) async throws -> [TMDBSearchResult] {
        let urlString = "\(baseURL)/discover/\(mediaType)?api_key=\(apiKey)&language=\(currentLanguage)&page=\(page)&with_companies=\(companyId)&sort_by=popularity.desc&include_adult=false"
        guard let url = URL(string: urlString) else { throw TMDBError.invalidURL }
        let (data, _) = try await throttledData(from: url)
        if mediaType == "movie" {
            let response = try decodeTMDBListResponse(TMDBMovieSearchResponse.self, from: data, endpoint: url.path)
            return response.results.map {
                TMDBSearchResult(id: $0.id, mediaType: "movie", title: $0.title, name: nil, overview: $0.overview, posterPath: $0.posterPath, backdropPath: $0.backdropPath, releaseDate: $0.releaseDate, firstAirDate: nil, voteAverage: $0.voteAverage, popularity: $0.popularity, adult: $0.adult, genreIds: $0.genreIds)
            }
        } else {
            let response = try decodeTMDBListResponse(TMDBTVSearchResponse.self, from: data, endpoint: url.path)
            return response.results.map {
                TMDBSearchResult(id: $0.id, mediaType: "tv", title: nil, name: $0.name, overview: $0.overview, posterPath: $0.posterPath, backdropPath: $0.backdropPath, releaseDate: nil, firstAirDate: $0.firstAirDate, voteAverage: $0.voteAverage, popularity: $0.popularity, adult: $0.adult, genreIds: $0.genreIds)
            }
        }
    }

    func getMovieImages(id: Int, preferredLanguage: String? = nil) async throws -> TMDBImagesResponse {
        let langCode = (preferredLanguage ?? currentLanguage).components(separatedBy: "-").first ?? "en"
        let cacheKey = "movieImages_\(id)_\(langCode)"
        if let cached: TMDBImagesResponse = detailCache.get(key: cacheKey), cached.id == id {
            return cached
        }

        let urlString = "\(baseURL)/movie/\(id)/images?api_key=\(apiKey)&include_image_language=\(langCode),en,ja,es,fr,de,it,pt,ko,zh,ru,null"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let decodedResponse = try JSONDecoder().decode(TMDBImagesResponse.self, from: data)
            guard decodedResponse.id == id else { throw TMDBError.decodingError }
            detailCache.set(key: cacheKey, value: decodedResponse)
            return decodedResponse
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    func getTVShowImages(id: Int, preferredLanguage: String? = nil) async throws -> TMDBImagesResponse {
        let langCode = (preferredLanguage ?? currentLanguage).components(separatedBy: "-").first ?? "en"
        let cacheKey = "tvImages_\(id)_\(langCode)"
        if let cached: TMDBImagesResponse = detailCache.get(key: cacheKey), cached.id == id {
            return cached
        }

        let urlString = "\(baseURL)/tv/\(id)/images?api_key=\(apiKey)&include_image_language=\(langCode),en,ja,es,fr,de,it,pt,ko,zh,ru,null"

        guard let url = URL(string: urlString) else {
            throw TMDBError.invalidURL
        }

        do {
            let (data, _) = try await throttledData(from: url)
            let response = try JSONDecoder().decode(TMDBImagesResponse.self, from: data)
            guard response.id == id else { throw TMDBError.decodingError }
            detailCache.set(key: cacheKey, value: response)
            return response
        } catch {
            throw TMDBError.wrapping(error)
        }
    }

    private func loadVideos(endpoint: String, cacheKey: String) async throws -> [TMDBVideo] {
        if let cached: [TMDBVideo] = detailCache.get(key: cacheKey) {
            return cached
        }

        func fetch(language: String) async throws -> [TMDBVideo] {
            guard var components = URLComponents(string: "\(baseURL)\(endpoint)") else {
                throw TMDBError.invalidURL
            }
            components.queryItems = [
                URLQueryItem(name: "api_key", value: apiKey),
                URLQueryItem(name: "language", value: language)
            ]
            guard let url = components.url else { throw TMDBError.invalidURL }
            let (data, _) = try await throttledData(from: url)
            return try JSONDecoder().decode(TMDBVideosResponse.self, from: data).results
        }

        func sortVideos(_ videos: [TMDBVideo]) -> [TMDBVideo] {
            videos.sorted { lhs, rhs in
                if (lhs.official ?? false) != (rhs.official ?? false) {
                    return (lhs.official ?? false) && !(rhs.official ?? false)
                }
                if lhs.type.lowercased() != rhs.type.lowercased() {
                    return lhs.type.lowercased() == "trailer"
                }
                return (lhs.publishedAt ?? "") > (rhs.publishedAt ?? "")
            }
        }

        do {
            try Task.checkCancellation()
            let primary: [TMDBVideo]
            do {
                primary = try await fetch(language: currentLanguage)
            } catch {
                if Task.isCancelled { throw CancellationError() }
                guard currentLanguage.caseInsensitiveCompare("en-US") != .orderedSame else { throw error }
                // A localized endpoint can fail independently of the English
                // video catalogue. Keep the trailer section useful in that case.
                let fallback = try await fetch(language: "en-US")
                let sortedFallback = sortVideos(fallback)
                try Task.checkCancellation()
                detailCache.set(key: cacheKey, value: sortedFallback)
                return sortedFallback
            }

            try Task.checkCancellation()
            var combined = primary
            // TMDB video records are localized. If the selected UI language has
            // no playable trailer, fall back to the original English trailer
            // rather than presenting an empty section.
            if currentLanguage.caseInsensitiveCompare("en-US") != .orderedSame,
               !primary.contains(where: { $0.isTrailerLike && $0.playbackURL != nil }) {
                let fallback = (try? await fetch(language: "en-US")) ?? []
                try Task.checkCancellation()
                var seen = Set(primary.map { "\($0.site.lowercased()):\($0.key)" })
                for video in fallback {
                    let identity = "\(video.site.lowercased()):\(video.key)"
                    if seen.insert(identity).inserted {
                        combined.append(video)
                    }
                }
            }

            let sorted = sortVideos(combined)
            try Task.checkCancellation()
            detailCache.set(key: cacheKey, value: sorted)
            return sorted
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw TMDBError.wrapping(error)
        }
    }

    func getMovieVideos(id: Int) async throws -> [TMDBVideo] {
        try await loadVideos(
            endpoint: "/movie/\(id)/videos",
            cacheKey: "movieVideos_\(id)_\(currentLanguage)"
        )
    }

    func getTVShowVideos(id: Int) async throws -> [TMDBVideo] {
        try await loadVideos(
            endpoint: "/tv/\(id)/videos",
            cacheKey: "tvVideos_\(id)_\(currentLanguage)"
        )
    }

    /// TVMaze is a secondary poster source for TV series when TMDB has no usable poster.
    /// It is looked up by the IMDb ID returned by TMDB, never by a fuzzy title search.
    func getTVMazePosterURL(imdbID: String) async -> String? {
        let normalizedID = imdbID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedID.range(of: #"^tt[0-9]{7,10}$"#, options: .regularExpression) != nil else { return nil }
        let cacheKey = "tvmaze-poster-\(normalizedID)"
        if let cached: String = detailCache.get(key: cacheKey) {
            return cached == "-" ? nil : cached
        }
        guard var components = URLComponents(string: "https://api.tvmaze.com/lookup/shows") else { return nil }
        components.queryItems = [URLQueryItem(name: "imdb", value: normalizedID)]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (lookupData, lookupResponse) = try await URLSession.shared.boundedData(for: request, maximumResponseBytes: 512 * 1024)
            guard let lookupHTTP = lookupResponse as? HTTPURLResponse else {
                detailCache.set(key: cacheKey, value: "-")
                return nil
            }
            var showData = lookupData
            if let finalURL = lookupResponse.url,
               finalURL.host?.lowercased() == "www.tvmaze.com",
               finalURL.pathComponents.count >= 3,
               finalURL.pathComponents[1] == "shows",
               let showID = Int(finalURL.pathComponents[2]), showID > 0 {
                // TVmaze's documented lookup endpoint redirects to the public
                // show page. Resolve that ID through the JSON show endpoint.
                guard let showAPIURL = URL(string: "https://api.tvmaze.com/shows/\(showID)") else { return nil }
                var showRequest = URLRequest(url: showAPIURL)
                showRequest.timeoutInterval = 8
                showRequest.setValue("application/json", forHTTPHeaderField: "Accept")
                let (resolvedData, resolvedResponse) = try await URLSession.shared.boundedData(for: showRequest, maximumResponseBytes: 512 * 1024)
                guard let resolvedHTTP = resolvedResponse as? HTTPURLResponse, resolvedHTTP.statusCode == 200 else {
                    detailCache.set(key: cacheKey, value: "-")
                    return nil
                }
                showData = resolvedData
            } else if lookupHTTP.statusCode != 200 {
                detailCache.set(key: cacheKey, value: "-")
                return nil
            }
            let decoded = try JSONDecoder().decode(TVMazeShowLookupResponse.self, from: showData)
            let candidate = decoded.image?.original ?? decoded.image?.medium
            guard let candidate, let imageURL = URL(string: candidate),
                  imageURL.scheme?.lowercased() == "https",
                  imageURL.host?.lowercased() == "static.tvmaze.com",
                  imageURL.user == nil, imageURL.password == nil else {
                detailCache.set(key: cacheKey, value: "-")
                return nil
            }
            let result = imageURL.absoluteString
            detailCache.set(key: cacheKey, value: result)
            return result
        } catch {
            detailCache.set(key: cacheKey, value: "-")
            return nil
        }
    }

    func getBestLogo(from images: TMDBImagesResponse, preferredLanguage: String? = nil) -> TMDBImage? {
        guard let logos = images.logos, !logos.isEmpty else { return nil }

        // Only use logos that match the app's supported title languages.
        // Never silently select a Japanese or other unrelated-language logo.
        let eligible = logos.filter { logo in
            guard let language = logo.iso6391?.lowercased(), !language.isEmpty else { return true }
            return language == "en" || language == "es"
        }
        guard !eligible.isEmpty else { return nil }

        func languageRank(_ logo: TMDBImage) -> Int {
            switch logo.iso6391?.lowercased() {
            case "en": return 0
            case "es": return 1
            default: return 2
            }
        }
        return eligible.sorted { lhs, rhs in
            let lhsRank = languageRank(lhs)
            let rhsRank = languageRank(rhs)
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            let lhsPixels = lhs.width * lhs.height
            let rhsPixels = rhs.width * rhs.height
            if lhsPixels != rhsPixels { return lhsPixels > rhsPixels }
            return lhs.filePath < rhs.filePath
        }.first
    }

    static let minimumAlternatePosterScore = 2.0
    static let tmdbThumbnailBaseURL = "https://image.tmdb.org/t/p/w92"
    private static let maximumAlternatePosterTwinDistance = 36.0
    private static let minimumAlternatePosterTwinSeparation = 20.0
    private static let alternatePosterComparisonLimit = 12
    private static let alternatePosterReferenceLimit = 2
    private static let alternatePosterExpandedReferenceLimit = 5
    private static let rejectedTVAlternatePosterPaths: [Int: Set<String>] = [
        95: ["/zVmPnmhMFNWCBrLvNXSlFiIrwRW.jpg"],
        83862: ["/3yYAyxIQCE8eV1jw6hLiTeCB92U.jpg"],
        62715: ["/md0U2ITC3BDVcYSKXUSkHg9ZBJ1.jpg", "/jSG9OoATDZNFHAayuwOCygpmzsc.jpg"],
        21734: ["/7YIJzhKwqIatbR42vDkU8OojzHq.jpg"],
        67676: ["/2tAZmisXFdSYHYWgqHRWnKNComm.jpg"],
        270603: ["/jptWKaW8gGzPIOxkanDVjO71kG9.jpg"],
        42253: ["/1XhOf4uSp2UJOIYh0ghIMPiKI06.jpg"],
        158236: ["/xfXSM4vrpMFBRpgEM2cR75M9tdb.jpg"],
        128798: ["/uVYHDkghxVrFPNUMwTWMDe9LDls.jpg"],
        76121: ["/745u2NpzUG9p4TBPoLCkvJ84KOE.jpg", "/ngleTiRHbziuNzclcRK0Mxaqluo.jpg", "/ctYRyZWuNCNQj2Syso0GSLZWXpk.jpg"],
        42729: ["/qGbaGhgOZaUme14FdicOPRPLepg.jpg"]
    ]
    private static let reviewedMoviePosterReferencePaths: [Int: [String]] = [
        17606: ["/bnhsPAzUgUBJGr8RwQZz1TcdC2y.jpg"],
        71883: ["/oUaOE0weIPznuIkMx8JA4Z6GwIC.jpg"],
        783675: ["/o0ExOXseKYNfeg84VXCXVTL62CV.jpg"],
        925943: ["/3K2c5U4BqPWfar2AYV5WedZPleY.jpg"]
    ]
    private static let reviewedTVPosterReferencePaths: [Int: [String]] = [
        4167: ["/coPJGBQovvmqoPiCG6v0jKzVBtI.jpg"],
        21731: ["/23TgMVNUZyfG12Uv1uAv7lgnLJW.jpg"],
        42557: ["/eg4DJTA5BiKEjZa6lmWjMEPMW8j.jpg"],
        42253: ["/zzalompeC1sWeYtTCbna2jyd8RD.jpg"],
        43865: ["/xAtfYepYIpgwQCm4FXoFZvmlTYb.jpg"],
        62564: ["/sipyfZS6uikJCkRCMgfAgwzH6eD.jpg"],
        42729: ["/A5mZIXro0OxuUbkfD9tCmHBr25e.jpg"],
        29310: ["/hp4vnjMOKNDixYwdcCwwE6bPspT.jpg"],
        34809: ["/bYQL4BuehTHIjlspIp5n6539bAI.jpg"],
        69500: ["/fe12Bo1Od7ou1t5tsvt648Cbus6.jpg"],
        83121: ["/j0aK3z9PfveAvJGn8jioi6qZIzI.jpg"]
    ]
    private static let reviewedTVPosterIdentitySHA256: [Int: [String: String]] = [
        13375: ["/wRqyBOBTc4bayPrsT6phlqn8yI1.jpg": "6305068c4c7141354fb90d48f78bafcca08f3d6bb33c78c56fa8ef0b9534fe23"],
        36581: ["/m2MwjhUs1DEWYrrFAkyVPD7buKw.jpg": "d03f3fa5201d6d2faec3cba76dec2ddcccc3e3f81dd4b2aa275f69c0a36f9729"],
        43865: ["/lmGw2SZsE84SChT9cxOkQXiYeKS.jpg": "41c55e4c665e0deb1cc6a284966092837dc6639411beb30141885f3940b62bc4"],
        46798: ["/7YPaU3G2E5sO9GqqGyo8xR8cBmh.jpg": "921bdb839eb8783d8c47dfce44f41d1a0b782f1c5ecf961cdb71c413a54bb417"],
        62715: ["/cQ3MXMOkWfj9m3t00nhqPuFWw1j.jpg": "554daab1504a0d1a2d20119b736b47b0dadc0771e03344c79a307c9cc7aedfa0"],
        66931: ["/1BwmbQWQa7ftborM3GR5If8WZF8.jpg": "69248732d2a1d1e3a6bf400f7939264d5a5a3ef4d48aaa91ac5a9d8049dab379"]
    ]
    private static let alternatePosterFingerprintWidth = 24
    private static let alternatePosterFingerprintHeight = 36
    private static let alternatePosterComparedRowFraction = 0.55
    private static let maximumAlternatePosterThumbnailBytes = 512 * 1024
    private static let maximumAlternatePosterSourceDimension: Int64 = 4_096
    private static let maximumAlternatePosterSourcePixels: Int64 = 8_000_000
    private static let alternatePosterHTTPClient = SkyStreamPinnedHTTPClient()
    private static let posterFingerprintCache = TMDBPosterFingerprintCache()

    static func isAlternatePosterTMDBFilePath(_ path: String) -> Bool {
        guard path.first == "/" else { return false }
        let name = path.dropFirst()
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        return name.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 95
        }
    }

    func bestAlternatePoster(
        from images: TMDBImagesResponse,
        excluding posterPaths: [String?],
        matching primaryPosterPath: String?,
        mediaType: TMDBAlternatePosterMediaType? = nil
    ) async -> TMDBImage? {
        await resolveAlternatePoster(from: images, excluding: posterPaths, matching: primaryPosterPath, mediaType: mediaType).poster
    }

    func resolveAlternatePoster(
        from images: TMDBImagesResponse,
        excluding posterPaths: [String?],
        matching primaryPosterPath: String?,
        mediaType: TMDBAlternatePosterMediaType? = nil
    ) async -> TMDBAlternatePosterResolution {
        let id = images.id
        let fingerprints = TMDBPosterInvocationFingerprintCache()
        return await resolveAlternatePoster(
            from: images,
            excluding: posterPaths,
            matching: primaryPosterPath,
            mediaType: mediaType,
            loadFingerprint: { await self.posterFingerprint(for: $0, invocation: fingerprints) },
            containsText: { await self.posterContainsText(for: $0, id: id, mediaType: mediaType) },
            loadReferenceDistance: { await self.posterReferenceDistance($0, $1, invocation: fingerprints) },
            hasReviewedIdentity: { await self.posterHasReviewedIdentity(for: $0, id: id, mediaType: mediaType, invocation: fingerprints) }
        )
    }

    func bestAlternatePoster(
        from images: TMDBImagesResponse,
        excluding posterPaths: [String?],
        matching primaryPosterPath: String?,
        mediaType: TMDBAlternatePosterMediaType? = nil,
        loadFingerprint: @Sendable @escaping (String) async -> [UInt8]?,
        containsText: @Sendable (String) async -> Bool?,
        loadReferenceDistance: (@Sendable (String, String) async -> Double?)? = nil,
        hasReviewedIdentity: (@Sendable (String) async -> Bool)? = nil
    ) async -> TMDBImage? {
        await resolveAlternatePoster(
            from: images, excluding: posterPaths, matching: primaryPosterPath,
            mediaType: mediaType,
            loadFingerprint: loadFingerprint, containsText: containsText,
            loadReferenceDistance: loadReferenceDistance,
            hasReviewedIdentity: hasReviewedIdentity
        ).poster
    }

    func resolveAlternatePoster(
        from images: TMDBImagesResponse,
        excluding posterPaths: [String?],
        matching primaryPosterPath: String?,
        mediaType: TMDBAlternatePosterMediaType? = nil,
        loadFingerprint: @Sendable @escaping (String) async -> [UInt8]?,
        containsText: @Sendable (String) async -> Bool?,
        loadReferenceDistance: (@Sendable (String, String) async -> Double?)? = nil,
        hasReviewedIdentity: (@Sendable (String) async -> Bool)? = nil
    ) async -> TMDBAlternatePosterResolution {
        let rejected = mediaType == .tv ? Self.rejectedTVAlternatePosterPaths[images.id] ?? [] : []
        let eligibleImages = TMDBImagesResponse(
            id: images.id,
            backdrops: images.backdrops,
            logos: images.logos,
            posters: images.posters?.filter { !rejected.contains($0.filePath) }
        )
        let primaryPosterPath = primaryPosterPath.flatMap { rejected.contains($0) ? nil : $0 }
        let reviewedReferences = Set(Self.reviewedPosterReferencePaths(id: images.id, mediaType: mediaType))
        let candidateImages = TMDBImagesResponse(
            id: images.id,
            backdrops: eligibleImages.backdrops,
            logos: eligibleImages.logos,
            posters: eligibleImages.posters?.filter { !reviewedReferences.contains($0.filePath) }
        )
        let compared = alternatePosterComparisonPool(from: candidateImages, excluding: posterPaths + [primaryPosterPath])
        guard !Task.isCancelled else { return .unavailable }
        guard !compared.isEmpty else { return .unmatched }
        let fingerprintPaths = (primaryPosterPath.map { [$0] } ?? []) + compared.map(\.filePath)
        var fingerprints: [String: [UInt8]] = [:]
        await withTaskGroup(of: (String, [UInt8]?).self) { group in
            var seen: Set<String> = []
            for path in fingerprintPaths where seen.insert(path).inserted {
                group.addTask { (path, await loadFingerprint(path)) }
            }
            for await (path, fingerprint) in group {
                if let fingerprint { fingerprints[path] = fingerprint }
            }
        }
        guard !Task.isCancelled else { return .unavailable }
        let loadedFingerprints = fingerprints
        let primaryFingerprint = primaryPosterPath.flatMap { loadedFingerprints[$0] }
        let references = alternatePosterReferences(from: eligibleImages, primary: primaryPosterPath, mediaType: mediaType)
        var measurements: [(index: Int, grayscale: Double?, referenceDistance: Double?, incomplete: Bool)] = []
        var candidateFingerprints: [Int: [UInt8]] = [:]
        var reviewedIdentityIndexes: Set<Int> = []
        await withTaskGroup(of: (Int, Double?, Double?, Bool, [UInt8]?, Bool).self) { group in
            for (index, poster) in compared.enumerated() {
                group.addTask {
                    guard !Task.isCancelled else { return (index, nil, nil, true, nil, false) }
                    guard let fingerprint = loadedFingerprints[poster.filePath] else { return (index, nil, nil, true, nil, false) }
                    let reviewedIdentity = await hasReviewedIdentity?(poster.filePath) ?? false
                    let grayscale: Double?
                    if let primaryFingerprint {
                        grayscale = Self.fingerprintDistance(primaryFingerprint, fingerprint)
                    } else {
                        grayscale = nil
                    }
                    var referenceDistance: Double?
                    var incomplete = primaryPosterPath != nil && grayscale == nil
                    if let loadReferenceDistance {
                        for reference in references {
                            guard !Task.isCancelled else { return (index, grayscale, nil, true, fingerprint, false) }
                            guard reference != poster.filePath else { continue }
                            if let distance = await loadReferenceDistance(reference, poster.filePath),
                               distance.isFinite, distance >= 0 {
                                referenceDistance = min(referenceDistance ?? distance, distance)
                            } else {
                                incomplete = true
                            }
                        }
                    }
                    return (index, grayscale, referenceDistance, incomplete, fingerprint, reviewedIdentity)
                }
            }
            for await (index, grayscale, referenceDistance, incomplete, fingerprint, reviewedIdentity) in group {
                measurements.append((index, grayscale, referenceDistance, incomplete))
                if let fingerprint { candidateFingerprints[index] = fingerprint }
                if reviewedIdentity { reviewedIdentityIndexes.insert(index) }
            }
        }
        let sortedGrayscale = measurements.compactMap(\.grayscale).sorted()
        let hasSeparatedGrayscaleTwin = sortedGrayscale.first.map { closest in
            closest <= Self.maximumAlternatePosterTwinDistance
                && (sortedGrayscale.count == 1 || sortedGrayscale[1] - closest >= Self.minimumAlternatePosterTwinSeparation)
        } ?? false
        var expandedCorroborationIndexes: Set<Int>?
        func isCorroborated(_ measurement: (index: Int, grayscale: Double?, referenceDistance: Double?, incomplete: Bool)) -> Bool {
            if reviewedIdentityIndexes.contains(measurement.index) { return true }
            if let referenceDistance = measurement.referenceDistance {
                if let expandedCorroborationIndexes, !expandedCorroborationIndexes.contains(measurement.index) { return false }
                return referenceDistance <= Self.maximumAlternatePosterTwinDistance
            }
            guard loadReferenceDistance == nil, let distance = measurement.grayscale else { return false }
            return distance <= Self.maximumAlternatePosterTwinDistance
        }
        var checkedText: [String: Bool] = [:]
        func checkedContainsText(_ path: String) async -> Bool? {
            guard !Task.isCancelled else { return nil }
            if let cached = checkedText[path] { return cached }
            guard let value = await containsText(path), !Task.isCancelled else { return nil }
            checkedText[path] = value
            return value
        }
        func selectMeasuredPoster() async -> TMDBAlternatePosterResolution {
            measurements.sort { lhs, rhs in
                Self.alternatePosterOrderingPrecedes(
                    (lhs.index, lhs.grayscale, lhs.referenceDistance, isCorroborated(lhs)),
                    (rhs.index, rhs.grayscale, rhs.referenceDistance, isCorroborated(rhs)),
                    separatedGrayscaleTwin: hasSeparatedGrayscaleTwin
                )
            }
            var unavailableEvidence = false
            for measurement in measurements {
                guard !Task.isCancelled else { return .unavailable }
                let candidate = compared[measurement.index]
                let endorsed = (candidate.voteCount ?? 0) > 0 && (candidate.voteAverage ?? 0) >= Self.minimumAlternatePosterScore
                let trusted = endorsed
                if trusted, (candidate.voteCount ?? 0) < 3, measurement.incomplete, !isCorroborated(measurement) {
                    unavailableEvidence = true
                    continue
                }
                guard trusted || isCorroborated(measurement) else {
                    if measurement.incomplete || (measurement.referenceDistance == nil && (loadReferenceDistance != nil || measurement.grayscale == nil)) {
                        unavailableEvidence = true
                    }
                    continue
                }
                if !endorsed, (candidate.voteCount ?? 0) > 0 {
                    guard let distance = measurement.referenceDistance ?? measurement.grayscale else {
                        unavailableEvidence = true
                        continue
                    }
                    var closestFallback: Double?
                    for fallback in measurements where (compared[fallback.index].voteCount ?? 0) == 0 {
                        guard let fallbackDistance = fallback.referenceDistance ?? fallback.grayscale else {
                            return .unavailable
                        }
                        if fallbackDistance - distance < Self.minimumAlternatePosterTwinSeparation {
                            guard let hasText = await checkedContainsText(compared[fallback.index].filePath) else { return .unavailable }
                            if hasText { continue }
                        }
                        closestFallback = min(closestFallback ?? fallbackDistance, fallbackDistance)
                    }
                    if let closestFallback, closestFallback - distance < Self.minimumAlternatePosterTwinSeparation { continue }
                }
                guard let hasText = await checkedContainsText(candidate.filePath), !Task.isCancelled else { return .unavailable }
                if !hasText { return .selected(candidate) }
            }
            return unavailableEvidence ? .unavailable : .unmatched
        }
        let initial = await selectMeasuredPoster()
        if case .selected = initial { return initial }
        guard initial.isComplete, !Task.isCancelled, let loadReferenceDistance else { return initial }
        let expandedReferences = alternatePosterReferences(
            from: eligibleImages,
            primary: primaryPosterPath,
            mediaType: mediaType,
            limit: Self.alternatePosterExpandedReferenceLimit
        )
        let existingReferences = Set(references)
        let additionalReferences = expandedReferences.filter { !existingReferences.contains($0) }
        guard !additionalReferences.isEmpty else { return initial }
        let initialMeasurements = measurements
        expandedCorroborationIndexes = Set(initialMeasurements.filter(isCorroborated).map(\.index))
        let availableFingerprints = candidateFingerprints
        await withTaskGroup(of: (Int, Double?, Double?, Bool, Int).self) { group in
            for measurement in initialMeasurements {
                group.addTask {
                    guard availableFingerprints[measurement.index] != nil else {
                        return (measurement.index, measurement.grayscale, measurement.referenceDistance, measurement.incomplete, 0)
                    }
                    let candidate = compared[measurement.index].filePath
                    var distance = measurement.referenceDistance
                    var incomplete = measurement.incomplete
                    var matches = 0
                    for reference in additionalReferences where reference != candidate {
                        guard !Task.isCancelled else { return (measurement.index, measurement.grayscale, distance, true, matches) }
                        if let value = await loadReferenceDistance(reference, candidate), value.isFinite, value >= 0 {
                            distance = min(distance ?? value, value)
                            if value <= Self.maximumAlternatePosterTwinDistance { matches += 1 }
                        } else {
                            incomplete = true
                        }
                    }
                    return (measurement.index, measurement.grayscale, distance, incomplete, matches)
                }
            }
            measurements.removeAll(keepingCapacity: true)
            for await (index, grayscale, referenceDistance, incomplete, matches) in group {
                measurements.append((index, grayscale, referenceDistance, incomplete))
                if matches >= 2 { expandedCorroborationIndexes?.insert(index) }
            }
        }
        return await selectMeasuredPoster()
    }

    static func alternatePosterOrderingPrecedes(
        _ lhs: (index: Int, grayscale: Double?, referenceDistance: Double?, corroborated: Bool),
        _ rhs: (index: Int, grayscale: Double?, referenceDistance: Double?, corroborated: Bool),
        separatedGrayscaleTwin: Bool
    ) -> Bool {
        if lhs.corroborated != rhs.corroborated { return lhs.corroborated }
        if lhs.corroborated {
            let left = lhs.referenceDistance ?? .infinity
            let right = rhs.referenceDistance ?? .infinity
            if left != right { return left < right }
            if separatedGrayscaleTwin, lhs.grayscale != rhs.grayscale {
                return (lhs.grayscale ?? .infinity) < (rhs.grayscale ?? .infinity)
            }
        }
        return lhs.index < rhs.index
    }

    private func alternatePosterComparisonPool(from images: TMDBImagesResponse, excluding paths: [String?]) -> [TMDBImage] {
        let candidates = alternatePosterCandidates(from: images, excluding: paths)
        let endorsed = rankedAlternatePosters(from: images, excluding: paths).filter { ($0.voteCount ?? 0) > 0 }
        let unrated = candidates.filter { ($0.voteCount ?? 0) == 0 }.sorted { lhs, rhs in
            let left = Double(lhs.width) * Double(lhs.height)
            let right = Double(rhs.width) * Double(rhs.height)
            if left != right { return left > right }
            return lhs.filePath < rhs.filePath
        }
        let lowRated = candidates.enumerated().filter {
            ($0.element.voteCount ?? 0) > 0 && ($0.element.voteAverage ?? 0) < Self.minimumAlternatePosterScore
        }.sorted { lhs, rhs in
            let leftAverage = lhs.element.voteAverage ?? 0
            let rightAverage = rhs.element.voteAverage ?? 0
            if leftAverage != rightAverage { return leftAverage > rightAverage }
            let left = Double(lhs.element.width) * Double(lhs.element.height)
            let right = Double(rhs.element.width) * Double(rhs.element.height)
            if left != right { return left > right }
            return lhs.offset < rhs.offset
        }.map(\.element)
        let remaining = max(0, Self.alternatePosterComparisonLimit - endorsed.count)
        let reservedLowRated = min(3, remaining, lowRated.count)
        let unratedLimit = max(0, remaining - reservedLowRated)
        var selectedUnrated = Array(unrated.prefix(unratedLimit))
        if let earliest = candidates.first(where: { ($0.voteCount ?? 0) == 0 }),
           !selectedUnrated.contains(where: { $0.filePath == earliest.filePath }) {
            if reservedLowRated >= 2 {
                selectedUnrated.append(earliest)
            } else if lowRated.isEmpty, selectedUnrated.count >= 2 {
                selectedUnrated.removeLast()
                selectedUnrated.append(earliest)
            }
        }
        let preferred = endorsed + selectedUnrated
        return Array((preferred + lowRated).prefix(Self.alternatePosterComparisonLimit))
    }

    private static func reviewedPosterReferencePaths(id: Int, mediaType: TMDBAlternatePosterMediaType?) -> [String] {
        switch mediaType {
        case .movie: return reviewedMoviePosterReferencePaths[id] ?? []
        case .tv: return reviewedTVPosterReferencePaths[id] ?? []
        case nil: return []
        }
    }

    private func alternatePosterReferences(
        from images: TMDBImagesResponse,
        primary: String?,
        mediaType: TMDBAlternatePosterMediaType? = nil,
        limit: Int = TMDBService.alternatePosterReferenceLimit
    ) -> [String] {
        let localized = (images.posters ?? []).filter {
            Self.isAlternatePosterTMDBFilePath($0.filePath)
                && $0.filePath != primary && $0.iso6391 != nil && $0.width >= 500 && $0.height >= 750
                && (0.6...0.75).contains($0.aspectRatio) && ($0.voteCount ?? 0) >= 2
                && ($0.voteAverage ?? 0) >= Self.minimumAlternatePosterScore
        }.sorted { lhs, rhs in
            let left = lhs.voteAverage ?? 0
            let right = rhs.voteAverage ?? 0
            if left != right { return left > right }
            if lhs.voteCount != rhs.voteCount { return (lhs.voteCount ?? 0) > (rhs.voteCount ?? 0) }
            return lhs.filePath < rhs.filePath
        }
        var references = primary.map { [$0] } ?? []
        var seen = Set(references)
        var added = 0
        for path in Self.reviewedPosterReferencePaths(id: images.id, mediaType: mediaType) {
            guard (images.posters ?? []).contains(where: {
                $0.filePath == path && $0.width >= 500 && $0.height >= 750 && (0.6...0.75).contains($0.aspectRatio)
            }), seen.insert(path).inserted else { continue }
            references.append(path)
            added += 1
            if added == limit { return references }
        }
        for poster in localized where seen.insert(poster.filePath).inserted {
            references.append(poster.filePath)
            added += 1
            if added == limit { break }
        }
        return references
    }

    private func posterFingerprint(for filePath: String, invocation: TMDBPosterInvocationFingerprintCache? = nil) async -> [UInt8]? {
        guard !Task.isCancelled else { return nil }
        let value = await posterVisualFingerprint(for: filePath, invocation: invocation)
        return Task.isCancelled ? nil : value?.grayscale
    }

    private func posterVisualFingerprint(for filePath: String, invocation: TMDBPosterInvocationFingerprintCache? = nil) async -> TMDBPosterVisualFingerprint? {
        if let invocation {
            return await invocation.value(for: filePath) { await self.posterVisualFingerprint(for: filePath) }
        }
        return await Self.posterFingerprintCache.visualFingerprint(for: filePath) {
            guard let data = await self.posterThumbnailData(
                for: filePath,
                baseURL: Self.tmdbThumbnailBaseURL
            ) else { return nil }
            return await Task.detached(priority: .utility) {
                Self.alternatePosterVisualFingerprint(in: data)
            }.value
        }
    }

    private func posterReferenceDistance(_ reference: String, _ candidate: String, invocation: TMDBPosterInvocationFingerprintCache? = nil) async -> Double? {
        guard !Task.isCancelled else { return nil }
        async let referenceValue = posterVisualFingerprint(for: reference, invocation: invocation)
        async let candidateValue = posterVisualFingerprint(for: candidate, invocation: invocation)
        guard let referenceFingerprint = await referenceValue,
              let candidateFingerprint = await candidateValue,
              !Task.isCancelled else { return nil }
        return Self.alternatePosterReferenceDistance(referenceFingerprint, candidateFingerprint)
    }

    static func isReviewedPosterIdentitySHA256(_ sha256: String?, filePath: String, id: Int, mediaType: TMDBAlternatePosterMediaType?) -> Bool {
        guard mediaType == .tv, let sha256,
              let expected = reviewedTVPosterIdentitySHA256[id]?[filePath] else { return false }
        return sha256 == expected
    }

    private func posterHasReviewedIdentity(for filePath: String, id: Int, mediaType: TMDBAlternatePosterMediaType?, invocation: TMDBPosterInvocationFingerprintCache) async -> Bool {
        guard !Task.isCancelled, mediaType == .tv,
              Self.reviewedTVPosterIdentitySHA256[id]?[filePath] != nil else { return false }
        let value = await posterVisualFingerprint(for: filePath, invocation: invocation)
        guard !Task.isCancelled else { return false }
        return Self.isReviewedPosterIdentitySHA256(value?.sourceSHA256, filePath: filePath, id: id, mediaType: mediaType)
    }

    static func alternatePosterReferenceDistance(
        _ reference: TMDBPosterVisualFingerprint,
        _ candidate: TMDBPosterVisualFingerprint
    ) -> Double? {
        guard var closest = fingerprintDistance(reference.grayscale, candidate.grayscale) else { return nil }
        for fingerprint in reference.aligned {
            if let distance = fingerprintDistance(fingerprint, candidate.grayscale) {
                closest = min(closest, distance)
            }
        }
        for fingerprint in candidate.aligned {
            if let distance = fingerprintDistance(reference.grayscale, fingerprint) {
                closest = min(closest, distance)
            }
        }
        return closest
    }

    static func isReviewedTextFreePosterThumbnail(_ data: Data, filePath: String, id: Int?, mediaType: TMDBAlternatePosterMediaType?) -> Bool {
        isReviewedTextFreePosterThumbnailSHA256(
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
            filePath: filePath, id: id, mediaType: mediaType
        )
    }

    static func isReviewedTextFreePosterThumbnailSHA256(_ sha256: String, filePath: String, id: Int?, mediaType: TMDBAlternatePosterMediaType?) -> Bool {
        guard mediaType == .tv, id == 29310,
              filePath == "/6DInU0gIRWhsTQgCA9sBmUugGOv.jpg" else { return false }
        return sha256 == "307b037bfc0544ee350fb4182d6639d1e0a40175885387bb67690819a7fc8f9a"
    }

    private func posterContainsText(for filePath: String, id: Int? = nil, mediaType: TMDBAlternatePosterMediaType? = nil) async -> Bool? {
        guard !Task.isCancelled else { return nil }
        let reviewed = mediaType == .tv && id == 29310 && filePath == "/6DInU0gIRWhsTQgCA9sBmUugGOv.jpg"
        let cacheKey = reviewed ? "\(filePath):tv:29310:307b037bfc0544ee350fb4182d6639d1e0a40175885387bb67690819a7fc8f9a" : filePath
        let value = await Self.posterFingerprintCache.textPresence(for: cacheKey) {
            guard let data = await self.posterThumbnailData(
                for: filePath,
                baseURL: "https://image.tmdb.org/t/p/w342"
            ) else { return nil }
            if reviewed, Self.isReviewedTextFreePosterThumbnail(data, filePath: filePath, id: id, mediaType: mediaType) { return false }
            return await Task.detached(priority: .utility) {
                Self.alternatePosterContainsText(in: data)
            }.value
        }
        return Task.isCancelled ? nil : value
    }

    private func posterThumbnailData(for filePath: String, baseURL: String) async -> Data? {
        guard !Task.isCancelled, Self.isAlternatePosterTMDBFilePath(filePath),
              let url = URL(string: "\(baseURL)\(filePath)") else { return nil }
        guard let fetched = try? await Self.alternatePosterHTTPClient.fetch(
            url.absoluteString,
            purpose: .icon,
            allowsCookies: false,
            maximumRedirects: 4,
            maximumResponseBytes: Self.maximumAlternatePosterThumbnailBytes,
            timeout: 10
        ),
              (200...299).contains(fetched.response.statusCode),
              !fetched.data.isEmpty,
              !fetched.wasTruncated,
              let contentType = fetched.response.value(forHTTPHeaderField: "Content-Type")?
                .lowercased()
                .split(separator: ";", maxSplits: 1)
                .first,
              contentType.hasPrefix("image/"),
              fetched.data.count <= Self.maximumAlternatePosterThumbnailBytes else {
            return nil
        }
        return fetched.data
    }

    static func alternatePosterContainsText(in data: Data) -> Bool? {
        guard let image = posterThumbnail(from: data, maximumPixelSize: 512) else { return nil }
        let fast = VNRecognizeTextRequest()
        fast.recognitionLevel = .fast
        fast.usesLanguageCorrection = false
        fast.minimumTextHeight = 0.015
        do {
            let fastSupported = try fast.supportedRecognitionLanguages()
            fast.recognitionLanguages = ["en-US", "fr-FR", "de-DE", "it-IT", "es-ES", "pt-BR"].filter(fastSupported.contains)
            guard !fast.recognitionLanguages.isEmpty else { return nil }
            try VNImageRequestHandler(cgImage: image).perform([fast])
            guard let fastObservations = fast.results else { return nil }
            if fastObservations.contains(where: { significantAlternatePosterText($0, minimumConfidence: 0.9) }) {
                return true
            }
            let accurate = VNRecognizeTextRequest()
            accurate.recognitionLevel = .accurate
            accurate.usesLanguageCorrection = false
            accurate.minimumTextHeight = 0.015
            let supported = try accurate.supportedRecognitionLanguages()
            accurate.recognitionLanguages = ["en-US", "ja-JP", "zh-Hans", "zh-Hant", "ko-KR", "ru-RU", "ar-SA", "fr-FR", "de-DE", "it-IT", "es-ES", "pt-BR"].filter(supported.contains)
            guard !accurate.recognitionLanguages.isEmpty else { return nil }
            if #available(iOS 16.0, tvOS 16.0, macOS 13.0, *) {
                accurate.automaticallyDetectsLanguage = true
            }
            try VNImageRequestHandler(cgImage: image).perform([accurate])
            guard let observations = accurate.results else { return nil }
            return observations.contains { significantAlternatePosterText($0, minimumConfidence: 0.3) }
        } catch {
            return nil
        }
    }

    private static func significantAlternatePosterText(_ observation: VNRecognizedTextObservation, minimumConfidence: Float) -> Bool {
        guard let candidate = observation.topCandidates(1).first else { return false }
        return significantAlternatePosterText(candidate.string, confidence: candidate.confidence, box: observation.boundingBox, minimumConfidence: minimumConfidence)
    }

    static func significantAlternatePosterText(_ text: String, confidence: Float, box: CGRect, minimumConfidence: Float) -> Bool {
        guard confidence >= minimumConfidence,
              let glyphs = alternatePosterTextGlyphs(text) else { return false }
        if glyphs.count == 1 {
            let ideographic = glyphs.unicodeScalars.contains { scalar in
                (0x3400...0x9FFF).contains(scalar.value) || (0xF900...0xFAFF).contains(scalar.value)
            }
            let confidenceFloor: Float = ideographic ? 0.3 : 0.7
            return confidence >= max(minimumConfidence, confidenceFloor)
                && box.height >= 0.07 && box.width >= 0.08 && box.width * box.height >= 0.01
        }
        if glyphs.count == 2 {
            return box.height >= 0.045 && box.width >= 0.08 && box.width * box.height >= 0.004
        }
        let horizontal = box.height >= 0.025 && box.width >= 0.1 && box.width * box.height >= 0.003
        let vertical = box.height >= 0.12 && box.width >= 0.025 && box.height >= box.width * 2.5
        return horizontal || vertical
    }

    static func alternatePosterTextGlyphs(_ text: String) -> String? {
        let punctuation = Set("-–—'’!:;.,?()[]{}*/「」『』。、・")
        let compact = text.filter { !$0.isWhitespace && !punctuation.contains($0) }
        let glyphs = compact.filter { $0.isLetter || $0.isNumber }
        guard !compact.isEmpty, !glyphs.isEmpty,
              Double(glyphs.count) / Double(compact.count) >= 0.65 else { return nil }
        return glyphs
    }

    private static func posterThumbnail(from data: Data, maximumPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              (1...4).contains(CGImageSourceGetCount(source)),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as NSDictionary?,
              let sourceWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.int64Value,
              let sourceHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.int64Value,
              sourceWidth > 0,
              sourceHeight > 0,
              sourceWidth <= maximumAlternatePosterSourceDimension,
              sourceHeight <= maximumAlternatePosterSourceDimension,
              sourceWidth <= maximumAlternatePosterSourcePixels / sourceHeight,
              let image = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
                    kCGImageSourceShouldCacheImmediately: true
                ] as CFDictionary
              ),
              image.width >= alternatePosterFingerprintWidth,
              image.height >= alternatePosterFingerprintHeight,
              (0.55...0.85).contains(Double(image.width) / Double(image.height)) else {
            return nil
        }
        return image
    }

    static func alternatePosterVisualFingerprint(in data: Data) -> TMDBPosterVisualFingerprint? {
        guard let image = posterThumbnail(from: data, maximumPixelSize: 256),
              let grayscale = grayscaleFingerprint(from: image) else { return nil }
        return TMDBPosterVisualFingerprint(
            grayscale: grayscale, aligned: alignedGrayscaleFingerprints(from: image),
            sourceSHA256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        )
    }

    private static func grayscaleFingerprint(from image: CGImage) -> [UInt8]? {
        let croppedHeight = Int((Double(image.height) * alternatePosterComparedRowFraction).rounded())
        guard croppedHeight > 0,
              let cropped = image.cropping(
                  to: CGRect(x: 0, y: 0, width: image.width, height: croppedHeight)
              ) else {
            return nil
        }

        let width = alternatePosterFingerprintWidth
        let height = Int((Double(alternatePosterFingerprintHeight) * alternatePosterComparedRowFraction).rounded())
        guard height > 0 else { return nil }

        var buffer = [UInt8](repeating: 0, count: width * height)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            context.interpolationQuality = .medium
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? buffer : nil
    }

    private static func alignedGrayscaleFingerprints(from image: CGImage) -> [[UInt8]] {
        let centered = [0.0, 0.05, 0.1].flatMap { zoom in
            [0.0, 0.025, 0.05, 0.1].map { (zoom: zoom, top: $0, shift: 0.0) }
        }
        let shifted = [-0.05, 0.05].flatMap { shift in
            [0.0, 0.05, 0.1].map { (zoom: 0.1, top: $0, shift: shift) }
        }
        let width = alternatePosterFingerprintWidth
        let height = Int((Double(alternatePosterFingerprintHeight) * alternatePosterComparedRowFraction).rounded())
        return (centered + shifted).compactMap { crop in
            guard crop.zoom != 0 || crop.top != 0 || crop.shift != 0 else { return nil }
            let rect = CGRect(
                x: (Double(image.width) * (crop.zoom / 2 + crop.shift)).rounded(),
                y: (Double(image.height) * crop.top).rounded(),
                width: (Double(image.width) * (1 - crop.zoom)).rounded(),
                height: (Double(image.height) * alternatePosterComparedRowFraction * (1 - crop.zoom)).rounded()
            )
            guard let cropped = image.cropping(to: rect) else { return nil }
            var buffer = [UInt8](repeating: 0, count: width * height)
            let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress,
                      let context = CGContext(
                          data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
                      ) else { return false }
                context.interpolationQuality = .medium
                context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            return drawn ? buffer : nil
        }
    }

    private static func fingerprintDistance(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double? {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return nil }
        var total = 0
        for index in lhs.indices {
            total += abs(Int(lhs[index]) - Int(rhs[index]))
        }
        return Double(total) / Double(lhs.count)
    }

    func getBestAlternatePoster(
        from images: TMDBImagesResponse,
        excluding posterPaths: [String?]
    ) -> TMDBImage? {
        rankedAlternatePosters(from: images, excluding: posterPaths).first
    }

    private func alternatePosterCandidates(
        from images: TMDBImagesResponse,
        excluding posterPaths: [String?]
    ) -> [TMDBImage] {
        let excludedPaths = Set(posterPaths.compactMap { $0 })
        var seen: Set<String> = []
        return (images.posters ?? []).filter { poster in
            guard Self.isAlternatePosterTMDBFilePath(poster.filePath),
                  !excludedPaths.contains(poster.filePath),
                  poster.iso6391 == nil,
                  poster.width >= 500,
                  poster.height >= 750,
                  (0.6...0.75).contains(poster.aspectRatio) else {
                return false
            }
            return seen.insert(poster.filePath).inserted
        }
    }

    func rankedAlternatePosters(
        from images: TMDBImagesResponse,
        excluding posterPaths: [String?]
    ) -> [TMDBImage] {
        let candidates = alternatePosterCandidates(from: images, excluding: posterPaths)
        guard !candidates.isEmpty else { return [] }

        let endorsed = candidates.filter { poster in
            (poster.voteCount ?? 0) >= 1
                && (poster.voteAverage ?? 0) >= Self.minimumAlternatePosterScore
        }
        if !endorsed.isEmpty {
            return endorsed.sorted { lhs, rhs in
                let lhsAverage = lhs.voteAverage ?? 0
                let rhsAverage = rhs.voteAverage ?? 0
                if lhsAverage != rhsAverage { return lhsAverage > rhsAverage }
                let lhsVotes = lhs.voteCount ?? 0
                let rhsVotes = rhs.voteCount ?? 0
                if lhsVotes != rhsVotes { return lhsVotes > rhsVotes }
                return lhs.filePath < rhs.filePath
            }
        }

        return candidates.filter { ($0.voteCount ?? 0) == 0 }.sorted { lhs, rhs in
            let lhsPixels = Double(lhs.width) * Double(lhs.height)
            let rhsPixels = Double(rhs.width) * Double(rhs.height)
            if lhsPixels != rhsPixels { return lhsPixels > rhsPixels }
            return lhs.filePath < rhs.filePath
        }
    }

    func getMovieCredits(id: Int) async throws -> TMDBCreditsResponse {
        let cacheKey = "movieCredits_\(id)"
        if let cached: TMDBCreditsResponse = detailCache.get(key: cacheKey) {
            return cached
        }
        let urlString = "\(baseURL)/movie/\(id)/credits?api_key=\(apiKey)&language=\(currentLanguage)"
        guard let url = URL(string: urlString) else { throw TMDBError.invalidURL }
        let (data, _) = try await throttledData(from: url)
        let result = try JSONDecoder().decode(TMDBCreditsResponse.self, from: data)
        detailCache.set(key: cacheKey, value: result)
        return result
    }

    func getTVCredits(id: Int) async throws -> TMDBCreditsResponse {
        let cacheKey = "tvCredits_\(id)"
        if let cached: TMDBCreditsResponse = detailCache.get(key: cacheKey) {
            return cached
        }
        let urlString = "\(baseURL)/tv/\(id)/credits?api_key=\(apiKey)&language=\(currentLanguage)"
        guard let url = URL(string: urlString) else { throw TMDBError.invalidURL }
        let (data, _) = try await throttledData(from: url)
        let result = try JSONDecoder().decode(TMDBCreditsResponse.self, from: data)
        detailCache.set(key: cacheKey, value: result)
        return result
    }

    func getMovieRecommendations(id: Int) async throws -> [TMDBMovie] {
        let cacheKey = "movieRecs_\(id)_\(currentLanguage)"
        if let cached: [TMDBMovie] = detailCache.get(key: cacheKey) {
            return cached
        }
        let urlString = "\(baseURL)/movie/\(id)/recommendations?api_key=\(apiKey)&language=\(currentLanguage)&page=1"
        guard let url = URL(string: urlString) else { throw TMDBError.invalidURL }
        let (data, _) = try await throttledData(from: url)
        let decodedResponse = try decodeTMDBListResponse(TMDBMovieSearchResponse.self, from: data, endpoint: url.path)
        detailCache.set(key: cacheKey, value: decodedResponse.results)
        return decodedResponse.results
    }

    func getTVRecommendations(id: Int) async throws -> [TMDBTVShow] {
        let cacheKey = "tvRecs_\(id)_\(currentLanguage)"
        if let cached: [TMDBTVShow] = detailCache.get(key: cacheKey) {
            return cached
        }
        let urlString = "\(baseURL)/tv/\(id)/recommendations?api_key=\(apiKey)&language=\(currentLanguage)&page=1"
        guard let url = URL(string: urlString) else { throw TMDBError.invalidURL }
        let (data, _) = try await throttledData(from: url)
        let response = try decodeTMDBListResponse(TMDBTVSearchResponse.self, from: data, endpoint: url.path)
        detailCache.set(key: cacheKey, value: response.results)
        return response.results
    }
}

private struct TMDBKeywordSearchResponse: Decodable {
    let results: [TMDBKeyword]
}

private struct TMDBKeyword: Decodable {
    let id: Int
    let name: String
}

enum TMDBError: Error, LocalizedError {
    /// Preserve structured TMDB failures when a service method adds context.
    /// Wrapping an existing TMDBError as a generic network error hides its
    /// HTTP status and can make Home report an API rejection as connectivity.
    static func wrapping(_ error: Error) -> TMDBError {
        if let tmdbError = error as? TMDBError {
            return tmdbError
        }
        return .networkError(error)
    }

    case invalidURL
    case networkError(Error)
    case decodingError
    case missingAPIKey
    case httpError(statusCode: Int, path: String, message: String?)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid URL"
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        case .decodingError:
            return "Failed to decode response"
        case .missingAPIKey:
            return "API key is missing. Please add your TMDB API key."
        case .httpError(let statusCode, let path, let message):
            if let message, !message.isEmpty {
                return "TMDB request failed (\(statusCode)) for \(path): \(message)"
            }
            return "TMDB request failed (\(statusCode)) for \(path)"
        }
    }
}

actor TMDBRateLimiter {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let maxConcurrent: Int
    private let minIntervalNanoseconds: UInt64
    private var inFlight: Int = 0
    private var waiters: [Waiter] = []
    private var nextAllowedStart: UInt64 = 0

    init(maxConcurrent: Int, minInterval: TimeInterval) {
        self.maxConcurrent = max(1, maxConcurrent)
        self.minIntervalNanoseconds = UInt64(max(0, minInterval) * 1_000_000_000)
    }

    func execute<T>(_ operation: @Sendable () async throws -> T) async throws -> T {
        let waiterID = UUID()
        try await acquireSlot(waiterID: waiterID)
        do {
            try Task.checkCancellation()
            try await waitForStartPermission()
            try Task.checkCancellation()
        } catch {
            releaseSlot()
            throw error
        }

        defer { releaseSlot() }
        return try await operation()
    }

    func recordResponse(_ response: HTTPURLResponse) {
        guard response.statusCode == 429 else { return }
        let delay = AniListRateLimiter.boundedRetryAfter(response.value(forHTTPHeaderField: "Retry-After"))
        pause(for: delay)
    }

    func pause(for delay: TimeInterval) {
        guard delay.isFinite, delay > 0 else { return }
        let nanoseconds = AniListRateLimiter.nanoseconds(for: min(delay, 120))
        let next = DispatchTime.now().uptimeNanoseconds.addingReportingOverflow(nanoseconds)
        nextAllowedStart = max(nextAllowedStart, next.overflow ? UInt64.max : next.partialValue)
    }

    private func acquireSlot(waiterID: UUID) async throws {
        try Task.checkCancellation()
        if inFlight < maxConcurrent {
            inFlight += 1
            return
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append(Waiter(id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func waitForStartPermission() async throws {
        while true {
            try Task.checkCancellation()
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= nextAllowedStart {
                let next = now.addingReportingOverflow(minIntervalNanoseconds)
                nextAllowedStart = next.overflow ? UInt64.max : next.partialValue
                return
            }

            try await Task.sleep(nanoseconds: nextAllowedStart - now)
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func resumeNextWaiterIfPossible() {
        guard inFlight < maxConcurrent, !waiters.isEmpty else { return }
        let waiter = waiters.removeFirst()
        inFlight += 1
        waiter.continuation.resume()
    }

    private func releaseSlot() {
        if inFlight > 0 {
            inFlight -= 1
        }
        resumeNextWaiterIfPossible()
    }
}

private actor TMDBSeasonRequestCoordinator {
    private var inFlight: [String: Task<TMDBSeasonDetail, Error>] = [:]

    func value(
        for key: String,
        operation: @escaping () async throws -> TMDBSeasonDetail
    ) async throws -> TMDBSeasonDetail {
        if let existing = inFlight[key] {
            return try await existing.value
        }
        let task = Task { try await operation() }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        return try await task.value
    }
}

final class TMDBDetailCache: @unchecked Sendable {
    private var storage: [String: (value: Any, timestamp: Date)] = [:]
    private var accessOrder: [String] = []
    private let lock = NSLock()
    private let ttl: TimeInterval = 300
    private let maximumEntryCount = 128

    func get<T>(key: String) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = storage[key] else {
            return nil
        }
        guard Date().timeIntervalSince(entry.timestamp) < ttl else {
            remove(key)
            return nil
        }
        guard let value = entry.value as? T else { return nil }
        touch(key)
        return value
    }

    func set(key: String, value: Any) {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = (value: value, timestamp: Date())
        touch(key)
        evictIfNeeded()
    }

    private func touch(_ key: String) {
        accessOrder.removeAll { $0 == key }
        accessOrder.append(key)
    }

    private func remove(_ key: String) {
        storage[key] = nil
        accessOrder.removeAll { $0 == key }
    }

    private func evictIfNeeded() {
        let cutoff = Date().addingTimeInterval(-ttl)
        let expiredKeys = storage.compactMap { entry in
            entry.value.timestamp < cutoff ? entry.key : nil
        }
        for key in expiredKeys {
            storage[key] = nil
        }
        if !expiredKeys.isEmpty {
            let expired = Set(expiredKeys)
            accessOrder.removeAll { expired.contains($0) }
        }

        while storage.count > maximumEntryCount,
              let oldest = accessOrder.first {
            storage[oldest] = nil
            accessOrder.removeFirst()
        }
    }
}

enum RatingTitleLookup: Sendable {
    case found(TMDBSearchResult)
    case missing
    case unavailable

    var result: TMDBSearchResult? {
        guard case .found(let result) = self else { return nil }
        return result
    }
}

enum RatingTitleLookupPolicy {
    static func missingTitle(error: Error, tmdbID: Int, isMovie: Bool) -> Bool {
        guard ProgressPersistencePolicy.validPositiveIdentifier(tmdbID) else { return false }
        let expectedPath = "/3/\(isMovie ? "movie" : "tv")/\(tmdbID)"
        var currentError = error
        for depth in 0...4 {
            guard let tmdbError = currentError as? TMDBError else { return false }
            switch tmdbError {
            case .httpError(let statusCode, let path, _):
                return (statusCode == 404 || statusCode == 410) && path == expectedPath
            case .networkError(let underlyingError):
                guard depth < 4 else { return false }
                currentError = underlyingError
            default:
                return false
            }
        }
        return false
    }

    static func uniqueMatch(movie: RatingTitleLookup, show: RatingTitleLookup) -> TMDBSearchResult? {
        switch (movie, show) {
        case (.found(let result), .missing):
            return result.isMovie && ProgressPersistencePolicy.validPositiveIdentifier(result.id) ? result : nil
        case (.missing, .found(let result)):
            return result.isTVShow && ProgressPersistencePolicy.validPositiveIdentifier(result.id) ? result : nil
        default:
            return nil
        }
    }

    static func lookup(tmdbID: Int, isMovie: Bool) async -> RatingTitleLookup {
        guard ProgressPersistencePolicy.validPositiveIdentifier(tmdbID), !Task.isCancelled else { return .unavailable }
        do {
            if isMovie {
                let value = try await TMDBService.shared.getMovieDetails(id: tmdbID)
                guard value.id == tmdbID, !Task.isCancelled else { return .unavailable }
                return .found(TMDBSearchResult(
                    id: value.id, mediaType: "movie", title: value.title, name: nil, overview: value.overview,
                    posterPath: value.posterPath, backdropPath: value.backdropPath, releaseDate: value.releaseDate,
                    firstAirDate: nil, voteAverage: value.voteAverage, popularity: value.popularity,
                    adult: value.adult, genreIds: value.genres.map(\.id), originalLanguage: value.originalLanguage,
                    voteCount: value.voteCount
                ))
            }
            let value = try await TMDBService.shared.getTVShowDetails(id: tmdbID)
            guard value.id == tmdbID, !Task.isCancelled else { return .unavailable }
            return .found(TMDBSearchResult(
                id: value.id, mediaType: "tv", title: nil, name: value.name, overview: value.overview,
                posterPath: value.posterPath, backdropPath: value.backdropPath, releaseDate: nil,
                firstAirDate: value.firstAirDate, voteAverage: value.voteAverage, popularity: value.popularity,
                adult: value.adult, genreIds: value.genres.map(\.id), originalLanguage: value.originalLanguage,
                originCountry: value.originCountry, voteCount: value.voteCount
            ))
        } catch {
            guard !Task.isCancelled else { return .unavailable }
            return missingTitle(error: error, tmdbID: tmdbID, isMovie: isMovie) ? .missing : .unavailable
        }
    }
}


/// Fanart.tv provides dedicated transparent movie-logo artwork. The key is
/// injected through Build.xcconfig/Info.plist and is never persisted in app
/// preferences or logged.
actor FanartTVLogoService {
    static let shared = FanartTVLogoService()

    struct LookupResult {
        let url: String?
        let succeeded: Bool
    }

    /// Exposes whether a missing logo was a completed lookup or a transient
    /// network failure, so callers do not permanently cache failed requests.
    func lookup(imdbID: String?, tvdbID: Int?) async -> LookupResult {
        let hasValidIMDbID = imdbID?.range(
            of: #"^tt[0-9]{7,12}$"#,
            options: .regularExpression
        ) != nil
        let hasValidTVDBID = tvdbID.map { $0 > 0 } ?? false
        let url = await logoURL(imdbID: imdbID, tvdbID: tvdbID)
        let movieSucceeded = !hasValidIMDbID || attempted.contains(imdbID ?? "")
        let tvSucceeded = !hasValidTVDBID || attempted.contains("tvdb:\(tvdbID ?? 0)")
        let hasNoLookupIDs = !hasValidIMDbID && !hasValidTVDBID
        return LookupResult(
            url: url,
            succeeded: url != nil || hasNoLookupIDs || (movieSucceeded && tvSucceeded)
        )
    }

    private struct Logo: Decodable {
        let url: String
        let lang: String?
        let likes: String?
    }

    private struct MovieResponse: Decodable {
        let hdmovielogo: [Logo]?
        let movielogo: [Logo]?
    }

    private struct TVResponse: Decodable {
        let hdtvlogo: [Logo]?
        let clearlogo: [Logo]?
    }

    private var cache: [String: String] = [:]
    private var attempted = Set<String>()

    func logoURL(imdbID: String?, tvdbID: Int?) async -> String? {
        if let imdbID, let movieLogo = await logoURL(imdbID: imdbID) { return movieLogo }
        guard let tvdbID, tvdbID > 0 else { return nil }
        let cacheKey = "tvdb:\(tvdbID)"
        if attempted.contains(cacheKey) { return cache[cacheKey] }
        guard let key = Bundle.main.object(forInfoDictionaryKey: "FanartTVAPIKey") as? String,
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let url = URL(string: "https://webservice.fanart.tv/v3/tv/\(tvdbID)") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "api_key", value: key)]
        guard let requestURL = components?.url else { return nil }
        request.url = requestURL
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  http.url?.host?.lowercased() == "webservice.fanart.tv" else { return nil }
            if http.statusCode == 404 {
                attempted.insert(cacheKey)
                return nil
            }
            guard http.statusCode == 200,
                  data.count <= 2 * 1_024 * 1_024 else { return nil }
            let payload = try JSONDecoder().decode(TVResponse.self, from: data)
            let logos = (payload.hdtvlogo ?? []) + (payload.clearlogo ?? [])
            let eligibleLogos = logos.filter { logo in
                guard let language = logo.lang?.lowercased(), !language.isEmpty, language != "00" else {
                    return true
                }
                return language == "en" || language == "es"
            }
            let best = eligibleLogos.sorted { lhs, rhs in
                func rank(_ language: String?) -> Int {
                    switch language?.lowercased() {
                    case "en": return 0
                    case "es": return 1
                    default: return 2
                    }
                }
                if rank(lhs.lang) != rank(rhs.lang) { return rank(lhs.lang) < rank(rhs.lang) }
                return (Int(lhs.likes ?? "") ?? 0) > (Int(rhs.likes ?? "") ?? 0)
            }.first?.url
            if let best, let imageURL = URL(string: best),
               imageURL.scheme?.lowercased() == "https",
               imageURL.host?.lowercased() == "assets.fanart.tv" {
                cache[cacheKey] = best
            }
            attempted.insert(cacheKey)
            return cache[cacheKey]
        } catch {
            return nil
        }
    }

    func logoURL(imdbID: String?) async -> String? {
        guard let imdbID, imdbID.range(of: #"^tt[0-9]{7,12}$"#, options: .regularExpression) != nil,
              let key = Bundle.main.object(forInfoDictionaryKey: "FanartTVAPIKey") as? String,
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if attempted.contains(imdbID) { return cache[imdbID] }
        guard var components = URLComponents(string: "https://webservice.fanart.tv/v3/movies/\(imdbID)") else { return nil }
        components.queryItems = [URLQueryItem(name: "api_key", value: key)]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  let host = http.url?.host?.lowercased(),
                  host == "webservice.fanart.tv" else { return nil }
            if http.statusCode == 404 {
                attempted.insert(imdbID)
                return nil
            }
            guard http.statusCode == 200,
                  data.count <= 2 * 1_024 * 1_024 else { return nil }
            let payload = try JSONDecoder().decode(MovieResponse.self, from: data)
            let logos = (payload.hdmovielogo ?? []) + (payload.movielogo ?? [])
            let eligibleLogos = logos.filter { logo in
                guard let language = logo.lang?.lowercased(), !language.isEmpty, language != "00" else {
                    return true
                }
                return language == "en" || language == "es"
            }
            let best = eligibleLogos.sorted { lhs, rhs in
                func rank(_ language: String?) -> Int {
                    switch language?.lowercased() {
                    case "en": return 0
                    case "es": return 1
                    default: return 2
                    }
                }
                if rank(lhs.lang) != rank(rhs.lang) { return rank(lhs.lang) < rank(rhs.lang) }
                return (Int(lhs.likes ?? "") ?? 0) > (Int(rhs.likes ?? "") ?? 0)
            }.first?.url
            if let best, let imageURL = URL(string: best),
               imageURL.scheme?.lowercased() == "https",
               imageURL.host?.lowercased() == "assets.fanart.tv" {
                cache[imdbID] = best
            }
            attempted.insert(imdbID)
            return cache[imdbID]
        } catch {
            return nil
        }
    }
}


/// Read-only catalogue adapters for the two verified dub catalogues.
/// These adapters only return TMDB-backed metadata rows; they never expose
/// episode, player, iframe, or stream URLs to Eclipse.

struct VerifiedCataloguePageResult: Sendable {
    let results: [TMDBSearchResult]
    let hasMore: Bool
}

struct VerifiedCatalogueEpisodeMetadata: Sendable {
    let episodeNumber: Int
    let seasonNumber: Int?
    let title: String?
    let synopsis: String?
    let airDate: String?
}

struct VerifiedCatalogueDetailMetadata: Sendable {
    let synopsis: String?
    let posterURL: String?
    let genres: [String]
    let releaseDate: String?
    let rating: Double?
    let ageCertification: String?
    let runtimeMinutes: Int?
    let episodeCount: Int?
    let episodes: [VerifiedCatalogueEpisodeMetadata]
    let status: String?
}

struct VerifiedSoloLatinoSubtitle: Sendable, Identifiable {
    let name: String
    let language: String?
    let url: URL
    var id: String { url.absoluteString }
}

struct VerifiedSoloLatinoServer: Sendable, Identifiable {
    let language: String
    let server: String
    let url: URL
    let subtitles: [VerifiedSoloLatinoSubtitle]

    var id: String { "\(language)|\(server)|\(url.absoluteString)" }
}

struct VerifiedSoloLatinoPlaybackOption: Sendable, Identifiable {
    let language: String
    let server: String
    let url: URL
    let subtitles: [VerifiedSoloLatinoSubtitle]

    var id: String { "\(language)|\(server)|\(url.absoluteString)" }

    func makePlaybackRequest(
        title: String,
        artworkURL: URL? = nil,
        isAnime: Bool = false
    ) -> PlaybackRequest {
        let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        let tracks = subtitles.filter {
            ["https", "http"].contains($0.url.scheme?.lowercased() ?? "")
                && $0.url.host != nil
        }
        let subtitleURLs = tracks.map { $0.url.absoluteString }
        let subtitleNames = tracks.map { track in
            let language = track.language?.trimmingCharacters(in: .whitespacesAndNewlines)
            return language?.isEmpty == false ? "\(track.name) (\(language!))" : track.name
        }
        let subtitleHeaders = Dictionary(
            uniqueKeysWithValues: tracks.map { track in
                (track.url.absoluteString, [
                    "Referer": url.absoluteString,
                    "User-Agent": userAgent
                ])
            }
        )
        return PlaybackRequest(
            url: url,
            headers: ["Referer": "https://embed69.org/", "User-Agent": userAgent],
            subtitles: subtitleURLs,
            subtitleNames: subtitleNames.isEmpty ? nil : subtitleNames,
            subtitleHeadersByURL: subtitleHeaders.isEmpty ? nil : subtitleHeaders,
            title: title,
            subtitle: "\(language) · \(server)",
            artworkURL: artworkURL,
            isAnime: isAnime,
            isAnimation: isAnime
        )
    }
}

enum VerifiedSoloLatinoPlaybackError: LocalizedError {
    case invalidReference
    case sessionRequired
    case playerAPIUnavailable
    case embedUnavailable
    case verificationRequired(URL)

    var errorDescription: String? {
        switch self {
        case .invalidReference: return "The SoloLatino title or episode reference is invalid."
        case .sessionRequired: return "Refresh the SoloLatino website session and complete its verification first."
        case .playerAPIUnavailable: return "SoloLatino did not return a playable player URL."
        case .embedUnavailable: return "The SoloLatino embed server list could not be loaded."
        case .verificationRequired(let url): return "The embed provider requires browser verification at \(url.host ?? "the player site"). Open the page in Eclipse's session browser and complete the check."
        }
    }
}

actor VerifiedDubCatalogueService {
    static let shared = VerifiedDubCatalogueService()

    private struct Entry: Sendable {
        let title: String
        let year: Int?
        let detailURL: URL?
    }

    private struct CachedPage {
        let storedAt: Date
        let entries: [Entry]
    }

    private var pageCache: [String: CachedPage] = [:]
    private struct CachedDetailMetadata {
        let storedAt: Date
        let value: VerifiedCatalogueDetailMetadata
    }
    private var detailMetadataCache: [String: CachedDetailMetadata] = [:]
    private struct CachedTMDBSearch {
        let storedAt: Date
        let results: [TMDBSearchResult]
    }
    private var tmdbSearchCache: [String: CachedTMDBSearch] = [:]
    private var tmdbSearchTasks: [String: Task<[TMDBSearchResult], Never>] = [:]
    private let cacheLifetime: TimeInterval = 10 * 60

    // SoloLatino issues its player API's XSRF cookie before returning player
    // URLs. Keep a dedicated cookie-aware session so the catalogue, detail,
    // and later player requests share the same first-party session.
    private let soloLatinoSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = HTTPCookieStorage.shared
        configuration.httpShouldSetCookies = true
        configuration.httpCookieAcceptPolicy = .always
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 14
        configuration.timeoutIntervalForResource = 24
        return URLSession(configuration: configuration)
    }()

    private func prepareSoloLatinoSession(referer: URL) async -> Bool {
        guard let url = URL(string: "https://sololatino.net/sanctum/csrf-cookie") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
        request.setValue("https://sololatino.net", forHTTPHeaderField: "Origin")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        do {
            let (_, response) = try await soloLatinoSession.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<400).contains(http.statusCode) else { return false }
            let cookies = HTTPCookieStorage.shared.cookies(for: url) ?? []
            return cookies.contains { $0.name == "XSRF-TOKEN" }
        } catch {
            Logger.shared.log(
                "VerifiedDubCatalogueService: SoloLatino session bootstrap failed: \(error.localizedDescription)",
                type: "Browse"
            )
            return false
        }
    }

    private func session(for source: VerifiedCatalogSource, referer: URL) async -> URLSession {
        if source == .soloLatino {
            _ = await prepareSoloLatinoSession(referer: referer)
            return soloLatinoSession
        }
        return .shared
    }

    /// Resolves the site's own player API into its advertised language/server
    /// choices. Embed69 verification is intentionally not automated: if the
    /// response is a challenge page, the caller receives a user-actionable error.
    func resolveSoloLatinoServers(
        slug: String,
        mediaType: String,
        season: Int? = nil,
        episode: Int? = nil
    ) async throws -> [VerifiedSoloLatinoServer] {
        let cleanSlug = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSlug.isEmpty,
              cleanSlug.range(of: #"^[a-zA-Z0-9-]+$"#, options: .regularExpression) != nil else {
            throw VerifiedSoloLatinoPlaybackError.invalidReference
        }
        let isMovie = mediaType.lowercased() == "movie"
        let pageString: String
        if isMovie {
            pageString = "https://sololatino.net/pelicula/\(cleanSlug)"
        } else {
            guard let season, let episode, season > 0, episode > 0 else {
                throw VerifiedSoloLatinoPlaybackError.invalidReference
            }
            pageString = "https://sololatino.net/serie/\(cleanSlug)/temporada-\(season)/episodio-\(episode)"
        }
        guard let pageURL = URL(string: pageString),
              await prepareSoloLatinoSession(referer: pageURL) else {
            throw VerifiedSoloLatinoPlaybackError.sessionRequired
        }

        let pageHTML = try await soloLatinoHTML(at: pageURL, referer: URL(string: "https://sololatino.net/")!)
        let tokenPattern = #"data-lang-group=["']([^"']+)["'][\s\S]*?data-player-token=["']([^"']+)["'][^>]*>\s*([^<]*?)\s*</button>"#
        let tokens = Self.captureGroups(tokenPattern, in: pageHTML, group: 0)
        var playerTokens: [(String, String)] = []
        for group in pageHTML.components(separatedBy: "data-lang-group=\"").dropFirst() {
            guard let langEnd = group.firstIndex(of: "\"") else { continue }
            let language = String(group[..<langEnd])
            let pattern = #"data-player-token=["']([^"']+)["'][^>]*>\s*([^<]*?)\s*</button>"#
            for token in Self.captureGroups(pattern, in: group, group: 1) {
                playerTokens.append((language, token))
            }
        }
        guard !playerTokens.isEmpty else { throw VerifiedSoloLatinoPlaybackError.playerAPIUnavailable }

        var embedURL: URL?
        for (_, token) in playerTokens {
            guard let apiURL = URL(string: "https://sololatino.net/api/player-url") else { continue }
            var request = URLRequest(url: apiURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 15
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(pageURL.absoluteString, forHTTPHeaderField: "Referer")
            request.setValue("https://sololatino.net", forHTTPHeaderField: "Origin")
            request.setValue(
                "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                forHTTPHeaderField: "User-Agent"
            )
            if let xsrf = (HTTPCookieStorage.shared.cookies(for: pageURL) ?? []).first(where: { $0.name == "XSRF-TOKEN" })?.value.removingPercentEncoding {
                request.setValue(xsrf, forHTTPHeaderField: "X-XSRF-TOKEN")
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: ["t": token])
            do {
                let (data, response) = try await soloLatinoSession.data(for: request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rawURL = object["url"] as? String,
                      let candidate = URL(string: rawURL),
                      candidate.scheme == "https",
                      candidate.host?.lowercased() == "embed69.org" else { continue }
                embedURL = candidate
                break
            } catch {
                continue
            }
        }
        guard let embedURL,
              let id = Self.firstCapture(#"/f/(tt[0-9]+(?:-[0-9]+x[0-9]+)?)"#, in: embedURL.path) else {
            throw VerifiedSoloLatinoPlaybackError.playerAPIUnavailable
        }

        let embedPage = URL(string: "https://embed69.org/f/\(id)")!
        let embedHTML: String
        do {
            embedHTML = try await soloLatinoHTML(at: embedPage, referer: URL(string: "https://sololatino.net/")!)
        } catch {
            throw VerifiedSoloLatinoPlaybackError.embedUnavailable
        }
        if embedHTML.contains("id=\"anubis_challenge\"")
            || embedHTML.localizedCaseInsensitiveContains("anubis") {
            throw VerifiedSoloLatinoPlaybackError.verificationRequired(embedPage)
        }
        guard let dataLink = Self.firstCapture(#"(?s)let\s+dataLink\s*=\s*(\[.+?\]);"#, in: embedHTML),
              let challenge = Self.firstCapture(#"LINK_CHALLENGE\s*=\s*'([^']*)'"#, in: embedHTML),
              let salt = Self.firstCapture(#"LINK_SALT\s*=\s*'([^']*)'"#, in: embedHTML),
              let jsonData = dataLink.data(using: .utf8),
              let languages = try JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]] else {
            throw VerifiedSoloLatinoPlaybackError.embedUnavailable
        }
        let key = Data(SHA256.hash(data: Data((challenge + salt).utf8)))
        var servers: [VerifiedSoloLatinoServer] = []
        for languageEntry in languages {
            let language = (languageEntry["video_language"] as? String ?? "SUB").uppercased()
            let embeds = languageEntry["sortedEmbeds"] as? [[String: Any]] ?? []
            for embed in embeds {
                let serverName = embed["servername"] as? String ?? ""
                guard serverName.lowercased() != "download",
                      let encrypted = embed["link"] as? String,
                      let decoded = Data(base64Encoded: encrypted),
                      decoded.count > 16 else { continue }
                let iv = decoded.prefix(16)
                let ciphertext = decoded.dropFirst(16)
                guard let plaintext = Self.decryptSoloLatinoLink(
                    ciphertext: Data(ciphertext),
                    key: key,
                    iv: Data(iv)
                ), let raw = String(data: plaintext, encoding: .utf8)?
                    .replacingOccurrences(of: "`", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                    let url = URL(string: raw),
                    url.scheme == "https",
                    let host = url.host?.lowercased(),
                    !host.isEmpty else { continue }
                let subtitles = await scrapeSoloLatinoSubtitles(from: url, referer: embedPage)
                servers.append(VerifiedSoloLatinoServer(
                    language: language,
                    server: serverName,
                    url: url,
                    subtitles: subtitles
                ))
            }
        }
        var seen = Set<String>()
        return servers.filter { seen.insert($0.url.absoluteString).inserted }
    }

    /// Resolves a catalogue title to its first-party SoloLatino detail slug,
    /// then returns playable requests with subtitle tracks attached.
    func soloLatinoPlaybackRequests(
        title: String,
        mediaType: String,
        season: Int? = nil,
        episode: Int? = nil,
        artworkURL: URL? = nil,
        isAnime: Bool = false
    ) async throws -> [PlaybackRequest] {
        let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedTitle.isEmpty else {
            throw VerifiedSoloLatinoPlaybackError.invalidReference
        }
        let searchURL = URLComponents(string: "https://sololatino.net/buscar")!
        var components = searchURL
        components.queryItems = [
            URLQueryItem(name: "q", value: cleanedTitle),
            URLQueryItem(name: "page", value: "1")
        ]
        guard let url = components.url,
              let entries = await fetchEntries(url: url, source: .soloLatino),
              let entry = entries.first(where: {
                  Self.normalizedTitle($0.title) == Self.normalizedTitle(cleanedTitle)
              }) ?? entries.first(where: {
                  let candidate = Self.normalizedTitle($0.title)
                  let requested = Self.normalizedTitle(cleanedTitle)
                  return candidate.contains(requested) || requested.contains(candidate)
              }),
              let detailURL = entry.detailURL,
              Self.isAllowedCatalogueDetailURL(detailURL, source: .soloLatino) else {
            throw VerifiedSoloLatinoPlaybackError.invalidReference
        }
        let path = detailURL.pathComponents
        let expectedRoute = mediaType.lowercased() == "movie" ? "pelicula" : "serie"
        guard let routeIndex = path.firstIndex(of: expectedRoute),
              path.indices.contains(routeIndex + 1) else {
            throw VerifiedSoloLatinoPlaybackError.invalidReference
        }
        let slug = path[routeIndex + 1]
        guard slug.range(of: #"^[a-zA-Z0-9-]+$"#, options: .regularExpression) != nil else {
            throw VerifiedSoloLatinoPlaybackError.invalidReference
        }
        return try await soloLatinoPlaybackRequests(
            slug: slug,
            mediaType: mediaType,
            title: cleanedTitle,
            season: season,
            episode: episode,
            artworkURL: artworkURL,
            isAnime: isAnime
        )
    }

    /// Converts the verified server list into ordinary Eclipse playback requests.
    /// Subtitle URLs and their request headers are carried through the existing
    /// PlaybackRequest pipeline, so the player's Subtitles menu can display them.
    func soloLatinoPlaybackOptions(
        slug: String,
        mediaType: String,
        season: Int? = nil,
        episode: Int? = nil
    ) async throws -> [VerifiedSoloLatinoPlaybackOption] {
        let servers = try await resolveSoloLatinoServers(
            slug: slug,
            mediaType: mediaType,
            season: season,
            episode: episode
        )
        return servers.map {
            VerifiedSoloLatinoPlaybackOption(
                language: $0.language,
                server: $0.server,
                url: $0.url,
                subtitles: $0.subtitles
            )
        }
    }

    /// Resolves a catalogue title to its first-party SoloLatino detail slug.
    func soloLatinoPlaybackOptions(
        title: String,
        mediaType: String,
        season: Int? = nil,
        episode: Int? = nil
    ) async throws -> [VerifiedSoloLatinoPlaybackOption] {
        let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedTitle.isEmpty else {
            throw VerifiedSoloLatinoPlaybackError.invalidReference
        }
        var components = URLComponents(string: "https://sololatino.net/buscar")!
        components.queryItems = [
            URLQueryItem(name: "q", value: cleanedTitle),
            URLQueryItem(name: "page", value: "1")
        ]
        guard let url = components.url,
              let entries = await fetchEntries(url: url, source: .soloLatino),
              let entry = entries.first(where: {
                  Self.normalizedTitle($0.title) == Self.normalizedTitle(cleanedTitle)
              }) ?? entries.first(where: {
                  let candidate = Self.normalizedTitle($0.title)
                  let requested = Self.normalizedTitle(cleanedTitle)
                  return candidate.contains(requested) || requested.contains(candidate)
              }),
              let detailURL = entry.detailURL,
              Self.isAllowedCatalogueDetailURL(detailURL, source: .soloLatino) else {
            throw VerifiedSoloLatinoPlaybackError.invalidReference
        }
        let path = detailURL.pathComponents
        let expectedRoute = mediaType.lowercased() == "movie" ? "pelicula" : "serie"
        guard let routeIndex = path.firstIndex(of: expectedRoute),
              path.indices.contains(routeIndex + 1) else {
            throw VerifiedSoloLatinoPlaybackError.invalidReference
        }
        let slug = path[routeIndex + 1]
        guard slug.range(of: #"^[a-zA-Z0-9-]+$"#, options: .regularExpression) != nil else {
            throw VerifiedSoloLatinoPlaybackError.invalidReference
        }
        return try await soloLatinoPlaybackOptions(
            slug: slug,
            mediaType: mediaType,
            season: season,
            episode: episode
        )
    }

    private func scrapeSoloLatinoSubtitles(from playerURL: URL, referer: URL) async -> [VerifiedSoloLatinoSubtitle] {
        do {
            let html = try await soloLatinoHTML(at: playerURL, referer: referer)
            let trackPattern = #"(?is)<track\b([^>]+)>"#
            var tracks: [VerifiedSoloLatinoSubtitle] = []
            for match in Self.captureGroups(trackPattern, in: html, group: 1) {
                guard let rawURL = Self.firstCapture(#"(?i)(?:src|href)\s*=\s*["']([^"']+)["']"#, in: match),
                      let url = URL(string: Self.decodeHTML(rawURL), relativeTo: playerURL)?.absoluteURL,
                      ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                      let host = url.host?.lowercased(),
                      !host.isEmpty else { continue }
                let language = Self.firstCapture(#"(?i)\bsrclang\s*=\s*["']([^"']+)["']"#, in: match)
                let label = Self.firstCapture(#"(?i)\blabel\s*=\s*["']([^"']+)["']"#, in: match)
                    ?? language?.uppercased()
                    ?? "Subtitle"
                tracks.append(VerifiedSoloLatinoSubtitle(name: label, language: language, url: url))
            }
            if let manifestURL = Self.firstCapture(#"(?i)(https?://[^"'\s]+\.m3u8(?:\?[^"'\s]*)?)"#, in: html)
                    .flatMap(URL.init(string:)) {
                var request = URLRequest(url: manifestURL)
                request.setValue(playerURL.absoluteString, forHTTPHeaderField: "Referer")
                request.setValue("application/vnd.apple.mpegurl,*/*", forHTTPHeaderField: "Accept")
                let (data, response) = try await soloLatinoSession.data(for: request)
                if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                   data.count <= 2_000_000, let manifest = String(data: data, encoding: .utf8) {
                    for line in manifest.components(separatedBy: .newlines) where line.hasPrefix("#EXT-X-MEDIA:") && line.localizedCaseInsensitiveContains("TYPE=SUBTITLES") {
                        guard let rawURI = Self.firstCapture(#"URI=["']([^"']+)["']"#, in: line),
                              let url = URL(string: rawURI, relativeTo: manifestURL)?.absoluteURL else { continue }
                        let language = Self.firstCapture(#"LANGUAGE=["']([^"']+)["']"#, in: line)
                        let name = Self.firstCapture(#"NAME=["']([^"']+)["']"#, in: line) ?? language ?? "Subtitle"
                        tracks.append(VerifiedSoloLatinoSubtitle(name: name, language: language, url: url))
                    }
                }
            }
            var seen = Set<String>()
            return tracks.filter { seen.insert($0.url.absoluteString).inserted }
        } catch {
            return []
        }
    }

    private func soloLatinoHTML(at url: URL, referer: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("text/html,application/xhtml+xml,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        let (data, response) = try await soloLatinoSession.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<400).contains(http.statusCode),
              data.count <= 3_000_000,
              let html = String(data: data, encoding: .utf8) else {
            throw VerifiedSoloLatinoPlaybackError.embedUnavailable
        }
        return html
    }

    private static func decryptSoloLatinoLink(ciphertext: Data, key: Data, iv: Data) -> Data? {
        guard key.count == kCCKeySizeAES256, iv.count == kCCBlockSizeAES128 else { return nil }
        var output = Data(count: ciphertext.count + kCCBlockSizeAES128)
        var moved = 0
        let status = output.withUnsafeMutableBytes { outputBytes in
            ciphertext.withUnsafeBytes { inputBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress,
                            key.count,
                            ivBytes.baseAddress,
                            inputBytes.baseAddress,
                            ciphertext.count,
                            outputBytes.baseAddress,
                            output.count,
                            &moved
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        output.count = moved
        return output
    }

    private static func soloLatinoSearchURL(
        query: String?,
        mediaType: String,
        isAnime: Bool,
        page: Int,
        years: [Int],
        genreNames: [String],
        sort: String
    ) -> URL? {
        let cleanedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearch = cleanedQuery?.isEmpty == false
        let route: String
        if isSearch {
            route = "https://sololatino.net/buscar"
        } else if isAnime {
            route = "https://sololatino.net/animes"
        } else if mediaType == "movie" {
            route = "https://sololatino.net/peliculas"
        } else {
            route = "https://sololatino.net/series"
        }

        // SoloLatino's live search form uses "orden"; category pages use
        // "sort". These endpoints accept different values for the same order.
        let searchOrder: String
        switch sort {
        case "rank": searchOrder = "nota"
        case "title": searchOrder = "az"
        case "popularity": searchOrder = "popularidad"
        case "oldest": searchOrder = "año-asc"
        case "newest": searchOrder = "año-desc"
        default: searchOrder = "recientes"
        }

        let categoryOrder: String?
        switch sort {
        case "rank": categoryOrder = "rating"
        case "title": categoryOrder = "az"
        case "popularity": categoryOrder = "popular"
        case "oldest": categoryOrder = "año-asc"
        case "newest": categoryOrder = "año-desc"
        default: categoryOrder = nil
        }

        var items = [URLQueryItem(name: "page", value: String(max(1, page)))]
        if isSearch {
            items.append(URLQueryItem(name: "orden", value: searchOrder))
            if let cleanedQuery, !cleanedQuery.isEmpty {
                items.append(URLQueryItem(name: "q", value: cleanedQuery))
            }
        } else {
            if let categoryOrder {
                items.append(URLQueryItem(name: "sort", value: categoryOrder))
            }
            if years.count == 1, let year = years.first {
                items.append(URLQueryItem(name: "año", value: String(year)))
            }
            if genreNames.count == 1,
               let genre = genreNames.first.flatMap({ Self.soloLatinoGenreSlug(for: $0) }) {
                items.append(URLQueryItem(name: "genero", value: genre))
            }
        }

        var components = URLComponents(string: route)
        components?.queryItems = items
        return components?.url
    }

    func fetchSoloLatinoPage(
        mediaType: String,
        isAnime: Bool = false,
        page: Int,
        query: String? = nil,
        years: [Int] = [],
        genreNames: [String] = [],
        minimumRating: Double = 0,
        sort: String = "newest",
        tmdbService: TMDBService
    ) async -> VerifiedCataloguePageResult {
        var entries: [Entry] = []
        var usedSiteSearch = false

        if let query, !query.isEmpty {
            // SoloLatino's search route indexes the site's own localized title
            // cards. Start with the exact query, then expand only when that
            // search returns no cards: TMDB's English and Spanish indexes can
            // supply alternate display/original titles for the same work.
            var searchQueries = [query]
            if let url = Self.soloLatinoSearchURL(
                query: query,
                mediaType: mediaType,
                isAnime: isAnime,
                page: page,
                years: years,
                genreNames: genreNames,
                sort: sort
            ), let directEntries = await fetchEntries(url: url, source: .soloLatino) {
                entries.append(contentsOf: directEntries)
            }

            if entries.isEmpty {
                async let englishMatches = try? await tmdbService.searchMulti(
                    query: query,
                    languageOverride: "en-US",
                    maxPages: 1
                )
                async let spanishMatches = try? await tmdbService.searchMulti(
                    query: query,
                    languageOverride: "es-MX",
                    maxPages: 1
                )
                let englishResults = await englishMatches ?? []
                let spanishResults = await spanishMatches ?? []
                let aliases = englishResults + spanishResults
                for candidate in aliases.prefix(4) {
                    for title in [candidate.displayTitle, candidate.originalName ?? ""] {
                        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty { searchQueries.append(cleaned) }
                    }
                }

                var seenQueries = Set([Self.normalizedTitle(query)])
                let aliasQueries = Array(searchQueries.filter {
                    let key = Self.normalizedTitle($0)
                    return !key.isEmpty && seenQueries.insert(key).inserted
                }.prefix(6))
                let aliasResults = await withTaskGroup(of: [Entry].self) { group in
                    for searchQuery in aliasQueries {
                        group.addTask {
                            guard let url = Self.soloLatinoSearchURL(
                                query: searchQuery,
                                mediaType: mediaType,
                                isAnime: isAnime,
                                page: page,
                                years: years,
                                genreNames: genreNames,
                                sort: sort
                            ) else { return [] }
                            return await self.fetchEntries(url: url, source: .soloLatino) ?? []
                        }
                    }
                    var collected: [[Entry]] = []
                    for await result in group {
                        collected.append(result)
                    }
                    return collected
                }
                entries.append(contentsOf: aliasResults.flatMap { $0 })
            }
            usedSiteSearch = !entries.isEmpty
        } else {
            // Use SoloLatino's unified catalogue endpoint for Browse too.
            // Its public GET form supports type, genre, year, ordering and
            // page filters; Eclipse reapplies its TMDB-based rating and other
            // stricter filters after title identity resolution.
            if let url = Self.soloLatinoSearchURL(
                query: nil,
                mediaType: mediaType,
                isAnime: isAnime,
                page: page,
                years: years,
                genreNames: genreNames,
                sort: sort
            ), let pageEntries = await fetchEntries(url: url, source: .soloLatino) {
                entries.append(contentsOf: pageEntries)
            }
        }

        let queryKey = query.map(Self.normalizedTitle).flatMap { $0.isEmpty ? nil : $0 }
        var seenEntries = Set<String>()
        entries = entries.filter { entry in
            if let queryKey, !usedSiteSearch,
               !Self.normalizedTitle(entry.title).contains(queryKey) { return false }
            // Missing card years are checked against the resolved TMDB date
            // in Browse instead of discarding otherwise valid catalogue rows.
            return seenEntries.insert("\(Self.normalizedTitle(entry.title))|\(entry.year ?? 0)").inserted
        }

        entries = Self.sortEntries(entries, sort: sort)
        let sourceHadEntries = !entries.isEmpty
        let entriesToResolve = entries
        if isAnime {
            // The Anime catalogue includes both series and feature films.
            // Resolve both TMDB media types so anime movies are not silently
            // dropped by the TV-only mapping path.
            async let series = resolve(entriesToResolve, mediaType: "tv", source: .soloLatino, tmdbService: tmdbService)
            async let movies = resolve(entriesToResolve, mediaType: "movie", source: .soloLatino, tmdbService: tmdbService)
            let resolved = Self.sortResolvedCatalogueResults(
                (await (series + movies)).map { $0.withAnimeHint(true) },
                sort: sort
            )
            return VerifiedCataloguePageResult(
                results: await attachAnimeIdentitySeedsIfNeeded(resolved),
                hasMore: sourceHadEntries
            )
        }
        let resolved = await resolve(entries, mediaType: mediaType, source: .soloLatino, tmdbService: tmdbService)
        return VerifiedCataloguePageResult(
            results: Self.sortResolvedCatalogueResults(resolved, sort: sort),
            hasMore: sourceHadEntries
        )
    }

    func fetchSoloLatino(
        mediaType: String,
        isAnime: Bool = false,
        page: Int,
        query: String? = nil,
        years: [Int] = [],
        genreNames: [String] = [],
        minimumRating: Double = 0,
        sort: String = "newest",
        tmdbService: TMDBService
    ) async -> [TMDBSearchResult] {
        (await fetchSoloLatinoPage(
            mediaType: mediaType,
            isAnime: isAnime,
            page: page,
            query: query,
            years: years,
            genreNames: genreNames,
            minimumRating: minimumRating,
            sort: sort,
            tmdbService: tmdbService
        )).results
    }

    func fetchAnikotoEnglishAnimePage(
        page: Int,
        query: String? = nil,
        years: [Int] = [],
        genreNames: [String] = [],
        sort: String = "newest",
        tmdbService: TMDBService
    ) async -> VerifiedCataloguePageResult {
        // Anikoto's public filter supports multi-value language/year/genre
        // controls. Dub is English; Eclipse repeats all filters after mapping.
        var items: [URLQueryItem] = [
            URLQueryItem(name: "keyword", value: query ?? ""),
            URLQueryItem(name: "language[]", value: "dub"),
            URLQueryItem(name: "page", value: String(max(1, page)))
        ]
        for year in years {
            items.append(URLQueryItem(name: "year[]", value: String(year)))
        }
        for genre in genreNames {
            if let slug = Self.anikotoGenreSlug(for: genre) {
                items.append(URLQueryItem(name: "genre[]", value: slug))
            }
        }
        let defaults = ProfileSettingsStore.active
        if defaults.bool(forKey: "catalogHideBelowPG13Anime") {
            for rating in ["pg_13", "r", "r+", "rx"] {
                items.append(URLQueryItem(name: "rating[]", value: rating))
            }
        } else if defaults.bool(forKey: "catalogHideAllAgesAnime") {
            for rating in ["pg", "pg_13", "r", "r+", "rx"] {
                items.append(URLQueryItem(name: "rating[]", value: rating))
            }
        }
        let sortValue: String
        switch sort {
        case "rank": sortValue = "score"
        case "title": sortValue = "name-az"
        case "popularity": sortValue = "most-viewed"
        // "Latest Updated" is site activity, not the title's release date.
        // Use the site's dedicated Release Date ordering for newest as well.
        case "oldest", "newest": sortValue = "release-date"
        default: sortValue = "release-date"
        }
        items.append(URLQueryItem(name: "sort", value: sortValue))
        var components = URLComponents(string: "https://anikoto.cz/filter")
        components?.queryItems = items

        var entries: [Entry] = []
        if let url = components?.url,
           let filteredEntries = await fetchEntries(url: url, source: .aniKoto) {
            entries = filteredEntries
        }

        // If the filtered endpoint is unavailable, the public latest-updated
        // catalogue remains a safe fallback because parseAnikoto accepts only
        // cards carrying an explicit Dub badge.
        if entries.isEmpty {
            let pagesToFetch: [Int]
            if query?.isEmpty == false {
                pagesToFetch = Array(1...5)
            } else if !years.isEmpty {
                let firstPage = (max(1, page) - 1) * 5 + 1
                pagesToFetch = Array(firstPage...(firstPage + 4))
            } else {
                pagesToFetch = [max(1, page)]
            }
            for requestedPage in pagesToFetch {
                var fallback = URLComponents(string: "https://anikoto.cz/latest-updated")
                fallback?.queryItems = [URLQueryItem(name: "page", value: String(requestedPage))]
                guard let fallbackURL = fallback?.url else { continue }
                if let pageEntries = await fetchEntries(url: fallbackURL, source: .aniKoto) {
                    entries.append(contentsOf: pageEntries)
                }
            }
        }

        let queryKey = query.map(Self.normalizedTitle).flatMap { $0.isEmpty ? nil : $0 }
        var seenEntries = Set<String>()
        entries = entries.filter { entry in
            if let queryKey,
               !Self.normalizedTitle(entry.title).contains(queryKey) { return false }
            return seenEntries.insert("\(Self.normalizedTitle(entry.title))|\(entry.year ?? 0)").inserted
        }

        entries = Self.sortEntries(entries, sort: sort)
        let sourceHadEntries = !entries.isEmpty
        let entriesToResolve = entries
        async let series = resolve(entriesToResolve, mediaType: "tv", source: .aniKoto, tmdbService: tmdbService)
        async let movies = resolve(entriesToResolve, mediaType: "movie", source: .aniKoto, tmdbService: tmdbService)
        let resolved = Self.sortResolvedCatalogueResults(
            (await (series + movies)).map { $0.withAnimeHint(true) },
            sort: sort
        )
        return VerifiedCataloguePageResult(
            results: await attachAnimeIdentitySeedsIfNeeded(resolved),
            hasMore: sourceHadEntries
        )
    }

    func fetchAnikotoEnglishAnime(
        page: Int,
        query: String? = nil,
        years: [Int] = [],
        genreNames: [String] = [],
        sort: String = "newest",
        tmdbService: TMDBService
    ) async -> [TMDBSearchResult] {
        (await fetchAnikotoEnglishAnimePage(
            page: page,
            query: query,
            sort: sort,
            tmdbService: tmdbService
        )).results
    }

    private static func sortEntries(_ entries: [Entry], sort: String) -> [Entry] {
        guard sort == "newest" || sort == "oldest" else { return entries }
        return entries.enumerated().sorted { lhs, rhs in
            switch (lhs.element.year, rhs.element.year) {
            case let (left?, right?) where left != right:
                return sort == "newest" ? left > right : left < right
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    private static func sortResolvedCatalogueResults(
        _ results: [TMDBSearchResult],
        sort: String
    ) -> [TMDBSearchResult] {
        guard sort == "newest" || sort == "oldest" else { return results }
        return results.enumerated().sorted { lhs, rhs in
            let leftDate = lhs.element.displayDate
            let rightDate = rhs.element.displayDate
            if !leftDate.isEmpty, !rightDate.isEmpty, leftDate != rightDate {
                return sort == "newest" ? leftDate > rightDate : leftDate < rightDate
            }
            if leftDate.isEmpty != rightDate.isEmpty { return !leftDate.isEmpty }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private static func anikotoGenreSlug(for value: String) -> String? {
        let key = normalizedTitle(value)
        let slugs = [
            "action": "action", "action adventure": "action-adventure",
            "adventure": "adventure", "animation": "animation",
            "avant garde": "avant-garde", "award winning": "award-winning",
            "boys love": "boys-love", "cars": "cars", "comedy": "comedy",
            "dementia": "dementia", "demons": "demons", "drama": "drama",
            "ecchi": "ecchi", "erotica": "erotica", "fantasy": "fantasy",
            "game": "game", "girls love": "girls-love", "gourmet": "gourmet",
            "harem": "harem", "hentai": "hentai", "historical": "historical",
            "horror": "horror", "isekai": "isekai", "josei": "josei",
            "kids": "kids", "magic": "magic", "mahou shoujo": "mahou-shoujo",
            "martial arts": "martial-arts", "mecha": "mecha",
            "military": "military", "music": "music", "mystery": "mystery",
            "parody": "parody", "police": "police", "psychological": "psychological",
            "romance": "romance", "samurai": "samurai", "school": "school",
            "sci fi": "sci-fi", "sci fi fantasy": "sci-fi-fantasy",
            "seinen": "seinen", "shoujo": "shoujo", "shoujo ai": "shoujo-ai",
            "shounen": "shounen", "shounen ai": "shounen-ai",
            "slice of life": "slice-of-life", "space": "space", "sports": "sports",
            "super power": "super-power", "supernatural": "supernatural",
            "suspense": "suspense", "thriller": "thriller", "unknown": "unknown",
            "vampire": "vampire", "yuri": "shoujo-ai", "yaoi": "shounen-ai"
        ]
        return slugs[key]
    }

    private func attachAnimeIdentitySeedsIfNeeded(
        _ results: [TMDBSearchResult]
    ) async -> [TMDBSearchResult] {
        // AniList is the primary anime metadata source for verified
        // Anikoto catalogue entries; MAL identity is retained through the
        // AniList mapping when available. This enrichment is useful even when
        // age/special filters are disabled, so do not make it conditional.
        var enriched = results
        let candidates = Array(
            results.enumerated()
                .filter { $0.element.animeIdentitySeed?.anilistId == nil }
                .prefix(30)
        )
        guard !candidates.isEmpty else { return results }

        return await withTaskGroup(of: (Int, AnimeMediaIdentitySeed?).self) { group in
            var iterator = candidates.makeIterator()
            for _ in 0..<min(6, candidates.count) {
                guard let (index, result) = iterator.next() else { continue }
                group.addTask {
                    (index, await AniListService.shared.searchAnimeIdentity(title: result.displayTitle))
                }
            }
            while let (index, seed) = await group.next() {
                if let seed {
                    enriched[index] = enriched[index].withAnimeIdentitySeed(seed)
                }
                if let (nextIndex, nextResult) = iterator.next() {
                    group.addTask {
                        (nextIndex, await AniListService.shared.searchAnimeIdentity(title: nextResult.displayTitle))
                    }
                }
            }
            return enriched
        }
    }


    /// Fetches descriptive metadata from a matching title page only. It never
    /// follows episode, player, iframe, or stream links.
    func fetchFallbackMetadata(title: String, source: VerifiedCatalogSource) async -> VerifiedCatalogueDetailMetadata? {
        let cacheKey = "\(source == .soloLatino ? "solo" : "anikoto")|\(Self.normalizedTitle(title))"
        if let cached = detailMetadataCache[cacheKey],
           Date().timeIntervalSince(cached.storedAt) < cacheLifetime {
            return cached.value
        }
        var components: URLComponents?
        switch source {
        case .soloLatino:
            components = URLComponents(string: "https://sololatino.net/buscar")
            components?.queryItems = [URLQueryItem(name: "q", value: title), URLQueryItem(name: "page", value: "1")]
        case .aniKoto:
            components = URLComponents(string: "https://anikoto.cz/filter")
            components?.queryItems = [
                URLQueryItem(name: "keyword", value: title),
                URLQueryItem(name: "language[]", value: "dub"),
                URLQueryItem(name: "page", value: "1")
            ]
        }
        guard let searchURL = components?.url,
              let entries = await fetchEntries(url: searchURL, source: source),
              let entry = entries.first(where: { Self.normalizedTitle($0.title) == Self.normalizedTitle(title) })
                ?? entries.first(where: {
                    Self.normalizedTitle($0.title).contains(Self.normalizedTitle(title))
                        || Self.normalizedTitle(title).contains(Self.normalizedTitle($0.title))
                }),
              let detailURL = entry.detailURL,
              Self.isAllowedCatalogueDetailURL(detailURL, source: source) else { return nil }
        do {
            var request = URLRequest(url: detailURL)
            request.timeoutInterval = 12
            request.setValue("text/html,application/xhtml+xml,*/*;q=0.8", forHTTPHeaderField: "Accept")
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
            let requestSession = await session(for: source, referer: searchURL)
            let (data, response) = try await requestSession.data(for: request)
            guard let response = response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode),
                  let finalURL = response.url,
                  Self.isAllowedCatalogueDetailURL(finalURL, source: source),
                  data.count <= 2_000_000,
                  let html = String(data: data, encoding: .utf8) else { return nil }

            let descriptions = [
                Self.firstCapture(#"(?is)<meta[^>]+(?:property|name)=["'](?:og:description|description)["'][^>]+content=["']([^"']+)["']"#, in: html),
                Self.firstCapture(#"(?is)<meta[^>]+content=["']([^"']+)["'][^>]+(?:property|name)=["'](?:og:description|description)["']"#, in: html),
                Self.firstCapture(#"(?is)<p[^>]*class=["'][^"']*(?:description|synopsis|overview)[^"']*["'][^>]*>([\s\S]{20,2000}?)</p>"#, in: html)
            ]
            let synopsis = descriptions.compactMap { $0 }
                .map { Self.cleanText(Self.decodeHTML(Self.stripTags($0))) }
                .first { !$0.isEmpty && $0.count > 30 && $0.count < 2500 }
            let rawPoster = Self.firstCapture(#"(?is)<meta[^>]+(?:property|name)=["']og:image["'][^>]+content=["']([^"']+)["']"#, in: html)
                ?? Self.firstCapture(#"(?is)<meta[^>]+content=["']([^"']+)["'][^>]+(?:property|name)=["']og:image["']"#, in: html)
            let posterURL = rawPoster.flatMap { value -> String? in
                guard let url = URL(string: Self.decodeHTML(value)),
                      url.scheme?.lowercased() == "https",
                      url.host != nil else { return nil }
                return url.absoluteString
            }
            let rawGenres = Self.captureGroups(
                #"(?is)<(?:a|span|li)[^>]*(?:itemprop=["']genre["']|class=["'][^"']*(?:genre|categoria)[^"']*["'])[^>]*>([\s\S]{1,100}?)</(?:a|span|li)>"#,
                in: html,
                group: 1
            ) + (Self.firstCapture(#"(?is)<meta[^>]+name=["']keywords["'][^>]+content=["']([^"']+)["']"#, in: html) ?? "").components(separatedBy: ",")
            var seenGenres = Set<String>()
            let genres = rawGenres
                .map { Self.cleanText(Self.decodeHTML(Self.stripTags($0))) }
                .filter { !$0.isEmpty && $0.count < 50 }
                .filter { seenGenres.insert($0.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)).inserted }
                .prefix(12)
            let rawDate = Self.firstCapture(#"(?is)(?:itemprop=["']datePublished["'][^>]*content=["']|<meta[^>]+property=["']article:published_time["'][^>]+content=["'])([^"']{4,30})["']"#, in: html)
                ?? Self.firstCapture(#"(?is)<time[^>]+datetime=["']([^"']{4,30})["']"#, in: html)
            let releaseDate = entry.year.map(String.init) ?? rawDate.flatMap { value -> String? in
                let candidate = String(value.prefix(10))
                guard candidate.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return nil }
                return candidate
            }
            let rawRating = Self.firstCapture(
                #"(?is)(?:itemprop|property)=["'](?:ratingValue|rating)["'][^>]*(?:content|value)=["']([0-9]+(?:\.[0-9]+)?)[\"']"#,
                in: html
            ) ?? Self.firstCapture(
                #"(?is)(?:content|value)=["']([0-9]+(?:\.[0-9]+)?)[\"'][^>]*(?:itemprop|property)=["'](?:ratingValue|rating)["']"#,
                in: html
            )
            let rating = rawRating.flatMap(Double.init).flatMap { value in
                (0.0...10.0).contains(value) ? value : nil
            }
            let ageCertification = source == .soloLatino
                ? Self.parseSoloLatinoAgeCertification(html)
                : nil
            let runtimeSource = Self.firstCapture(
                #"(?is)(?:itemprop=["']duration["'][^>]*content=["']|class=["'][^"']*(?:runtime|duration)[^"']*["'][^>]*>)([^<]{1,60})"#,
                in: html
            ) ?? ""
            let runtimeMinutes = Self.firstCapture(#"(?i)(\d{1,3})\s*(?:min|mins|minutes)\b"#, in: runtimeSource)
                .flatMap(Int.init)
                ?? {
                    let hours = Self.firstCapture(#"(?i)PT(\d+)H"#, in: runtimeSource).flatMap(Int.init) ?? 0
                    let minutes = Self.firstCapture(#"(?i)T(?:\d+H)?(\d+)M"#, in: runtimeSource).flatMap(Int.init) ?? 0
                    let total = hours * 60 + minutes
                    return total > 0 && total <= 600 ? total : nil
                }()
            let episodeSource = Self.firstCapture(
                #"(?is)(?:itemprop=["']numberOfEpisodes["'][^>]*content=["']|class=["'][^"']*(?:episodes|episode-count)[^"']*["'][^>]*>)([^<]{1,60})"#,
                in: html
            ) ?? ""
            let episodeCount = Self.firstCapture(#"(?i)(\d{1,4})\s*(?:episodes|episode|eps)\b"#, in: episodeSource).flatMap(Int.init)
            let episodeMetadata = source == .soloLatino
                ? Self.parseSoloLatinoEpisodeMetadata(html)
                : []
            let rawStatus = Self.firstCapture(
                #"(?is)(?:itemprop=["']availability["'][^>]*content=["']|class=["'][^"']*status[^"']*["'][^>]*>)([^<]{1,80})"#,
                in: html
            ).map { Self.cleanText(Self.decodeHTML(Self.stripTags($0))) }
            let knownStatuses = ["ongoing", "completed", "ended", "returning series", "canceled", "cancelled", "released", "upcoming", "in production"]
            let status = rawStatus.flatMap { value in
                knownStatuses.first(where: { value.localizedCaseInsensitiveContains($0) })
            }.map { $0.capitalized }
            guard synopsis != nil || posterURL != nil || !genres.isEmpty || releaseDate != nil
                || rating != nil || ageCertification != nil || runtimeMinutes != nil || episodeCount != nil
                || !episodeMetadata.isEmpty || status != nil else { return nil }
            let metadata = VerifiedCatalogueDetailMetadata(
                synopsis: synopsis,
                posterURL: posterURL,
                genres: Array(genres),
                releaseDate: releaseDate,
                rating: rating,
                ageCertification: ageCertification,
                runtimeMinutes: runtimeMinutes,
                episodeCount: episodeCount,
                episodes: episodeMetadata,
                status: status
            )
            detailMetadataCache[cacheKey] = CachedDetailMetadata(storedAt: Date(), value: metadata)
            if detailMetadataCache.count > 300 {
                detailMetadataCache = detailMetadataCache.filter {
                    Date().timeIntervalSince($0.value.storedAt) < cacheLifetime
                }
            }
            return metadata
        } catch {
            Logger.shared.log("VerifiedDubCatalogueService: detail metadata fallback failed: \(error.localizedDescription)", type: "TMDB")
            return nil
        }
    }

    static func parseSoloLatinoAgeCertification(_ html: String) -> String? {
        // SoloLatino exposes its board value as a visible "Clasificación"
        // field (for example B-15, C, TV-MA or TV-14). Prefer explicit
        // content-rating metadata, then read the value adjacent to that label.
        let rawCandidates = [
            firstCapture(#"(?is)<meta[^>]+(?:itemprop|property|name)=["'](?:contentRating|content-rating|certification)["'][^>]+content=["']([^"']{1,48})["']"#, in: html),
            firstCapture(#"(?is)<meta[^>]+content=["']([^"']{1,48})["'][^>]+(?:itemprop|property|name)=["'](?:contentRating|content-rating|certification)["']"#, in: html),
            firstCapture(#"(?is)(?:Clasificación|Clasificacion)\s*</(?:dt|span|div|strong|b|label)>\s*<(?:dd|span|div|strong|b)[^>]*>([\s\S]{1,80}?)</(?:dd|span|div|strong|b)>"#, in: html),
            firstCapture(#"(?is)(?:Clasificación|Clasificacion)[\s\S]{0,180}?>([^<]{1,48})<"#, in: html),
            firstCapture(#"(?is)<(?:span|div|li)[^>]*class=["'][^"']*(?:certification|clasificacion|content-rating)[^"']*["'][^>]*>([\s\S]{1,120}?)</(?:span|div|li)>"#, in: html)
        ]
        let accepted = #"(?:TV\s*-?\s*(?:MA|14|PG|Y7|Y)|NC\s*-?\s*17|PG\s*-?\s*13|B\s*-?\s*15|R\+?|RX|AA|A|B|C|D|G|PG|(?:6|7|8|9|10|11|12|13|14|15|16|17|18)\+?)"#
        for raw in rawCandidates.compactMap({ $0 }) {
            let value = cleanText(decodeHTML(stripTags(raw)))
            guard !value.isEmpty,
                  let match = value.range(of: accepted, options: [.regularExpression, .caseInsensitive]) else {
                continue
            }
            return String(value[match]).uppercased().replacingOccurrences(of: " ", with: "")
        }
        return nil
    }

    private static func parseSoloLatinoEpisodeMetadata(_ html: String) -> [VerifiedCatalogueEpisodeMetadata] {
        let patterns = [
            #"(?is)<(?:li|article|div)[^>]*(?:class|id)=["'][^"']*(?:episode|episodio|ep-item|ep-link)[^"']*["'][^>]*>([\s\S]{0,8000}?)</(?:li|article|div)>"#,
            #"(?is)<a\b[^>]*href=["'][^"']*(?:episode|episodio)[^"']*["'][^>]*>([\s\S]{0,5000}?)</a>"#
        ]
        let blocks = patterns.flatMap { captureGroups($0, in: html, group: 1) }
        var seen = Set<String>()
        let parsed = blocks.compactMap { block -> VerifiedCatalogueEpisodeMetadata? in
            guard let rawNumber = firstCapture(#"(?i)\bE\s*(\d{1,3})\b"#, in: block)
                ?? firstCapture(#"(?i)data-episode(?:-number)?=["'](\d{1,3})["']"#, in: block),
                  let episodeNumber = Int(rawNumber),
                  (1...2_000).contains(episodeNumber) else { return nil }

            let rawTitle = firstCapture(
                #"(?is)<(?:h[1-6]|span|a|div)[^>]*class=["'][^"']*(?:episode-title|episode-name|title|name|titulo)[^"']*["'][^>]*>([\s\S]{1,500}?)</(?:h[1-6]|span|a|div)>"#,
                in: block
            ) ?? firstCapture(#"(?is)title=["']([^"']{1,300})["']"#, in: block)
            let title = rawTitle.map {
                cleanText(decodeHTML(stripTags($0)))
            }.flatMap { $0.isEmpty ? nil : String($0.prefix(180)) }

            let rawSynopsis = firstCapture(
                #"(?is)<(?:p|div|span)[^>]*class=["'][^"']*(?:description|overview|sinopsis|summary)[^"']*["'][^>]*>([\s\S]{1,2000}?)</(?:p|div|span)>"#,
                in: block
            )
            let synopsis = rawSynopsis.map {
                cleanText(decodeHTML(stripTags($0)))
            }.flatMap { $0.isEmpty ? nil : String($0.prefix(2_000)) }

            let rawDate = firstCapture(#"(?i)(\d{2}/\d{2}/\d{4}|\d{4}-\d{2}-\d{2})"#, in: block)
            let airDate: String? = rawDate.flatMap { value in
                if value.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
                    return value
                }
                let parts = value.split(separator: "/")
                guard parts.count == 3 else { return nil }
                return "\(parts[2])-\(parts[1])-\(parts[0])"
            }
            let seasonNumber = firstCapture(
                #"(?i)(?:temporada|season)\s*(\d{1,2})"#,
                in: block
            ).flatMap(Int.init)
            let identity = "\(seasonNumber ?? 1):\(episodeNumber)"
            guard seen.insert(identity).inserted else { return nil }
            return VerifiedCatalogueEpisodeMetadata(
                episodeNumber: episodeNumber,
                seasonNumber: seasonNumber,
                title: title,
                synopsis: synopsis,
                airDate: airDate
            )
        }
        return parsed.sorted {
            if $0.seasonNumber != $1.seasonNumber {
                return ($0.seasonNumber ?? 1) < ($1.seasonNumber ?? 1)
            }
            return $0.episodeNumber < $1.episodeNumber
        }
    }

    private static func isAllowedCatalogueDetailURL(_ url: URL, source: VerifiedCatalogSource) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else { return false }
        let allowedHost = source == .soloLatino
            ? (host == "sololatino.net" || host == "www.sololatino.net")
            : (host == "anikoto.cz" || host == "www.anikoto.cz")
        guard allowedHost else { return false }
        if source == .aniKoto {
            // Anikoto exposes title metadata on /watch/<title>/ep-<n> pages.
            // Fetch only that exact page shape and parse descriptive text;
            // never follow video, iframe, player, or stream links from it.
            return url.path.range(
                of: #"^/watch/[^/]+/ep-\d+$"#,
                options: [.regularExpression, .caseInsensitive]
            ) != nil
        }
        return !["watch", "episode", "player", "stream", "play"].contains {
            url.path.localizedCaseInsensitiveContains($0)
        }
    }

    private func fetchEntries(url: URL, source: VerifiedCatalogSource) async -> [Entry]? {
        let key = url.absoluteString
        if let cached = pageCache[key], Date().timeIntervalSince(cached.storedAt) < cacheLifetime {
            return cached.entries
        }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 14
            request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
            request.setValue(source == .soloLatino ? "https://sololatino.net/" : "https://anikoto.cz/", forHTTPHeaderField: "Referer")
            let requestSession = await session(for: source, referer: URL(string: source == .soloLatino ? "https://sololatino.net/" : "https://anikoto.cz/")!)
            let (data, response) = try await requestSession.data(for: request)
            guard let response = response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode),
                  data.count <= 3_000_000,
                  let html = String(data: data, encoding: .utf8),
                  !html.localizedCaseInsensitiveContains("cf-chl-"),
                  !html.localizedCaseInsensitiveContains("Just a moment...") else {
                return nil
            }
            let entries = source == .soloLatino
                ? Self.parseSoloLatino(html, baseURL: url)
                : Self.parseAnikoto(html, baseURL: url)
            guard !entries.isEmpty else { return nil }
            pageCache[key] = CachedPage(storedAt: Date(), entries: entries)
            if pageCache.count > 80 {
                pageCache = pageCache.filter { Date().timeIntervalSince($0.value.storedAt) < cacheLifetime }
            }
            return entries
        } catch {
            Logger.shared.log("VerifiedDubCatalogueService: catalogue request failed: \(error.localizedDescription)", type: "Browse")
            return nil
        }
    }

    private func resolve(
        _ entries: [Entry],
        mediaType: String,
        source: VerifiedCatalogSource,
        tmdbService: TMDBService
    ) async -> [TMDBSearchResult] {
        let candidates = Array(entries.prefix(50))
        return await withTaskGroup(of: (Int, TMDBSearchResult?).self) { group in
            var iterator = candidates.enumerated().makeIterator()
            for _ in 0..<min(8, candidates.count) {
                guard let (index, entry) = iterator.next() else { continue }
                group.addTask {
                    (index, await self.resolveEntry(entry, mediaType: mediaType, source: source, tmdbService: tmdbService))
                }
            }
            var output: [Int: TMDBSearchResult] = [:]
            while let (index, result) = await group.next() {
                if let result { output[index] = result }
                if let (nextIndex, nextEntry) = iterator.next() {
                    group.addTask {
                        (nextIndex, await self.resolveEntry(nextEntry, mediaType: mediaType, source: source, tmdbService: tmdbService))
                    }
                }
            }
            return output.keys.sorted().compactMap { output[$0] }
        }
    }

    private func resolveEntry(
        _ entry: Entry,
        mediaType: String,
        source: VerifiedCatalogSource,
        tmdbService: TMDBService
    ) async -> TMDBSearchResult? {
        let key = Self.normalizedTitle(entry.title)
        var matches = await fetchTMDBMatches(
            title: entry.title,
            locale: nil,
            cacheKey: key,
            tmdbService: tmdbService
        )
        func titleMatchScore(_ candidate: TMDBSearchResult) -> Int {
            let aliases = [candidate.displayTitle, candidate.originalName ?? ""]
                .map(Self.normalizedTitle)
                .filter { !$0.isEmpty }
            if aliases.contains(key) { return 100 }
            let queryTokens = Set(key.split(separator: " ").map(String.init))
            guard !queryTokens.isEmpty else { return 0 }
            var best = 0
            for alias in aliases {
                if alias.contains(key) || key.contains(alias) {
                    best = max(best, 85)
                    continue
                }
                let aliasTokens = Set(alias.split(separator: " ").map(String.init))
                let overlap = queryTokens.intersection(aliasTokens).count
                let coverage = Double(overlap) / Double(queryTokens.count)
                let precision = Double(overlap) / Double(max(1, aliasTokens.count))
                if coverage >= 0.80 && precision >= 0.55 {
                    best = max(best, 70 + Int(coverage * 10))
                }
            }
            return best
        }
        func matchingResult(in values: [TMDBSearchResult]) -> TMDBSearchResult? {
            let typed = values.filter { $0.mediaType == mediaType }
            return typed
                .map { candidate -> (TMDBSearchResult, Int, Bool) in
                    let yearMatches: Bool
                    if let entryYear = entry.year,
                       let candidateYear = Int(candidate.displayDate.prefix(4)) {
                        yearMatches = entryYear == candidateYear
                    } else {
                        yearMatches = false
                    }
                    return (candidate, titleMatchScore(candidate), yearMatches)
                }
                .filter { $0.1 >= 70 }
                .sorted {
                    if $0.2 != $1.2 { return $0.2 }
                    if $0.1 != $1.1 { return $0.1 > $1.1 }
                    return ($0.0.voteCount ?? 0) > ($1.0.voteCount ?? 0)
                }
                .first?.0
        }
        var resolved = matchingResult(in: matches)
        if resolved == nil {
            // Search only the relevant fallback locales for each source.
            // SoloLatino cards are commonly Spanish-localized; Anikoto's
            // English-dub catalogue generally exposes English titles. Fetch
            // the small relevant locale set concurrently to avoid serial waits.
            let fallbackLocales = source == .soloLatino ? ["es-MX", "es-ES"] : ["en-US"]
            let localizedResults = await withTaskGroup(of: [TMDBSearchResult].self) { group in
                for locale in fallbackLocales {
                    group.addTask {
                        await self.fetchTMDBMatches(
                            title: entry.title,
                            locale: locale,
                            cacheKey: key,
                            tmdbService: tmdbService
                        )
                    }
                }
                var collected: [[TMDBSearchResult]] = []
                for await localized in group {
                    collected.append(localized)
                }
                return collected
            }
            matches.append(contentsOf: localizedResults.flatMap { $0 })
            resolved = matchingResult(in: matches)
        }
        return resolved?.withCatalogSource(source, releaseYear: entry.year)
    }

    /// Coalesces concurrent lookups for the same title/locale. SoloLatino's
    /// anime catalogue is resolved against both TMDB media types, so without
    /// this in-flight cache the same title could trigger duplicate network
    /// searches for its TV and movie candidates.
    private func fetchTMDBMatches(
        title: String,
        locale: String?,
        cacheKey: String,
        tmdbService: TMDBService
    ) async -> [TMDBSearchResult] {
        let requestKey = cacheKey + "|" + (locale ?? "default")
        if let cached = tmdbSearchCache[requestKey],
           Date().timeIntervalSince(cached.storedAt) < cacheLifetime {
            return cached.results
        }
        if let task = tmdbSearchTasks[requestKey] {
            return await task.value
        }

        let task = Task<[TMDBSearchResult], Never> {
            do {
                return try await tmdbService.searchMulti(
                    query: title,
                    languageOverride: locale,
                    maxPages: 1
                )
            } catch {
                return []
            }
        }
        tmdbSearchTasks[requestKey] = task
        let results = await task.value
        tmdbSearchTasks[requestKey] = nil
        if !results.isEmpty {
            tmdbSearchCache[requestKey] = CachedTMDBSearch(storedAt: Date(), results: results)
        }
        if tmdbSearchCache.count > 500 {
            tmdbSearchCache = tmdbSearchCache.filter {
                Date().timeIntervalSince($0.value.storedAt) < cacheLifetime
            }
        }
        return results
    }

    private static func parseSoloLatino(_ html: String, baseURL: URL) -> [Entry] {
        let pattern = #"(?is)<a\b([^>]*href=["'][^"']+["'][^>]*)>([\s\S]{0,6000}?)</a>"#
        let blocks = captureGroups(pattern, in: html, group: 0).filter {
            $0.localizedCaseInsensitiveContains("<img")
                || $0.localizedCaseInsensitiveContains("card__title")
        }
        var seen = Set<String>()
        return blocks.compactMap { block in
            let title = firstCapture(#"(?is)<span[^>]*class=["'][^"']*card__title[^"']*["'][^>]*>(.*?)</span>"#, in: block)
                ?? firstCapture(#"(?is)<img[^>]*alt=["']([^"']+)["']"#, in: block)
                ?? firstCapture(#"(?is)title=["']([^"']+)["']"#, in: block)
            guard let title = title.map(decodeHTML).map(cleanText),
                  !title.isEmpty, title.count < 180 else { return nil }
            let key = normalizedTitle(title)
            guard seen.insert(key).inserted else { return nil }
            let yearText = firstCapture(#"(?is)(?:card__year|year)[^>]*>(.*?)</"#, in: block)
                ?? firstCapture(#"(?is)((?:19|20)\d{2})"#, in: block)
            let year = yearText.flatMap { value -> Int? in
                let digits = firstCapture(#"((?:19|20)\d{2})"#, in: value) ?? value
                return Int(cleanText(decodeHTML(digits)))
            }
            let href = firstCapture(#"(?is)href=["']([^"']+)["']"#, in: block)
            let detailURL = href.flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL }
            return Entry(title: title, year: year, detailURL: detailURL)
        }
    }

    private static func parseAnikoto(_ html: String, baseURL: URL) -> [Entry] {
        // Anikoto cards commonly place the Dub badge and year beside (rather
        // than inside) the poster anchor. Parse the whole card first so the
        // language label and year stay associated with the correct title.
        let cardPattern = #"(?is)<div[^>]*class=["'][^"']*\b(?:flw-item|film-item|anime-item|item-card)\b[^"']*["'][^>]*>([\s\S]{0,12000}?)(?=<div[^>]*class=["'][^"']*\b(?:flw-item|film-item|anime-item|item-card)\b|</main>|</section>)"#
        let cardBlocks = captureGroups(cardPattern, in: html, group: 1)
        if !cardBlocks.isEmpty {
            var seenCards = Set<String>()
            let parsedCards = cardBlocks.compactMap { block -> Entry? in
                guard block.range(of: #"\bDub\b"#, options: [.regularExpression, .caseInsensitive]) != nil else {
                    return nil
                }
                let heading = firstCapture(#"(?is)<h[1-6][^>]*class=["'][^"']*(?:film-name|film-title|item-title|title)[^"']*["'][^>]*>([\s\S]*?)</h[1-6]>"#, in: block)
                let imageAlt = firstCapture(#"(?is)<img[^>]*alt=["']([^"']+)["']"#, in: block)
                let titleAttribute = firstCapture(#"(?is)title=["']([^"']+)["']"#, in: block)
                let title = [heading, imageAlt, titleAttribute].compactMap { $0 }
                    .map { cleanText(decodeHTML(stripTags($0))) }
                    .first { !$0.isEmpty && $0.count < 180 && !$0.localizedCaseInsensitiveContains("episode") }
                guard let title else { return nil }
                let key = normalizedTitle(title)
                guard seenCards.insert(key).inserted else { return nil }
                let year = firstCapture(#"((?:19|20)\d{2})"#, in: block).flatMap(Int.init)
            let href = firstCapture(#"(?is)href=["']([^"']+)["']"#, in: block)
            let detailURL = href.flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL }
            return Entry(title: title, year: year, detailURL: detailURL)
            }
            if !parsedCards.isEmpty { return parsedCards }
        }

        // Fallback for page variants where the poster anchor contains its own
        // Dub badge. Still reject every card without an explicit Dub label.
        let pattern = #"(?is)<a\b([^>]*href=["'][^"']+["'][^>]*)>([\s\S]{0,5000}?)</a>"#
        let matches = captureGroups(pattern, in: html, group: 0).filter { block in
            block.localizedCaseInsensitiveContains("<img")
                && block.range(of: #"\bDub\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
        var seen = Set<String>()
        return matches.compactMap { block in
            let titleAttribute = firstCapture(#"(?is)title=["']([^"']+)["']"#, in: block)
            let heading = firstCapture(#"(?is)<(?:h[1-6]|span|div)[^>]*class=["'][^"']*(?:film-name|film-title|item-title|title)[^"']*["'][^>]*>([\s\S]*?)</(?:h[1-6]|span|div)>"#, in: block)
            let imageAlt = firstCapture(#"(?is)<img[^>]*alt=["']([^"']+)["']"#, in: block)
            let title = [heading, imageAlt, titleAttribute].compactMap { $0 }
                .map { cleanText(decodeHTML(stripTags($0))) }
                .first { !$0.isEmpty && $0.count < 180 && !$0.localizedCaseInsensitiveContains("episode") }
            guard let title else { return nil }
            let key = normalizedTitle(title)
            guard seen.insert(key).inserted else { return nil }
            let year = firstCapture(#"((?:19|20)\d{2})"#, in: block).flatMap(Int.init)
            let href = firstCapture(#"(?is)href=["']([^"']+)["']"#, in: block)
            let detailURL = href.flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL }
            return Entry(title: title, year: year, detailURL: detailURL)
        }
    }

    private static func captureGroups(_ pattern: String, in text: String, group: Int) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsText = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: nsText.length)).compactMap { match in
            guard group < match.numberOfRanges else { return nil }
            let range = match.range(at: group)
            guard range.location != NSNotFound else { return nil }
            return nsText.substring(with: range)
        }
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        captureGroups(pattern, in: text, group: 1).first
    }

    private static func stripTags(_ value: String) -> String {
        (try? NSRegularExpression(pattern: #"(?is)<[^>]+>"#))
            .map { $0.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: " ") }
            ?? value
    }

    private static func cleanText(_ value: String) -> String {
        value.replacingOccurrences(of: "\u{00a0}", with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeHTML(_ value: String) -> String {
        value.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#039;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&aacute;", with: "á")
            .replacingOccurrences(of: "&eacute;", with: "é")
            .replacingOccurrences(of: "&iacute;", with: "í")
            .replacingOccurrences(of: "&oacute;", with: "ó")
            .replacingOccurrences(of: "&uacute;", with: "ú")
            .replacingOccurrences(of: "&ntilde;", with: "ñ")
            .replacingOccurrences(of: "&uuml;", with: "ü")
            .replacingOccurrences(of: "&Aacute;", with: "Á")
            .replacingOccurrences(of: "&Eacute;", with: "É")
            .replacingOccurrences(of: "&Iacute;", with: "Í")
            .replacingOccurrences(of: "&Oacute;", with: "Ó")
            .replacingOccurrences(of: "&Uacute;", with: "Ú")
            .replacingOccurrences(of: "&Ntilde;", with: "Ñ")
            .replacingOccurrences(of: "&rsquo;", with: "’")
            .replacingOccurrences(of: "&lsquo;", with: "‘")
            .replacingOccurrences(of: "&ndash;", with: "–")
            .replacingOccurrences(of: "&mdash;", with: "—")
            .replacingOccurrences(of: "&#8217;", with: "’")
            .replacingOccurrences(of: "&#8211;", with: "–")
            .replacingOccurrences(of: "&#8212;", with: "—")
    }

    private static func normalizedTitle(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func soloLatinoGenreSlug(for value: String?) -> String? {
        guard let value else { return nil }
        let key = normalizedTitle(value)
        let map = [
            "action": "accion", "animation": "animacion", "anime": "anime",
            "adventure": "aventura", "war": "belica", "science fiction": "ciencia-ficcion",
            "sci fi": "ciencia-ficcion", "comedy": "comedia", "crime": "crimen",
            "documentary": "documental", "drama": "drama", "family": "familia",
            "fantasy": "fantasia", "history": "historia", "mystery": "misterio",
            "music": "musica", "romance": "romance", "suspense": "suspense",
            "thriller": "suspense", "horror": "terror", "western": "western"
        ]
        return map[key]
    }

}
