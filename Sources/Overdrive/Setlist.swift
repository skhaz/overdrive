import AppKit
import Foundation

@Observable
final class Setlist {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    nonisolated struct Configuration: Sendable {
        var endpoint = URL(string: "https://api.setlist.fm/rest/1.0")!
        var file: URL? = URL.applicationSupportDirectory.appending(path: "Overdrive/setlistfm.plist")
        var quota: URL? = URL.applicationSupportDirectory.appending(path: "Overdrive/SetlistQuota.plist")
        var transport: Transport = Setlist.session
        var language = Setlist.language(Locale.preferredLanguages.first ?? "en")
        var spacing: TimeInterval = Setlist.spacing
        var dailyLimit = Setlist.dailyLimit
        var cacheTTL: TimeInterval = Setlist.cacheTTL
        var now: @Sendable () -> Date = Date.init
        var sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
        var mbid: @Sendable (URL) -> String? = Setlist.artistMBID
    }

    nonisolated struct Song: Identifiable, Equatable, Sendable {
        let id: Int
        let number: Int?
        let name: String
        let detail: String?
        let tape: Bool
    }

    nonisolated struct Group: Identifiable, Equatable, Sendable {
        let id: Int
        let name: String
        let songs: [Song]
    }

    nonisolated struct Show: Equatable, Sendable {
        let artist: String
        let date: Date?
        let dateText: String
        let venue: String
        let location: String
        let tour: String?
        let info: String?
        let url: URL?
        let sets: [Group]
    }

    private nonisolated struct ArtistSearch: Decodable {
        struct Item: Decodable {
            let mbid: String
            let name: String
        }

        let artist: [Item]?
    }

    private nonisolated struct SetlistsReply: Decodable {
        struct Entry: Decodable {
            struct Artist: Decodable {
                let name: String?
            }

            struct Venue: Decodable {
                struct City: Decodable {
                    struct Country: Decodable {
                        let code: String?
                        let name: String?
                    }

                    let name: String?
                    let state: String?
                    let stateCode: String?
                    let country: Country?
                }

                let name: String?
                let city: City?
            }

            struct Tour: Decodable {
                let name: String?
            }

            struct Sets: Decodable {
                struct SetEntry: Decodable {
                    struct Track: Decodable {
                        struct Credit: Decodable {
                            let name: String?
                        }

                        let name: String?
                        let info: String?
                        let tape: Bool?
                        let cover: Credit?
                        let with: Credit?
                    }

                    let name: String?
                    let encore: Int?
                    let song: [Track]?
                }

                let set: [SetEntry]?
            }

            let eventDate: String?
            let artist: Artist?
            let venue: Venue?
            let tour: Tour?
            let sets: Sets?
            let info: String?
            let url: String?
        }

        let setlist: [Entry]?
    }

    private nonisolated enum Outcome: Sendable {
        case show(Show, mbid: String?)
        case empty(mbid: String?)
        case failed(String, mbid: String?)
    }

    private actor Limiter {
        private let spacing: TimeInterval
        private let dailyLimit: Int
        private let quotaFile: URL?
        private let now: @Sendable () -> Date
        private let sleep: @Sendable (TimeInterval) async throws -> Void
        private var nextAllowed: TimeInterval = 0
        private var stamps: [Double]
        private var head = 0

        init(spacing: TimeInterval, dailyLimit: Int, quotaFile: URL?, now: @escaping @Sendable () -> Date, sleep: @escaping @Sendable (TimeInterval) async throws -> Void) {
            self.spacing = spacing
            self.dailyLimit = dailyLimit
            self.quotaFile = quotaFile
            self.now = now
            self.sleep = sleep
            let loaded = quotaFile.flatMap { Persist.read([Double].self, from: $0) } ?? []
            let cutoff = now().timeIntervalSince1970 - Setlist.window
            stamps = loaded.filter { $0 > cutoff }.sorted()
        }

        func acquire() async throws -> Bool {
            let start = now().timeIntervalSince1970
            prune(start)
            guard activeCount < dailyLimit else { return false }

            if start < nextAllowed {
                let slot = nextAllowed
                nextAllowed = slot + spacing
                try await sleep(slot - start)
                try Task.checkCancellation()
                let after = now().timeIntervalSince1970
                prune(after)
                guard activeCount < dailyLimit else { return false }
                record(after)
                return true
            }

            nextAllowed = start + spacing
            record(start)
            return true
        }

        func penalize(_ seconds: TimeInterval) {
            let target = now().timeIntervalSince1970 + seconds
            if target > nextAllowed { nextAllowed = target }
        }

        private var activeCount: Int { stamps.count - head }

        private func prune(_ timestamp: TimeInterval) {
            let cutoff = timestamp - Setlist.window
            while head < stamps.count, stamps[head] <= cutoff { head += 1 }
            if head >= 64, head * 2 >= stamps.count {
                stamps.removeFirst(head)
                head = 0
            }
        }

        private func record(_ timestamp: TimeInterval) {
            stamps.append(timestamp)
            guard let file = quotaFile else { return }

            let snapshot = head == 0 ? stamps : Array(stamps[head...])
            Persist.later {
                guard let data = Persist.encode(snapshot, for: file) else { return [] }
                return [(file, data)]
            }
        }
    }

