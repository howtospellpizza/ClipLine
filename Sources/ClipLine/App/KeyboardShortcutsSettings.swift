import AppKit
import Carbon
import Combine
import SwiftUI

@MainActor
final class ShortcutSettingsModel: ObservableObject {
    @Published private(set) var configuration: ShortcutConfiguration
    @Published private(set) var crosshairConfiguration: CrosshairConfiguration
    @Published private(set) var recordingAction: ShortcutAction?
    @Published private(set) var errorMessage: String?
    @Published private(set) var hasScreenRecordingAccess: Bool

    private let store: ShortcutConfigurationStore
    private let crosshairStore: CrosshairConfigurationStore
    private let runtime: ShortcutRuntime
    private let screenRecordingAccessCheck: () -> Bool

    init(
        store: ShortcutConfigurationStore,
        runtime: ShortcutRuntime,
        crosshairStore: CrosshairConfigurationStore? = nil,
        launchRegistrationFailures: [ShortcutRegistrationFailure] = [],
        screenRecordingAccessCheck: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() }
    ) {
        self.store = store
        let resolvedCrosshairStore = crosshairStore ?? CrosshairConfigurationStore()
        self.crosshairStore = resolvedCrosshairStore
        self.runtime = runtime
        self.screenRecordingAccessCheck = screenRecordingAccessCheck
        self.configuration = runtime.configuration
        self.crosshairConfiguration = resolvedCrosshairStore.load()
        self.hasScreenRecordingAccess = screenRecordingAccessCheck()
        self.errorMessage = launchRegistrationFailures.isEmpty
            ? nil
            : L10n.shortcutRuntimeMessage(
                ShortcutRuntimeError.launchRegistrationFailed(launchRegistrationFailures)
            )
    }

    func refreshScreenRecordingAccess() {
        hasScreenRecordingAccess = screenRecordingAccessCheck()
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func setCrosshairStyle(_ style: CrosshairStyle) {
        crosshairConfiguration.style = style
        crosshairStore.save(crosshairConfiguration)
    }

    func setCrosshairColor(_ color: CrosshairColorPreset) {
        crosshairConfiguration.color = color
        crosshairStore.save(crosshairConfiguration)
    }

    func setShowLoupe(_ show: Bool) {
        crosshairConfiguration.showLoupe = show
        crosshairStore.save(crosshairConfiguration)
    }

    @discardableResult
    func beginRecording(_ action: ShortcutAction) -> Bool {
        if let recordingAction { cancelRecording(recordingAction) }
        let allShortcutsRegistered = runtime.registeredActions.count == ShortcutAction.allCases.count
        do {
            try runtime.suspend()
            recordingAction = action
            if allShortcutsRegistered { errorMessage = nil }
            return true
        } catch {
            errorMessage = L10n.shortcutRuntimeMessage(error)
            return false
        }
    }

    func accept(_ binding: ShortcutBinding, for action: ShortcutAction) {
        guard recordingAction == action else { return }
        var candidate = configuration
        candidate.set(binding, for: action)

        do {
            try ShortcutValidator.validate(candidate)
            let data = try store.encodedData(for: candidate)
            try runtime.apply(candidate)
            store.write(data)
            configuration = candidate
            errorMessage = nil
        } catch let validation as ShortcutValidationError {
            errorMessage = L10n.shortcutValidationMessage(validation)
            restoreAfterFailure()
        } catch {
            errorMessage = L10n.shortcutRuntimeMessage(error)
            restoreAfterFailure()
        }
        recordingAction = nil
    }

    func showValidationError(_ error: ShortcutValidationError) {
        errorMessage = L10n.shortcutValidationMessage(error)
    }

    func cancelRecording(_ expectedAction: ShortcutAction? = nil) {
        guard let action = recordingAction,
              expectedAction == nil || expectedAction == action else { return }
        recordingAction = nil
        do {
            try runtime.resume()
            errorMessage = nil
        } catch {
            errorMessage = L10n.shortcutRuntimeMessage(error)
        }
    }

    func restoreDefaults() {
        if let recordingAction { cancelRecording(recordingAction) }
        do {
            let data = try store.encodedData(for: .defaults)
            try runtime.apply(.defaults)
            store.write(data)
            configuration = .defaults
            crosshairConfiguration = .defaults
            crosshairStore.save(.defaults)
            errorMessage = nil
        } catch {
            errorMessage = L10n.shortcutRuntimeMessage(error)
        }
    }

    private func restoreAfterFailure() {
        guard runtime.isSuspended || runtime.registeredActions.count < ShortcutAction.allCases.count else { return }
        do { try runtime.resume() }
        catch {
            errorMessage = (errorMessage ?? "") + "\n" + L10n.shortcutRuntimeMessage(error)
        }
    }

    func retryMissingRegistrationsIfNeeded() {
        guard recordingAction == nil,
              runtime.registeredActions.count < ShortcutAction.allCases.count else { return }
        do {
            try runtime.resume()
            errorMessage = nil
        } catch {
            errorMessage = L10n.shortcutRuntimeMessage(error)
        }
    }
}

