import AVFoundation
import OpenVideo
import UIKit
import XCTest

/// An ad runs in its own player. Its end must not count as the end of the video.
final class PlaylistAdvanceTests: XCTestCase {
    private var window: UIWindow?

    override func setUp() {
        super.setUp()
        OpenVideo.resetForTests()
        StubProtocol.reset()
        URLProtocol.registerClass(StubProtocol.self)
    }

    override func tearDown() {
        window = nil
        URLProtocol.unregisterClass(StubProtocol.self)
        OpenVideo.resetForTests()
        super.tearDown()
    }

    @MainActor
    func testOnlyTheContentItemEndsTheVideo() async throws {
        try await OpenVideo.configure(domain: "example.com")
        let probe = StartProbe()
        let player = OpenVideoPlayerView(playlistId: "list")
        player.delegate = probe
        show(player)
        await fulfillment(of: [probe.start], timeout: 30)
        let layer = try XCTUnwrap(player.layer.sublayers?.compactMap { $0 as? AVPlayerLayer }.first)
        let content = try XCTUnwrap(layer.player?.currentItem)

        let adItem = AVPlayerItem(url: URL(fileURLWithPath: "/ad.mp4"))
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: adItem)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(StubProtocol.playedIds, ["first"])
        XCTAssertTrue(StubProtocol.events.isDisjoint(with: ["viewed_end", "completed"]))

        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: content)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(StubProtocol.playedIds, ["first", "second"])
        XCTAssertTrue(StubProtocol.events.isSuperset(of: ["viewed_end", "completed"]))
    }

    @MainActor
    private func show(_ player: OpenVideoPlayerView) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let controller = UIViewController()
        player.frame = CGRect(x: 0, y: 0, width: 390, height: 220)
        controller.view.addSubview(player)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        self.window = window
    }
}

private final class StartProbe: OpenVideoPlayerDelegate {
    let start: XCTestExpectation = {
        let start = XCTestExpectation(description: "first video started")
        start.assertForOverFulfill = false
        return start
    }()

    func openVideoPlayerDidStartContent(_ player: OpenVideoPlayerView) { start.fulfill() }
    func openVideoPlayer(_ player: OpenVideoPlayerView, didFail error: Error) {
        XCTFail("player failed: \(error)")
        start.fulfill()
    }
    func openVideoPlayerDidHitPreviewLimit(_ player: OpenVideoPlayerView, watchURL: URL) {}
}

/// Answers the config, playlist, play and pixel requests locally. Ads are off.
private final class StubProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _playedIds: [String] = []
    private static var _events: Set<String> = []

    static var playedIds: [String] { lock.withLock { _playedIds } }
    static var events: Set<String> { lock.withLock { _events } }
    static func reset() { lock.withLock { _playedIds = []; _events = [] } }

    override class func canInit(with request: URLRequest) -> Bool {
        ["open.video", "videosvc.ezoic.com", "g.ezoic.net"].contains(request.url?.host)
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.body(for: url).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(for url: URL) -> String {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String { items.first { $0.name == name }?.value ?? "" }
        switch url.path {
        case "/api/sdk/config":
            return """
            {"domain_id":193293,"channel":{"id":1,"slug":"c"},"ads":{"enabled":false,"adBreakGapSeconds":420},\
            "pixels":{"insert_method":"sdk_ios"},"premium":{"mode":"preview_cta"}}
            """
        case "/play":
            let id = value("videoID")
            lock.withLock { _playedIds.append(id) }
            return #"{"video":"\#(id)","duration":60000,"src":"file:///\#(id).m3u8"}"#
        case let path where path.hasPrefix("/api/playlist/"):
            return #"[{"videoContentId":"first"},{"videoContentId":"second"}]"#
        case let path where path.hasSuffix("grapefruit.gif"):
            if let data = Data(base64Encoded: value("v")),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let events = json["data"] as? [[String: Any]] {
                lock.withLock { _events.formUnion(events.compactMap { $0["name"] as? String }) }
            }
            return ""
        default:
            return ""
        }
    }
}