    private struct Cached {
        let show: Show?
        let stored: Date
    }

    nonisolated static let timeout: TimeInterval = 20
    // 0.55 s keeps requests safely below the 2.0 req/s cap under clock jitter.
    nonisolated static let spacing: TimeInterval = 0.55
    nonisolated static let dailyLimit = 1440
    nonisolated static let window: TimeInterval = 86_400
    nonisolated static let cacheTTL: TimeInterval = 3600
    nonisolated static let cacheCap = 200
    nonisolated static let none = "No setlist found."
    nonisolated static let dailyExceeded = "setlist.fm daily limit reached. Try again later."
    private nonisolated static let supportedLanguages: Set<String> = ["en", "es", "fr", "de", "pt", "tr", "it", "pl"]

    nonisolated static let session: Transport = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        return { try await session.data(for: $0) }
    }()

    private(set) var key: String
    private(set) var concert: Show?
    private(set) var loading = false
    private(set) var note = Setlist.none

    @ObservationIgnored private let configuration: Configuration
    @ObservationIgnored private let limiter: Limiter
    @ObservationIgnored private var shown = ""
    @ObservationIgnored private var filled = ""
    @ObservationIgnored private var artist = ""
    @ObservationIgnored private var trackURL: URL?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var cache: [String: Cached] = [:]
    @ObservationIgnored private var order: [String] = []
    @ObservationIgnored private var mbids: [String: String] = [:]

    init(_ configuration: Configuration = Configuration()) {
        self.configuration = configuration
        key = configuration.file.flatMap { Persist.read([String: String].self, from: $0)?["key"] } ?? ""
        limiter = Limiter(
            spacing: configuration.spacing,
            dailyLimit: configuration.dailyLimit,
            quotaFile: configuration.quota,
            now: configuration.now,
            sleep: configuration.sleep
        )
    }

    var available: Bool { !key.isEmpty }

    func save(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Log.setlist.debug("key ignored", metadata: ["reason": "empty"]) }

        key = trimmed
        Log.setlist.info("key saved")
        guard let file = configuration.file, let data = Persist.encode(["key": trimmed], for: file) else { return }

        Persist.write(data, to: file)
    }

    func remove() {
        Log.setlist.info("key removed")
        reset()
        cache.removeAll()
        order.removeAll()
        mbids.removeAll()
        key = ""
        if let file = configuration.file { Persist.remove(file) }
    }

    func show(_ track: Track) {
        reset()
        shown = Fuzzy.fold(track.artist)
        artist = track.artist
        trackURL = track.url
    }

    func reload() {
        if !shown.isEmpty { cache.removeValue(forKey: shown) }
        filled = ""
        load()
    }

    func load() {
        guard available else { return Log.setlist.debug("load ignored", metadata: ["reason": "no key"]) }
        guard !artist.isEmpty else { return Log.setlist.debug("load ignored", metadata: ["reason": "no artist"]) }
        guard shown != filled else { return Log.setlist.debug("load ignored", metadata: ["artist": "\(artist)", "reason": "cached"]) }
        guard !loading else { return Log.setlist.debug("load ignored", metadata: ["artist": "\(artist)", "reason": "in flight"]) }

        let now = configuration.now()
        if let entry = cache[shown], now.timeIntervalSince(entry.stored) < configuration.cacheTTL {
            concert = entry.show
            note = Self.none
            filled = shown
            return Log.setlist.debug("load ignored", metadata: ["artist": "\(artist)", "reason": "cached"])
        }

        let asked = artist
        let folded = shown
        let url = trackURL
        let knownMBID = mbids[folded]
        let apiKey = key
        loading = true
        concert = nil
        note = Self.none
        Log.setlist.info("load", metadata: ["artist": "\(asked)", "mbid": "\(knownMBID != nil)"])

        task = Task { [weak self, configuration, limiter] in
            let outcome = await Self.fetch(
                artist: asked,
                folded: folded,
                trackURL: url,
                cachedMBID: knownMBID,
                key: apiKey,
                configuration: configuration,
                limiter: limiter
            )
            guard let self, !Task.isCancelled, shown == folded else {
                return Log.setlist.debug("load dropped", metadata: ["artist": "\(asked)", "reason": Task.isCancelled ? "cancelled" : "superseded"])
            }

            loading = false
            switch outcome {
            case .show(let show, let resolved):
                if let resolved { mbids[folded] = resolved }
                store(show, for: folded)
                concert = show
                filled = folded
                Log.setlist.info("loaded", metadata: ["artist": "\(asked)", "date": "\(show.dateText)", "songs": "\(show.sets.reduce(0) { $0 + $1.songs.count })"])
            case .empty(let resolved):
                if let resolved { mbids[folded] = resolved }
                store(nil, for: folded)
                concert = nil
                note = Self.none
                filled = folded
                Log.setlist.info("loaded", metadata: ["artist": "\(asked)", "songs": "0"])
            case .failed(let message, let resolved):
                if let resolved { mbids[folded] = resolved }
                note = message
            }
        }
    }

    func open() {
        guard let url = concert?.url else {
            return Log.setlist.debug("open ignored", metadata: ["artist": "\(artist)", "reason": "no url"])
        }

        Log.setlist.info("open setlist", metadata: ["artist": "\(artist)", "url": "\(url.absoluteString)"])
        NSWorkspace.shared.open(url)
    }

    private func store(_ show: Show?, for key: String) {
        if cache[key] == nil {
            if order.count >= Self.cacheCap {
                let oldest = order.removeFirst()
                cache.removeValue(forKey: oldest)
            }
            order.append(key)
        }
        cache[key] = Cached(show: show, stored: configuration.now())
    }

    private func reset() {
        task?.cancel()
        task = nil
        shown = ""
        filled = ""
        artist = ""
        trackURL = nil
        concert = nil
        loading = false
        note = Self.none
    }

    private nonisolated static func fetch(
        artist: String,
        folded: String,
        trackURL: URL?,
        cachedMBID: String?,
        key: String,
        configuration: Configuration,
        limiter: Limiter
    ) async -> Outcome {
        var resolvedMBID = cachedMBID ?? trackURL.flatMap(configuration.mbid)

        if resolvedMBID == nil {
            guard let request = searchArtistRequest(artist: artist, key: key, language: configuration.language, endpoint: configuration.endpoint) else {
                Log.setlist.error("load failed", metadata: ["artist": "\(artist)", "reason": "request"])
                return .failed(failure(0), mbid: nil)
            }

            switch await send(request, artist: artist, step: "artist", transport: configuration.transport, limiter: limiter) {
            case .ok(let data):
                guard let found = parseArtistMBID(data, matching: folded) else { return .empty(mbid: nil) }
                resolvedMBID = found
            case .notFound:
                return .empty(mbid: nil)
            case .failed(let message):
                return .failed(message, mbid: nil)
            }
        }

        guard let mbid = resolvedMBID,
              let request = artistSetlistsRequest(mbid: mbid, key: key, language: configuration.language, endpoint: configuration.endpoint) else {
            Log.setlist.error("load failed", metadata: ["artist": "\(artist)", "reason": "request"])
            return .failed(failure(0), mbid: resolvedMBID)
        }

        switch await send(request, artist: artist, step: "setlists", transport: configuration.transport, limiter: limiter) {
        case .ok(let data):
            guard let result = parseLatest(data, now: configuration.now()) else {
                Log.setlist.warning("load failed", metadata: ["artist": "\(artist)", "reason": "invalid response", "bytes": "\(data.count)"])
                return .failed(failure(0), mbid: mbid)
            }
            if let show = result { return .show(show, mbid: mbid) }
            return .empty(mbid: mbid)
        case .notFound:
            return .empty(mbid: mbid)
        case .failed(let message):
            return .failed(message, mbid: mbid)
        }
    }

    private nonisolated enum Response: Sendable {
        case ok(Data)
        case notFound
        case failed(String)
    }

    private nonisolated static func send(
        _ request: URLRequest,
        artist: String,
        step: String,
        transport: Transport,
        limiter: Limiter
    ) async -> Response {
        do {
            guard try await limiter.acquire() else {
                Log.setlist.warning("rate limited", metadata: ["artist": "\(artist)", "step": "\(step)", "reason": "daily"])
                return .failed(dailyExceeded)
            }
            let (data, response) = try await transport(request)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            if status == 200 { return .ok(data) }
            if status == 404 { return .notFound }
            if status == 429 {
                let wait = retryAfter(http)
                await limiter.penalize(wait)
                Log.setlist.warning("rate limited", metadata: ["artist": "\(artist)", "step": "\(step)", "reason": "http", "wait": "\(wait)"])
                return .failed(failure(429))
            }
            Log.setlist.warning("load failed", metadata: ["artist": "\(artist)", "step": "\(step)", "status": "\(status)", "bytes": "\(data.count)"])
            return .failed(failure(status))
        } catch is CancellationError {
            return .failed(failure(0))
        } catch {
            Log.setlist.warning("load failed", metadata: ["artist": "\(artist)", "step": "\(step)", "error": "\(error.localizedDescription)"])
            return .failed(failure(0))
        }
    }

    private nonisolated static func retryAfter(_ response: HTTPURLResponse?) -> TimeInterval {
        guard let raw = response?.value(forHTTPHeaderField: "Retry-After"), let seconds = Double(raw), seconds > 0 else { return 5 }
        return min(max(seconds, 1), 60)
    }

    nonisolated static func artistMBID(_ url: URL) -> String? {
        switch url.pathExtension.lowercased() {
        case "m4a", "mp4", "m4b": MP4.artistMBID(url)
        case "mp3": ID3.artistMBID(url)
        default: nil
        }
    }

    nonisolated static func language(_ identifier: String) -> String {
        let code = identifier.prefix(2).lowercased()
        return supportedLanguages.contains(code) ? code : "en"
    }

    nonisolated static func artistSetlistsRequest(mbid: String, key: String, language: String, endpoint: URL) -> URLRequest? {
        guard let clean = ID3.uuid(mbid) else { return nil }
        let url = endpoint.appending(path: "artist").appending(path: clean).appending(path: "setlists")
        return buildRequest(url: url, key: key, language: language)
    }

    nonisolated static func searchArtistRequest(artist: String, key: String, language: String, endpoint: URL) -> URLRequest? {
        var components = URLComponents(url: endpoint.appending(path: "search").appending(path: "artists"), resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "artistName", value: artist),
            URLQueryItem(name: "sort", value: "relevance"),
        ]
        guard let url = components?.url else { return nil }
        return buildRequest(url: url, key: key, language: language)
    }

    private nonisolated static func buildRequest(url: URL, key: String, language: String) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(language, forHTTPHeaderField: "Accept-Language")
        return request
    }

    nonisolated static func parseArtistMBID(_ data: Data, matching foldedArtist: String) -> String? {
        guard let reply = try? JSONDecoder().decode(ArtistSearch.self, from: data),
              let items = reply.artist else { return nil }
        guard let exact = items.first(where: { Fuzzy.fold($0.name) == foldedArtist }) else { return nil }
        return ID3.uuid(exact.mbid)
    }

    nonisolated static func parseLatest(_ data: Data, now: Date = Date()) -> Show?? {
        guard let reply = try? JSONDecoder().decode(SetlistsReply.self, from: data),
              let entries = reply.setlist else { return nil }

        let horizon = now.addingTimeInterval(window)
        var fallback: Show?

        for entry in entries {
            guard let show = buildShow(entry) else { continue }
            if let date = show.date, date > horizon {
                if fallback == nil { fallback = show }
                continue
            }
            return .some(show)
        }

        return .some(fallback)
    }

    private nonisolated static func buildShow(_ entry: SetlistsReply.Entry) -> Show? {
        guard let rawSets = entry.sets?.set, !rawSets.isEmpty else { return nil }

        var groups: [Group] = []
        var number = 0
        var songID = 0
        let multiMain = rawSets.filter { $0.encore == nil && ($0.name ?? "").isEmpty }.count > 1
        var mainIndex = 0

        for rawSet in rawSets {
            guard let rawSongs = rawSet.song, !rawSongs.isEmpty else { continue }

            var songs: [Song] = []
            songs.reserveCapacity(rawSongs.count)

            for rawSong in rawSongs {
                let title = (rawSong.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { continue }

                let tape = rawSong.tape == true
                let assigned: Int?
                if tape {
                    assigned = nil
                } else {
                    number += 1
                    assigned = number
                }

                var notes: [String] = []
                if let cover = rawSong.cover?.name?.trimmingCharacters(in: .whitespacesAndNewlines), !cover.isEmpty {
                    notes.append("\(cover) cover")
                }
                if let guest = rawSong.with?.name?.trimmingCharacters(in: .whitespacesAndNewlines), !guest.isEmpty {
                    notes.append("with \(guest)")
                }
                if let info = rawSong.info?.trimmingCharacters(in: .whitespacesAndNewlines), !info.isEmpty {
                    notes.append(info)
                }
                if tape {
                    notes.append("tape")
                }

                songID += 1
                songs.append(Song(
                    id: songID,
                    number: assigned,
                    name: title,
                    detail: notes.isEmpty ? nil : notes.joined(separator: " \u{00B7} "),
                    tape: tape
                ))
            }

            guard !songs.isEmpty else { continue }

            let title = groupTitle(rawSet.name, encore: rawSet.encore, multiMain: multiMain, mainIndex: &mainIndex)
            groups.append(Group(id: groups.count, name: title, songs: songs))
        }

        guard !groups.isEmpty else { return nil }

        let dateText = (entry.eventDate ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let date = parseDate(dateText)
        let venue = (entry.venue?.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let location = formatLocation(entry.venue?.city)
        let tour = entry.tour?.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let info = entry.info?.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = entry.url.flatMap(LastFM.secure)

        return Show(
            artist: (entry.artist?.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            date: date,
            dateText: dateText,
            venue: venue,
            location: location,
            tour: tour?.isEmpty == false ? tour : nil,
            info: info?.isEmpty == false ? info : nil,
            url: url,
            sets: groups
        )
    }

    private nonisolated static func groupTitle(_ rawName: String?, encore: Int?, multiMain: Bool, mainIndex: inout Int) -> String {
        let cleaned = (rawName ?? "").trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":")))
        if let encore {
            if !cleaned.isEmpty { return cleaned }
            return encore > 1 ? "Encore \(encore)" : "Encore"
        }
        if !cleaned.isEmpty { return cleaned }
        if multiMain {
            mainIndex += 1
            return "Set \(mainIndex)"
        }
        return ""
    }

    private nonisolated static func formatLocation(_ city: SetlistsReply.Entry.Venue.City?) -> String {
        guard let city else { return "" }
        var parts: [String] = []
        let cityName = (city.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !cityName.isEmpty { parts.append(cityName) }

        let countryCode = (city.country?.code ?? "").uppercased()
        let stateCode = (city.stateCode ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !stateCode.isEmpty, stateCode.caseInsensitiveCompare(cityName) != .orderedSame, ["US", "CA", "BR", "AU"].contains(countryCode) {
            parts.append(stateCode)
        }

        let countryName = (city.country?.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !countryName.isEmpty { parts.append(countryName) }
        return parts.joined(separator: ", ")
    }

    nonisolated static func parseDate(_ text: String) -> Date? {
        let parts = text.split(separator: "-")
        guard parts.count == 3, let day = Int(parts[0]), let month = Int(parts[1]), let year = Int(parts[2]),
              (1...31).contains(day), (1...12).contains(month), (1900...2200).contains(year) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: year, month: month, day: day))
    }

    nonisolated static func formatDate(_ show: Show, locale: Locale = .current) -> String {
        guard let date = show.date else { return show.dateText }
        // Format date-only UTC values in UTC to prevent off-by-one day shifts in western time zones.
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale)
        style.timeZone = TimeZone(secondsFromGMT: 0)!
        return date.formatted(style)
    }

    nonisolated static func failure(_ status: Int) -> String {
        switch status {
        case 401, 403: "setlist.fm refused the API key."
        case 429: "setlist.fm rate limit reached. Try again soon."
        default: "Could not load setlist."
        }
    }
}
