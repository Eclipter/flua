import Foundation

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
    static let started = DispatchSemaphore(value: 0)
    static let release = DispatchSemaphore(value: 0)
    static let lock = NSLock()
    static var storedItem: ProviderCatalog.Item?
    static var storedCompleted = false
    static var item: ProviderCatalog.Item? { lock.lock(); defer { lock.unlock() }; return storedItem }
    static var completed: Bool { lock.lock(); defer { lock.unlock() }; return storedCompleted }
    static func hasStarted() -> Bool { started.wait(timeout: .now()) == .success }
    private static var checks = 0
    static var recoveryChecks: Int { lock.lock(); defer { lock.unlock() }; return checks }
    static var pid: pid_t?
    static func providerPID() throws -> pid_t? { pid }
    static func recoverPlayback(root: URL) throws { lock.lock(); checks += 1; lock.unlock() }

    struct ApplyCall: Equatable {
        let displays: [String]
        let desktopDisplays: Set<String>
        let lockScreenDisplays: Set<String>
        let mirrored: Bool
        let clearingUnassigned: Bool
    }

    private static var applyCalls: [ApplyCall] = []
    private static var refreshCalls: [ProviderCatalog.Item] = []
    private static var applyFailures: [String: Int] = [:]
    private static var refreshFailures: [String: Int] = [:]
    private static var cleanupRelease: DispatchSemaphore?
    private static var pauseRefresh = false

    static func injectFailures(applying: [String: Int] = [:], refreshing: [String: Int] = [:]) {
        lock.lock()
        defer { lock.unlock() }
        applyFailures = applying
        refreshFailures = refreshing
    }

    static func pauseNextRefresh() {
        lock.lock()
        defer { lock.unlock() }
        pauseRefresh = true
    }

    static func takeRefreshCalls() -> [ProviderCatalog.Item] {
        lock.lock()
        defer {
            refreshCalls.removeAll()
            lock.unlock()
        }
        return refreshCalls
    }

    static func pauseNextCleanup() -> DispatchSemaphore {
        lock.lock()
        defer { lock.unlock() }
        let release = DispatchSemaphore(value: 0)
        cleanupRelease = release
        return release
    }

    static func takeApplyCalls() -> [ApplyCall] {
        lock.lock()
        defer {
            applyCalls.removeAll()
            lock.unlock()
        }
        return applyCalls
    }

    static func apply(_ assignments: [String: NativeWallpaperStore.Assignment], targeting displays: [String], mirrored: Bool, root: URL, reloadUnchanged: Bool = true, clearingUnassigned: Bool = false) throws {
        lock.lock()
        applyCalls.append(ApplyCall(displays: displays,
            desktopDisplays: Set(assignments.compactMap { $0.value.desktop == nil ? nil : $0.key }),
            lockScreenDisplays: Set(assignments.compactMap { $0.value.lockScreen == nil ? nil : $0.key }),
            mirrored: mirrored, clearingUnassigned: clearingUnassigned))
        let failingDisplay = displays.first { applyFailures[$0, default: 0] > 0 }
        if let failingDisplay { applyFailures[failingDisplay, default: 0] -= 1 }
        let release = clearingUnassigned ? cleanupRelease : nil
        if clearingUnassigned { cleanupRelease = nil }
        lock.unlock()
        release?.wait()
        if let failingDisplay { throw NativeWallpaperError("Cannot apply wallpaper on \(failingDisplay).") }
    }
    static func stop(displays: [String], mirrored: Bool, root: URL) throws -> Bool { true }
    static func remove(root: URL) throws {}
    static func refresh(_ item: ProviderCatalog.Item, root: URL) throws {
        lock.lock()
        storedItem = item
        refreshCalls.append(item)
        let pause = pauseRefresh
        pauseRefresh = false
        let failing = refreshFailures[item.id, default: 0] > 0
        if failing { refreshFailures[item.id, default: 0] -= 1 }
        lock.unlock()
        if pause {
            started.signal()
            release.wait()
        }
        if failing { throw NativeWallpaperError("Cannot refresh \(item.id).") }
        lock.lock(); storedCompleted = true; lock.unlock()
    }
}
