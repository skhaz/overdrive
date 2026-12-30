import Foundation
import Testing
@testable import Overdrive

private final class SetlistStub: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private var _artistStatus = 200
    private var _artistBody: Data = SetlistStub.artistReply([("Metallica", "65f4f0c5-ef9e-490c-aee3-909e7ae6b2ab")])
    private var _setlistStatus = 200
    private var _setlistHeaders: [String: String] = [:]
    private var _setlistBody: Data = SetlistStub.setlistReply()
    private var _fail = false
    private var _wait: Duration = .zero

    var requests: [URLRequest] { lock.withLock { _requests } }

    func answer(
        artistStatus: Int = 200,
        artistBody: Data? = nil,
        setlistStatus: Int = 200,
        setlistHeaders: [String: String] = [:],
        setlistBody: Data? = nil,
        fail: Bool = false,
        wait: Duration = .zero
    ) {
        lock.withLock {
            _artistStatus = artistStatus
            if let artistBody { _artistBody = artistBody }
            _setlistStatus = setlistStatus
            _setlistHeaders = setlistHeaders
            if let setlistBody { _setlistBody = setlistBody }
            _fail = fail
            _wait = wait
        }
    }

    static func artistReply(_ artists: [(name: String, mbid: String)]) -> Data {
        let items = artists.map { ["name": $0.name, "mbid": $0.mbid] }
        return try! JSONSerialization.data(withJSONObject: ["artist": items])
    }

    static func setlistReply(_ entries: [[String: Any]]? = nil) -> Data {
        let list = entries ?? [[
            "eventDate": "21-11-2026",
            "artist": ["name": "Metallica"],
            "venue": [
                "name": "Mohegan Sun Arena",
                "city": [
                    "name": "Uncasville",
                    "stateCode": "CT",
                    "country": ["code": "US", "name": "United States"],
                ],
            ],
            "tour": ["name": "M72 World Tour"],
            "sets": [
                "set": [
                    [
                        "song": [
                            ["name": "The Ecstasy of Gold", "tape": true, "cover": ["name": "Ennio Morricone"]],
                            ["name": "Whiplash"],
                            ["name": "Whiskey in the Jar", "cover": ["name": "Thin Lizzy"], "info": "acoustic"],
                        ],
                    ],
                    [
                        "encore": 1,
                        "song": [
                            ["name": "Enter Sandman", "with": ["name": "Guest"]],
                        ],
                    ],
                ],
            ],
            "info": "Recorded live.",
            "url": "https://setlist.invalid/setlist/metallica/2026/show.html",
        ]]
        return try! JSONSerialization.data(withJSONObject: ["setlist": list])
    }

    var transport: Setlist.Transport {
        { [self] request in
            let (artistStatus, artistBody, setlistStatus, setlistHeaders, setlistBody, fail, wait) = lock.withLock {
                _requests.append(request)
                return (_artistStatus, _artistBody, _setlistStatus, _setlistHeaders, _setlistBody, _fail, _wait)
            }
            if wait > .zero { try? await Task.sleep(for: wait) }
            if fail { throw URLError(.notConnectedToInternet) }

            let isSearch = request.url?.path.contains("/search/artists") == true
            let status = isSearch ? artistStatus : setlistStatus
            let body = isSearch ? artistBody : setlistBody
            let headers = isSearch ? [:] : setlistHeaders
            return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
        }
    }
}

private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval
    private var _sleeps: [TimeInterval] = []

    init(_ start: TimeInterval = 1_798_600_000) {
        current = start
    }

    var now: Date { lock.withLock { Date(timeIntervalSince1970: current) } }
    var sleeps: [TimeInterval] { lock.withLock { _sleeps } }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { current += seconds }
    }

    func sleep(_ seconds: TimeInterval) async throws {
        try Task.checkCancellation()
        lock.withLock {
            _sleeps.append(seconds)
            current += seconds
        }
    }
}

@MainActor
struct SetlistTests {
    private nonisolated static let endpoint = URL(string: "https://setlist.invalid/rest/1.0")!
    private nonisolated static let metallicaMBID = "65f4f0c5-ef9e-490c-aee3-909e7ae6b2ab"
    private let stub = SetlistStub()

