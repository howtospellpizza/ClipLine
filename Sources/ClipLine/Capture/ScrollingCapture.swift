import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Scrolling Long Screenshot Stitcher (Deterministic Overlap Detection)

enum ScrollingStitchResult: Equatable {
    case unchanged
    case appended(addedPixels: Int, totalPixelHeight: Int)
    case skippedNoOverlap
    case replayBudgetExhausted
    case reachedMaxHeight
}

enum ScrollingDirectionHint: Equatable, Sendable {
    case unknown
    case downward
    case upward
}

enum ScrollingVerticalEdge: Equatable, Sendable {
    case bottom
    case top
}

struct ScrollingImageStitcher {
    let scaleFactor: CGFloat
    let maxTotalPixelHeight: Int
    private(set) var accumulatedCGImage: CGImage
    private(set) var frameCount: Int = 1
    private(set) var isViewportAtTop: Bool = true
    private(set) var isViewportAtBottom: Bool = true
    private var accumulatedRowSignatures: [RowSignature]
    private var lastEvaluatedFrameSignatures: [RowSignature]? = nil
    private var lastEvaluatedTerminalResult: ScrollingStitchResult? = nil
    private var lastEvaluatedDirectionHint: ScrollingDirectionHint = .unknown
    private var lastEvaluatedAllowTailOverride: Bool = true
    private var lastEvaluatedDirectionalPair: (
        rows: [RowSignature],
        downEval: DirectionalEvaluation,
        upEval: DirectionalEvaluation,
        hasDownCandidates: Bool,
        hasUpCandidates: Bool
    )? = nil
    private var stickyTopHeaderRowCount: Int? = nil
#if CLIPLINE_TEST
    var replayVerificationRowBudgetForTesting: Int? = nil
#endif

    // Trim top and bottom 8% when matching to ignore fixed sticky navbars / bottom status bars
    static let stickyHeaderTrimRatio: Double = 0.08
    static let stickyFooterTrimRatio: Double = 0.08
    // Ignore left and right 10% when computing row signatures so scrollbar thumb movement does not skew matching
    static let horizontalMarginTrimRatio: Double = 0.10

    init(initialFrame: CGImage, scaleFactor: CGFloat, maxTotalPixelHeight: Int = 24_000) {
        self.accumulatedCGImage = initialFrame
        self.scaleFactor = max(1.0, scaleFactor)
        self.maxTotalPixelHeight = max(initialFrame.height * 2, maxTotalPixelHeight)
        self.accumulatedRowSignatures = Self.extractRowSignatures(from: initialFrame)
    }

    var currentPointSize: NSSize {
        NSSize(
            width: CGFloat(accumulatedCGImage.width) / scaleFactor,
            height: CGFloat(accumulatedCGImage.height) / scaleFactor
        )
    }

    var currentNSImage: NSImage {
        let size = currentPointSize
        let rep = NSBitmapImageRep(cgImage: accumulatedCGImage)
        rep.size = size
        let img = NSImage(size: size)
        img.addRepresentation(rep)
        return img
    }

    mutating func appendFrame(
        _ nextFrame: CGImage,
        directionHint: ScrollingDirectionHint = .unknown,
        allowTailOverride: Bool = true
    ) -> ScrollingStitchResult {
        guard nextFrame.width == accumulatedCGImage.width,
              nextFrame.height >= 32,
              accumulatedCGImage.height >= 32 else {
            return .skippedNoOverlap
        }
        guard !Task.isCancelled else { return .skippedNoOverlap }
        if accumulatedCGImage.height >= maxTotalPixelHeight {
            return .reachedMaxHeight
        }

        let frameH = nextFrame.height
        let accH = accumulatedCGImage.height
        let compareH = min(frameH, accH)

        if accumulatedRowSignatures.count != accH {
            accumulatedRowSignatures = Self.extractRowSignatures(from: accumulatedCGImage)
        }
        guard !Task.isCancelled else { return .skippedNoOverlap }
        let nextRows = Self.extractRowSignatures(from: nextFrame)
        guard !Task.isCancelled,
              accumulatedRowSignatures.count == accH,
              nextRows.count == frameH else {
            return .skippedNoOverlap
        }

        let prevBottomOffset = accH - compareH
        let topMargin = max(2, min(compareH / 4, Int((Double(frameH) * Self.stickyHeaderTrimRatio).rounded())))
        let bottomMargin = max(2, min(compareH / 4, Int((Double(frameH) * Self.stickyFooterTrimRatio).rounded())))

        // 0. Fast cached short-circuit ONLY when the exact same signature frame, directionHint, AND tail-override policy are re-submitted
        if let lastRows = lastEvaluatedFrameSignatures,
           let lastResult = lastEvaluatedTerminalResult,
           (lastResult == .replayBudgetExhausted ||
            (lastEvaluatedDirectionHint == directionHint && lastEvaluatedAllowTailOverride == allowTailOverride)),
           Self.signaturesExactlyEqual(lastRows, nextRows) {
            return lastResult
        }

        let cachedSameFrame = lastEvaluatedDirectionalPair.map { Self.signaturesExactlyEqual($0.rows, nextRows) } ?? false

        if !cachedSameFrame {
            if Task.isCancelled { return .skippedNoOverlap }
            // 1. Fast check for zero scroll (identical interior content at the bottom of the accumulated strip, verified on every interior row)
            let interiorCompareLen = max(0, compareH - topMargin - bottomMargin)
            let zeroShiftError = Self.exactMeanAbsoluteDifference(
                accumulatedRows: accumulatedRowSignatures,
                accStart: prevBottomOffset + topMargin,
                nextRows: nextRows,
                nextStart: topMargin,
                length: interiorCompareLen,
                earlyAbortThreshold: 1.8
            )
            if Task.isCancelled { return .skippedNoOverlap }
            if zeroShiftError < 1.8 {
                isViewportAtBottom = true
                isViewportAtTop = (accH <= frameH)
                return cacheTerminalResult(
                    .unchanged,
                    directionHint: directionHint,
                    allowTailOverride: allowTailOverride,
                    for: nextRows
                )
            }
        }

        // 3. Search scroll shift `s` using mathematically sound lower-bound pruning:
        //    - Collect full downward and upward candidates once per distinct frame and cache both complete evaluations.
        //    - Any unambiguous match (`bestScore <= 11.5 && !isAmbiguous`) in the opposite direction is treated as a
        //      conflict in ALL modes (`.unknown`, `.downward`, `.upward`) so a stale wheel hint followed by a scrollbar/PageUp
        //      reversal never stitches on the wrong end; directional hints only disambiguate when the opposite direction's
        //      candidates are absent or internally ambiguous (e.g. multiple line-grid peaks).
        let minShift = max(2, Int(scaleFactor))
        let maxShift = max(minShift, Int(Double(compareH) * 0.90))
        let minOverlapRows = max(12, Int(Double(compareH) * 0.06))

        let downEval: DirectionalEvaluation
        let upEval: DirectionalEvaluation
        let hasDownCandidates: Bool
        let hasUpCandidates: Bool
        if let cachedPair = lastEvaluatedDirectionalPair,
           Self.signaturesExactlyEqual(cachedPair.rows, nextRows) {
            downEval = cachedPair.downEval
            upEval = cachedPair.upEval
            hasDownCandidates = cachedPair.hasDownCandidates
            hasUpCandidates = cachedPair.hasUpCandidates
        } else {
            let downCandidates = Self.collectDirectionalCandidates(
                accumulatedRows: accumulatedRowSignatures,
                nextRows: nextRows,
                isDownward: true,
                prevBottomOffset: prevBottomOffset,
                topMargin: topMargin,
                bottomMargin: bottomMargin,
                compareH: compareH,
                minShift: minShift,
                maxShift: maxShift,
                minOverlapRows: minOverlapRows
            )
            if Task.isCancelled { return .skippedNoOverlap }
            let upCandidates = Self.collectDirectionalCandidates(
                accumulatedRows: accumulatedRowSignatures,
                nextRows: nextRows,
                isDownward: false,
                prevBottomOffset: prevBottomOffset,
                topMargin: topMargin,
                bottomMargin: bottomMargin,
                compareH: compareH,
                minShift: minShift,
                maxShift: maxShift,
                minOverlapRows: minOverlapRows
            )
            if Task.isCancelled { return .skippedNoOverlap }
            downEval = Self.evaluateDirectionalMatch(
                candidates: downCandidates,
                rowsForPeriodicCheck: nextRows,
                minShift: minShift
            )
            if Task.isCancelled { return .skippedNoOverlap }
            upEval = Self.evaluateDirectionalMatch(
                candidates: upCandidates,
                rowsForPeriodicCheck: accumulatedRowSignatures,
                minShift: minShift
            )
            if Task.isCancelled { return .skippedNoOverlap }
            hasDownCandidates = !downCandidates.isEmpty
            hasUpCandidates = !upCandidates.isEmpty
            lastEvaluatedDirectionalPair = (
                rows: nextRows,
                downEval: downEval,
                upEval: upEval,
                hasDownCandidates: hasDownCandidates,
                hasUpCandidates: hasUpCandidates
            )
        }

        let downUnambiguous = downEval.bestShift != nil && downEval.bestScore <= 11.5 && !downEval.isAmbiguous
        let upUnambiguous = upEval.bestShift != nil && upEval.bestScore <= 11.5 && !upEval.isAmbiguous
        let downConsistent = downUnambiguous && Self.overlapHasConsistentRows(
            accumulatedRows: accumulatedRowSignatures,
            accStart: prevBottomOffset + topMargin + downEval.bestShift!,
            nextRows: nextRows,
            nextStart: topMargin,
            length: max(0, compareH - topMargin - bottomMargin - downEval.bestShift!),
            meanMAD: downEval.bestScore
        )
        let upConsistent = upUnambiguous && Self.overlapHasConsistentRows(
            accumulatedRows: accumulatedRowSignatures,
            accStart: topMargin,
            nextRows: nextRows,
            nextStart: topMargin + upEval.bestShift!,
            length: max(0, compareH - topMargin - bottomMargin - upEval.bestShift!),
            meanMAD: upEval.bestScore
        )
        // A tiny tail overlap (< 12% of compareH) with moderate error (MAD > 2.5) is easy to form
        // accidentally on sparse white-background text pages (e.g. two blank lines + one similar line)
        // and must not veto a much longer, near-exact overlap in the opposite direction.
        let downLen = downConsistent ? max(0, compareH - topMargin - bottomMargin - downEval.bestShift!) : 0
        let upLen = upConsistent ? max(0, compareH - topMargin - bottomMargin - upEval.bestShift!) : 0
        let upBlocksDown = upConsistent && !(
            allowTailOverride &&
            downConsistent &&
            downEval.bestScore <= 1.5 &&
            upEval.bestScore > 2.5 &&
            upLen * 3 <= downLen
        )
        let downBlocksUp = downConsistent && !(
            allowTailOverride &&
            upConsistent &&
            upEval.bestScore <= 1.5 &&
            downEval.bestScore > 2.5 &&
            downLen * 3 <= upLen
        )
        let downValid: Bool
        let upValid: Bool
        switch directionHint {
        case .unknown:
            let hasCrossDirectionConflict = hasDownCandidates && hasUpCandidates
            downValid = downConsistent && !hasCrossDirectionConflict
            upValid = upConsistent && !hasCrossDirectionConflict
        case .downward:
            downValid = downConsistent && !upBlocksDown
            upValid = false
        case .upward:
            downValid = false
            upValid = upConsistent && !downBlocksUp
        }

        // Exact replays beat repeated-edge matches; approximate replays must not hide a valid extension.
        let hasValidDirectionalScroll = downValid || upValid
        do {
            let verificationBudgetOverride: Int?
#if CLIPLINE_TEST
            verificationBudgetOverride = replayVerificationRowBudgetForTesting
#else
            verificationBudgetOverride = nil
#endif
            let replayResult = Self.isInteriorAlreadyCaptured(
                accumulatedRows: accumulatedRowSignatures,
                nextRows: nextRows,
                topMargin: topMargin,
                bottomMargin: bottomMargin,
                threshold: hasValidDirectionalScroll ? 0 : 6.0,
                maxVerificationRowsOverride: verificationBudgetOverride
            )
            switch replayResult {
            case .matched(let viewportTopInAcc):
                isViewportAtTop = (viewportTopInAcc <= 2)
                isViewportAtBottom = (viewportTopInAcc + frameH >= accH - 2)
                return cacheTerminalResult(
                    .unchanged,
                    directionHint: directionHint,
                    allowTailOverride: allowTailOverride,
                    for: nextRows
                )
            case .budgetExhausted:
                return cacheTerminalResult(
                    .replayBudgetExhausted,
                    directionHint: directionHint,
                    allowTailOverride: allowTailOverride,
                    for: nextRows
                )
            case .cancelled:
                return .skippedNoOverlap
            case .notMatched:
                break
            }
        }
        guard downValid || upValid else {
            // If no scroll shift matched, check whether the viewport is actually stationary with only a localized
            // dynamic change (e.g. hover highlight, toast, animated widget, or focus transition covering <= 18% of
            // interior rows) and no consistent directional scroll match; treat that as `.unchanged` instead of a
            // false "Scrolled too fast" (while still rejecting periodic scrolled frames).
            let interiorCompareLen = max(0, compareH - topMargin - bottomMargin)
            if !downConsistent && !upConsistent &&
                Self.isMostlyUnchangedAtZeroShift(
                    accumulatedRows: accumulatedRowSignatures,
                    accStart: prevBottomOffset + topMargin,
                    nextRows: nextRows,
                    nextStart: topMargin,
                    length: interiorCompareLen
                ) &&
                !Self.overlapHasPeriodicSelfMatch(
                    rows: accumulatedRowSignatures,
                    startY: prevBottomOffset + topMargin,
                    endY: prevBottomOffset + topMargin + interiorCompareLen,
                    minShift: minShift
                ) &&
                !Self.overlapHasPeriodicSelfMatch(
                    rows: nextRows,
                    startY: topMargin,
                    endY: topMargin + interiorCompareLen,
                    minShift: minShift
                ) {
                return cacheTerminalResult(
                    .unchanged,
                    directionHint: directionHint,
                    allowTailOverride: allowTailOverride,
                    for: nextRows
                )
            }
            return cacheTerminalResult(
                .skippedNoOverlap,
                directionHint: directionHint,
                allowTailOverride: allowTailOverride,
                for: nextRows
            )
        }

        let prependUpward = upValid && (!downValid || upEval.bestScore < downEval.bestScore)
        let shift = prependUpward ? upEval.bestShift! : downEval.bestShift!
        let availableNewHeight = min(shift, maxTotalPixelHeight - accH)
        guard availableNewHeight > 0 else {
            return cacheTerminalResult(
                .reachedMaxHeight,
                directionHint: directionHint,
                allowTailOverride: allowTailOverride,
                for: nextRows
            )
        }

        // Update tracked stationary top-header prefix length across frames:
        // Only rows in `0..<topMargin` that remain stationary (`rowMAD <= 4.0`) across EVERY accepted scroll frame
        // and do NOT match the shifted document row in `nextRows` can be part of a real sticky header.
        let currentFrameStickyPrefix = Self.stationaryStickyPrefixCount(
            accumulatedRows: accumulatedRowSignatures,
            nextRows: nextRows,
            topMargin: topMargin,
            shift: shift,
            isUpward: prependUpward
        )
        if let existingPrefix = stickyTopHeaderRowCount {
            stickyTopHeaderRowCount = min(existingPrefix, currentFrameStickyPrefix)
        } else {
            stickyTopHeaderRowCount = currentFrameStickyPrefix
        }
        let confirmedHeaderRows = stickyTopHeaderRowCount ?? 0

        if prependUpward {
            if availableNewHeight < shift && confirmedHeaderRows < 2 {
                // Without a confirmed stationary sticky header, taking `nextFrame[0..<topMargin]` plus a truncated document slice would skip rows.
                // Instead, take the contiguous slice immediately above `accumulated`'s row `topMargin`: `(shift - availableNewHeight)..<(shift + topMargin)`.
                let contiguousStart = shift - availableNewHeight
                let contiguousHeight = topMargin + availableNewHeight
                let keepStartInAcc = topMargin
                let keepHeightInAcc = accH - topMargin
                let newTotalH = contiguousHeight + keepHeightInAcc

                guard let topNewCG = nextFrame.cropping(
                    to: CGRect(x: 0, y: contiguousStart, width: nextFrame.width, height: contiguousHeight)
                ),
                      let bottomKeepCG = accumulatedCGImage.cropping(
                        to: CGRect(x: 0, y: keepStartInAcc, width: accumulatedCGImage.width, height: keepHeightInAcc)
                      ),
                      let combined = Self.verticallyCombine(top: topNewCG, bottom: bottomKeepCG, totalHeight: newTotalH) else {
                    return cacheTerminalResult(
                        .skippedNoOverlap,
                        directionHint: directionHint,
                        allowTailOverride: allowTailOverride,
                        for: nextRows
                    )
                }

                accumulatedCGImage = combined
                accumulatedRowSignatures.removeFirst(topMargin)
                accumulatedRowSignatures.insert(
                    contentsOf: nextRows[contiguousStart..<(contiguousStart + contiguousHeight)],
                    at: 0
                )
                isViewportAtTop = true
                isViewportAtBottom = (newTotalH <= frameH)
                frameCount += 1
                lastEvaluatedDirectionalPair = nil
                _ = cacheTerminalResult(
                    .unchanged,
                    directionHint: directionHint,
                    allowTailOverride: allowTailOverride,
                    for: nextRows
                )
                return .appended(addedPixels: availableNewHeight, totalPixelHeight: newTotalH)
            }

            // Seamless splice across the confirmed sticky-header boundary `headerCut`:
            // When `availableNewHeight < shift`, use `headerCut = confirmedHeaderRows` (e.g. 12 rows even when `topMargin == 13`)
            // so stationary header rows `0..<headerCut` stay at the top while document rows immediately below `headerCut` remain 100% contiguous!
            let headerCut = (availableNewHeight < shift) ? min(topMargin, max(2, confirmedHeaderRows)) : topMargin
            let docStartInNext = headerCut + shift - availableNewHeight
            let keepStartInAcc = headerCut
            let keepHeightInAcc = accH - headerCut
            let newTotalH = headerCut + availableNewHeight + keepHeightInAcc

            let topNewCG: CGImage?
            if docStartInNext == headerCut {
                topNewCG = nextFrame.cropping(
                    to: CGRect(x: 0, y: 0, width: nextFrame.width, height: headerCut + availableNewHeight)
                )
            } else if let headerCG = nextFrame.cropping(
                to: CGRect(x: 0, y: 0, width: nextFrame.width, height: headerCut)
            ),
                      let docSliceCG = nextFrame.cropping(
                        to: CGRect(x: 0, y: docStartInNext, width: nextFrame.width, height: availableNewHeight)
                      ) {
                topNewCG = Self.verticallyCombine(
                    top: headerCG,
                    bottom: docSliceCG,
                    totalHeight: headerCut + availableNewHeight
                )
            } else {
                topNewCG = nil
            }

            guard let validTopNewCG = topNewCG,
                  let bottomKeepCG = accumulatedCGImage.cropping(
                    to: CGRect(x: 0, y: keepStartInAcc, width: accumulatedCGImage.width, height: keepHeightInAcc)
                  ),
                  let combined = Self.verticallyCombine(top: validTopNewCG, bottom: bottomKeepCG, totalHeight: newTotalH) else {
                return cacheTerminalResult(
                    .skippedNoOverlap,
                    directionHint: directionHint,
                    allowTailOverride: allowTailOverride,
                    for: nextRows
                )
            }

            accumulatedCGImage = combined
            accumulatedRowSignatures.removeFirst(headerCut)
            var prependedSignatures: [RowSignature] = []
            prependedSignatures.reserveCapacity(headerCut + availableNewHeight)
            prependedSignatures.append(contentsOf: nextRows[0..<headerCut])
            prependedSignatures.append(contentsOf: nextRows[docStartInNext..<(docStartInNext + availableNewHeight)])
            accumulatedRowSignatures.insert(contentsOf: prependedSignatures, at: 0)
            isViewportAtTop = true
            isViewportAtBottom = (newTotalH <= frameH)
            frameCount += 1
            lastEvaluatedDirectionalPair = nil
            _ = cacheTerminalResult(
                .unchanged,
                directionHint: directionHint,
                allowTailOverride: allowTailOverride,
                for: nextRows
            )
            return .appended(addedPixels: availableNewHeight, totalPixelHeight: newTotalH)
        } else {
            // Seamless splice across the bottom sticky-footer boundary:
            // Replace the bottom `bottomMargin` rows of `accumulatedCGImage` and append `availableNewHeight + bottomMargin`
            // rows from `nextFrame` starting at `frameH - bottomMargin - shift`, so any sticky bottom bar stays only at the very bottom!
            let spliceCutInAcc = accH - bottomMargin
            let sliceStartInNext = frameH - bottomMargin - shift
            let sliceHeightInNext = availableNewHeight + bottomMargin
            let newTotalH = spliceCutInAcc + sliceHeightInNext

            guard let topKeepCG = accumulatedCGImage.cropping(
                to: CGRect(x: 0, y: 0, width: accumulatedCGImage.width, height: spliceCutInAcc)
            ),
                  let bottomNewCG = nextFrame.cropping(
                    to: CGRect(x: 0, y: sliceStartInNext, width: nextFrame.width, height: sliceHeightInNext)
                  ),
                  let combined = Self.verticallyCombine(top: topKeepCG, bottom: bottomNewCG, totalHeight: newTotalH) else {
                return cacheTerminalResult(
                    .skippedNoOverlap,
                    directionHint: directionHint,
                    allowTailOverride: allowTailOverride,
                    for: nextRows
                )
            }

            accumulatedCGImage = combined
            accumulatedRowSignatures.removeLast(bottomMargin)
            accumulatedRowSignatures.append(
                contentsOf: nextRows[sliceStartInNext..<(sliceStartInNext + sliceHeightInNext)]
            )
            isViewportAtBottom = true
            isViewportAtTop = (newTotalH <= frameH)
            frameCount += 1
            lastEvaluatedDirectionalPair = nil
            _ = cacheTerminalResult(
                .unchanged,
                directionHint: directionHint,
                allowTailOverride: allowTailOverride,
                for: nextRows
            )
            return .appended(addedPixels: availableNewHeight, totalPixelHeight: newTotalH)
        }
    }