@MainActor
struct ShortcutSettingsView: View {
    @ObservedObject var model: ShortcutSettingsModel

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 14) {
            // Section 1: Global Shortcuts
            settingsSection(title: L10n.shortcutSettingsHeading, subtitle: L10n.shortcutSettingsHelp) {
                VStack(spacing: 0) {
                    shortcutRow(.capture)
                    cardDivider
                    shortcutRow(.captureSecondary)
                    cardDivider
                    shortcutRow(.clipboard)
                }
            }

            // Section 2: Capture Crosshair & Loupe
            settingsSection(title: L10n.crosshairSectionHeading) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 14) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 10) {
                                Text(L10n.crosshairStyleLabel)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 72, alignment: .leading)
                                Picker(
                                    L10n.crosshairStyleLabel,
                                    selection: Binding(
                                        get: { model.crosshairConfiguration.style },
                                        set: { model.setCrosshairStyle($0) }
                                    )
                                ) {
                                    ForEach(CrosshairStyle.allCases) { style in
                                        Text(L10n.crosshairStyleName(style)).tag(style)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .controlSize(.small)
                            }

                            HStack(spacing: 10) {
                                Text(L10n.crosshairColorLabel)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 72, alignment: .leading)
                                HStack(spacing: 6) {
                                    ForEach(CrosshairColorPreset.allCases) { preset in
                                        let selected = model.crosshairConfiguration.color == preset
                                        let label = L10n.crosshairColorName(preset)
                                        Button {
                                            model.setCrosshairColor(preset)
                                        } label: {
                                            Circle()
                                                .fill(swatchColor(for: preset))
                                                .frame(width: 16, height: 16)
                                                .overlay(
                                                    Circle()
                                                        .strokeBorder(Color.primary.opacity(0.28), lineWidth: 0.8)
                                                )
                                                .padding(2.5)
                                                .overlay(
                                                    Circle()
                                                        .strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 1.8)
                                                )
                                        }
                                        .buttonStyle(.plain)
                                        .help(label)
                                        .accessibilityLabel(label)
                                        .accessibilityAddTraits(selected ? .isSelected : [])
                                    }
                                    Text(L10n.crosshairColorName(model.crosshairConfiguration.color))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        CrosshairPreviewBox(configuration: model.crosshairConfiguration)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)

                    cardDivider

                    Toggle(
                        L10n.crosshairShowLoupeLabel,
                        isOn: Binding(
                            get: { model.crosshairConfiguration.showLoupe },
                            set: { model.setShowLoupe($0) }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                }
            }

            // Section 3: System & Permissions
            settingsSection(title: L10n.settingsPermissionSectionHeading) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(model.hasScreenRecordingAccess ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(L10n.settingsScreenRecordingLabel)
                            .font(.callout)
                        Text(L10n.settingsPermissionStatus(model.hasScreenRecordingAccess))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(model.hasScreenRecordingAccess ? Color.green : Color.orange)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                Capsule()
                                    .fill((model.hasScreenRecordingAccess ? Color.green : Color.orange).opacity(0.14))
                            )
                        Spacer()
                        if !model.hasScreenRecordingAccess {
                            Button(L10n.settingsOpenPrivacyButton) {
                                model.openScreenRecordingSettings()
                            }
                            .controlSize(.small)
                        }
                    }
                    if !model.hasScreenRecordingAccess {
                        Text(L10n.settingsPermissionRestartHint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
            }

            if let errorMessage = model.errorMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.callout)
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.updatesFrequently)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.red.opacity(0.08))
                )
            }

            HStack {
                Text("\(L10n.settingsVersionPrefix) v\(ClipLineVersion.current)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.shortcutRestoreDefaults) {
                    model.restoreDefaults()
                }
            }
            .padding(.top, 2)
        }
        .padding(18)
        .frame(width: 460, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 460, alignment: .topLeading)
    }

    private func settingsSection<Content: View>(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            if let subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            content()
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(0.035))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
        }
    }

    private var cardDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.07))
            .frame(height: 1)
            .padding(.leading, 12)
    }

    private func swatchColor(for preset: CrosshairColorPreset) -> Color {
        Color(nsColor: preset.nsColor)
    }

    private func shortcutRow(_ action: ShortcutAction) -> some View {
        let isRecording = model.recordingAction == action
        return HStack(spacing: 12) {
            Text(L10n.shortcutName(action))
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
            ShortcutRecorderRepresentable(model: model, action: action)
                .frame(width: 152, height: 28)
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(isRecording ? Color.accentColor : Color.clear, lineWidth: 1.5)
                        .allowsHitTesting(false)
                )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

private struct CrosshairPreviewBox: View {
    let configuration: CrosshairConfiguration

    var body: some View {
        Canvas { context, size in
            // Dark checker backdrop so light/cyan crosshairs read clearly
            let tile: CGFloat = 8
            for row in 0..<Int(ceil(size.height / tile)) {
                for col in 0..<Int(ceil(size.width / tile)) {
                    let isLight = (row + col).isMultiple(of: 2)
                    let rect = CGRect(x: CGFloat(col) * tile, y: CGFloat(row) * tile, width: tile, height: tile)
                    context.fill(Path(rect), with: .color(isLight ? Color(white: 0.22) : Color(white: 0.16)))
                }
            }

            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let primary = Color(nsColor: configuration.color.nsColor)

            if configuration.style == .full {
                var guide = Path()
                guide.move(to: CGPoint(x: 0, y: center.y))
                guide.addLine(to: CGPoint(x: size.width, y: center.y))
                guide.move(to: CGPoint(x: center.x, y: 0))
                guide.addLine(to: CGPoint(x: center.x, y: size.height))
                context.stroke(guide, with: .color(primary.opacity(0.45)), lineWidth: 1)
            }

            if configuration.style == .dotRing {
                let ringRect = CGRect(x: center.x - 9, y: center.y - 9, width: 18, height: 18)
                context.stroke(Path(ellipseIn: ringRect), with: .color(.black.opacity(0.75)), lineWidth: 3)
                context.stroke(Path(ellipseIn: ringRect), with: .color(primary), lineWidth: 1.6)
                let dotRect = CGRect(x: center.x - 2, y: center.y - 2, width: 4, height: 4)
                context.fill(Path(ellipseIn: dotRect), with: .color(primary))
            } else {
                var cross = Path()
                cross.move(to: CGPoint(x: center.x - 10, y: center.y))
                cross.addLine(to: CGPoint(x: center.x + 10, y: center.y))
                cross.move(to: CGPoint(x: center.x, y: center.y - 10))
                cross.addLine(to: CGPoint(x: center.x, y: center.y + 10))
                context.stroke(cross, with: .color(.black.opacity(0.75)), lineWidth: 3)
                context.stroke(cross, with: .color(primary), lineWidth: 1.5)
            }

            if configuration.showLoupe {
                let loupe = CGRect(x: size.width - 17, y: size.height - 17, width: 13, height: 13)
                context.fill(Path(ellipseIn: loupe), with: .color(.black.opacity(0.55)))
                context.stroke(Path(ellipseIn: loupe), with: .color(.white.opacity(0.85)), lineWidth: 1.2)
            }
        }
        .frame(width: 68, height: 68)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .accessibilityHidden(true)
    }
}

@MainActor
private struct ShortcutRecorderRepresentable: NSViewRepresentable {
    @ObservedObject var model: ShortcutSettingsModel
    let action: ShortcutAction

    func makeNSView(context: Context) -> ShortcutRecordingButton {
        let button = ShortcutRecordingButton(title: "", target: nil, action: nil)
        button.bezelStyle = .rounded
        button.controlSize = .regular
        button.focusRingType = .exterior
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    func updateNSView(_ button: ShortcutRecordingButton, context: Context) {
        let binding = model.configuration.binding(for: action)
        let isRecording = model.recordingAction == action
        button.configure(
            idleTitle: binding.displayString,
            recordingTitle: L10n.shortcutRecordingTitle,
            recording: isRecording,
            accessibilityLabel: L10n.shortcutButtonLabel(action, binding: binding),
            accessibilityValue: isRecording ? L10n.shortcutRecordingAccessibilityValue : binding.displayString,
            accessibilityHelp: L10n.shortcutSettingsHelp
        )
        button.onBeginRecording = { [weak button] in
            guard model.beginRecording(action) else { return false }
            button?.setRecording(true)
            return true
        }
        button.onCaptured = { [weak button] binding in
            button?.setRecording(false)
            model.accept(binding, for: action)
        }
        button.onCancelled = { model.cancelRecording(action) }
        button.onInvalid = { model.showValidationError($0) }
    }
}

@MainActor
final class ShortcutRecordingButton: NSButton {
    var onBeginRecording: (() -> Bool)?
    var onCaptured: ((ShortcutBinding) -> Void)?
    var onCancelled: (() -> Void)?
    var onInvalid: ((ShortcutValidationError) -> Void)?

    private var idleTitle = ""
    private var recordingTitle = ""
    private var isRecording = false
    private var recordingAccessibilityValue = ""

    override var acceptsFirstResponder: Bool { true }

    func configure(
        idleTitle: String,
        recordingTitle: String,
        recording: Bool,
        accessibilityLabel: String,
        accessibilityValue: String,
        accessibilityHelp: String
    ) {
        self.idleTitle = idleTitle
        self.recordingTitle = recordingTitle
        self.recordingAccessibilityValue = accessibilityValue
        self.isRecording = recording
        title = recording ? recordingTitle : idleTitle
        target = self
        action = #selector(activateFromControl(_:))
        setAccessibilityLabel(accessibilityLabel)
        setAccessibilityValue(accessibilityValue)
        setAccessibilityHelp(accessibilityHelp)
    }

    func setRecording(_ recording: Bool) {
        isRecording = recording
        title = recording ? recordingTitle : idleTitle
        setAccessibilityValue(recording ? recordingAccessibilityValue : idleTitle)
    }

    override func mouseDown(with event: NSEvent) {
        if isRecording {
            finishRecording()
            return
        }
        super.mouseDown(with: event)
    }

    @objc private func activateFromControl(_ sender: Any?) {
        if isRecording {
            finishRecording()
            return
        }
        guard onBeginRecording?() == true else { return }
        setRecording(true)
        window?.makeFirstResponder(self)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording else { return super.performKeyEquivalent(with: event) }
        return handleRecordingEvent(event)
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }
        _ = handleRecordingEvent(event)
    }

    override func resignFirstResponder() -> Bool {
        let wasRecording = isRecording
        let didResign = super.resignFirstResponder()
        if didResign && wasRecording { finishRecording() }
        return didResign
    }

    @discardableResult
    func handleRecordingEvent(_ event: NSEvent) -> Bool {
        guard isRecording else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if event.keyCode == UInt16(kVK_Escape) {
            finishRecording()
            window?.makeFirstResponder(nil)
            return true
        }
        if event.keyCode == UInt16(kVK_Tab) {
            let modifiers = carbonModifiers(from: flags)
            if modifiers == 0 || modifiers == UInt32(shiftKey) {
                finishRecording()
                if modifiers == 0 {
                    window?.selectNextKeyView(self)
                } else {
                    window?.selectPreviousKeyView(self)
                }
                return true
            }
        }

        let binding = ShortcutBinding(
            keyCode: event.keyCode,
            carbonModifiers: carbonModifiers(from: flags)
        )
        do {
            try ShortcutValidator.validate(binding)
        } catch let error as ShortcutValidationError {
            onInvalid?(error)
            return true
        } catch {
            return true
        }

        setRecording(false)
        onCaptured?(binding)
        window?.makeFirstResponder(nil)
        return true
    }

    private func finishRecording() {
        guard isRecording else { return }
        setRecording(false)
        onCancelled?()
    }

    private func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var modifiers: UInt32 = 0
        if flags.contains(.control) { modifiers |= UInt32(controlKey) }
        if flags.contains(.option) { modifiers |= UInt32(optionKey) }
        if flags.contains(.command) { modifiers |= UInt32(cmdKey) }
        if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        return modifiers
    }
}

