import AppKit
import SwiftUI

// MARK: - Scrolling Capture Guide Frame, Edge Resize Handles & Floating HUD

final class ScrollingCaptureEdgeHandleView: NSView {
    let edge: ScrollingVerticalEdge
    private let onDragBegan: (ScrollingVerticalEdge) -> Void
    private let onDragChanged: (ScrollingVerticalEdge, CGFloat) -> Void
    private let onDragEnded: (ScrollingVerticalEdge, CGFloat) -> Void
    private var isHovered = false
    private var isDragging = false
    private var dragStartMouseY: CGFloat = 0

    init(
        edge: ScrollingVerticalEdge,
        onDragBegan: @escaping (ScrollingVerticalEdge) -> Void,
        onDragChanged: @escaping (ScrollingVerticalEdge, CGFloat) -> Void,
        onDragEnded: @escaping (ScrollingVerticalEdge, CGFloat) -> Void
    ) {
        self.edge = edge
        self.onDragBegan = onDragBegan
        self.onDragChanged = onDragChanged
        self.onDragEnded = onDragEnded
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil && (isHovered || isDragging) {
            isHovered = false
            isDragging = false
            NSCursor.arrow.set()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeUpDown)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        NSCursor.resizeUpDown.set()
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        if !isDragging {
            NSCursor.arrow.set()
        }
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        isDragging = true
        dragStartMouseY = NSEvent.mouseLocation.y
        NSCursor.resizeUpDown.set()
        onDragBegan(edge)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let deltaY = NSEvent.mouseLocation.y - dragStartMouseY
        onDragChanged(edge, deltaY)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        let deltaY = NSEvent.mouseLocation.y - dragStartMouseY
        if !isHovered {
            NSCursor.arrow.set()
        }
        onDragEnded(edge, deltaY)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let pillWidth = min(bounds.width - 8, isHovered || isDragging ? 52 : 44)
        let pillHeight: CGFloat = (isHovered || isDragging) ? 10 : 8
        let pillRect = NSRect(
            x: (bounds.width - pillWidth) / 2,
            y: (bounds.height - pillHeight) / 2,
            width: pillWidth,
            height: pillHeight
        )
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillHeight / 2, yRadius: pillHeight / 2)
        let fillColor = (isDragging || isHovered)
            ? NSColor(red: 0.16, green: 0.68, blue: 1.0, alpha: 0.98)
            : NSColor(red: 0.16, green: 0.68, blue: 1.0, alpha: 0.88)
        fillColor.setFill()
        pillPath.fill()

        NSColor.white.withAlphaComponent(0.9).setStroke()
        pillPath.lineWidth = 1.0
        pillPath.stroke()

        // Inner white grip line for clear drag affordance
        let gripW = pillWidth * 0.45
        let gripRect = NSRect(
            x: pillRect.midX - gripW / 2,
            y: pillRect.midY - 0.75,
            width: gripW,
            height: 1.5
        )
        let gripPath = NSBezierPath(roundedRect: gripRect, xRadius: 0.75, yRadius: 0.75)
        NSColor.white.withAlphaComponent(0.95).setFill()
        gripPath.fill()
    }
}

struct ScrollingCaptureGuideFrameView: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .strokeBorder(
                Color(red: 0.16, green: 0.68, blue: 1.0),
                style: StrokeStyle(lineWidth: 2.2, dash: [7, 4])
            )
            .padding(2)
    }
}

struct ScrollingCaptureHUDView: View {
    @ObservedObject var controller: ScrollingCaptureSessionController
    let onDone: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            // Live stitched thumbnail strip
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black.opacity(0.32))
                Image(nsImage: controller.previewImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .padding(4)
            }
            .frame(width: 74, height: 146)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8)
            )

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color(red: 0.20, green: 0.86, blue: 0.48))
                        .frame(width: 8, height: 8)
                    Text(L10n.shortcutMenuScrollingCapture)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary)
                }

                Text(
                    L10n.scrollingCaptureHudStatus(
                        heightPoints: controller.pointHeight,
                        slicesCount: controller.slicesCount,
                        warning: controller.statusWarning
                    )
                )
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundColor(controller.statusWarning != nil ? .orange : .secondary)
                .fixedSize(horizontal: false, vertical: true)

                if !controller.canMonitorGlobalKeys && controller.statusWarning == nil {
                    Text(L10n.scrollingCapturePermissionHint)
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                } else if controller.statusWarning == nil {
                    Text(L10n.scrollingCaptureResizeHint)
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 4)

                HStack(spacing: 8) {
                    Button(action: onCancel) {
                        Text(L10n.scrollingCaptureCancelButton)
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color.primary.opacity(0.10))
                            )
                    }
                    .buttonStyle(.plain)

                    Button(action: onDone) {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 12, weight: .semibold))
                            Text(L10n.scrollingCaptureDoneButton)
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.accentColor)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(width: 368, height: 164)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.28), radius: 10, x: 0, y: 4)
        .padding(6)
    }
}
