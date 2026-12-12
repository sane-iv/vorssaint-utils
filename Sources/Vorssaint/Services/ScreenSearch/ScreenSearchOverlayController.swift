// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Carbon.HIToolbox
import SwiftUI
import Vision

/// Shared state between the overlay's AppKit canvas and its SwiftUI chrome.
final class ScreenSearchOverlayModel: ObservableObject {
    enum DrawMode: String, CaseIterable {
        case draw, rectangle
    }

    enum Recognition: Equatable {
        case idle, recognizing, text(String), none
    }

    @Published var drawMode: DrawMode = .draw
    @Published var hasSelection = false
    @Published var recognition: Recognition = .idle
    @Published var transientHint: String?

    var onSearch: ((ScreenSearchMode) -> Void)?
    var onCancel: (() -> Void)?

    var recognizedText: String? {
        if case .text(let text) = recognition { return text }
        return nil
    }
}

/// The selection surface: one borderless panel over the screen under the
/// pointer, showing the frozen picture. A stroke selects its bounding box, a
/// tap selects the recognized text line under it, and a rectangle drag (the
/// Rectangle mode, or Shift) selects exactly what was dragged. The selection
/// stays adjustable by its grips, by dragging it, or from the keyboard until
/// a search is chosen. Every selection is a rectangular area: nothing here
/// detects objects.
final class ScreenSearchOverlayController {
    enum Outcome {
        case cancelled
        case search(ScreenSearchRequest)
    }

    let model = ScreenSearchOverlayModel()
    let strings = FeatureStrings.screenSearch(L10n.shared.language)
    private let screen: NSScreen
    private let screenFrame: CGRect
    private let image: CGImage
    private var panel: ScreenSearchOverlayPanel?
    private var completion: ((Outcome) -> Void)?
    private var keyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var finished = false
    private var hintReset: DispatchWorkItem?

    /// Text lines found on the whole frozen screen, in view points. Tapping
    /// selects one of them. Filled once, off the main thread.
    private(set) var textBoxes: [CGRect] = []
    private var textBoxesReady = false
    private var pendingTap: CGPoint?

    private var recognitionGeneration = 0
    /// Return pressed while the selection's text was still being read: the
    /// search runs as soon as that finishes.
    private var searchWhenRecognized = false

    init(screen: NSScreen, image: CGImage) {
        self.screen = screen
        self.screenFrame = screen.frame
        self.image = image
    }

    func begin(completion: @escaping (Outcome) -> Void) {
        self.completion = completion
        model.onCancel = { [weak self] in self?.cancel() }
        model.onSearch = { [weak self] mode in self?.search(mode) }
        let panel = ScreenSearchOverlayPanel(screen: screen, image: image, controller: self)
        self.panel = panel
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.display()
        panel.orderFrontRegardless()
        panel.makeKey()
        panel.makeFirstResponder(panel.canvas)
        installKeyMonitors()
        NSCursor.crosshair.set()
        findTextLines()
        if let canvas = panel.canvas {
            NSAccessibility.post(element: canvas, notification: .focusedUIElementChanged)
        }
    }

    func cancel() {
        finish(.cancelled)
    }

    private func finish(_ outcome: Outcome) {
        guard !finished else { return }
        finished = true
        recognitionGeneration += 1
        hintReset?.cancel()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let globalKeyMonitor { NSEvent.removeMonitor(globalKeyMonitor) }
        keyMonitor = nil
        globalKeyMonitor = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        NSCursor.arrow.set()
        let completion = self.completion
        self.completion = nil
        completion?(outcome)
    }

    // MARK: Selection

    var bounds: CGRect { CGRect(origin: .zero, size: screenFrame.size) }