    private func model(
        key: String = "secret-value",
        mbid: (@Sendable (URL) -> String?)? = { _ in SetlistTests.metallicaMBID },
        spacing: TimeInterval = 0,
        dailyLimit: Int = Setlist.dailyLimit,
        quota: URL? = nil,
        clock: FakeClock = FakeClock(),
        language: String = "en"
    ) -> Setlist {
        var configuration = Setlist.Configuration()
        configuration.endpoint = Self.endpoint
        configuration.file = nil
        configuration.quota = quota
        configuration.transport = stub.transport
        configuration.language = language
        configuration.spacing = spacing
        configuration.dailyLimit = dailyLimit
        configuration.now = { clock.now }
        configuration.sleep = { try await clock.sleep($0) }
        configuration.mbid = mbid ?? { _ in nil }
        let setlist = Setlist(configuration)
        setlist.save(key)
        return setlist
    }

    private func lastFM(user: String) -> LastFM {
        let folder = FileManager.default.temporaryDirectory.appending(path: "setlist-\(UUID().uuidString)")
        var configuration = LastFM.Configuration()
        configuration.endpoint = URL(string: "https://lastfm.invalid/")!
        configuration.credentials = folder.appending(path: "lastfm.plist")
        configuration.store = folder.appending(path: "Scrobbles.plist")
        configuration.monitor = false
        configuration.key = "key"
        configuration.secret = "secret"
        let lastFM = LastFM(configuration)
        lastFM.user = user
        return lastFM
    }