    /// Crops `accumulatedCGImage` when the user shrinks a vertical edge inward, ONLY if the
    /// live post-shrink viewport is confirmed to be flush with that edge of the accumulated strip.
    @discardableResult
    mutating func shrinkVertically(
        edge: ScrollingVerticalEdge,
        shrunkFrame: CGImage,
        previousFramePixelHeight: Int
    ) -> Bool {
        let newH = shrunkFrame.height
        let oldH = previousFramePixelHeight
        let removedPixels = oldH - newH
        let accH = accumulatedCGImage.height
        guard shrunkFrame.width == accumulatedCGImage.width,
              newH >= 32,
              removedPixels > 0,
              accH >= oldH,
              accH - removedPixels >= 32 else {
            return false
        }
        guard !Task.isCancelled else { return false }

        if accumulatedRowSignatures.count != accH {
            accumulatedRowSignatures = Self.extractRowSignatures(from: accumulatedCGImage)
        }
        let shrunkRows = Self.extractRowSignatures(from: shrunkFrame)
        guard !Task.isCancelled,
              accumulatedRowSignatures.count == accH,
              shrunkRows.count == newH else {
            return false
        }

        let topMargin = max(2, min(newH / 4, Int((Double(newH) * Self.stickyHeaderTrimRatio).rounded())))
        let bottomMargin = max(2, min(newH / 4, Int((Double(newH) * Self.stickyFooterTrimRatio).rounded())))
        let interiorLen = max(0, newH - topMargin - bottomMargin)
        guard interiorLen > 0 else { return false }

        let expectedViewportTopInAcc: Int
        switch edge {
        case .bottom:
            // Prior viewport occupied `(accH - oldH)..<accH`; after shrinking bottom up by `removedPixels`,
            // the live shrunk frame occupies `(accH - oldH)..<(accH - removedPixels)`.
            expectedViewportTopInAcc = accH - oldH
        case .top:
            // Prior viewport occupied `0..<oldH`; after shrinking top down by `removedPixels`,
            // the live shrunk frame occupies `removedPixels..<oldH`.
            expectedViewportTopInAcc = removedPixels
        }

        let isFlushWithEdge = Self.matchedViewportOffsetNear(
            expectedTop: expectedViewportTopInAcc,
            accumulatedRows: accumulatedRowSignatures,
            viewportRows: shrunkRows,
            viewportStart: 0,
            topMargin: topMargin,
            interiorLen: interiorLen
        ) != nil
        guard isFlushWithEdge else { return false }

        let newAccH = accH - removedPixels
        switch edge {
        case .bottom:
            guard let cropped = accumulatedCGImage.cropping(
                to: CGRect(x: 0, y: 0, width: accumulatedCGImage.width, height: newAccH)
            ) else { return false }
            accumulatedCGImage = cropped
            accumulatedRowSignatures.removeLast(removedPixels)
            isViewportAtBottom = true
            isViewportAtTop = (newAccH <= newH)
        case .top:
            guard let cropped = accumulatedCGImage.cropping(
                to: CGRect(x: 0, y: removedPixels, width: accumulatedCGImage.width, height: newAccH)
            ) else { return false }
            accumulatedCGImage = cropped
            accumulatedRowSignatures.removeFirst(removedPixels)
            stickyTopHeaderRowCount = nil
            isViewportAtTop = true
            isViewportAtBottom = (newAccH <= newH)
        }

        lastEvaluatedDirectionalPair = nil
        _ = cacheTerminalResult(.unchanged, directionHint: .unknown, allowTailOverride: true, for: shrunkRows)
        return true
    }