    /// Called by the canvas whenever the selection settles: after a stroke,
    /// a tap, a grip or move drag, or a keyboard change.
    func selectionDidSettle(_ selection: CGRect?) {
        model.hasSelection = selection != nil
        searchWhenRecognized = false
        recognitionGeneration += 1
        guard let selection else {
            model.recognition = .idle
            return
        }
        model.transientHint = nil
        guard let crop = crop(selection) else {
            model.recognition = .none
            return
        }
        model.recognition = .recognizing
        let generation = recognitionGeneration
        let languages = MediaSupport.recognitionLanguages(for: L10n.shared.language.rawValue)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // The same offline recognition Copy text from screen uses.
            let outcome = ScreenTextService.outcome(for: crop,
                                                    detectQRCodes: false,
                                                    removeLineBreaks: true,
                                                    fallbackLanguages: languages)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.finished, self.recognitionGeneration == generation else { return }
                if case .text(let text) = outcome, let query = ScreenSearchSupport.searchableText(text) {
                    self.model.recognition = .text(query)
                } else {
                    self.model.recognition = .none
                }
                self.announceRecognition()
                if self.searchWhenRecognized {
                    self.searchWhenRecognized = false
                    self.search(ScreenSearchSupport.preferredMode(recognizedText: self.model.recognizedText))
                }
            }
        }
    }

    /// A tap: the recognized line under it, or a hint that there is none.
    /// A tap before the screen's text has been read waits for it.
    func tap(at point: CGPoint) {
        guard textBoxesReady else {
            pendingTap = point
            return
        }
        if let box = ScreenSearchSupport.textBox(at: point, in: textBoxes) {
            panel?.canvas.select(ScreenSearchSupport.selection(forTextBox: box, in: bounds))
        } else {
            showHint(strings.tapMissed)
        }
    }

    func textBox(under point: CGPoint) -> CGRect? {
        ScreenSearchSupport.textBox(at: point, in: textBoxes)
    }

    private func showHint(_ hint: String) {
        model.transientHint = hint
        announce(hint, priority: .high)
        hintReset?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.model.transientHint = nil }
        hintReset = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func announceRecognition() {
        let message: String
        switch model.recognition {
        case .text(let text): message = text
        case .none: message = strings.noText
        case .idle, .recognizing: return
        }
        announce(message, priority: .medium)
    }

    private func announce(_ message: String, priority: NSAccessibilityPriorityLevel) {
        guard let canvas = panel?.canvas else { return }
        NSAccessibility.post(element: canvas, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: priority.rawValue])
    }

    private func crop(_ selection: CGRect) -> CGImage? {
        guard let pixels = ScreenSearchSupport.pixelRect(
            for: selection, viewSize: screenFrame.size,
            imageSize: CGSize(width: image.width, height: image.height))
        else { return nil }
        return image.cropping(to: pixels)
    }

    // MARK: Search

    /// Return: the preferred search for what is selected.
    func searchWithKeyboard() {
        guard model.hasSelection else {
            NSSound.beep()
            return
        }
        if model.recognition == .recognizing {
            searchWhenRecognized = true
            return
        }
        search(ScreenSearchSupport.preferredMode(recognizedText: model.recognizedText))
    }

    private func search(_ mode: ScreenSearchMode) {
        guard let selection = panel?.canvas.selection, let crop = crop(selection) else { return }
        let text = model.recognizedText
        guard mode == .image || text != nil else { return }
        finish(.search(ScreenSearchRequest(image: crop, recognizedText: text,
                                           mode: mode, screenFrame: screenFrame)))
    }

    // MARK: Text lines for taps

    private func findTextLines() {
        let image = self.image
        let size = screenFrame.size
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let request = VNRecognizeTextRequest()
            // Only the boxes matter here; the selection's own text is read
            // again from its crop with language correction.
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try? handler.perform([request])
            let boxes = (request.results ?? []).map {
                ScreenSearchSupport.viewRect(forNormalizedBox: $0.boundingBox, in: size)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.finished else { return }
                self.textBoxes = boxes
                self.textBoxesReady = true
                if let tap = self.pendingTap {
                    self.pendingTap = nil
                    self.tap(at: tap)
                }
            }
        }
    }

    // MARK: Keyboard

    private func installKeyMonitors() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let panel = self.panel, event.window === panel else { return event }
            return self.handleKey(event) ? nil : event
        }
        // The panel never activates the app, so if another window takes key
        // status Esc still has to end the session.
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == UInt16(kVK_Escape) else { return }
            self?.cancel()
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard let canvas = panel?.canvas else { return false }
        switch Int(event.keyCode) {
        case kVK_Escape:
            cancel()
            return true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            searchWithKeyboard()
            return true
        case kVK_ANSI_A where flags == .command:
            canvas.select(bounds)
            return true
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
            guard canvas.selection != nil else { return false }
            let step: CGFloat = flags.contains(.shift) ? 10 : 1
            var delta = CGSize.zero
            switch Int(event.keyCode) {
            case kVK_LeftArrow: delta.width = -step
            case kVK_RightArrow: delta.width = step
            case kVK_UpArrow: delta.height = -step
            default: delta.height = step
            }
            canvas.nudge(by: delta, resizing: flags.contains(.option))
            return true
        default:
            return false
        }
    }
}

// MARK: - Panel

