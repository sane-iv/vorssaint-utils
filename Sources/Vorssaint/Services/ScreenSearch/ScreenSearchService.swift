// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import CoreGraphics

/// What a finished selection hands to the results panel. The image and the
/// text live only in memory; nothing here is written anywhere.
struct ScreenSearchRequest {
    let image: CGImage
    let recognizedText: String?
    let mode: ScreenSearchMode
    /// The screen the selection was made on, so the panel opens there.
    let screenFrame: CGRect
}

/// Screen Search: a shortcut freezes the screen under the pointer, the person
/// circles, scribbles over, taps or drags around something, and its text or
/// image is searched in a browser panel inside the app.
///
/// Screen Recording is asked for only when the shortcut is first used, with
/// the reason shown first. The frozen picture, the crop and the recognized
/// text stay in memory and go away with the overlay or the panel. An image
/// leaves the Mac only when the person confirms an upload the provider's own
/// page asked for.
final class ScreenSearchService: ObservableObject {
    static let shared = ScreenSearchService()

    @Published private(set) var shortcutRegistrationFailed = false

    /// Past the hand-assigned quick tool ids (10–24), the capture tools
    /// (25–30) and the other singles in the 57–63 range.
    private let hotkey = QuickToolHotkey(id: 64)
    private var overlay: ScreenSearchOverlayController?
    private var browser: ScreenSearchBrowserController?
    /// Bumped by every start and teardown, so a capture that finishes after
    /// the feature was switched off or the shortcut pressed again is dropped.
    private var generation = 0
    /// The app in front when the shortcut was pressed. Closing the panel
    /// hands focus back to it.
    private var returnApp: NSRunningApplication?

    private init() {
        hotkey.onPress = { [weak self] in self?.start() }
        // A selection left up while the session switches away would cover
        // the screen on return with a picture of the past.
        SessionActivity.shared.onChange { [weak self] active in
            if !active { self?.overlay?.cancel() }
        }
    }

    func syncWithPreferences() {
        let available = AppFeature.screenSearch.isAvailable
        let enabled = available
            && UserDefaults.standard.bool(forKey: DefaultsKey.screenSearchShortcutEnabled)
        let shortcut = GlobalShortcut.saved(for: DefaultsKey.screenSearchShortcut,
                                            fallback: .screenSearchDefault)
        shortcutRegistrationFailed = !hotkey.sync(enabled: enabled, shortcut: shortcut,
                                                  storageKey: DefaultsKey.screenSearchShortcut)
        if !available { tearDown() }
    }

    func suspend() {
        hotkey.unregister()
        tearDown()
    }

    /// Closes everything the feature has on screen and forgets the browsing
    /// session: cookies and caches of the panel's in-memory web store, and
    /// any temporary upload file.
    func tearDown() {
        generation += 1
        overlay?.cancel()
        overlay = nil
        browser?.close(returningFocus: false)
        browser = nil
        returnApp = nil
        ScreenSearchBrowserController.discardSessionData()
        ScreenSearchUploadFiles.removeAll()
    }

    var isOverlayVisible: Bool { overlay != nil }

    /// The shortcut, and the Settings button. Pressing the shortcut again
    /// while the overlay is up cancels it, like Esc.
    func start() {
        guard AppFeature.screenSearch.isAvailable, SessionActivity.shared.isActive else { return }
        if let overlay {
            overlay.cancel()
            return
        }
        // One selection surface at a time: the screenshot chooser owns the
        // screen while it is up.
        guard !ScreenshotSelectionController.isSessionOnScreen else {
            NSSound.beep()
            return
        }
        // Read fresh rather than from the cached published value, so access
        // revoked in System Settings a moment ago is noticed now.
        guard CGPreflightScreenCaptureAccess() else {
            explainAndRequestScreenRecording()
            return
        }
        let screen = Self.screenUnderPointer()
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != NSRunningApplication.current.processIdentifier {
            returnApp = front
        }
        generation += 1
        let startedGeneration = generation
        let excluded = browser?.windowNumber.map { Set([CGWindowID($0)]) } ?? []
        Task { @MainActor [weak self] in
            let image = await ScreenshotCaptureEngine.captureDisplay(
                screen.displayID,
                includePointer: false,
                hideVorssaintWindows: false,
                protectedWindowIDs: excluded)
            guard let self, self.generation == startedGeneration,
                  AppFeature.screenSearch.isAvailable, self.overlay == nil else { return }
            guard let image else {
                // Most often access was revoked between the check and the
                // capture. Let the permission state catch up for Settings.
                Permissions.shared.refresh()
                QuickToolHUD.show(icon: "exclamationmark.triangle",
                                  message: FeatureStrings.screenSearch(L10n.shared.language).captureFailed)
                return
            }
            self.presentOverlay(image: image, screen: screen)
        }
    }

