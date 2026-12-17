import AppKit
import Carbon
import Foundation
import SwiftUI

// MARK: - App Daemon & Carbon Global HotKey (Ctrl+X / Cmd+Shift+X / Ctrl+Cmd+V)

@MainActor
final class PinDaemonApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private(set) var activePanels: [UUID: PinFloatingPanel] = [:]
    private(set) var activeToolbars: [UUID: NSPanel] = [:]
    private var localKeyMonitor: Any?
    let captureController = ScreenCaptureOverlayController()
    private let shortcutStore = ShortcutConfigurationStore(
        defaults: UserDefaults(suiteName: ShortcutConfigurationStore.suiteName)!
    )
    private var shortcutRuntime: ShortcutRuntime?
    private var shortcutSettingsModel: ShortcutSettingsModel?
    private var settingsWindowController: ShortcutSettingsWindowController?
    private var statusItem: NSStatusItem?
    private var permissionMenuItem: NSMenuItem?
    private var permissionSeparatorItem: NSMenuItem?
    var screenCaptureAccessProvider: () -> Bool = { ScreenCaptureOverlayController.hasLiveScreenCaptureAccess() }
    private var hotKeyRefs: [ShortcutAction: EventHotKeyRef] = [:]
    private var hotKeyEventHandler: EventHandlerRef?
    private var handledSettingsRequestIDs: Set<String> = []
    private var isCapturing: Bool = false
    var openSettingsOnLaunch = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        ClipboardHelper.cleanupStaleTempFiles()
        installGlobalHotKeyHandler()

        let runtime = ShortcutRuntime(
            configuration: shortcutStore.load(),
            register: { [weak self] action, binding in
                self?.registerGlobalHotKey(action, binding: binding) ?? OSStatus(paramErr)
            },
            unregister: { [weak self] action in
                self?.unregisterGlobalHotKey(action) ?? OSStatus(paramErr)
            }
        )
        shortcutRuntime = runtime
        let launchFailures = runtime.registerAtLaunch()
        for failure in launchFailures {
            fputs("[ClipLine] Warning: Failed to register \(failure.action.rawValue) hotkey (OSStatus \(failure.status))\n", stderr)
            DiagnosticsService.recordEvent(
                category: "hotkey_failure",
                message: "action=\(failure.action.rawValue) status=\(failure.status)"
            )
        }
        DiagnosticsService.recordEvent(
            category: "launch",
            message: "daemon_started hotkeys_failed=\(launchFailures.count)"
        )
        shortcutSettingsModel = ShortcutSettingsModel(
            store: shortcutStore,
            runtime: runtime,
            launchRegistrationFailures: launchFailures
        )
        setupStatusItem()

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }
            if event.keyCode == 53 { // Esc
                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                    .subtracting([.numericPad, .function])
                guard mods.isEmpty else {
                    return event
                }
                if NSApp.modalWindow != nil {
                    return event
                }
                if self.isCapturing {
                    self.captureController.cancelActiveCapture(reason: "escape key pressed")
                    self.isCapturing = false
                    return nil
                }
                if self.handleEscapeOnActivePin() {
                    return nil
                }
            }
            return event
        }

        for channel in NotificationChannels.captureChannels {
            DistributedNotificationCenter.default().addObserver(
                self,
                selector: #selector(handleExternalCaptureTrigger(_:)),
                name: NSNotification.Name(channel),
                object: nil
            )
        }
        for channel in NotificationChannels.settingsChannels {
            DistributedNotificationCenter.default().addObserver(
                self,
                selector: #selector(handleExternalSettingsRequest(_:)),
                name: NSNotification.Name(channel),
                object: nil
            )
        }
        if openSettingsOnLaunch { showShortcutSettings() }
        _ = captureController.ensureScreenCaptureAccess(showAlertOnDenial: false)
    }

    @objc private func handleExternalCaptureTrigger(_ note: Notification) {
        let mode = (note.userInfo?["mode"] as? String) ?? "interactive"
        if mode == "clipboard" {
            pinFromClipboard()
        } else if mode == "scroll" {
            startInteractiveCapture(preferScrollingCapture: true)
        } else if mode == "interactive" {
            startInteractiveCapture()
        }
    }

    @objc private func handleExternalSettingsRequest(_ note: Notification) {
        guard let requestID = note.userInfo?["requestID"] as? String,
              let replyChannel = note.userInfo?["replyChannel"] as? String,
              replyChannel == NotificationChannels.settingsAcknowledgementChannel(for: requestID) else {
            showShortcutSettings()
            return
        }

        if handledSettingsRequestIDs.insert(requestID).inserted {
            showShortcutSettings()
        }
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name(replyChannel),
            object: nil,
            userInfo: ["requestID": requestID],
            deliverImmediately: true
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        for action in Array(hotKeyRefs.keys) { _ = unregisterGlobalHotKey(action) }
        if let hotKeyEventHandler {
            RemoveEventHandler(hotKeyEventHandler)
            self.hotKeyEventHandler = nil
        }
        DistributedNotificationCenter.default().removeObserver(self)
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor) }
        localKeyMonitor = nil
    }

    private func installGlobalHotKeyHandler() {
        guard hotKeyEventHandler == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { (_, event, userData) -> OSStatus in
                guard let userData = userData, let event = event else { return noErr }
                let daemon = Unmanaged<PinDaemonApp>.fromOpaque(userData).takeUnretainedValue()
                var hkID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard status == noErr, let action = ShortcutAction.from(carbonID: hkID.id) else {
                    return noErr
                }
                Task { @MainActor in daemon.handleGlobalShortcut(action) }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &hotKeyEventHandler
        )
        if handlerStatus != noErr {
            fputs("[ClipLine] Warning: InstallEventHandler failed with OSStatus \(handlerStatus)\n", stderr)
        }
    }

    private func registerGlobalHotKey(_ action: ShortcutAction, binding: ShortcutBinding) -> OSStatus {
        guard hotKeyRefs[action] == nil, hotKeyEventHandler != nil else { return OSStatus(paramErr) }
        let hotKeyID = EventHotKeyID(
            signature: OSType(0x50583030 + action.carbonID),
            id: action.carbonID
        )
        var hotKeyRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(binding.keyCode),
            binding.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyExclusive),
            &hotKeyRef
        )
        if status == noErr, let hotKeyRef {
            hotKeyRefs[action] = hotKeyRef
        }
        return status
    }

    private func unregisterGlobalHotKey(_ action: ShortcutAction) -> OSStatus {
        guard let hotKeyRef = hotKeyRefs[action] else { return noErr }
        let status = UnregisterEventHotKey(hotKeyRef)
        if status == noErr { hotKeyRefs.removeValue(forKey: action) }
        return status
    }

    private func handleGlobalShortcut(_ action: ShortcutAction) {
        switch action {
        case .capture, .captureSecondary: startInteractiveCapture()
        case .clipboard: pinFromClipboard()
        }
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        if let button = item.button {
            button.setAccessibilityLabel("ClipLine")
        }

        let menu = NSMenu()
        menu.delegate = self

        let permItem = menuItem(L10n.shortcutMenuPermissionNeeded, action: #selector(menuOpenScreenRecordingSettings(_:)))
        permItem.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        permItem.isHidden = true
        let permSep = NSMenuItem.separator()
        permSep.isHidden = true
        permissionMenuItem = permItem
        permissionSeparatorItem = permSep
        menu.addItem(permItem)
        menu.addItem(permSep)

        let versionItem = NSMenuItem(title: "ClipLine v\(ClipLineVersion.current)", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)
        menu.addItem(.separator())
        menu.addItem(menuItem(L10n.shortcutMenuCapture, action: #selector(menuCapture(_:))))
        menu.addItem(menuItem(L10n.shortcutMenuScrollingCapture, action: #selector(menuScrollingCapture(_:))))
        menu.addItem(menuItem(L10n.shortcutMenuClipboard, action: #selector(menuClipboard(_:))))
        menu.addItem(.separator())
        menu.addItem(menuItem(L10n.shortcutMenuSettings, action: #selector(menuSettings(_:))))
        menu.addItem(.separator())
        menu.addItem(menuItem(L10n.shortcutMenuQuit, action: #selector(menuQuit(_:))))
        item.menu = menu

        refreshStatusItemPermissionState()
    }

    static func makeStatusBarIcon(hasScreenRecordingPermission: Bool) -> NSImage? {
        guard let base = NSImage(systemSymbolName: "scissors", accessibilityDescription: "ClipLine") else {
            return nil
        }
        if hasScreenRecordingPermission {
            base.isTemplate = true
            return base
        }
        // Explicitly tint the scissors via symbol configuration (and draw orange dot) so it stays legible in both light & dark menu bars
        let config = NSImage.SymbolConfiguration(paletteColors: [.labelColor])
        let tintedBase = base.withSymbolConfiguration(config) ?? base
        let size = NSSize(width: 18, height: 18)
        let composed = NSImage(size: size, flipped: false) { rect in
            tintedBase.draw(in: NSRect(x: 1, y: 1, width: 16, height: 16))
            let dotRect = NSRect(x: rect.maxX - 6.5, y: 1.0, width: 5.5, height: 5.5)
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        composed.isTemplate = false
        return composed
    }

    nonisolated func applicationDidBecomeActive(_ notification: Notification) {
        MainActor.assumeIsolated {
            _ = refreshStatusItemPermissionState()
        }
    }

    @discardableResult
    func refreshStatusItemPermissionState() -> Bool {
        let granted = screenCaptureAccessProvider()
        statusItem?.button?.image = Self.makeStatusBarIcon(hasScreenRecordingPermission: granted)
        permissionMenuItem?.title = L10n.shortcutMenuPermissionNeeded
        permissionMenuItem?.isHidden = granted
        permissionSeparatorItem?.isHidden = granted
        return granted
    }

    nonisolated func menuWillOpen(_ menu: NSMenu) {
        MainActor.assumeIsolated {
            _ = refreshStatusItemPermissionState()
        }
    }

    @objc private func menuOpenScreenRecordingSettings(_ sender: Any?) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private func menuItem(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func menuCapture(_ sender: Any?) {
        startInteractiveCapture()
    }

    @objc private func menuScrollingCapture(_ sender: Any?) {
        startInteractiveCapture(preferScrollingCapture: true)
    }

    @objc private func menuClipboard(_ sender: Any?) {
        pinFromClipboard()
    }

    @objc private func menuSettings(_ sender: Any?) {
        showShortcutSettings()
    }

    @objc private func menuQuit(_ sender: Any?) {
        NSApp.terminate(nil)
    }

    private func showShortcutSettings() {
        guard let shortcutSettingsModel else { return }
        if settingsWindowController == nil {
            settingsWindowController = ShortcutSettingsWindowController(model: shortcutSettingsModel)
        }
        settingsWindowController?.show()
    }

    func startInteractiveCapture(preferScrollingCapture: Bool = false) {
        _ = refreshStatusItemPermissionState()
        if isCapturing {
            captureController.cancelActiveCapture(reason: "retriggered")
            isCapturing = false
        }
        isCapturing = true

        captureController.beginCapture(preferScrollingCapture: preferScrollingCapture) { [weak self] result in
            guard let self = self else { return }
            self.isCapturing = false
            if let res = result {
                self.createPinWindow(fromCapture: res)
            }
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        guard isCapturing else { return }
        if captureController.isScrollingCapturePending || captureController.activeScrollingSession?.isActive == true {
            return
        }
        captureController.cancelActiveCapture(reason: "app resigned active")
        isCapturing = false
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        guard isCapturing else { return }
        captureController.cancelActiveCapture(reason: "screen parameters changed")
        isCapturing = false
    }

    @discardableResult
    func pinFromClipboard(pasteboard: NSPasteboard = .general) -> Bool {
        if let img = NSImage(pasteboard: pasteboard),
           img.size.width >= 1,
           img.size.height >= 1 {
            createPinWindow(with: img)
            return true
        }
        if let text = pasteboard.string(forType: .string),
           let cardImg = ClipboardHelper.renderTextCardImage(text) {
            createPinWindow(with: cardImg)
            return true
        }
        return false
    }

    func createPinWindow(fromCapture res: CaptureSelectionResult) {
        if res.isScrollingCapture {
            let vm = PinSessionViewModel(image: res.croppedImage)
            let screen = NSScreen.screens.first(where: { $0.frame.intersects(res.selectedScreenRect) }) ?? NSScreen.main ?? NSScreen.screens.first
            let visible = screen?.visibleFrame ?? res.fullScreenFrame
            let imgSize = res.croppedImage.size
            // Scale down initial display if the stitched long image is taller than 82% of visible screen height
            // or wider than the visible screen width minus the 32pt panel margin (preserving full resolution in baseImage)
            let maxInitialH = max(32, visible.height * 0.82)
            let maxInitialW = max(32, visible.width - PinSessionViewModel.canvasMargin * 2)
            let heightScale = imgSize.height > maxInitialH ? (maxInitialH / max(1, imgSize.height)) : 1.0
            let widthScale = imgSize.width > maxInitialW ? (maxInitialW / max(1, imgSize.width)) : 1.0
            let initialScale = max(0.01, min(1.0, min(heightScale, widthScale)))
            vm.minScale = min(0.35, initialScale)
            vm.scale = initialScale
            let dispW = round(imgSize.width * initialScale)
            let dispH = round(imgSize.height * initialScale)
            let margin = PinSessionViewModel.canvasMargin
            let originX = max(visible.minX + margin, min(visible.maxX - dispW - margin, round(res.selectedScreenRect.midX - dispW / 2)))
            let originY = max(visible.minY + margin, min(visible.maxY - dispH - margin, round(visible.midY - dispH / 2)))
            let displayRect = NSRect(x: originX, y: originY, width: dispW, height: dispH)
            let panelFrame = PinSessionViewModel.panelFrameForImageScreenRect(displayRect)
            presentPinPanel(vm: vm, frame: panelFrame)
            return
        }
        let vm = PinSessionViewModel(
            image: res.croppedImage,
            fullScreenCGImage: res.fullScreenCGImage,
            fullScreenFrame: res.fullScreenFrame,
            captureScaleFactor: res.scaleFactor,
            cropScreenRect: res.selectedScreenRect
        )
        vm.onStartScrollingCapture = makeToolbarScrollingCaptureAction(for: vm)
        let panelFrame = PinSessionViewModel.panelFrameForImageScreenRect(res.selectedScreenRect)
        presentPinPanel(vm: vm, frame: panelFrame)
    }

    func createPinWindow(with image: NSImage) {
        let vm = PinSessionViewModel(image: image)
        vm.onStartScrollingCapture = makeToolbarScrollingCaptureAction(for: vm)
        let mouse = NSEvent.mouseLocation
        let rect = NSRect(
            x: round(mouse.x - image.size.width / 2),
            y: round(mouse.y - image.size.height / 2),
            width: round(image.size.width),
            height: round(image.size.height)
        )
        let panelFrame = PinSessionViewModel.panelFrameForImageScreenRect(rect)
        presentPinPanel(vm: vm, frame: panelFrame)
    }

    private func makeToolbarScrollingCaptureAction(for vm: PinSessionViewModel) -> () -> Void {
        return { [weak self, weak vm] in
            guard let self = self, let vm = vm else { return }
            let previousPanel = vm.hostingPanel
            let previousToolbar = vm.toolbarPanel

            if let previousPanel, let previousToolbar, previousPanel.childWindows?.contains(previousToolbar) == true {
                previousPanel.removeChildWindow(previousToolbar)
            }
            previousToolbar?.sharingType = .none
            previousToolbar?.alphaValue = 0
            previousToolbar?.orderOut(nil)
            previousPanel?.sharingType = .none
            previousPanel?.alphaValue = 0
            previousPanel?.orderOut(nil)

            let handleCompletion: (CaptureSelectionResult?) -> Void = { [weak self, weak vm, weak previousPanel, weak previousToolbar] finalRes in
                guard let self = self else { return }
                self.isCapturing = false
                if let finalRes = finalRes {
                    previousPanel?.onClosePanel?()
                    self.createPinWindow(fromCapture: finalRes)
                } else if let vm, let previousPanel, !vm.isClosed {
                    previousPanel.sharingType = .readOnly
                    previousPanel.alphaValue = 1
                    previousPanel.orderFrontRegardless()
                    if let previousToolbar {
                        previousToolbar.sharingType = .readOnly
                        previousToolbar.alphaValue = 1
                        if vm.showToolbar {
                            if previousPanel.childWindows?.contains(previousToolbar) != true {
                                previousPanel.addChildWindow(previousToolbar, ordered: .above)
                            }
                            previousToolbar.order(.above, relativeTo: previousPanel.windowNumber)
                            previousToolbar.orderFrontRegardless()
                        }
                    }
                    NSApp.activate(ignoringOtherApps: true)
                    previousPanel.makeKeyAndOrderFront(nil)
                }
            }

            if self.isCapturing {
                self.captureController.cancelActiveCapture(reason: "retriggered from pin toolbar")
            }
            self.isCapturing = true

            if vm.canAdjustCrop,
               let fullCG = vm.fullScreenCGImage,
               let fullFrame = vm.fullScreenFrame,
               let cropRect = vm.cropScreenRect {
                let seed = CaptureSelectionResult(
                    fullScreenCGImage: fullCG,
                    fullScreenFrame: fullFrame,
                    scaleFactor: vm.captureScaleFactor,
                    selectedScreenRect: cropRect,
                    croppedImage: vm.baseImage,
                    isScrollingCapture: true
                )
                self.captureController.beginDirectScrollingCapture(initialSelection: seed, completion: handleCompletion)
            } else {
                self.captureController.beginCapture(preferScrollingCapture: true, completion: handleCompletion)
            }
        }
    }

    func presentPinPanel(vm: PinSessionViewModel, frame: NSRect) {
        let id = vm.id

        // 1. Pure AppKit Image Canvas Panel (1:1 matched to image + 16pt margin)
        let panel = PinFloatingPanel(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.viewModel = vm
        panel.onOpenSettings = { [weak self] in self?.showShortcutSettings() }
        vm.hostingPanel = panel

        panel.isFloatingPanel = true
        panel.level = .floating
        panel.animationBehavior = .none
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let canvas = PinCanvasNSView(frame: NSRect(origin: .zero, size: frame.size), vm: vm)
        canvas.autoresizingMask = [.width, .height]
        panel.contentView = canvas
        panel.canvasView = canvas

        // 2. Detached Auto-Sizing Toolbar Panel (never clips or collides with the image panel!)
        let tbPanel = PinToolbarPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 48),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        tbPanel.isFloatingPanel = true
        tbPanel.becomesKeyOnlyIfNeeded = true
        tbPanel.level = .floating
        tbPanel.animationBehavior = .none
        tbPanel.backgroundColor = .clear
        tbPanel.isOpaque = false
        tbPanel.hasShadow = false
        tbPanel.hidesOnDeactivate = false
        tbPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        tbPanel.viewModel = vm
        vm.toolbarPanel = tbPanel

        let closeClosure: () -> Void = { [weak self, weak vm, weak panel, weak tbPanel] in
            vm?.isClosed = true
            vm?.cancelActiveOCR()
            panel?.canvasView?.teardownEmojiCaptureInputView(dismissSystemPalette: true)
            if let panel, let tbPanel, panel.childWindows?.contains(tbPanel) == true {
                panel.removeChildWindow(tbPanel)
            }
            tbPanel?.orderOut(nil)
            panel?.orderOut(nil)
            self?.activeToolbars.removeValue(forKey: id)
            self?.activePanels.removeValue(forKey: id)
        }
        panel.onClosePanel = closeClosure
        tbPanel.onEscape = closeClosure
        tbPanel.onOpenSettings = { [weak self] in self?.showShortcutSettings() }

        let tbView = PinToolbarView(
            vm: vm,
            onOpenSettings: { [weak self] in self?.showShortcutSettings() },
            onClose: closeClosure
        )
        let tbHosting = NSHostingView(rootView: tbView)
        tbPanel.contentView = tbHosting

        activePanels[id] = panel
        activeToolbars[id] = tbPanel

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(canvas)
        panel.invalidateCursorRects(for: canvas)
        vm.updateToolbarPanelPosition()
    }

    /// Handles Escape key while ClipLine is active, closing the key Pin/Toolbar panel or, if `keyWindow` is momentarily nil
    /// right after capture/toolbar transition, falling back to the frontmost visible Pin panel.
    @discardableResult
    func handleEscapeOnActivePin() -> Bool {
        if settingsWindowController?.window?.isVisible == true {
            return false
        }
        if ScreenCaptureOverlayController.isPermissionAlertVisible {
            return false
        }
        if let keyWindow = NSApp.keyWindow {
            if let keyPanel = keyWindow as? PinFloatingPanel {
                if keyPanel.viewModel?.pendingTextNormalizedPos != nil {
                    return false
                }
                if keyPanel.viewModel?.isOCROverlayActive == true {
                    keyPanel.viewModel?.clearOCROverlay()
                    return true
                }
                keyPanel.onClosePanel?()
                return true
            }
            if let tbPanel = keyWindow as? PinToolbarPanel {
                if tbPanel.viewModel?.pendingTextNormalizedPos != nil {
                    tbPanel.viewModel?.cancelPendingTextEditing()
                    return true
                }
                if tbPanel.viewModel?.isOCROverlayActive == true {
                    tbPanel.viewModel?.clearOCROverlay()
                    return true
                }
                tbPanel.onEscape?()
                return true
            }
            // If keyWindow is another non-modal utility panel (e.g. Clothesline dockPanel), fall through to close the frontmost visible Pin panel.
        }
        let windowNumberOrder = NSWindow.windowNumbers(options: [])?.map(\.intValue) ?? []
        var bestPinPanel: PinFloatingPanel?
        var bestOrderIndex = Int.max
        for panel in activePanels.values where panel.isVisible {
            let idx = windowNumberOrder.firstIndex(of: panel.windowNumber) ?? Int.max
            if idx <= bestOrderIndex {
                bestOrderIndex = idx
                bestPinPanel = panel
            }
        }
        if let frontPanel = bestPinPanel ?? activePanels.values.first(where: { $0.isVisible }) {
            if frontPanel.viewModel?.pendingTextNormalizedPos != nil {
                frontPanel.viewModel?.cancelPendingTextEditing()
                return true
            }
            if frontPanel.viewModel?.isOCROverlayActive == true {
                frontPanel.viewModel?.clearOCROverlay()
                return true
            }
            frontPanel.onClosePanel?()
            return true
        }
        return false
    }
}
