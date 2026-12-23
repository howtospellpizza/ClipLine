import AppKit
import SwiftUI

// MARK: - Detached Floating Toolbar View (SwiftUI inside its own auto-sizing NSPanel)

// MARK: - Instant Custom Hover Tooltip Modifier (replaces sluggish macOS .help delay)

final class ToolbarHoverTrackingNSView: NSView {
    var tooltipText: String = ""
    weak var vm: PinSessionViewModel?
    private var trackingArea: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !tooltipText.isEmpty else { return }
        vm?.hoveredToolbarTooltip = tooltipText
    }

    override func mouseExited(with event: NSEvent) {
        if vm?.hoveredToolbarTooltip == tooltipText {
            vm?.hoveredToolbarTooltip = nil
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, vm?.hoveredToolbarTooltip == tooltipText {
            vm?.hoveredToolbarTooltip = nil
        }
    }
}

private struct ToolbarHoverTrackingRepresentable: NSViewRepresentable {
    let text: String
    @ObservedObject var vm: PinSessionViewModel

    func makeNSView(context: Context) -> ToolbarHoverTrackingNSView {
        let v = ToolbarHoverTrackingNSView()
        v.tooltipText = text
        v.vm = vm
        return v
    }

    func updateNSView(_ nsView: ToolbarHoverTrackingNSView, context: Context) {
        nsView.tooltipText = text
        nsView.vm = vm
    }
}

private struct ToolbarHoverTooltipModifier: ViewModifier {
    let text: String
    @ObservedObject var vm: PinSessionViewModel

    func body(content: Content) -> some View {
        content
            .background(ToolbarHoverTrackingRepresentable(text: text, vm: vm))
            .accessibilityLabel(text)
            .help(text)
    }
}

private extension View {
    func toolbarTooltip(_ text: String, vm: PinSessionViewModel) -> some View {
        modifier(ToolbarHoverTooltipModifier(text: text, vm: vm))
    }
}

/// Tall vertical frame split by a dashed stitch seam into two stacked frames, with a downward scroll arrow
private struct ScrollingCaptureToolbarIcon: View {
    var body: some View {
        ZStack {
            // Tall outer frame (width 11, height 17)
            RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                .strokeBorder(lineWidth: 1.45)
                .frame(width: 11, height: 17)

            // Horizontal dashed stitch seam separating top & bottom frames
            Path { p in
                p.move(to: CGPoint(x: 1.5, y: 7.5))
                p.addLine(to: CGPoint(x: 9.5, y: 7.5))
            }
            .stroke(style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [1.8, 1.4]))
            .frame(width: 11, height: 17)

            // Downward scroll arrow in the lower stitched section
            Image(systemName: "arrow.down")
                .font(.system(size: 6.5, weight: .black))
                .offset(y: 3.2)
        }
        .frame(width: 16, height: 18)
    }
}

struct PinToolbarView: View {
    @ObservedObject var vm: PinSessionViewModel
    var onOpenSettings: (() -> Void)? = nil
    var onClose: () -> Void

    private let palette: [Color] = [.red, .orange, .yellow, .green, .blue, .white]