@MainActor
final class ShortcutSettingsWindowController: NSWindowController, NSWindowDelegate {
    private let model: ShortcutSettingsModel
    private var settingsHostingView: NSHostingView<ShortcutSettingsView>?
    private var layoutObservation: AnyCancellable?

    init(model: ShortcutSettingsModel) {
        self.model = model
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 342),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        window.title = L10n.shortcutWindowTitle
        window.isReleasedWhenClosed = false
        window.delegate = self
        let hostingView = NSHostingView(rootView: ShortcutSettingsView(model: model))
        settingsHostingView = hostingView
        window.contentView = hostingView
        resizeWindowToFitContent()
        layoutObservation = Publishers.Merge(
            model.$errorMessage.dropFirst().map { _ in () },
            model.$hasScreenRecordingAccess.dropFirst().map { _ in () }
        ).sink { [weak self] in
            DispatchQueue.main.async { self?.resizeWindowToFitContent() }
        }
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func show() {
        guard let window else { return }
        model.retryMissingRegistrationsIfNeeded()
        if window.isKeyWindow {
            model.refreshScreenRecordingAccess()
        }
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        if !window.isVisible { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        model.refreshScreenRecordingAccess()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        resizeWindowToFitContent()
    }

    func windowWillClose(_ notification: Notification) {
        model.cancelRecording()
    }

    func windowDidResignKey(_ notification: Notification) {
        model.cancelRecording()
    }

    private func resizeWindowToFitContent() {
        guard let window, let settingsHostingView else { return }
        settingsHostingView.layoutSubtreeIfNeeded()
        let naturalHeight = max(342, ceil(settingsHostingView.fittingSize.height))
        let maxVisibleHeight = (window.screen ?? NSScreen.main).map {
            max(342, floor($0.visibleFrame.height - 64))
        }
        let height = maxVisibleHeight.map { min(naturalHeight, $0) } ?? naturalHeight
        window.setContentSize(NSSize(width: 460, height: height))
    }
}