/// Full-screen borderless panel on one display. It never activates the app
/// and becomes key only so the keyboard reaches the selection.
final class ScreenSearchOverlayPanel: OverlayPanel {
    private let screenFrame: CGRect
    private(set) var canvas: ScreenSearchCanvasView!

    init(screen: NSScreen, image: CGImage, controller: ScreenSearchOverlayController) {
        screenFrame = screen.frame
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        animationBehavior = .none
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false

        let size = screen.frame.size
        let container = NSView(frame: CGRect(origin: .zero, size: size))
        let still = NSImageView(frame: container.bounds)
        still.image = NSImage(cgImage: image, size: size)
        still.imageScaling = .scaleAxesIndependently
        still.autoresizingMask = [.width, .height]
        still.setAccessibilityElement(false)
        container.addSubview(still)

        let canvas = ScreenSearchCanvasView(frame: container.bounds, controller: controller,
                                            topInset: max(screen.safeAreaInsets.top,
                                                          screen.frame.maxY - screen.visibleFrame.maxY))
        canvas.autoresizingMask = [.width, .height]
        container.addSubview(canvas)
        self.canvas = canvas
        contentView = container
    }

    /// Hosted SwiftUI chrome reports a small ideal size; never let it pull
    /// the window in from the screen's edges.
    override func setFrame(_ frameRect: NSRect, display displayFlag: Bool) {
        super.setFrame(screenFrame, display: displayFlag)
    }

    override var canBecomeKey: Bool { true }
}

// MARK: - Canvas

/// Draws the dim, the ink, the selection and its grips, and owns the mouse.
/// Flipped, so its points line up with the captured image's rows.
final class ScreenSearchCanvasView: NSView {
    private enum Gesture {
        case ink([CGPoint])
        case rectangle(start: CGPoint, current: CGPoint)
        case resizing(ScreenSearchHandle)
        case moving(start: CGPoint, original: CGRect)
    }

    private weak var controller: ScreenSearchOverlayController?
    private let model: ScreenSearchOverlayModel
    private let topInset: CGFloat
    private var gesture: Gesture?
    private(set) var selection: CGRect?
    private var hoveredTextBox: CGRect?
    private let toolbar: NSHostingController<ScreenSearchOverlayToolbar>
    private let actionBar: NSHostingController<ScreenSearchActionBar>
    private var trackingArea: NSTrackingArea?
    private var modeObservation: Any?

