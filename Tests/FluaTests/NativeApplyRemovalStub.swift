import Foundation
import os

struct NativeWallpaperError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum NativeWallpaper {
    static var catalogURL = URL(fileURLWithPath: "/unused")
    static let available = true
    static let explanation = "test stub"
    static let identifier = "test.flua"
    struct Call: Equatable {
        let operation: String
        let displays: [String]
        let mirrored: Bool
    }

    private static let call = OSAllocatedUnfairLock<Call?>(initialState: nil)
    static func takeCall() -> Call? {
        call.withLock { previous in
            defer { previous = nil }
            return previous
        }
    }

    static let started = DispatchSemaphore(value: 0)
    static let release = DispatchSemaphore(value: 0)
    static func clearUnusedRelease() { _ = release.wait(timeout: .now()) }
    static func hasStarted() -> Bool { started.wait(timeout: .now()) == .success }
    static func providerPID() throws -> pid_t? { nil }
    static func recoverPlayback(root: URL) throws {}

    static func apply(_ assignments: [String: NativeWallpaperStore.Assignment], targeting displays: [String], mirrored: Bool, root: URL, reloadUnchanged: Bool = true, clearingUnassigned: Bool = false) throws {
        call.withLock { $0 = Call(operation: "apply", displays: displays, mirrored: mirrored) }
        started.signal()
        release.wait()
    }
    static func stop(displays: [String], mirrored: Bool, root: URL) throws -> Bool {
        call.withLock { $0 = Call(operation: "stop", displays: displays, mirrored: mirrored) }
        return true
    }
    static func remove(root: URL) throws {}
    static func refresh(_ item: ProviderCatalog.Item, root: URL) throws {}
}
