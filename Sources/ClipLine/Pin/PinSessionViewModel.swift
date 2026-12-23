import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import Vision

struct OCRTextBlock: Identifiable, Equatable, Sendable {
    let id: UUID
    let text: String
    /// Normalized rect in ClipLine's top-left origin coordinate space (`[0, 1] x [0, 1]`, y = 0 at top).
    let normalizedRect: CGRect
    /// Per-character normalized rects in ClipLine's top-left origin space (`characterRects.count == text.count`).
    let characterRects: [CGRect]

    init(id: UUID = UUID(), text: String, normalizedRect: CGRect, characterRects: [CGRect]? = nil) {
        self.id = id
        self.text = text
        self.normalizedRect = normalizedRect
        if let rects = characterRects, rects.count == text.count {
            self.characterRects = rects
        } else {
            self.characterRects = Self.uniformCharacterRects(in: normalizedRect, count: text.count)
        }
    }

    nonisolated static func visionToNormalizedRect(_ visionBox: CGRect) -> CGRect {
        let clampedMinX = max(0, min(1, visionBox.minX))
        let clampedMaxX = max(clampedMinX, min(1, visionBox.maxX))
        let topY = max(0, min(1, 1.0 - visionBox.maxY))
        let bottomY = max(topY, min(1, 1.0 - visionBox.minY))
        return CGRect(
            x: clampedMinX,
            y: topY,
            width: clampedMaxX - clampedMinX,
            height: bottomY - topY
        )
    }

    nonisolated static func uniformCharacterRects(in rect: CGRect, count: Int) -> [CGRect] {
        guard count > 0 else { return [] }
        let step = rect.width / CGFloat(count)
        return (0..<count).map { idx in
            CGRect(x: rect.minX + CGFloat(idx) * step, y: rect.minY, width: step, height: rect.height)
        }
    }

    /// Converts Vision's bottom-left normalized boundingBox (`y = 0` at bottom) to ClipLine's top-left normalized space.
    nonisolated static func fromVisionBoundingBox(_ visionBox: CGRect, text: String, characterRects: [CGRect]? = nil) -> OCRTextBlock {
        OCRTextBlock(
            text: text,
            normalizedRect: visionToNormalizedRect(visionBox),
            characterRects: characterRects
        )
    }

    /// Interpolates missing per-character rects between nearest valid neighbor boxes (or block edges) so fallbacks never overlap real glyphs.
    nonisolated static func fillMissingCharacterRects(_ rawRects: [CGRect?], in blockRect: CGRect) -> [CGRect] {
        let count = rawRects.count
        guard count > 0 else { return [] }
        var result = Array(repeating: blockRect, count: count)
        var idx = 0
        while idx < count {
            if let valid = rawRects[idx] {
                result[idx] = valid
                idx += 1
                continue
            }
            var runEnd = idx + 1
            while runEnd < count && rawRects[runEnd] == nil {
                runEnd += 1
            }
            let leftEdge = idx > 0 ? (rawRects[idx - 1]?.maxX ?? blockRect.minX) : blockRect.minX
            let rightEdge = runEnd < count ? (rawRects[runEnd]?.minX ?? blockRect.maxX) : blockRect.maxX
            let spanMin = max(blockRect.minX, min(leftEdge, rightEdge))
            let spanMax = min(blockRect.maxX, max(leftEdge, rightEdge))
            let runCount = runEnd - idx
            let step = max(0, spanMax - spanMin) / CGFloat(runCount)
            for offset in 0..<runCount {
                result[idx + offset] = CGRect(
                    x: spanMin + CGFloat(offset) * step,
                    y: blockRect.minY,
                    width: step,
                    height: blockRect.height
                )
            }
            idx = runEnd
        }
        return result
    }

    /// Builds an `OCRTextBlock` with per-character Vision bounding boxes (interpolating missing glyphs between valid neighbors).
    nonisolated static func fromVisionCandidate(_ candidate: VNRecognizedText, observationBox: CGRect) -> OCRTextBlock? {
        let raw = candidate.string
        guard let firstNonWS = raw.firstIndex(where: { !$0.isWhitespace && !$0.isNewline }),
              let lastNonWS = raw.lastIndex(where: { !$0.isWhitespace && !$0.isNewline }) else {
            return nil
        }
        let endIdx = raw.index(after: lastNonWS)
        let trimmedRange = firstNonWS..<endIdx
        let trimmed = String(raw[trimmedRange])
        guard !trimmed.isEmpty else { return nil }

        let blockVisionBox: CGRect
        if let tightBox = try? candidate.boundingBox(for: trimmedRange)?.boundingBox,
           tightBox.width > 0, tightBox.height > 0 {
            blockVisionBox = tightBox
        } else {
            blockVisionBox = observationBox
        }
        let normalizedBlockRect = visionToNormalizedRect(blockVisionBox)

        var rawCharRects: [CGRect?] = []
        rawCharRects.reserveCapacity(trimmed.count)
        var cursor = firstNonWS
        while cursor < endIdx {
            let next = raw.index(after: cursor)
            if let charBox = try? candidate.boundingBox(for: cursor..<next)?.boundingBox,
               charBox.width > 0, charBox.height > 0 {
                rawCharRects.append(visionToNormalizedRect(charBox))
            } else {
                rawCharRects.append(nil)
            }
            cursor = next
        }
        let charRects = fillMissingCharacterRects(rawCharRects, in: normalizedBlockRect)
        return OCRTextBlock(text: trimmed, normalizedRect: normalizedBlockRect, characterRects: charRects)
    }

    nonisolated func substring(for range: Range<Int>) -> String {
        let total = text.count
        guard total > 0 else { return "" }
        let lo = max(0, min(total, range.lowerBound))
        let hi = max(lo, min(total, range.upperBound))
        guard lo < hi else { return "" }
        let start = text.index(text.startIndex, offsetBy: lo)
        let end = text.index(text.startIndex, offsetBy: hi)
        return String(text[start..<end])
    }
}

// MARK: - Pin Window ViewModel (Dual-Panel Architecture: Image Canvas Panel + Detached Toolbar Panel)

@MainActor
final class PinSessionViewModel: ObservableObject {
    enum ResizeHandle: CaseIterable {
        case topLeft, topCenter, topRight
        case middleLeft, middleRight
        case bottomLeft, bottomCenter, bottomRight

        var cursor: NSCursor {
            switch self {
            case .topCenter, .bottomCenter:
                return DirectionalCursor.northSouth
            case .middleLeft, .middleRight:
                return DirectionalCursor.eastWest
            case .topLeft, .bottomRight:
                return DirectionalCursor.northWestSouthEast
            case .topRight, .bottomLeft:
                return DirectionalCursor.northEastSouthWest
            }
        }
    }

    let id = UUID()
    @Published var baseImage: NSImage
    @Published var pixelatedBaseImage: NSImage?
    @Published var baseSize: NSSize

    let fullScreenCGImage: CGImage?
    let fullScreenFrame: NSRect?
    let captureScaleFactor: CGFloat
    @Published var cropScreenRect: NSRect?
    @Published var hasMovedWindow: Bool = false
    @Published var isUniversalCropActive: Bool = false
    @Published var universalCropNormalizedRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    @Published var annotations: [PinAnnotation] = [] {
        didSet {
            contentRevision &+= 1
            if isPerformingOCR { cancelActiveOCR() }
            if isOCROverlayActive { clearOCROverlay() }
        }
    }
    struct PinUndoSnapshot {
        let annotations: [PinAnnotation]
        let baseImage: NSImage
        let baseSize: NSSize
        let scale: CGFloat
        let panelFrame: NSRect?
        let cropScreenRect: NSRect?
        let hasMovedWindow: Bool
    }

