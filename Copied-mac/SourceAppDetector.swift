import AppKit

struct SourceAppInfo {
    let name: String
    let icon: NSImage?
    let bundleIdentifier: String?
}

enum SourceAppDetector {
    private static let sourceLock = NSLock()
    private static var latestSource: SourceAppInfo?
    private static let iconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    /// Materialize the source icon when an app becomes active, before a copy arrives.
    static func prepareIcon(for application: NSRunningApplication?) {
        guard let application else { return }
        let source = SourceAppInfo(
            name: application.localizedName ?? String(localized: "未知应用"),
            icon: cachedIcon(for: application),
            bundleIdentifier: application.bundleIdentifier
        )
        storeCachedSnapshot(source)
    }

    static func detect() -> SourceAppInfo {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            return SourceAppInfo(
                name: String(localized: "未知应用"),
                icon: nil,
                bundleIdentifier: nil
            )
        }

        let source = SourceAppInfo(
            name: frontApp.localizedName ?? String(localized: "未知应用"),
            icon: cachedIcon(for: frontApp),
            bundleIdentifier: frontApp.bundleIdentifier
        )
        storeCachedSnapshot(source)
        return source
    }

    /// First-frame source lookup. It only reads the activation-maintained memory cache.
    static func cachedSnapshot() -> SourceAppInfo {
        sourceLock.lock()
        let source = latestSource
        sourceLock.unlock()
        return source ?? SourceAppInfo(
            name: String(localized: "未知应用"),
            icon: nil,
            bundleIdentifier: nil
        )
    }

    /// Adds content-derived Finder context without consulting NSWorkspace or the file system.
    static func enriching(_ source: SourceAppInfo, with content: ClipboardContent) -> SourceAppInfo {
        guard source.bundleIdentifier == "com.apple.finder",
              let urls = content.fileURLs, !urls.isEmpty else { return source }
        let folders = Set(urls.map { $0.deletingLastPathComponent().lastPathComponent })
        let name = folders.count == 1
            ? (folders.first ?? source.name)
            : String(localized: "\(folders.count)个文件夹")
        return SourceAppInfo(
            name: name,
            icon: source.icon,
            bundleIdentifier: source.bundleIdentifier
        )
    }

    private static func cachedIcon(for application: NSRunningApplication) -> NSImage? {
        cachedIcon(forKey: cacheKey(for: application)) {
            application.icon
        }
    }

    static func invalidateIcon(for application: NSRunningApplication?) {
        guard let application else { return }
        invalidateIcon(forKey: cacheKey(for: application))
    }

    static func cachedIcon(forKey cacheKey: NSString, loadIcon: () -> NSImage?) -> NSImage? {
        if let icon = iconCache.object(forKey: cacheKey) {
            return icon
        }
        guard let icon = loadIcon() else { return nil }
        iconCache.setObject(icon, forKey: cacheKey)
        return icon
    }

    static func invalidateIcon(forKey cacheKey: NSString) {
        iconCache.removeObject(forKey: cacheKey)
    }

    private static func storeCachedSnapshot(_ source: SourceAppInfo) {
        sourceLock.lock()
        latestSource = source
        sourceLock.unlock()
    }

    static func cacheKey(
        bundleIdentifier: String?,
        processIdentifier: pid_t,
        launchDate: Date?
    ) -> NSString {
        let appID = bundleIdentifier ?? "unknown"
        let launchStamp = launchDate.map { String($0.timeIntervalSince1970.bitPattern) } ?? "none"
        return "\(appID):pid=\(processIdentifier):launch=\(launchStamp)" as NSString
    }

    private static func cacheKey(for application: NSRunningApplication) -> NSString {
        cacheKey(
            bundleIdentifier: application.bundleIdentifier,
            processIdentifier: application.processIdentifier,
            launchDate: application.launchDate
        )
    }
}
