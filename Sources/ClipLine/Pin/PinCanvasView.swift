import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Pure AppKit Native PinCanvasNSView (100% Exact Geometry, Native Cursor Rects, Zero SwiftUI Clipping)

/// Custom NSTextField whose entire frame can be dragged to reposition the inline text box before pressing Enter
final class DraggableInlineTextField: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? {
        // Let PinCanvasNSView receive mouse events across the entire text field frame so dragging anywhere on the box moves it,
        // while keeping this field as the window's firstResponder for keyboard typing!
        return nil
    }
}

final class PinCanvasNSView: NSView, NSTextFieldDelegate, NSTextViewDelegate {
    let vm: PinSessionViewModel
    private var trackingArea: NSTrackingArea?
    private var activeResizeHandle: PinSessionViewModel.ResizeHandle?
    private var resizeStartMouseScreen: NSPoint = .zero
    private var resizeStartCropRect: NSRect = .zero

    private var isDraggingUniversalCrop: Bool = false
    private var universalCropDragHandle: PinSessionViewModel.ResizeHandle? = nil
    private var universalCropDragStartViewPoint: NSPoint = .zero
    private var universalCropStartNormRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    private var draggingTextAnnotationID: UUID?
    private var textDragStartMouseView: NSPoint = .zero
    private var textDragStartNormalizedPoints: [CGPoint] = []
    private var textDragDidMove: Bool = false

    private var resizingAnnotationID: UUID?
    private var activeAnnotationCornerHandle: PinSessionViewModel.ResizeHandle?
    private var annotationResizeStartLineWidth: CGFloat = 0
    private var annotationResizeAnchorViewPoint: NSPoint = .zero
    private var annotationResizeStartDistance: CGFloat = 1.0
    private var annotationResizeDidChange: Bool = false
    private var annotationResizeStartPoints: [CGPoint] = []

    func cancelActiveAnnotationDrag() {
        draggingTextAnnotationID = nil
        textDragStartNormalizedPoints = []
        textDragDidMove = false
        resizingAnnotationID = nil
        activeAnnotationCornerHandle = nil
        annotationResizeDidChange = false
        isDraggingUniversalCrop = false
        universalCropDragHandle = nil
    }

    private var isDraggingPendingField: Bool = false
    private var pendingDragStartMouseView: NSPoint = .zero
    private var pendingDragStartNormalizedPos: CGPoint = .zero

    private var isDraggingWindow: Bool = false
    private var windowDragStartMouseScreen: NSPoint = .zero
    private var windowDragStartOrigin: NSPoint = .zero

    private var ocrDragStartViewPoint: NSPoint?
    private var ocrDragCurrentViewPoint: NSPoint?
    private var ocrDragBaseSelection: [UUID: [Range<Int>]] = [:]
    private var ocrDragAnchorChar: (blockIndex: Int, charIndex: Int)?
    private var ocrDragDidMove: Bool = false

    private(set) var textField: NSTextField?
    private var emojiCaptureInputView: NSTextView?
    private static let characterPaletteBundleID = "com.apple.CharacterPaletteIM"
    /// Only the canvas that most recently opened the system palette dismisses it.
    /// The palette is one shared system process, so dismissal ends every instance.
    private static weak var paletteOwner: PinCanvasNSView?

    init(frame: NSRect, vm: PinSessionViewModel) {
        self.vm = vm
        super.init(frame: frame)
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func clearTextFieldReference() {
        self.textField = nil
    }

    func syncActiveTextStyle() {
        let nsColor = NSColor(vm.selectedColor)
        let activeFontSize = (vm.pendingTextCustomFontSize ?? vm.strokePreset.textFontSize) * vm.scale
        let font = NSFont.systemFont(ofSize: activeFontSize, weight: .bold)
        if let tf = textField {
            tf.textColor = nsColor
            tf.font = font
            // Keep NSTextField layer completely borderless & transparent — background pill and selection dash are drawn cleanly by PinCanvasNSView!
            tf.layer?.backgroundColor = NSColor.clear.cgColor
            tf.layer?.borderWidth = 0
            tf.layer?.borderColor = NSColor.clear.cgColor
            if let editor = window?.fieldEditor(false, for: tf) as? NSTextView {
                editor.textColor = nsColor
                editor.font = font
                editor.insertionPointColor = nsColor
                editor.drawsBackground = false
                var typing = editor.typingAttributes
                typing[.foregroundColor] = nsColor
                typing[.font] = font
                editor.typingAttributes = typing
                if let storage = editor.textStorage, storage.length > 0 {
                    let fullRange = NSRange(location: 0, length: storage.length)
                    storage.addAttributes([.foregroundColor: nsColor, .font: font], range: fullRange)
                }
            }
            updateInlineTextFieldPosition()
        }
        needsDisplay = true
    }

    func applyStyleChangeToSelectionOrField(updateColor: Bool, updatePreset: Bool, updateBackground: Bool, updateEmoji: Bool = false) {
        if textField != nil {
            if updatePreset {
                vm.pendingTextCustomFontSize = nil
            }
            syncActiveTextStyle()
            return
        }
        if let selID = vm.selectedTextAnnotationID,
           let idx = vm.annotations.firstIndex(where: { $0.id == selID }) {
            let current = vm.annotations[idx]
            let tool = current.tool
            let nextColor = (updateColor && tool != .mosaic && tool != .emoji && tool != .spotlight) ? NSColor(vm.selectedColor) : current.color
            let nextWidth: CGFloat = {
                guard updatePreset && tool != .emoji && tool != .spotlight else { return current.lineWidth }
                return PinSessionViewModel.presetLineWidth(vm.strokePreset, for: tool)
            }()
            let nextBg: TextBackgroundStyle = (updateBackground && tool == .text) ? vm.textBackgroundStyle : current.textBackgroundStyle
            let nextText: String = (updateEmoji && tool == .emoji) ? vm.selectedEmoji : current.text
            let didChange = nextColor != current.color ||
                abs(nextWidth - current.lineWidth) > 0.001 ||
                nextBg != current.textBackgroundStyle ||
                nextText != current.text
            guard didChange else {
                needsDisplay = true
                return
            }
            vm.recordUndoSnapshot()
            vm.annotations[idx].color = nextColor
            vm.annotations[idx].lineWidth = nextWidth
            vm.annotations[idx].textBackgroundStyle = nextBg
            vm.annotations[idx].text = nextText
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        } else {
            needsDisplay = true
        }
    }

    func teardownEmojiCaptureInputView(dismissSystemPalette: Bool = false) {
        if let tv = emojiCaptureInputView {
            tv.delegate = nil
            tv.removeFromSuperview()
            emojiCaptureInputView = nil
            if textField == nil {
                window?.makeFirstResponder(self)
            }
        }
        if dismissSystemPalette, Self.paletteOwner === self {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: Self.characterPaletteBundleID) {
                app.forceTerminate()
            }
            Self.paletteOwner = nil
        }
    }