    /// Seamlessly extends `accumulatedCGImage` downward (when expanding the bottom edge) or upward
    /// (when expanding the top edge) using an expanded live capture frame of identical pixel width.
    mutating func extendVertically(
        edge: ScrollingVerticalEdge,
        expandedFrame: CGImage,
        previousFramePixelHeight: Int
    ) -> ScrollingStitchResult {
        guard expandedFrame.width == accumulatedCGImage.width,
              previousFramePixelHeight >= 32,
              expandedFrame.height > previousFramePixelHeight,
              accumulatedCGImage.height >= 32 else {
            return .skippedNoOverlap
        }
        guard !Task.isCancelled else { return .skippedNoOverlap }
        if accumulatedCGImage.height >= maxTotalPixelHeight {
            return .reachedMaxHeight
        }

        let newH = expandedFrame.height
        let oldH = previousFramePixelHeight
        let addedPixels = newH - oldH

        // 1. Flush any un-stitched scroll movement inside the previous viewport before expanding.
        let oldViewportCropRect: CGRect
        switch edge {
        case .bottom:
            oldViewportCropRect = CGRect(x: 0, y: 0, width: expandedFrame.width, height: oldH)
        case .top:
            oldViewportCropRect = CGRect(x: 0, y: addedPixels, width: expandedFrame.width, height: oldH)
        }
        var preAppendedPixels = 0
        if let oldViewportCG = expandedFrame.cropping(to: oldViewportCropRect) {
            let preRes = appendFrame(oldViewportCG, directionHint: .unknown)
            switch preRes {
            case .appended(let added, _):
                preAppendedPixels = added
            case .reachedMaxHeight:
                return .reachedMaxHeight
            case .unchanged, .skippedNoOverlap, .replayBudgetExhausted:
                break
            }
        }
        guard !Task.isCancelled else { return .skippedNoOverlap }

        let accH = accumulatedCGImage.height
        if accumulatedRowSignatures.count != accH {
            accumulatedRowSignatures = Self.extractRowSignatures(from: accumulatedCGImage)
        }
        let expandedRows = Self.extractRowSignatures(from: expandedFrame)
        guard !Task.isCancelled,
              accumulatedRowSignatures.count == accH,
              expandedRows.count == newH else {
            return .skippedNoOverlap
        }

        let topMargin = max(2, min(oldH / 4, Int((Double(oldH) * Self.stickyHeaderTrimRatio).rounded())))
        let bottomMargin = max(2, min(oldH / 4, Int((Double(oldH) * Self.stickyFooterTrimRatio).rounded())))
        let interiorLen = max(0, oldH - topMargin - bottomMargin)

        // 2. Locate where the previous viewport (`oldH` rows) aligns within `accumulatedCGImage`.
        let oldViewportStartInExpanded = (edge == .bottom) ? 0 : addedPixels
        var matchedViewportTopInAcc: Int? = nil

        if interiorLen > 0, accH >= oldH {
            let fastCandidateTop = (edge == .bottom) ? (accH - oldH) : 0
            matchedViewportTopInAcc = Self.matchedViewportOffsetNear(
                expectedTop: fastCandidateTop,
                accumulatedRows: accumulatedRowSignatures,
                viewportRows: expandedRows,
                viewportStart: oldViewportStartInExpanded,
                topMargin: topMargin,
                interiorLen: interiorLen
            )
        }

        if matchedViewportTopInAcc == nil {
            let oldViewportRows = Array(expandedRows[oldViewportStartInExpanded..<(oldViewportStartInExpanded + oldH)])
            matchedViewportTopInAcc = Self.findViewportOffsetInAccumulated(
                accumulatedRows: accumulatedRowSignatures,
                viewportRows: oldViewportRows,
                topMargin: topMargin,
                bottomMargin: bottomMargin,
                threshold: 6.0
            )
        }

        guard let viewportTopInAcc = matchedViewportTopInAcc else {
            return preAppendedPixels > 0
                ? .appended(addedPixels: preAppendedPixels, totalPixelHeight: accH)
                : .skippedNoOverlap
        }

        switch edge {
        case .bottom:
            let neededNewPixels = (viewportTopInAcc + newH) - accH
            guard neededNewPixels > 0 else {
                lastEvaluatedDirectionalPair = nil
                _ = cacheTerminalResult(.unchanged, directionHint: .unknown, allowTailOverride: true, for: expandedRows)
                return preAppendedPixels > 0
                    ? .appended(addedPixels: preAppendedPixels, totalPixelHeight: accH)
                    : .unchanged
            }
            let availableNewHeight = min(neededNewPixels, maxTotalPixelHeight - accH)
            guard availableNewHeight > 0 else {
                return preAppendedPixels > 0
                    ? .appended(addedPixels: preAppendedPixels, totalPixelHeight: accH)
                    : .reachedMaxHeight
            }

            let spliceCutInAcc = accH - bottomMargin
            let sliceStartInExpanded = (accH - viewportTopInAcc) - bottomMargin
            let sliceHeightInExpanded = bottomMargin + availableNewHeight
            let newTotalH = spliceCutInAcc + sliceHeightInExpanded
            guard spliceCutInAcc >= 0,
                  sliceStartInExpanded >= 0,
                  sliceStartInExpanded + sliceHeightInExpanded <= newH,
                  let topKeepCG = accumulatedCGImage.cropping(
                    to: CGRect(x: 0, y: 0, width: accumulatedCGImage.width, height: spliceCutInAcc)
                  ),
                  let bottomNewCG = expandedFrame.cropping(
                    to: CGRect(x: 0, y: sliceStartInExpanded, width: expandedFrame.width, height: sliceHeightInExpanded)
                  ),
                  let combined = Self.verticallyCombine(top: topKeepCG, bottom: bottomNewCG, totalHeight: newTotalH) else {
                return preAppendedPixels > 0
                    ? .appended(addedPixels: preAppendedPixels, totalPixelHeight: accH)
                    : .skippedNoOverlap
            }

            accumulatedCGImage = combined
            accumulatedRowSignatures.removeLast(bottomMargin)
            accumulatedRowSignatures.append(
                contentsOf: expandedRows[sliceStartInExpanded..<(sliceStartInExpanded + sliceHeightInExpanded)]
            )
            isViewportAtBottom = true
            isViewportAtTop = (newTotalH <= newH)
            frameCount += 1
            lastEvaluatedDirectionalPair = nil
            _ = cacheTerminalResult(.unchanged, directionHint: .unknown, allowTailOverride: true, for: expandedRows)
            return .appended(addedPixels: preAppendedPixels + availableNewHeight, totalPixelHeight: newTotalH)

        case .top:
            let neededNewPixels = addedPixels - viewportTopInAcc
            guard neededNewPixels > 0 else {
                lastEvaluatedDirectionalPair = nil
                _ = cacheTerminalResult(.unchanged, directionHint: .unknown, allowTailOverride: true, for: expandedRows)
                return preAppendedPixels > 0
                    ? .appended(addedPixels: preAppendedPixels, totalPixelHeight: accH)
                    : .unchanged
            }
            let availableNewHeight = min(neededNewPixels, maxTotalPixelHeight - accH)
            guard availableNewHeight > 0 else {
                return preAppendedPixels > 0
                    ? .appended(addedPixels: preAppendedPixels, totalPixelHeight: accH)
                    : .reachedMaxHeight
            }

            let keepStartInAcc = topMargin
            let keepHeightInAcc = accH - topMargin
            let sliceStartInExpanded = neededNewPixels - availableNewHeight
            let sliceHeightInExpanded = availableNewHeight + topMargin
            let newTotalH = sliceHeightInExpanded + keepHeightInAcc
            guard keepHeightInAcc > 0,
                  sliceStartInExpanded >= 0,
                  sliceStartInExpanded + sliceHeightInExpanded <= newH,
                  let topNewCG = expandedFrame.cropping(
                    to: CGRect(x: 0, y: sliceStartInExpanded, width: expandedFrame.width, height: sliceHeightInExpanded)
                  ),
                  let bottomKeepCG = accumulatedCGImage.cropping(
                    to: CGRect(x: 0, y: keepStartInAcc, width: accumulatedCGImage.width, height: keepHeightInAcc)
                  ),
                  let combined = Self.verticallyCombine(top: topNewCG, bottom: bottomKeepCG, totalHeight: newTotalH) else {
                return preAppendedPixels > 0
                    ? .appended(addedPixels: preAppendedPixels, totalPixelHeight: accH)
                    : .skippedNoOverlap
            }

            accumulatedCGImage = combined
            accumulatedRowSignatures.removeFirst(topMargin)
            accumulatedRowSignatures.insert(
                contentsOf: expandedRows[sliceStartInExpanded..<(sliceStartInExpanded + sliceHeightInExpanded)],
                at: 0
            )
            stickyTopHeaderRowCount = nil
            isViewportAtTop = true
            isViewportAtBottom = (newTotalH <= newH)
            frameCount += 1
            lastEvaluatedDirectionalPair = nil
            _ = cacheTerminalResult(.unchanged, directionHint: .unknown, allowTailOverride: true, for: expandedRows)
            return .appended(addedPixels: preAppendedPixels + availableNewHeight, totalPixelHeight: newTotalH)
        }
    }

    /// Checks `expectedTop` and tiny ±1..2px ScreenCaptureKit subpixel rounding offsets,
    /// tolerating localized hover/focus UI changes via `isMostlyUnchangedAtZeroShift`.
    private static func matchedViewportOffsetNear(
        expectedTop: Int,
        accumulatedRows: [RowSignature],
        viewportRows: [RowSignature],
        viewportStart: Int,
        topMargin: Int,
        interiorLen: Int
    ) -> Int? {
        guard interiorLen > 0 else { return nil }
        var bestTop: Int? = nil
        var bestMAD: Double = .greatestFiniteMagnitude
        for delta in [0, -1, 1, -2, 2] {
            let candTop = expectedTop + delta
            let accStart = candTop + topMargin
            let nextStart = viewportStart + topMargin
            guard accStart >= 0,
                  accStart + interiorLen <= accumulatedRows.count,
                  nextStart >= 0,
                  nextStart + interiorLen <= viewportRows.count else {
                continue
            }
            let mad = exactMeanAbsoluteDifference(
                accumulatedRows: accumulatedRows,
                accStart: accStart,
                nextRows: viewportRows,
                nextStart: nextStart,
                length: interiorLen,
                earlyAbortThreshold: 6.0
            )
            if mad < 1.8 || (mad <= 6.0 && overlapHasConsistentRows(
                accumulatedRows: accumulatedRows,
                accStart: accStart,
                nextRows: viewportRows,
                nextStart: nextStart,
                length: interiorLen,
                meanMAD: mad
            )) {
                if mad < bestMAD {
                    bestMAD = mad
                    bestTop = candTop
                }
                if delta == 0 && mad < 1.8 {
                    return candTop
                }
            }
        }
        if let bestTop {
            return bestTop
        }
        // Fallback: allow localized UI changes (hover highlight removed when moving cursor to handle, focus ring, etc.)
        for delta in [0, -1, 1] {
            let candTop = expectedTop + delta
            let accStart = candTop + topMargin
            let nextStart = viewportStart + topMargin
            guard accStart >= 0,
                  accStart + interiorLen <= accumulatedRows.count,
                  nextStart >= 0,
                  nextStart + interiorLen <= viewportRows.count else {
                continue
            }
            if isMostlyUnchangedAtZeroShift(
                accumulatedRows: accumulatedRows,
                accStart: accStart,
                nextRows: viewportRows,
                nextStart: nextStart,
                length: interiorLen
            ) {
                return candTop
            }
        }
        return nil
    }

    /// Finds the best top-row offset `viewportTopInAcc` where `viewportRows` aligns inside `accumulatedRows`.
    private static func findViewportOffsetInAccumulated(
        accumulatedRows: [RowSignature],
        viewportRows: [RowSignature],
        topMargin: Int,
        bottomMargin: Int,
        threshold: Double
    ) -> Int? {
        let interiorLen = viewportRows.count - topMargin - bottomMargin
        guard interiorLen >= 12, accumulatedRows.count >= interiorLen + topMargin + bottomMargin else {
            return nil
        }
        let maxOffset = accumulatedRows.count - bottomMargin - interiorLen
        guard maxOffset >= topMargin else { return nil }

        let samplesPerRow = sampleColumns * 3
        let maxAllowedTotal = Int((threshold * Double(interiorLen * samplesPerRow)).rounded(.up))

        var accPrefixSum = [Int](repeating: 0, count: accumulatedRows.count + 1)
        for i in 0..<accumulatedRows.count {
            if (i & 0x3FF) == 0 && Task.isCancelled { return nil }
            accPrefixSum[i + 1] = accPrefixSum[i] + accumulatedRows[i].channelSum
        }
        var nextInteriorSum = 0
        for dy in 0..<interiorLen {
            if (dy & 0x3FF) == 0 && Task.isCancelled { return nil }
            nextInteriorSum += viewportRows[topMargin + dy].channelSum
        }

        let probeCount = min(interiorLen, 12)
        var probeOffsets: [Int] = []
        probeOffsets.reserveCapacity(probeCount)
        for i in 0..<probeCount {
            let dy = (i * (interiorLen - 1)) / max(1, probeCount - 1)
            if probeOffsets.last != dy {
                probeOffsets.append(dy)
            }
        }
        let d0 = probeOffsets[0]
        let dMid = probeOffsets[probeOffsets.count / 2]
        let dLast = probeOffsets[probeOffsets.count - 1]
        let t0 = viewportRows[topMargin + d0]
        let tMid = viewportRows[topMargin + dMid]
        let tLast = viewportRows[topMargin + dLast]

        var candidates: [(offset: Int, probeDiff: Int)] = []
        for offset in topMargin...maxOffset {
            if (offset & 0x3FF) == 0 && Task.isCancelled { return nil }
            let accWindowSum = accPrefixSum[offset + interiorLen] - accPrefixSum[offset]
            if abs(accWindowSum - nextInteriorSum) > maxAllowedTotal { continue }

            var probeDiff = rowL1Diff(accumulatedRows[offset + d0], t0)
                + rowL1Diff(accumulatedRows[offset + dMid], tMid)
                + rowL1Diff(accumulatedRows[offset + dLast], tLast)
            if probeDiff > maxAllowedTotal { continue }

            var exceeded = false
            for dy in probeOffsets where dy != d0 && dy != dMid && dy != dLast {
                probeDiff += rowL1Diff(accumulatedRows[offset + dy], viewportRows[topMargin + dy])
                if probeDiff > maxAllowedTotal {
                    exceeded = true
                    break
                }
            }
            if !exceeded {
                candidates.append((offset: offset, probeDiff: probeDiff))
            }
        }
        guard !candidates.isEmpty else { return nil }
        candidates.sort { $0.probeDiff < $1.probeDiff }

        for cand in candidates.prefix(64) {
            if Task.isCancelled { return nil }
            let mad = exactMeanAbsoluteDifference(
                accumulatedRows: accumulatedRows,
                accStart: cand.offset,
                nextRows: viewportRows,
                nextStart: topMargin,
                length: interiorLen,
                earlyAbortThreshold: threshold
            )
            if mad <= threshold && (mad < 1.8 || overlapHasConsistentRows(
                accumulatedRows: accumulatedRows,
                accStart: cand.offset,
                nextRows: viewportRows,
                nextStart: topMargin,
                length: interiorLen,
                meanMAD: mad
            )) {
                return cand.offset - topMargin
            }
        }
        return nil
    }

    private mutating func cacheTerminalResult(
        _ result: ScrollingStitchResult,
        directionHint: ScrollingDirectionHint,
        allowTailOverride: Bool,
        for rows: [RowSignature]
    ) -> ScrollingStitchResult {
        lastEvaluatedFrameSignatures = rows
        lastEvaluatedTerminalResult = result
        lastEvaluatedDirectionHint = directionHint
        lastEvaluatedAllowTailOverride = allowTailOverride
        return result
    }

    private static func signaturesExactlyEqual(_ lhs: [RowSignature], _ rhs: [RowSignature]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for i in 0..<lhs.count {
            if !lhs[i].hasIdenticalBytes(to: rhs[i]) {
                return false
            }
        }
        return true
    }

    private static func stationaryStickyPrefixCount(
        accumulatedRows: [RowSignature],
        nextRows: [RowSignature],
        topMargin: Int,
        shift: Int,
        isUpward: Bool
    ) -> Int {
        let limit = min(topMargin, min(accumulatedRows.count, nextRows.count))
        guard limit >= 2 else { return 0 }
        let samplesPerRow = sampleColumns * 3
        let maxStationaryRowDiff = 4 * samplesPerRow
        let minMovedRowDiff = 6 * samplesPerRow
        var count = 0
        for y in 0..<limit {
            let stationaryDiff = rowL1Diff(accumulatedRows[y], nextRows[y])
            guard stationaryDiff <= maxStationaryRowDiff else { break }
            // Verify row `y` did not simply scroll with the document content
            if isUpward, y + shift < nextRows.count {
                let movedDiff = rowL1Diff(accumulatedRows[y], nextRows[y + shift])
                if movedDiff <= minMovedRowDiff {
                    break
                }
            } else if !isUpward, y + shift < accumulatedRows.count {
                let movedDiff = rowL1Diff(accumulatedRows[y + shift], nextRows[y])
                if movedDiff <= minMovedRowDiff {
                    break
                }
            }
            count += 1
        }
        return count >= 2 ? count : 0
    }

