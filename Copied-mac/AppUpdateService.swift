import AppKit
import Combine
import Foundation
import Sparkle

enum AppVersion {
    static var currentString: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    static var current: SemanticVersion? {
        SemanticVersion(tag: currentString)
    }
}

enum AppUpdateStatus: Equatable {
    case idle
    case checking
    case upToDate
    case noStableRelease
    case updateAvailable(SemanticVersion)
    case manualFailure(String)
}

final class AppUpdateService: ObservableObject {
    static let shared = AppUpdateService(useSparkleIfConfigured: true)

    static let automaticRemindersKey = "automaticUpdateRemindersEnabled"
    static let sparkleLastCheckTimeKey = "SULastCheckTime"
    private static let lastSuccessfulCheckKey = "appUpdateLastSuccessfulCheck"
    private static let lastFailedCheckKey = "appUpdateLastFailedCheck"
    private static let lastToastReminderKey = "appUpdateLastToastReminder"
    private static let cachedReleaseVersionKey = "appUpdateCachedReleaseVersion"
    private static let cachedReleaseURLKey = "appUpdateCachedReleaseURL"
    private static let cachedReleaseImportantKey = "appUpdateCachedReleaseIsImportant"
    private static let cachedReleaseNotesKey = "appUpdateCachedReleaseNotes"
    private static let lastImportantPromptVersionKey = "appUpdateLastImportantPromptVersion"
    private static let latestReleaseURL = URL(
        string: "https://api.github.com/repos/OM-KEN/Copied/releases/latest"
    )!

    @Published private(set) var status: AppUpdateStatus = .idle
    @Published private(set) var availableRelease: AppRelease?
    @Published private(set) var hasPendingToastReminder = false
    @Published private(set) var automaticRemindersEnabled: Bool
    @Published private(set) var automaticallyDownloadsUpdates = false
    @Published private(set) var lastUpdateCheckDate: Date?

    let usesSparkle: Bool

    private var sparkleController: SPUStandardUpdaterController?
    private var sparkleDelegate: SparkleBridgeDelegate?
    private var sparkleStarted = false
    private var automaticTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var dataTask: URLSessionDataTask?
    private var activeCheckIsManual = false
    private var checkGeneration = 0
    private let defaults: UserDefaults
    private let session: URLSession
    private let currentVersionProvider: () -> SemanticVersion?
    private var importantUpdatePresenter: ((AppRelease) -> Bool)?

    var showsMenuUpdateIndicator: Bool {
        automaticRemindersEnabled && availableRelease != nil
    }

    init(
        defaults: UserDefaults = .standard,
        session: URLSession = .shared,
        currentVersionProvider: @escaping () -> SemanticVersion? = { AppVersion.current },
        useSparkleIfConfigured: Bool = false
    ) {
        self.defaults = defaults
        self.session = session
        self.currentVersionProvider = currentVersionProvider
        self.usesSparkle = useSparkleIfConfigured && SparkleConfiguration.from(bundle: .main) != nil
        defaults.register(defaults: [Self.automaticRemindersKey: true])
        automaticRemindersEnabled = defaults.object(forKey: Self.automaticRemindersKey) as? Bool ?? true
        lastUpdateCheckDate = defaults.object(forKey: Self.sparkleLastCheckTimeKey) as? Date
            ?? defaults.object(forKey: Self.lastSuccessfulCheckKey) as? Date
        restoreCachedRelease()
    }

    func installImportantUpdatePresenter(_ presenter: @escaping (AppRelease) -> Bool) {
        importantUpdatePresenter = presenter
    }

    func startAutomaticChecks() {
        if usesSparkle {
            ensureSparkleStarted()
            if let updater = sparkleController?.updater {
                updater.automaticallyChecksForUpdates = automaticRemindersEnabled
                automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
            }
            return
        }
        guard automaticRemindersEnabled else { return }
        installAutomaticTriggersIfNeeded()
        presentImportantUpdateIfNeeded()
        checkAutomaticallyIfDue()
    }

