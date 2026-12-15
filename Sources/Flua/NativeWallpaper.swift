import AppKit
import Darwin

enum NativeWallpaper {
    static var identifier: String {
        let info = NSDictionary(contentsOf: extensionURL.appendingPathComponent("Contents/Info.plist"))
        return info?["CFBundleIdentifier"] as? String ?? "local.flua.desktop.wallpaper"
    }
    static let registrationTool = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    static var extensionURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Extensions/FluaWallpaperExtension.appex")
    }
    static var available: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 &&
            FileManager.default.fileExists(atPath: extensionURL.path) &&
            FileManager.default.isExecutableFile(atPath: guardURL.path)
    }
    static var guardURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/FluaWallpaperGuard") }
    static var boundCatalogURL: URL? {
        let info = NSDictionary(contentsOf: extensionURL.appendingPathComponent("Contents/Info.plist"))
        guard let path = info?["FLUACatalogPath"] as? String, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path)
    }
    static var catalogURL: URL {
        boundCatalogURL ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Flua/catalog.json")
    }
    static var explanation: String {
        if !available { return "Wallpaper playback needs the wallpaper extension inside Flua.app on macOS 27." }
        return "Set Wallpapers applies the selected wallpaper to the configured display and surface. Mirrored displays and linked surfaces update together. Inspector changes remain in preview until you press Set Wallpapers. Native playback continues after Flua quits. Distinct Desktop and Lock Screen content requires both wallpapers to be assigned in Flua. Mixed Apple and Flua content is not supported. Applying briefly reloads the macOS wallpaper service."
    }
    static func pluginPaths(in listing: String) -> [String] {
        listing.split(separator: "\n").compactMap { line in
            guard let path = line.split(separator: "\t").last, path.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: String(path)).resolvingSymlinksInPath().path
        }
    }
    static func register() throws {
        guard available else { throw NativeWallpaperError(explanation) }
        let current = extensionURL.resolvingSymlinksInPath().path
        let listed = try run("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier], allowedStatuses: [0, 1])
        for path in pluginPaths(in: listed) where path != current {
            try run("/usr/bin/pluginkit", ["-r", path], allowedStatuses: [0, 1])
        }
        try run(registrationTool, ["-f", Bundle.main.bundlePath])
        try run("/usr/bin/pluginkit", ["-a", extensionURL.path])
        try run("/usr/bin/pluginkit", ["-e", "use", "-i", identifier])
        guard try isRegistered() else {
            throw NativeWallpaperError("macOS did not register this copy of Flua. Keep the app in a permanent folder and retry setup.")
        }
    }
    private static func isRegistered() throws -> Bool {
        let elected = try run("/usr/bin/pluginkit", ["-m", "-v", "-i", identifier], allowedStatuses: [0, 1])
        return pluginPaths(in: elected).contains(extensionURL.resolvingSymlinksInPath().path)
    }

    static func recoverPlayback(root: URL) throws {
        let store = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
        guard FileManager.default.fileExists(atPath: store.path) else { return }
        guard let current = readBaseline(at: store) else {
            throw NativeWallpaperError("The macOS wallpaper store could not be read safely.")
        }
        func needsRecovery(_ data: Data) throws -> Bool {
            try NativeWallpaperStore.containsProvider(identifier, in: data) && providerPID() == nil
        }
        guard try needsRecovery(current) else { return }
        if try !isRegistered() { try register() }
        // Bundle replacement can stop the extension while the host still treats the wallpaper session as active.
        try updateStore(root: root, reloadIfUnchanged: needsRecovery, transform: { $0 }, verify: { actual, expected in
            NativeWallpaperStore.restorationMatches(expected, in: actual)
        })
    }

    static func providerPID() throws -> pid_t? {
        try executablePID(extensionURL.appendingPathComponent("Contents/MacOS/FluaWallpaperExtension"))
    }

    static func executablePID(_ executable: URL) throws -> pid_t? {
        let path = executable.resolvingSymlinksInPath()
        let scope = UInt32(PROC_UID_ONLY)
        let size = proc_listpids(scope, getuid(), nil, 0)
        guard size > 0 else { throw NativeWallpaperError("The running wallpaper provider could not be checked.") }
        let stride = MemoryLayout<pid_t>.stride
        var pids = [pid_t](repeating: 0, count: Int(size) / stride)
        let bytes = proc_listpids(scope, getuid(), &pids, size)
        guard bytes > 0 else { throw NativeWallpaperError("The running wallpaper provider could not be checked.") }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return pids.prefix(Int(bytes) / stride).first { pid in
            guard pid > 0 else { return false }
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard length > 0 else { return false }
            let runningPath = FileManager.default.string(withFileSystemRepresentation: buffer, length: Int(length))
            let running = URL(fileURLWithPath: runningPath)
            return running.lastPathComponent == path.lastPathComponent && running.resolvingSymlinksInPath().path == path.path
        }
    }

    static func apply(_ assignments: [String: NativeWallpaperStore.Assignment], targeting displays: [String], mirrored: Bool, root: URL, reloadUnchanged: Bool = true, clearingUnassigned: Bool = false) throws {
        guard !assignments.isEmpty else {
            guard clearingUnassigned else { return }
            _ = try stop(displays: displays, mirrored: mirrored, root: root)
            return
        }
        let spaceIDs = mirrored ? [] : try currentSpaceIDs()
        let baselineURL = root.appendingPathComponent("NativeWallpaperBaseline.plist")
        if !reloadUnchanged {
            let store = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
            let attributes = try FileManager.default.attributesOfItem(atPath: store.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= NativeWallpaperStore.maximumSize else {
                throw NativeWallpaperError("The macOS wallpaper store could not be read safely.")
            }
            let current = try Data(contentsOf: store)
            let baseline = readBaseline(at: baselineURL)
            let expected = try NativeWallpaperStore.replacing(assignments, displays: displays, provider: identifier,
                mirrored: mirrored, in: current, baseline: baseline, clearingUnassigned: clearingUnassigned, spaceIDs: spaceIDs)
            if NativeWallpaperStore.applicationMatches(assignments, mirrored: mirrored, expected: expected, in: current),
               try isRegistered() { return }
        }
        try register()
        try updateStore(root: root, baselineDisplays: displays, transform: { current in
            let baseline = readBaseline(at: baselineURL)
            return try NativeWallpaperStore.replacing(assignments, displays: displays, provider: identifier,
                mirrored: mirrored, in: current, baseline: baseline, clearingUnassigned: clearingUnassigned, spaceIDs: spaceIDs)
        }, verify: { actual, expected in
            NativeWallpaperStore.applicationMatches(assignments, mirrored: mirrored, expected: expected, in: actual)
        })
    }
    static func spaceIDs(in displays: [[String: Any]]) -> [String] {
        Array(Set(displays.flatMap { display in
            (display["Spaces"] as? [[String: Any]] ?? []).compactMap { space -> String? in
                guard let id = space["uuid"] as? String, UUID(uuidString: id) != nil else { return nil }
                return id
            }
        })).sorted()
    }

    private static func currentSpaceIDs() throws -> [String] {
        guard let framework = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY) else {
            throw NativeWallpaperError("macOS display Spaces are unavailable. Your wallpaper was not changed.")
        }
        defer { dlclose(framework) }
        guard let mainConnection = dlsym(framework, "CGSMainConnectionID"),
              let managedSpaces = dlsym(framework, "CGSCopyManagedDisplaySpaces") else {
            throw NativeWallpaperError("macOS display Spaces are unavailable. Your wallpaper was not changed.")
        }
        typealias Connection = @convention(c) () -> UInt32
        typealias ManagedSpaces = @convention(c) (UInt32) -> Unmanaged<CFArray>?
        let connection = unsafeBitCast(mainConnection, to: Connection.self)()
        let spaces = unsafeBitCast(managedSpaces, to: ManagedSpaces.self)(connection)?.takeRetainedValue()
        let ids = spaceIDs(in: spaces as? [[String: Any]] ?? [])
        guard !ids.isEmpty else {
            throw NativeWallpaperError("macOS display Spaces could not be read. Your wallpaper was not changed.")
        }
        return ids
    }

    static func stop(displays: [String], mirrored: Bool, root: URL) throws -> Bool {
        guard available else { throw NativeWallpaperError(explanation) }
        let url = root.appendingPathComponent("NativeWallpaperBaseline.plist")
        let baseline = readBaseline(at: url)
        let store = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
        let current = try Data(contentsOf: store)
        guard try NativeWallpaperStore.stopping(displays: displays, provider: identifier, in: current, baseline: baseline, mirrored: mirrored) != current else { return false }
        try updateStore(root: root, transform: {
            try NativeWallpaperStore.stopping(displays: displays, provider: identifier, in: $0, baseline: baseline, mirrored: mirrored)
        }, verify: { actual, expected in NativeWallpaperStore.stopMatches(expected, in: actual) })
        return true
    }

    static func refresh(_ item: ProviderCatalog.Item, root: URL) throws {
        let replacement = try NativeWallpaperStore.choice(item, root: root, provider: identifier)
        let store = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
        let attributes = try FileManager.default.attributesOfItem(atPath: store.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= NativeWallpaperStore.maximumSize else {
            throw NativeWallpaperError("The macOS wallpaper store could not be read safely.")
        }
        let current = try Data(contentsOf: store)
        guard try NativeWallpaperStore.refreshing(replacement, provider: identifier, in: current) != current else { return }
        try updateStore(root: root, transform: { try NativeWallpaperStore.refreshing(replacement, provider: identifier, in: $0) },
                        verify: { actual, expected in NativeWallpaperStore.refreshMatches(expected, in: actual, provider: identifier) })
    }
    static func remove(root: URL) throws {
        guard available else { throw NativeWallpaperError(explanation) }
        let baseline = readBaseline(at: root.appendingPathComponent("NativeWallpaperBaseline.plist"))
        let restore: (Data) throws -> Data = { current in
            guard try NativeWallpaperStore.containsProvider(identifier, in: current) else { return current }
            return try NativeWallpaperStore.restoring(baseline, provider: identifier, in: current)
        }
        let verify: (Data, Data) -> Bool = { NativeWallpaperStore.restorationMatches($1, in: $0) }
        try updateStore(root: root, transform: restore, verify: verify)
        let secondaryStore = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index_v2.plist")
        if FileManager.default.fileExists(atPath: secondaryStore.path) {
            try updateStore(root: root, storeName: "Index_v2.plist", transform: restore, verify: verify)
        }
        try run("/usr/bin/pluginkit", ["-r", extensionURL.path])
        try run(registrationTool, ["-u", Bundle.main.bundlePath])
        let registered = try run("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier], allowedStatuses: [0, 1])
        guard !registered.contains(extensionURL.path),
              !registered.contains(extensionURL.resolvingSymlinksInPath().path) else {
            throw NativeWallpaperError("The previous wallpaper was restored, but macOS still lists this provider. Retry removal.")
        }
        // Unregistration can make the host persist a cached per-display choice after the first reload.
        Thread.sleep(forTimeInterval: 1)
        try updateStore(root: root, transform: restore, verify: verify)
        if FileManager.default.fileExists(atPath: secondaryStore.path) {
            try updateStore(root: root, storeName: "Index_v2.plist", transform: restore, verify: verify)
        }
    }
    static func readBaseline(at url: URL) -> Data? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              size.intValue <= NativeWallpaperStore.maximumSize else { return nil }
        return try? Data(contentsOf: url)
    }

    private static func updateStore(root: URL, storeName: String = "Index.plist", baselineDisplays: [String]? = nil, reloadIfUnchanged: (Data) throws -> Bool = { _ in false }, transform: (Data) throws -> Data, verify: (Data, Data) -> Bool) throws {
        let store = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store").appendingPathComponent(storeName)
        let lockURL = store.deletingLastPathComponent().appendingPathComponent(".flua-apply.lock")
        let lock = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw NativeWallpaperError("Could not lock the wallpaper store. No wallpaper was changed.") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw NativeWallpaperError("Another Flua instance is applying a wallpaper. Retry shortly.") }
        let agent = try run("/bin/launchctl", ["print", "gui/\(getuid())/com.apple.wallpaper.agent"])
        guard let pid = agentPID(agent) else { throw NativeWallpaperError("The macOS wallpaper service is unavailable. Retry shortly.") }
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = guardURL
        process.arguments = [String(pid)]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        }
        guard output.fileHandleForReading.readData(ofLength: 6) == Data("ready\n".utf8) else {
            throw NativeWallpaperError("Could not pause the wallpaper service safely. Your wallpaper was preserved.")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: store.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= NativeWallpaperStore.maximumSize else {
            throw NativeWallpaperError("The macOS wallpaper store could not be read safely.")
        }
        let previous = try Data(contentsOf: store)
        if let baselineDisplays {
            let url = root.appendingPathComponent("NativeWallpaperBaseline.plist")
            let saved = readBaseline(at: url)
            let baseline = try NativeWallpaperStore.stopping(displays: baselineDisplays, provider: identifier, in: previous, baseline: saved, captureBaseline: true)
            try baseline.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        let updated = try transform(previous)
        let changed = updated != previous
        guard try changed || reloadIfUnchanged(previous) else { return }
        let backup = root.appendingPathComponent(storeName == "Index.plist" ? "NativeWallpaperBackup.plist" : "NativeWallpaperBackup-v2.plist")
        if changed {
            try previous.write(to: backup, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        }
        guard process.isRunning else { throw NativeWallpaperError("Applying took too long. Your wallpaper was preserved; retry shortly.") }
        if changed { try updated.write(to: store, options: .atomic) }
        try input.fileHandleForWriting.write(contentsOf: Data("k".utf8))
        process.waitUntilExit()
        let location = changed ? " The previous settings are saved in \(backup.lastPathComponent) in your library." : ""
        guard process.terminationStatus == 0 else {
            throw NativeWallpaperError("macOS could not reload the wallpaper." + location)
        }
        // The restarted host rewrites rejected stores after decoding them.
        Thread.sleep(forTimeInterval: 1)
        guard verify(try Data(contentsOf: store), updated) else {
            throw NativeWallpaperError("macOS did not keep the selected wallpaper." + location)
        }
    }
    static func agentPID(_ status: String) -> pid_t? {
        guard let line = status.split(separator: "\n").first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("pid = ") }),
              let pid = Int32(line.split(separator: "=").last?.trimmingCharacters(in: .whitespaces) ?? ""), pid > 1 else { return nil }
        return pid
    }
    @discardableResult private static func run(_ executable: String, _ arguments: [String], allowedStatuses: [Int32] = [0]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowedStatuses.contains(process.terminationStatus) else {
            throw NativeWallpaperError(message.isEmpty ? "macOS could not register the wallpaper provider. Retry setup." : message)
        }
        return message
    }
}

struct NativeWallpaperError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