    private func track(_ artist: String, _ title: String = "Song") -> Track {
        Track(url: URL(fileURLWithPath: "/m/\(artist)/\(title).mp3"), title: title, artist: artist, album: "Album", number: 1, disc: 1, albumArtist: "", year: 2000, duration: 200, albumID: "x")
    }

    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<300 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("the tab never settled")
    }

    @Test func parsesTheLatestNonEmptyShowAndNumbersLiveSongsOnly() throws {
        let futureEmpty: [String: Any] = ["eventDate": "30-12-2027", "sets": ["set": []]]
        let futureFilled: [String: Any] = ["eventDate": "30-12-2027", "sets": ["set": [["song": [["name": "Predicted"]]]]]]
        let pastEmpty: [String: Any] = ["eventDate": "01-12-2026", "sets": ["set": [["song": []]]]]
        let real: [String: Any] = [
            "eventDate": "21-11-2026",
            "artist": ["name": "Metallica"],
            "venue": [
                "name": "Mohegan Sun Arena",
                "city": [
                    "name": "Uncasville",
                    "stateCode": "CT",
                    "country": ["code": "US", "name": "United States"],
                ],
            ],
            "tour": ["name": "M72 World Tour"],
            "sets": [
                "set": [
                    [
                        "song": [
                            ["name": "The Ecstasy of Gold", "tape": true, "cover": ["name": "Ennio Morricone"]],
                            ["name": "Whiplash"],
                            ["name": "Whiskey in the Jar", "cover": ["name": "Thin Lizzy"], "info": "acoustic"],
                        ],
                    ],
                    [
                        "encore": 1,
                        "song": [
                            ["name": "Enter Sandman", "with": ["name": "Guest"]],
                        ],
                    ],
                ],
            ],
            "info": "Recorded live.",
            "url": "https://setlist.invalid/setlist/metallica/2026/show.html",
        ]
        let now = try #require(Setlist.parseDate("30-12-2026"))
        let parsed = try #require(Setlist.parseLatest(SetlistStub.setlistReply([futureEmpty, futureFilled, pastEmpty, real]), now: now))
        let show = try #require(parsed)

        #expect(show.artist == "Metallica")
        #expect(show.dateText == "21-11-2026")
        #expect(show.venue == "Mohegan Sun Arena")
        #expect(show.location == "Uncasville, CT, United States")
        #expect(show.tour == "M72 World Tour")
        #expect(show.info == "Recorded live.")
        #expect(show.url?.absoluteString == "https://setlist.invalid/setlist/metallica/2026/show.html")
        #expect(show.sets.count == 2)
        #expect(show.sets[0].name.isEmpty)
        #expect(show.sets[0].songs.map(\.number) == [nil, 1, 2])
        #expect(show.sets[0].songs[0].tape)
        #expect(show.sets[0].songs[0].detail == "Ennio Morricone cover \u{00B7} tape")
        #expect(show.sets[0].songs[2].detail == "Thin Lizzy cover \u{00B7} acoustic")
        #expect(show.sets[1].name == "Encore")
        #expect(show.sets[1].songs[0].number == 3)
        #expect(show.sets[1].songs[0].detail == "with Guest")
    }

    @Test func dateFormattingStaysOnTheCalendarDayInWesternTimeZones() throws {
        let now = try #require(Setlist.parseDate("30-12-2026"))
        let parsed = try #require(Setlist.parseLatest(SetlistStub.setlistReply(), now: now))
        let show = try #require(parsed)
        let formatted = Setlist.formatDate(show, locale: Locale(identifier: "en_US"))

        #expect(formatted == "Nov 21, 2026")
    }

    @Test func requestCarriesAPIKeyAcceptAndSupportedLanguage() throws {
        let request = try #require(Setlist.artistSetlistsRequest(mbid: Self.metallicaMBID, key: "secret-value", language: Setlist.language("pt-BR"), endpoint: Self.endpoint))

        #expect(request.httpMethod == "GET")
        #expect(request.url?.absoluteString == "https://setlist.invalid/rest/1.0/artist/\(Self.metallicaMBID)/setlists")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "secret-value")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Accept-Language") == "pt")
        #expect(Setlist.language("ja-JP") == "en")
    }

    @Test func theTabExistsOnlyWithItsOwnKey() {
        let keyed = model()
        let empty = Setlist(Setlist.Configuration(endpoint: Self.endpoint, file: nil, quota: nil, transport: stub.transport))
        let curious = Curiosity(Curiosity.Configuration(endpoint: URL(string: "https://curiosity.invalid/")!, file: nil))
        curious.save("k")

        #expect(Similar(lastFM: lastFM(user: ""), setlist: empty).tabs == [.lyrics])
        #expect(Similar(lastFM: lastFM(user: ""), setlist: keyed).tabs == [.lyrics, .setlist])
        #expect(Similar(lastFM: lastFM(user: "me"), curiosity: curious, setlist: keyed).tabs == [.lyrics, .similar, .curiosity, .setlist])
    }

    @Test func usesMBIDDirectlyInOneRequestAndCachesAcrossArtists() async {
        let setlist = model()
        let similar = Similar(lastFM: lastFM(user: ""), setlist: setlist)
        similar.show(track("Metallica", "One"))
        similar.select(.setlist)
        await settle { !setlist.loading }

        #expect(stub.requests.count == 1)
        #expect(stub.requests[0].url?.path.hasSuffix("/artist/\(Self.metallicaMBID)/setlists") == true)
        #expect(setlist.concert?.venue == "Mohegan Sun Arena")

        similar.show(track("Metallica", "Two"))
        #expect(similar.tab == .setlist)
        #expect(stub.requests.count == 1)

        similar.show(track("Slayer", "Raining Blood"))
        #expect(similar.tab == .lyrics)
        similar.show(track("Metallica", "Three"))
        similar.select(.setlist)
        await settle { !setlist.loading }

        #expect(stub.requests.count == 1, "returning to an artist already loaded spends zero requests")
        #expect(setlist.concert?.venue == "Mohegan Sun Arena")
    }

    @Test func fallsBackToExactArtistSearchWhenTrackHasNoMBID() async {
        let misfitsMBID = "936addc3-91aa-49de-8ec0-0dc186de151f"
        stub.answer(artistBody: SetlistStub.artistReply([
            ("Whiskey Misfits", "79ced298-ba69-4dae-af7e-0b8c0f205a69"),
            ("Misfits", misfitsMBID),
        ]))
        let clock = FakeClock()
        let setlist = model(mbid: nil, spacing: 0.55, clock: clock)
        setlist.show(track("Misfits"))
        setlist.load()
        await settle { !setlist.loading }

        #expect(stub.requests.count == 2)
        #expect(stub.requests[0].url?.path.hasSuffix("/search/artists") == true)
        #expect(stub.requests[1].url?.path.hasSuffix("/artist/\(misfitsMBID)/setlists") == true)
        #expect(clock.sleeps.count == 1 && abs(clock.sleeps[0] - 0.55) < 0.001, "the second request waits for the per-second spacing gate")

        setlist.reload()
        await settle { !setlist.loading }
        #expect(stub.requests.count == 3, "reload reuses the resolved MBID and skips the artist search")
    }

    @Test func substringOnlyArtistSearchDoesNotPickAWrongBand() async {
        stub.answer(artistBody: SetlistStub.artistReply([
            ("Whiskey Misfits", "79ced298-ba69-4dae-af7e-0b8c0f205a69"),
        ]))
        let setlist = model(mbid: nil)
        setlist.show(track("Misfits"))
        setlist.load()
        await settle { !setlist.loading }

        #expect(stub.requests.count == 1)
        #expect(setlist.concert == nil)
        #expect(setlist.note == Setlist.none)
    }

    @Test func enforcesDailyQuotaAcrossLaunchesAndExpiresAfterOneDay() async {
        let folder = FileManager.default.temporaryDirectory.appending(path: "setlist-quota-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let quota = folder.appending(path: "SetlistQuota.plist")
        let clock = FakeClock()

        let first = model(dailyLimit: 2, quota: quota, clock: clock)
        first.show(track("Band A"))
        first.load()
        await settle { !first.loading }
        first.show(track("Band B"))
        first.load()
        await settle { !first.loading }
        Persist.flush()

        #expect(stub.requests.count == 2)

        let second = model(dailyLimit: 2, quota: quota, clock: clock)
        second.show(track("Band C"))
        second.load()
        await settle { !second.loading }

        #expect(stub.requests.count == 2, "a new launch respects the persisted daily quota")
        #expect(second.note == Setlist.dailyExceeded)

        clock.advance(Setlist.window + 1)
        second.reload()
        await settle { !second.loading }

        #expect(stub.requests.count == 3, "expired timestamps leave the 24-hour window")
        #expect(second.concert != nil)
    }

    @Test func rateLimit429BackoffAndErrorHandling() async {
        let clock = FakeClock()
        stub.answer(setlistStatus: 429, setlistHeaders: ["Retry-After": "12"])
        let setlist = model(spacing: 0.55, clock: clock)
        setlist.show(track("Metallica"))
        setlist.load()
        await settle { !setlist.loading }

        #expect(setlist.note == "setlist.fm rate limit reached. Try again soon.")
        #expect(setlist.concert == nil)

        stub.answer(setlistStatus: 200)
        setlist.reload()
        await settle { !setlist.loading }

        #expect(clock.sleeps.contains { abs($0 - 12) < 0.001 }, "Retry-After backoff delays the next request")
        #expect(setlist.concert != nil)
    }

    @Test(arguments: [(401, "setlist.fm refused the API key."), (403, "setlist.fm refused the API key."), (500, "Could not load setlist.")])
    func statusFailuresReportReasonAndAreNotCached(status: Int, message: String) async {
        stub.answer(setlistStatus: status)
        let setlist = model()
        setlist.show(track("Metallica"))
        setlist.load()
        await settle { !setlist.loading }

        #expect(setlist.note == message)
        #expect(setlist.concert == nil)

        stub.answer(setlistStatus: 200)
        setlist.load()
        await settle { !setlist.loading }
        #expect(setlist.concert != nil)
        #expect(stub.requests.count == 2)
    }

    @Test func aNewArtistDropsLateAnswerAndRemovingKeyHidesTab() async throws {
        stub.answer(wait: .milliseconds(80))
        let setlist = model()
        let similar = Similar(lastFM: lastFM(user: ""), setlist: setlist)
        similar.show(track("Old"))
        similar.select(.setlist)
        await settle { stub.requests.count == 1 }

        similar.show(track("New"))
        #expect(similar.tab == .lyrics)
        #expect(!setlist.loading)
        try await Task.sleep(for: .milliseconds(160))
        #expect(setlist.concert == nil)

        similar.select(.setlist)
        setlist.remove()
        #expect(similar.tabs == [.lyrics])
        #expect(similar.face == .lyrics)
    }

    @Test func theKeyLivesInItsOwnFileAndNeverInTheLog() throws {
        let records = logRecords
        let folder = FileManager.default.temporaryDirectory.appending(path: "setlist-key-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "setlistfm.plist")
        var configuration = Setlist.Configuration()
        configuration.endpoint = Self.endpoint
        configuration.file = file
        configuration.quota = nil
        configuration.transport = stub.transport
        let marker = "unique-\(UUID().uuidString)"

        Setlist(configuration).save("  \(marker)\n")
        #expect(Setlist(configuration).key == marker)
        #expect(records.find("setlist", "key saved"))
        #expect(!records.contains(marker), "the key never goes to the log")

        Setlist(configuration).remove()
        #expect(Setlist(configuration).key.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aBlankKeyIsNotAKey() {
        let setlist = model(key: "   ")
        #expect(!setlist.available)
    }

    @Test func cancellingDuringSpacingWaitSpendsNoQuota() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "setlist-cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let quota = folder.appending(path: "SetlistQuota.plist")
        let clock = FakeClock()
        let entered = NSLock()
        nonisolated(unsafe) var waiting = false

        var configuration = Setlist.Configuration()
        configuration.endpoint = Self.endpoint
        configuration.file = nil
        configuration.quota = quota
        configuration.transport = stub.transport
        configuration.spacing = 10
        configuration.dailyLimit = 2
        configuration.now = { clock.now }
        configuration.sleep = { seconds in
            entered.withLock { waiting = true }
            try await Task.sleep(for: .seconds(seconds))
        }
        configuration.mbid = { _ in SetlistTests.metallicaMBID }
        let setlist = Setlist(configuration)
        setlist.save("secret-value")

        setlist.show(track("Band 1"))
        setlist.load()
        await settle { !setlist.loading }
        #expect(stub.requests.count == 1)

        setlist.show(track("Band 2"))
        setlist.load()
        await settle { entered.withLock { waiting } }
        setlist.show(track("Band 3"))
        try await Task.sleep(for: .milliseconds(50))
        Persist.flush()

        #expect(stub.requests.count == 1, "switching artists while waiting for spacing cancels before sending")
        let stored = Persist.read([Double].self, from: quota) ?? []
        #expect(stored.count == 1, "a cancelled wait spends no daily quota slot")
    }
}