    func setAutomaticRemindersEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.automaticRemindersKey)
        automaticRemindersEnabled = enabled
        if usesSparkle {
            ensureSparkleStarted()
            sparkleController?.updater.automaticallyChecksForUpdates = enabled
            if enabled {
                if availableRelease != nil { hasPendingToastReminder = true }
            } else {
                hasPendingToastReminder = false
            }
            return
        }
        if enabled {
            installAutomaticTriggersIfNeeded()
            if availableRelease != nil { hasPendingToastReminder = true }
            presentImportantUpdateIfNeeded()
            checkAutomaticallyIfDue()
        } else {
            automaticTimer?.invalidate()
            automaticTimer = nil
            removeAutomaticObservers()
            if !activeCheckIsManual {
                checkGeneration += 1
                dataTask?.cancel()
                dataTask = nil
            }
            hasPendingToastReminder = false
        }
    }

    func setAutomaticallyDownloadsUpdates(_ enabled: Bool) {
        automaticallyDownloadsUpdates = enabled
        guard usesSparkle else { return }
        ensureSparkleStarted()
        sparkleController?.updater.automaticallyDownloadsUpdates = enabled
    }

    func checkForUpdatesInteractively() {
        if usesSparkle {
            ensureSparkleStarted()
            NSApp.activate(ignoringOtherApps: true)
            sparkleController?.checkForUpdates(nil)
            return
        }
        checkManually()
    }

    func checkManually() {
        if usesSparkle {
            checkForUpdatesInteractively()
            return
        }
        performCheck(manual: true)
    }

    func shouldAttachUpdateReminderToStandardToast(at now: Date = Date()) -> Bool {
        let policy = UpdateToastReminderPolicy(
            lastDisplayedAt: defaults.object(forKey: Self.lastToastReminderKey) as? Date
        )
        return hasPendingToastReminder && policy.shouldDisplay(
            at: now,
            automaticRemindersEnabled: automaticRemindersEnabled,
            hasAvailableUpdate: availableRelease != nil,
            isLightReminderMode: false
        )
    }

    func recordUpdateReminderDisplayed(at date: Date = Date()) {
        guard hasPendingToastReminder else { return }
        var policy = UpdateToastReminderPolicy(
            lastDisplayedAt: defaults.object(forKey: Self.lastToastReminderKey) as? Date
        )
        policy.recordDisplayed(at: date)
        defaults.set(policy.lastDisplayedAt, forKey: Self.lastToastReminderKey)
        hasPendingToastReminder = false
    }

    private func ensureSparkleStarted() {
        guard usesSparkle else { return }
        if sparkleController == nil {
            let delegate = SparkleBridgeDelegate(service: self)
            let controller = SPUStandardUpdaterController(
                startingUpdater: false,
                updaterDelegate: delegate,
                userDriverDelegate: delegate
            )
            sparkleDelegate = delegate
            sparkleController = controller
        }
        guard !sparkleStarted, let controller = sparkleController else { return }
        sparkleStarted = true
        controller.updater.automaticallyChecksForUpdates = automaticRemindersEnabled
        automaticallyDownloadsUpdates = controller.updater.automaticallyDownloadsUpdates
        refreshLastUpdateCheckDate()
        controller.startUpdater()
    }

    fileprivate func refreshLastUpdateCheckDate() {
        let latest = sparkleController?.updater.lastUpdateCheckDate
            ?? (defaults.object(forKey: Self.sparkleLastCheckTimeKey) as? Date)
            ?? (defaults.object(forKey: Self.lastSuccessfulCheckKey) as? Date)
        if lastUpdateCheckDate != latest {
            lastUpdateCheckDate = latest
        }
    }

    fileprivate func handleSparkleFoundUpdate(_ item: SUAppcastItem, willShowSparkleUI: Bool = false) {
        let versionString = item.displayVersionString.isEmpty ? item.versionString : item.displayVersionString
        let parsedVersion = SemanticVersion(tag: versionString) ?? SemanticVersion(tag: item.versionString)
        guard let version = parsedVersion else { return }
        let pageURL: URL
        if let infoURL = item.infoURL,
           infoURL.scheme?.lowercased() == "https",
           infoURL.host?.lowercased() == "github.com" {
            pageURL = infoURL
        } else {
            pageURL = URL(string: "https://github.com/OM-KEN/Copied/releases/tag/v\(version.description)")
                ?? AppRelease.defaultReleasesPageURL
        }
        let release = AppRelease(
            version: version,
            pageURL: pageURL,
            isImportantUpdate: item.isCriticalUpdate,
            releaseNotes: item.itemDescription ?? ""
        )
        availableRelease = release
        cacheRelease(release)
        status = .updateAvailable(version)
        if willShowSparkleUI {
            hasPendingToastReminder = false
        } else if automaticRemindersEnabled {
            hasPendingToastReminder = true
        }
        if let updater = sparkleController?.updater {
            automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
        }
        refreshLastUpdateCheckDate()
    }

    fileprivate func handleSparkleDidNotFindUpdate() {
        availableRelease = nil
        hasPendingToastReminder = false
        status = .upToDate
        clearCachedRelease()
        refreshLastUpdateCheckDate()
    }

    fileprivate func syncSparkleStateAfterCycle() {
        if let updater = sparkleController?.updater {
            automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
        }
        refreshLastUpdateCheckDate()
    }

    private func installAutomaticTriggersIfNeeded() {
        if automaticTimer == nil {
            automaticTimer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) {
                [weak self] _ in self?.checkAutomaticallyIfDue()
            }
        }
        guard observers.isEmpty else { return }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.checkAutomaticallyIfDue() })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.checkAutomaticallyIfDue() })
    }

    private func removeAutomaticObservers() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
    }

    private func checkAutomaticallyIfDue() {
        guard automaticRemindersEnabled, dataTask == nil else { return }
        let schedule = loadSchedule()
        guard schedule.shouldRunAutomaticCheck(at: Date(), enabled: true) else { return }
        performCheck(manual: false)
    }

    private func performCheck(manual: Bool) {
        if let dataTask {
            guard manual else { return }
            checkGeneration += 1
            dataTask.cancel()
            self.dataTask = nil
        }
        if manual {
            status = .checking
        } else if !automaticRemindersEnabled {
            return
        }
        activeCheckIsManual = manual
        checkGeneration += 1
        let generation = checkGeneration

        var request = URLRequest(url: Self.latestReleaseURL)
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Copied/\(AppVersion.currentString)", forHTTPHeaderField: "User-Agent")

        dataTask = session.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                self?.finishCheck(
                    data: data,
                    response: response,
                    error: error,
                    manual: manual,
                    generation: generation
                )
            }
        }
        dataTask?.resume()
    }

    private func finishCheck(
        data: Data?,
        response: URLResponse?,
        error: Error?,
        manual: Bool,
        generation: Int
    ) {
        guard generation == checkGeneration else { return }
        dataTask = nil
        activeCheckIsManual = false

        if let error {
            recordSchedule(.failure)
            if manual { status = .manualFailure(error.localizedDescription) }
            return
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            recordSchedule(.failure)
            if manual { status = .manualFailure(String(localized: "无效的服务器响应")) }
            return
        }

        switch LatestReleaseParser.parse(statusCode: httpResponse.statusCode, data: data ?? Data()) {
        case .noStableRelease:
            recordSchedule(.noStableRelease)
            availableRelease = nil
            hasPendingToastReminder = false
            status = .noStableRelease
            clearCachedRelease()

        case .failure:
            recordSchedule(.failure)
            if manual {
                status = .manualFailure(String(localized: "无法读取更新信息"))
            }

        case let .release(release):
            recordSchedule(.success)
            guard let currentVersion = currentVersionProvider() else {
                if manual { status = .manualFailure(String(localized: "当前版本号无效")) }
                return
            }
            if release.version > currentVersion {
                availableRelease = release
                cacheRelease(release)
                status = .updateAvailable(release.version)
                if !manual, automaticRemindersEnabled {
                    hasPendingToastReminder = true
                    presentImportantUpdateIfNeeded()
                }
            } else {
                availableRelease = nil
                hasPendingToastReminder = false
                status = .upToDate
                clearCachedRelease()
            }
        }
    }

    private func loadSchedule() -> AppUpdateSchedule {
        AppUpdateSchedule(
            lastSuccessfulCheck: defaults.object(forKey: Self.lastSuccessfulCheckKey) as? Date,
            lastFailedCheck: defaults.object(forKey: Self.lastFailedCheckKey) as? Date
        )
    }

    private func recordSchedule(_ outcome: AppUpdateCheckOutcome) {
        var schedule = loadSchedule()
        schedule.record(outcome, at: Date())
        defaults.set(schedule.lastSuccessfulCheck, forKey: Self.lastSuccessfulCheckKey)
        defaults.set(schedule.lastFailedCheck, forKey: Self.lastFailedCheckKey)
        if let lastSuccessfulCheck = schedule.lastSuccessfulCheck {
            lastUpdateCheckDate = lastSuccessfulCheck
        }
    }

    private func restoreCachedRelease() {
        guard let versionString = defaults.string(forKey: Self.cachedReleaseVersionKey),
              let version = SemanticVersion(tag: versionString),
              let urlString = defaults.string(forKey: Self.cachedReleaseURLKey),
              let pageURL = URL(string: urlString),
              let currentVersion = currentVersionProvider() else {
            clearCachedRelease()
            return
        }
        let release = AppRelease(
            version: version,
            pageURL: pageURL,
            isImportantUpdate: defaults.bool(forKey: Self.cachedReleaseImportantKey),
            releaseNotes: defaults.string(forKey: Self.cachedReleaseNotesKey) ?? ""
        )
        guard release.hasTrustedPageURL else {
            clearCachedRelease()
            return
        }
        if version > currentVersion {
            availableRelease = release
            status = .updateAvailable(version)
            hasPendingToastReminder = automaticRemindersEnabled
        } else {
            availableRelease = nil
            status = .upToDate
            clearCachedRelease()
        }
    }

    private func cacheRelease(_ release: AppRelease) {
        guard release.hasTrustedPageURL else { return }
        defaults.set(release.version.description, forKey: Self.cachedReleaseVersionKey)
        defaults.set(release.pageURL.absoluteString, forKey: Self.cachedReleaseURLKey)
        defaults.set(release.isImportantUpdate, forKey: Self.cachedReleaseImportantKey)
        defaults.set(release.releaseNotes, forKey: Self.cachedReleaseNotesKey)
    }

    private func clearCachedRelease() {
        defaults.removeObject(forKey: Self.cachedReleaseVersionKey)
        defaults.removeObject(forKey: Self.cachedReleaseURLKey)
        defaults.removeObject(forKey: Self.cachedReleaseImportantKey)
        defaults.removeObject(forKey: Self.cachedReleaseNotesKey)
    }

    private func presentImportantUpdateIfNeeded() {
        guard automaticRemindersEnabled,
              let release = availableRelease, release.isImportantUpdate,
              let currentVersion = currentVersionProvider(), release.version > currentVersion,
              let presenter = importantUpdatePresenter else { return }
        if let displayedVersionString = defaults.string(forKey: Self.lastImportantPromptVersionKey),
           let displayedVersion = SemanticVersion(tag: displayedVersionString),
           release.version <= displayedVersion { return }
        guard presenter(release) else { return }
        defaults.set(release.version.description, forKey: Self.lastImportantPromptVersionKey)
    }

    func stopForTesting() {
        checkGeneration += 1
        dataTask?.cancel()
        dataTask = nil
        automaticTimer?.invalidate()
        automaticTimer = nil
        removeAutomaticObservers()
    }
}

private final class SparkleBridgeDelegate: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private weak var service: AppUpdateService?

    init(service: AppUpdateService) {
        self.service = service
        super.init()
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
        false
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        runOnMain { [weak self] in
            self?.service?.handleSparkleFoundUpdate(item)
        }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        runOnMain { [weak self] in
            self?.service?.handleSparkleDidNotFindUpdate()
        }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        runOnMain { [weak self] in
            self?.service?.handleSparkleDidNotFindUpdate()
        }
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        runOnMain { [weak self] in
            self?.service?.syncSparkleStateAfterCycle()
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        runOnMain { [weak self] in
            self?.service?.syncSparkleStateAfterCycle()
        }
    }

    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        update.isCriticalUpdate
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        runOnMain { [weak self] in
            self?.service?.handleSparkleFoundUpdate(update, willShowSparkleUI: handleShowingUpdate)
            if handleShowingUpdate {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    func standardUserDriverWillShowModalAlert() {
        runOnMain {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func standardUserDriverWillFinishUpdateSession() {
        runOnMain { [weak self] in
            self?.service?.syncSparkleStateAfterCycle()
        }
    }

    private func runOnMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}
