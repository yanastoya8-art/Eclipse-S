import Foundation
import CryptoKit
import CommonCrypto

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

actor SoloLatinoPlaybackService {
    static let shared = SoloLatinoPlaybackService()

    private struct Entry {
        let title: String
        let year: Int?
        let detailURL: URL?
    }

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
        guard let searchURL = components.url,
              let entries = await fetchSearchEntries(url: searchURL),
              let entry = entries.first(where: {
                  Self.normalizedTitle($0.title) == Self.normalizedTitle(cleanedTitle)
              }) ?? entries.first(where: {
                  let candidate = Self.normalizedTitle($0.title)
                  let requested = Self.normalizedTitle(cleanedTitle)
                  return candidate.contains(requested) || requested.contains(candidate)
              }),
              let detailURL = entry.detailURL,
              Self.isAllowedDetailURL(detailURL) else {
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

    private func fetchSearchEntries(url: URL) async -> [Entry]? {
        guard url.scheme == "https", url.host?.lowercased() == "sololatino.net",
              url.path == "/buscar" else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("text/html,application/xhtml+xml,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("https://sololatino.net/", forHTTPHeaderField: "Referer")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        do {
            let (data, response) = try await soloLatinoSession.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  data.count <= 3_000_000,
                  let html = String(data: data, encoding: .utf8),
                  !html.localizedCaseInsensitiveContains("anubis_challenge"),
                  !html.localizedCaseInsensitiveContains("captcha"),
                  !html.localizedCaseInsensitiveContains("cf-chl-") else { return nil }
            let entries = Self.parseSoloLatino(html, baseURL: url)
            return entries.isEmpty ? nil : entries
        } catch {
            Logger.shared.log("SoloLatino search failed: \(error.localizedDescription)", type: "Browse")
            return nil
        }
    }

    private static func isAllowedDetailURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "sololatino.net",
              url.user == nil, url.password == nil else { return false }
        return url.path.range(
            of: #"^/(?:pelicula|serie)/[a-zA-Z0-9-]+$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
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

}