#if DEBUG
private let setlistOptimized = false
#else
private let setlistOptimized = true
#endif

@MainActor
@Suite(.enabled(if: setlistOptimized, "run with swift test -c release"))
struct SetlistCostTests {
    @Test func tabsLookupIsConstantTime() {
        let folder = FileManager.default.temporaryDirectory.appending(path: "setlist-cost-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var lfmConfig = LastFM.Configuration()
        lfmConfig.endpoint = URL(string: "https://lastfm.invalid/")!
        lfmConfig.credentials = folder.appending(path: "lastfm.plist")
        lfmConfig.store = folder.appending(path: "Scrobbles.plist")
        lfmConfig.monitor = false
        let lfm = LastFM(lfmConfig)
        lfm.user = "tester"

        let curiosity = Curiosity(Curiosity.Configuration(endpoint: URL(string: "https://curiosity.invalid/")!, file: nil))
        curiosity.save("k")
        let setlist = Setlist(Setlist.Configuration(endpoint: URL(string: "https://setlist.invalid/rest/1.0")!, file: nil, quota: nil))
        setlist.save("k")
        let similar = Similar(lastFM: lfm, curiosity: curiosity, setlist: setlist)

        _ = similar.tabs
        var total = 0
        let start = ContinuousClock.now
        for _ in 0..<100_000 { total &+= similar.tabs.count }
        let elapsed = start.duration(to: .now)
        #expect(total == 400_000)
        #expect(elapsed < .milliseconds(100), "100,000 Similar.tabs lookups took \(elapsed)")
    }

    @Test func parsingSetlistResponseIsFast() throws {
        let payload = SetlistStub.setlistReply()
        let now = try #require(Setlist.parseDate("30-12-2026"))
        var count = 0
        let start = ContinuousClock.now
        for _ in 0..<1_000 {
            if let show = Setlist.parseLatest(payload, now: now) ?? nil { count += show.sets.count }
        }
        let elapsed = start.duration(to: .now)
        #expect(count == 2_000)
        #expect(elapsed < .seconds(1), "1,000 parses took \(elapsed)")
    }
}
