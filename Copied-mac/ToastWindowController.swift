import SwiftUI
import AppKit

final class ToastWindowController {
    private var window: ToastPanel?
    private var presentationScreen: NSScreen?
    private var screenParametersObserver: NSObjectProtocol?
    private var contentView: NSView?
    private var hostingView: NSHostingView<AnyView>?
    private var expandedTextScrollView: ToastExpandedTextScrollView?
    private var expandedTextView: ToastExpandedTextView?
    private var expandedBottomBarControlsHostingView: ToastHostingView?
    private var expandedTextFrameInHosting: CGRect?
    private var expandedTextSurfaceRequestedVisible = false
    private var deferredExpandedTextGeneration = 0
    private var preparedExpandedText: String?
    private var preparedExpandedTextDocumentHeight: CGFloat?
    private var dismissTimer: Timer?
    private var viewModel = ToastViewModel()
    private let commandDispatcher = ToastCommandDispatcher<any ClipboardAction>()
    private let lastToastStore: LastToastStore
    private var presentationGeneration = 0
    private var isReplayPresentation = false
    private var copyCombo = ClipboardCopyCombo()
    private let copyComboPresentation = ToastCopyComboPresentation()
    private var visibleCopyIdentity: ClipboardCopyIdentity?
    private var replacementCopyIdentity: ClipboardCopyIdentity?
    private var pendingCopy: (revision: ClipboardRevision, source: SourceAppInfo)?
    private var copyContentReusable = false
    private var actionsResolved = false
    private var copyComboEnabled = true
    private var copyComboExpiry: DispatchWorkItem?
    private var copyComboGeneration = 0
    private var copyMotionMayStart = false

    private var isDismissing = false
    private var dismissGeneration = 0
    private var dismissTimerGeneration = 0
    private var quickTriggerContextGeneration = 0
    private lazy var quickTriggerCoordinator: QuickTriggerCoordinator = {
        let coordinator = QuickTriggerCoordinator()
        coordinator.onPerformPrimary = { [weak self] in
            self?.handleCommand(.performPrimary)
        }
        coordinator.onVisualStateChanged = { [weak self] state in
            self?.viewModel.quickTriggerVisualState = state
        }
        return coordinator
    }()
    private let displayDuration: TimeInterval = 3.0
    private let startupNoticeDuration: TimeInterval = 1.0
    private let minimumActionableDuration: TimeInterval = 1.5

    private var isExpandingOrCollapsing = false
    private var currentContent: ClipboardContent?
    private var currentRevision: ClipboardRevision?
    private var resourcesCancelledRevision: ClipboardRevision?
    private var textExportToken: UUID?
    private var lastPresentedRevision: ClipboardRevision?
    private var lastRevisionPresentationTime = Date.distantPast
    private var entranceStyle: ToastEntranceStyle = .standard
    private var dismissDeadline: Date?
    private var hasShownStartupNotice = false
    private var pausesDismissWhileHovered = true
    var onRevisionResourcesShouldCancel: ((ClipboardRevision) -> Void)?