    private(set) var contentRevision: UInt64 = 0
    private(set) var undoHistory: [PinUndoSnapshot] = []
    private(set) var redoHistory: [PinUndoSnapshot] = []
    private var hasUsedUndoHistory = false
    @Published var currentDragPoints: [CGPoint] = []
    var isSyncingToolbarFromSelection: Bool = false
    @Published var activeTool: PinAnnotation.Tool? = nil {
        didSet {
            if activeTool != nil {
                if isUniversalCropActive {
                    cancelUniversalCropMode()
                }
                selectedTextAnnotationID = nil
                if isPerformingOCR { cancelActiveOCR() }
                if isOCROverlayActive {
                    clearOCROverlay()
                }
            }
            if activeTool != .emoji {
                hostingPanel?.canvasView?.teardownEmojiCaptureInputView()
            }
            if activeTool == .mosaic && pixelatedBaseImage == nil {
                regeneratePixelatedImage()
            }
            updateToolbarPanelPosition()
            if let cv = hostingPanel?.canvasView {
                cv.window?.invalidateCursorRects(for: cv)
                cv.needsDisplay = true
            }
        }
    }
    @Published var selectedColor: Color = .red {
        didSet {
            guard !isSyncingToolbarFromSelection else { return }
            hostingPanel?.canvasView?.applyStyleChangeToSelectionOrField(updateColor: true, updatePreset: false, updateBackground: false)
        }
    }
    @Published var strokePreset: StrokePreset = .medium {
        didSet {
            guard !isSyncingToolbarFromSelection else { return }
            hostingPanel?.canvasView?.applyStyleChangeToSelectionOrField(updateColor: false, updatePreset: true, updateBackground: false)
        }
    }
    @Published var textBackgroundStyle: TextBackgroundStyle = .transparent {
        didSet {
            guard !isSyncingToolbarFromSelection else { return }
            hostingPanel?.canvasView?.applyStyleChangeToSelectionOrField(updateColor: false, updatePreset: false, updateBackground: true)
            updateToolbarPanelPosition()
        }
    }
    @Published var selectedEmoji: String = PinAnnotation.quickEmojiPalette.first ?? "👍" {
        didSet {
            guard !isSyncingToolbarFromSelection else { return }
            if let selID = selectedTextAnnotationID,
               annotations.first(where: { $0.id == selID })?.tool == .emoji {
                selectedTextAnnotationID = nil
            }
            hostingPanel?.canvasView?.needsDisplay = true
            updateToolbarPanelPosition()
        }
    }
    @Published var selectedTextAnnotationID: UUID? = nil {
        didSet {
            if oldValue != selectedTextAnnotationID {
                syncToolbarWithSelectedAnnotation()
                updateToolbarPanelPosition()
            }
        }
    }
    @Published var scale: CGFloat = 1.0
    var minScale: CGFloat = 0.35
    @Published var windowOpacity: Double = 1.0
    @Published var showToolbar: Bool = true {
        didSet {
            updateToolbarPanelPosition()
        }
    }
    @Published var toastMessage: String? = nil
    @Published var hoveredToolbarTooltip: String? = nil
    @Published var isPerformingOCR: Bool = false
    @Published var isOCROverlayActive: Bool = false
    @Published var ocrTextBlocks: [OCRTextBlock] = []
    /// Per-block selected character ranges (`[blockID: [Range<Int>]]`), supporting whole-block, partial, and disjoint additive selections.
    @Published var selectedOCRCharRanges: [UUID: [Range<Int>]] = [:]
    var selectedOCRBlockIDs: Set<UUID> {
        get { Set(selectedOCRCharRanges.keys) }
        set {
            var next: [UUID: [Range<Int>]] = [:]
            for block in ocrTextBlocks where newValue.contains(block.id) && !block.text.isEmpty {
                next[block.id] = [0..<block.text.count]
            }
            selectedOCRCharRanges = next
        }
    }
    @Published var isClosed: Bool = false
    var activeOCRTask: Task<Void, Never>? = nil
    private(set) var activeOCRGeneration: UInt64 = 0
    var qrURLOpenConfirmHandler: ((URL) -> Bool)? = nil
    var qrURLOpenAction: (URL) -> Bool = { NSWorkspace.shared.open($0) }

    // Option to force pixelation failure in tests to verify fail-closed solid redaction block
    var forceMosaicFallbackForTesting: Bool = false
    @Published var pendingTextNormalizedPos: CGPoint? = nil
    @Published var pendingTextString: String = ""
    var pendingTextCustomFontSize: CGFloat? = nil
    var editingExistingTextAnnotationID: UUID? = nil
    var editingOriginalAnnotationSnapshot: PinAnnotation? = nil

    weak var hostingPanel: PinFloatingPanel?
    weak var toolbarPanel: NSPanel?
    var onStartScrollingCapture: (() -> Void)? = nil

    /// Exact margin around the image inside `hostingPanel` so 8 resize handles sit comfortably inside the window
    static let canvasMargin: CGFloat = 16

    var currentToolLineWidth: CGFloat {
        guard let tool = activeTool else { return strokePreset.strokeLineWidth }
        return Self.presetLineWidth(strokePreset, for: tool)
    }

    var nextCounterLabel: String {
        let count = annotations.filter { $0.tool == .counter }.count
        return "\(count + 1)"
    }

    func resequenceCounterAnnotations() {
        var step = 1
        for idx in annotations.indices where annotations[idx].tool == .counter {
            let expected = "\(step)"
            if annotations[idx].text != expected {
                annotations[idx].text = expected
            }
            step += 1
        }
    }

    static func constrainedNormalizedEndPoint(
        for tool: PinAnnotation.Tool,
        start: CGPoint,
        rawEnd: CGPoint,
        canvasSize: NSSize
    ) -> CGPoint {
        let w = max(1.0, canvasSize.width)
        let h = max(1.0, canvasSize.height)
        let dxPt = (rawEnd.x - start.x) * w
        let dyPt = (rawEnd.y - start.y) * h

        switch tool {
        case .rect, .spotlight:
            let side = max(abs(dxPt), abs(dyPt))
            let sx: CGFloat = dxPt >= 0 ? 1.0 : -1.0
            let sy: CGFloat = dyPt >= 0 ? 1.0 : -1.0
            let maxSideX = sx >= 0 ? (1.0 - start.x) * w : start.x * w
            let maxSideY = sy >= 0 ? (1.0 - start.y) * h : start.y * h
            let clampedSide = min(side, min(maxSideX, maxSideY))
            return CGPoint(
                x: max(0.0, min(1.0, start.x + (sx * clampedSide) / w)),
                y: max(0.0, min(1.0, start.y + (sy * clampedSide) / h))
            )
        case .arrow:
            let dist = hypot(dxPt, dyPt)
            guard dist > 0.001 else { return rawEnd }
            let step = CGFloat.pi / 4.0
            let snappedAngle = (atan2(dyPt, dxPt) / step).rounded() * step
            let ux = cos(snappedAngle)
            let uy = sin(snappedAngle)
            var maxDist = dist
            if ux > 0.0001 {
                maxDist = min(maxDist, ((1.0 - start.x) * w) / ux)
            } else if ux < -0.0001 {
                maxDist = min(maxDist, (start.x * w) / (-ux))
            }
            if uy > 0.0001 {
                maxDist = min(maxDist, ((1.0 - start.y) * h) / uy)
            } else if uy < -0.0001 {
                maxDist = min(maxDist, (start.y * h) / (-uy))
            }
            let finalDist = max(0.0, maxDist)
            return CGPoint(
                x: max(0.0, min(1.0, start.x + (ux * finalDist) / w)),
                y: max(0.0, min(1.0, start.y + (uy * finalDist) / h))
            )
        default:
            return rawEnd
        }
    }

    init(
        image: NSImage,
        fullScreenCGImage: CGImage? = nil,
        fullScreenFrame: NSRect? = nil,
        captureScaleFactor: CGFloat = 2.0,
        cropScreenRect: NSRect? = nil
    ) {
        self.baseImage = image
        self.baseSize = image.size
        self.fullScreenCGImage = fullScreenCGImage
        self.fullScreenFrame = fullScreenFrame
        self.captureScaleFactor = captureScaleFactor
        self.cropScreenRect = cropScreenRect
        self.pixelatedBaseImage = nil
    }

    func regeneratePixelatedImage() {
        self.pixelatedBaseImage = MosaicRenderer.createPixelatedImage(from: baseImage)
    }

    var canAdjustCrop: Bool {
        !isUniversalCropActive && fullScreenCGImage != nil && fullScreenFrame != nil && cropScreenRect != nil && !hasMovedWindow && scale == 1.0 && annotations.isEmpty
    }

    /// Computes the exact frame of `hostingPanel` for a given `imageScreenRect`.
    /// Notice: NO `minPanelWidth`! The image panel is ALWAYS `image.width + 32` by `image.height + 32`!
    static func panelFrameForImageScreenRect(_ imageScreenRect: NSRect) -> NSRect {
        NSRect(
            x: round(imageScreenRect.minX - canvasMargin),
            y: round(imageScreenRect.minY - canvasMargin),
            width: round(imageScreenRect.width + canvasMargin * 2),
            height: round(imageScreenRect.height + canvasMargin * 2)
        )
    }

