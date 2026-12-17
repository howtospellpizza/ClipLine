import AppKit
import CoreGraphics
import Foundation

@MainActor
func runSuite3TranslateOCRAndLockTests(_ t: TestHarness, testPasteboard: NSPasteboard, testTempDirURL: URL) {
    let f = makeDefaultCaptureFixtures()
    let baseImg = f.baseImg
    let vm = f.makeViewModel()
    // Suite 3: URL Encoding, OCR Stale-Pasteboard Guard & Single-Instance Lock
    // -------------------------------------------------------------------------
    print("\n🔹 Suite 3: URL Encoding, OCR Pasteboard Guard & Single-Instance Lock")
    let trickyText = "Hello & World = 100% + #tag ?query; /path"
    let googleURL = PinSessionViewModel.buildGoogleTranslateURL(text: trickyText)
    t.check(googleURL != nil, "buildGoogleTranslateURL constructs valid URL for reserved characters")
    if let gURL = googleURL, let comps = URLComponents(url: gURL, resolvingAgainstBaseURL: false) {
        let textParam = comps.queryItems?.first(where: { $0.name == "text" })?.value
        t.check(
            textParam == trickyText,
            "URLComponents round-trips '&', '=', '+', '#', '?', ';' without parameter truncation",
            detail: "got \(String(describing: textParam))"
        )
    } else {
        t.check(false, "URLComponents parsed buildGoogleTranslateURL output")
    }

    let customURL = PinSessionViewModel.buildCustomTranslationURL(
        template: "https://example.com/translate?q={text}&from=ocr",
        text: "a&b=c+d#hash"
    )
    t.check(customURL != nil, "buildCustomTranslationURL constructs valid HTTPS URL")
    if let cURL = customURL, let comps = URLComponents(url: cURL, resolvingAgainstBaseURL: false) {
        let qVal = comps.queryItems?.first(where: { $0.name == "q" })?.value
        let fromVal = comps.queryItems?.first(where: { $0.name == "from" })?.value
        t.check(
            qVal == "a&b=c+d#hash" && fromVal == "ocr",
            "strictQueryValueAllowed prevents '&' or '#' in OCR text from injecting/truncating query items",
            detail: "q=\(String(describing: qVal)), from=\(String(describing: fromVal))"
        )
    } else {
        t.check(false, "URLComponents parsed buildCustomTranslationURL output")
    }

    let insecureHTTPURL = PinSessionViewModel.buildCustomTranslationURL(
        template: "http://example.com/translate?q={text}",
        text: "secret"
    )
    let fileSchemeURL = PinSessionViewModel.buildCustomTranslationURL(
        template: "file:///tmp/{text}",
        text: "secret"
    )
    let localhostHTTPURL = PinSessionViewModel.buildCustomTranslationURL(
        template: "http://127.0.0.1:8080/translate?q={text}",
        text: "hello"
    )
    t.check(
        insecureHTTPURL == nil && fileSchemeURL == nil && localhostHTTPURL != nil,
        "buildCustomTranslationURL rejects non-localhost HTTP and file:// schemes while allowing localhost HTTP and HTTPS"
    )

    // Verify per-host translation consent isolation (legacy global key only applies to translate.google.com, never custom hosts)
    let suiteName = "ClipLineConsentTests_\(UUID().uuidString)"
    if let testDefaults = UserDefaults(suiteName: suiteName) {
        defer { testDefaults.removePersistentDomain(forName: suiteName) }
        testDefaults.set(true, forKey: "ClipLineAllowWebTranslateFallback")
        t.check(
            PinSessionViewModel.hasStoredWebTranslateConsent(for: "translate.google.com", defaults: testDefaults) == true &&
            PinSessionViewModel.hasStoredWebTranslateConsent(for: "custom-api.example.com", defaults: testDefaults) == false,
            "Legacy global web-translate consent only applies to translate.google.com and does NOT bypass consent for custom hosts"
        )
        testDefaults.set(true, forKey: "ClipLineAllowWebTranslateFallback_custom-api.example.com")
        t.check(
            PinSessionViewModel.hasStoredWebTranslateConsent(for: "custom-api.example.com", defaults: testDefaults) == true &&
            PinSessionViewModel.hasStoredWebTranslateConsent(for: "other-host.example.com", defaults: testDefaults) == false,
            "Host-specific web-translate consent grants only the approved host"
        )
    }

    // Verify OCR stale pasteboard guard does NOT overwrite newer clipboard content
    testPasteboard.clearContents()
    testPasteboard.setString("INITIAL_CLIPBOARD", forType: .string)
    let snapshotCount = testPasteboard.changeCount
    testPasteboard.clearContents()
    testPasteboard.setString("NEWER_USER_COPY", forType: .string)
    vm.applyOCRResult("STALE_OCR_TEXT", andTranslate: false, expectedChangeCount: snapshotCount, pasteboard: testPasteboard)
    t.check(
        testPasteboard.string(forType: .string) == "NEWER_USER_COPY",
        "applyOCRResult skips clipboard write when pasteboard.changeCount changed during async OCR"
    )
    let matchingCount = testPasteboard.changeCount
    vm.applyOCRResult("FRESH_OCR_TEXT", andTranslate: false, expectedChangeCount: matchingCount, pasteboard: testPasteboard)
    t.check(
        testPasteboard.string(forType: .string) == "FRESH_OCR_TEXT",
        "applyOCRResult writes OCR text when pasteboard.changeCount matches"
    )

    // Verify closed session ignores late OCR completion and cancelActiveOCR cancels an in-flight OCR task
    let closedVM = PinSessionViewModel(image: baseImg)
    closedVM.runOCR(andTranslate: false)
    let didStartOCR = (closedVM.isPerformingOCR && closedVM.activeOCRTask != nil)
    closedVM.cancelActiveOCR()
    closedVM.isClosed = true
    let countBeforeClosedOCR = testPasteboard.changeCount
    closedVM.applyOCRResult("LATE_OCR_AFTER_ESC", andTranslate: false, expectedChangeCount: countBeforeClosedOCR, pasteboard: testPasteboard)
    t.check(
        didStartOCR &&
        closedVM.isPerformingOCR == false &&
        closedVM.activeOCRTask == nil &&
        testPasteboard.string(forType: .string) == "FRESH_OCR_TEXT",
        "runOCR starts async task, cancelActiveOCR cancels in-flight task, and closed session ignores late OCR result"
    )

    // Verify OCRTextBlock Vision bottom-left -> top-left normalized conversion, reading order, partial copy, and Esc exit
    let topRightVision = CGRect(x: 0.55, y: 0.80, width: 0.30, height: 0.10) // y=0.8..0.9 bottom-left -> y=0.1..0.2 top-left
    let topLeftVision = CGRect(x: 0.10, y: 0.80, width: 0.30, height: 0.10)
    let bottomVision = CGRect(x: 0.10, y: 0.10, width: 0.40, height: 0.10)   // y=0.1..0.2 bottom-left -> y=0.8..0.9 top-left
    let blkTopRight = OCRTextBlock.fromVisionBoundingBox(topRightVision, text: "World")
    let blkTopLeft = OCRTextBlock.fromVisionBoundingBox(topLeftVision, text: "Hello")
    let blkBottom = OCRTextBlock.fromVisionBoundingBox(bottomVision, text: "Line2")
    t.check(
        abs(blkTopLeft.normalizedRect.minY - 0.10) < 0.001 &&
        abs(blkBottom.normalizedRect.minY - 0.80) < 0.001,
        "OCRTextBlock converts Vision bottom-left boundingBox to ClipLine top-left normalized coordinates"
    )
    let orderedBlocks = PinSessionViewModel.readingOrderBlocks([blkBottom, blkTopRight, blkTopLeft])
    t.check(
        orderedBlocks.map(\.text) == ["Hello", "World", "Line2"],
        "PinSessionViewModel.readingOrderBlocks orders top-to-bottom, then left-to-right"
    )
    let overlayVM = PinSessionViewModel(image: baseImg)
    overlayVM.activeTool = .pen
    let overlayCount = testPasteboard.changeCount
    overlayVM.applyOCRResult(
        "Hello\nWorld\nLine2",
        blocks: [blkBottom, blkTopRight, blkTopLeft],
        andTranslate: false,
        expectedChangeCount: overlayCount,
        pasteboard: testPasteboard
    )
    t.check(
        overlayVM.isOCROverlayActive && overlayVM.activeTool == nil && overlayVM.ocrTextBlocks.count == 3,
        "applyOCRResult with blocks activates OCR overlay and clears active annotation tool"
    )
    overlayVM.selectedOCRBlockIDs = [blkBottom.id, blkTopLeft.id]
    let copiedSelection = overlayVM.copySelectedOCRBlocks(pasteboard: testPasteboard)
    t.check(
        copiedSelection && testPasteboard.string(forType: .string) == "Hello\nLine2",
        "copySelectedOCRBlocks writes only selected OCR blocks in reading order to pasteboard"
    )
    overlayVM.activeTool = .rect
    t.check(
        !overlayVM.isOCROverlayActive && overlayVM.ocrTextBlocks.isEmpty && overlayVM.selectedOCRBlockIDs.isEmpty,
        "Selecting an annotation tool automatically exits OCR overlay"
    )

    // Verify stale OCR result is discarded if contentRevision changed (e.g. mosaic added while OCR ran)
    let staleRevision = overlayVM.contentRevision
    overlayVM.annotations.append(
        PinAnnotation(tool: .mosaic, color: .black, lineWidth: 16, points: [CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.5, y: 0.5)])
    )
    let staleChangeCount = testPasteboard.changeCount
    overlayVM.applyOCRResult(
        "Secret Pre-Redaction Text",
        blocks: [blkTopLeft],
        andTranslate: false,
        expectedChangeCount: staleChangeCount,
        expectedContentRevision: staleRevision,
        pasteboard: testPasteboard
    )
    t.check(
        !overlayVM.isOCROverlayActive && testPasteboard.string(forType: .string) == "Hello\nLine2",
        "applyOCRResult discards stale OCR results when contentRevision changed during recognition"
    )

    // Verify staggered baselines sort deterministically (transitive row grouping) and subset selection preserves relative order
    let stagA = OCRTextBlock(id: UUID(), text: "A", normalizedRect: CGRect(x: 0.70, y: 0.08, width: 0.10, height: 0.04))
    let stagB = OCRTextBlock(id: UUID(), text: "B", normalizedRect: CGRect(x: 0.40, y: 0.095, width: 0.10, height: 0.04))
    let stagC = OCRTextBlock(id: UUID(), text: "C", normalizedRect: CGRect(x: 0.10, y: 0.11, width: 0.10, height: 0.04))
    let stagOrder1 = PinSessionViewModel.readingOrderBlocks([stagA, stagB, stagC]).map(\.text)
    let stagOrder2 = PinSessionViewModel.readingOrderBlocks([stagC, stagB, stagA]).map(\.text)
    t.check(
        stagOrder1 == stagOrder2 && stagOrder1 == ["B", "A", "C"],
        "PinSessionViewModel.readingOrderBlocks is deterministic across input permutations on staggered baselines"
    )
    let subsetVM = PinSessionViewModel(image: baseImg)
    subsetVM.applyOCRResult(
        "B\nA\nC",
        blocks: [stagA, stagB, stagC],
        andTranslate: false,
        expectedChangeCount: testPasteboard.changeCount,
        pasteboard: testPasteboard
    )
    subsetVM.selectedOCRBlockIDs = [stagB.id, stagC.id]
    t.check(
        subsetVM.selectedOCRText() == "B\nC",
        "selectedOCRText preserves full reading order when selecting a subset of staggered blocks"
    )

    // Verify character-level partial selection within a single block and across multiple blocks (forward & backward)
    let partialLine1 = OCRTextBlock(text: "Hello World", normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.6, height: 0.05))
    let partialLine2 = OCRTextBlock(text: "ClipLine OCR", normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.05))
    t.check(
        partialLine1.characterRects.count == partialLine1.text.count &&
        partialLine1.substring(for: 6..<11) == "World",
        "OCRTextBlock synthesizes uniform per-character rects and extracts exact character substrings"
    )
    let partialVM = PinSessionViewModel(image: baseImg)
    partialVM.applyOCRResult(
        "Hello World\nClipLine OCR",
        blocks: [partialLine1, partialLine2],
        andTranslate: false,
        expectedChangeCount: testPasteboard.changeCount,
        pasteboard: testPasteboard
    )
    // Single-line partial drag ("World")
    partialVM.selectedOCRCharRanges = PinSessionViewModel.characterRangesBetween(
        blocks: partialVM.ocrTextBlocks,
        start: (0, 6),
        end: (0, 10)
    )
    t.check(
        partialVM.selectedOCRText() == "World",
        "characterRangesBetween extracts single-line partial substring"
    )
    // Reverse cross-line drag from line 2 char 7 ('e') back to line 1 char 6 ('W') -> "World\nClipLine"
    partialVM.selectedOCRCharRanges = PinSessionViewModel.characterRangesBetween(
        blocks: partialVM.ocrTextBlocks,
        start: (1, 7),
        end: (0, 6)
    )
    t.check(
        partialVM.selectedOCRText() == "World\nClipLine",
        "characterRangesBetween handles reverse cross-line selection in reading order"
    )
    testPasteboard.clearContents()
    _ = partialVM.copySelectedOCRBlocks(pasteboard: testPasteboard)
    t.check(
        testPasteboard.string(forType: .string) == "World\nClipLine",
        "copySelectedOCRBlocks writes exact partial character selection to pasteboard"
    )

    // Verify disjoint additive selection preserves unselected gap and preserves leading/trailing spaces verbatim
    let gapBlock = OCRTextBlock(text: "Hello SECRET World", normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.05))
    let gapVM = PinSessionViewModel(image: baseImg)
    gapVM.applyOCRResult(
        gapBlock.text,
        blocks: [gapBlock],
        andTranslate: false,
        expectedChangeCount: testPasteboard.changeCount,
        pasteboard: testPasteboard
    )
    gapVM.selectedOCRCharRanges = PinSessionViewModel.mergeSelectionRanges(
        [gapBlock.id: [0..<5]],
        [gapBlock.id: [13..<18]]
    )
    t.check(
        gapVM.selectedOCRText() == "Hello World",
        "mergeSelectionRanges keeps disjoint intervals separate instead of bridging unselected middle text"
    )
    gapVM.selectedOCRCharRanges = [gapBlock.id: [5..<12]]
    t.check(
        gapVM.selectedOCRText() == " SECRET",
        "selectedOCRText preserves deliberately selected leading/trailing whitespace verbatim"
    )

    // Verify missing glyph box interpolation stays strictly between valid neighbor boxes
    let interpolated = OCRTextBlock.fillMissingCharacterRects(
        [
            CGRect(x: 0.10, y: 0.10, width: 0.10, height: 0.05),
            nil,
            CGRect(x: 0.30, y: 0.10, width: 0.15, height: 0.05)
        ],
        in: CGRect(x: 0.10, y: 0.10, width: 0.35, height: 0.05)
    )
    t.check(
        interpolated.count == 3 &&
        abs(interpolated[1].minX - 0.20) < 0.001 &&
        abs(interpolated[1].maxX - 0.30) < 0.001,
        "fillMissingCharacterRects interpolates missing glyph bounds cleanly between adjacent valid glyph boxes"
    )

    // Verify event-driven canvas drag: horizontal drag past short line stays on same row, and empty-space marquee returning to start clears selection
    let shortTop = OCRTextBlock(text: "ABCDE", normalizedRect: CGRect(x: 0.10, y: 0.20, width: 0.25, height: 0.10))
    let longBottom = OCRTextBlock(text: "0123456789ABCDEF", normalizedRect: CGRect(x: 0.10, y: 0.50, width: 0.80, height: 0.10))
    let canvasVM = PinSessionViewModel(image: baseImg)
    canvasVM.applyOCRResult(
        "ABCDE\n0123456789ABCDEF",
        blocks: [shortTop, longBottom],
        andTranslate: false,
        expectedChangeCount: testPasteboard.changeCount,
        pasteboard: testPasteboard
    )
    let ocrPanel = PinFloatingPanel(
        contentRect: NSRect(x: 100, y: 100, width: 232, height: 152),
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: false
    )
    let ocrCanvas = PinCanvasNSView(frame: NSRect(x: 0, y: 0, width: 232, height: 152), vm: canvasVM)
    ocrPanel.viewModel = canvasVM
    ocrPanel.canvasView = ocrCanvas
    ocrPanel.contentView = ocrCanvas
    canvasVM.hostingPanel = ocrPanel
    let ocrImgRect = ocrCanvas.imageRectInView
    func makeCanvasMouse(_ type: NSEvent.EventType, viewPoint: NSPoint) -> NSEvent {
        let winPt = ocrCanvas.convert(viewPoint, to: nil)
        return NSEvent.mouseEvent(
            with: type,
            location: winPt,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: ocrPanel.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        )!
    }
    // Drag horizontally from 'B' on shortTop (x=0.175, y=0.25) far right into empty space at x=0.85, y=0.25 -> should stay on shortTop ("BCDE"), not jump to longBottom
    let topMidY = ocrImgRect.maxY - 0.25 * ocrImgRect.height
    let startB = NSPoint(x: ocrImgRect.minX + 0.175 * ocrImgRect.width, y: topMidY)
    let farRightSameRow = NSPoint(x: ocrImgRect.minX + 0.85 * ocrImgRect.width, y: topMidY)
    ocrCanvas.mouseDown(with: makeCanvasMouse(.leftMouseDown, viewPoint: startB))
    ocrCanvas.mouseDragged(with: makeCanvasMouse(.leftMouseDragged, viewPoint: farRightSameRow))
    ocrCanvas.mouseUp(with: makeCanvasMouse(.leftMouseUp, viewPoint: farRightSameRow))
    t.check(
        canvasVM.selectedOCRText() == "BCDE",
        "Horizontal OCR drag into empty space stays on the pointer's row instead of jumping to a longer lower block"
    )
    // Empty-space marquee drag across text then back to origin restores empty base selection
    let emptyOrigin = NSPoint(x: ocrImgRect.minX + 0.02 * ocrImgRect.width, y: ocrImgRect.maxY - 0.05 * ocrImgRect.height)
    let overTop = NSPoint(x: ocrImgRect.minX + 0.30 * ocrImgRect.width, y: topMidY)
    ocrCanvas.mouseDown(with: makeCanvasMouse(.leftMouseDown, viewPoint: emptyOrigin))
    ocrCanvas.mouseDragged(with: makeCanvasMouse(.leftMouseDragged, viewPoint: overTop))
    ocrCanvas.mouseDragged(with: makeCanvasMouse(.leftMouseDragged, viewPoint: emptyOrigin))
    ocrCanvas.mouseUp(with: makeCanvasMouse(.leftMouseUp, viewPoint: emptyOrigin))
    t.check(
        canvasVM.selectedOCRCharRanges.isEmpty,
        "Empty-space OCR marquee returning within 4pt of start clears transient selection"
    )
    ocrPanel.close()

    // Verify single-axis OCR marquee still produces non-zero rect for intersection testing
    let horizontalMarquee = PinCanvasNSView.marqueeRect(from: NSPoint(x: 10, y: 50), to: NSPoint(x: 120, y: 50))
    let verticalMarquee = PinCanvasNSView.marqueeRect(from: NSPoint(x: 50, y: 10), to: NSPoint(x: 50, y: 120))
    t.check(
        horizontalMarquee != nil && (horizontalMarquee?.height ?? 0) >= 2.0 &&
        verticalMarquee != nil && (verticalMarquee?.width ?? 0) >= 2.0,
        "PinCanvasNSView.marqueeRect preserves non-zero thickness on horizontal/vertical drags"
    )

    // Verify OCR/QR scan is blocked during an active annotation drag and stale generation completion cannot clear a newer task
    let dragGuardVM = PinSessionViewModel(image: baseImg)
    dragGuardVM.activeTool = .mosaic
    dragGuardVM.currentDragPoints = [CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.4, y: 0.4)]
    dragGuardVM.runOCR()
    dragGuardVM.runQRCodeScan()
    t.check(
        !dragGuardVM.isPerformingOCR && dragGuardVM.activeOCRTask == nil,
        "runOCR and runQRCodeScan refuse to start while an annotation drag is active"
    )
    dragGuardVM.currentDragPoints = []
    dragGuardVM.runOCR()
    let gen1 = dragGuardVM.activeOCRGeneration
    dragGuardVM.cancelActiveOCR()
    dragGuardVM.runQRCodeScan()
    let gen2 = dragGuardVM.activeOCRGeneration
    let staleAccepted = dragGuardVM.finishOCRTaskIfCurrent(generation: gen1)
    t.check(
        gen2 > gen1 && !staleAccepted && dragGuardVM.isPerformingOCR && dragGuardVM.activeOCRTask != nil,
        "Stale OCR/barcode completion for an older generation cannot clear a newer active task"
    )
    dragGuardVM.cancelActiveOCR()

    // Verify status bar icon switches between template icon (granted) and badged warning icon (denied)
    let grantedIcon = PinDaemonApp.makeStatusBarIcon(hasScreenRecordingPermission: true)
    let deniedIcon = PinDaemonApp.makeStatusBarIcon(hasScreenRecordingPermission: false)
    t.check(
        grantedIcon != nil && grantedIcon?.isTemplate == true &&
        deniedIcon != nil && deniedIcon?.isTemplate == false,
        "PinDaemonApp.makeStatusBarIcon returns template icon when granted and non-template badged icon when denied"
    )

    // Verify SingleInstanceLock acquires lock on disposable lock file
    let testLockPath = testTempDirURL.appendingPathComponent("test_daemon.lock").path
    t.check(
        SingleInstanceLock.acquireOrNotifyExisting(path: testLockPath, notifyExisting: false) == true,
        "SingleInstanceLock.acquireOrNotifyExisting succeeds on unlocked file"
    )

    var settingsRequestPosts = 0
    var settingsRequestWaits = 0
    let retriedSettingsRequestSucceeded = SettingsRequestRetry.send(
        maxAttempts: 3,
        post: { settingsRequestPosts += 1 },
        waitForAcknowledgement: {
            settingsRequestWaits += 1
            return settingsRequestWaits == 2
        }
    )
    t.check(
        retriedSettingsRequestSucceeded && settingsRequestPosts == 2,
        "Acknowledged settings requests retry after a lost startup notification and stop after an acknowledgement"
    )
    settingsRequestPosts = 0
    let timedOutSettingsRequest = SettingsRequestRetry.send(
        maxAttempts: 3,
        post: { settingsRequestPosts += 1 },
        waitForAcknowledgement: { false }
    )
    t.check(
        !timedOutSettingsRequest && settingsRequestPosts == 3,
        "Settings request retries stop at the configured bound when the daemon never acknowledges"
    )

}