    /// Shows the selection surface over a picture already taken of `screen`.
    func presentOverlay(image: CGImage, screen: NSScreen) {
        guard AppFeature.screenSearch.isAvailable, overlay == nil else { return }
        let controller = ScreenSearchOverlayController(screen: screen, image: image)
        overlay = controller
        controller.begin { [weak self, weak controller] outcome in
            guard let self, let controller, self.overlay === controller else { return }
            self.overlay = nil
            switch outcome {
            case .cancelled:
                break
            case .search(let request):
                guard AppFeature.screenSearch.isAvailable else { return }
                self.showResults(for: request)
            }
        }
    }

    /// Opens the results panel for a finished selection, or points the open
    /// panel at it.
    func showResults(for request: ScreenSearchRequest) {
        guard AppFeature.screenSearch.isAvailable else { return }
        if let browser {
            browser.load(request)
            browser.show()
            return
        }
        let controller = ScreenSearchBrowserController(request: request)
        controller.onClose = { [weak self, weak controller] in
            guard let self, let controller, self.browser === controller else { return }
            self.browser = nil
            let app = self.returnApp
            self.returnApp = nil
            Self.returnFocus(to: app)
        }
        browser = controller
        controller.show()
    }

    /// Explains why the capture is needed before macOS asks, then hands over
    /// to the shared request, which shows the system prompt the first time and
    /// the System Settings guide after a refusal.
    private func explainAndRequestScreenRecording() {
        let strings = FeatureStrings.screenSearch(L10n.shared.language)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = strings.permissionTitle
        alert.informativeText = strings.permissionMessage
        alert.icon = NSImage(systemSymbolName: AppFeature.screenSearch.symbolName,
                             accessibilityDescription: nil)
        alert.addButton(withTitle: strings.continueAction)
        alert.addButton(withTitle: strings.notNow)
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Permissions.shared.requestScreenRecording()
    }

    private static func screenUnderPointer() -> NSScreen {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) }
            ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// Gives activation back to the app that was in front when the search
    /// began, the same way the menu bar panel does when it closes.
    private static func returnFocus(to app: NSRunningApplication?) {
        guard let app, !app.isTerminated else { return }
        DispatchQueue.main.async {
            guard !app.isTerminated else { return }
            ActivationHandoff.yield(to: app)
            if !app.activate(from: NSRunningApplication.current, options: []) {
                app.activate(options: [])
            }
        }
    }
}

/// Temporary files for confirmed uploads. A web page can only receive a file
/// by its path, so a confirmed upload writes the crop once, owner-only, in a
/// folder of its own under the temporary directory. The folder goes when the
/// panel closes, when the feature is switched off, and at the next launch if
/// the app ended without that chance.
enum ScreenSearchUploadFiles {
    private static var directories: [URL] = []

    static func write(pngData: Data) -> URL? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(ScreenSearchSupport.uploadDirectoryPrefix + UUID().uuidString,
                                    isDirectory: true)
        guard PrivateFileStore.createDirectory(at: directory, container: directory) else { return nil }
        let file = directory.appendingPathComponent("selection.png")
        guard PrivateFileStore.write(pngData, to: file) else {
            try? FileManager.default.removeItem(at: directory)
            return nil
        }
        directories.append(directory)
        return file
    }

    static func removeAll() {
        for directory in directories {
            try? FileManager.default.removeItem(at: directory)
        }
        directories.removeAll()
    }

    /// Launch sweep for folders a crash or a forced quit left behind. Only
    /// names this feature creates are touched, and only ones older than this
    /// launch, so an upload started while the sweep runs keeps its file.
    static func removeLeftovers(createdBefore cutoff: Date) {
        let manager = FileManager.default
        let temporary = manager.temporaryDirectory
        guard let names = try? manager.contentsOfDirectory(atPath: temporary.path) else { return }
        for name in names where ScreenSearchSupport.isUploadDirectoryName(name) {
            let url = temporary.appendingPathComponent(name, isDirectory: true)
            let created = (try? manager.attributesOfItem(atPath: url.path))?[.creationDate] as? Date
            guard let created, created < cutoff else { continue }
            try? manager.removeItem(at: url)
        }
    }
}