    /// Positions the detached toolbar panel cleanly below (or above if near screen bottom) the image panel.
    func updateToolbarPanelPosition() {
        guard let imgPanel = hostingPanel, let tbPanel = toolbarPanel else { return }
        if !showToolbar || !imgPanel.isVisible {
            if imgPanel.childWindows?.contains(tbPanel) == true {
                imgPanel.removeChildWindow(tbPanel)
            }
            tbPanel.orderOut(nil)
            return
        }

        if let tbPanel = tbPanel as? PinToolbarPanel {
            tbPanel.refreshToolbarRootView()
        }
        if let contentView = tbPanel.contentView {
            contentView.invalidateIntrinsicContentSize()
            contentView.layoutSubtreeIfNeeded()
            let fitting = contentView.fittingSize
            if fitting.width > 10 && fitting.height > 10 {
                tbPanel.setContentSize(fitting)
            }
        }

        let imgFrame = imgPanel.frame
        // Actual image screen rect inside imgPanel
        let imageMinX = imgFrame.minX + Self.canvasMargin
        let imageMinY = imgFrame.minY + Self.canvasMargin
        let imageMaxY = imgFrame.maxY - Self.canvasMargin

        let tbSize = tbPanel.frame.size
        let screen = imgPanel.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        // Align toolbar left with image left, clamped to screen visible bounds
        var tbX = round(imageMinX)
        if tbX + tbSize.width > visible.maxX - 8 {
            tbX = round(visible.maxX - tbSize.width - 8)
        }
        if tbX < visible.minX + 8 {
            tbX = round(visible.minX + 8)
        }

        // Place toolbar 12pt below the bottom border of the image (leaving plenty of room for bottom handles!)
        var tbY = round(imageMinY - tbSize.height - 12)
        if tbY < visible.minY + 6 {
            // If image is at the very bottom of the screen, try 12pt above the top border of the image
            let aboveTopY = round(imageMaxY + 12)
            if aboveTopY + tbSize.height <= visible.maxY - 6 {
                tbY = aboveTopY
            } else {
                // Full-screen or tall pin: float the toolbar cleanly inside the bottom of the visible screen,
                // or near the top if an active inline text editor overlaps the bottom toolbar zone.
                let bottomInsideY = round(visible.minY + 16)
                let bottomCandidate = NSRect(x: tbX, y: bottomInsideY, width: tbSize.width, height: tbSize.height)
                if let cv = imgPanel.canvasView,
                   let fieldRect = cv.pendingFieldHitRect() {
                    let fieldInWindow = cv.convert(fieldRect, to: nil)
                    let fieldOnScreen = imgPanel.convertToScreen(fieldInWindow).insetBy(dx: -8, dy: -8)
                    if bottomCandidate.intersects(fieldOnScreen) {
                        tbY = round(visible.maxY - tbSize.height - 16)
                    } else {
                        tbY = bottomInsideY
                    }
                } else {
                    tbY = bottomInsideY
                }
            }
        }

        tbPanel.setFrameOrigin(NSPoint(x: tbX, y: tbY))
        if imgPanel.childWindows?.contains(tbPanel) != true {
            imgPanel.addChildWindow(tbPanel, ordered: .above)
        }
        if !tbPanel.isVisible {
            tbPanel.orderFrontRegardless()
        } else {
            tbPanel.order(.above, relativeTo: imgPanel.windowNumber)
        }
    }

    func applyResize(handle: ResizeHandle, startMouse: NSPoint, startCropRect: NSRect, currentMouse: NSPoint) {
        if isPerformingOCR { cancelActiveOCR() }
        if isOCROverlayActive { clearOCROverlay() }
        contentRevision &+= 1
        guard let cg = fullScreenCGImage,
              let screenFrame = fullScreenFrame,
              let panel = hostingPanel
        else { return }

        let dx = round(currentMouse.x - startMouse.x)
        let dy = round(currentMouse.y - startMouse.y)

        var newMinX = startCropRect.minX
        var newMaxX = startCropRect.maxX
        var newMinY = startCropRect.minY
        var newMaxY = startCropRect.maxY

        let minCropSize: CGFloat = 24.0
        switch handle {
        case .topLeft:
            newMinX = max(screenFrame.minX, min(startCropRect.minX + dx, startCropRect.maxX - minCropSize))
            newMaxY = min(screenFrame.maxY, max(startCropRect.maxY + dy, startCropRect.minY + minCropSize))
        case .topCenter:
            newMaxY = min(screenFrame.maxY, max(startCropRect.maxY + dy, startCropRect.minY + minCropSize))
        case .topRight:
            newMaxX = min(screenFrame.maxX, max(startCropRect.maxX + dx, startCropRect.minX + minCropSize))
            newMaxY = min(screenFrame.maxY, max(startCropRect.maxY + dy, startCropRect.minY + minCropSize))
        case .middleLeft:
            newMinX = max(screenFrame.minX, min(startCropRect.minX + dx, startCropRect.maxX - minCropSize))
        case .middleRight:
            newMaxX = min(screenFrame.maxX, max(startCropRect.maxX + dx, startCropRect.minX + minCropSize))
        case .bottomLeft:
            newMinX = max(screenFrame.minX, min(startCropRect.minX + dx, startCropRect.maxX - minCropSize))
            newMinY = max(screenFrame.minY, min(startCropRect.minY + dy, startCropRect.maxY - minCropSize))
        case .bottomCenter:
            newMinY = max(screenFrame.minY, min(startCropRect.minY + dy, startCropRect.maxY - minCropSize))
        case .bottomRight:
            newMaxX = min(screenFrame.maxX, max(startCropRect.maxX + dx, startCropRect.minX + minCropSize))
            newMinY = max(screenFrame.minY, min(startCropRect.minY + dy, startCropRect.maxY - minCropSize))
        }

        let rect = NSRect(x: newMinX, y: newMinY, width: newMaxX - newMinX, height: newMaxY - newMinY)
        if rect == self.cropScreenRect { return }

        let localRect = NSRect(
            x: rect.origin.x - screenFrame.origin.x,
            y: rect.origin.y - screenFrame.origin.y,
            width: rect.width,
            height: rect.height
        )

        guard let reCropped = PixPinSelectionView.cropImage(
            cgImage: cg,
            viewHeight: screenFrame.height,
            scaleFactor: captureScaleFactor,
            rect: localRect
        ) else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.cropScreenRect = rect
        self.baseImage = reCropped
        self.baseSize = reCropped.size
        let panelFrame = Self.panelFrameForImageScreenRect(rect)
        panel.setFrame(panelFrame, display: true, animate: false)
        panel.canvasView?.needsDisplay = true
        updateToolbarPanelPosition()
        CATransaction.commit()
    }

    func finishResize() {
        if activeTool == .mosaic || pixelatedBaseImage != nil {
            regeneratePixelatedImage()
        }
        if let cv = hostingPanel?.canvasView {
            hostingPanel?.invalidateCursorRects(for: cv)
        }
    }