    init(frame: CGRect, controller: ScreenSearchOverlayController, topInset: CGFloat) {
        self.controller = controller
        self.model = controller.model
        self.topInset = topInset
        toolbar = NSHostingController(rootView: ScreenSearchOverlayToolbar(model: controller.model,
                                                                           strings: controller.strings))
        actionBar = NSHostingController(rootView: ScreenSearchActionBar(model: controller.model,
                                                                        strings: controller.strings))
        super.init(frame: frame)
        toolbar.sizingOptions = []
        actionBar.sizingOptions = []
        for view in [toolbar.view, actionBar.view] {
            view.wantsLayer = true
            addSubview(view)
        }
        actionBar.view.isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(controller.strings.overlayLabel)
        setAccessibilityHelp(controller.strings.keyboardHint)
        layoutChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: Selection changes

    /// Sets the selection and tells the controller, which reads its text.
    func select(_ rect: CGRect?) {
        selection = rect.map { $0.intersection(bounds) }.flatMap { $0.isNull || $0.isEmpty ? nil : $0 }
        hoveredTextBox = nil
        layoutChrome()
        needsDisplay = true
        updateAccessibilityValue()
        controller?.selectionDidSettle(selection)
    }

    func nudge(by delta: CGSize, resizing: Bool) {
        guard let selection else { return }
        let next: CGRect
        if resizing {
            let corner = CGPoint(x: selection.maxX + delta.width, y: selection.maxY + delta.height)
            next = ScreenSearchSupport.resized(selection, dragging: .bottomRight, to: corner, in: bounds)
        } else {
            next = ScreenSearchSupport.moved(selection, by: delta, in: bounds)
        }
        select(next)
    }

    private func updateAccessibilityValue() {
        guard let selection else {
            setAccessibilityValue(nil)
            return
        }
        setAccessibilityValue("\(Int(selection.width)) × \(Int(selection.height))")
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let selection {
            if let handle = ScreenSearchSupport.handle(at: point, of: selection) {
                gesture = .resizing(handle)
                return
            }
            if selection.contains(point) {
                gesture = .moving(start: point, original: selection)
                NSCursor.closedHand.set()
                return
            }
        }
        // A new gesture replaces the old selection.
        selection = nil
        model.hasSelection = false
        actionBar.view.isHidden = true
        if model.drawMode == .rectangle || event.modifierFlags.contains(.shift) {
            gesture = .rectangle(start: point, current: point)
        } else {
            gesture = .ink([point])
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = clamp(convert(event.locationInWindow, from: nil))
        switch gesture {
        case .ink(var points):
            points.append(point)
            gesture = .ink(points)
        case .rectangle(let start, _):
            gesture = .rectangle(start: start, current: point)
        case .resizing(let handle):
            if let selection {
                self.selection = ScreenSearchSupport.resized(selection, dragging: handle, to: point, in: bounds)
                layoutChrome()
            }
        case .moving(let start, let original):
            selection = ScreenSearchSupport.moved(original,
                                                  by: CGSize(width: point.x - start.x, height: point.y - start.y),
                                                  in: bounds)
            layoutChrome()
        case .none:
            return
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let current = gesture
        gesture = nil
        switch current {
        case .ink(let points):
            if let rect = ScreenSearchSupport.selection(fromStroke: points, in: bounds) {
                select(rect)
            } else {
                needsDisplay = true
                controller?.tap(at: points.first ?? .zero)
            }
        case .rectangle(let start, let end):
            let rect = ScreenSearchSupport.rectangle(from: start, to: end, in: bounds)
            if rect.width >= ScreenSearchSupport.minimumSelectionSide,
               rect.height >= ScreenSearchSupport.minimumSelectionSide {
                select(rect.integral)
            } else {
                needsDisplay = true
                controller?.tap(at: start)
            }
        case .resizing, .moving:
            select(selection)
            updateCursor(at: convert(event.locationInWindow, from: nil))
        case .none:
            break
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        updateCursor(at: point)
        let box = selection == nil ? controller?.textBox(under: point) : nil
        if box != hoveredTextBox {
            hoveredTextBox = box
            needsDisplay = true
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    private func updateCursor(at point: CGPoint) {
        if toolbar.view.frame.contains(point) || (!actionBar.view.isHidden && actionBar.view.frame.contains(point)) {
            NSCursor.arrow.set()
        } else if let selection, ScreenSearchSupport.handle(at: point, of: selection) != nil {
            NSCursor.crosshair.set()
        } else if let selection, selection.contains(point) {
            NSCursor.openHand.set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    private func clamp(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, bounds.minX), bounds.maxX),
                y: min(max(point.y, bounds.minY), bounds.maxY))
    }

    // MARK: Chrome layout

    private func layoutChrome() {
        let limit = CGSize(width: min(bounds.width - 32, 900), height: 200)
        let toolbarSize = toolbar.sizeThatFits(in: limit)
        toolbar.view.frame = CGRect(x: ((bounds.width - toolbarSize.width) / 2).rounded(),
                                    y: topInset + 14,
                                    width: toolbarSize.width, height: toolbarSize.height)
        guard let selection else {
            actionBar.view.isHidden = true
            return
        }
        let barSize = actionBar.sizeThatFits(in: CGSize(width: min(bounds.width - 32, 560), height: 200))
        let gap: CGFloat = 12
        var y = selection.maxY + gap
        if y + barSize.height > bounds.maxY - 16 {
            y = selection.minY - gap - barSize.height
        }
        if y < toolbar.view.frame.maxY + gap {
            // No room above or below: sit inside the selection's bottom edge.
            y = max(toolbar.view.frame.maxY + gap, selection.maxY - barSize.height - gap)
        }
        var x = selection.midX - barSize.width / 2
        x = min(max(x, 16), bounds.maxX - 16 - barSize.width)
        actionBar.view.frame = CGRect(x: x.rounded(), y: y.rounded(),
                                      width: barSize.width, height: barSize.height)
        actionBar.view.isHidden = false
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        layoutChrome()
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let accent = NSColor.controlAccentColor
        let dim = NSColor.black.withAlphaComponent(0.38)
        let hole: CGRect? = {
            if let selection { return selection }
            if case .rectangle(let start, let current) = gesture {
                return ScreenSearchSupport.rectangle(from: start, to: current, in: bounds)
            }
            return nil
        }()

        let dimPath = NSBezierPath(rect: bounds)
        if let hole {
            dimPath.append(NSBezierPath(rect: hole))
            dimPath.windingRule = .evenOdd
        }
        dim.setFill()
        dimPath.fill()

        if let box = hoveredTextBox {
            let path = NSBezierPath(roundedRect: box.insetBy(dx: -3, dy: -2), xRadius: 4, yRadius: 4)
            accent.withAlphaComponent(0.18).setFill()
            path.fill()
            accent.withAlphaComponent(0.7).setStroke()
            path.lineWidth = 1
            path.stroke()
        }

        if case .ink(let points) = gesture, points.count > 1 {
            let path = NSBezierPath()
            path.move(to: points[0])
            for point in points.dropFirst() { path.line(to: point) }
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            NSColor.white.withAlphaComponent(0.55).setStroke()
            path.lineWidth = 9
            path.stroke()
            accent.setStroke()
            path.lineWidth = 5
            path.stroke()
        }

        if let hole {
            let border = NSBezierPath(rect: hole.insetBy(dx: -0.5, dy: -0.5))
            border.lineWidth = 2
            accent.setStroke()
            border.stroke()
            let inner = NSBezierPath(rect: hole.insetBy(dx: 1.5, dy: 1.5))
            inner.lineWidth = 1
            NSColor.white.withAlphaComponent(0.6).setStroke()
            inner.stroke()
        }

        if let selection {
            for handle in ScreenSearchHandle.allCases {
                let center = ScreenSearchSupport.handlePoint(handle, of: selection)
                let dot = NSBezierPath(ovalIn: CGRect(x: center.x - 5, y: center.y - 5, width: 10, height: 10))
                NSColor.white.setFill()
                dot.fill()
                accent.setStroke()
                dot.lineWidth = 1.5
                dot.stroke()
            }
        }
    }
}

// MARK: - Chrome views

struct ScreenSearchOverlayToolbar: View {
    @ObservedObject var model: ScreenSearchOverlayModel
    let strings: ScreenSearchFeatureStrings

    private var hint: String {
        model.transientHint ?? (model.drawMode == .draw ? strings.hintDraw : strings.hintRectangle)
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 12) {
                Picker(strings.title, selection: $model.drawMode) {
                    Label(strings.modeDraw, systemImage: "scribble")
                        .tag(ScreenSearchOverlayModel.DrawMode.draw)
                    Label(strings.modeRectangle, systemImage: "rectangle.dashed")
                        .tag(ScreenSearchOverlayModel.DrawMode.rectangle)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Text(hint)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .foregroundStyle(model.transientHint == nil ? .primary : Color.orange)
                    .accessibilityAddTraits(.updatesFrequently)
                Button(strings.cancel) { model.onCancel?() }
                    .controlSize(.regular)
            }
            Text(strings.keyboardHint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(HUDBackdrop(cornerRadius: 14, contrast: .high))
        .fixedSize()
    }
}

struct ScreenSearchActionBar: View {
    @ObservedObject var model: ScreenSearchOverlayModel
    let strings: ScreenSearchFeatureStrings

    private var status: (text: String, symbol: String) {
        switch model.recognition {
        case .idle, .recognizing: return (strings.recognizing, "text.viewfinder")
        case .text(let text): return (text, "text.quote")
        case .none: return (strings.noText, "photo")
        }
    }

    private var prefersText: Bool { model.recognizedText != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                if model.recognition == .recognizing || model.recognition == .idle {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: status.symbol).foregroundStyle(.secondary)
                }
                Text(status.text)
                    .font(.callout)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .frame(maxWidth: 460, alignment: .leading)
                    .textSelection(.enabled)
            }
            HStack(spacing: 8) {
                if prefersText {
                    Button { model.onSearch?(.text) } label: {
                        Label(strings.searchText, systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.borderedProminent)
                    Button { model.onSearch?(.image) } label: {
                        Label(strings.searchImage, systemImage: "photo.badge.magnifyingglass")
                    }
                } else {
                    Button { model.onSearch?(.text) } label: {
                        Label(strings.searchText, systemImage: "magnifyingglass")
                    }
                    .disabled(true)
                    Button { model.onSearch?(.image) } label: {
                        Label(strings.searchImage, systemImage: "photo.badge.magnifyingglass")
                    }
                    // Reading text can take a while the first time Vision
                    // loads; the image search never waits for it.
                    .buttonStyle(.borderedProminent)
                }
                Spacer(minLength: 12)
                Button(strings.cancel) { model.onCancel?() }
            }
        }
        .padding(12)
        .frame(minWidth: 340)
        .background(HUDBackdrop(cornerRadius: 12, contrast: .high))
        .fixedSize()
    }
}