    init(lastToastStore: LastToastStore = .shared) {
        self.lastToastStore = lastToastStore
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.updateWindowSize()
        }
    }

    deinit {
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
    }

    func setCopyComboEnabled(_ enabled: Bool) {
        guard copyComboEnabled != enabled else { return }
        copyComboEnabled = enabled
        interruptCopyCombo()
        visibleCopyIdentity = nil
        replacementCopyIdentity = nil
        if let pendingCopy {
            self.pendingCopy = nil
            showPending(revision: pendingCopy.revision, source: pendingCopy.source)
        }
    }

    func invalidateCopyReuse() { copyContentReusable = false }

    private var canRetainCopyContent: Bool {
        copyComboEnabled && copyContentReusable && visibleCopyIdentity != nil
            && window?.isVisible == true && !isDismissing && !isReplayPresentation
            && !isExpandingOrCollapsing && !viewModel.isExpanded && viewModel.isContentReady
    }

    var copyIdentityForComparison: ClipboardCopyIdentity? {
        guard copyComboEnabled, window?.isVisible == true, !isDismissing,
              !isReplayPresentation, !isExpandingOrCollapsing,
              viewModel.isContentReady, !viewModel.isExpanded else { return nil }
        return copyCombo.comparisonIdentity ?? (canRetainCopyContent ? visibleCopyIdentity : nil)
    }

    func contentForCopyReuse(
        matching identity: ClipboardCopyIdentity
    ) -> (content: ClipboardContent, actionsResolved: Bool)? {
        guard canRetainCopyContent, visibleCopyIdentity == identity,
              let currentContent, currentContent.revision == currentRevision else { return nil }
        return (currentContent, actionsResolved)
    }

    private func cancelPendingCopyRead() {
        guard let pendingCopy else { return }
        self.pendingCopy = nil
        onRevisionResourcesShouldCancel?(pendingCopy.revision)
    }

    /// Observation precedes representation access; confirmation arrives from the base lane.
    func observeCopyRevision(
        _ revision: ClipboardRevision,
        at time: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard copyComboEnabled else { return }
        let continues = window?.isVisible == true && !isDismissing
            && !isReplayPresentation && !isExpandingOrCollapsing
            && viewModel.isContentReady && !viewModel.isExpanded
        guard copyCombo.observe(revision, at: time, continuesVisiblePresentation: continues) else { return }
        copyMotionMayStart = !copyComboPresentation.motionActive
        if pendingCopy != nil {
            pendingCopy = nil
            if isMouseInsideCard() { pauseDismissTimer() } else { startDismissTimer() }
        }
        if !continues { clearCopyComboDecoration() }
    }

    func confirmCopyIdentity(
        _ identity: ClipboardCopyIdentity?,
        revision: ClipboardRevision,
        coalescingWithVisibleToast: Bool = false
    ) {
        if currentRevision == revision, copyComboPresentation.isPendingReplacement {
            let sameContent = identity != nil && identity == replacementCopyIdentity
            copyComboPresentation.isPendingReplacement = false
            replacementCopyIdentity = nil
            if !sameContent {
                clearCopyComboDecoration()
                copyComboPresentation.entranceSuppressed = false
                copyComboPresentation.entranceTrigger &+= 1
            }
        }
        guard copyComboEnabled, copyCombo.awaitsConfirmation(revision) else { return }
        guard let hit = copyCombo.confirm(identity, revision: revision) else {
            copyContentReusable = false
            clearCopyComboDecoration()
            return
        }
        guard window?.isVisible == true, !isDismissing, !isReplayPresentation,
              !isExpandingOrCollapsing, !viewModel.isExpanded, viewModel.isContentReady else { return }
        let preservesCurrentMotion = copyComboPresentation.motionActive
            && identity != nil && visibleCopyIdentity == identity
        if currentRevision == revision {
            visibleCopyIdentity = identity
            copyContentReusable = identity != nil
        } else {
            // Coalescing decorates the already-allowed card without transferring its
            // revision, content, source, or Action to the newer copy.
            guard coalescingWithVisibleToast, visibleCopyIdentity == identity else {
                copyContentReusable = false
                clearCopyComboDecoration()
                return
            }
        }
        guard hit.count >= 2 || preservesCurrentMotion else {
            clearCopyComboDecoration()
            return
        }
        if !copyComboPresentation.hasEcho {
            copyComboPresentation.count = hit.count
            copyComboPresentation.entranceSuppressed = true
            updateWindowSize()
        }
        if copyComboPresentation.activate(
            hit, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            mayStartMotion: copyMotionMayStart
        ) {
            scheduleCopyComboSettle()
        }
        requestWindowLayout()
    }

    private func scheduleCopyComboSettle() {
        copyComboExpiry?.cancel()
        copyComboGeneration &+= 1
        let generation = copyComboGeneration
        let expiry = DispatchWorkItem { [weak self] in
            guard let self, self.copyComboGeneration == generation else { return }
            self.copyComboPresentation.stopMotion()
            self.copyComboExpiry = nil
            self.requestWindowLayout()
        }
        copyComboExpiry = expiry
        DispatchQueue.main.asyncAfter(
            deadline: .now() + ToastCopyComboPresentation.displayDuration, execute: expiry
        )
    }

    func interruptCopyCombo() {
        copyContentReusable = false
        if visibleCopyIdentity?.hasPreparedDigest != true { visibleCopyIdentity = nil }
        replacementCopyIdentity = nil
        copyCombo.reset()
        copyMotionMayStart = false
        copyComboExpiry?.cancel()
        copyComboExpiry = nil
        copyComboGeneration &+= 1
        if !isDismissing && !copyComboPresentation.isDismissing {
            clearCopyComboDecoration()
        }
    }

    private func clearCopyComboDecoration(preservingMotion: Bool = false) {
        let needsLayout = copyComboPresentation.hasEcho
        copyComboPresentation.clear(preservingMotion: preservingMotion)
        if needsLayout { requestWindowLayout() }
    }

    @discardableResult
    func replayLastToast() -> Bool {
        guard let snapshot = lastToastStore.snapshotForReplay() else { return false }
        cancelPendingCopyRead()
        interruptCopyCombo()
        visibleCopyIdentity = nil
        if window?.isVisible == true, !isDismissing,
           currentRevision == snapshot.content.revision, viewModel.isContentReady {
            if !viewModel.isExpanded, !isExpandingOrCollapsing {
                if isMouseInsideCard() { pauseDismissTimer() } else { startDismissTimer() }
            }
            return true
        }

        removeAllMonitors()
        pauseDismissTimer()
        var content = snapshot.content
        content.detailIsLoading = false
        viewModel.configure(with: content, source: snapshot.source)
        viewModel.applyActions(primary: snapshot.primaryAction, menu: snapshot.menuActions)
        viewModel.resultOverlay = snapshot.resultOverlay
        viewModel.showsUpdateReminder = snapshot.showsUpdateReminder
        currentContent = content
        currentRevision = content.revision
        resourcesCancelledRevision = nil
        textExportToken = nil
        quickTriggerContextGeneration &+= 1
        presentConfiguredToast(
            autoDismissAfter: displayDuration,
            pausesDismissWhileHovered: true,
            isReplay: true
        )
        refreshQuickTriggerContextIfEligible()
        return window?.isVisible == true
    }

    func clearLastToast() {
        lastToastStore.clear()
    }

    private func recordLastToast() {
        guard window?.isVisible == true, !isDismissing,
              currentRevision == viewModel.revision,
              let snapshot = LastToastSnapshot(viewModel: viewModel) else { return }
        lastToastStore.record(snapshot)
    }

    func showStartupNotice(using source: SourceAppInfo) {
        guard !hasShownStartupNotice else { return }
        hasShownStartupNotice = true
        interruptCopyCombo()
        pauseDismissTimer()
        viewModel.configureStartupNotice(source: source)
        currentContent = nil
        currentRevision = nil
        resourcesCancelledRevision = nil
        textExportToken = nil
        presentConfiguredToast(
            autoDismissAfter: startupNoticeDuration,
            pausesDismissWhileHovered: false
        )
    }

    func showReminder(revision: ClipboardRevision, hidesContent: Bool = false) {
        interruptCopyCombo()
        removeAllMonitors()
        pauseDismissTimer()
        viewModel.configureReminderNotice(revision: revision, hidesContent: hidesContent)
        currentContent = nil
        currentRevision = revision
        resourcesCancelledRevision = nil
        textExportToken = nil
        quickTriggerContextGeneration &+= 1
        presentConfiguredToast(
            autoDismissAfter: displayDuration,
            pausesDismissWhileHovered: true
        )
    }

    func show(content: ClipboardContent, source: SourceAppInfo,
              reusingActions: Bool = false, copyIdentity: ClipboardCopyIdentity? = nil
    ) {
        if canRetainCopyContent, copyComboPresentation.motionActive,
           copyIdentity != nil, copyIdentity == visibleCopyIdentity,
           currentContent?.litheMetadata == content.litheMetadata {
            // This is still the same visible card and the same motion round.
            // Transfer revision ownership without replacing its native host.
            pendingCopy = nil
            copyContentReusable = false
            actionsResolved = reusingActions
            viewModel.adoptConfirmedCopy(content, source: source, reusingActions: reusingActions)
            currentContent = content
            currentRevision = content.revision
            resourcesCancelledRevision = nil
            textExportToken = nil
            quickTriggerContextGeneration &+= 1
            lastPresentedRevision = content.revision
            lastRevisionPresentationTime = Date()
            lastToastStore.beginPresentation(revision: content.revision)
            recordLastToast()
            refreshQuickTriggerContextIfEligible()
            if isMouseInsideCard() { pauseDismissTimer() }
            else { startDismissTimer(after: displayDuration) }
            requestWindowLayout()
            return
        }

        let primary = reusingActions ? viewModel.primaryAction : nil
        let menu = reusingActions ? viewModel.menuActions : []
        pendingCopy = nil
        copyContentReusable = false
        actionsResolved = reusingActions
        removeAllMonitors()
        pauseDismissTimer()
        viewModel.configure(with: content, source: source)
        if reusingActions { viewModel.applyActions(primary: primary, menu: menu) }
        viewModel.showsUpdateReminder = AppUpdateService.shared
            .shouldAttachUpdateReminderToStandardToast()
        currentContent = content
        currentRevision = content.revision
        resourcesCancelledRevision = nil
        textExportToken = nil
        quickTriggerContextGeneration &+= 1
        presentConfiguredToast(
            autoDismissAfter: displayDuration,
            pausesDismissWhileHovered: true
        )
    }

    /// Creates the first frame for a revision. This method performs no clipboard reads.
    func showPending(revision: ClipboardRevision, source: SourceAppInfo) {
        removeAllMonitors()
        pauseDismissTimer()
        if canRetainCopyContent {
            // The existing card still belongs to its confirmed revision. Keep it
            // intact until the base lane identifies the newly observed copy.
            pendingCopy = (revision, source)
            quickTriggerContextGeneration &+= 1
            return
        }
        pendingCopy = nil
        copyContentReusable = false
        actionsResolved = false
        viewModel.configurePending(revision: revision, source: source)
        currentContent = nil
        currentRevision = revision
        resourcesCancelledRevision = nil
        textExportToken = nil
        quickTriggerContextGeneration &+= 1
        presentConfiguredToast(
            autoDismissAfter: displayDuration,
            pausesDismissWhileHovered: true
        )
        // Pending has no independent lifetime. ClipboardMonitor owns the 3-second
        // load timeout and decides whether it becomes a visible failure or is silent.
        pauseDismissTimer()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.currentRevision == revision,
                  self.viewModel.revision == revision else { return }
            self.viewModel.showLoadingIfPending()
        }
    }

    func applyBaseContent(
        _ content: ClipboardContent,
        source: SourceAppInfo,
        revision: ClipboardRevision,
        copyIdentity: ClipboardCopyIdentity? = nil,
        reusingActions: Bool = false
    ) {
        if pendingCopy?.revision == revision {
            if copyIdentity == nil || copyIdentity != visibleCopyIdentity {
                visibleCopyIdentity = nil
            }
            show(content: content, source: source, reusingActions: reusingActions, copyIdentity: copyIdentity)
            return
        }
        guard currentRevision == revision,
              !isReplayPresentation,
              viewModel.acceptsContentUpdate(revision: revision),
              window?.isVisible == true else { return }
        viewModel.configure(with: content, source: source)
        copyContentReusable = false
        actionsResolved = false
        viewModel.showsUpdateReminder = AppUpdateService.shared
            .shouldAttachUpdateReminderToStandardToast()
        currentContent = content
        quickTriggerContextGeneration &+= 1
        if viewModel.showsUpdateReminder {
            AppUpdateService.shared.recordUpdateReminderDisplayed()
        }
        if isMouseInsideCard() {
            pauseDismissTimer()
        } else {
            startDismissTimer(after: displayDuration)
        }
        recordLastToast()
    }

    func applyEnrichment(_ content: ClipboardContent, revision: ClipboardRevision) {
        guard currentRevision == revision,
              viewModel.revision == revision,
              viewModel.isContentReady, !isReplayPresentation,
              window?.isVisible == true else { return }
        currentContent = content
        viewModel.applyEnrichment(content)
        recordLastToast()
    }

    func applyActions(
        primary: (any ClipboardAction)?,
        menu: [any ClipboardAction],
        revision: ClipboardRevision
    ) {
        guard currentRevision == revision,
              viewModel.revision == revision,
              viewModel.isContentReady, !isReplayPresentation,
              window?.isVisible == true else { return }
        viewModel.applyActions(primary: primary, menu: menu)
        actionsResolved = true
        requestWindowLayout()
        quickTriggerContextGeneration &+= 1
        if primary != nil {
            refreshQuickTriggerContextIfEligible()
            let generation = presentationGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.presentationGeneration == generation,
                      self.currentRevision == revision, !self.isDismissing,
                      self.window?.isVisible == true else { return }
                self.ensureMinimumActionableTime()
            }
        }
        recordLastToast()
    }

    func showFailure(revision: ClipboardRevision) {
        if let pendingCopy, pendingCopy.revision == revision {
            self.pendingCopy = nil
            copyContentReusable = false
            showPending(revision: revision, source: pendingCopy.source)
        }
        guard currentRevision == revision, viewModel.revision == revision,
              !viewModel.isReminderNotice, !isReplayPresentation else { return }
        interruptCopyCombo()
        visibleCopyIdentity = nil
        removeAllMonitors()
        viewModel.configureFailure()
        currentContent = nil
        lastToastStore.clear()
        if isMouseInsideCard() {
            pauseDismissTimer()
        } else {
            startDismissTimer(after: displayDuration)
        }
    }

    func dismissSilently(revision: ClipboardRevision) {
        if pendingCopy?.revision == revision {
            dismissToast(animated: false)
            return
        }
        guard currentRevision == revision, viewModel.revision == revision,
              !isReplayPresentation else { return }
        removeAllMonitors()
        pauseDismissTimer()
        clearCurrentRevisionForDismissal()
        dismissToast(animated: false)
    }

    private func presentConfiguredToast(
        autoDismissAfter duration: TimeInterval,
        pausesDismissWhileHovered: Bool,
        isReplay: Bool = false
    ) {
        // Active identical copies return from show() before this fresh-host path.
        // A fresh presentation must not inherit an unrelated active trajectory.
        if copyComboPresentation.motionActive || copyComboExpiry != nil {
            copyComboExpiry?.cancel()
            copyComboExpiry = nil
            copyComboGeneration &+= 1
            copyComboPresentation.stopMotion()
        }
        pendingCopy = nil
        let previousWindow = window
        let previousHosting = hostingView
        let replacement = previousWindow?.isVisible == true && !isDismissing
            && copyComboEnabled && visibleCopyIdentity != nil
            && !isReplay && !viewModel.isNotice
        if !replacement { clearCopyComboDecoration(preservingMotion: true) }
        replacementCopyIdentity = replacement ? visibleCopyIdentity : nil
        visibleCopyIdentity = nil
        let now = Date()
        let replacesVisibleRevision = window?.isVisible == true
            && currentRevision != nil
            && lastPresentedRevision != nil
            && currentRevision != lastPresentedRevision
            && now.timeIntervalSince(lastRevisionPresentationTime) < 0.5
        entranceStyle = isReplay ? .replay : (replacesVisibleRevision ? .rapidReplacement : .standard)
        isReplayPresentation = isReplay
        presentationGeneration &+= 1
        copyComboPresentation.owner = presentationGeneration
        copyComboPresentation.entranceSuppressed = replacement
        copyComboPresentation.isPendingReplacement = replacement
        if let currentRevision, !isReplay {
            lastPresentedRevision = currentRevision
            lastRevisionPresentationTime = now
        }
        self.pausesDismissWhileHovered = pausesDismissWhileHovered
        presentationScreen = ToastScreenSelection.current()
        isDismissing = false
        isExpandingOrCollapsing = false
        resetExpandedTextLayoutState()
        dismissGeneration += 1
        dismissTimerGeneration &+= 1
        contentView?.layer?.filters = nil
        contentView?.layer?.removeAnimation(forKey: "dismissBlurAnim")
        contentView?.layer?.removeAnimation(forKey: "expandBlurAnim")
        // Always recreate window for fresh Space association.
        // Fullscreen Spaces can lose track of reused windows after
        // extended use, causing the toast to silently not appear.
        window = nil
        contentView = nil
        expandedTextScrollView = nil
        expandedTextView = nil
        expandedBottomBarControlsHostingView = nil
        expandedTextFrameInHosting = nil
        expandedTextSurfaceRequestedVisible = false
        createWindow()

        let toastCard = makeToastView()

        let newHosting = ToastHostingView(rootView: AnyView(toastCard))
        newHosting.wantsLayer = true
        newHosting.layer?.backgroundColor = NSColor.clear.cgColor
        newHosting.translatesAutoresizingMaskIntoConstraints = true

        hostingView = newHosting
        contentView?.addSubview(newHosting)
        newHosting.layoutSubtreeIfNeeded()

        guard let screen = presentationScreen else {
            previousWindow?.orderOut(nil)
            previousHosting?.removeFromSuperview()
            NSLog("Copied: no screen is available for the toast")
            return
        }
        let panelSize = newHosting.fittingSize
        let windowSize = ExpandedWindowLayoutMetrics.windowSize(
            for: panelSize,
            isExpanded: false
        )
        let x = screen.visibleFrame.midX - windowSize.width / 2
        let y = screen.frame.maxY - windowSize.height + 20
        window?.setFrame(
            NSRect(origin: NSPoint(x: x, y: y), size: windowSize),
            display: true,
            animate: false
        )
        newHosting.frame = ExpandedWindowLayoutMetrics.hostingFrame(
            for: panelSize,
            isExpanded: false
        )
        window?.alphaValue = isReplay ? 0 : 1
        if replacement, previousWindow?.isVisible == true {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                window?.orderFront(nil)
                window?.displayIfNeeded()
                newHosting.displayIfNeeded()
#if COPIED_TESTING
                if let previousWindow, let window {
                    testingBeforeRetiringWindow?(previousWindow, window)
                }
#endif
                previousWindow?.orderOut(nil)
                previousHosting?.removeFromSuperview()
            }
            CATransaction.flush()
        } else {
            window?.orderFront(nil)
#if COPIED_TESTING
            if let previousWindow, previousWindow.isVisible, let window {
                testingBeforeRetiringWindow?(previousWindow, window)
            }
#endif
            previousWindow?.orderOut(nil)
            previousHosting?.removeFromSuperview()
        }
        if isReplay {
            applyWindowBlur()
            animateWindowAlpha(to: 1, easeIn: false) { [weak self] in
                self?.removeWindowBlur()
            }
        } else if let revision = currentRevision, !viewModel.isNotice {
            lastToastStore.beginPresentation(revision: revision)
            recordLastToast()
        }
        if viewModel.showsUpdateReminder, !isReplay {
            AppUpdateService.shared.recordUpdateReminderDisplayed()
        }

        if pausesDismissWhileHovered, isMouseInsideCard() {
            pauseDismissTimer()
        } else {
            startDismissTimer(after: duration)
        }
    }

    private func makeToastView() -> ToastView {
        let generation = presentationGeneration
        let onCommand: (ToastCommand<any ClipboardAction>) -> Void = { [weak self] command in
            guard self?.presentationGeneration == generation else { return }
            self?.handleCommand(command)
        }
#if COPIED_TESTING
        testingCommandCallback = onCommand
#endif
        return ToastView(
            viewModel: viewModel,
            copyComboPresentation: copyComboPresentation,
            copyComboOwner: generation,
            startsVisible: copyComboPresentation.isPendingReplacement,
            entranceStyle: entranceStyle,
            onHoverChanged: { [weak self] hovering in
                guard self?.presentationGeneration == generation else { return }
                self?.handleHoverChanged(hovering)
            },
            onCommand: onCommand,
            onExpandedTextFrameChanged: { [weak self] frame in
                DispatchQueue.main.async {
                    guard self?.presentationGeneration == generation else { return }
                    self?.updateExpandedTextFrame(frame)
                }
            },
            onNeedsLayout: { [weak self] in
                guard self?.presentationGeneration == generation else { return }
                self?.requestWindowLayout()
            },
        )
    }

    // MARK: - Quick trigger

    private func quickTriggerAction() -> (any ClipboardAction)? {
        if let overlay = viewModel.resultOverlay {
            guard let copyText = overlay.copyText else { return nil }
            return CopyTextAction(text: copyText)
        }
        return viewModel.primaryAction
    }

    private func makeQuickTriggerContext() -> QuickTriggerCoordinator.Context {
        let generation = quickTriggerContextGeneration
        return QuickTriggerCoordinator.Context(
            id: generation,
            isValid: { [weak self] in
                self?.quickTriggerContextGeneration == generation
            },
            canPerform: { [weak self] in
                guard let self else { return false }
                return self.window?.isVisible == true
                    && !self.isDismissing
                    && !self.isExpandingOrCollapsing
                    && !self.viewModel.isExpanded
                    && !self.viewModel.isStartupNotice
                    && self.viewModel.isContentReady
                    && self.quickTriggerAction() != nil
            }
        )
    }

    private func refreshQuickTriggerContextIfEligible() {
        guard window?.isVisible == true,
              !isDismissing,
              !isExpandingOrCollapsing,
              !viewModel.isExpanded,
              viewModel.isContentReady,
              quickTriggerAction() != nil else { return }
        quickTriggerCoordinator.start(context: makeQuickTriggerContext())
    }

    // MARK: - Action execution

    func resultPresentation(for revision: ClipboardRevision) -> Int? {
        guard currentRevision == revision, viewModel.isContentReady,
              window?.isVisible == true, !isDismissing else { return nil }
        return presentationGeneration
    }

    func showResultOverlay(
        displayText: String,
        copyText: String?,
        revision: ClipboardRevision,
        presentation: Int,
        keepAlive: Bool = false
    ) {
        guard resultPresentation(for: revision) == presentation else { return }
        cancelDismiss()
        viewModel.resultOverlay = ResultOverlay(displayText: displayText, copyText: copyText)
        refreshQuickTriggerContextIfEligible()

        updateWindowSize()

        if keepAlive || isMouseInsideCard() {
            pauseDismissTimer()
        } else {
            startDismissTimer()
        }
        recordLastToast()
    }

    // MARK: - Interaction handlers

    private func handleCommand(_ command: ToastCommand<any ClipboardAction>) {
        commandDispatcher.dispatch(command) { [weak self] command in
            self?.executeCommand(command)
        }
    }

    private func executeCommand(_ command: ToastCommand<any ClipboardAction>) {
        if viewModel.isNotice {
            if case .dismiss = command {
                handleDismiss()
            }
            return
        }

        let preservesComboForDismissal: Bool = switch command {
        case .dismiss: true
        case .performPrimary: quickTriggerAction()?.performsInlineUpdate == false
        case let .performAction(action): !action.performsInlineUpdate
        default: false
        }
        if preservesComboForDismissal { copyComboPresentation.isDismissing = true }
        defer {
            if preservesComboForDismissal, !isDismissing {
                copyComboPresentation.isDismissing = false
                clearCopyComboDecoration()
            }
        }
        cancelPendingCopyRead()
        cancelResourcesForCurrentRevision()
        interruptCopyCombo()

        switch command {
        case .performPrimary:
            handlePerformAction(quickTriggerAction())
        case let .performAction(action):
            handlePerformAction(action)
        case .expand:
            handleExpand()
        case .collapse:
            handleCollapse()
        case .dismiss:
            handleDismiss()
        case .editInTextEdit:
            handleEditInTextEdit()
        case .openUpdateAbout:
            if AppUpdateService.shared.usesSparkle {
                AppUpdateService.shared.checkForUpdatesInteractively()
            } else {
                SettingsNavigation.openAboutFromToast()
            }
        }
    }

    private func handlePerformAction(_ action: (any ClipboardAction)?) {
        guard let action, let content = currentContent else { return }
        action.perform(content: content, controller: self)
        switch ToastActionDisposition(performsInlineUpdate: action.performsInlineUpdate) {
        case .keepPresented:
            // Inline-update actions (Calculate, Pinyin, Plugin transform):
            // perform updates popup content in-place, do not dismiss.
            break
        case .dismiss:
            // Regular actions: perform then dismiss.
            if !isDismissing {
                isDismissing = true
                clearCurrentRevisionForDismissal()
                dismissToast(animated: true)
            }
        }
    }

    private func handleExpand() {
        guard viewModel.canExpand, !viewModel.isExpanded,
              !isExpandingOrCollapsing else { return }
        installExpandedTextSurface()
        let expandedText = viewModel.expandedText
        let alreadyPrepared = preparedExpandedText == expandedText
            && preparedExpandedTextDocumentHeight != nil
        let requiresDeferredLayout = ExpandedTextLayoutMetrics.requiresDeferredLoading(
            for: expandedText
        ) && !alreadyPrepared
        deferredExpandedTextGeneration &+= 1
        let deferredGeneration = deferredExpandedTextGeneration
        viewModel.isExpandedTextLoading = requiresDeferredLayout
        isExpandingOrCollapsing = true
        quickTriggerCoordinator.suspend()
        cancelDismiss()
        pauseDismissTimer()

        // Phase 1: blur + fade out (same as dismissToast)
        applyWindowBlur()
        animateWindowAlpha(to: 0, easeIn: true) { [weak self] in
            guard let self else { return }
            // Switch content while invisible
            self.viewModel.isExpanded = true
            self.updateWindowSize()
            self.setExpandedTextSurfaceVisible(true)

            // Phase 2: deblur + fade in (reverse of dismissToast)
            self.animateWindowAlpha(to: 1, easeIn: false) { [weak self] in
                guard let self else { return }
                self.removeWindowBlur()
                self.isExpandingOrCollapsing = false
                if requiresDeferredLayout {
                    self.scheduleDeferredExpandedTextLayout(generation: deferredGeneration)
                } else {
                    self.focusExpandedText()
                }
            }
        }
    }

    private func scheduleDeferredExpandedTextLayout(generation: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.deferredExpandedTextGeneration == generation,
                  self.viewModel.isExpanded,
                  self.viewModel.isExpandedTextLoading,
                  !self.isExpandingOrCollapsing,
                  !self.isDismissing,
                  self.window?.isVisible == true,
                  self.expandedTextFrameInHosting != nil else { return }
            self.layoutExpandedTextSurface(allowWhileLoading: true)
            self.viewModel.isExpandedTextLoading = false
            self.expandedTextScrollView?.isHidden = self.expandedTextFrameInHosting == nil
            self.focusExpandedText()
        }
    }

    private func handleCollapse() {
        guard viewModel.isExpanded, !isExpandingOrCollapsing else { return }
        deferredExpandedTextGeneration &+= 1
        isExpandingOrCollapsing = true

        // Phase 1: blur + fade out
        applyWindowBlur()
        animateWindowAlpha(to: 0, easeIn: true) { [weak self] in
            guard let self else { return }
            // Switch content while invisible
            // Ordering out clears AppKit's key ownership; orderFront keeps it non-key.
            self.window?.orderOut(nil)
            self.setExpandedTextSurfaceVisible(false)
            self.viewModel.isExpandedTextLoading = false
            self.viewModel.isExpanded = false
            self.updateWindowSize()
            self.window?.orderFront(nil)

            // Phase 2: deblur + fade in
            self.animateWindowAlpha(to: 1, easeIn: false) { [weak self] in
                guard let self else { return }
                self.removeWindowBlur()
                self.isExpandingOrCollapsing = false
                if self.isMouseInsideCard() {
                    self.pauseDismissTimer()
                } else {
                    self.startDismissTimer()
                }
                self.quickTriggerCoordinator.resume(context: self.makeQuickTriggerContext())
            }
        }
    }

    private func focusExpandedText() {
        guard viewModel.isExpanded,
              let window,
              let textView = expandedTextView else { return }
        window.makeKey()
        window.makeFirstResponder(textView)
    }

    // MARK: - Window blur helpers

    private func applyWindowBlur() {
        guard let layer = contentView?.layer,
              let filter = CIFilter(name: "CIGaussianBlur") else { return }
        filter.setDefaults()
        filter.setValue(0.0, forKey: kCIInputRadiusKey)
        filter.name = "expandBlur"
        layer.filters = (layer.filters ?? []) + [filter]
    }

    private func removeWindowBlur() {
        contentView?.layer?.filters = nil
    }

    private func animateWindowAlpha(to alpha: CGFloat, easeIn: Bool, completion: @escaping () -> Void) {
        let gen = dismissGeneration
        let blurKeyPath = "filters.expandBlur.inputRadius"
        let fromRadius: CGFloat = alpha == 0 ? 0 : 4
        let toRadius: CGFloat = alpha == 0 ? 4 : 0

        if let layer = contentView?.layer {
            let anim = CABasicAnimation(keyPath: blurKeyPath)
            anim.fromValue = fromRadius
            anim.toValue = toRadius
            anim.duration = 0.2
            anim.timingFunction = CAMediaTimingFunction(name: easeIn ? .easeIn : .easeOut)
            anim.fillMode = .forwards
            anim.isRemovedOnCompletion = false
            layer.add(anim, forKey: "expandBlurAnim")
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: easeIn ? .easeIn : .easeOut)
            window?.animator().alphaValue = alpha
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.dismissGeneration == gen else { return }
            self.contentView?.layer?.removeAnimation(forKey: "expandBlurAnim")
            completion()
        }
    }

    private func handleEditInTextEdit() {
        guard !isDismissing, !isExpandingOrCollapsing,
              textExportToken == nil,
              let exportRevision = currentRevision else { return }
        let text = viewModel.fullTextForExport
        guard !text.isEmpty else { return }
        let token = UUID()
        textExportToken = token
        viewModel.isTextExportInProgress = true
        TemporaryTextExport.prepare(text: text) { [weak self] url in
            guard let self else {
                if let url { TemporaryTextExport.remove(url) }
                return
            }
            guard self.textExportToken == token,
                  self.currentRevision == exportRevision,
                  !self.isDismissing else {
                if let url { TemporaryTextExport.remove(url) }
                self.finishTextExportIfCurrent(token)
                return
            }
            guard let url else {
                self.finishTextExportIfCurrent(token)
                return
            }
            guard NSWorkspace.shared.open(url) else {
                TemporaryTextExport.remove(url)
                self.finishTextExportIfCurrent(token)
                return
            }
            self.finishTextExportIfCurrent(token)
            self.isDismissing = true
            self.clearCurrentRevisionForDismissal()
            self.dismissToast(animated: true)
        }
    }

    private func finishTextExportIfCurrent(_ token: UUID) {
        guard textExportToken == token else { return }
        textExportToken = nil
        viewModel.isTextExportInProgress = false
    }

    private func handleHoverChanged(_ hovering: Bool) {
        guard !isDismissing, !isExpandingOrCollapsing, pausesDismissWhileHovered else { return }
        if hovering { pauseDismissTimer() } else { startDismissTimer() }
    }

    private func handleDismiss() {
        guard !isDismissing, !isExpandingOrCollapsing else { return }
        isDismissing = true
        clearCurrentRevisionForDismissal()
        dismissToast(animated: true)
    }

    // MARK: - Dismiss

    private func cancelDismiss() {
        isDismissing = false
        dismissGeneration += 1
        dismissTimerGeneration &+= 1
        quickTriggerContextGeneration &+= 1
        contentView?.layer?.filters = nil
        contentView?.layer?.removeAnimation(forKey: "dismissBlurAnim")
        window?.alphaValue = 1.0
        window?.orderFront(nil)
        refreshQuickTriggerContextIfEligible()
    }

    /// Inline result updates must match the presentation that initiated the action.
    func showInlineResult(
        displayText: String,
        copyText: String?,
        revision: ClipboardRevision,
        presentation: Int
    ) {
        guard resultPresentation(for: revision) == presentation else { return }
        cancelDismiss()
        viewModel.resultOverlay = ResultOverlay(displayText: displayText, copyText: copyText)
        refreshQuickTriggerContextIfEligible()
        updateWindowSize()
        if isMouseInsideCard() { pauseDismissTimer() } else { startDismissTimer() }
        recordLastToast()
    }

    func startDismissTimer(after duration: TimeInterval? = nil) {
        dismissTimer?.invalidate()
        guard !viewModel.isExpanded else {
            dismissTimer = nil
            return
        }
        dismissTimerGeneration &+= 1
        let generation = dismissTimerGeneration
        let actualDuration = duration ?? displayDuration
        dismissDeadline = Date().addingTimeInterval(actualDuration)
        dismissTimer = Timer.scheduledTimer(
            withTimeInterval: actualDuration,
            repeats: false
        ) { [weak self] _ in
            guard let self,
                  self.dismissTimerGeneration == generation,
                  !self.isDismissing else { return }
            self.isDismissing = true
            self.clearCurrentRevisionForDismissal()
            self.dismissToast(animated: true)
        }
    }

    private func ensureMinimumActionableTime() {
        guard !viewModel.isExpanded else { return }
        if isMouseInsideCard() {
            pauseDismissTimer()
            return
        }
        if let delay = ClipboardPresentationLifetime.delayGuaranteeingMinimumActionTime(
            deadline: dismissDeadline,
            now: Date(),
            minimum: minimumActionableDuration
        ) {
            startDismissTimer(after: delay)
        }
    }

    private func pauseDismissTimer() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        dismissDeadline = nil
    }

    private func cancelResourcesForCurrentRevision() {
        // A reminder may disappear before the base read reaches its sound terminal.
        guard !viewModel.isReminderNotice, !isReplayPresentation,
              let revision = currentRevision,
              resourcesCancelledRevision != revision else { return }
        resourcesCancelledRevision = revision
        onRevisionResourcesShouldCancel?(revision)
    }

    private func clearCurrentRevisionForDismissal() {
        deferredExpandedTextGeneration &+= 1
        cancelResourcesForCurrentRevision()
        currentRevision = nil
    }

    private func isMouseInsideCard(at point: NSPoint? = nil) -> Bool {
        guard let window, let hostingView else { return false }
#if COPIED_TESTING
        let point = point ?? testingMouseLocation ?? NSEvent.mouseLocation
#else
        let point = point ?? NSEvent.mouseLocation
#endif
        let pointInWindow = window.convertPoint(fromScreen: point)
        let pointInHosting = hostingView.convert(pointInWindow, from: nil)
        return ToastCardLayoutMetrics.cardFrame(
            in: hostingView.bounds, isFlipped: hostingView.isFlipped,
            hasCopyCombo: copyComboPresentation.hasEcho
        ).contains(pointInHosting)
    }

    // MARK: - Window

    private func resetExpandedTextLayoutState() {
        deferredExpandedTextGeneration &+= 1
        preparedExpandedText = nil
        preparedExpandedTextDocumentHeight = nil
        viewModel.isExpandedTextLoading = false
    }

    private func installExpandedTextSurface() {
        guard expandedTextView == nil, let contentView else { return }
        let generation = presentationGeneration

        let scrollView = ToastExpandedTextScrollView(frame: .zero)
        scrollView.translatesAutoresizingMaskIntoConstraints = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.isHidden = true
        scrollView.wantsLayer = true
        scrollView.layer?.masksToBounds = true
        scrollView.onHoverChanged = { [weak self] hovering in
            guard self?.presentationGeneration == generation else { return }
            self?.handleHoverChanged(hovering)
        }

        let textView = ToastExpandedTextView(frame: .zero)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(
            width: 0,
            height: ExpandedTextLayoutMetrics.topInset
        )
        textView.textContainer?.lineFragmentPadding = 0
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(
            width: ExpandedTextLayoutMetrics.cardWidth,
            height: ExpandedTextLayoutMetrics.maximumDocumentHeight
        )
        scrollView.documentView = textView

        let bottomBarControls = ExpandedBottomBarControlsView(
            viewModel: viewModel,
            onHoverChanged: { [weak self] hovering in
                guard self?.presentationGeneration == generation else { return }
                self?.handleHoverChanged(hovering)
            },
            onCommand: { [weak self] command in
                guard self?.presentationGeneration == generation else { return }
                self?.handleCommand(command)
            }
        )
        let bottomBarControlsHosting = ToastHostingView(rootView: AnyView(bottomBarControls))
        bottomBarControlsHosting.wantsLayer = true
        bottomBarControlsHosting.layer?.backgroundColor = NSColor.clear.cgColor
        bottomBarControlsHosting.translatesAutoresizingMaskIntoConstraints = true
        bottomBarControlsHosting.isHidden = true

        contentView.addSubview(scrollView, positioned: .above, relativeTo: hostingView)
        contentView.addSubview(
            bottomBarControlsHosting,
            positioned: .above,
            relativeTo: scrollView
        )

        expandedTextScrollView = scrollView
        expandedTextView = textView
        expandedBottomBarControlsHostingView = bottomBarControlsHosting
    }

    private func layoutExpandedTextSurface(allowWhileLoading: Bool = false) {
        guard viewModel.isExpanded,
              let contentView,
              let hostingView,
              let frameInHosting = expandedTextFrameInHosting,
              let scrollView = expandedTextScrollView,
              let textView = expandedTextView,
              let bottomBarControlsHosting = expandedBottomBarControlsHostingView else { return }

        scrollView.frame = hostingView.convert(frameInHosting, to: contentView).integral
        let cardTop = frameInHosting.minY
        let bottomBarFrameInHosting = CGRect(
            x: frameInHosting.minX - ExpandedTextLayoutMetrics.horizontalInset,
            y: cardTop + ExpandedTextLayoutMetrics.totalHeight(for: viewModel.expandedText)
                - ExpandedTextLayoutMetrics.bottomBarVisualHeight,
            width: ExpandedTextLayoutMetrics.cardWidth,
            height: ExpandedTextLayoutMetrics.bottomBarVisualHeight
        )
        let bottomBarFrame = hostingView.convert(bottomBarFrameInHosting, to: contentView).integral
        bottomBarControlsHosting.frame = bottomBarFrame
        let innerCornerRadius = max(
            0,
            ToastView.cardCornerRadius - ExpandedTextLayoutMetrics.horizontalInset
        )
        scrollView.layer?.cornerRadius = innerCornerRadius
        scrollView.layer?.maskedCorners = ExpandedTextCornerPolicy.topCorners(
            isGeometryFlipped: scrollView.layer?.isGeometryFlipped ?? scrollView.isFlipped
        )

        guard allowWhileLoading || !viewModel.isExpandedTextLoading else { return }

        let viewportSize = scrollView.contentSize
        textView.setFrameSize(NSSize(width: viewportSize.width, height: viewportSize.height))
        let expandedText = viewModel.expandedText
        let documentHeight: CGFloat
        if preparedExpandedText == expandedText,
           let preparedExpandedTextDocumentHeight {
            documentHeight = preparedExpandedTextDocumentHeight
        } else {
            textView.textStorage?.setAttributedString(
                ExpandedTextLayoutMetrics.attributedText(expandedText)
            )
            if let textContainer = textView.textContainer {
                textContainer.containerSize = NSSize(
                    width: viewportSize.width,
                    height: ExpandedTextLayoutMetrics.maximumDocumentHeight
                )
                textContainer.widthTracksTextView = true
                textView.layoutManager?.ensureLayout(for: textContainer)
            }
            let usedTextRect = textView.textContainer.flatMap {
                textView.layoutManager?.usedRect(for: $0)
            } ?? .zero
            documentHeight = ExpandedTextLayoutMetrics.documentHeight(
                viewportHeight: viewportSize.height,
                usedTextMaxY: usedTextRect.maxY
            )
            preparedExpandedText = expandedText
            preparedExpandedTextDocumentHeight = documentHeight
        }
        textView.setFrameSize(NSSize(width: viewportSize.width, height: documentHeight))
        scrollView.hasVerticalScroller = documentHeight > viewportSize.height + 0.5
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func updateExpandedTextFrame(_ frame: CGRect?) {
        expandedTextFrameInHosting = frame
        guard frame != nil else {
            expandedTextScrollView?.isHidden = true
            expandedBottomBarControlsHostingView?.isHidden = true
            return
        }
        if expandedTextSurfaceRequestedVisible && viewModel.isExpanded {
            layoutExpandedTextSurface()
            expandedTextScrollView?.isHidden = viewModel.isExpandedTextLoading
            expandedBottomBarControlsHostingView?.isHidden = false
            if viewModel.isExpandedTextLoading {
                scheduleDeferredExpandedTextLayout(
                    generation: deferredExpandedTextGeneration
                )
            }
        }
    }

    private func setExpandedTextSurfaceVisible(_ visible: Bool) {
        expandedTextSurfaceRequestedVisible = visible
        if visible {
            layoutExpandedTextSurface()
        }
        expandedTextScrollView?.isHidden = !visible
            || expandedTextFrameInHosting == nil
            || viewModel.isExpandedTextLoading
        expandedBottomBarControlsHostingView?.isHidden = !visible || expandedTextFrameInHosting == nil
    }

    private func createWindow() {
        let w = ToastPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 80))
        w.animationBehavior = .none
        w.level = .floating
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        w.isMovableByWindowBackground = false
        w.isExcludedFromWindowsMenu = true
        w.ignoresMouseEvents = false
        let cv = NSView()
        cv.wantsLayer = true
        cv.layerUsesCoreImageFilters = true
        cv.layer?.backgroundColor = NSColor.clear.cgColor
        w.contentView = cv
        window = w
        contentView = cv
    }

    private var pendingLayoutGeneration: Int?

    private func requestWindowLayout() {
        let generation = dismissGeneration
        guard pendingLayoutGeneration != generation else { return }
        pendingLayoutGeneration = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingLayoutGeneration == generation else { return }
            self.pendingLayoutGeneration = nil
            guard self.dismissGeneration == generation, !self.isDismissing,
                  self.window?.isVisible == true else { return }
            self.updateWindowSize()
        }
    }

    func updateWindowSize() {
        guard !isDismissing, let hosting = hostingView,
              let screen = ToastScreenSelection.retaining(presentationScreen) else { return }
        presentationScreen = screen
        hosting.layoutSubtreeIfNeeded()
        let panelSize = hosting.fittingSize
        var h = panelSize.height
        if viewModel.isExpanded {
            // Safety cap: expanded view should never exceed content + outer padding
            let maxH: CGFloat = 340
            if h > maxH { h = maxH }
        }
        let contentSize = NSSize(width: panelSize.width, height: h)
        let windowSize = ExpandedWindowLayoutMetrics.windowSize(
            for: contentSize,
            isExpanded: viewModel.isExpanded
        )
        let x = screen.visibleFrame.midX - windowSize.width / 2
        let y = screen.frame.maxY - windowSize.height + 20
        let rect = NSRect(origin: NSPoint(x: x, y: y), size: windowSize)
        window?.setFrame(rect, display: true, animate: false)
        hosting.frame = ExpandedWindowLayoutMetrics.hostingFrame(
            for: contentSize,
            isExpanded: viewModel.isExpanded
        )
        hosting.layoutSubtreeIfNeeded()
        if viewModel.isExpanded {
            layoutExpandedTextSurface()
        }
    }

    func dismissToast(animated: Bool) {
        isDismissing = true
        copyComboPresentation.isDismissing = true
        cancelPendingCopyRead()
        interruptCopyCombo()
        visibleCopyIdentity = nil
        replacementCopyIdentity = nil
        let shouldHideSurfaceImmediately = ToastDismissSurfacePolicy.shouldHideImmediately(
            animated: animated,
            isExpanded: viewModel.isExpanded
        )
        if shouldHideSurfaceImmediately {
            setExpandedTextSurfaceVisible(false)
        }
        dismissTimer?.invalidate()
        dismissTimer = nil
        removeAllMonitors()
        if animated {
            let gen = dismissGeneration

            // 原生模糊退场动画
            if let layer = contentView?.layer, let blurFilter = CIFilter(name: "CIGaussianBlur") {
                blurFilter.setDefaults()
                blurFilter.setValue(0.0, forKey: kCIInputRadiusKey)
                blurFilter.name = "dismissBlur"
                layer.filters = [blurFilter]

                let anim = CABasicAnimation(keyPath: "filters.dismissBlur.inputRadius")
                anim.fromValue = 0.0
                anim.toValue = 4.0
                anim.duration = 0.2
                anim.timingFunction = CAMediaTimingFunction(name: .easeIn)
                anim.fillMode = .forwards
                anim.isRemovedOnCompletion = false
                layer.add(anim, forKey: "dismissBlurAnim")
            }

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                window?.animator().alphaValue = 0
            }
            // 用 GCD timer 替代 completionHandler — 不依赖 AppKit 动画回调，
            // 避免长时间运行后回调丢失导致窗口残留 alpha=0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, self.dismissGeneration == gen else { return }
                self.setExpandedTextSurfaceVisible(false)
                self.contentView?.layer?.filters = nil
                self.contentView?.layer?.removeAnimation(forKey: "dismissBlurAnim")
                self.window?.orderOut(nil)
                self.viewModel.cancelAsyncThumbnail()
                self.isDismissing = false
                self.removeAllMonitors()
                self.releasePresentation()
            }
        } else {
            dismissGeneration += 1
            contentView?.layer?.filters = nil
            window?.orderOut(nil)
            viewModel.cancelAsyncThumbnail()
            isDismissing = false
            releasePresentation()
        }
    }

    private func releasePresentation() {
        copyComboPresentation.clear()
        pendingCopy = nil
        copyContentReusable = false
        actionsResolved = false
        presentationGeneration &+= 1
        pendingLayoutGeneration = nil
        releasePresentationSurfaces()
        viewModel = ToastViewModel()
        currentContent = nil
        currentRevision = nil
        visibleCopyIdentity = nil
        isReplayPresentation = false
        pausesDismissWhileHovered = true
    }

    private func releasePresentationSurfaces() {
        resetExpandedTextLayoutState()
        hostingView?.removeFromSuperview()
        hostingView = nil
        window = nil
        presentationScreen = nil
        contentView = nil
        expandedTextScrollView = nil
        expandedTextView = nil
        expandedBottomBarControlsHostingView = nil
        expandedTextFrameInHosting = nil
        expandedTextSurfaceRequestedVisible = false
    }

    private func removeAllMonitors() {
        quickTriggerCoordinator.stop()
    }

#if COPIED_TESTING
    private(set) var testingCommandCallback: ((ToastCommand<any ClipboardAction>) -> Void)?
    var testingBeforeRetiringWindow: ((ToastPanel, ToastPanel) -> Void)?
    var testingMouseLocation: NSPoint?
    var testingViewModel: ToastViewModel { viewModel }
    var testingWindow: ToastPanel? { window }
    var testingPresentationScreen: NSScreen? { presentationScreen }
    var testingExpandedBottomBarControlsHostingView: ToastHostingView? {
        expandedBottomBarControlsHostingView
    }
    var testingEntranceStyle: ToastEntranceStyle { entranceStyle }
    var testingDismissDeadline: Date? { dismissDeadline }
    var testingCopyCombo: ToastCopyComboPresentation { copyComboPresentation }
    func testingPerformCommand(_ command: ToastCommand<any ClipboardAction>) {
        handleCommand(command)
    }
    func testingHover(_ hovered: Bool) { handleHoverChanged(hovered) }
    func testingCardContains(_ point: NSPoint) -> Bool { isMouseInsideCard(at: point) }
#endif
}