    // MARK: - Horizontal Row Signature Sampling

    static let sampleColumns = 32

    struct RowSignature {
        var samples: [UInt8] // sampleColumns * 3 (R, G, B)
        var channelSum: Int // exact sum of all 96 RGB channels (0...24480)
        var rgbSums: (Int, Int, Int) // exact sums of R, G, and B channels across the 32 sampled columns
        var bandSums: (Int, Int, Int, Int) // exact sums of 4 horizontal column bands (24 channels each)
        var packedWords: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) // 96 bytes packed as 12 UInt64 words for fast exact equality checks

        @inline(__always)
        func hasIdenticalBytes(to other: RowSignature) -> Bool {
            packedWords.0 == other.packedWords.0
                && packedWords.1 == other.packedWords.1
                && packedWords.2 == other.packedWords.2
                && packedWords.3 == other.packedWords.3
                && packedWords.4 == other.packedWords.4
                && packedWords.5 == other.packedWords.5
                && packedWords.6 == other.packedWords.6
                && packedWords.7 == other.packedWords.7
                && packedWords.8 == other.packedWords.8
                && packedWords.9 == other.packedWords.9
                && packedWords.10 == other.packedWords.10
                && packedWords.11 == other.packedWords.11
        }
    }

    private struct DirectionalCandidate {
        let shift: Int
        let score: Double
        let overlapStart: Int
        let overlapEnd: Int
    }

    private struct DirectionalEvaluation {
        let bestShift: Int?
        let bestScore: Double
        let isAmbiguous: Bool
    }

    @inline(__always)
    private static func rowLowerBound(_ a: RowSignature, _ b: RowSignature) -> Int {
        if a.hasIdenticalBytes(to: b) {
            return 0
        }
        let bandLB = abs(a.bandSums.0 - b.bandSums.0)
            + abs(a.bandSums.1 - b.bandSums.1)
            + abs(a.bandSums.2 - b.bandSums.2)
            + abs(a.bandSums.3 - b.bandSums.3)
        let rgbLB = abs(a.rgbSums.0 - b.rgbSums.0)
            + abs(a.rgbSums.1 - b.rgbSums.1)
            + abs(a.rgbSums.2 - b.rgbSums.2)
        return max(bandLB, rgbLB)
    }

    @inline(__always)
    private static func rowL1Diff(_ a: RowSignature, _ b: RowSignature) -> Int {
        if a.hasIdenticalBytes(to: b) {
            return 0
        }
        var diff = 0
        a.samples.withUnsafeBufferPointer { bufA in
            b.samples.withUnsafeBufferPointer { bufB in
                let count = min(bufA.count, bufB.count)
                guard let baseA = bufA.baseAddress, let baseB = bufB.baseAddress else { return }
                var i = 0
                while i + 3 < count {
                    diff += abs(Int(baseA[i]) - Int(baseB[i]))
                        + abs(Int(baseA[i + 1]) - Int(baseB[i + 1]))
                        + abs(Int(baseA[i + 2]) - Int(baseB[i + 2]))
                        + abs(Int(baseA[i + 3]) - Int(baseB[i + 3]))
                    i += 4
                }
                while i < count {
                    diff += abs(Int(baseA[i]) - Int(baseB[i]))
                    i += 1
                }
            }
        }
        return diff
    }

    private static func collectDirectionalCandidates(
        accumulatedRows: [RowSignature],
        nextRows: [RowSignature],
        isDownward: Bool,
        prevBottomOffset: Int,
        topMargin: Int,
        bottomMargin: Int,
        compareH: Int,
        minShift: Int,
        maxShift: Int,
        minOverlapRows: Int
    ) -> [DirectionalCandidate] {
        guard minShift <= maxShift, !Task.isCancelled else { return [] }
        var candidates: [DirectionalCandidate] = []
        let detailSourceRows = isDownward ? nextRows : accumulatedRows
        var bestScoreSoFar = 11.5
        var firstBestCandidate: DirectionalCandidate? = nil
        var foundSameDirRivalToFirstBest = false

        let maxDetailY = min(detailSourceRows.count, compareH - bottomMargin)
        let samplesPerRow = sampleColumns * 3
        var adjacentRowDiffPrefix = [Int](repeating: 0, count: max(1, maxDetailY + 1))
        var nonUniformRowPrefix = [Int](repeating: 0, count: max(1, maxDetailY + 1))
        if maxDetailY > 1 {
            for y in 1..<maxDetailY {
                if (y & 0x7F) == 0 && Task.isCancelled { return [] }
                let row = detailSourceRows[y]
                adjacentRowDiffPrefix[y + 1] = adjacentRowDiffPrefix[y] + rowL1Diff(detailSourceRows[y - 1], row)
                let bandMin = min(min(row.bandSums.0, row.bandSums.1), min(row.bandSums.2, row.bandSums.3))
                let bandMax = max(max(row.bandSums.0, row.bandSums.1), max(row.bandSums.2, row.bandSums.3))
                let hasHorizontalStructure = (bandMax - bandMin) >= 96
                nonUniformRowPrefix[y + 1] = nonUniformRowPrefix[y] + (hasHorizontalStructure ? 1 : 0)
            }
        }

            for s in minShift...maxShift {
            if Task.isCancelled {
                return []
            }
            let overlapStart = topMargin
            let overlapEnd = compareH - bottomMargin - s
            let overlapLen = overlapEnd - overlapStart
            guard overlapLen >= minOverlapRows else { continue }
            let adjRows = max(1, overlapEnd - (overlapStart + 1))
            let adjDiffSum = adjacentRowDiffPrefix[overlapEnd] - adjacentRowDiffPrefix[min(overlapEnd, overlapStart + 1)]
            let nonUniformCount = nonUniformRowPrefix[overlapEnd] - nonUniformRowPrefix[overlapStart]
            let avgAdjacentRowMAD = Double(adjDiffSum) / Double(adjRows * samplesPerRow)
            guard avgAdjacentRowMAD >= 0.45 || nonUniformCount >= max(2, overlapLen / 20) else {
                continue
            }

            let accStart = isDownward ? (prevBottomOffset + overlapStart + s) : overlapStart
            let nextStart = isDownward ? overlapStart : (overlapStart + s)

            // Once we have BOTH a valid candidate AND a confirmed same-direction rival at >= 6px distance within
            // `max(1.8, firstBest.score + 1.5)` (which happens when `bestScoreSoFar <= 1.5`), any shift `s` that cannot
            // beat `bestScoreSoFar` has `firstBest` as a permanent rival and cannot change the ambiguity outcome!
            let neededThreshold: Double
            if candidates.isEmpty {
                neededThreshold = 11.5
            } else if foundSameDirRivalToFirstBest && bestScoreSoFar <= 1.5 {
                neededThreshold = max(0.0, bestScoreSoFar - 1e-6)
            } else {
                neededThreshold = min(11.5, max(1.8, bestScoreSoFar + 1.5))
            }

            let fullMad = exactMeanAbsoluteDifference(
                accumulatedRows: accumulatedRows,
                accStart: accStart,
                nextRows: nextRows,
                nextStart: nextStart,
                length: overlapLen,
                earlyAbortThreshold: neededThreshold
            )
            if fullMad <= 11.5 {
                let cand = DirectionalCandidate(
                    shift: s,
                    score: fullMad,
                    overlapStart: overlapStart,
                    overlapEnd: overlapEnd
                )
                candidates.append(cand)
                if let currentBest = firstBestCandidate {
                    if fullMad < currentBest.score {
                        let previousBest = currentBest
                        firstBestCandidate = cand
                        bestScoreSoFar = fullMad
                        let newRivalCap = max(1.8, fullMad + 1.5)
                        foundSameDirRivalToFirstBest = abs(previousBest.shift - cand.shift) >= 6 && previousBest.score <= newRivalCap
                    } else if !foundSameDirRivalToFirstBest {
                        let rivalCap = max(1.8, currentBest.score + 1.5)
                        if abs(cand.shift - currentBest.shift) >= 6 && fullMad <= rivalCap {
                            foundSameDirRivalToFirstBest = true
                        }
                    }
                } else {
                    firstBestCandidate = cand
                    bestScoreSoFar = fullMad
                }
            }
        }
        candidates.sort { $0.score < $1.score }
        return candidates
    }

    /// Treats a stationary frame with localized UI changes (such as a hover highlight, tooltip,
    /// focus-ring transition, or animated widget covering <= 18% of interior rows) as unchanged,
    /// while still rejecting genuinely scrolled or mostly-changed frames.
    private static func isMostlyUnchangedAtZeroShift(
        accumulatedRows: [RowSignature],
        accStart: Int,
        nextRows: [RowSignature],
        nextStart: Int,
        length: Int
    ) -> Bool {
        guard length >= 16 else { return false }
        let samplesPerRow = sampleColumns * 3
        let rowThreshold = 2 * samplesPerRow
        let maxChangedRows = max(1, (length * 18) / 100)
        var changedRows = 0
        var unchangedNonUniformRows = 0
        var changedNonUniformRows = 0
        for rowOffset in 0..<length {
            if (rowOffset & 0x7F) == 0 && Task.isCancelled { return false }
            let accRow = accumulatedRows[accStart + rowOffset]
            let nextRow = nextRows[nextStart + rowOffset]
            if rowL1Diff(accRow, nextRow) > rowThreshold {
                changedRows += 1
                if changedRows > maxChangedRows {
                    return false
                }
                let accBandMin = min(min(accRow.bandSums.0, accRow.bandSums.1), min(accRow.bandSums.2, accRow.bandSums.3))
                let accBandMax = max(max(accRow.bandSums.0, accRow.bandSums.1), max(accRow.bandSums.2, accRow.bandSums.3))
                let nextBandMin = min(min(nextRow.bandSums.0, nextRow.bandSums.1), min(nextRow.bandSums.2, nextRow.bandSums.3))
                let nextBandMax = max(max(nextRow.bandSums.0, nextRow.bandSums.1), max(nextRow.bandSums.2, nextRow.bandSums.3))
                if (accBandMax - accBandMin) >= 96 || (nextBandMax - nextBandMin) >= 96 {
                    changedNonUniformRows += 1
                }
            } else {
                let bandMin = min(min(nextRow.bandSums.0, nextRow.bandSums.1), min(nextRow.bandSums.2, nextRow.bandSums.3))
                let bandMax = max(max(nextRow.bandSums.0, nextRow.bandSums.1), max(nextRow.bandSums.2, nextRow.bandSums.3))
                if (bandMax - bandMin) >= 96 {
                    unchangedNonUniformRows += 1
                }
            }
        }
        // Require non-uniform horizontal structure in the unchanged rows AND enough unchanged rows overall,
        // and verify that non-uniform rows aren't mostly changed (which would indicate sparse text moved).
        guard unchangedNonUniformRows >= max(2, length / 25) else { return false }
        return changedNonUniformRows * 2 <= unchangedNonUniformRows &&
            changedRows * 2 <= unchangedNonUniformRows
    }

    /// Rejects spurious line-grid alignments on mostly-blank pages where whitespace rows average out
    /// the overall MAD, yet >10% of rows have completely different content (`row MAD > 15`).
    /// Genuine overlaps tolerate isolated transient spikes (blinking cursor / +40 spike) and
    /// moderate scanline noise (<= 22 when uniform across the band).
    private static func overlapHasConsistentRows(
        accumulatedRows: [RowSignature],
        accStart: Int,
        nextRows: [RowSignature],
        nextStart: Int,
        length: Int,
        meanMAD: Double
    ) -> Bool {
        guard length > 0 else { return false }
        if meanMAD <= 2.5 { return true }
        let samplesPerRow = sampleColumns * 3
        // Spurious text/code misalignments have concentrated mismatched rows (e.g. >10% of rows
        // with per-row MAD > 15 while whitespace averages the overall MAD down to ~3-7), whereas
        // genuine overlaps with blinking cursors, single-row spikes, or slightly taller sticky headers
        // affect <= 10% of rows, and uniform scanline noise has row MAD <= 22 across the band.
        let badRowLimit = max(1, length / 10)
        let badRowSampleLimit = (meanMAD >= 10.0 ? 22 : 15) * samplesPerRow
        var badRows = 0
        for rowOffset in 0..<length {
            if rowL1Diff(accumulatedRows[accStart + rowOffset], nextRows[nextStart + rowOffset]) > badRowSampleLimit {
                badRows += 1
                if badRows > badRowLimit {
                    return false
                }
            }
        }
        return true
    }

    private static func evaluateDirectionalMatch(
        candidates: [DirectionalCandidate],
        rowsForPeriodicCheck: [RowSignature],
        minShift: Int
    ) -> DirectionalEvaluation {
        guard let first = candidates.first else {
            return DirectionalEvaluation(bestShift: nil, bestScore: .greatestFiniteMagnitude, isAmbiguous: false)
        }
        // Note: because `candidates` is sorted ascending by `score`, if another candidate at >= 6px distance
        // already lies within `rivalThreshold` of `first`, or if `first` itself is periodic (making `first`
        // a rival to any higher-scoring non-periodic candidate >= 6px away), no unambiguous match can exist.
        let rivalThreshold = max(1.8, first.score + 1.5)
        let sameDirRival = candidates.contains { abs($0.shift - first.shift) >= 6 && $0.score <= rivalThreshold }
        if sameDirRival {
            return DirectionalEvaluation(bestShift: first.shift, bestScore: first.score, isAmbiguous: true)
        }
        if overlapHasPeriodicSelfMatch(
            rows: rowsForPeriodicCheck,
            startY: first.overlapStart,
            endY: first.overlapEnd,
            minShift: minShift
        ) {
            return DirectionalEvaluation(bestShift: nil, bestScore: .greatestFiniteMagnitude, isAmbiguous: true)
        }
        return DirectionalEvaluation(bestShift: first.shift, bestScore: first.score, isAmbiguous: false)
    }

    static func extractRowSignatures(from cgImage: CGImage) -> [RowSignature] {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return [] }

        // Render into a compact width=64, height=h RGB buffer for fast deterministic row comparison
        let targetW = 64
        let bytesPerRow = targetW * 4
        var buffer = [UInt8](repeating: 0, count: h * bytesPerRow)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &buffer,
            width: targetW,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return []
        }
        guard !Task.isCancelled else { return [] }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: h))
        guard !Task.isCancelled else { return [] }

        let xStart = max(0, Int((Double(targetW) * horizontalMarginTrimRatio).rounded()))
        let xEnd = min(targetW - 1, Int((Double(targetW) * (1.0 - horizontalMarginTrimRatio)).rounded()))
        let span = max(1, xEnd - xStart)

        var cols: [Int] = []
        cols.reserveCapacity(sampleColumns)
        for i in 0..<sampleColumns {
            let x = xStart + (i * span) / max(1, sampleColumns - 1)
            cols.append(min(targetW - 1, max(0, x)))
        }

        // Note: In CGContext raw data, row 0 in memory is the TOP row of the image (y = 0 in CGImage coordinates).
        var rows: [RowSignature] = []
        rows.reserveCapacity(h)
        let channelCount = sampleColumns * 3
        for row in 0..<h {
            if (row & 0x7F) == 0 && Task.isCancelled { return [] }
            let rowBase = row * bytesPerRow
            var rgb: [UInt8] = []
            rgb.reserveCapacity(channelCount)
            var sum = 0
            var rSum = 0
            var gSum = 0
            var bSum = 0
            var b0 = 0
            var b1 = 0
            var b2 = 0
            var b3 = 0
            for (colIdx, col) in cols.enumerated() {
                let px = rowBase + col * 4
                let r = buffer[px]
                let g = buffer[px + 1]
                let b = buffer[px + 2]
                rgb.append(r)
                rgb.append(g)
                rgb.append(b)
                let ri = Int(r)
                let gi = Int(g)
                let bi = Int(b)
                let pixelSum = ri + gi + bi
                sum += pixelSum
                rSum += ri
                gSum += gi
                bSum += bi
                switch colIdx >> 3 {
                case 0: b0 += pixelSum
                case 1: b1 += pixelSum
                case 2: b2 += pixelSum
                default: b3 += pixelSum
                }
            }
            let packed: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = rgb.withUnsafeBytes { raw in
                guard raw.count >= 96, let base = raw.baseAddress else {
                    return (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
                }
                return (
                    base.loadUnaligned(fromByteOffset: 0, as: UInt64.self),
                    base.loadUnaligned(fromByteOffset: 8, as: UInt64.self),
                    base.loadUnaligned(fromByteOffset: 16, as: UInt64.self),
                    base.loadUnaligned(fromByteOffset: 24, as: UInt64.self),
                    base.loadUnaligned(fromByteOffset: 32, as: UInt64.self),
                    base.loadUnaligned(fromByteOffset: 40, as: UInt64.self),
                    base.loadUnaligned(fromByteOffset: 48, as: UInt64.self),
                    base.loadUnaligned(fromByteOffset: 56, as: UInt64.self),
                    base.loadUnaligned(fromByteOffset: 64, as: UInt64.self),
                    base.loadUnaligned(fromByteOffset: 72, as: UInt64.self),
                    base.loadUnaligned(fromByteOffset: 80, as: UInt64.self),
                    base.loadUnaligned(fromByteOffset: 88, as: UInt64.self)
                )
            }
            rows.append(
                RowSignature(
                    samples: rgb,
                    channelSum: sum,
                    rgbSums: (rSum, gSum, bSum),
                    bandSums: (b0, b1, b2, b3),
                    packedWords: packed
                )
            )
        }
        return rows
    }

    private enum ReplayLookupResult {
        case matched(viewportTopInAcc: Int)
        case notMatched
        case budgetExhausted
        case cancelled
    }

    private static func isInteriorAlreadyCaptured(
        accumulatedRows: [RowSignature],
        nextRows: [RowSignature],
        topMargin: Int,
        bottomMargin: Int,
        threshold: Double,
        maxVerificationRowsOverride: Int?
    ) -> ReplayLookupResult {
        let interiorLen = nextRows.count - topMargin - bottomMargin
        guard interiorLen >= 12, accumulatedRows.count >= interiorLen + topMargin + bottomMargin else {
            return .notMatched
        }
        let maxOffset = accumulatedRows.count - bottomMargin - interiorLen
        guard maxOffset >= topMargin else { return .notMatched }

        let samplesPerRow = sampleColumns * 3
        let maxAllowedTotal = Int((threshold * Double(interiorLen * samplesPerRow)).rounded(.up))

        // Build 1D prefix sums of `channelSum` over `accumulatedRows` so any alignment offset whose
        // window lower bound exceeds `maxAllowedTotal` is eliminated in O(1) without missing any valid match:
        // `|sumA - sumB| <= L1(A, B)`.
        var accPrefixSum = [Int](repeating: 0, count: accumulatedRows.count + 1)
        for i in 0..<accumulatedRows.count {
            if (i & 0x3FF) == 0 && Task.isCancelled { return .cancelled }
            accPrefixSum[i + 1] = accPrefixSum[i] + accumulatedRows[i].channelSum
        }
        var nextInteriorSum = 0
        for dy in 0..<interiorLen {
            if (dy & 0x3FF) == 0 && Task.isCancelled { return .cancelled }
            nextInteriorSum += nextRows[topMargin + dy].channelSum
        }

        // Sample 12 evenly distributed probe rows across `0..<interiorLen`.
        // Reject when the exact probe L1 sum exceeds `maxAllowedTotal` (a strict mathematical lower bound since
        // every unsampled row has non-negative L1 difference), sort surviving offsets ascending by `probeDiff`
        // so genuine replays (`probeDiff ~= 0`) and same-probe decoys are verified first, and cap full-window
        // exact verification to the top 64 lowest-`probeDiff` candidates so large viewports (`maxAllowedTotal` >> 12-row max)
        // never run 20,000+ full-window scans on the main thread.
        let probeCount = min(interiorLen, 12)
        var probeOffsets: [Int] = []
        probeOffsets.reserveCapacity(probeCount)
        for i in 0..<probeCount {
            let dy = (i * (interiorLen - 1)) / max(1, probeCount - 1)
            if probeOffsets.last != dy {
                probeOffsets.append(dy)
            }
        }
        let d0 = probeOffsets[0]
        let dMid = probeOffsets[probeOffsets.count / 2]
        let dLast = probeOffsets[probeOffsets.count - 1]
        let t0 = nextRows[topMargin + d0]
        let tMid = nextRows[topMargin + dMid]
        let tLast = nextRows[topMargin + dLast]
        let maxThreeProbeAllowed = maxAllowedTotal
        let maxAllProbeAllowed = maxAllowedTotal

        var candidates: [(offset: Int, probeDiff: Int)] = []
        for offset in topMargin...maxOffset {
            if (offset & 0x3FF) == 0 && Task.isCancelled {
                return .cancelled
            }
            let accWindowSum = accPrefixSum[offset + interiorLen] - accPrefixSum[offset]
            let windowSumDiff = abs(accWindowSum - nextInteriorSum)
            if windowSumDiff > maxAllowedTotal {
                continue
            }

            let d0Diff = rowL1Diff(accumulatedRows[offset + d0], t0)
            let dMidDiff = rowL1Diff(accumulatedRows[offset + dMid], tMid)
            let dLastDiff = rowL1Diff(accumulatedRows[offset + dLast], tLast)
            let quickL1 = d0Diff + dMidDiff + dLastDiff
            if quickL1 > maxThreeProbeAllowed {
                continue
            }

            var probeDiff = quickL1
            var exceeded = false
            for dy in probeOffsets where dy != d0 && dy != dMid && dy != dLast {
                let rDiff = rowL1Diff(accumulatedRows[offset + dy], nextRows[topMargin + dy])
                probeDiff += rDiff
                if probeDiff > maxAllProbeAllowed {
                    exceeded = true
                    break
                }
            }
            if !exceeded {
                candidates.append((offset: offset, probeDiff: probeDiff))
            }
        }
        guard !candidates.isEmpty else { return .notMatched }
        candidates.sort { $0.probeDiff < $1.probeDiff }

        // Check candidates in ascending `probeDiff` order, capping total row comparisons (not candidate count)
        // so decoys that fail early only consume a few rows while genuine replays past 64+ decoys are still reached.
        // Scale the default budget with `max(interiorLen * 64, candidates.count * interiorLen, 262_144)` capped at 8_000_000
        // so normal long sparse/white-background text pages (even up to 24,000px strips) never falsely trip `.budgetExhausted`
        // during ordinary scrolling, while adversarial 20k-row full-window decoys stay bounded and fail closed.
        let defaultVerificationBudget = min(8_000_000, max(max(interiorLen * 64, candidates.count * interiorLen), 262_144))
        let maxVerificationRows = maxVerificationRowsOverride ?? defaultVerificationBudget
        var verifiedRows = 0
        for (idx, cand) in candidates.enumerated() {
            if Task.isCancelled {
                return .cancelled
            }
            if idx >= 64 && verifiedRows >= maxVerificationRows {
                return .budgetExhausted
            }
            let score = exactMeanAbsoluteDifferenceWithRowCount(
                accumulatedRows: accumulatedRows,
                accStart: cand.offset,
                nextRows: nextRows,
                nextStart: topMargin,
                length: interiorLen,
                earlyAbortThreshold: threshold
            )
            if Task.isCancelled {
                return .cancelled
            }
            verifiedRows += score.rowsChecked
            if score.mad <= threshold && overlapHasConsistentRows(
                accumulatedRows: accumulatedRows,
                accStart: cand.offset,
                nextRows: nextRows,
                nextStart: topMargin,
                length: interiorLen,
                meanMAD: score.mad
            ) {
                return .matched(viewportTopInAcc: cand.offset - topMargin)
            }
        }
        return .notMatched
    }

    private static func exactMeanAbsoluteDifference(
        accumulatedRows: [RowSignature],
        accStart: Int,
        nextRows: [RowSignature],
        nextStart: Int,
        length: Int,
        earlyAbortThreshold: Double
    ) -> Double {
        exactMeanAbsoluteDifferenceWithRowCount(
            accumulatedRows: accumulatedRows,
            accStart: accStart,
            nextRows: nextRows,
            nextStart: nextStart,
            length: length,
            earlyAbortThreshold: earlyAbortThreshold
        ).mad
    }

    // Exact 2-stage MAD with mathematical lower-bound pruning:
    // Stage 1 accumulates the row lower bound across all `length` rows (`rowLB <= exactL1`).
    // If `rowLB > maxAllowedTotal`, `exactL1` is guaranteed to exceed `maxAllowedTotal`, so we abort in ~6 integer ops/row!
    // Stage 2 checks a 16-row strided sample first (substituting `exact - lb` into `runningLowerBound` so it remains an
    // exact mathematical lower bound!) before scanning the remaining rows, aborting the instant `runningLowerBound > maxAllowedTotal`.
    private static func exactMeanAbsoluteDifferenceWithRowCount(
        accumulatedRows: [RowSignature],
        accStart: Int,
        nextRows: [RowSignature],
        nextStart: Int,
        length: Int,
        earlyAbortThreshold: Double
    ) -> (mad: Double, rowsChecked: Int) {
        guard length > 0 else { return (.greatestFiniteMagnitude, 0) }
        let samplesPerRow = sampleColumns * 3
        let maxAllowedTotal = Int((earlyAbortThreshold * Double(length * samplesPerRow)).rounded(.up))
        var rowsChecked = 0

        if length >= 16 {
            let a0 = 0
            let a1 = length / 3
            let a2 = (length * 2) / 3
            let a3 = length - 1
            rowsChecked += 4
            let probeLB = rowLowerBound(accumulatedRows[accStart + a0], nextRows[nextStart + a0])
                + rowLowerBound(accumulatedRows[accStart + a1], nextRows[nextStart + a1])
                + rowLowerBound(accumulatedRows[accStart + a2], nextRows[nextStart + a2])
                + rowLowerBound(accumulatedRows[accStart + a3], nextRows[nextStart + a3])
            if probeLB > maxAllowedTotal {
                return (.greatestFiniteMagnitude, rowsChecked)
            }
            if probeLB == 0 {
                // Balanced/constant row sums (`rowLowerBound == 0`): skip scanning `rowLowerBound` and accumulate
                // exact `rowL1Diff` directly in strided order, aborting only when `exactTotalDiff > maxAllowedTotal`
                // (a strict mathematical lower bound on the full-window MAD).
                var exactTotalDiff = rowL1Diff(accumulatedRows[accStart + a0], nextRows[nextStart + a0])
                if exactTotalDiff > maxAllowedTotal { return (.greatestFiniteMagnitude, rowsChecked) }
                exactTotalDiff += rowL1Diff(accumulatedRows[accStart + a1], nextRows[nextStart + a1])
                if exactTotalDiff > maxAllowedTotal { return (.greatestFiniteMagnitude, rowsChecked) }
                exactTotalDiff += rowL1Diff(accumulatedRows[accStart + a2], nextRows[nextStart + a2])
                if exactTotalDiff > maxAllowedTotal { return (.greatestFiniteMagnitude, rowsChecked) }
                exactTotalDiff += rowL1Diff(accumulatedRows[accStart + a3], nextRows[nextStart + a3])
                if exactTotalDiff > maxAllowedTotal { return (.greatestFiniteMagnitude, rowsChecked) }

                let stride = max(2, min(16, length / 16))
                for rem in 0..<stride {
                    if Task.isCancelled { return (.greatestFiniteMagnitude, rowsChecked) }
                    var sdy = rem
                    while sdy < length {
                        if sdy != a0 && sdy != a1 && sdy != a2 && sdy != a3 {
                            rowsChecked += 1
                            exactTotalDiff += rowL1Diff(accumulatedRows[accStart + sdy], nextRows[nextStart + sdy])
                            if exactTotalDiff > maxAllowedTotal {
                                return (.greatestFiniteMagnitude, rowsChecked)
                            }
                        }
                        sdy += stride
                    }
                }
                return (Double(exactTotalDiff) / Double(length * samplesPerRow), rowsChecked)
            }
        }

        var runningLowerBound = 0
        if length >= 64 {
            let lbStride = max(4, min(16, length / 16))
            var dy = 0
            while dy < length {
                rowsChecked += 1
                runningLowerBound += rowLowerBound(accumulatedRows[accStart + dy], nextRows[nextStart + dy])
                if runningLowerBound > maxAllowedTotal {
                    return (.greatestFiniteMagnitude, rowsChecked)
                }
                dy += lbStride
            }
            if runningLowerBound * lbStride * 4 >= maxAllowedTotal {
                for rem in 1..<lbStride {
                    if Task.isCancelled { return (.greatestFiniteMagnitude, rowsChecked) }
                    var rdy = rem
                    while rdy < length {
                        rowsChecked += 1
                        runningLowerBound += rowLowerBound(accumulatedRows[accStart + rdy], nextRows[nextStart + rdy])
                        if runningLowerBound > maxAllowedTotal {
                            return (.greatestFiniteMagnitude, rowsChecked)
                        }
                        rdy += lbStride
                    }
                }
            }
            var exactTotalDiff = 0
            let stride = max(2, min(16, length / 16))
            for rem in 0..<stride {
                if Task.isCancelled { return (.greatestFiniteMagnitude, rowsChecked) }
                var sdy = rem
                while sdy < length {
                    rowsChecked += 1
                    exactTotalDiff += rowL1Diff(accumulatedRows[accStart + sdy], nextRows[nextStart + sdy])
                    if exactTotalDiff > maxAllowedTotal {
                        return (.greatestFiniteMagnitude, rowsChecked)
                    }
                    sdy += stride
                }
            }
            return (Double(exactTotalDiff) / Double(length * samplesPerRow), rowsChecked)
        } else {
            for dy in 0..<length {
                rowsChecked += 1
                runningLowerBound += rowLowerBound(accumulatedRows[accStart + dy], nextRows[nextStart + dy])
                if runningLowerBound > maxAllowedTotal {
                    return (.greatestFiniteMagnitude, rowsChecked)
                }
            }
        }

        var exactTotalDiff = 0
        if length >= 32 {
            let stride = max(2, min(16, length / 16))
            for rem in 0..<stride {
                if Task.isCancelled { return (.greatestFiniteMagnitude, rowsChecked) }
                var dy = rem
                while dy < length {
                    rowsChecked += 1
                    let a = accumulatedRows[accStart + dy]
                    let b = nextRows[nextStart + dy]
                    let lb = rowLowerBound(a, b)
                    let exact = rowL1Diff(a, b)
                    exactTotalDiff += exact
                    runningLowerBound += (exact - lb)
                    if runningLowerBound > maxAllowedTotal {
                        return (.greatestFiniteMagnitude, rowsChecked)
                    }
                    dy += stride
                }
            }
        } else {
            for dy in 0..<length {
                rowsChecked += 1
                let a = accumulatedRows[accStart + dy]
                let b = nextRows[nextStart + dy]
                let lb = rowLowerBound(a, b)
                let exact = rowL1Diff(a, b)
                exactTotalDiff += exact
                runningLowerBound += (exact - lb)
                if runningLowerBound > maxAllowedTotal {
                    return (.greatestFiniteMagnitude, rowsChecked)
                }
            }
        }
        return (Double(exactTotalDiff) / Double(length * samplesPerRow), rowsChecked)
    }

    private static func overlapHasPeriodicSelfMatch(
        rows: [RowSignature],
        startY: Int,
        endY: Int,
        minShift: Int
    ) -> Bool {
        let len = endY - startY
        let minPeriod = max(4, minShift)
        let maxPeriod = len / 2
        guard maxPeriod >= minPeriod else { return false }
        for period in minPeriod...maxPeriod {
            if Task.isCancelled { return false }
            let subLen = len - period
            guard subLen >= 12 else { continue }
            if exactMeanAbsoluteDifference(
                accumulatedRows: rows,
                accStart: startY,
                nextRows: rows,
                nextStart: startY + period,
                length: subLen,
                earlyAbortThreshold: 2.0
            ) <= 2.0 {
                return true
            }
        }
        return false
    }

    private static func verticallyCombine(top: CGImage, bottom: CGImage, totalHeight: Int) -> CGImage? {
        let w = top.width
        guard w == bottom.width, totalHeight == top.height + bottom.height else { return nil }
        let colorSpace = top.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: totalHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        // CoreGraphics context has bottom-left origin:
        // `bottom` goes at y = 0..<bottom.height, `top` goes at y = bottom.height..<totalHeight
        ctx.draw(bottom, in: CGRect(x: 0, y: 0, width: w, height: bottom.height))
        ctx.draw(top, in: CGRect(x: 0, y: bottom.height, width: w, height: top.height))
        return ctx.makeImage()
    }
}