    var body: some View {
        let selectedTool: PinAnnotation.Tool? = vm.annotations.first(where: { $0.id == vm.selectedTextAnnotationID })?.tool
        let activeOrSelectedTool: PinAnnotation.Tool? = selectedTool ?? vm.activeTool
        let styleTool: PinAnnotation.Tool? = (activeOrSelectedTool == .spotlight) ? nil : activeOrSelectedTool

        VStack(alignment: .leading, spacing: 6) {
            mainToolbarRow
            if vm.isUniversalCropActive {
                secondaryCropRow
                    .transition(.opacity.combined(with: .move(edge: .top)))
            } else if let styleTool {
                secondaryStyleRow(for: styleTool)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.spring(response: 0.22, dampingFraction: 0.85), value: vm.isUniversalCropActive || styleTool != nil)
        .overlay(alignment: .bottom) {
            if let tooltip = vm.hoveredToolbarTooltip, !tooltip.isEmpty {
                Text(tooltip)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.black.opacity(0.90))
                            .overlay(
                                Capsule(style: .continuous)
                                    .stroke(Color.white.opacity(0.18), lineWidth: 0.6)
                            )
                    )
                    .shadow(color: .black.opacity(0.28), radius: 3, x: 0, y: 1.5)
                    .fixedSize()
                    .offset(y: 26)
                    .allowsHitTesting(false)
            }
        }
        .padding(.top, 6)
        .padding(.horizontal, 6)
        .padding(.bottom, 28)
    }

    private var mainToolbarRow: some View {
        HStack(spacing: 4) {
            ForEach(PinAnnotation.Tool.allCases) { tool in
                let isActive = (vm.activeTool == tool)
                Button(action: {
                    vm.commitPendingText()
                    vm.activeTool = isActive ? nil : tool
                    vm.hostingPanel?.canvasView?.needsDisplay = true
                }) {
                    Group {
                        if tool == .highlighter {
                            ZStack(alignment: .bottom) {
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(isActive ? vm.selectedColor : Color.primary.opacity(0.30))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                                            .stroke(Color.white.opacity(isActive ? 0.65 : 0), lineWidth: 0.6)
                                    )
                                    .frame(width: 15, height: 4.5)
                                    .offset(y: -3.0)
                                // Clip out the thin built-in bottom line of SF Symbol `highlighter` so the bar replaces it cleanly
                                Image(systemName: tool.icon)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .frame(width: 20, height: 15, alignment: .top)
                                    .clipped()
                                    .offset(y: -6.5)
                            }
                        } else {
                            Image(systemName: tool.icon)
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                    }
                    .frame(width: 26, height: 26)
                }
                .buttonStyle(ToolbarIconButtonStyle(isActive: isActive))
                .toolbarTooltip(tool.localizedName, vm: vm)
            }

            Divider().frame(height: 16).opacity(0.6)

            Button(action: { vm.undo() }) {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 11.5, weight: .medium))
                    .frame(width: 24, height: 26)
            }
            .buttonStyle(ToolbarIconButtonStyle())
            .disabled(!vm.canUndo)
            .opacity(vm.canUndo ? 1 : 0.38)
            .toolbarTooltip(L10n.toolbarUndoTooltip, vm: vm)

            Button(action: { vm.redo() }) {
                Image(systemName: "arrow.uturn.forward")
                    .font(.system(size: 11.5, weight: .medium))
                    .frame(width: 24, height: 26)
            }
            .buttonStyle(ToolbarIconButtonStyle())
            .disabled(!vm.canRedo)
            .opacity(vm.canRedo ? 1 : 0.38)
            .toolbarTooltip(L10n.toolbarRedoTooltip, vm: vm)

            if !vm.canAdjustCrop || vm.isUniversalCropActive {
                Button(action: { vm.toggleUniversalCropMode() }) {
                    Image(systemName: "crop")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(ToolbarIconButtonStyle(isActive: vm.isUniversalCropActive))
                .toolbarTooltip(L10n.toolbarCropTooltip, vm: vm)
            }

            Button(action: { vm.toggleOCROverlayOrRunOCR() }) {
                Image(systemName: "text.viewfinder")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(ToolbarIconButtonStyle(isActive: vm.isOCROverlayActive))
            .toolbarTooltip(L10n.toolbarOCRTooltip, vm: vm)

            Button(action: { vm.translateSelectedOrRunOCR() }) {
                Image(systemName: "character.bubble.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(ToolbarIconButtonStyle())
            .toolbarTooltip(L10n.toolbarTranslateTooltip, vm: vm)

            Button(action: { vm.runQRCodeScan() }) {
                Image(systemName: "qrcode.viewfinder")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(ToolbarIconButtonStyle())
            .toolbarTooltip(L10n.toolbarQRTooltip, vm: vm)

            if let onStartScroll = vm.onStartScrollingCapture {
                Button(action: {
                    DispatchQueue.main.async {
                        onStartScroll()
                    }
                }) {
                    ScrollingCaptureToolbarIcon()
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(ToolbarIconButtonStyle())
                .toolbarTooltip(L10n.toolbarScrollingCaptureTooltip, vm: vm)
            }

            Divider().frame(height: 16).opacity(0.6)

            Button(action: { vm.clipToClothesline() }) {
                HStack(spacing: 4) {
                    Image(systemName: "paperclip")
                        .font(.system(size: 11, weight: .bold))
                    Text(L10n.toolbarClipLabel)
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
            }
            .buttonStyle(ToolbarSecondaryPillButtonStyle())
            .toolbarTooltip(L10n.toolbarClipTooltip, vm: vm)

            Button(action: {
                if vm.copyToClipboard() {
                    onClose()
                }
            }) {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                    Text(L10n.toolbarCopyLabel)
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .padding(.horizontal, 9)
                .frame(height: 26)
            }
            .buttonStyle(ToolbarAccentPillButtonStyle())
            .toolbarTooltip(L10n.toolbarCopyTooltip, vm: vm)

            Menu {
                Button(action: { vm.saveToFile() }) {
                    Label(L10n.toolbarSaveTooltip, systemImage: "square.and.arrow.down")
                }
                Button(action: { onOpenSettings?() }) {
                    Label(L10n.shortcutMenuSettings, systemImage: "keyboard")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)
                    .frame(width: 24, height: 26)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.secondary)
                    .frame(width: 24, height: 26)
            }
            .buttonStyle(ToolbarIconButtonStyle())
            .toolbarTooltip(L10n.toolbarCloseTooltip, vm: vm)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .fixedSize()
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.22), radius: 8, x: 0, y: 3)
    }

    private var secondaryCropRow: some View {
        let ptSize = vm.universalCropPointSize
        return HStack(spacing: 8) {
            Image(systemName: "crop")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.accentColor)
            Text("\(Int(ptSize.width)) × \(Int(ptSize.height)) pt")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundColor(.secondary)

            Divider().frame(height: 14).opacity(0.6)

            Button(action: { vm.cancelUniversalCropMode() }) {
                Text(L10n.cropCancelButton)
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .frame(height: 22)
            }
            .buttonStyle(ToolbarSecondaryPillButtonStyle())

            Button(action: { vm.commitUniversalCrop() }) {
                HStack(spacing: 3) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                    Text(L10n.cropApplyButton)
                        .font(.system(size: 11, weight: .semibold))
                }
                .padding(.horizontal, 8)
                .frame(height: 22)
            }
            .buttonStyle(ToolbarAccentPillButtonStyle())
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .fixedSize()
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.18), radius: 6, x: 0, y: 2)
    }

    private func secondaryStyleRow(for styleTool: PinAnnotation.Tool) -> some View {
        HStack(spacing: 6) {
            if styleTool != .emoji && styleTool != .spotlight {
                HStack(spacing: 2) {
                    ForEach(StrokePreset.allCases) { preset in
                        let isSelected = (vm.strokePreset == preset)
                        Button(action: {
                            vm.strokePreset = preset
                        }) {
                            HStack(spacing: 3) {
                                Circle()
                                    .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.65))
                                    .frame(width: preset.dotDiameter, height: preset.dotDiameter)
                                Text(preset.localizedShortLabel)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                    .foregroundColor(isSelected ? .primary : .secondary)
                            }
                            .padding(.horizontal, 7)
                            .frame(height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(isSelected ? Color.primary.opacity(0.12) : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .toolbarTooltip(preset.localizedTooltip, vm: vm)
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
            }

            if styleTool != .mosaic && styleTool != .emoji && styleTool != .spotlight {
                HStack(spacing: 5) {
                    ForEach(palette, id: \.self) { c in
                        let isSelected = (vm.selectedColor == c)
                        Button(action: {
                            vm.selectedColor = c
                        }) {
                            ZStack {
                                Circle()
                                    .fill(c)
                                    .frame(width: 14, height: 14)
                                    .overlay(
                                        Circle()
                                            .strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.75)
                                    )
                                if isSelected {
                                    Circle()
                                        .strokeBorder(Color.accentColor, lineWidth: 1.8)
                                        .frame(width: 19, height: 19)
                                }
                            }
                            .frame(width: 20, height: 22)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 2)
            }

            if styleTool == .emoji {
                HStack(spacing: 4) {
                    HStack(spacing: 2) {
                        ForEach(PinAnnotation.quickEmojiPalette, id: \.self) { emoji in
                            let isSelected = vm.selectedEmoji == emoji
                            Button(action: {
                                vm.hostingPanel?.canvasView?.teardownEmojiCaptureInputView()
                                if vm.activeTool != .emoji {
                                    vm.activeTool = .emoji
                                }
                                if let selID = vm.selectedTextAnnotationID,
                                   vm.annotations.first(where: { $0.id == selID })?.tool == .emoji {
                                    vm.selectedTextAnnotationID = nil
                                }
                                vm.selectedEmoji = emoji
                            }) {
                                Text(emoji)
                                    .font(.system(size: 14.5))
                                    .frame(width: 24, height: 22)
                                    .background(
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .fill(isSelected ? Color.accentColor.opacity(0.24) : Color.clear)
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.8) : Color.clear, lineWidth: 1)
                                            )
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        if !PinAnnotation.quickEmojiPalette.contains(vm.selectedEmoji) {
                            Text(vm.selectedEmoji)
                                .font(.system(size: 14.5))
                                .frame(width: 24, height: 22)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(Color.accentColor.opacity(0.24))
                                )
                        }
                    }
                    .padding(2)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )

                    Button(action: {
                        vm.hostingPanel?.canvasView?.openSystemEmojiPicker()
                    }) {
                        Image(systemName: "face.smiling")
                            .font(.system(size: 12.5, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .overlay(alignment: .bottomTrailing) {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundColor(.accentColor)
                                    .offset(x: 1, y: 1)
                            }
                    }
                    .buttonStyle(ToolbarIconButtonStyle())
                    .toolbarTooltip(L10n.emojiMorePickerTooltip, vm: vm)
                }
            }

            if styleTool == .text {
                HStack(spacing: 2) {
                    ForEach(TextBackgroundStyle.allCases) { bgStyle in
                        let isSelected = (vm.textBackgroundStyle == bgStyle)
                        Button(action: {
                            vm.textBackgroundStyle = bgStyle
                        }) {
                            HStack(spacing: 3) {
                                ZStack {
                                    if bgStyle == .transparent {
                                        RoundedRectangle(cornerRadius: 3)
                                            .strokeBorder(style: StrokeStyle(lineWidth: 1.2, dash: [2, 2]))
                                            .foregroundColor(isSelected ? .primary : .secondary)
                                            .frame(width: 11, height: 11)
                                    } else {
                                        RoundedRectangle(cornerRadius: 3)
                                            .fill(bgStyle == .black ? Color.black : Color.white)
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 3)
                                                    .stroke(Color.gray.opacity(0.6), lineWidth: 1)
                                            )
                                            .frame(width: 11, height: 11)
                                    }
                                }
                                Text(bgStyle.localizedShortLabel)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                    .foregroundColor(isSelected ? .primary : .secondary)
                            }
                            .padding(.horizontal, 6)
                            .frame(height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(isSelected ? Color.primary.opacity(0.12) : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .toolbarTooltip(bgStyle.localizedTooltip, vm: vm)
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .fixedSize()
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.18), radius: 6, x: 0, y: 2)
    }
}

private struct ToolbarIconButtonStyle: ButtonStyle {
    var isActive: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(isActive ? .white : .primary)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isActive ? Color.accentColor : (configuration.isPressed ? Color.primary.opacity(0.12) : Color.clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct ToolbarAccentPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(.white)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.accentColor)
                    .brightness(configuration.isPressed ? -0.08 : 0)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.95 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct ToolbarSecondaryPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(.primary)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.18 : 0.10))
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.95 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - Detached Floating Toolbar Panel

final class PinToolbarPanel: NSPanel {
    weak var viewModel: PinSessionViewModel?
    var onEscape: (() -> Void)?
    var onOpenSettings: (() -> Void)?

    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            if !NSApp.isActive {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        let windowBeforeEvent = NSApp.keyWindow
        super.sendEvent(event)
        if event.type == .leftMouseUp,
           isVisible,
           let hosting = viewModel?.hostingPanel,
           hosting.isVisible,
           hosting.viewModel?.pendingTextNormalizedPos == nil,
           (NSApp.keyWindow == nil || NSApp.keyWindow === self || NSApp.keyWindow === hosting || NSApp.keyWindow === windowBeforeEvent) {
            hosting.makeKeyAndOrderFront(nil)
            order(.above, relativeTo: hosting.windowNumber)
        }
    }

    func refreshToolbarRootView() {
        guard let vm = viewModel,
              let hosting = contentView as? NSHostingView<PinToolbarView> else { return }
        hosting.rootView = PinToolbarView(
            vm: vm,
            onOpenSettings: onOpenSettings,
            onClose: { [weak self] in self?.onEscape?() }
        )
    }

    override func cancelOperation(_ sender: Any?) {
        if let vm = viewModel, vm.dismissActiveModalMode() {
            return
        }
        onEscape?()
    }

    override func insertText(_ insertString: Any) {
        viewModel?.hostingPanel?.canvasView?.insertText(insertString)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            cancelOperation(nil)
            return
        }
        if let hosting = viewModel?.hostingPanel {
            hosting.keyDown(with: event)
            return
        }
        super.keyDown(with: event)
    }
}

// MARK: - Native Floating Pin NSPanel

final class PinFloatingPanel: NSPanel {
    var viewModel: PinSessionViewModel?
    var canvasView: PinCanvasNSView?
    var onClosePanel: (() -> Void)?
    var onOpenSettings: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func becomeKey() {
        super.becomeKey()
        orderFront(nil)
        if let vm = viewModel, vm.showToolbar, let tbPanel = vm.toolbarPanel, tbPanel.isVisible {
            tbPanel.order(.above, relativeTo: windowNumber)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if let vm = viewModel, vm.dismissActiveModalMode() {
            return
        }
        onClosePanel?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleSettingsShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    private func handleSettingsShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers == .command,
              event.charactersIgnoringModifiers == "," || event.keyCode == 43,
              let onOpenSettings else { return false }
        onOpenSettings()
        return true
    }

    override func insertText(_ insertString: Any) {
        canvasView?.insertText(insertString)
    }

    override func keyDown(with event: NSEvent) {
        if handleSettingsShortcut(event) { return }

        guard let vm = viewModel else {
            super.keyDown(with: event)
            return
        }

        if vm.pendingTextNormalizedPos != nil {
            if event.keyCode == 53 {
                vm.cancelPendingTextEditing()
                return
            }
            super.keyDown(with: event)
            return
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if event.keyCode == 53 {
            if vm.dismissActiveModalMode() {
                return
            }
            onClosePanel?()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            if vm.isUniversalCropActive {
                vm.commitUniversalCrop()
                return
            }
            if vm.copyToClipboard() {
                onClosePanel?()
            }
            return
        }
        if event.keyCode == 48 || chars == "p" {
            vm.clipToClothesline()
            return
        }
        if event.keyCode == 51 || event.keyCode == 117 {
            if vm.deleteSelectedAnnotation() {
                return
            }
        }
        if event.keyCode == 49 {
            guard !event.isARepeat else { return }
            vm.showToolbar.toggle()
            return
        }
        if flags.contains(.command) && chars == "z" {
            if flags.contains(.shift) {
                vm.redo()
            } else {
                vm.undo()
            }
            return
        }
        if flags.contains(.command) && chars == "c" {
            if vm.isOCROverlayActive && !vm.selectedOCRBlockIDs.isEmpty {
                vm.copySelectedOCRBlocks()
                return
            }
            vm.copyToClipboard()
            return
        }
        if flags.contains(.command) && chars == "s" {
            vm.saveToFile()
            return
        }
        let unmodifiedLetter = flags.intersection([.command, .option, .control]).isEmpty
        if unmodifiedLetter && chars == "k" {
            vm.toggleUniversalCropMode()
            return
        }
        if unmodifiedLetter && chars == "o" {
            vm.toggleOCROverlayOrRunOCR()
            return
        }
        if unmodifiedLetter && chars == "q" {
            vm.runQRCodeScan()
            return
        }
        if unmodifiedLetter && chars == "t" {
            vm.translateSelectedOrRunOCR()
            return
        }
        if unmodifiedLetter && chars == "l" {
            vm.onStartScrollingCapture?()
            return
        }
        if chars == "=" || chars == "+" {
            vm.updateZoom(delta: 0.15)
            return
        }
        if chars == "-" {
            vm.updateZoom(delta: -0.15)
            return
        }

        super.keyDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let vm = viewModel else { return }
        if event.modifierFlags.contains(.option) {
            let delta = Double(event.scrollingDeltaY) * 0.01
            vm.windowOpacity = max(0.25, min(1.0, vm.windowOpacity + delta))
            canvasView?.needsDisplay = true
        }
        // Unmodified two-finger scroll/swipe does NOT resize the pin window (use +/- keys to zoom if needed)
    }
}