    func showToast(_ msg: String) {
        toastMessage = msg
        hostingPanel?.canvasView?.needsDisplay = true
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if self.toastMessage == msg {
                self.toastMessage = nil
                self.hostingPanel?.canvasView?.needsDisplay = true
            }
        }
    }

    var canUndo: Bool {
        !undoHistory.isEmpty || (!hasUsedUndoHistory && !annotations.isEmpty)
    }

    var canRedo: Bool {
        !redoHistory.isEmpty
    }

    private func makeCurrentUndoSnapshot() -> PinUndoSnapshot {
        PinUndoSnapshot(
            annotations: annotations,
            baseImage: baseImage,
            baseSize: baseSize,
            scale: scale,
            panelFrame: hostingPanel?.frame,
            cropScreenRect: cropScreenRect,
            hasMovedWindow: hasMovedWindow
        )
    }

    private func restoreUndoSnapshot(_ snapshot: PinUndoSnapshot) {
        let imageChanged = (snapshot.baseImage !== baseImage) || (snapshot.baseSize != baseSize)
        if isUniversalCropActive {
            isUniversalCropActive = false
            universalCropNormalizedRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if imageChanged {
            baseImage = snapshot.baseImage
            baseSize = snapshot.baseSize
            scale = snapshot.scale
            cropScreenRect = snapshot.cropScreenRect
            hasMovedWindow = snapshot.hasMovedWindow
            pixelatedBaseImage = nil
            if let frame = snapshot.panelFrame, let panel = hostingPanel {
                panel.setFrame(frame, display: true, animate: false)
            }
        }
        annotations = snapshot.annotations
        if imageChanged && (activeTool == .mosaic || annotations.contains(where: { $0.tool == .mosaic })) {
            regeneratePixelatedImage()
        }
        if let selID = selectedTextAnnotationID,
           !annotations.contains(where: { $0.id == selID }) {
            selectedTextAnnotationID = nil
        } else {
            syncToolbarWithSelectedAnnotation()
        }
        if let cv = hostingPanel?.canvasView {
            cv.window?.invalidateCursorRects(for: cv)
            cv.needsDisplay = true
        }
        updateToolbarPanelPosition()
        CATransaction.commit()
    }

    func recordUndoSnapshot() {
        hasUsedUndoHistory = true
        undoHistory.append(makeCurrentUndoSnapshot())
        if undoHistory.count > 100 {
            undoHistory.removeFirst()
        }
        redoHistory.removeAll()
    }

    func syncToolbarWithSelectedAnnotation() {
        guard let selID = selectedTextAnnotationID,
              let item = annotations.first(where: { $0.id == selID }) else { return }
        isSyncingToolbarFromSelection = true
        defer { isSyncingToolbarFromSelection = false }

        if item.tool != .mosaic && item.tool != .emoji && item.tool != .spotlight {
            selectedColor = Self.matchingToolbarPaletteColor(for: item.color)
        }
        if item.tool != .emoji && item.tool != .spotlight {
            strokePreset = Self.matchingStrokePreset(for: item)
        }
        if item.tool == .text {
            textBackgroundStyle = item.textBackgroundStyle
        } else if item.tool == .emoji && !item.text.isEmpty {
            selectedEmoji = item.text
        }
    }

    static func matchingToolbarPaletteColor(for nsColor: NSColor) -> Color {
        let palette: [(Color, NSColor)] = [
            (.red, NSColor(Color.red)),
            (.orange, NSColor(Color.orange)),
            (.yellow, NSColor(Color.yellow)),
            (.green, NSColor(Color.green)),
            (.blue, NSColor(Color.blue)),
            (.white, NSColor(Color.white))
        ]
        guard let target = nsColor.usingColorSpace(.sRGB) else { return Color(nsColor: nsColor) }
        var best: Color = Color(nsColor: nsColor)
        var bestDist: CGFloat = .greatestFiniteMagnitude
        for (swiftColor, candidateNS) in palette {
            guard let c = candidateNS.usingColorSpace(.sRGB) else { continue }
            let dr = target.redComponent - c.redComponent
            let dg = target.greenComponent - c.greenComponent
            let db = target.blueComponent - c.blueComponent
            let dist = dr * dr + dg * dg + db * db
            if dist < bestDist {
                bestDist = dist
                best = swiftColor
            }
        }
        return bestDist <= 0.08 ? best : Color(nsColor: nsColor)
    }

    static func matchingStrokePreset(for item: PinAnnotation) -> StrokePreset {
        StrokePreset.allCases.min(by: { presetA, presetB in
            let widthA = Self.presetLineWidth(presetA, for: item.tool)
            let widthB = Self.presetLineWidth(presetB, for: item.tool)
            return abs(widthA - item.lineWidth) < abs(widthB - item.lineWidth)
        }) ?? .medium
    }

    static func presetLineWidth(_ preset: StrokePreset, for tool: PinAnnotation.Tool) -> CGFloat {
        switch tool {
        case .counter: return preset.counterBadgeDiameter
        case .text: return preset.textFontSize
        case .emoji: return preset.emojiFontSize
        case .highlighter: return preset.highlighterBrushWidth
        case .mosaic: return preset.mosaicBrushWidth
        case .rect, .spotlight, .arrow, .pen: return preset.strokeLineWidth
        }
    }

    static func clampedAnnotationLineWidth(_ width: CGFloat, for tool: PinAnnotation.Tool) -> CGFloat {
        switch tool {
        case .text:
            return max(10.0, min(140.0, width))
        case .emoji:
            return max(14.0, min(180.0, width))
        case .counter:
            return max(16.0, min(140.0, width))
        default:
            return max(1.0, width)
        }
    }

    private static func colorsMatch(_ a: NSColor, _ b: NSColor) -> Bool {
        guard let ca = a.usingColorSpace(.sRGB),
              let cb = b.usingColorSpace(.sRGB) else {
            return a == b
        }
        return abs(ca.redComponent - cb.redComponent) < 0.002 &&
            abs(ca.greenComponent - cb.greenComponent) < 0.002 &&
            abs(ca.blueComponent - cb.blueComponent) < 0.002 &&
            abs(ca.alphaComponent - cb.alphaComponent) < 0.002
    }

    func undo() {
        hostingPanel?.canvasView?.cancelActiveAnnotationDrag()
        if let previous = undoHistory.popLast() {
            redoHistory.append(makeCurrentUndoSnapshot())
            if redoHistory.count > 100 {
                redoHistory.removeFirst()
            }
            restoreUndoSnapshot(previous)
            return
        }
        if !hasUsedUndoHistory && !annotations.isEmpty {
            redoHistory.append(makeCurrentUndoSnapshot())
            if redoHistory.count > 100 {
                redoHistory.removeFirst()
            }
            let removed = annotations.popLast()
            if removed?.id == selectedTextAnnotationID {
                selectedTextAnnotationID = nil
            }
            if removed?.tool == .counter {
                resequenceCounterAnnotations()
            }
            if let cv = hostingPanel?.canvasView {
                cv.window?.invalidateCursorRects(for: cv)
                cv.needsDisplay = true
            }
            updateToolbarPanelPosition()
        }
    }

    func redo() {
        hostingPanel?.canvasView?.cancelActiveAnnotationDrag()
        guard let next = redoHistory.popLast() else { return }
        hasUsedUndoHistory = true
        undoHistory.append(makeCurrentUndoSnapshot())
        if undoHistory.count > 100 {
            undoHistory.removeFirst()
        }
        restoreUndoSnapshot(next)
    }

    @discardableResult
    func removeAnnotation(id: UUID) -> Bool {
        guard let idx = annotations.firstIndex(where: { $0.id == id }) else {
            return false
        }
        recordUndoSnapshot()
        let removed = annotations.remove(at: idx)
        if selectedTextAnnotationID == removed.id {
            selectedTextAnnotationID = nil
        }
        if removed.tool == .counter {
            resequenceCounterAnnotations()
        }
        if let cv = hostingPanel?.canvasView {
            cv.window?.invalidateCursorRects(for: cv)
            cv.needsDisplay = true
        }
        updateToolbarPanelPosition()
        return true
    }

    @discardableResult
    func deleteSelectedAnnotation() -> Bool {
        guard let selID = selectedTextAnnotationID else {
            return false
        }
        return removeAnnotation(id: selID)
    }

    func cancelPendingTextEditing() {
        let editID = editingExistingTextAnnotationID
        let snapshot = editingOriginalAnnotationSnapshot
        editingExistingTextAnnotationID = nil
        editingOriginalAnnotationSnapshot = nil
        pendingTextNormalizedPos = nil
        pendingTextString = ""
        pendingTextCustomFontSize = nil
        if let tf = hostingPanel?.canvasView?.textField {
            tf.delegate = nil
            hostingPanel?.canvasView?.clearTextFieldReference()
            tf.removeFromSuperview()
        }
        if let editID = editID {
            if let snapshot = snapshot,
               let idx = annotations.firstIndex(where: { $0.id == editID && $0.tool == .text }) {
                annotations[idx] = snapshot
            }
            selectedTextAnnotationID = editID
        }
        if let cv = hostingPanel?.canvasView {
            cv.window?.invalidateCursorRects(for: cv)
            cv.needsDisplay = true
        }
        updateToolbarPanelPosition()
    }

    func commitPendingText() {
        if let tf = hostingPanel?.canvasView?.textField {
            pendingTextString = tf.stringValue
            tf.delegate = nil
            hostingPanel?.canvasView?.clearTextFieldReference()
            tf.removeFromSuperview()
        }
        guard let pos = pendingTextNormalizedPos else {
            editingExistingTextAnnotationID = nil
            editingOriginalAnnotationSnapshot = nil
            pendingTextCustomFontSize = nil
            return
        }
        let resolvedFontSize = pendingTextCustomFontSize ?? strokePreset.textFontSize
        let trimmed = pendingTextString.trimmingCharacters(in: .whitespacesAndNewlines)
        if let editID = editingExistingTextAnnotationID,
           let idx = annotations.firstIndex(where: { $0.id == editID && $0.tool == .text }) {
            let current = annotations[idx]
            let nextColor = NSColor(selectedColor)
            let nextWidth = resolvedFontSize
            let nextBg = textBackgroundStyle
            if trimmed.isEmpty {
                recordUndoSnapshot()
                annotations.remove(at: idx)
                selectedTextAnnotationID = nil
            } else {
                let oldPt = current.points.first ?? .zero
                let posChanged = hypot(oldPt.x - pos.x, oldPt.y - pos.y) > 0.0005
                let didChange = current.text != trimmed ||
                    posChanged ||
                    abs(current.lineWidth - nextWidth) > 0.001 ||
                    current.textBackgroundStyle != nextBg ||
                    !Self.colorsMatch(current.color, nextColor)
                if didChange {
                    recordUndoSnapshot()
                    annotations[idx].color = nextColor
                    annotations[idx].lineWidth = nextWidth
                    annotations[idx].points = [pos]
                    annotations[idx].text = trimmed
                    annotations[idx].textBackgroundStyle = nextBg
                }
                selectedTextAnnotationID = editID
            }
        } else if !trimmed.isEmpty {
            recordUndoSnapshot()
            let newItem = PinAnnotation(
                tool: .text,
                color: NSColor(selectedColor),
                lineWidth: resolvedFontSize,
                points: [pos],
                text: trimmed,
                textBackgroundStyle: textBackgroundStyle
            )
            annotations.append(newItem)
            selectedTextAnnotationID = newItem.id
        }
        editingExistingTextAnnotationID = nil
        editingOriginalAnnotationSnapshot = nil
        pendingTextNormalizedPos = nil
        pendingTextString = ""
        pendingTextCustomFontSize = nil
        if let cv = hostingPanel?.canvasView {
            cv.window?.invalidateCursorRects(for: cv)
            cv.needsDisplay = true
        }
        updateToolbarPanelPosition()
    }

    func renderCompositeImage() -> NSImage? {
        let targetSize = baseSize
        guard targetSize.width >= 1, targetSize.height >= 1 else { return nil }

        // Preserve exact Retina backing resolution from baseImage representations so exported/stitched images stay razor-sharp
        let scaleFactor: CGFloat = baseImage.representations.reduce(1.0) { acc, rep in
            guard targetSize.width > 0, rep.pixelsWide > 0 else { return acc }
            return max(acc, CGFloat(rep.pixelsWide) / targetSize.width)
        }
        let pixelW = max(1, Int((targetSize.width * scaleFactor).rounded()))
        let pixelH = max(1, Int((targetSize.height * scaleFactor).rounded()))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = targetSize

        NSGraphicsContext.saveGraphicsState()
        guard let gfxCtx = NSGraphicsContext(bitmapImageRep: rep) else {
            NSGraphicsContext.restoreGraphicsState()
            return nil
        }
        NSGraphicsContext.current = gfxCtx
        let ctx = gfxCtx.cgContext

        baseImage.draw(in: NSRect(origin: .zero, size: targetSize))

        ctx.saveGState()
        ctx.translateBy(x: 0, y: targetSize.height)
        ctx.scaleBy(x: 1.0, y: -1.0)

        drawSpotlightMaskIfNeeded(for: annotations, ctx: ctx, size: targetSize)
        for item in annotations {
            drawAnnotationInCGContext(item, ctx: ctx, size: targetSize, includeSpotlightBackdrop: false)
        }

        ctx.restoreGState()
        NSGraphicsContext.restoreGraphicsState()

        let result = NSImage(size: targetSize)
        result.addRepresentation(rep)
        return result
    }

    func drawSpotlightMaskIfNeeded(for items: [PinAnnotation], ctx: CGContext, size: NSSize, scaleMultiplier: CGFloat = 1.0) {
        let spots = items.filter { $0.tool == .spotlight && $0.points.count >= 2 }
        guard !spots.isEmpty else { return }

        let fullRect = CGRect(origin: .zero, size: size)
        ctx.saveGState()
        ctx.beginTransparencyLayer(in: fullRect, auxiliaryInfo: nil)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.54).cgColor)
        ctx.fill(fullRect)

        ctx.setBlendMode(.clear)
        for spot in spots {
            let pts = spot.points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
            let rect = CGRect(
                x: min(pts[0].x, pts.last!.x),
                y: min(pts[0].y, pts.last!.y),
                width: abs(pts.last!.x - pts[0].x),
                height: abs(pts.last!.y - pts[0].y)
            )
            let cornerRadius = min(6.0 * scaleMultiplier, min(rect.width, rect.height) * 0.2)
            let spotPath = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
            ctx.addPath(spotPath)
            ctx.fillPath()
        }
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    func drawAnnotationInCGContext(
        _ item: PinAnnotation,
        ctx: CGContext,
        size: NSSize,
        scaleMultiplier: CGFloat = 1.0,
        includeSpotlightBackdrop: Bool = true
    ) {
        guard !item.points.isEmpty else { return }
        let pts = item.points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
        let lw = item.lineWidth * scaleMultiplier

        ctx.saveGState()
        ctx.setStrokeColor(item.color.cgColor)
        ctx.setFillColor(item.color.cgColor)
        ctx.setLineWidth(lw)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        switch item.tool {
        case .rect:
            guard pts.count >= 2 else { break }
            let rect = CGRect(
                x: min(pts[0].x, pts.last!.x),
                y: min(pts[0].y, pts.last!.y),
                width: abs(pts.last!.x - pts[0].x),
                height: abs(pts.last!.y - pts[0].y)
            )
            ctx.stroke(rect)

        case .spotlight:
            guard pts.count >= 2 else { break }
            let rect = CGRect(
                x: min(pts[0].x, pts.last!.x),
                y: min(pts[0].y, pts.last!.y),
                width: abs(pts.last!.x - pts[0].x),
                height: abs(pts.last!.y - pts[0].y)
            )
            let cornerRadius = min(6.0 * scaleMultiplier, min(rect.width, rect.height) * 0.2)
            let spotPath = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

            if includeSpotlightBackdrop {
                let maskPath = CGMutablePath()
                maskPath.addRect(CGRect(origin: .zero, size: size))
                maskPath.addPath(spotPath)
                ctx.saveGState()
                ctx.addPath(maskPath)
                ctx.setFillColor(NSColor.black.withAlphaComponent(0.54).cgColor)
                ctx.fillPath(using: .evenOdd)
                ctx.restoreGState()
            }

            ctx.saveGState()
            ctx.addPath(spotPath)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.55).cgColor)
            ctx.setLineWidth(1.2 * scaleMultiplier)
            ctx.strokePath()
            ctx.restoreGState()

        case .arrow:
            guard pts.count >= 2 else { break }
            let start = pts[0]
            let end = pts.last!
            ctx.move(to: start)
            ctx.addLine(to: end)
            ctx.strokePath()

            let angle = atan2(end.y - start.y, end.x - start.x)
            let headLength: CGFloat = max(12.0, item.lineWidth * 3.4) * scaleMultiplier
            let arrowAngle: CGFloat = .pi / 6
            let p1 = CGPoint(
                x: end.x - headLength * cos(angle - arrowAngle),
                y: end.y - headLength * sin(angle - arrowAngle)
            )
            let p2 = CGPoint(
                x: end.x - headLength * cos(angle + arrowAngle),
                y: end.y - headLength * sin(angle + arrowAngle)
            )
            ctx.move(to: end)
            ctx.addLine(to: p1)
            ctx.addLine(to: p2)
            ctx.closePath()
            ctx.fillPath()

        case .pen:
            guard pts.count >= 2 else { break }
            ctx.move(to: pts[0])
            for p in pts.dropFirst() {
                ctx.addLine(to: p)
            }
            ctx.strokePath()

        case .highlighter:
            guard pts.count >= 2 else { break }
            ctx.saveGState()
            ctx.setBlendMode(.multiply)
            ctx.setStrokeColor(item.color.withAlphaComponent(0.38).cgColor)
            ctx.setLineWidth(lw)
            ctx.setLineCap(.butt)
            ctx.setLineJoin(.round)
            ctx.move(to: pts[0])
            for p in pts.dropFirst() {
                ctx.addLine(to: p)
            }
            ctx.strokePath()
            ctx.restoreGState()

        case .counter:
            let center = pts[0]
            let diameter = max(18.0, item.lineWidth) * scaleMultiplier
            let radius = diameter / 2.0
            let badgeRect = CGRect(x: center.x - radius, y: center.y - radius, width: diameter, height: diameter)

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 3.5, color: NSColor.black.withAlphaComponent(0.36).cgColor)
            ctx.setFillColor(item.color.cgColor)
            ctx.fillEllipse(in: badgeRect)
            ctx.restoreGState()

            ctx.saveGState()
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
            ctx.setLineWidth(max(1.8, 2.0 * scaleMultiplier))
            ctx.strokeEllipse(in: badgeRect)
            ctx.restoreGState()

            let label = item.text.isEmpty ? "1" : item.text
            let fontSize = round(diameter * (label.count >= 2 ? 0.48 : 0.56))
            let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)
            let rgb = item.color.usingColorSpace(.sRGB) ?? item.color
            let luma = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
            let fgColor: NSColor = luma > 0.72 ? .black : .white
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: fgColor
            ]
            let textSize = (label as NSString).size(withAttributes: attrs)
            ctx.saveGState()
            ctx.translateBy(x: center.x, y: center.y)
            ctx.scaleBy(x: 1.0, y: -1.0)
            (label as NSString).draw(
                at: CGPoint(x: -textSize.width / 2.0, y: -textSize.height / 2.0),
                withAttributes: attrs
            )
            ctx.restoreGState()

        case .mosaic:
            guard pts.count >= 2 else { break }
            let strokePath = CGMutablePath()
            strokePath.move(to: pts[0])
            for p in pts.dropFirst() {
                strokePath.addLine(to: p)
            }
            let strokedMaskPath = strokePath.copy(
                strokingWithWidth: lw,
                lineCap: .round,
                lineJoin: .round,
                miterLimit: 10
            )

            ctx.saveGState()
            ctx.addPath(strokedMaskPath)
            ctx.clip()

            let pixelated = forceMosaicFallbackForTesting ? nil : (pixelatedBaseImage ?? MosaicRenderer.createPixelatedImage(from: baseImage))
            if let pixImg = pixelated,
               let tiff = pixImg.tiffRepresentation,
               let bmp = NSBitmapImageRep(data: tiff),
               let cgPix = bmp.cgImage {
                ctx.translateBy(x: 0, y: size.height)
                ctx.scaleBy(x: 1.0, y: -1.0)
                ctx.interpolationQuality = .none
                ctx.draw(cgPix, in: CGRect(origin: .zero, size: size))
            } else {
                // Fail-closed redaction: if pixelation cannot be produced, paint opaque dark blocks rather than leaving underlying pixels exposed
                ctx.setFillColor(NSColor(calibratedWhite: 0.12, alpha: 1.0).cgColor)
                ctx.fill(CGRect(origin: .zero, size: size))
            }
            ctx.restoreGState()

        case .text:
            let pos = pts[0]
            let fontSize = max(10.0, item.lineWidth) * scaleMultiplier
            let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: item.color
            ]
            if item.textBackgroundStyle == .transparent {
                let textShadow = NSShadow()
                textShadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
                textShadow.shadowBlurRadius = 2.0
                textShadow.shadowOffset = NSSize(width: 0, height: -1)
                attrs[.shadow] = textShadow
            }
            let textSize = (item.text as NSString).size(withAttributes: attrs)
            ctx.saveGState()
            // pos is the TOP-LEFT corner of the text glyph box in top-down coordinates.
            // Flipping Y at (pos.x, pos.y) puts y=0 at pos.y and y<0 downward (towards bottom of image).
            // So the text box occupies x: [0, textSize.width], y: [-textSize.height, 0].
            ctx.translateBy(x: pos.x, y: pos.y)
            ctx.scaleBy(x: 1.0, y: -1.0)
            if let bgFill = item.textBackgroundStyle.fillNSColor {
                let padX: CGFloat = 8.0 * scaleMultiplier
                let padY: CGFloat = 4.0 * scaleMultiplier
                let pillRect = CGRect(
                    x: -padX,
                    y: -textSize.height - padY,
                    width: textSize.width + padX * 2,
                    height: textSize.height + padY * 2
                )
                let radius: CGFloat = 6.0 * scaleMultiplier
                let path = CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: -1.5), blur: 3.5, color: NSColor.black.withAlphaComponent(0.28).cgColor)
                ctx.addPath(path)
                ctx.setFillColor(bgFill.cgColor)
                ctx.fillPath()
                ctx.restoreGState()
            }
            (item.text as NSString).draw(at: CGPoint(x: 0, y: -textSize.height), withAttributes: attrs)
            ctx.restoreGState()

        case .emoji:
            let center = pts[0]
            let fontSize = max(14.0, item.lineWidth) * scaleMultiplier
            let font = NSFont.systemFont(ofSize: fontSize)
            let label = item.text.isEmpty ? "👍" : item.text
            let emojiShadow = NSShadow()
            emojiShadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
            emojiShadow.shadowBlurRadius = 2.5 * scaleMultiplier
            emojiShadow.shadowOffset = NSSize(width: 0, height: -1)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .shadow: emojiShadow
            ]
            let textSize = (label as NSString).size(withAttributes: attrs)
            ctx.saveGState()
            ctx.translateBy(x: center.x, y: center.y)
            ctx.scaleBy(x: 1.0, y: -1.0)
            (label as NSString).draw(
                at: CGPoint(x: -textSize.width / 2.0, y: -textSize.height / 2.0),
                withAttributes: attrs
            )
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }

    @discardableResult
    func copyToClipboard() -> Bool {
        commitPendingText()
        guard let img = renderCompositeImage() else {
            showToast(L10n.toastRenderFailedRefusedExport)
            return false
        }
        let pboard = ClotheslineManager.shared.pasteboardProvider()
        guard ClipboardHelper.copyImages([img], pasteboard: pboard, tempDir: ClotheslineManager.shared.tempDirOverride) else {
            showToast(L10n.toastCopyFailed)
            return false
        }
        showToast(L10n.toastCopiedSingleImage)
        return true
    }

    func clipToClothesline() {
        ClotheslineManager.shared.clipToLine(vm: self)
    }

    func saveToFile() {
        commitPendingText()
        guard let img = renderCompositeImage() else {
            showToast(L10n.toastRenderFailedCannotSave)
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH.mm.ss"
        panel.nameFieldStringValue = "ClipLine_\(formatter.string(from: Date())).png"
        panel.level = .screenSaver

        if panel.runModal() == .OK, let url = panel.url {
            if let png = ClipboardHelper.pngData(from: img),
               (try? png.write(to: url, options: .atomic)) != nil {
                showToast(L10n.toastSavedSingleImage)
            } else {
                showToast(L10n.toastSaveFailedCheckPermissions)
            }
        }
    }

    private static var strictQueryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&=+#/?;")
        return set
    }()

    static func encodeQueryValue(_ text: String) -> String? {
        text.addingPercentEncoding(withAllowedCharacters: strictQueryValueAllowed)
    }

    static func buildCustomTranslationURL(template: String, text: String) -> URL? {
        let trimmed = template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.contains("{text}"), let encoded = encodeQueryValue(text) else { return nil }
        let urlStr = trimmed.replacingOccurrences(of: "{text}", with: encoded)
        guard let url = URL(string: urlStr),
              let scheme = url.scheme?.lowercased() else { return nil }
        if scheme == "https" {
            guard let host = url.host, !host.isEmpty else { return nil }
            return url
        }
        if scheme == "http",
           let host = url.host?.lowercased(),
           host == "localhost" || host == "127.0.0.1" || host == "::1" {
            return url
        }
        return nil
    }

    static func buildGoogleTranslateURL(text: String, targetLang: String = AppLanguage.resolveTranslateTargetLanguage()) -> URL? {
        var components = URLComponents(string: "https://translate.google.com/")
        components?.queryItems = [
            URLQueryItem(name: "sl", value: "auto"),
            URLQueryItem(name: "tl", value: targetLang),
            URLQueryItem(name: "text", value: text)
        ]
        return components?.url
    }

    private static var configuredDaemonName: String {
        let envName = ProcessInfo.processInfo.environment["CLIP_LINE_TRANSLATE_DAEMON"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return envName.isEmpty ? "gloss-daemon" : envName
    }

    private static func isTranslationDaemonRunning() -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-x", configuredDaemonName]
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    static func hasStoredWebTranslateConsent(for destinationHost: String, defaults: UserDefaults = .standard) -> Bool {
        let key = "ClipLineAllowWebTranslateFallback_\(destinationHost)"
        if defaults.bool(forKey: key) {
            return true
        }
        // Legacy global key is ONLY honored for the default Google Translate destination, never for custom hosts
        if destinationHost == "translate.google.com" && defaults.bool(forKey: "ClipLineAllowWebTranslateFallback") {
            return true
        }
        return false
    }

    private static func confirmWebTranslateIfNeeded(destinationHost: String = "translate.google.com") -> Bool {
        if hasStoredWebTranslateConsent(for: destinationHost) {
            return true
        }
        let key = "ClipLineAllowWebTranslateFallback_\(destinationHost)"
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.alertWebTranslateTitle
        alert.informativeText = L10n.alertWebTranslateBody(destinationHost: destinationHost)
        alert.addButton(withTitle: L10n.alertWebTranslateAllowButton)
        alert.addButton(withTitle: L10n.alertWebTranslateCopyOnlyButton)
        if alert.runModal() == .alertFirstButtonReturn {
            UserDefaults.standard.set(true, forKey: key)
            return true
        }
        return false
    }

    private func triggerSmartTranslation(for text: String, pasteboard: NSPasteboard) {
        if Self.isTranslationDaemonRunning() {
            showToast(L10n.toastTranslatedViaDaemon)
            for channel in NotificationChannels.translateChannels {
                DistributedNotificationCenter.default().postNotificationName(
                    NSNotification.Name(channel),
                    object: nil,
                    userInfo: ["text": text],
                    deliverImmediately: true
                )
            }
            return
        }

        // Fallback 1: Custom URL template via CLIP_LINE_TRANSLATE_URL (only HTTPS or localhost HTTP)
        let customTemplate = ProcessInfo.processInfo.environment["CLIP_LINE_TRANSLATE_URL"]
            ?? UserDefaults.standard.string(forKey: "TranslateURLTemplate")
        if let template = customTemplate,
           let url = Self.buildCustomTranslationURL(template: template, text: text) {
            let host = url.host ?? "custom-translate"
            let isLocal = (host == "localhost" || host == "127.0.0.1" || host == "::1")
            if !isLocal {
                guard Self.confirmWebTranslateIfNeeded(destinationHost: host) else {
                    showToast(L10n.toastOCRCopiedCancelledWebTranslate)
                    return
                }
            }
            showToast(L10n.toastOCRCopiedOpenedCustomTranslate)
            NSWorkspace.shared.open(url)
            return
        }

        // Fallback 2: macOS system Translation service if registered, else Google Translate web fallback (with first-time consent)
        if NSPerformService("Translate", pasteboard) {
            showToast(L10n.toastOCRCopiedOpenedSystemTranslate)
            return
        }

        guard Self.confirmWebTranslateIfNeeded(destinationHost: "translate.google.com") else {
            showToast(L10n.toastOCRCopiedCancelledWebTranslate)
            return
        }

        if let url = Self.buildGoogleTranslateURL(text: text) {
            showToast(L10n.toastOCRCopiedOpenedWebTranslate)
            NSWorkspace.shared.open(url)
        }
    }

    func finishOCRTaskIfCurrent(generation: UInt64) -> Bool {
        guard !isClosed, activeOCRGeneration == generation else { return false }
        isPerformingOCR = false
        activeOCRTask = nil
        return true
    }

    func cancelActiveOCR() {
        activeOCRGeneration &+= 1
        activeOCRTask?.cancel()
        activeOCRTask = nil
        isPerformingOCR = false
    }

    func clearOCROverlay() {
        isOCROverlayActive = false
        ocrTextBlocks = []
        selectedOCRCharRanges = [:]
        hostingPanel?.canvasView?.needsDisplay = true
        if let canvas = hostingPanel?.canvasView {
            canvas.window?.invalidateCursorRects(for: canvas)
        }
    }

    func toggleOCROverlayOrRunOCR() {
        if isOCROverlayActive {
            clearOCROverlay()
            return
        }
        runOCR(andTranslate: false)
    }

    /// Deterministically groups blocks into horizontal rows (strictly transitive), then sorts rows top-to-bottom and members left-to-right.
    nonisolated static func readingOrderBlocks(_ blocks: [OCRTextBlock]) -> [OCRTextBlock] {
        guard blocks.count > 1 else { return blocks }
        let sortedByY = blocks.sorted { a, b in
            if a.normalizedRect.midY != b.normalizedRect.midY {
                return a.normalizedRect.midY < b.normalizedRect.midY
            }
            return a.normalizedRect.minX < b.normalizedRect.minX
        }
        var rows: [[OCRTextBlock]] = []
        var rowAnchorMidY: [CGFloat] = []
        var rowTolerance: [CGFloat] = []
        for block in sortedByY {
            let tol = max(0.008, block.normalizedRect.height * 0.5)
            if let lastMidY = rowAnchorMidY.last,
               let lastTol = rowTolerance.last,
               abs(block.normalizedRect.midY - lastMidY) <= min(lastTol, tol) {
                rows[rows.count - 1].append(block)
            } else {
                rows.append([block])
                rowAnchorMidY.append(block.normalizedRect.midY)
                rowTolerance.append(tol)
            }
        }
        return rows.flatMap { row in
            row.sorted { a, b in
                if a.normalizedRect.minX != b.normalizedRect.minX {
                    return a.normalizedRect.minX < b.normalizedRect.minX
                }
                return a.normalizedRect.midY < b.normalizedRect.midY
            }
        }
    }

    /// Normalizes a list of character ranges into sorted, non-overlapping intervals.
    nonisolated static func normalizedDisjointRanges(_ ranges: [Range<Int>]) -> [Range<Int>] {
        let nonEmpty = ranges.filter { !$0.isEmpty }.sorted {
            if $0.lowerBound != $1.lowerBound { return $0.lowerBound < $1.lowerBound }
            return $0.upperBound < $1.upperBound
        }
        var merged: [Range<Int>] = []
        for r in nonEmpty {
            if let last = merged.last, r.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        return merged
    }

    nonisolated static func mergeSelectionRanges(
        _ base: [UUID: [Range<Int>]],
        _ overlay: [UUID: [Range<Int>]]
    ) -> [UUID: [Range<Int>]] {
        var merged = base
        for (id, ranges) in overlay {
            let combined = (merged[id] ?? []) + ranges
            let normalized = normalizedDisjointRanges(combined)
            if !normalized.isEmpty {
                merged[id] = normalized
            }
        }
        return merged
    }

    func selectedOCRText() -> String? {
        guard !selectedOCRCharRanges.isEmpty else { return nil }
        // ocrTextBlocks is already stored in readingOrderBlocks order; preserve selected characters verbatim (including whitespace)
        var blockLines: [String] = []
        for block in ocrTextBlocks {
            guard let rawRanges = selectedOCRCharRanges[block.id] else { continue }
            let ranges = Self.normalizedDisjointRanges(rawRanges)
            let parts = ranges.map { block.substring(for: $0) }.filter { !$0.isEmpty }
            if !parts.isEmpty {
                blockLines.append(parts.joined(separator: " "))
            }
        }
        let joined = blockLines.joined(separator: "\n")
        return joined.isEmpty ? nil : joined
    }

    /// Computes reading-order character selection ranges from `(startBlockIdx, startCharIdx)` to `(endBlockIdx, endCharIdx)` inclusive.
    nonisolated static func characterRangesBetween(
        blocks: [OCRTextBlock],
        start: (blockIndex: Int, charIndex: Int),
        end: (blockIndex: Int, charIndex: Int)
    ) -> [UUID: [Range<Int>]] {
        guard !blocks.isEmpty else { return [:] }
        let sB = max(0, min(blocks.count - 1, start.blockIndex))
        let eB = max(0, min(blocks.count - 1, end.blockIndex))
        let orderedStart: (Int, Int)
        let orderedEnd: (Int, Int)
        if sB < eB || (sB == eB && start.charIndex <= end.charIndex) {
            orderedStart = (sB, start.charIndex)
            orderedEnd = (eB, end.charIndex)
        } else {
            orderedStart = (eB, end.charIndex)
            orderedEnd = (sB, start.charIndex)
        }
        var result: [UUID: [Range<Int>]] = [:]
        for idx in orderedStart.0...orderedEnd.0 {
            let block = blocks[idx]
            let total = block.text.count
            guard total > 0 else { continue }
            let lo = (idx == orderedStart.0) ? max(0, min(total - 1, orderedStart.1)) : 0
            let hi = (idx == orderedEnd.0) ? max(lo + 1, min(total, orderedEnd.1 + 1)) : total
            if lo < hi {
                result[block.id] = [lo..<hi]
            }
        }
        return result
    }

    @discardableResult
    func copySelectedOCRBlocks(pasteboard: NSPasteboard? = nil) -> Bool {
        guard let text = selectedOCRText() else { return false }
        let pb = pasteboard ?? ClotheslineManager.shared.pasteboardProvider()
        pb.clearContents()
        guard pb.setString(text, forType: .string) else {
            showToast(L10n.toastCopyFailed)
            return false
        }
        showToast(L10n.toastOCRSelectionCopied(count: selectedOCRCharRanges.count))
        return true
    }

    func translateSelectedOrRunOCR() {
        if isOCROverlayActive, let raw = selectedOCRText() {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let pb = ClotheslineManager.shared.pasteboardProvider()
            pb.clearContents()
            guard pb.setString(trimmed, forType: .string) else {
                showToast(L10n.toastCopyFailed)
                return
            }
            triggerSmartTranslation(for: trimmed, pasteboard: pb)
            return
        }
        runOCR(andTranslate: true)
    }

    func applyOCRResult(
        _ recognized: String,
        blocks: [OCRTextBlock] = [],
        andTranslate: Bool,
        expectedChangeCount: Int,
        expectedContentRevision: UInt64? = nil,
        pasteboard: NSPasteboard
    ) {
        guard !isClosed else { return }
        if let expectedRev = expectedContentRevision, expectedRev != contentRevision {
            return
        }
        let trimmed = recognized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clearOCROverlay()
            showToast(L10n.toastOCRNoTextFound)
            return
        }
        if !andTranslate && !blocks.isEmpty {
            activeTool = nil
            selectedTextAnnotationID = nil
            ocrTextBlocks = Self.readingOrderBlocks(blocks)
            selectedOCRBlockIDs = []
            isOCROverlayActive = true
            hostingPanel?.canvasView?.needsDisplay = true
            if let canvas = hostingPanel?.canvasView {
                canvas.window?.invalidateCursorRects(for: canvas)
            }
        }
        guard pasteboard.changeCount == expectedChangeCount else {
            showToast(L10n.toastOCRClipboardChangedSkipped)
            return
        }
        pasteboard.clearContents()
        guard pasteboard.setString(trimmed, forType: .string) else {
            showToast(L10n.toastCopyFailed)
            return
        }
        if andTranslate {
            triggerSmartTranslation(for: trimmed, pasteboard: pasteboard)
        } else if !blocks.isEmpty {
            showToast(L10n.toastOCROverlayReady)
        } else {
            showToast(L10n.toastOCRTextCopied)
        }
    }

    /// Dismisses the highest-priority active modal mode (pending text → universal crop → OCR overlay).
    /// Returns `true` if a modal mode was dismissed, `false` if Escape should close the Pin window.
    @discardableResult
    func dismissActiveModalMode() -> Bool {
        if pendingTextNormalizedPos != nil {
            cancelPendingTextEditing()
            return true
        }
        if isUniversalCropActive {
            cancelUniversalCropMode()
            return true
        }
        if isOCROverlayActive {
            clearOCROverlay()
            return true
        }
        return false
    }

    func runOCR(andTranslate: Bool = false) {
        guard !isPerformingOCR, !isClosed, currentDragPoints.isEmpty else { return }
        if isUniversalCropActive { cancelUniversalCropMode() }
        commitPendingText()
        guard let composite = renderCompositeImage(),
              let tiff = composite.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let cgImage = bitmap.cgImage
        else {
            showToast(L10n.toastUnableToReadImage)
            return
        }

        let initialChangeCount = ClotheslineManager.shared.pasteboardProvider().changeCount
        let initialContentRevision = contentRevision
        activeOCRGeneration &+= 1
        let requestGeneration = activeOCRGeneration

        isPerformingOCR = true
        showToast(L10n.toastOCRInProgress(andTranslate: andTranslate))

        activeOCRTask = Task.detached { [weak self] in
            if Task.isCancelled { return }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
            } catch {
                await MainActor.run { [weak self] in
                    guard let self = self,
                          !Task.isCancelled,
                          self.finishOCRTaskIfCurrent(generation: requestGeneration) else { return }
                    self.showToast(L10n.toastOCRError)
                }
                return
            }

            if Task.isCancelled { return }
            var blocks: [OCRTextBlock] = []
            for obs in request.results ?? [] {
                guard let candidate = obs.topCandidates(1).first,
                      let block = OCRTextBlock.fromVisionCandidate(candidate, observationBox: obs.boundingBox) else { continue }
                blocks.append(block)
            }
            let orderedBlocks = PinSessionViewModel.readingOrderBlocks(blocks)
            let recognized = orderedBlocks.map(\.text)
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            await MainActor.run { [weak self] in
                guard let self = self,
                      !Task.isCancelled,
                      self.finishOCRTaskIfCurrent(generation: requestGeneration) else { return }
                self.applyOCRResult(
                    recognized,
                    blocks: orderedBlocks,
                    andTranslate: andTranslate,
                    expectedChangeCount: initialChangeCount,
                    expectedContentRevision: initialContentRevision,
                    pasteboard: ClotheslineManager.shared.pasteboardProvider()
                )
            }
        }
    }

    nonisolated static func detectBarcodePayloads(in cgImage: CGImage) throws -> [String] {
        let request = VNDetectBarcodesRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])
        var seen = Set<String>()
        var results: [String] = []
        for obs in request.results ?? [] {
            guard let raw = obs.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  !seen.contains(raw) else { continue }
            seen.insert(raw)
            results.append(raw)
        }
        return results
    }

    nonisolated static func parseSafeWebURL(from payload: String) -> URL? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    private func confirmOpenQRURL(_ url: URL) -> Bool {
        if let customHandler = qrURLOpenConfirmHandler {
            return customHandler(url)
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.alertQROpenURLTitle
        alert.informativeText = L10n.alertQROpenURLBody(url.absoluteString)
        alert.addButton(withTitle: L10n.alertQROpenURLButton)
        alert.addButton(withTitle: L10n.alertQRCopyOnlyButton)
        return alert.runModal() == .alertFirstButtonReturn
    }

    func applyBarcodePayloads(_ payloads: [String], expectedChangeCount: Int, pasteboard: NSPasteboard) {
        guard !isClosed else { return }
        let cleaned = payloads
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else {
            showToast(L10n.toastQRNotFound)
            return
        }
        guard pasteboard.changeCount == expectedChangeCount else {
            showToast(L10n.toastOCRClipboardChangedSkipped)
            return
        }
        let joined = cleaned.joined(separator: "\n")
        pasteboard.clearContents()
        guard pasteboard.setString(joined, forType: .string) else {
            showToast(L10n.toastCopyFailed)
            return
        }

        var openedURL = false
        if let firstWebURL = cleaned.compactMap({ Self.parseSafeWebURL(from: $0) }).first {
            if confirmOpenQRURL(firstWebURL) {
                openedURL = qrURLOpenAction(firstWebURL)
            }
        }
        showToast(L10n.toastQRCopied(count: cleaned.count, openedURL: openedURL))
    }

    func runQRCodeScan() {
        guard !isPerformingOCR, !isClosed, currentDragPoints.isEmpty else { return }
        if isUniversalCropActive { cancelUniversalCropMode() }
        commitPendingText()
        guard let composite = renderCompositeImage(),
              let tiff = composite.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let cgImage = bitmap.cgImage
        else {
            showToast(L10n.toastUnableToReadImage)
            return
        }

        let initialChangeCount = ClotheslineManager.shared.pasteboardProvider().changeCount
        activeOCRGeneration &+= 1
        let requestGeneration = activeOCRGeneration
        isPerformingOCR = true
        showToast(L10n.toastQRInProgress)

        activeOCRTask = Task.detached { [weak self] in
            if Task.isCancelled { return }
            let payloads: [String]
            do {
                payloads = try Self.detectBarcodePayloads(in: cgImage)
            } catch {
                await MainActor.run { [weak self] in
                    guard let self = self,
                          !Task.isCancelled,
                          self.finishOCRTaskIfCurrent(generation: requestGeneration) else { return }
                    self.showToast(L10n.toastQRError)
                }
                return
            }

            if Task.isCancelled { return }
            await MainActor.run { [weak self] in
                guard let self = self,
                      !Task.isCancelled,
                      self.finishOCRTaskIfCurrent(generation: requestGeneration) else { return }
                self.applyBarcodePayloads(
                    payloads,
                    expectedChangeCount: initialChangeCount,
                    pasteboard: ClotheslineManager.shared.pasteboardProvider()
                )
            }
        }
    }

    func updateZoom(delta: CGFloat) {
        let newScale = max(minScale, min(3.0, scale + delta))
        scale = newScale
        guard let panel = hostingPanel else { return }
        let newW = round(baseSize.width * newScale + Self.canvasMargin * 2)
        let newH = round(baseSize.height * newScale + Self.canvasMargin * 2)
        var frame = panel.frame
        let center = CGPoint(x: frame.midX, y: frame.midY)
        frame.size = NSSize(width: newW, height: newH)
        frame.origin = CGPoint(x: round(center.x - frame.width / 2), y: round(center.y - frame.height / 2))
        panel.setFrame(frame, display: true)
        panel.canvasView?.needsDisplay = true
        updateToolbarPanelPosition()
    }
}
