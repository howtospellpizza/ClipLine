import AppKit
import CoreGraphics
import Foundation

// MARK: - Universal Inward Crop for Pin Windows

extension PinSessionViewModel {
    var universalCropPointSize: NSSize {
        NSSize(
            width: max(1, (universalCropNormalizedRect.width * baseSize.width).rounded()),
            height: max(1, (universalCropNormalizedRect.height * baseSize.height).rounded())
        )
    }

    func toggleUniversalCropMode() {
        if isUniversalCropActive {
            cancelUniversalCropMode()
        } else {
            beginUniversalCropMode()
        }
    }

    func beginUniversalCropMode() {
        hostingPanel?.canvasView?.cancelActiveAnnotationDrag()
        commitPendingText()
        if isPerformingOCR { cancelActiveOCR() }
        if isOCROverlayActive { clearOCROverlay() }
        activeTool = nil
        selectedTextAnnotationID = nil
        universalCropNormalizedRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        isUniversalCropActive = true
        if let cv = hostingPanel?.canvasView {
            cv.window?.invalidateCursorRects(for: cv)
            cv.needsDisplay = true
        }
        updateToolbarPanelPosition()
    }

    func cancelUniversalCropMode() {
        guard isUniversalCropActive else { return }
        hostingPanel?.canvasView?.cancelActiveAnnotationDrag()
        isUniversalCropActive = false
        universalCropNormalizedRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        if let cv = hostingPanel?.canvasView {
            cv.window?.invalidateCursorRects(for: cv)
            cv.needsDisplay = true
        }
        updateToolbarPanelPosition()
    }

    /// Computes a clamped normalized `[0, 1] x [0, 1]` top-left crop rectangle when dragging
    /// either one of the 8 resize handles (`handle != nil`) or the crop interior (`handle == nil`).
    static func adjustedUniversalCropRect(
        from startRect: CGRect,
        handle: ResizeHandle?,
        deltaNormalized: CGPoint,
        baseSize: NSSize,
        minCropPoints: CGFloat = 24.0
    ) -> CGRect {
        let minNormW = min(1.0, minCropPoints / max(1.0, baseSize.width))
        let minNormH = min(1.0, minCropPoints / max(1.0, baseSize.height))

        guard let handle else {
            let clampedX = max(0.0, min(1.0 - startRect.width, startRect.minX + deltaNormalized.x))
            let clampedY = max(0.0, min(1.0 - startRect.height, startRect.minY + deltaNormalized.y))
            return CGRect(x: clampedX, y: clampedY, width: startRect.width, height: startRect.height)
        }

        var minX = startRect.minX
        var maxX = startRect.maxX
        var minY = startRect.minY
        var maxY = startRect.maxY

        // Top-left normalized coordinates: y=0 is top, y=1 is bottom.
        switch handle {
        case .topLeft:
            minX = max(0.0, min(startRect.minX + deltaNormalized.x, startRect.maxX - minNormW))
            minY = max(0.0, min(startRect.minY + deltaNormalized.y, startRect.maxY - minNormH))
        case .topCenter:
            minY = max(0.0, min(startRect.minY + deltaNormalized.y, startRect.maxY - minNormH))
        case .topRight:
            maxX = min(1.0, max(startRect.maxX + deltaNormalized.x, startRect.minX + minNormW))
            minY = max(0.0, min(startRect.minY + deltaNormalized.y, startRect.maxY - minNormH))
        case .middleLeft:
            minX = max(0.0, min(startRect.minX + deltaNormalized.x, startRect.maxX - minNormW))
        case .middleRight:
            maxX = min(1.0, max(startRect.maxX + deltaNormalized.x, startRect.minX + minNormW))
        case .bottomLeft:
            minX = max(0.0, min(startRect.minX + deltaNormalized.x, startRect.maxX - minNormW))
            maxY = min(1.0, max(startRect.maxY + deltaNormalized.y, startRect.minY + minNormH))
        case .bottomCenter:
            maxY = min(1.0, max(startRect.maxY + deltaNormalized.y, startRect.minY + minNormH))
        case .bottomRight:
            maxX = min(1.0, max(startRect.maxX + deltaNormalized.x, startRect.minX + minNormW))
            maxY = min(1.0, max(startRect.maxY + deltaNormalized.y, startRect.minY + minNormH))
        }

        return CGRect(
            x: minX,
            y: minY,
            width: max(minNormW, maxX - minX),
            height: max(minNormH, maxY - minY)
        )
    }

