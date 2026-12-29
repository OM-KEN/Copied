import SwiftUI
import AppKit
import ServiceManagement

enum FirstResponseWarmUp {
    private static let detectionPipelineCandidate = "这是 Copied 首次响应预热文本"

    static func perform(using toastController: ToastWindowController) {
        EntityDetectorWarmUp.perform()
        _ = DetectionRegistry.shared.detectAll(in: detectionPipelineCandidate)
        let source = SourceAppDetector.detect()
        toastController.showStartupNotice(using: source)
    }
}

enum SettingsNavigation {
    static let showAboutNotification = Notification.Name("CopiedShowAboutSettings")
    private static var settingsOpener: (() -> Void)?
    private static var hasPendingSettingsRequest = false
    private(set) static var requestedTab: String?

    static func requestAboutTab() {
        requestedTab = "about"
        NotificationCenter.default.post(name: showAboutNotification, object: nil)
    }

    static func clearRequest() {
        requestedTab = nil
    }

    static func requestSettings() {
        guard let settingsOpener else {
            hasPendingSettingsRequest = true
            return
        }
        settingsOpener()
    }

    static func installSettingsOpener(_ opener: @escaping () -> Void) {
        settingsOpener = opener
        if hasPendingSettingsRequest {
            hasPendingSettingsRequest = false
            DispatchQueue.main.async { requestSettings() }
        }
    }

    static func openAboutFromToast() {
        requestAboutTab()
        requestSettings()
    }
}

private struct SettingsNavigationCommands: Commands {
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        let _ = SettingsNavigation.installSettingsOpener {
            NSApp.activate(ignoringOtherApps: true)
            openSettings()
        }
        CommandGroup(replacing: .appSettings) {
            Button("设置…") {
                SettingsNavigation.requestSettings()
            }
            .keyboardShortcut(",")
        }
    }
}

struct MenuBarContent: View {
    @AppStorage("isPaused") private var isPaused = false
    @AppStorage(PopupPresentationPreferences.modeKey)
    private var popupPresentationMode = PopupPresentationMode.all.rawValue
    @ObservedObject private var updateService = AppUpdateService.shared
    @ObservedObject private var lastToastStore = LastToastStore.shared
    let onPauseToggle: (Bool) -> Void
    let onReplay: () -> Void

    var body: some View {
        Group {
            Toggle("暂停", isOn: Binding(
                get: { isPaused },
                set: { paused in
                    isPaused = paused
                    onPauseToggle(paused)
                }
            ))
            Toggle("轻打扰模式", isOn: Binding(
                get: {
                    (PopupPresentationMode(rawValue: popupPresentationMode) ?? .all)
                        == .lowInterruption
                },
                set: { enabled in
                    popupPresentationMode = enabled
                        ? PopupPresentationMode.lowInterruption.rawValue
                        : PopupPresentationMode.all.rawValue
                }
            ))
            Divider()
            Button(String(localized: "重现上一个弹窗"), action: onReplay)
                .disabled(!lastToastStore.canReplay)
            Divider()
            Button("设置…") {
                SettingsNavigation.requestSettings()
            }
            Button {
                if updateService.usesSparkle && updateService.showsMenuUpdateIndicator {
                    updateService.checkForUpdatesInteractively()
                } else {
                    SettingsNavigation.requestAboutTab()
                    SettingsNavigation.requestSettings()
                }
            } label: {
                if updateService.showsMenuUpdateIndicator {
                    Text(verbatim: MenuVersionTextFormatter.string(
                        version: AppVersion.currentString,
                        hasUpdate: true
                    ))
                    + Text(" ")
                    + Text(Image(systemName: "arrow.up.circle.fill"))
                        .foregroundColor(.green)
                } else {
                    Text(verbatim: MenuVersionTextFormatter.string(
                        version: AppVersion.currentString,
                        hasUpdate: false
                    ))
                }
            }
            Divider()
            Button("退出") {
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q")
        }
    }
}

#if !COPIED_TESTING
@main
#endif
struct CopiedApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @AppStorage("showMenuBarIcon") private var showMenuBarIcon = true

