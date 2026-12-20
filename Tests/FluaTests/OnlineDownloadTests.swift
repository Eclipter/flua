import AVFoundation
import Foundation

private final class PreviewRangeProtocol: URLProtocol {
    private static let video = try! Data(contentsOf: URL(fileURLWithPath:
        "Sources/Flua/Resources/OnlinePreviews/isorepublic-sky-before-dawn-preview.mp4"))
    static let stalled = DispatchSemaphore(value: 0)
    static let stopped = DispatchSemaphore(value: 0)

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "preview.example" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { fatalError("Missing preview URL") }
        if url.path == "/stall.mp4" {
            Self.stalled.signal()
            return
        }
        let range = request.value(forHTTPHeaderField: "Range")!
        let endpoints = range.dropFirst("bytes=".count).split(separator: "-").compactMap { Int($0) }
        precondition(endpoints.count == 2)
        let start = endpoints[0], end = endpoints[1]
        let isOverBudget = url.path == "/over-budget.mp4"
        if isOverBudget { precondition(start == 0 && end == 1, "The preview requested bytes beyond its budget") }
        let length = isOverBudget ? 12_000_001 : Self.video.count
        let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: [
            "Content-Range": "bytes \(start)-\(end)/\(length)", "Content-Length": "\(end - start + 1)"
        ])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.video[start...end])
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        if request.url?.path == "/stall.mp4" { Self.stopped.signal() }
    }
}

private final class PreviewFileManager: FileManager, @unchecked Sendable {
    enum PausedOperation { case create, remove }

    let started = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    private let root: URL
    private let pausedOperation: PausedOperation?

    init(root: URL, pausedOperation: PausedOperation? = nil) {
        self.root = root
        self.pausedOperation = pausedOperation
    }

    override var temporaryDirectory: URL { root }

    override func createDirectory(at url: URL, withIntermediateDirectories: Bool,
                                  attributes: [FileAttributeKey: Any]? = nil) throws {
        check(.create)
        try super.createDirectory(at: url, withIntermediateDirectories: withIntermediateDirectories, attributes: attributes)
    }

    override func createFile(atPath path: String, contents: Data?, attributes: [FileAttributeKey: Any]? = nil) -> Bool {
        precondition(!Thread.isMainThread, "The preview opened its input file on the main thread")
        return super.createFile(atPath: path, contents: contents, attributes: attributes)
    }

    override func removeItem(at url: URL) throws {
        check(.remove)
        try super.removeItem(at: url)
    }

    private func check(_ operation: PausedOperation) {
        precondition(!Thread.isMainThread, "Preview directory I/O blocked the main thread")
        if pausedOperation == operation {
            started.signal()
            precondition(resume.wait(timeout: .now() + 10) == .success, "Main actor could not respond during preview I/O")
        }
    }
}

private enum StubURLMode: Equatable {
    case success
    case failure
    case redirect
    case trustedVimeoRedirect
    case pageRedirect
    case thumbnailRedirect(URL)
    case stall
}

private final class StubURLProtocol: URLProtocol {
    static var mode: StubURLMode = .success
    static var stopped = false
    static var pageHTML: String?
    static var statusCode: Int?
    static var contentLength: Int?
    static var requests: [URL] = []
    static var cachePolicies: [URLRequest.CachePolicy] = []
    static let responseData = Data("self-contained video bytes".utf8)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.append(request.url!)
        Self.cachePolicies.append(request.cachePolicy)
        if request.url?.host == "cutestockfootage.com" {
            if Self.mode == .stall { return }
            if Self.mode == .pageRedirect {
                let target = URL(string: "https://untrusted.example/page")!
                let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil,
                                               headerFields: ["Location": target.absoluteString])!
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
                return
            }
            let status = Self.statusCode ?? (Self.mode == .failure ? 503 : 200)
            let body = Data((Self.pageHTML ?? "").utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Length": String(Self.contentLength ?? body.count)])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if Self.mode != .failure { client?.urlProtocol(self, didLoad: body) }
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        switch Self.mode {
        case .stall:
            return
        case .redirect:
            let target = URL(string: "https://untrusted.example/video.mp4")!
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil,
                                           headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target),
                                redirectResponse: response)
        case .trustedVimeoRedirect where request.url?.host == "player.vimeo.com":
            let target = URL(string: "https://vod-progressive-ak.vimeocdn.com/video.mp4")!
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil,
                                           headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target),
                                redirectResponse: response)
        case .thumbnailRedirect(let target) where request.url?.host == "nps.gov":
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil,
                                           headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        case .success, .failure, .trustedVimeoRedirect, .pageRedirect, .thumbnailRedirect:
            let status = Self.statusCode ?? (Self.mode == .failure ? 503 : 200)
            let body = Self.responseData
            let length = Self.contentLength ?? body.count
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Length": String(length)])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            switch Self.mode {
            case .success, .thumbnailRedirect: client?.urlProtocol(self, didLoad: body)
            default: break
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() { Self.stopped = true }
}