// MARK: - Live Scrolling Capture Session Controller (Click-Through Guide + Floating HUD)

@MainActor
final class ScrollingCaptureSessionController: ObservableObject {
    private struct ScrollDeltaSnapshot {
        let delta: CGFloat
        let latestEventDirection: ScrollingDirectionHint
        let generation: UInt64
        let accumulatorGeneration: UInt64
        let directionChangeGeneration: UInt64
    }

    private enum PendingVerticalResize {
        case expand(rect: NSRect, previousRect: NSRect, edge: ScrollingVerticalEdge)
        case shrink(rect: NSRect, edge: ScrollingVerticalEdge)
    }

    private(set) var selectedScreenRect: NSRect
    let fullScreenFrame: NSRect
    let scaleFactor: CGFloat
    private let initialFullScreenCGImage: CGImage
    private let clock: () -> CFAbsoluteTime
    private var stitcher: ScrollingImageStitcher
    private let captureRegionProvider: ((NSRect) -> CGImage?)?
    private let asyncCaptureRegionProvider: ((NSRect) async -> CGImage?)?
    private var onComplete: ((CaptureSelectionResult?) -> Void)?

    @Published private(set) var previewImage: NSImage
    @Published private(set) var pointHeight: Int
    @Published private(set) var slicesCount: Int = 1
    @Published private(set) var statusWarning: String? = nil
    @Published private(set) var canMonitorGlobalKeys: Bool = AXIsProcessTrusted()