    private let menuBarIcon: NSImage = {
        let icon = Bundle.main.url(forResource: "Copied-menu", withExtension: "svg")
            .flatMap { NSImage(contentsOf: $0) }
        icon?.isTemplate = true
        icon?.size = NSSize(width: 18, height: 18)
        return icon ?? NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "Copied")!
    }()

    var body: some Scene {
        MenuBarExtra(isInserted: $showMenuBarIcon) {
            MenuBarContent(
                onPauseToggle: { appDelegate.setPaused($0) },
                onReplay: { appDelegate.replayLastToast() }
            )
        } label: {
            Image(nsImage: menuBarIcon)
        }

        Settings {
            SettingsView(showMenuBarIcon: $showMenuBarIcon, onPauseToggle: { appDelegate.setPaused($0) })
        }
        .windowResizability(.contentSize)
        .commands { SettingsNavigationCommands() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let systemSettingsBundleIdentifier = "com.apple.systempreferences"

    private var monitor: ClipboardMonitor?

    private var toastController: ToastWindowController?
    private var importantUpdateController: ImportantUpdateWindowController?
    @AppStorage("copyGestureEnabled") private var copyGestureEnabled = false

    override init() {
        super.init()
    }

    init(monitor: ClipboardMonitor) {
        self.monitor = monitor
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        SettingsNavigation.requestSettings()
        return false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSLog("Copied: applicationDidFinishLaunching")

        TemporaryTextExport.cleanupExpiredFiles()

        // Pre-warm DictionaryServices asynchronously with synthetic input.
        DictionaryLookupService.scheduleWarmUp()

        // Register all built-in content detectors
        DetectionRegistry.shared.registerBuiltInDetectors()

        // Load installed plugins
        let loader = PluginLoader()
        loader.loadAllPlugins()

        toastController = ToastWindowController()
        monitor = ClipboardMonitor(toastController: toastController!)
        setPaused(UserDefaults.standard.bool(forKey: "isPaused"))
        NSLog("Copied: monitor initialized")

        // Capture changeCount first so writes during the synchronous warm-up remain observable.
        FirstResponseWarmUp.perform(using: toastController!)

        // Sync login item with system state
        // Rebuild 后签名变化可能使 macOS 清掉注册记录，此时 UserDefaults 仍为 true
        syncLoginItem()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleGlobalMouseEventTapBecameUnavailable),
            name: GlobalMouseEventCoordinator.eventTapBecameUnavailableNotification,
            object: GlobalMouseEventCoordinator.shared
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleWorkspaceApplicationActivation(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleWorkspaceApplicationTermination(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )

        // Copy gesture — restore only a prior user request backed by current permission.
        let gestureTrusted = AXIsProcessTrusted()
        let shouldEnableGesture = CopyGesturePermissionPolicy.reconciledEnabled(
            requested: copyGestureEnabled,
            accessibilityTrusted: gestureTrusted
        )
        if shouldEnableGesture {
            CopyGestureManager.shared.start()
        } else if copyGestureEnabled {
            NSLog("Copied: gesture toggle was ON but AX not trusted — resetting to OFF")
        }
        copyGestureEnabled = shouldEnableGesture
        updateGlobalMouseEventTapSuspension(
            for: NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        )

        let importantUpdateController = ImportantUpdateWindowController()
        self.importantUpdateController = importantUpdateController
        AppUpdateService.shared.installImportantUpdatePresenter { [weak importantUpdateController] release in
            importantUpdateController?.show(release) ?? false
        }
        AppUpdateService.shared.startAutomaticChecks()
    }

    @objc private func handleGlobalMouseEventTapBecameUnavailable() {
        guard copyGestureEnabled || CopyGestureManager.shared.isRunning else { return }
        copyGestureEnabled = false
        CopyGestureManager.shared.stop()
    }

    @objc private func handleWorkspaceApplicationActivation(_ notification: Notification) {
        let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
            as? NSRunningApplication
        updateGlobalMouseEventTapSuspension(for: application?.bundleIdentifier)
        SourceAppDetector.prepareIcon(for: application)
    }

    @objc private func handleWorkspaceApplicationTermination(_ notification: Notification) {
        let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
            as? NSRunningApplication
        SourceAppDetector.invalidateIcon(for: application)
    }

    private func updateGlobalMouseEventTapSuspension(for bundleIdentifier: String?) {
        let isSystemSettings = bundleIdentifier == Self.systemSettingsBundleIdentifier
        if isSystemSettings {
            GlobalMouseEventCoordinator.shared.suspendForSystemSettings()
        } else {
            GlobalMouseEventCoordinator.shared.resumeAfterSystemSettings()
        }
    }

    /// 确保 UserDefaults 中的 launchAtLogin 与 SMAppService 实际状态一致
    private func syncLoginItem() {
        let launchAtLogin = UserDefaults.standard.bool(forKey: "launchAtLogin")
        let status = SMAppService.mainApp.status
        NSLog("Copied: syncLoginItem launchAtLogin=\(launchAtLogin) SMAppService.status=\(status.rawValue)")

        if launchAtLogin && status != .enabled {
            NSLog("Copied: state mismatch — attempting re-register")
            do {
                try SMAppService.mainApp.register()
                NSLog("Copied: SMAppService re-register succeeded")
            } catch {
                NSLog("Copied: SMAppService re-register failed: \(error.localizedDescription)")
                // 注册失败，重置 UserDefaults 使其与实际状态一致
                UserDefaults.standard.set(false, forKey: "launchAtLogin")
            }
        }
    }

    func setPaused(_ paused: Bool) {
        if paused { monitor?.stop() } else { monitor?.start() }
    }

    func replayLastToast() {
        toastController?.replayLastToast()
    }
}