enum OnlineWallpaperItems {
    static let pageURL = URL(string: "https://cutestockfootage.com/stock-footage/11801/white-particles-slowly-falling-black-background/")!
    static let all = [
        OnlineWallpaper(
            id: "test-video", title: "Test video", sourceName: "NASA SVS",
            sourceURL: URL(string: "https://source.example/item")!, creator: "Test creator",
            licenseName: "CC0", licenseURL: URL(string: "https://source.example/license")!,
            modificationNotice: nil, thumbnailURL: URL(string: "https://svs.gsfc.nasa.gov/thumb.jpg")!,
            previewURL: URL(string: "https://source.example/preview.mp4")!,
            downloadRoute: .direct(URL(string: "https://download.example/video.mp4")!), fileExtension: "mp4"),
        OnlineWallpaper(
            id: "cute-stock-footage-test", title: "Test Cute video", sourceName: "Cute Stock Footage",
            sourceURL: pageURL, creator: "Test creator", licenseName: "CC BY 4.0",
            licenseURL: URL(string: "https://creativecommons.org/licenses/by/4.0/")!, modificationNotice: nil,
            thumbnailURL: URL(string: "https://cutestockfootage.com/thumb.jpg")!,
            previewURL: URL(string: "https://source.example/preview.mp4")!,
            downloadRoute: .cuteStockFootage(pageURL: pageURL, videoID: "501489629"), fileExtension: "mp4")
    ]
}