    /// Losslessly crops `image` at native pixel resolution using a normalized `[0, 1] x [0, 1]` top-left rect.
    static func cropImageLossless(_ image: NSImage, normalizedTopLeftRect cropRect: CGRect) -> NSImage? {
        guard cropRect.width > 0, cropRect.height > 0,
              image.size.width > 0, image.size.height > 0 else {
            return nil
        }

        var proposed = NSRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else {
            return nil
        }

        let pw = CGFloat(cgImage.width)
        let ph = CGFloat(cgImage.height)
        let scaleX = max(1.0, pw / image.size.width)
        let scaleY = max(1.0, ph / image.size.height)

        let px = max(0, min(cgImage.width - 1, Int((cropRect.minX * pw).rounded())))
        let py = max(0, min(cgImage.height - 1, Int((cropRect.minY * ph).rounded())))
        let maxW = cgImage.width - px
        let maxH = cgImage.height - py
        let cropW = max(1, min(maxW, Int((cropRect.width * pw).rounded())))
        let cropH = max(1, min(maxH, Int((cropRect.height * ph).rounded())))

        let pixelRect = CGRect(x: px, y: py, width: cropW, height: cropH)
        guard let croppedCG = cgImage.cropping(to: pixelRect) else {
            return nil
        }

        let pointSize = NSSize(
            width: CGFloat(croppedCG.width) / scaleX,
            height: CGFloat(croppedCG.height) / scaleY
        )
        let rep = NSBitmapImageRep(cgImage: croppedCG)
        rep.size = pointSize
        let result = NSImage(size: pointSize)
        result.addRepresentation(rep)
        return result
    }

    /// Remaps normalized top-left annotation coordinates into the cropped coordinate space,
    /// pruning annotations that fall completely outside the crop rectangle.
    static func remapAnnotations(_ annotations: [PinAnnotation], toNormalizedCrop cropRect: CGRect) -> [PinAnnotation] {
        guard cropRect.width > 0.0001, cropRect.height > 0.0001 else { return [] }
        var remapped: [PinAnnotation] = []
        var droppedCounter = false

        for var item in annotations {
            let mappedPoints = item.points.map { pt in
                CGPoint(
                    x: (pt.x - cropRect.minX) / cropRect.width,
                    y: (pt.y - cropRect.minY) / cropRect.height
                )
            }
            guard !mappedPoints.isEmpty else { continue }
            let xs = mappedPoints.map(\.x)
            let ys = mappedPoints.map(\.y)
            let minX = xs.min() ?? 0
            let maxX = xs.max() ?? 0
            let minY = ys.min() ?? 0
            let maxY = ys.max() ?? 0
            let isOutside = maxX < -0.05 || minX > 1.05 || maxY < -0.05 || minY > 1.05
            if isOutside {
                if item.tool == .counter { droppedCounter = true }
                continue
            }
            item.points = mappedPoints
            remapped.append(item)
        }

        if droppedCounter {
            var counterIndex = 1
            for i in remapped.indices where remapped[i].tool == .counter {
                remapped[i].text = "\(counterIndex)"
                counterIndex += 1
            }
        }
        return remapped
    }

    @discardableResult
    func commitUniversalCrop() -> Bool {
        guard isUniversalCropActive else { return false }
        let cropRect = universalCropNormalizedRect

        // Full-frame crop is a no-op: simply exit crop mode without recording an empty undo entry.
        if cropRect.minX <= 0.001 && cropRect.minY <= 0.001 &&
           cropRect.width >= 0.998 && cropRect.height >= 0.998 {
            cancelUniversalCropMode()
            return false
        }

        guard let croppedImage = Self.cropImageLossless(baseImage, normalizedTopLeftRect: cropRect) else {
            cancelUniversalCropMode()
            return false
        }

        if isPerformingOCR { cancelActiveOCR() }
        if isOCROverlayActive { clearOCROverlay() }
        hostingPanel?.canvasView?.cancelActiveAnnotationDrag()
        recordUndoSnapshot()

        let oldDisplayRectOnScreen: NSRect? = hostingPanel.map { panel in
            NSRect(
                x: panel.frame.minX + Self.canvasMargin,
                y: panel.frame.minY + Self.canvasMargin,
                width: max(1, panel.frame.width - Self.canvasMargin * 2),
                height: max(1, panel.frame.height - Self.canvasMargin * 2)
            )
        }

        let remappedAnnotations = Self.remapAnnotations(annotations, toNormalizedCrop: cropRect)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        isUniversalCropActive = false
        universalCropNormalizedRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        baseImage = croppedImage
        baseSize = croppedImage.size
        cropScreenRect = nil
        selectedTextAnnotationID = nil
        annotations = remappedAnnotations
        pixelatedBaseImage = nil
        if annotations.contains(where: { $0.tool == .mosaic }) {
            regeneratePixelatedImage()
        }

        if let panel = hostingPanel, let oldImgRect = oldDisplayRectOnScreen {
            let newDispW = round(croppedImage.size.width * scale)
            let newDispH = round(croppedImage.size.height * scale)
            // Anchor the cropped window directly over the selected sub-region on screen
            let newMinX = round(oldImgRect.minX + cropRect.minX * oldImgRect.width)
            let newMaxY = round(oldImgRect.maxY - cropRect.minY * oldImgRect.height)
            let newImgRect = NSRect(x: newMinX, y: newMaxY - newDispH, width: newDispW, height: newDispH)
            panel.setFrame(Self.panelFrameForImageScreenRect(newImgRect), display: true, animate: false)
            if let cv = panel.canvasView {
                panel.invalidateCursorRects(for: cv)
                cv.needsDisplay = true
            }
            updateToolbarPanelPosition()
        }
        CATransaction.commit()
        return true
    }
}