    private(set) var borderPanel: NSPanel?
    private(set) var bottomHandlePanel: NSPanel?
    private(set) var topHandlePanel: NSPanel?
    private(set) var hudPanel: NSPanel?
    private var isResizingSelection = false
    private var resizeStartRect: NSRect?
    private var pendingVerticalResizes: [PendingVerticalResize] = []
    private var lastCapturedViewportPixelHeight: Int
    private var globalScrollMonitor: Any?
    private var localScrollMonitor: Any?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var captureTimer: Timer?
    private var pendingScrollCaptureWorkItem: DispatchWorkItem?
    private var pendingScrollCaptureToken: UInt64 = 0
    private var lastSampledAt: CFAbsoluteTime = 0
    private var accumulatedScrollDeltaSinceLastSample: CGFloat = 0
    private var lastScrollEventAt: CFAbsoluteTime = 0
    private var scrollEventGeneration: UInt64 = 0
    private var scrollDeltaAccumulatorGeneration: UInt64 = 0
    private var lastScrollEventDirection: ScrollingDirectionHint = .unknown
    private var directionChangeGeneration: UInt64 = 0
    private var lastSampleSkippedOverlap = false
    private var firstMissInput: (generation: UInt64, directionChangeGeneration: UInt64, direction: ScrollingDirectionHint)?
    private var sawUnchangedSample = false
    private var sawStationarySample = false
    private var isFinished = false
    private var isCompleting = false
    private var lastSampleFailed = false
    private var pendingSampleRequested = false
    private var pendingFinalFlushRequested = false
    private var captureTask: Task<Void, Never>?
    private var matchingTask: Task<(ScrollingImageStitcher, ScrollingStitchResult, Bool), Never>?
#if CLIPLINE_TEST
    var onMatchingStartedForTesting: (@Sendable (ScrollingDirectionHint) async -> Void)?
    var onMatchingFinishedForTesting: (@Sendable (Bool) async -> Void)?
#endif

    init(
        initialSelection: CaptureSelectionResult,
        initialCropCGImage: CGImage,
        captureRegionProvider: @escaping (NSRect) -> CGImage?,
        clock: @escaping () -> CFAbsoluteTime = { CFAbsoluteTimeGetCurrent() }
    ) {
        self.selectedScreenRect = initialSelection.selectedScreenRect
        self.fullScreenFrame = initialSelection.fullScreenFrame
        self.scaleFactor = initialSelection.scaleFactor
        self.initialFullScreenCGImage = initialSelection.fullScreenCGImage
        self.clock = clock
        let stitcher = ScrollingImageStitcher(initialFrame: initialCropCGImage, scaleFactor: initialSelection.scaleFactor)
        self.stitcher = stitcher
        self.captureRegionProvider = captureRegionProvider
        self.asyncCaptureRegionProvider = nil
        self.lastCapturedViewportPixelHeight = initialCropCGImage.height
        self.previewImage = stitcher.currentNSImage
        self.pointHeight = Int(stitcher.currentPointSize.height.rounded())
    }

    init(
        initialSelection: CaptureSelectionResult,
        initialCropCGImage: CGImage,
        asyncCaptureRegionProvider: @escaping (NSRect) async -> CGImage?,
        clock: @escaping () -> CFAbsoluteTime = { CFAbsoluteTimeGetCurrent() }
    ) {
        self.selectedScreenRect = initialSelection.selectedScreenRect
        self.fullScreenFrame = initialSelection.fullScreenFrame
        self.scaleFactor = initialSelection.scaleFactor
        self.initialFullScreenCGImage = initialSelection.fullScreenCGImage
        self.clock = clock
        let stitcher = ScrollingImageStitcher(initialFrame: initialCropCGImage, scaleFactor: initialSelection.scaleFactor)
        self.stitcher = stitcher
        self.captureRegionProvider = nil
        self.asyncCaptureRegionProvider = asyncCaptureRegionProvider
        self.lastCapturedViewportPixelHeight = initialCropCGImage.height
        self.previewImage = stitcher.currentNSImage
        self.pointHeight = Int(stitcher.currentPointSize.height.rounded())
    }

    var isActive: Bool {
        !isFinished
    }

    func start(onComplete: @escaping (CaptureSelectionResult?) -> Void) {
        self.onComplete = onComplete
        setupBorderPanel()
        setupEdgeHandlePanels()
        setupHUDPanel()
        installEventMonitors()
    }

    static func resizedRect(
        from startRect: NSRect,
        edge: ScrollingVerticalEdge,
        deltaY: CGFloat,
        within bounds: NSRect,
        minHeight: CGFloat = 60
    ) -> NSRect {
        let clampedMinHeight = max(32, min(minHeight, startRect.height))
        let roundedDeltaY = deltaY.rounded()
        var newMinY = startRect.minY
        var newMaxY = startRect.maxY
        switch edge {
        case .bottom:
            let proposedMinY = startRect.minY + roundedDeltaY
            newMinY = max(bounds.minY, min(proposedMinY, startRect.maxY - clampedMinHeight))
        case .top:
            let proposedMaxY = startRect.maxY + roundedDeltaY
            newMaxY = min(bounds.maxY, max(proposedMaxY, startRect.minY + clampedMinHeight))
        }
        return NSRect(
            x: startRect.minX,
            y: newMinY,
            width: startRect.width,
            height: max(clampedMinHeight, newMaxY - newMinY)
        )
    }

    func beginVerticalResize(edge: ScrollingVerticalEdge) {
        guard !isFinished, !isCompleting else { return }
        isResizingSelection = true
        resizeStartRect = selectedScreenRect
        pendingScrollCaptureToken &+= 1
        pendingScrollCaptureWorkItem?.cancel()
        pendingScrollCaptureWorkItem = nil
    }

    func updateVerticalResize(edge: ScrollingVerticalEdge, deltaY: CGFloat) {
        guard isResizingSelection, let startRect = resizeStartRect, !isFinished, !isCompleting else { return }
        let previewRect = Self.resizedRect(
            from: startRect,
            edge: edge,
            deltaY: deltaY,
            within: fullScreenFrame
        )
        updateBorderAndHandlePanels(for: previewRect)
    }

    @discardableResult
    func finishVerticalResize(edge: ScrollingVerticalEdge, deltaY: CGFloat) -> Task<Void, Never>? {
        guard isResizingSelection, let startRect = resizeStartRect else { return nil }
        isResizingSelection = false
        resizeStartRect = nil
        let targetRect = Self.resizedRect(
            from: startRect,
            edge: edge,
            deltaY: deltaY,
            within: fullScreenFrame
        )
        return applyVerticalResize(to: targetRect, edge: edge)
    }

    @discardableResult
    func applyVerticalResize(
        to requestedRect: NSRect,
        edge: ScrollingVerticalEdge
    ) -> Task<Void, Never>? {
        guard !isFinished, !isCompleting else { return captureTask }
        let deltaY: CGFloat = (edge == .bottom)
            ? (requestedRect.minY - selectedScreenRect.minY)
            : (requestedRect.maxY - selectedScreenRect.maxY)
        let targetRect = Self.resizedRect(
            from: selectedScreenRect,
            edge: edge,
            deltaY: deltaY,
            within: fullScreenFrame
        )
        updateBorderAndHandlePanels(for: targetRect)
        guard targetRect != selectedScreenRect else { return nil }

        let oldRect = selectedScreenRect
        let previousPixelHeight = lastCapturedViewportPixelHeight
        selectedScreenRect = targetRect
        pendingScrollCaptureToken &+= 1
        pendingScrollCaptureWorkItem?.cancel()
        pendingScrollCaptureWorkItem = nil

        if targetRect.height <= oldRect.height {
            if let captureRegionProvider {
                if let shrunkCG = captureRegionProvider(targetRect) {
                    lastCapturedViewportPixelHeight = shrunkCG.height
                    if stitcher.shrinkVertically(
                        edge: edge,
                        shrunkFrame: shrunkCG,
                        previousFramePixelHeight: previousPixelHeight
                    ) {
                        previewImage = stitcher.currentNSImage
                        pointHeight = Int(stitcher.currentPointSize.height.rounded())
                    }
                    updateEdgeHandleVisibility()
                }
                resetAccumulatedScrollDelta()
                lastSampleSkippedOverlap = false
                firstMissInput = nil
                statusWarning = nil
                return nil
            }
            if asyncCaptureRegionProvider != nil {
                pendingVerticalResizes.append(
                    .shrink(
                        rect: targetRect,
                        edge: edge
                    )
                )
                return scheduleSampleDrain()
            }
            resetAccumulatedScrollDelta()
            lastSampleSkippedOverlap = false
            firstMissInput = nil
            statusWarning = nil
            return nil
        }

        if let captureRegionProvider {
            processVerticalExpansion(
                captureRegionProvider(targetRect),
                targetRect: targetRect,
                previousRect: oldRect,
                edge: edge,
                previousFramePixelHeight: previousPixelHeight
            )
            return nil
        }

        pendingVerticalResizes.append(
            .expand(
                rect: targetRect,
                previousRect: oldRect,
                edge: edge
            )
        )
        return scheduleSampleDrain()
    }