@main struct OnlineDownloadTests {
    @MainActor
    static func main() async throws {
        precondition(HTTPByteContentRange.parse("bytes 0-255/4096") == HTTPByteContentRange(start: 0, end: 255, total: 4096))
        precondition(HTTPByteContentRange.parse("bytes 0-1/*") == nil)
        precondition(HTTPByteContentRange.parse("bytes 0-256/256") == nil)
        precondition(OnlineWallpaperPreviewMode.boundedRange(maximumBytes: 12_000_000, maximumDuration: 2).isValid)
        precondition(!OnlineWallpaperPreviewMode.boundedRange(maximumBytes: 50_000_000, maximumDuration: 2).isValid)
        let mergedPreviewSpans = OnlinePreviewByteSpan.merged([
            try OnlinePreviewByteSpan(start: 8, endExclusive: 20),
            try OnlinePreviewByteSpan(start: 0, endExclusive: 10)
        ])
        let expectedMergedPreviewSpans = [try OnlinePreviewByteSpan(start: 0, endExclusive: 20)]
        precondition(mergedPreviewSpans == expectedMergedPreviewSpans)
        let uncoveredPreviewSpans = try OnlinePreviewByteSpan.uncovered(
            [OnlinePreviewByteSpan(start: 0, endExclusive: 30)],
            by: [OnlinePreviewByteSpan(start: 0, endExclusive: 10),
                 OnlinePreviewByteSpan(start: 20, endExclusive: 30)])
        let expectedUncoveredPreviewSpans = [try OnlinePreviewByteSpan(start: 10, endExclusive: 20)]
        precondition(uncoveredPreviewSpans == expectedUncoveredPreviewSpans)
        do { _ = try OnlinePreviewByteSpan(start: 2, endExclusive: 2); fatalError("Accepted an empty byte span") }
        catch OnlineWallpaperError.previewUnavailable { }
        try await verifyRangePreview()
        let item = OnlineWallpaperItems.all[0]
        try item.validate()
        let cuteItem = OnlineWallpaperItems.all[1]
        try cuteItem.validate()
        var cataloguedCute = cuteItem
        cataloguedCute.id = "cuteStockFootage:11801:white-particles-slowly-falling-black-background"
        cataloguedCute.thumbnailURL = URL(string: "https://cutestockfootage.com/thumb.jpg")!
        cataloguedCute.previewURL = URL(string: "https://cutestockfootage.com/preview.mp4")!
        precondition(cataloguedCute.catalogItemID == cuteItem.id)
        try cataloguedCute.validate()

        var coffeeClip = cuteItem
        coffeeClip.id = "cuteStockFootage:9592:brewing-coffee-beverage"
        coffeeClip.title = "Brewing Coffee Beverage"
        let coffeePage = URL(string: "https://cutestockfootage.com/brewing-coffee-beverage/")!
        coffeeClip.thumbnailURL = URL(string: "https://cutestockfootage.com/wp-content/uploads/2019/05/1037643185_1920x1080.jpg")!
        coffeeClip.previewURL = coffeeClip.thumbnailURL
        coffeeClip.sourceURL = coffeePage
        coffeeClip.downloadRoute = .cuteStockFootage(pageURL: coffeePage, videoID: "828476659")
        try coffeeClip.validate()

        var unsafeCuteClip = coffeeClip
        let traversalPage = URL(string: "https://cutestockfootage.com/%2e%2e/%2e%2e/wp-json/wp/v2/posts")!
        unsafeCuteClip.sourceURL = traversalPage
        unsafeCuteClip.downloadRoute = .cuteStockFootage(pageURL: traversalPage, videoID: "828476659")
        do { try unsafeCuteClip.validate(); fatalError("Accepted a non-clip Cute page") }
        catch OnlineWallpaperError.invalidCatalogItem { }

        var mismatchedCuteClip = coffeeClip
        mismatchedCuteClip.downloadRoute = .cuteStockFootage(pageURL: coffeePage, videoID: "828476659")
        mismatchedCuteClip.sourceURL = URL(string: "https://cutestockfootage.com/another-page/")!
        do { try mismatchedCuteClip.validate(); fatalError("Accepted a mismatched Cute source page") }
        catch OnlineWallpaperError.invalidCatalogItem { }

        let npsItem = OnlineWallpaper(
            id: "grandCanyonNPS:12345678-1234-1234-1234-123456789abc", title: "Canyon", sourceName: "Grand Canyon National Park",
            sourceURL: URL(string: "https://www.nps.gov/grca/learn/photosmultimedia/b-roll_hd01.htm")!, creator: "NPS",
            licenseName: "Public domain", licenseURL: URL(string: "https://www.nps.gov/grca/learn/photosmultimedia/b-roll_hd_index.htm")!,
            modificationNotice: nil, thumbnailURL: URL(string: "https://www.nps.gov/nps-audiovideo/thumbnail/test.jpg")!,
            previewURL: URL(string: "https://www.nps.gov/nps-audiovideo/audiovideo/test360p.mp4")!,
            downloadRoute: .direct(URL(string: "https://www.nps.gov/nps-audiovideo/audiovideo/test1080p.mp4")!), fileExtension: "mp4")
        try npsItem.validate()

        var unavailableItem = npsItem
        unavailableItem.downloadRoute = .unavailable("No native video rendition is available.")
        try unavailableItem.validate()

        var untrustedThumbnail = npsItem
        untrustedThumbnail.thumbnailURL = URL(string: "https://attacker.example/image.jpg")!
        do { try untrustedThumbnail.validate(); fatalError("Accepted a catalog thumbnail from an untrusted host") }
        catch OnlineWallpaperError.invalidCatalogItem { }

        var untrustedPreviewFile = npsItem
        untrustedPreviewFile.previewURL = URL(fileURLWithPath: "/tmp/private.mp4")
        do { try untrustedPreviewFile.validate(); fatalError("Accepted an arbitrary local preview path") }
        catch OnlineWallpaperError.invalidCatalogItem { }

        var unsafe = item
        unsafe.downloadRoute = .direct(URL(string: "http://download.example/video.mp4")!)
        do { try unsafe.validate(); fatalError("Accepted an insecure download URL") }
        catch OnlineWallpaperError.invalidCatalogItem { }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        try await verifyThumbnailTransport(npsItem, configuration: configuration)
        let successful = OnlineWallpaperDownload(configuration: configuration)
        StubURLProtocol.mode = .success
        StubURLProtocol.statusCode = nil
        StubURLProtocol.pageHTML = nil
        StubURLProtocol.contentLength = nil
        let file = try await successful.download(item) { _ in }
        let downloadedData = try Data(contentsOf: file)
        precondition(downloadedData == StubURLProtocol.responseData)
        precondition(file.pathExtension == "mp4")
        try FileManager.default.removeItem(at: file)

        StubURLProtocol.mode = .failure
        do {
            _ = try await OnlineWallpaperDownload(configuration: configuration).download(item) { _ in }
            fatalError("Accepted an HTTP error response")
        } catch OnlineWallpaperError.httpStatus(503) { }

        StubURLProtocol.mode = .redirect
        do {
            _ = try await OnlineWallpaperDownload(configuration: configuration).download(item) { _ in }
            fatalError("Followed an untrusted redirect")
        } catch OnlineWallpaperError.invalidPublishedDownload { }

        StubURLProtocol.mode = .stall
        StubURLProtocol.stopped = false
        let pending = Task { try await OnlineWallpaperDownload(configuration: configuration).download(item) { _ in } }
        try await Task.sleep(for: .milliseconds(50))
        pending.cancel()
        do { _ = try await pending.value; fatalError("A cancelled download completed") }
        catch is CancellationError { }
        catch let error as URLError { precondition(error.code == .cancelled) }
        precondition(StubURLProtocol.stopped, "Cancellation did not stop the active request")

        StubURLProtocol.mode = .success
        StubURLProtocol.pageHTML = #"<a class="mux-button" href="https://player.vimeo.com/progressive_redirect/download/501489629/clip.mp4?expires=1990000000&amp;signature=fresh-signature">Download Video</a>"#
        StubURLProtocol.requests = []
        StubURLProtocol.cachePolicies = []
        let resolvedFile = try await OnlineWallpaperDownload(configuration: configuration).download(cuteItem) { _ in }
        let resolvedBytes = try Data(contentsOf: resolvedFile)
        precondition(resolvedBytes == StubURLProtocol.responseData)
        precondition(StubURLProtocol.requests.count == 2)
        precondition(StubURLProtocol.requests[1].host == "player.vimeo.com")
        precondition(StubURLProtocol.requests[1].query?.contains("fresh-signature") == true)
        precondition(StubURLProtocol.cachePolicies.prefix(2).allSatisfy { $0 == .reloadIgnoringLocalCacheData })
        precondition(!cuteItem.attribution.sourceURL.contains("signature"))
        try FileManager.default.removeItem(at: resolvedFile)

        StubURLProtocol.mode = .trustedVimeoRedirect
        StubURLProtocol.pageHTML = #"<a href="https://player.vimeo.com/progressive_redirect/download/501489629/clip.mp4?expires=1990000000&amp;signature=second-signature">Download</a>"#
        StubURLProtocol.requests = []
        StubURLProtocol.cachePolicies = []
        let redirectedFile = try await OnlineWallpaperDownload(configuration: configuration).download(cuteItem) { _ in }
        precondition(StubURLProtocol.requests.compactMap(\.host) == ["cutestockfootage.com", "player.vimeo.com", "vod-progressive-ak.vimeocdn.com"])
        precondition(StubURLProtocol.requests[1].query?.contains("second-signature") == true)
        precondition(StubURLProtocol.cachePolicies.prefix(2).allSatisfy { $0 == .reloadIgnoringLocalCacheData })
        try FileManager.default.removeItem(at: redirectedFile)

        StubURLProtocol.mode = .success
        StubURLProtocol.pageHTML = #"<a href="https://player.vimeo.com/progressive_redirect/download/501489629/clip.mp4?expires=1990000000&amp;signature=fresh-signature">Download</a>"#
        StubURLProtocol.statusCode = 403
        do {
            _ = try await OnlineWallpaperDownload(configuration: configuration).download(cuteItem) { _ in }
            fatalError("Accepted an inaccessible source page")
        } catch OnlineWallpaperError.httpStatus(403) { }

        StubURLProtocol.statusCode = nil
        StubURLProtocol.pageHTML = #"<a href="https://attacker.example/progressive_redirect/download/501489629/clip.mp4?expires=1790000000&amp;signature=bad">Download</a>"#
        StubURLProtocol.requests = []
        do {
            _ = try await OnlineWallpaperDownload(configuration: configuration).download(cuteItem) { _ in }
            fatalError("Accepted an unsafe published media URL")
        } catch OnlineWallpaperError.missingPublishedDownload { }
        precondition(StubURLProtocol.requests.count == 1, "An invalid URL reached the media downloader")

        StubURLProtocol.pageHTML = #"<a href="https://player.vimeo.com/progressive_redirect/download/501489629/clip.mp4?expires=1990000000">Malformed link</a>"#
        StubURLProtocol.requests = []
        do {
            _ = try await OnlineWallpaperDownload(configuration: configuration).download(cuteItem) { _ in }
            fatalError("Accepted a published URL without its signature")
        } catch OnlineWallpaperError.invalidPublishedDownload { }
        precondition(StubURLProtocol.requests.count == 1, "A malformed published URL reached the media downloader")

        StubURLProtocol.pageHTML = #"<a href="https://player.vimeo.com/progressive_redirect/download/501489629/../../download/999/file.mp4?expires=1990000000&amp;signature=unsafe">Traversal link</a>"#
        StubURLProtocol.requests = []
        do {
            _ = try await OnlineWallpaperDownload(configuration: configuration).download(cuteItem) { _ in }
            fatalError("Accepted a published URL with path traversal")
        } catch OnlineWallpaperError.invalidPublishedDownload { }
        precondition(StubURLProtocol.requests.count == 1, "A path traversal URL reached the media downloader")

        StubURLProtocol.pageHTML = #"<a href="https://player.vimeo.com/progressive_redirect/download/501489629/%2e%2e%2f%2e%2e%2fdownload/999/file.mp4?expires=1990000000&amp;signature=encoded-unsafe">Encoded traversal link</a>"#
        StubURLProtocol.requests = []
        do {
            _ = try await OnlineWallpaperDownload(configuration: configuration).download(cuteItem) { _ in }
            fatalError("Accepted a published URL with encoded path traversal")
        } catch OnlineWallpaperError.invalidPublishedDownload { }
        precondition(StubURLProtocol.requests.count == 1, "An encoded path traversal URL reached the media downloader")

        StubURLProtocol.pageHTML = #"<a href="https://player.vimeo.com/progressive_redirect/download/501489629/clip.mp4?expires=1000000000&amp;signature=expired">Download</a>"#
        do {
            _ = try await OnlineWallpaperDownload(configuration: configuration).download(cuteItem) { _ in }
            fatalError("Accepted an expired published media URL")
        } catch OnlineWallpaperError.invalidPublishedDownload { }

        StubURLProtocol.mode = .pageRedirect
        StubURLProtocol.pageHTML = nil
        StubURLProtocol.requests = []
        do {
            _ = try await OnlineWallpaperDownload(configuration: configuration).download(cuteItem) { _ in }
            fatalError("Followed an untrusted source-page redirect")
        } catch OnlineWallpaperError.invalidPublishedDownload { }
        precondition(StubURLProtocol.requests.count == 1, "A source-page redirect escaped the expected host")

        StubURLProtocol.mode = .stall
        StubURLProtocol.stopped = false
        StubURLProtocol.requests = []
        let pendingResolution = Task {
            try await OnlineWallpaperDownload(configuration: configuration).download(cuteItem) { _ in }
        }
        for _ in 0..<100 {
            if !StubURLProtocol.requests.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(StubURLProtocol.requests.count == 1, "Source-page lookup did not start")
        pendingResolution.cancel()
        do { _ = try await pendingResolution.value; fatalError("A cancelled link lookup completed") }
        catch is CancellationError { }
        catch let error as URLError { precondition(error.code == .cancelled) }
        precondition(StubURLProtocol.stopped, "Cancellation did not stop source-page lookup")

        StubURLProtocol.mode = .success
        StubURLProtocol.pageHTML = nil
        StubURLProtocol.contentLength = 2_000_001
        do {
            _ = try await OnlineWallpaperDownload(configuration: configuration).download(cuteItem) { _ in }
            fatalError("Accepted an oversized source page")
        } catch OnlineWallpaperError.sourcePageTooLarge { }
        StubURLProtocol.contentLength = nil
        print("PASS: catalog URL safety, download success, HTTP errors, redirect rejection, and cancellation")
    }

    @MainActor
    private static func verifyRangePreview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FluaPreviewTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PreviewRangeProtocol.self]
        func build(_ path: String, fileManager: FileManager, maximumBytes: Int64 = 12_000_000) async throws -> OnlineRangePreviewArtifact {
            try await OnlineRangePreviewBuilder.build(sourceURL: URL(string: "https://preview.example/\(path)")!,
                allowedHosts: ["preview.example"], maximumBytes: maximumBytes, maximumDuration: 2,
                fileManager: fileManager, configuration: configuration)
        }
        func takeSignal(_ semaphore: DispatchSemaphore) -> Bool {
            semaphore.wait(timeout: .now()) == .success
        }
        func wait(for semaphore: DispatchSemaphore) async throws {
            for _ in 0..<500 {
                if takeSignal(semaphore) { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            fatalError("Preview I/O or range request did not reach the expected checkpoint")
        }
        func verifyCleanWorkspace() throws {
            let remaining = try FileManager.default.contentsOfDirectory(atPath: root.path)
            precondition(remaining.isEmpty, "Preview left temporary files behind")
        }
        func expectCancellation(_ task: Task<OnlineRangePreviewArtifact, Error>) async throws {
            do { _ = try await task.value; fatalError("A cancelled preview completed") }
            catch is CancellationError { }
            try verifyCleanWorkspace()
        }

        let slowCreate = PreviewFileManager(root: root, pausedOperation: .create)
        let creating = Task { try await build("fixture.mp4", fileManager: slowCreate) }
        try await wait(for: slowCreate.started)
        creating.cancel()
        slowCreate.resume.signal()
        try await expectCancellation(creating)

        let files = PreviewFileManager(root: root)
        let stalled = Task { try await build("stall.mp4", fileManager: files) }
        try await wait(for: PreviewRangeProtocol.stalled)
        stalled.cancel()
        try await expectCancellation(stalled)
        try await wait(for: PreviewRangeProtocol.stopped)

        do {
            _ = try await build("over-budget.mp4", fileManager: files, maximumBytes: 1_024 * 1_024)
            fatalError("A preview exceeded its byte budget")
        } catch OnlineWallpaperError.previewUnavailable { }
        try verifyCleanWorkspace()

        let artifact = try await build("fixture.mp4", fileManager: files)
        let asset = AVURLAsset(url: artifact.videoURL)
        let duration = try await asset.load(.duration)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        // AVFoundation can round the exported duration by up to one video frame.
        precondition((1.95...2.05).contains(duration.seconds) && audio.isEmpty)
        let slowRemove = PreviewFileManager(root: root, pausedOperation: .remove)
        let removing = Task { await artifact.remove(using: slowRemove) }
        try await wait(for: slowRemove.started)
        precondition(FileManager.default.fileExists(atPath: artifact.videoURL.path))
        slowRemove.resume.signal()
        await removing.value
        try verifyCleanWorkspace()
        print("PASS: bounded preview creation and cleanup keep the main actor responsive, preserve byte limits and clean up after cancellation")
    }

    @MainActor
    private static func verifyThumbnailTransport(_ npsItem: OnlineWallpaper, configuration: URLSessionConfiguration) async throws {
        var item = npsItem
        for url in ["https://svs.gsfc.nasa.gov/thumbnail.jpg", "http://nps.gov/thumbnail.jpg"] {
            item.thumbnailURL = URL(string: url)!
            StubURLProtocol.requests = []
            do {
                _ = try await item.fetchThumbnail(configuration: configuration)
                fatalError("Requested an invalid thumbnail origin")
            } catch OnlineWallpaperError.invalidPublishedDownload { }
            precondition(StubURLProtocol.requests.isEmpty)
        }

        let initial = URL(string: "https://nps.gov/thumbnail.jpg")!
        let allowed = URL(string: "https://www.nps.gov/thumbnail.jpg")!
        item.thumbnailURL = initial
        StubURLProtocol.mode = .thumbnailRedirect(allowed)
        StubURLProtocol.requests = []
        let bytes = try await item.fetchThumbnail(configuration: configuration)
        precondition(bytes == StubURLProtocol.responseData && StubURLProtocol.requests == [initial, allowed])

        for url in ["https://svs.gsfc.nasa.gov/thumbnail.jpg", "http://www.nps.gov/thumbnail.jpg"] {
            StubURLProtocol.mode = .thumbnailRedirect(URL(string: url)!)
            StubURLProtocol.requests = []
            do {
                _ = try await item.fetchThumbnail(configuration: configuration)
                fatalError("Followed a thumbnail redirect outside the publisher HTTPS policy")
            } catch OnlineWallpaperError.invalidPublishedDownload { }
            precondition(StubURLProtocol.requests == [initial])
        }

        StubURLProtocol.mode = .success
        StubURLProtocol.contentLength = 8_000_001
        do {
            _ = try await item.fetchThumbnail(configuration: configuration)
            fatalError("Accepted an over-limit thumbnail")
        } catch OnlineWallpaperError.sourcePageTooLarge { }
        StubURLProtocol.contentLength = nil
        print("PASS: thumbnail requests and redirects stay within publisher HTTPS hosts and enforce the byte limit")
    }
}