    func openSystemEmojiPicker() {
        vm.commitPendingText()
        if let selID = vm.selectedTextAnnotationID,
           vm.annotations.first(where: { $0.id == selID })?.tool == .emoji {
            vm.selectedTextAnnotationID = nil
            needsDisplay = true
        }
        let tv: NSTextView
        if let existing = emojiCaptureInputView {
            tv = existing
        } else {
            let created = NSTextView(frame: NSRect(x: -200, y: -200, width: 2, height: 2))
            created.isEditable = true
            created.isSelectable = true
            created.isRichText = false
            created.drawsBackground = false
            created.insertionPointColor = .clear
            created.textColor = .clear
            created.delegate = self
            addSubview(created)
            emojiCaptureInputView = created
            tv = created
        }
        tv.string = ""
        Self.paletteOwner = self
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(tv)
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let activeTV = self.emojiCaptureInputView else { return }
            self.window?.makeKeyAndOrderFront(nil)
            self.window?.makeFirstResponder(activeTV)
            NSApp.orderFrontCharacterPalette(activeTV)
        }
    }

    func textDidChange(_ notification: Notification) {
        guard let tv = notification.object as? NSTextView,
              tv === emojiCaptureInputView else { return }
        let current = tv.string
        guard !current.isEmpty else { return }
        tv.string = ""
        teardownEmojiCaptureInputView(dismissSystemPalette: true)
        handlePickedEmojiText(current)
    }

    override func insertText(_ insertString: Any) {
        let str: String?
        if let s = insertString as? String {
            str = s
        } else if let attr = insertString as? NSAttributedString {
            str = attr.string
        } else {
            str = nil
        }
        guard let raw = str else { return }
        teardownEmojiCaptureInputView(dismissSystemPalette: true)
        handlePickedEmojiText(raw)
    }

    private func handlePickedEmojiText(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lastChar = trimmed.last else { return }
        let picked = String(lastChar)
        if let selID = vm.selectedTextAnnotationID,
           vm.annotations.first(where: { $0.id == selID })?.tool == .emoji {
            vm.selectedTextAnnotationID = nil
        }
        if vm.activeTool != .emoji {
            vm.activeTool = .emoji
        }
        vm.selectedEmoji = picked
        if textField == nil {
            window?.makeFirstResponder(self)
        }
    }

    func pendingFieldHitRect() -> NSRect? {
        guard let tf = textField else { return nil }
        return tf.frame.insetBy(dx: -8, dy: -6)
    }

    func updateInlineTextFieldPosition() {
        guard let tf = textField, let normPt = vm.pendingTextNormalizedPos else { return }
        let imgRect = imageRectInView
        let fontSize = (vm.pendingTextCustomFontSize ?? vm.strokePreset.textFontSize) * vm.scale
        let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
        let sampleStr = vm.pendingTextString.isEmpty ? L10n.inlineTextPlaceholder : vm.pendingTextString
        let measured = (sampleStr as NSString).size(withAttributes: [.font: font])
        let maxAvailW = max(56, imgRect.width - 4)
        let fieldW = min(maxAvailW, max(92, ceil(measured.width) + 22))
        let textH = max(measured.height, ("Ag" as NSString).size(withAttributes: [.font: font]).height)
        let fieldH: CGFloat = max(24, ceil(textH + 6))
        let padY = max(2, round((fieldH - textH) / 2.0))
        // Align tf so that the glyph top-left inside tf (tf.minX + 2, tf.maxY - padY) matches (rawX, rawY) within imgRect
        let rawX = imgRect.minX + normPt.x * imgRect.width - 2.0
        let rawY = imgRect.maxY - normPt.y * imgRect.height - fieldH + padY
        let minFieldX = imgRect.minX - 2.0
        let maxFieldX = max(minFieldX, imgRect.maxX - fieldW)
        let minFieldY = imgRect.minY
        let maxFieldY = max(minFieldY, imgRect.maxY - fieldH + padY)
        let clampedX = max(minFieldX, min(rawX, maxFieldX))
        let clampedY = max(minFieldY, min(rawY, maxFieldY))
        let actualNormX = max(0, min(1, (clampedX + 2.0 - imgRect.minX) / max(1, imgRect.width)))
        let actualNormY = max(0, min(1, (imgRect.maxY - (clampedY + fieldH - padY)) / max(1, imgRect.height)))
        vm.pendingTextNormalizedPos = CGPoint(x: actualNormX, y: actualNormY)
        tf.frame = NSRect(x: clampedX, y: clampedY, width: fieldW, height: fieldH)
        window?.invalidateCursorRects(for: self)
        vm.updateToolbarPanelPosition()
    }

    /// Bounding rect in view coordinates (bottom-left origin) for any committed annotation
    func textAnnotationHitRectInView(_ item: PinAnnotation) -> NSRect? {
        guard let normPt = item.points.first else { return nil }
        let imgRect = imageRectInView
        if item.tool == .counter {
            let diameter = max(16.0, item.lineWidth) * vm.scale
            let radius = diameter / 2.0 + 4.0
            let vx = imgRect.minX + normPt.x * imgRect.width
            let vy = imgRect.maxY - normPt.y * imgRect.height
            return NSRect(x: vx - radius, y: vy - radius, width: radius * 2.0, height: radius * 2.0)
        }
        if item.tool == .emoji {
            let fontSize = max(14.0, item.lineWidth) * vm.scale
            let label = item.text.isEmpty ? "👍" : item.text
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize)
            ]
            let sz = (label as NSString).size(withAttributes: attrs)
            let side = max(24.0, max(sz.width, sz.height) + 8.0)
            let vx = imgRect.minX + normPt.x * imgRect.width
            let vy = imgRect.maxY - normPt.y * imgRect.height
            return NSRect(x: vx - side / 2.0, y: vy - side / 2.0, width: side, height: side)
        }
        if item.tool == .text {
            let fontSize = max(10.0, item.lineWidth) * vm.scale
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .bold)
            ]
            let textSize = (item.text as NSString).size(withAttributes: attrs)
            // In drawAnnotationInCGContext, normPt is the TOP-LEFT corner of the text box,
            // so in bottom-left view coordinates the text box spans:
            // x: [vx, vx + textSize.width], y: [vy - textSize.height, vy]
            let vx = imgRect.minX + normPt.x * imgRect.width
            let vy = imgRect.maxY - normPt.y * imgRect.height
            let padX: CGFloat = item.textBackgroundStyle == .transparent ? 8 : 10
            let padY: CGFloat = item.textBackgroundStyle == .transparent ? 6 : 8
            return NSRect(
                x: vx - padX,
                y: vy - textSize.height - padY,
                width: max(32, textSize.width + padX * 2),
                height: max(24, textSize.height + padY * 2)
            )
        }
        guard item.points.count >= 2 else { return nil }
        let viewPts = item.points.map {
            NSPoint(
                x: imgRect.minX + $0.x * imgRect.width,
                y: imgRect.maxY - $0.y * imgRect.height
            )
        }
        let minX = viewPts.map(\.x).min() ?? 0
        let maxX = viewPts.map(\.x).max() ?? 0
        let minY = viewPts.map(\.y).min() ?? 0
        let maxY = viewPts.map(\.y).max() ?? 0
        if item.tool == .spotlight || item.tool == .rect {
            return NSRect(x: minX - 2, y: minY - 2, width: max(4, maxX - minX + 4), height: max(4, maxY - minY + 4))
        }
        let basePad = max(6.0, (item.lineWidth * vm.scale) / 2.0 + 4.0)
        let pad = item.tool == .arrow ? max(basePad, max(12.0, item.lineWidth * 3.4) * vm.scale * 0.5 + 4.0) : basePad
        return NSRect(x: minX - pad, y: minY - pad, width: max(12, maxX - minX + pad * 2), height: max(12, maxY - minY + pad * 2))
    }

    func selectedAnnotationCornerHandlesInView() -> [(PinSessionViewModel.ResizeHandle, NSPoint)] {
        guard textField == nil,
              let selID = vm.selectedTextAnnotationID,
              let selItem = vm.annotations.first(where: { $0.id == selID }),
              selItem.tool.supportsCornerResize else {
            return []
        }
        if selItem.tool == .arrow, selItem.points.count >= 2 {
            let img = imageRectInView
            let p0 = NSPoint(x: img.minX + selItem.points[0].x * img.width, y: img.maxY - selItem.points[0].y * img.height)
            let p1 = NSPoint(x: img.minX + selItem.points[1].x * img.width, y: img.maxY - selItem.points[1].y * img.height)
            return [(.topLeft, p0), (.bottomRight, p1)]
        }
        guard let hitRect = textAnnotationHitRectInView(selItem) else { return [] }
        let r = hitRect.insetBy(dx: 2, dy: 2)
        return [
            (.topLeft, NSPoint(x: r.minX, y: r.maxY)),
            (.topRight, NSPoint(x: r.maxX, y: r.maxY)),
            (.bottomLeft, NSPoint(x: r.minX, y: r.minY)),
            (.bottomRight, NSPoint(x: r.maxX, y: r.minY))
        ]
    }

    func hitTestSelectedAnnotationCornerHandle(viewPoint: NSPoint) -> PinSessionViewModel.ResizeHandle? {
        let handles = selectedAnnotationCornerHandlesInView()
        guard !handles.isEmpty else { return nil }
        let selectedTool = vm.selectedTextAnnotationID.flatMap { selectedID in
            vm.annotations.first(where: { $0.id == selectedID })?.tool
        }
        let hitRadius: CGFloat
        if selectedTool == .arrow, handles.count >= 2 {
            let endpointDist = hypot(handles[1].1.x - handles[0].1.x, handles[1].1.y - handles[0].1.y)
            hitRadius = min(9.0, max(4.0, endpointDist * 0.28))
        } else {
            let spanX = abs((handles.first(where: { $0.0 == .topRight })?.1.x ?? 0) - (handles.first(where: { $0.0 == .topLeft })?.1.x ?? 0))
            let spanY = abs((handles.first(where: { $0.0 == .topLeft })?.1.y ?? 0) - (handles.first(where: { $0.0 == .bottomLeft })?.1.y ?? 0))
            let minimumHitRadius: CGFloat = (selectedTool == .spotlight || selectedTool == .rect) ? 0.0 : 3.5
            hitRadius = min(9.0, max(minimumHitRadius, min(spanX, spanY) * 0.28))
        }
        var bestHandle: PinSessionViewModel.ResizeHandle? = nil
        var bestDist: CGFloat = .greatestFiniteMagnitude
        for (handle, pt) in handles {
            let d = hypot(viewPoint.x - pt.x, viewPoint.y - pt.y)
            if d <= hitRadius && d < bestDist {
                bestDist = d
                bestHandle = handle
            }
        }
        return bestHandle
    }

    private func distanceFromPoint(_ p: NSPoint, toSegmentStart a: NSPoint, end b: NSPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 0.0001 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0.0, min(1.0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        let projX = a.x + t * dx
        let projY = a.y + t * dy
        return hypot(p.x - projX, p.y - projY)
    }

    private func isPointInTriangle(_ p: NSPoint, _ a: NSPoint, _ b: NSPoint, _ c: NSPoint) -> Bool {
        let d1 = (p.x - b.x) * (a.y - b.y) - (a.x - b.x) * (p.y - b.y)
        let d2 = (p.x - c.x) * (b.y - c.y) - (b.x - c.x) * (p.y - c.y)
        let d3 = (p.x - a.x) * (c.y - a.y) - (c.x - a.x) * (p.y - a.y)
        let hasNeg = (d1 < 0) || (d2 < 0) || (d3 < 0)
        let hasPos = (d1 > 0) || (d2 > 0) || (d3 > 0)
        return !(hasNeg && hasPos)
    }

    private func hitTestAnnotationItem(_ item: PinAnnotation, viewPoint: NSPoint) -> Bool {
        if item.tool == .text || item.tool == .counter || item.tool == .emoji {
            return textAnnotationHitRectInView(item)?.contains(viewPoint) == true
        }
        guard item.points.count >= 2 else { return false }
        let imgRect = imageRectInView
        let viewPts = item.points.map {
            NSPoint(
                x: imgRect.minX + $0.x * imgRect.width,
                y: imgRect.maxY - $0.y * imgRect.height
            )
        }
        let tol = max(7.0, (item.lineWidth * vm.scale) / 2.0 + 5.0)
        switch item.tool {
        case .rect:
            let p0 = viewPts[0]
            let p1 = viewPts[viewPts.count - 1]
            let rect = NSRect(
                x: min(p0.x, p1.x),
                y: min(p0.y, p1.y),
                width: abs(p1.x - p0.x),
                height: abs(p1.y - p0.y)
            )
            let outer = rect.insetBy(dx: -tol, dy: -tol)
            guard outer.contains(viewPoint) else { return false }
            if rect.width > tol * 2 && rect.height > tol * 2 {
                let inner = rect.insetBy(dx: tol, dy: tol)
                return !inner.contains(viewPoint)
            }
            return true
        case .spotlight:
            let p0 = viewPts[0]
            let p1 = viewPts[viewPts.count - 1]
            let rect = NSRect(
                x: min(p0.x, p1.x),
                y: min(p0.y, p1.y),
                width: abs(p1.x - p0.x),
                height: abs(p1.y - p0.y)
            )
            let outer = rect.insetBy(dx: -tol, dy: -tol)
            guard outer.contains(viewPoint) else { return false }
            if vm.activeTool != nil {
                let innerTol = min(tol, min(rect.width, rect.height) * 0.25)
                if rect.width > innerTol * 2 && rect.height > innerTol * 2 {
                    let inner = rect.insetBy(dx: innerTol, dy: innerTol)
                    return !inner.contains(viewPoint)
                }
            }
            return true
        case .arrow:
            let p0 = viewPts[0]
            let p1 = viewPts[viewPts.count - 1]
            if distanceFromPoint(viewPoint, toSegmentStart: p0, end: p1) <= tol + 2.0 {
                return true
            }
            let angle = atan2(p1.y - p0.y, p1.x - p0.x)
            let headLength = max(12.0, item.lineWidth * 3.4) * vm.scale
            let arrowAngle: CGFloat = .pi / 6
            let w1 = NSPoint(
                x: p1.x - headLength * cos(angle - arrowAngle),
                y: p1.y - headLength * sin(angle - arrowAngle)
            )
            let w2 = NSPoint(
                x: p1.x - headLength * cos(angle + arrowAngle),
                y: p1.y - headLength * sin(angle + arrowAngle)
            )
            let headPad = max(5.0, tol * 0.6)
            return isPointInTriangle(viewPoint, p1, w1, w2) ||
                distanceFromPoint(viewPoint, toSegmentStart: p1, end: w1) <= headPad ||
                distanceFromPoint(viewPoint, toSegmentStart: p1, end: w2) <= headPad ||
                distanceFromPoint(viewPoint, toSegmentStart: w1, end: w2) <= headPad
        case .pen, .highlighter, .mosaic:
            for i in 0..<(viewPts.count - 1) {
                if distanceFromPoint(viewPoint, toSegmentStart: viewPts[i], end: viewPts[i + 1]) <= tol {
                    return true
                }
            }
            return false
        case .text, .counter, .emoji:
            return false
        }
    }

    func hitTestTextAnnotationIndex(viewPoint: NSPoint) -> Int? {
        for idx in vm.annotations.indices.reversed() {
            if hitTestAnnotationItem(vm.annotations[idx], viewPoint: viewPoint) {
                return idx
            }
        }
        return nil
    }

    /// Exact rect of the displayed image in view coordinates (bottom-left origin)
    var imageRectInView: NSRect {
        let m = PinSessionViewModel.canvasMargin
        return NSRect(
            x: m,
            y: m,
            width: max(1, bounds.width - m * 2),
            height: max(1, bounds.height - m * 2)
        )
    }

    /// The 8 handle positions in view coordinates (bottom-left origin)
    func handlePointsInView() -> [(PinSessionViewModel.ResizeHandle, NSPoint)] {
        handlePoints(for: imageRectInView)
    }

    /// Hit-tests the 8 resize handles AND 4 border edges in view coordinates
    func hitTestResizeHandle(viewPoint: NSPoint) -> PinSessionViewModel.ResizeHandle? {
        guard vm.canAdjustCrop, vm.activeTool == nil else { return nil }
        return hitTestHandles(for: imageRectInView, viewPoint: viewPoint, edgeTol: 8.0)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingArea { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    private func addHandleCursorRects(for r: NSRect) {
        addCursorRect(NSRect(x: r.minX + 12, y: r.maxY - 7, width: max(0, r.width - 24), height: 14), cursor: DirectionalCursor.northSouth)
        addCursorRect(NSRect(x: r.minX + 12, y: r.minY - 7, width: max(0, r.width - 24), height: 14), cursor: DirectionalCursor.northSouth)
        addCursorRect(NSRect(x: r.minX - 7, y: r.minY + 12, width: 14, height: max(0, r.height - 24)), cursor: DirectionalCursor.eastWest)
        addCursorRect(NSRect(x: r.maxX - 7, y: r.minY + 12, width: 14, height: max(0, r.height - 24)), cursor: DirectionalCursor.eastWest)
        for (handle, pt) in handlePoints(for: r) {
            let hRect = NSRect(x: pt.x - 14, y: pt.y - 14, width: 28, height: 28)
            addCursorRect(hRect, cursor: handle.cursor)
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if vm.isUniversalCropActive {
            let r = universalCropViewRect()
            addCursorRect(r, cursor: .openHand)
            addHandleCursorRects(for: r)
            return
        }
        for item in vm.annotations {
            if let rect = textAnnotationHitRectInView(item) {
                addCursorRect(rect, cursor: NSCursor.openHand)
            }
        }
        if let fieldRect = pendingFieldHitRect() {
            addCursorRect(fieldRect, cursor: NSCursor.openHand)
        }
        for (handle, pt) in selectedAnnotationCornerHandlesInView() {
            let hRect = NSRect(x: pt.x - 9, y: pt.y - 9, width: 18, height: 18)
            addCursorRect(hRect, cursor: handle.cursor)
        }
        guard vm.canAdjustCrop, vm.activeTool == nil else { return }
        addHandleCursorRects(for: imageRectInView)
    }

    private func normalizedRectToViewRect(_ r: CGRect, in imgRect: NSRect) -> NSRect {
        let x = imgRect.minX + r.minX * imgRect.width
        let y = imgRect.maxY - r.maxY * imgRect.height
        let w = r.width * imgRect.width
        let h = r.height * imgRect.height
        return NSRect(x: x, y: y, width: w, height: h)
    }

    private func handlePoints(for r: NSRect) -> [(PinSessionViewModel.ResizeHandle, NSPoint)] {
        [
            (.topLeft, NSPoint(x: r.minX, y: r.maxY)),
            (.topCenter, NSPoint(x: r.midX, y: r.maxY)),
            (.topRight, NSPoint(x: r.maxX, y: r.maxY)),
            (.middleLeft, NSPoint(x: r.minX, y: r.midY)),
            (.middleRight, NSPoint(x: r.maxX, y: r.midY)),
            (.bottomLeft, NSPoint(x: r.minX, y: r.minY)),
            (.bottomCenter, NSPoint(x: r.midX, y: r.minY)),
            (.bottomRight, NSPoint(x: r.maxX, y: r.minY))
        ]
    }

    private func universalCropViewRect() -> NSRect {
        normalizedRectToViewRect(vm.universalCropNormalizedRect, in: imageRectInView)
    }

    private func hitTestHandles(for r: NSRect, viewPoint: NSPoint, edgeTol: CGFloat = 9.0) -> PinSessionViewModel.ResizeHandle? {
        let handleRadius: CGFloat = 15.0
        var bestHandle: PinSessionViewModel.ResizeHandle? = nil
        var bestDist: CGFloat = .greatestFiniteMagnitude
        for (handle, pt) in handlePoints(for: r) {
            let d = hypot(viewPoint.x - pt.x, viewPoint.y - pt.y)
            if d <= handleRadius && d < bestDist {
                bestDist = d
                bestHandle = handle
            }
        }
        if let best = bestHandle { return best }

        let inX = viewPoint.x >= r.minX - edgeTol && viewPoint.x <= r.maxX + edgeTol
        let inY = viewPoint.y >= r.minY - edgeTol && viewPoint.y <= r.maxY + edgeTol
        if inX && abs(viewPoint.y - r.maxY) <= edgeTol { return .topCenter }
        if inX && abs(viewPoint.y - r.minY) <= edgeTol { return .bottomCenter }
        if inY && abs(viewPoint.x - r.minX) <= edgeTol { return .middleLeft }
        if inY && abs(viewPoint.x - r.maxX) <= edgeTol { return .middleRight }
        return nil
    }

    private func hitTestUniversalCropHandle(viewPoint: NSPoint) -> PinSessionViewModel.ResizeHandle? {
        guard vm.isUniversalCropActive else { return nil }
        return hitTestHandles(for: universalCropViewRect(), viewPoint: viewPoint)
    }

    private func ocrBlockViewRect(_ block: OCRTextBlock, in imgRect: NSRect) -> NSRect {
        normalizedRectToViewRect(block.normalizedRect, in: imgRect)
    }

    private func ocrCharPosition(at pt: NSPoint, in imgRect: NSRect, exactOnly: Bool) -> (blockIndex: Int, charIndex: Int)? {
        guard !vm.ocrTextBlocks.isEmpty else { return nil }
        var bestBlockIdx: Int?
        var bestDY = CGFloat.greatestFiniteMagnitude
        var bestDX = CGFloat.greatestFiniteMagnitude
        for (idx, block) in vm.ocrTextBlocks.enumerated() where !block.characterRects.isEmpty {
            let rect = ocrBlockViewRect(block, in: imgRect)
            if rect.insetBy(dx: -3, dy: -2).contains(pt) {
                bestBlockIdx = idx
                break
            }
            if !exactOnly {
                let dx = pt.x < rect.minX ? rect.minX - pt.x : (pt.x > rect.maxX ? pt.x - rect.maxX : 0)
                let dy = pt.y < rect.minY ? rect.minY - pt.y : (pt.y > rect.maxY ? pt.y - rect.maxY : 0)
                // Always prefer a block on the pointer's row (smallest vertical distance) before comparing horizontal distance
                if dy < bestDY - 0.5 || (abs(dy - bestDY) <= 0.5 && dx < bestDX) {
                    bestDY = dy
                    bestDX = dx
                    bestBlockIdx = idx
                }
            }
        }
        guard let blockIdx = bestBlockIdx else { return nil }
        let charRects = vm.ocrTextBlocks[blockIdx].characterRects
        guard !charRects.isEmpty else { return nil }
        var bestCharIdx = 0
        var bestCharDist = CGFloat.greatestFiniteMagnitude
        for (cIdx, normRect) in charRects.enumerated() {
            let viewRect = normalizedRectToViewRect(normRect, in: imgRect)
            if pt.x >= viewRect.minX && pt.x <= viewRect.maxX {
                return (blockIdx, cIdx)
            }
            let d = abs(pt.x - viewRect.midX)
            if d < bestCharDist {
                bestCharDist = d
                bestCharIdx = cIdx
            }
        }
        return (blockIdx, bestCharIdx)
    }

    private func ocrSelectionRect(for block: OCRTextBlock, range: Range<Int>, in imgRect: NSRect) -> NSRect? {
        let total = block.characterRects.count
        guard total > 0 else { return nil }
        let lo = max(0, min(total, range.lowerBound))
        let hi = max(lo, min(total, range.upperBound))
        guard lo < hi else { return nil }
        var unionRect = normalizedRectToViewRect(block.characterRects[lo], in: imgRect)
        if lo + 1 < hi {
            for idx in (lo + 1)..<hi {
                unionRect = unionRect.union(normalizedRectToViewRect(block.characterRects[idx], in: imgRect))
            }
        }
        return unionRect
    }

    static func marqueeRect(from start: NSPoint, to current: NSPoint) -> NSRect? {
        let dx = abs(current.x - start.x)
        let dy = abs(current.y - start.y)
        guard dx >= 4 || dy >= 4 else { return nil }
        return NSRect(
            x: min(start.x, current.x),
            y: min(start.y, current.y),
            width: max(2.0, dx),
            height: max(2.0, dy)
        )
    }

    private func ocrSelectionMarqueeRect() -> NSRect? {
        guard let start = ocrDragStartViewPoint, let current = ocrDragCurrentViewPoint else { return nil }
        return Self.marqueeRect(from: start, to: current)
    }

    private func updateCursorForViewPoint(_ pt: NSPoint) {
        if isDraggingUniversalCrop && vm.isUniversalCropActive {
            if let handle = universalCropDragHandle {
                handle.cursor.set()
            } else {
                NSCursor.closedHand.set()
            }
            return
        }
        if vm.isUniversalCropActive {
            if let handle = hitTestUniversalCropHandle(viewPoint: pt) {
                handle.cursor.set()
            } else if universalCropViewRect().contains(pt) {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }
            return
        }
        if let handle = activeResizeHandle {
            handle.cursor.set()
            return
        }
        if let handle = activeAnnotationCornerHandle {
            handle.cursor.set()
            return
        }
        if draggingTextAnnotationID != nil || isDraggingPendingField {
            NSCursor.closedHand.set()
            return
        }
        if vm.isOCROverlayActive && imageRectInView.contains(pt) {
            NSCursor.iBeam.set()
            return
        }
        if let fieldRect = pendingFieldHitRect(), fieldRect.contains(pt) {
            NSCursor.openHand.set()
            return
        }
        if let cornerHandle = hitTestSelectedAnnotationCornerHandle(viewPoint: pt) {
            cornerHandle.cursor.set()
            return
        }
        if hitTestTextAnnotationIndex(viewPoint: pt) != nil {
            NSCursor.openHand.set()
            return
        }
        if let handle = hitTestResizeHandle(viewPoint: pt) {
            handle.cursor.set()
        } else if vm.activeTool != nil && imageRectInView.contains(pt) {
            NSCursor.crosshair.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        updateCursorForViewPoint(pt)
    }

    override func cursorUpdate(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        updateCursorForViewPoint(pt)
    }

    override func mouseExited(with event: NSEvent) {
        if activeResizeHandle == nil && !isDraggingUniversalCrop {
            NSCursor.arrow.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        teardownEmojiCaptureInputView()
        window?.makeKeyAndOrderFront(nil)
        let pt = convert(event.locationInWindow, from: nil)
        let screenPt = NSEvent.mouseLocation

        if vm.isUniversalCropActive {
            if let handle = hitTestUniversalCropHandle(viewPoint: pt) {
                isDraggingUniversalCrop = true
                universalCropDragHandle = handle
                universalCropDragStartViewPoint = pt
                universalCropStartNormRect = vm.universalCropNormalizedRect
                handle.cursor.set()
                return
            }
            let cropViewRect = universalCropViewRect()
            if cropViewRect.contains(pt) {
                if event.clickCount == 2 {
                    vm.commitUniversalCrop()
                    return
                }
                isDraggingUniversalCrop = true
                universalCropDragHandle = nil
                universalCropDragStartViewPoint = pt
                universalCropStartNormRect = vm.universalCropNormalizedRect
                NSCursor.closedHand.set()
                return
            }
            return
        }

        // 0. If an inline text field is currently open, touching/dragging ANYWHERE on the text box repositions it BEFORE pressing Enter
        if let fieldRect = pendingFieldHitRect(), fieldRect.contains(pt),
           let normPos = vm.pendingTextNormalizedPos {
            isDraggingPendingField = true
            pendingDragStartMouseView = pt
            pendingDragStartNormalizedPos = normPos
            NSCursor.closedHand.set()
            return
        }

        // 0b. Check 4 corner resize handles of a selected committed annotation (.text, .emoji, .counter, .spotlight, .rect, .arrow)
        if let cornerHandle = hitTestSelectedAnnotationCornerHandle(viewPoint: pt),
           let selID = vm.selectedTextAnnotationID,
           let selItem = vm.annotations.first(where: { $0.id == selID }),
           let hitRect = textAnnotationHitRectInView(selItem) {
            let insetRect = hitRect.insetBy(dx: 2, dy: 2)
            let anchorPt: NSPoint
            annotationResizeStartPoints = selItem.points
            if selItem.tool == .arrow, selItem.points.count >= 2 {
                let img = imageRectInView
                let fixedIdx = (cornerHandle == .topLeft) ? 1 : 0
                anchorPt = NSPoint(
                    x: img.minX + selItem.points[fixedIdx].x * img.width,
                    y: img.maxY - selItem.points[fixedIdx].y * img.height
                )
            } else if selItem.tool == .text || selItem.tool == .spotlight || selItem.tool == .rect {
                // Opposite corner of the dragged handle stays fixed while the annotation scales around it
                anchorPt = NSPoint(
                    x: (cornerHandle == .topLeft || cornerHandle == .bottomLeft) ? insetRect.maxX : insetRect.minX,
                    y: (cornerHandle == .topLeft || cornerHandle == .topRight) ? insetRect.minY : insetRect.maxY
                )
            } else {
                anchorPt = NSPoint(x: insetRect.midX, y: insetRect.midY)
            }
            let handlePt = selectedAnnotationCornerHandlesInView().first(where: { $0.0 == cornerHandle })?.1 ?? pt
            resizingAnnotationID = selItem.id
            activeAnnotationCornerHandle = cornerHandle
            annotationResizeStartLineWidth = selItem.lineWidth
            annotationResizeAnchorViewPoint = anchorPt
            annotationResizeStartDistance = max(12.0, hypot(handlePt.x - anchorPt.x, handlePt.y - anchorPt.y))
            annotationResizeDidChange = false
            cornerHandle.cursor.set()
            return
        }

        let imgRect = imageRectInView

        // 1a. OCR text selection overlay takes precedence inside the image so edge text is selectable without triggering crop resize
        if vm.isOCROverlayActive && imgRect.contains(pt) {
            let extendSelection = event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.command)
            ocrDragStartViewPoint = pt
            ocrDragCurrentViewPoint = pt
            ocrDragDidMove = false
            ocrDragBaseSelection = extendSelection ? vm.selectedOCRCharRanges : [:]
            ocrDragAnchorChar = ocrCharPosition(at: pt, in: imgRect, exactOnly: true)
            if let anchor = ocrDragAnchorChar {
                let hitBlock = vm.ocrTextBlocks[anchor.blockIndex]
                let fullRange = 0..<hitBlock.text.count
                if extendSelection {
                    if vm.selectedOCRCharRanges[hitBlock.id] != nil {
                        vm.selectedOCRCharRanges.removeValue(forKey: hitBlock.id)
                    } else if !fullRange.isEmpty {
                        vm.selectedOCRCharRanges[hitBlock.id] = [fullRange]
                    }
                } else if !fullRange.isEmpty {
                    vm.selectedOCRCharRanges = [hitBlock.id: [fullRange]]
                }
            } else if !extendSelection {
                vm.selectedOCRCharRanges = [:]
            }
            needsDisplay = true
            return
        }

        // 1b. Check 8 resize handles & 4 borders
        if let handle = hitTestResizeHandle(viewPoint: pt),
           let cropRect = vm.cropScreenRect {
            if vm.isOCROverlayActive {
                vm.clearOCROverlay()
            }
            activeResizeHandle = handle
            resizeStartMouseScreen = screenPt
            resizeStartCropRect = cropRect
            handle.cursor.set()
            return
        }

        guard imgRect.contains(pt) else { return }

        // 2. Check if clicking/dragging ANY existing annotation
        if let initialHitIdx = hitTestTextAnnotationIndex(viewPoint: pt) {
            let clickedAnnotationID = vm.annotations[initialHitIdx].id
            vm.commitPendingText()
            guard let resolvedHitIdx = vm.annotations.firstIndex(where: { $0.id == clickedAnnotationID }) else {
                needsDisplay = true
                return
            }
            let hitItem = vm.annotations[resolvedHitIdx]
            vm.selectedTextAnnotationID = hitItem.id
            if hitItem.tool == .text && event.clickCount == 2 {
                // Double-click existing text annotation to re-edit in place (non-destructively until committed)
                vm.editingExistingTextAnnotationID = hitItem.id
                vm.editingOriginalAnnotationSnapshot = hitItem
                vm.selectedTextAnnotationID = nil
                vm.selectedColor = Color(nsColor: hitItem.color)
                if let matchedPreset = StrokePreset.allCases.min(by: { abs($0.textFontSize - hitItem.lineWidth) < abs($1.textFontSize - hitItem.lineWidth) }) {
                    vm.strokePreset = matchedPreset
                }
                vm.pendingTextCustomFontSize = hitItem.lineWidth
                vm.textBackgroundStyle = hitItem.textBackgroundStyle
                let normPt = hitItem.points.first ?? CGPoint(x: 0.5, y: 0.5)
                showInlineTextField(atNormalized: normPt, in: imgRect, initialText: hitItem.text)
                needsDisplay = true
                return
            }
            draggingTextAnnotationID = hitItem.id
            textDragStartMouseView = pt
            textDragStartNormalizedPoints = hitItem.points
            textDragDidMove = false
            window?.invalidateCursorRects(for: self)
            NSCursor.closedHand.set()
            needsDisplay = true
            return
        }

        vm.selectedTextAnnotationID = nil

        // 3. If an annotation tool is active, start drawing or placing text / step counter / emoji
        if let tool = vm.activeTool {
            let nx = max(0, min(1, (pt.x - imgRect.minX) / imgRect.width))
            // Normalized Y is top-down (0 = top, 1 = bottom)
            let ny = max(0, min(1, (imgRect.maxY - pt.y) / imgRect.height))
            let normPt = CGPoint(x: nx, y: ny)

            if tool == .text {
                if textField != nil {
                    // Clicking outside while editing commits current text first without immediately opening a blank box
                    vm.commitPendingText()
                    return
                }
                vm.pendingTextCustomFontSize = nil
                showInlineTextField(atNormalized: normPt, in: imgRect)
                return
            }

            if tool == .counter {
                vm.commitPendingText()
                vm.recordUndoSnapshot()
                let label = vm.nextCounterLabel
                let newBadge = PinAnnotation(
                    tool: .counter,
                    color: NSColor(vm.selectedColor),
                    lineWidth: vm.strokePreset.counterBadgeDiameter,
                    points: [normPt],
                    text: label
                )
                vm.annotations.append(newBadge)
                vm.selectedTextAnnotationID = newBadge.id
                draggingTextAnnotationID = newBadge.id
                textDragStartMouseView = pt
                textDragStartNormalizedPoints = [normPt]
                textDragDidMove = true
                window?.invalidateCursorRects(for: self)
                needsDisplay = true
                return
            }

            if tool == .emoji {
                vm.commitPendingText()
                teardownEmojiCaptureInputView(dismissSystemPalette: true)
                vm.recordUndoSnapshot()
                let emojiStr = vm.selectedEmoji.isEmpty ? "👍" : vm.selectedEmoji
                let newSticker = PinAnnotation(
                    tool: .emoji,
                    color: NSColor(vm.selectedColor),
                    lineWidth: PinAnnotation.defaultEmojiFontSize,
                    points: [normPt],
                    text: emojiStr
                )
                vm.annotations.append(newSticker)
                vm.selectedTextAnnotationID = newSticker.id
                draggingTextAnnotationID = newSticker.id
                textDragStartMouseView = pt
                textDragStartNormalizedPoints = [normPt]
                textDragDidMove = true
                window?.invalidateCursorRects(for: self)
                needsDisplay = true
                return
            }

            if vm.isPerformingOCR {
                vm.cancelActiveOCR()
            }
            vm.currentDragPoints = [normPt, normPt]
            needsDisplay = true
            return
        }

        // 4. Otherwise, single-drag moves the floating pin window (use Space to toggle toolbar)
        isDraggingWindow = true
        windowDragStartMouseScreen = screenPt
        windowDragStartOrigin = window?.frame.origin ?? .zero
    }

    override func mouseDragged(with event: NSEvent) {
        let screenPt = NSEvent.mouseLocation

        if isDraggingPendingField {
            let pt = convert(event.locationInWindow, from: nil)
            let imgRect = imageRectInView
            let dxNorm = (pt.x - pendingDragStartMouseView.x) / max(1, imgRect.width)
            let dyNorm = (pendingDragStartMouseView.y - pt.y) / max(1, imgRect.height)
            let newX = max(0.0, min(0.95, pendingDragStartNormalizedPos.x + dxNorm))
            let newY = max(0.02, min(0.95, pendingDragStartNormalizedPos.y + dyNorm))
            vm.pendingTextNormalizedPos = CGPoint(x: newX, y: newY)
            updateInlineTextFieldPosition()
            NSCursor.closedHand.set()
            needsDisplay = true
            return
        }

        if vm.isOCROverlayActive, let startPt = ocrDragStartViewPoint {
            let pt = convert(event.locationInWindow, from: nil)
            ocrDragCurrentViewPoint = pt
            let imgRect = imageRectInView
            let movedEnough = abs(pt.x - startPt.x) >= 4 || abs(pt.y - startPt.y) >= 4
            if movedEnough {
                ocrDragDidMove = true
            }
            if ocrDragDidMove {
                if let anchor = ocrDragAnchorChar,
                   let currentChar = ocrCharPosition(at: pt, in: imgRect, exactOnly: false) {
                    let dragged = PinSessionViewModel.characterRangesBetween(
                        blocks: vm.ocrTextBlocks,
                        start: anchor,
                        end: currentChar
                    )
                    vm.selectedOCRCharRanges = PinSessionViewModel.mergeSelectionRanges(ocrDragBaseSelection, dragged)
                } else if let marquee = ocrSelectionMarqueeRect() {
                    var dragged: [UUID: [Range<Int>]] = [:]
                    for block in vm.ocrTextBlocks where !block.characterRects.isEmpty {
                        var firstHit: Int?
                        var lastHit: Int?
                        for (cIdx, normRect) in block.characterRects.enumerated() {
                            if normalizedRectToViewRect(normRect, in: imgRect).intersects(marquee) {
                                if firstHit == nil { firstHit = cIdx }
                                lastHit = cIdx
                            }
                        }
                        if let lo = firstHit, let hi = lastHit {
                            dragged[block.id] = [lo..<(hi + 1)]
                        }
                    }
                    vm.selectedOCRCharRanges = PinSessionViewModel.mergeSelectionRanges(ocrDragBaseSelection, dragged)
                } else {
                    vm.selectedOCRCharRanges = ocrDragBaseSelection
                }
            }
            NSCursor.iBeam.set()
            needsDisplay = true
            return
        }

        if isDraggingUniversalCrop && vm.isUniversalCropActive {
            let pt = convert(event.locationInWindow, from: nil)
            let img = imageRectInView
            let dxNorm = (pt.x - universalCropDragStartViewPoint.x) / max(1, img.width)
            // View Y is bottom-left; normalized crop Y is top-left -> negate dy!
            let dyNorm = -(pt.y - universalCropDragStartViewPoint.y) / max(1, img.height)
            vm.universalCropNormalizedRect = PinSessionViewModel.adjustedUniversalCropRect(
                from: universalCropStartNormRect,
                handle: universalCropDragHandle,
                deltaNormalized: CGPoint(x: dxNorm, y: dyNorm),
                baseSize: vm.baseSize
            )
            if let handle = universalCropDragHandle {
                handle.cursor.set()
            } else {
                NSCursor.closedHand.set()
            }
            needsDisplay = true
            return
        }

        if let handle = activeResizeHandle {
            handle.cursor.set()
            vm.applyResize(
                handle: handle,
                startMouse: resizeStartMouseScreen,
                startCropRect: resizeStartCropRect,
                currentMouse: screenPt
            )
            return
        }

        if let resizeID = resizingAnnotationID,
           let cornerHandle = activeAnnotationCornerHandle {
            guard let idx = vm.annotations.firstIndex(where: { $0.id == resizeID }) else {
                cancelActiveAnnotationDrag()
                return
            }
            let pt = convert(event.locationInWindow, from: nil)
            let tool = vm.annotations[idx].tool
            if tool == .arrow {
                let img = imageRectInView
                let anchorNorm = CGPoint(
                    x: max(0, min(1, (annotationResizeAnchorViewPoint.x - img.minX) / max(1, img.width))),
                    y: max(0, min(1, (img.maxY - annotationResizeAnchorViewPoint.y) / max(1, img.height)))
                )
                let curNorm = CGPoint(
                    x: max(0, min(1, (pt.x - img.minX) / max(1, img.width))),
                    y: max(0, min(1, (img.maxY - pt.y) / max(1, img.height)))
                )
                let dist = hypot((curNorm.x - anchorNorm.x) * img.width, (curNorm.y - anchorNorm.y) * img.height)
                if dist >= 6.0 {
                    if !annotationResizeDidChange {
                        vm.recordUndoSnapshot()
                        annotationResizeDidChange = true
                    }
                    if cornerHandle == .topLeft {
                        vm.annotations[idx].points = [curNorm, anchorNorm]
                    } else {
                        vm.annotations[idx].points = [anchorNorm, curNorm]
                    }
                    needsDisplay = true
                }
                cornerHandle.cursor.set()
                return
            }
            if tool == .spotlight || tool == .rect {
                let img = imageRectInView
                let anchorNorm = CGPoint(
                    x: max(0, min(1, (annotationResizeAnchorViewPoint.x - img.minX) / max(1, img.width))),
                    y: max(0, min(1, (img.maxY - annotationResizeAnchorViewPoint.y) / max(1, img.height)))
                )
                let curNorm = CGPoint(
                    x: max(0, min(1, (pt.x - img.minX) / max(1, img.width))),
                    y: max(0, min(1, (img.maxY - pt.y) / max(1, img.height)))
                )
                let spanW = abs(curNorm.x - anchorNorm.x) * img.width
                let spanH = abs(curNorm.y - anchorNorm.y) * img.height
                if spanW >= 6.0 && spanH >= 6.0 {
                    if !annotationResizeDidChange {
                        vm.recordUndoSnapshot()
                        annotationResizeDidChange = true
                    }
                    vm.annotations[idx].points = [anchorNorm, curNorm]
                    needsDisplay = true
                }
                cornerHandle.cursor.set()
                return
            }
            let currentDist = max(6.0, hypot(pt.x - annotationResizeAnchorViewPoint.x, pt.y - annotationResizeAnchorViewPoint.y))
            let ratio = currentDist / max(12.0, annotationResizeStartDistance)
            let nextWidth = PinSessionViewModel.clampedAnnotationLineWidth(annotationResizeStartLineWidth * ratio, for: tool)
            if abs(nextWidth - vm.annotations[idx].lineWidth) > 0.05 {
                if !annotationResizeDidChange {
                    vm.recordUndoSnapshot()
                    annotationResizeDidChange = true
                }
                vm.annotations[idx].lineWidth = nextWidth
                if tool == .text, let startPt = annotationResizeStartPoints.first {
                    // Re-measure the box at the new size, then shift the text so the opposite corner stays on its anchor
                    vm.annotations[idx].points = [startPt]
                    if let box = textAnnotationHitRectInView(vm.annotations[idx])?.insetBy(dx: 2, dy: 2) {
                        let img = imageRectInView
                        let cornerX = (cornerHandle == .topLeft || cornerHandle == .bottomLeft) ? box.maxX : box.minX
                        let cornerY = (cornerHandle == .topLeft || cornerHandle == .topRight) ? box.minY : box.maxY
                        let dx = annotationResizeAnchorViewPoint.x - cornerX
                        let dy = annotationResizeAnchorViewPoint.y - cornerY
                        vm.annotations[idx].points = [CGPoint(
                            x: max(0, min(1, startPt.x + dx / max(1, img.width))),
                            y: max(0, min(1, startPt.y - dy / max(1, img.height)))
                        )]
                    }
                }
                needsDisplay = true
            }
            cornerHandle.cursor.set()
            return
        }

        if let dragID = draggingTextAnnotationID {
            guard let textIdx = vm.annotations.firstIndex(where: { $0.id == dragID }),
                  !textDragStartNormalizedPoints.isEmpty else {
                cancelActiveAnnotationDrag()
                return
            }
            if !textDragDidMove {
                vm.recordUndoSnapshot()
            }
            let pt = convert(event.locationInWindow, from: nil)
            let imgRect = imageRectInView
            let dxNorm = (pt.x - textDragStartMouseView.x) / max(1, imgRect.width)
            let dyNorm = (textDragStartMouseView.y - pt.y) / max(1, imgRect.height)
            let startPts = textDragStartNormalizedPoints
            if startPts.count == 1 {
                let newX = max(0.0, min(0.98, startPts[0].x + dxNorm))
                let newY = max(0.02, min(0.98, startPts[0].y + dyNorm))
                vm.annotations[textIdx].points = [CGPoint(x: newX, y: newY)]
            } else {
                let minX = startPts.map(\.x).min() ?? 0
                let maxX = startPts.map(\.x).max() ?? 1
                let minY = startPts.map(\.y).min() ?? 0
                let maxY = startPts.map(\.y).max() ?? 1
                let clampedDX = max(-minX, min(1.0 - maxX, dxNorm))
                let clampedDY = max(-minY, min(1.0 - maxY, dyNorm))
                vm.annotations[textIdx].points = startPts.map {
                    CGPoint(x: $0.x + clampedDX, y: $0.y + clampedDY)
                }
            }
            textDragDidMove = true
            NSCursor.closedHand.set()
            needsDisplay = true
            return
        }

        if let tool = vm.activeTool, tool != .text, tool != .counter, tool != .emoji, !vm.currentDragPoints.isEmpty {
            let pt = convert(event.locationInWindow, from: nil)
            let imgRect = imageRectInView
            let nx = max(0, min(1, (pt.x - imgRect.minX) / imgRect.width))
            let ny = max(0, min(1, (imgRect.maxY - pt.y) / imgRect.height))
            let rawNormPt = CGPoint(x: nx, y: ny)
            let isShiftPressed = event.modifierFlags.contains(.shift)

            if tool == .rect || tool == .spotlight || tool == .arrow {
                let startNormPt = vm.currentDragPoints[0]
                let endNormPt = isShiftPressed
                    ? PinSessionViewModel.constrainedNormalizedEndPoint(
                        for: tool,
                        start: startNormPt,
                        rawEnd: rawNormPt,
                        canvasSize: imgRect.size
                    )
                    : rawNormPt
                vm.currentDragPoints[vm.currentDragPoints.count - 1] = endNormPt
            } else {
                vm.currentDragPoints.append(rawNormPt)
            }
            needsDisplay = true
            return
        }

        if isDraggingWindow, let win = window {
            let newOrigin = NSPoint(
                x: round(windowDragStartOrigin.x + (screenPt.x - windowDragStartMouseScreen.x)),
                y: round(windowDragStartOrigin.y + (screenPt.y - windowDragStartMouseScreen.y))
            )
            if newOrigin != windowDragStartOrigin {
                vm.hasMovedWindow = true
                needsDisplay = true
            }
            win.setFrameOrigin(newOrigin)
            vm.updateToolbarPanelPosition()
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)

        if isDraggingPendingField {
            isDraggingPendingField = false
            window?.invalidateCursorRects(for: self)
            updateCursorForViewPoint(pt)
            return
        }

        if vm.isOCROverlayActive, ocrDragStartViewPoint != nil {
            ocrDragStartViewPoint = nil
            ocrDragCurrentViewPoint = nil
            ocrDragBaseSelection = [:]
            ocrDragAnchorChar = nil
            ocrDragDidMove = false
            if !vm.selectedOCRCharRanges.isEmpty {
                vm.copySelectedOCRBlocks()
            }
            needsDisplay = true
            updateCursorForViewPoint(pt)
            return
        }

        if isDraggingUniversalCrop {
            isDraggingUniversalCrop = false
            universalCropDragHandle = nil
            window?.invalidateCursorRects(for: self)
            updateCursorForViewPoint(pt)
            needsDisplay = true
            return
        }

        if activeResizeHandle != nil {
            activeResizeHandle = nil
            vm.finishResize()
            updateCursorForViewPoint(pt)
            return
        }

        if resizingAnnotationID != nil {
            cancelActiveAnnotationDrag()
            window?.invalidateCursorRects(for: self)
            updateCursorForViewPoint(pt)
            return
        }

        if draggingTextAnnotationID != nil {
            cancelActiveAnnotationDrag()
            window?.invalidateCursorRects(for: self)
            updateCursorForViewPoint(pt)
            return
        }

        if let tool = vm.activeTool, tool != .text, tool != .counter, tool != .emoji, !vm.currentDragPoints.isEmpty {
            let imgRect = imageRectInView
            let isTooSmallSpotlight: Bool = {
                guard tool == .spotlight, let p0 = vm.currentDragPoints.first, let p1 = vm.currentDragPoints.last else {
                    return false
                }
                return abs(p1.x - p0.x) * imgRect.width < 6.0 || abs(p1.y - p0.y) * imgRect.height < 6.0
            }()
            if vm.currentDragPoints.count >= 2 && !isTooSmallSpotlight {
                vm.recordUndoSnapshot()
                let created = PinAnnotation(
                    tool: tool,
                    color: NSColor(vm.selectedColor),
                    lineWidth: vm.currentToolLineWidth,
                    points: vm.currentDragPoints
                )
                vm.annotations.append(created)
                vm.selectedTextAnnotationID = created.id
            }
            vm.currentDragPoints = []
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
            return
        }

        if isDraggingWindow {
            isDraggingWindow = false
            window?.invalidateCursorRects(for: self)
            updateCursorForViewPoint(pt)
        }
    }

    func showInlineTextField(atNormalized normPt: CGPoint, in imgRect: NSRect, initialText: String = "") {
        textField?.removeFromSuperview()
        vm.pendingTextNormalizedPos = normPt
        vm.pendingTextString = initialText

        let fontSize = (vm.pendingTextCustomFontSize ?? vm.strokePreset.textFontSize) * vm.scale
        let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
        let sampleStr = initialText.isEmpty ? L10n.inlineTextPlaceholder : initialText
        let measured = (sampleStr as NSString).size(withAttributes: [.font: font])
        let textH = max(measured.height, ("Ag" as NSString).size(withAttributes: [.font: font]).height)
        let maxAvailW = max(56, imgRect.width - 4)
        let fieldW = min(maxAvailW, max(92, ceil(measured.width) + 22))
        let fieldH: CGFloat = max(24, ceil(textH + 6))
        let padY = max(2, round((fieldH - textH) / 2.0))
        let rawX = imgRect.minX + normPt.x * imgRect.width - 2.0
        let rawY = imgRect.maxY - normPt.y * imgRect.height - fieldH + padY
        let minFieldX = imgRect.minX - 2.0
        let maxFieldX = max(minFieldX, imgRect.maxX - fieldW)
        let minFieldY = imgRect.minY
        let maxFieldY = max(minFieldY, imgRect.maxY - fieldH + padY)
        let clampedX = max(minFieldX, min(rawX, maxFieldX))
        let clampedY = max(minFieldY, min(rawY, maxFieldY))
        // Sync pendingTextNormalizedPos with any clamping so committing matches exact visual field position
        let actualNormX = max(0, min(1, (clampedX + 2.0 - imgRect.minX) / max(1, imgRect.width)))
        let actualNormY = max(0, min(1, (imgRect.maxY - (clampedY + fieldH - padY)) / max(1, imgRect.height)))
        vm.pendingTextNormalizedPos = CGPoint(x: actualNormX, y: actualNormY)

        let tf = DraggableInlineTextField(frame: NSRect(
            x: clampedX,
            y: clampedY,
            width: fieldW,
            height: fieldH
        ))
        tf.stringValue = initialText
        tf.font = font
        tf.textColor = NSColor(vm.selectedColor)
        tf.backgroundColor = .clear
        tf.drawsBackground = false
        tf.isBordered = false
        tf.focusRingType = .none
        tf.wantsLayer = true
        tf.layer?.backgroundColor = NSColor.clear.cgColor
        tf.layer?.borderWidth = 0
        tf.placeholderString = L10n.inlineTextPlaceholder
        tf.delegate = self
        addSubview(tf)
        window?.makeFirstResponder(tf)
        self.textField = tf
        syncActiveTextStyle()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            vm.cancelPendingTextEditing()
            return true
        }
        return false
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let tf = obj.object as? NSTextField else { return }
        vm.pendingTextString = tf.stringValue
        updateInlineTextFieldPosition()
        needsDisplay = true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let tf = obj.object as? NSTextField else { return }
        vm.pendingTextString = tf.stringValue
        tf.removeFromSuperview()
        self.textField = nil
        vm.commitPendingText()
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        guard !vm.isUniversalCropActive else { return }
        let pt = convert(event.locationInWindow, from: nil)
        guard imageRectInView.contains(pt) else { return }
        if let hitIdx = hitTestTextAnnotationIndex(viewPoint: pt) {
            let targetID = vm.annotations[hitIdx].id
            vm.commitPendingText()
            _ = vm.removeAnnotation(id: targetID)
        }
    }

    private func drawHandleDots(for rect: NSRect, in ctx: CGContext, accent: NSColor) {
        for (_, pt) in handlePoints(for: rect) {
            let dotRect = CGRect(x: pt.x - 4.5, y: pt.y - 4.5, width: 9.0, height: 9.0)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 2.5, color: NSColor.black.withAlphaComponent(0.38).cgColor)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: dotRect)
            ctx.restoreGState()

            ctx.saveGState()
            ctx.setStrokeColor(accent.cgColor)
            ctx.setLineWidth(1.8)
            ctx.strokeEllipse(in: dotRect)
            ctx.restoreGState()
        }
    }

    private func drawUniversalCropOverlay(in ctx: CGContext, imgRect: NSRect, accent: NSColor) {
        let cropRect = universalCropViewRect()

        // Dim outside cropRect using even-odd fill
        ctx.saveGState()
        let maskPath = CGMutablePath()
        maskPath.addRect(imgRect)
        maskPath.addRect(cropRect)
        ctx.addPath(maskPath)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.48).cgColor)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        // Subtle rule-of-thirds grid inside cropRect
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.28).cgColor)
        ctx.setLineWidth(0.75)
        for i in 1...2 {
            let frac = CGFloat(i) / 3.0
            let gx = cropRect.minX + cropRect.width * frac
            let gy = cropRect.minY + cropRect.height * frac
            ctx.move(to: CGPoint(x: gx, y: cropRect.minY))
            ctx.addLine(to: CGPoint(x: gx, y: cropRect.maxY))
            ctx.move(to: CGPoint(x: cropRect.minX, y: gy))
            ctx.addLine(to: CGPoint(x: cropRect.maxX, y: gy))
        }
        ctx.strokePath()
        ctx.restoreGState()

        // Crisp crop border + 8 handles
        ctx.saveGState()
        ctx.setStrokeColor(accent.cgColor)
        ctx.setLineWidth(1.8)
        ctx.stroke(cropRect)
        ctx.restoreGState()

        drawHandleDots(for: cropRect, in: ctx, accent: accent)

        // Live crop dimensions badge
        let ptSize = vm.universalCropPointSize
        let dimText = "\(Int(ptSize.width)) × \(Int(ptSize.height))"
        let dimAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let sz = (dimText as NSString).size(withAttributes: dimAttrs)
        let pillW = sz.width + 12
        let pillH = sz.height + 5
        let pillX = max(imgRect.minX + 4, min(imgRect.maxX - pillW - 4, cropRect.minX + 6))
        let pillY = max(imgRect.minY + 4, min(imgRect.maxY - pillH - 4, cropRect.maxY - pillH - 6))
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: pillRect, cornerWidth: 6, cornerHeight: 6, transform: nil))
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.76).cgColor)
        ctx.fillPath()
        ctx.restoreGState()
        (dimText as NSString).draw(at: NSPoint(x: pillRect.minX + 6, y: pillRect.minY + 2.5), withAttributes: dimAttrs)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let imgRect = imageRectInView

        ctx.saveGState()
        ctx.setAlpha(CGFloat(vm.windowOpacity))

        // Subtle drop shadow around the image rect
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 10, color: NSColor.black.withAlphaComponent(0.32).cgColor)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(imgRect)
        ctx.restoreGState()

        // 1. Draw base screenshot image
        vm.baseImage.draw(in: imgRect)

        // 2. Draw annotations clipped to imgRect (using top-left normalized coordinates)
        ctx.saveGState()
        ctx.clip(to: imgRect)
        ctx.translateBy(x: imgRect.minX, y: imgRect.maxY)
        ctx.scaleBy(x: 1.0, y: -1.0)

        var allToDraw = vm.annotations.filter { $0.id != vm.editingExistingTextAnnotationID }
        if let tool = vm.activeTool, !vm.currentDragPoints.isEmpty {
            let isTooSmallSpotlight: Bool = {
                guard tool == .spotlight, let p0 = vm.currentDragPoints.first, let p1 = vm.currentDragPoints.last else {
                    return false
                }
                return abs(p1.x - p0.x) * imgRect.width < 6.0 || abs(p1.y - p0.y) * imgRect.height < 6.0
            }()
            if !isTooSmallSpotlight {
                allToDraw.append(
                    PinAnnotation(
                        tool: tool,
                        color: NSColor(vm.selectedColor),
                        lineWidth: vm.currentToolLineWidth,
                        points: vm.currentDragPoints
                    )
                )
            }
        }
        vm.drawSpotlightMaskIfNeeded(for: allToDraw, ctx: ctx, size: imgRect.size, scaleMultiplier: vm.scale)
        for item in allToDraw {
            vm.drawAnnotationInCGContext(item, ctx: ctx, size: imgRect.size, scaleMultiplier: vm.scale, includeSpotlightBackdrop: false)
        }
        ctx.restoreGState()

        // 2a. OCR interactive text-block overlay (screen-only, never exported in renderCompositeImage)
        if vm.isOCROverlayActive && !vm.ocrTextBlocks.isEmpty {
            ctx.saveGState()
            ctx.clip(to: imgRect)
            for block in vm.ocrTextBlocks {
                let blockRect = ocrBlockViewRect(block, in: imgRect).insetBy(dx: -2, dy: -1)
                let blockPath = CGPath(roundedRect: blockRect, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
                ctx.addPath(blockPath)
                ctx.setFillColor(NSColor(calibratedRed: 0.15, green: 0.62, blue: 1.0, alpha: 0.10).cgColor)
                ctx.fillPath()
                ctx.addPath(blockPath)
                ctx.setStrokeColor(NSColor(calibratedRed: 0.15, green: 0.62, blue: 1.0, alpha: 0.40).cgColor)
                ctx.setLineWidth(1.0)
                ctx.strokePath()

                if let ranges = vm.selectedOCRCharRanges[block.id] {
                    for range in PinSessionViewModel.normalizedDisjointRanges(ranges) {
                        guard let selRect = ocrSelectionRect(for: block, range: range, in: imgRect)?.insetBy(dx: -1, dy: -1) else { continue }
                        let selPath = CGPath(roundedRect: selRect, cornerWidth: 3.0, cornerHeight: 3.0, transform: nil)
                        ctx.addPath(selPath)
                        ctx.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.36).cgColor)
                        ctx.fillPath()
                        ctx.addPath(selPath)
                        ctx.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.95).cgColor)
                        ctx.setLineWidth(1.5)
                        ctx.strokePath()
                    }
                }
            }
            if ocrDragAnchorChar == nil, let marquee = ocrSelectionMarqueeRect() {
                let path = CGPath(roundedRect: marquee, cornerWidth: 2, cornerHeight: 2, transform: nil)
                ctx.addPath(path)
                ctx.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor)
                ctx.fillPath()
                ctx.addPath(path)
                ctx.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor)
                ctx.setLineWidth(1.2)
                ctx.setLineDash(phase: 0, lengths: [4, 3])
                ctx.strokePath()
            }
            ctx.restoreGState()
        }

        // 2b. Highlight selected committed text annotation OR active inline text field (using neutral system-blue dash, never text color!)
        let accent = NSColor(calibratedRed: 0.15, green: 0.62, blue: 1.0, alpha: 0.95)
        if let tf = textField {
            // If solid pill background is chosen (.black / .white), render the exact rounded pill behind the active text field
            if let bgFill = vm.textBackgroundStyle.fillNSColor {
                let pillRect = tf.frame.insetBy(dx: -4, dy: -1)
                let radius: CGFloat = 6.0 * vm.scale
                let pillPath = CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: -1.5), blur: 3.5, color: NSColor.black.withAlphaComponent(0.28).cgColor)
                ctx.addPath(pillPath)
                ctx.setFillColor(bgFill.cgColor)
                ctx.fillPath()
                ctx.restoreGState()
            }
            // Subtle neutral selection frame while editing
            let frameRect = tf.frame.insetBy(dx: -4, dy: -1)
            ctx.saveGState()
            ctx.setStrokeColor(accent.withAlphaComponent(0.75).cgColor)
            ctx.setLineWidth(1.2)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            let dashPath = CGPath(roundedRect: frameRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
            ctx.addPath(dashPath)
            ctx.strokePath()
            ctx.restoreGState()
        } else if let selID = vm.selectedTextAnnotationID,
                  let selItem = vm.annotations.first(where: { $0.id == selID }),
                  let hitRect = textAnnotationHitRectInView(selItem) {
            ctx.saveGState()
            ctx.setStrokeColor(accent.withAlphaComponent(0.85).cgColor)
            ctx.setLineWidth(1.2)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            let dashPath: CGPath
            if selItem.tool == .counter && !selItem.tool.supportsCornerResize {
                dashPath = CGPath(ellipseIn: hitRect.insetBy(dx: 1.5, dy: 1.5), transform: nil)
            } else {
                dashPath = CGPath(roundedRect: hitRect.insetBy(dx: 2, dy: 2), cornerWidth: 5, cornerHeight: 5, transform: nil)
            }
            ctx.addPath(dashPath)
            ctx.strokePath()
            ctx.restoreGState()

            for (_, pt) in selectedAnnotationCornerHandlesInView() {
                let dotRect = CGRect(x: pt.x - 4.0, y: pt.y - 4.0, width: 8.0, height: 8.0)
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 2.0, color: NSColor.black.withAlphaComponent(0.35).cgColor)
                ctx.setFillColor(NSColor.white.cgColor)
                ctx.fillEllipse(in: dotRect)
                ctx.restoreGState()

                ctx.saveGState()
                ctx.setStrokeColor(accent.cgColor)
                ctx.setLineWidth(1.8)
                ctx.strokeEllipse(in: dotRect)
                ctx.restoreGState()
            }
        }

        // 3. Draw crisp 4-sided border around imageRectInView (crop mode uses accent, pinned mode uses subtle 1pt glass hairline)
        let isCropActive = vm.canAdjustCrop && vm.activeTool == nil
        ctx.saveGState()
        ctx.setStrokeColor((isCropActive ? accent : NSColor.white.withAlphaComponent(0.28)).cgColor)
        ctx.setLineWidth(isCropActive ? 1.5 : 1.0)
        ctx.stroke(imgRect)
        ctx.restoreGState()

        // 4. Draw 8 resize handle circles when in crop-adjust mode
        if vm.isUniversalCropActive {
            drawUniversalCropOverlay(in: ctx, imgRect: imgRect, accent: accent)
        } else if isCropActive {
            drawHandleDots(for: imgRect, in: ctx, accent: accent)
        }

        // 5. Draw Toast or Zoom badge if present
        if let toast = vm.toastMessage {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let sz = (toast as NSString).size(withAttributes: attrs)
            let bRect = CGRect(x: imgRect.minX + 8, y: imgRect.maxY - sz.height - 14, width: sz.width + 16, height: sz.height + 6)
            ctx.saveGState()
            ctx.addPath(CGPath(roundedRect: bRect, cornerWidth: 10, cornerHeight: 10, transform: nil))
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.78).cgColor)
            ctx.fillPath()
            ctx.restoreGState()
            (toast as NSString).draw(at: NSPoint(x: bRect.minX + 8, y: bRect.minY + 3), withAttributes: attrs)
        }

        ctx.restoreGState()
    }
}