    private func rollbackFailedVerticalExpansion(targetRect: NSRect, previousRect: NSRect) {
        guard pendingVerticalResizes.isEmpty, selectedScreenRect == targetRect else { return }
        selectedScreenRect = previousRect
        updateBorderAndHandlePanels(for: previousRect)
    }

    private func processVerticalExpansion(
        _ expandedCG: CGImage?,
        targetRect: NSRect,
        previousRect: NSRect,
        edge: ScrollingVerticalEdge,
        previousFramePixelHeight: Int
    ) {
        guard let expandedCG else {
            rollbackFailedVerticalExpansion(targetRect: targetRect, previousRect: previousRect)
            lastSampledAt = clock()
            lastSampleFailed = true
            statusWarning = L10n.scrollingCaptureCaptureFailedWarning
            return
        }
        lastSampleFailed = false
        let now = clock()
        let res = stitcher.extendVertically(
            edge: edge,
            expandedFrame: expandedCG,
            previousFramePixelHeight: previousFramePixelHeight
        )
        if res == .skippedNoOverlap {
            rollbackFailedVerticalExpansion(targetRect: targetRect, previousRect: previousRect)
        } else {
            lastCapturedViewportPixelHeight = expandedCG.height
        }
        resetAccumulatedScrollDelta()
        applyStitchResult(res, scrollDeltaSnapshot: nil, now: now)
    }

    static func directionHint(scrollingDeltaY: CGFloat) -> ScrollingDirectionHint {
        guard abs(scrollingDeltaY) > 0.01 else { return .unknown }
        // AppKit pre-applies the user's Natural/Traditional scrolling preference to `scrollingDeltaY`:
        // `scrollingDeltaY < 0` scrolls downward (revealing content below) and `scrollingDeltaY > 0` scrolls upward (revealing content above).
        return scrollingDeltaY < 0 ? .downward : .upward
    }

    func recordScrollEvent(
        scrollingDeltaY: CGFloat,
        screenLocation: NSPoint? = nil,
        timestamp: CFAbsoluteTime? = nil
    ) {
        if let loc = screenLocation, !selectedScreenRect.contains(loc) {
            return
        }
        guard scrollingDeltaY.isFinite, abs(scrollingDeltaY) > 0.01 else { return }
        let timestamp = timestamp ?? clock()
        let eventDirection = Self.directionHint(scrollingDeltaY: scrollingDeltaY)
        if lastScrollEventDirection != .unknown && lastScrollEventDirection != eventDirection {
            directionChangeGeneration &+= 1
        }
        if timestamp - lastScrollEventAt > 0.45 && !lastSampleSkippedOverlap {
            resetAccumulatedScrollDelta()
        }
        if abs(accumulatedScrollDeltaSinceLastSample) <= 0.01 {
            sawStationarySample = false
        }
        if accumulatedScrollDeltaSinceLastSample * scrollingDeltaY < 0 && sawStationarySample {
            resetAccumulatedScrollDelta()
        }
        sawUnchangedSample = false
        accumulatedScrollDeltaSinceLastSample += scrollingDeltaY
        lastScrollEventAt = timestamp
        lastScrollEventDirection = eventDirection
        scrollEventGeneration &+= 1
    }

    func peekPendingDirectionHint(now: CFAbsoluteTime? = nil) -> ScrollingDirectionHint {
        let now = now ?? clock()
        guard now - lastScrollEventAt <= 0.45 else {
            return .unknown
        }
        return Self.directionHint(scrollingDeltaY: accumulatedScrollDeltaSinceLastSample)
    }

    @discardableResult
    func sampleNextFrameIfChanged() -> Task<Void, Never>? {
        guard !isFinished, !isCompleting else { return captureTask }
        pendingScrollCaptureToken &+= 1
        pendingScrollCaptureWorkItem?.cancel()
        pendingScrollCaptureWorkItem = nil
        if let captureRegionProvider {
            processSample(captureRegionProvider(selectedScreenRect))
            return nil
        }
        pendingSampleRequested = true
        return scheduleSampleDrain()
    }

    private func processSample(_ nextCG: CGImage?) {
        guard let nextCG else {
            lastSampledAt = clock()
            lastSampleFailed = true
            statusWarning = L10n.scrollingCaptureCaptureFailedWarning
            return
        }
        lastSampleFailed = false
        let now = clock()
        if continuesAwayAfterMiss(generation: scrollEventGeneration, directionChangeGeneration: directionChangeGeneration, latestDirection: lastScrollEventDirection) {
            applyStitchResult(.skippedNoOverlap, scrollDeltaSnapshot: nil, now: now)
            return
        }
        let hint = peekPendingDirectionHint(now: now)
        let latestHint = latestEventDirectionHint(now: now)
        let (res, usedRecoveryFallback) = Self.stitchSample(
            &stitcher,
            nextCG: nextCG,
            primaryHint: hint,
            latestEventHint: (latestHint != hint) ? latestHint : nil,
            allowBidirectionalRecovery: lastSampleSkippedOverlap
        )
        applyStitchResult(
            res,
            usedRecoveryFallback: usedRecoveryFallback,
            scrollDeltaSnapshot: nil,
            now: now
        )
    }

    nonisolated private static func stitchSample(
        _ stitcher: inout ScrollingImageStitcher,
        nextCG: CGImage,
        primaryHint: ScrollingDirectionHint,
        latestEventHint: ScrollingDirectionHint?,
        allowBidirectionalRecovery: Bool
    ) -> (ScrollingStitchResult, Bool) {
        var res = stitcher.appendFrame(nextCG, directionHint: primaryHint)
        if res == .skippedNoOverlap && primaryHint != .unknown && !Task.isCancelled {
            // If a non-wheel scroll (scrollbar drag, Page Up/Down, or programmatic jump) occurred after a wheel event,
            // fall back safely to unhinted bidirectional matching before reporting overlap lost!
            res = stitcher.appendFrame(nextCG, directionHint: .unknown)
        }
        if res == .skippedNoOverlap,
           let latestEventHint,
           latestEventHint != primaryHint,
           !Task.isCancelled {
            res = stitcher.appendFrame(nextCG, directionHint: latestEventHint)
            if case .appended = res {
                return (res, true)
            }
        }
        if res == .skippedNoOverlap,
           allowBidirectionalRecovery,
           !Task.isCancelled {
            // After an overlap loss, if the user scrolls slowly back without a recent wheel hint
            // (`.unknown`), test `.downward` / `.upward` ONLY when the opposite direction has no
            // plausible consistent overlap (`!oppositeConsistent`). Do not use the tail-exception
            // (`upBlocksDown`/`downBlocksUp`) to manufacture a directional hint when BOTH ends
            // have consistent candidates, otherwise a noisy true-direction reconnect can stitch onto
            // the opposite end.
            for candidateHint in [ScrollingDirectionHint.downward, .upward] {
                guard candidateHint != primaryHint, candidateHint != latestEventHint else { continue }
                res = stitcher.appendFrame(nextCG, directionHint: candidateHint, allowTailOverride: false)
                if case .appended = res {
                    return (res, true)
                }
            }
        }
        return (res, false)
    }

    private func continuesAwayAfterMiss(generation: UInt64, directionChangeGeneration: UInt64, latestDirection: ScrollingDirectionHint) -> Bool {
        guard let firstMissInput, firstMissInput.direction != .unknown else { return false }
        // More input in the missed direction cannot restore overlap with the captured strip.
        return generation != firstMissInput.generation &&
            directionChangeGeneration == firstMissInput.directionChangeGeneration &&
            (latestDirection == .unknown || latestDirection == firstMissInput.direction)
    }

    private func latestEventDirectionHint(now: CFAbsoluteTime) -> ScrollingDirectionHint? {
        guard now - lastScrollEventAt <= 0.45, lastScrollEventDirection != .unknown else {
            return nil
        }
        return lastScrollEventDirection
    }

    private func directionHintForAsyncSample(_ snapshot: ScrollDeltaSnapshot, now: CFAbsoluteTime) -> ScrollingDirectionHint {
        guard now - lastScrollEventAt <= 0.45 else { return .unknown }
        let snapshotDirection = Self.directionHint(scrollingDeltaY: snapshot.delta)
        guard scrollEventGeneration != snapshot.generation else { return snapshotDirection }
        guard directionChangeGeneration == snapshot.directionChangeGeneration else { return .unknown }
        guard snapshotDirection != .unknown, snapshotDirection == lastScrollEventDirection else {
            return .unknown
        }
        return lastScrollEventDirection
    }

    private func recoveryFallbackDirectionHintForAsyncSample(
        _ snapshot: ScrollDeltaSnapshot,
        primaryHint: ScrollingDirectionHint,
        now: CFAbsoluteTime
    ) -> ScrollingDirectionHint? {
        guard now - lastScrollEventAt <= 0.45,
              snapshot.latestEventDirection != .unknown else {
            return nil
        }
        if scrollEventGeneration != snapshot.generation {
            guard directionChangeGeneration == snapshot.directionChangeGeneration,
                  snapshot.latestEventDirection == lastScrollEventDirection else {
                return nil
            }
        }
        guard snapshot.latestEventDirection != primaryHint else { return nil }
        return snapshot.latestEventDirection
    }

    private func resetAccumulatedScrollDelta() {
        accumulatedScrollDeltaSinceLastSample = 0
        scrollDeltaAccumulatorGeneration &+= 1
        lastScrollEventDirection = .unknown
        sawUnchangedSample = false
        sawStationarySample = false
    }

    private func consumeScrollDeltaSnapshot(_ snapshot: ScrollDeltaSnapshot?, now: CFAbsoluteTime) {
        guard let snapshot else {
            resetAccumulatedScrollDelta()
            return
        }
        if snapshot.accumulatorGeneration == scrollDeltaAccumulatorGeneration {
            accumulatedScrollDeltaSinceLastSample -= snapshot.delta
        }
        if now - lastScrollEventAt > 0.45 {
            resetAccumulatedScrollDelta()
        }
    }

    private func applyStitchResult(
        _ res: ScrollingStitchResult,
        usedRecoveryFallback: Bool = false,
        scrollDeltaSnapshot: ScrollDeltaSnapshot?,
        now: CFAbsoluteTime
    ) {
        if case .appended = res {
            firstMissInput = nil
            // Only consume accumulated wheel direction once a frame has actually been stitched (or expired > 0.45s)!
            // Preserving the wheel delta across `.unchanged` and transient intermediate `.skippedNoOverlap` samples
            // ensures the subsequent painted sample still receives the user's scroll direction hint.
            if usedRecoveryFallback &&
                (scrollDeltaSnapshot == nil || scrollDeltaSnapshot?.generation == scrollEventGeneration) {
                resetAccumulatedScrollDelta()
            } else {
                consumeScrollDeltaSnapshot(scrollDeltaSnapshot, now: now)
            }
            lastSampleSkippedOverlap = false
            sawUnchangedSample = false
            sawStationarySample = false
        } else if res == .unchanged {
            firstMissInput = nil
            // Keep the hint through one pre-paint frame; repeated unchanged samples indicate clamping or stale input.
            if sawUnchangedSample {
                resetAccumulatedScrollDelta()
            } else {
                sawUnchangedSample = true
            }
            sawStationarySample = true
            lastSampleSkippedOverlap = false
        } else if res == .skippedNoOverlap || res == .replayBudgetExhausted {
            // A missed jump remains unresolved until a frame is stitched or confirmed unchanged.
            if firstMissInput == nil {
                firstMissInput = (
                    generation: scrollDeltaSnapshot?.generation ?? scrollEventGeneration,
                    directionChangeGeneration: scrollDeltaSnapshot?.directionChangeGeneration ?? directionChangeGeneration,
                    direction: scrollDeltaSnapshot?.latestEventDirection ?? lastScrollEventDirection
                )
            }
            lastSampleSkippedOverlap = true
            sawUnchangedSample = false
            sawStationarySample = false
        } else if res == .reachedMaxHeight {
            resetAccumulatedScrollDelta()
            lastSampleSkippedOverlap = false
        }
        lastSampledAt = clock()
        switch res {
        case .appended:
            statusWarning = nil
            previewImage = stitcher.currentNSImage
            pointHeight = Int(stitcher.currentPointSize.height.rounded())
            slicesCount = stitcher.frameCount
        case .unchanged:
            statusWarning = nil
        case .skippedNoOverlap, .replayBudgetExhausted:
            statusWarning = L10n.scrollingCaptureOverlapLostWarning
        case .reachedMaxHeight:
            statusWarning = nil
            if !isCompleting {
                finishCapture()
            }
        }
        updateEdgeHandleVisibility()
    }

    @discardableResult
    func finishCapture() -> Task<Void, Never>? {
        guard !isFinished, !isCompleting else { return captureTask }
        isCompleting = true
        pendingScrollCaptureToken &+= 1
        pendingScrollCaptureWorkItem?.cancel()
        pendingScrollCaptureWorkItem = nil

        if let captureRegionProvider {
            pendingSampleRequested = false
            processSample(captureRegionProvider(selectedScreenRect))
            completeCapture()
            return nil
        }
        pendingSampleRequested = false
        pendingFinalFlushRequested = true
        return scheduleSampleDrain()
    }

    private func scheduleSampleDrain() -> Task<Void, Never>? {
        guard let asyncCaptureRegionProvider else { return nil }
        if let captureTask { return captureTask }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.drainSamples(using: asyncCaptureRegionProvider)
        }
        captureTask = task
        return task
    }

    private func drainSamples(using provider: (NSRect) async -> CGImage?) async {
        while !isFinished {
            if !pendingVerticalResizes.isEmpty {
                let resizeReq = pendingVerticalResizes.removeFirst()
                let previousFramePixelHeight = lastCapturedViewportPixelHeight
                switch resizeReq {
                case .shrink(let rect, let edge):
                    let shrunkCG = await provider(rect)
                    guard !isFinished, !Task.isCancelled else { break }
                    if let shrunkCG {
                        let stitcherSnapshot = stitcher
                        let worker = Task.detached(priority: .userInitiated) {
                            var copy = stitcherSnapshot
                            let didCrop = copy.shrinkVertically(
                                edge: edge,
                                shrunkFrame: shrunkCG,
                                previousFramePixelHeight: previousFramePixelHeight
                            )
                            return (copy, didCrop)
                        }
                        let (updatedStitcher, didCrop) = await withTaskCancellationHandler {
                            await worker.value
                        } onCancel: {
                            worker.cancel()
                        }
                        guard !isFinished, !Task.isCancelled else { break }
                        lastCapturedViewportPixelHeight = shrunkCG.height
                        if didCrop {
                            stitcher = updatedStitcher
                            previewImage = stitcher.currentNSImage
                            pointHeight = Int(stitcher.currentPointSize.height.rounded())
                        }
                        updateEdgeHandleVisibility()
                        lastSampleFailed = false
                        resetAccumulatedScrollDelta()
                        lastSampleSkippedOverlap = false
                        firstMissInput = nil
                        statusWarning = nil
                    } else {
                        processSample(nil)
                    }
                case .expand(let rect, let previousRect, let edge):
                    let expandedCG = await provider(rect)
                    guard !isFinished, !Task.isCancelled else { break }
                    if let expandedCG {
                        let stitcherSnapshot = stitcher
                        let worker = Task.detached(priority: .userInitiated) {
                            var copy = stitcherSnapshot
                            let r = copy.extendVertically(
                                edge: edge,
                                expandedFrame: expandedCG,
                                previousFramePixelHeight: previousFramePixelHeight
                            )
                            return (copy, r, false)
                        }
                        matchingTask = worker
                        let (updatedStitcher, res, _) = await worker.value
                        matchingTask = nil
                        guard !isFinished, !Task.isCancelled else { break }
                        lastSampleFailed = false
                        if res == .skippedNoOverlap {
                            rollbackFailedVerticalExpansion(targetRect: rect, previousRect: previousRect)
                        } else {
                            stitcher = updatedStitcher
                            lastCapturedViewportPixelHeight = expandedCG.height
                        }
                        resetAccumulatedScrollDelta()
                        applyStitchResult(res, scrollDeltaSnapshot: nil, now: clock())
                    } else {
                        rollbackFailedVerticalExpansion(targetRect: rect, previousRect: previousRect)
                        processSample(nil)
                    }
                }
                continue
            }

            let isFinalFlush = pendingFinalFlushRequested
            guard isFinalFlush || pendingSampleRequested else { break }
            pendingFinalFlushRequested = false
            pendingSampleRequested = false

            // If new input arrives while capture is awaiting, the returned frame may already reflect it.
            let scrollDeltaSnapshot = ScrollDeltaSnapshot(
                delta: accumulatedScrollDeltaSinceLastSample,
                latestEventDirection: lastScrollEventDirection,
                generation: scrollEventGeneration,
                accumulatorGeneration: scrollDeltaAccumulatorGeneration,
                directionChangeGeneration: directionChangeGeneration
            )
            let nextCG = await provider(selectedScreenRect)
            guard !isFinished, !Task.isCancelled else { break }
            if let nextCG {
                let now = clock()
                if continuesAwayAfterMiss(generation: scrollDeltaSnapshot.generation, directionChangeGeneration: scrollDeltaSnapshot.directionChangeGeneration, latestDirection: scrollDeltaSnapshot.latestEventDirection) {
                    lastSampleFailed = false
                    applyStitchResult(.skippedNoOverlap, scrollDeltaSnapshot: scrollDeltaSnapshot, now: now)
                    if isFinalFlush {
                        completeCapture()
                        break
                    }
                    continue
                }
                let hint = directionHintForAsyncSample(scrollDeltaSnapshot, now: now)
                let recoveryFallbackHint = recoveryFallbackDirectionHintForAsyncSample(
                    scrollDeltaSnapshot,
                    primaryHint: hint,
                    now: now
                )
                let wasRecoveringFromSkippedOverlap = lastSampleSkippedOverlap
                let stitcherSnapshot = stitcher
#if CLIPLINE_TEST
                let onMatchingStarted = onMatchingStartedForTesting
                let onMatchingFinished = onMatchingFinishedForTesting
#endif
                // Run exact row matching off the MainActor so large low-contrast frames never stall UI/Esc handling.
                let worker = Task.detached(priority: .userInitiated) {
#if CLIPLINE_TEST
                    await onMatchingStarted?(hint)
#endif
                    var copy = stitcherSnapshot
                    let (r, usedRecoveryFallback) = Self.stitchSample(
                        &copy,
                        nextCG: nextCG,
                        primaryHint: hint,
                        latestEventHint: recoveryFallbackHint,
                        allowBidirectionalRecovery: wasRecoveringFromSkippedOverlap
                    )
#if CLIPLINE_TEST
                    await onMatchingFinished?(Task.isCancelled && r == .skippedNoOverlap)
#endif
                    return (copy, r, usedRecoveryFallback)
                }
                matchingTask = worker
                let (updatedStitcher, res, usedRecoveryFallback) = await worker.value
                matchingTask = nil
                guard !isFinished, !Task.isCancelled else { break }
                lastSampleFailed = false
                if continuesAwayAfterMiss(generation: scrollEventGeneration, directionChangeGeneration: directionChangeGeneration, latestDirection: lastScrollEventDirection) {
                    applyStitchResult(.skippedNoOverlap, scrollDeltaSnapshot: scrollDeltaSnapshot, now: clock())
                    if isFinalFlush {
                        completeCapture()
                        break
                    }
                    continue
                }
                stitcher = updatedStitcher
                applyStitchResult(
                    res,
                    usedRecoveryFallback: usedRecoveryFallback,
                    scrollDeltaSnapshot: scrollDeltaSnapshot,
                    now: clock()
                )
            } else {
                processSample(nil)
            }

            if isFinalFlush {
                completeCapture()
                break
            }
            if pendingFinalFlushRequested { continue }
            if pendingSampleRequested {
                let delay = 0.09 - (clock() - lastSampledAt)
                if delay > 0 {
                    do {
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    } catch {
                        break
                    }
                }
            }
        }
        captureTask = nil
    }

    private func completeCapture() {
        guard !isFinished else { return }
        isFinished = true
        teardownMonitorsAndPanels()
        let cb = onComplete
        onComplete = nil
        if lastSampleFailed {
            cb?(nil)
            return
        }

        let finalImage = stitcher.currentNSImage
        let result = CaptureSelectionResult(
            fullScreenCGImage: initialFullScreenCGImage,
            fullScreenFrame: fullScreenFrame,
            scaleFactor: scaleFactor,
            selectedScreenRect: selectedScreenRect,
            croppedImage: finalImage,
            isScrollingCapture: true
        )
        cb?(result)
    }

    func cancelCapture() {
        guard !isFinished else { return }
        isFinished = true
        pendingSampleRequested = false
        pendingFinalFlushRequested = false
        pendingVerticalResizes.removeAll()
        isResizingSelection = false
        resizeStartRect = nil
        matchingTask?.cancel()
        matchingTask = nil
        captureTask?.cancel()
        captureTask = nil
        teardownMonitorsAndPanels()
        let cb = onComplete
        onComplete = nil
        cb?(nil)
    }

    private func setupBorderPanel() {
        let pad: CGFloat = 4
        let frame = selectedScreenRect.insetBy(dx: -pad, dy: -pad)
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .screenSaver
        panel.sharingType = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: ScrollingCaptureGuideFrameView())
        panel.orderFrontRegardless()
        borderPanel = panel
    }

    private func edgeHandleFrame(for rect: NSRect, edge: ScrollingVerticalEdge) -> NSRect {
        let handleW = min(72, max(36, (rect.width * 0.36).rounded()))
        let handleH: CGFloat = 18
        let x = round(rect.midX - handleW / 2)
        let rawY = (edge == .bottom) ? (rect.minY - handleH / 2) : (rect.maxY - handleH / 2)
        let clampedY = max(fullScreenFrame.minY, min(fullScreenFrame.maxY - handleH, round(rawY)))
        return NSRect(x: x, y: clampedY, width: handleW, height: handleH)
    }

    private func makeEdgeHandlePanel(edge: ScrollingVerticalEdge) -> NSPanel {
        let frame = edgeHandleFrame(for: selectedScreenRect, edge: edge)
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .screenSaver
        panel.sharingType = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let handleView = ScrollingCaptureEdgeHandleView(
            edge: edge,
            onDragBegan: { [weak self] edge in
                self?.beginVerticalResize(edge: edge)
            },
            onDragChanged: { [weak self] edge, deltaY in
                self?.updateVerticalResize(edge: edge, deltaY: deltaY)
            },
            onDragEnded: { [weak self] edge, deltaY in
                self?.finishVerticalResize(edge: edge, deltaY: deltaY)
            }
        )
        panel.contentView = handleView
        panel.orderFrontRegardless()
        return panel
    }

    private func setupEdgeHandlePanels() {
        bottomHandlePanel = makeEdgeHandlePanel(edge: .bottom)
        topHandlePanel = makeEdgeHandlePanel(edge: .top)
        updateEdgeHandleVisibility()
    }

    private func updateEdgeHandleVisibility() {
        guard !isFinished else { return }
        if stitcher.isViewportAtTop {
            topHandlePanel?.orderFrontRegardless()
        } else {
            topHandlePanel?.orderOut(nil)
        }
        if stitcher.isViewportAtBottom {
            bottomHandlePanel?.orderFrontRegardless()
        } else {
            bottomHandlePanel?.orderOut(nil)
        }
    }

    private func updateBorderAndHandlePanels(for rect: NSRect) {
        let pad: CGFloat = 4
        borderPanel?.setFrame(rect.insetBy(dx: -pad, dy: -pad), display: true, animate: false)
        bottomHandlePanel?.setFrame(edgeHandleFrame(for: rect, edge: .bottom), display: true, animate: false)
        topHandlePanel?.setFrame(edgeHandleFrame(for: rect, edge: .top), display: true, animate: false)
    }

    private func setupHUDPanel() {
        let hudWidth: CGFloat = 380
        let hudHeight: CGFloat = 176
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(selectedScreenRect) }) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        // Place HUD to the right of the selected region if space permits, else to the left, else below/above
        var x = selectedScreenRect.maxX + 14
        var y = selectedScreenRect.midY - hudHeight / 2
        if x + hudWidth > visible.maxX - 8 {
            x = selectedScreenRect.minX - hudWidth - 14
        }
        if x < visible.minX + 8 {
            x = max(visible.minX + 8, min(visible.maxX - hudWidth - 8, selectedScreenRect.midX - hudWidth / 2))
            y = selectedScreenRect.minY - hudHeight - 12
            if y < visible.minY + 8 {
                y = min(visible.maxY - hudHeight - 8, selectedScreenRect.maxY + 12)
            }
        }
        y = max(visible.minY + 8, min(visible.maxY - hudHeight - 8, y))

        let panel = NSPanel(
            contentRect: NSRect(x: round(x), y: round(y), width: hudWidth, height: hudHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .screenSaver
        panel.sharingType = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let rootView = ScrollingCaptureHUDView(
            controller: self,
            onDone: { [weak self] in self?.finishCapture() },
            onCancel: { [weak self] in self?.cancelCapture() }
        )
        panel.contentView = NSHostingView(rootView: rootView)
        panel.orderFrontRegardless()
        hudPanel = panel
    }

    private static func eventScreenLocation(_ event: NSEvent) -> NSPoint {
        if let win = event.window {
            return win.convertPoint(toScreen: event.locationInWindow)
        }
        return NSEvent.mouseLocation
    }

    private func handleScrollWheelEvent(_ event: NSEvent) {
        guard !isFinished, !isResizingSelection else { return }
        let loc = Self.eventScreenLocation(event)
        guard selectedScreenRect.contains(loc) else { return }
        let now = clock()
        recordScrollEvent(
            scrollingDeltaY: event.scrollingDeltaY,
            screenLocation: loc,
            timestamp: now
        )
        // Throttle rather than debounce-starving continuous 60/120Hz trackpad gestures:
        // sample immediately when >= 90ms has elapsed since the last sample finished, and coalesce trailing samples with a token.
        let elapsed = now - lastSampledAt
        if elapsed >= 0.09 {
            sampleNextFrameIfChanged()
            return
        }
        if pendingScrollCaptureWorkItem == nil {
            pendingScrollCaptureToken &+= 1
            let token = pendingScrollCaptureToken
            let delay = max(0.015, 0.09 - elapsed)
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, !self.isFinished, self.pendingScrollCaptureToken == token else { return }
                self.pendingScrollCaptureWorkItem = nil
                guard self.clock() - self.lastSampledAt >= 0.09 else { return }
                self.sampleNextFrameIfChanged()
            }
            pendingScrollCaptureWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func installEventMonitors() {
        globalScrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleScrollWheelEvent(event)
            }
        }
        localScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleScrollWheelEvent(event)
            }
            return event
        }

        // Periodic fallback poll (every 0.14s) catches continuous scrolling, inertial momentum, and scrollbar/PageDown movement smoothly
        captureTimer = Timer.scheduledTimer(withTimeInterval: 0.14, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self, !self.isFinished, !self.isResizingSelection else { return }
                guard self.clock() - self.lastSampledAt >= 0.09 else { return }
                self.sampleNextFrameIfChanged()
            }
        }

        let handleKey: (NSEvent) -> Bool = { [weak self] event in
            guard let self = self, !self.isFinished else { return false }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                .subtracting([.numericPad, .function])
            guard mods.isEmpty else { return false }
            if event.keyCode == 53 { // Esc
                self.cancelCapture()
                return true
            }
            if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
                self.finishCapture()
                return true
            }
            return false
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated {
                _ = handleKey(event)
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if handleKey(event) {
                return nil
            }
            return event
        }
    }

    private func teardownMonitorsAndPanels() {
        pendingScrollCaptureWorkItem?.cancel()
        pendingScrollCaptureWorkItem = nil
        captureTimer?.invalidate()
        captureTimer = nil
        if let globalScrollMonitor { NSEvent.removeMonitor(globalScrollMonitor) }
        if let localScrollMonitor { NSEvent.removeMonitor(localScrollMonitor) }
        if let globalKeyMonitor { NSEvent.removeMonitor(globalKeyMonitor) }
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor) }
        globalScrollMonitor = nil
        localScrollMonitor = nil
        globalKeyMonitor = nil
        localKeyMonitor = nil
        borderPanel?.orderOut(nil)
        bottomHandlePanel?.orderOut(nil)
        topHandlePanel?.orderOut(nil)
        hudPanel?.orderOut(nil)
        borderPanel = nil
        bottomHandlePanel = nil
        topHandlePanel = nil
        hudPanel = nil
    }
}
