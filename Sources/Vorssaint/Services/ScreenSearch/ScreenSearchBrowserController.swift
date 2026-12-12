// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Carbon.HIToolbox
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// What the results panel's controls show and change.
final class ScreenSearchBrowserModel: ObservableObject {
    @Published var mode: ScreenSearchMode
    @Published var query: String
    @Published var textProvider: ScreenSearchTextProvider
    @Published var imageProvider: ScreenSearchImageProvider
    @Published var thumbnail: NSImage
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var loadFailed = false
    @Published var focusQueryRequest = 0

    init(request: ScreenSearchRequest) {
        mode = request.mode
        query = request.recognizedText ?? ""
        textProvider = ScreenSearchTextProvider.sanitized(
            UserDefaults.standard.string(forKey: DefaultsKey.screenSearchTextProvider))
        imageProvider = ScreenSearchImageProvider.sanitized(
            UserDefaults.standard.string(forKey: DefaultsKey.screenSearchImageProvider))
        thumbnail = NSImage(cgImage: request.image, size: .zero)
    }
}

/// The results panel: a window of the app's own with a web view, so results
/// open beside the work instead of in the default browser. Pages load in a
/// website data store that lives only in memory for this app session, and is
/// dropped when the feature is switched off. Nothing on the pages is read by
/// the app; they are shown exactly as the provider serves them.
final class ScreenSearchBrowserController: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate {
    /// Kept for the app session so a provider's consent choice is not asked
    /// again on every search, yet never written to disk.
    private static var sessionStore: WKWebsiteDataStore?

    static func discardSessionData() {
        guard let store = sessionStore else { return }
        sessionStore = nil
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                         modifiedSince: .distantPast) {}
    }

    private static func dataStore() -> WKWebsiteDataStore {
        if let store = sessionStore { return store }
        let store = WKWebsiteDataStore.nonPersistent()
        sessionStore = store
        return store
    }

    var onClose: (() -> Void)?
    let model: ScreenSearchBrowserModel
    private let strings = FeatureStrings.screenSearch(L10n.shared.language)
    private var request: ScreenSearchRequest
    private var window: NSWindow?
    private let webView: WKWebView
    private var observations: [NSKeyValueObservation] = []
    private var keyMonitor: Any?
    private var retainsActivation = false
    private var closing = false

    var windowNumber: Int? {
        guard let window, window.isVisible else { return nil }
        return window.windowNumber
    }

    init(request: ScreenSearchRequest) {
        self.request = request
        model = ScreenSearchBrowserModel(request: request)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Self.dataStore()
        configuration.applicationNameForUserAgent = Self.userAgentApplicationName
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        observeWebView()
        buildWindow()
        navigateForCurrentMode()
    }

    /// WebKit names only itself by default, and some providers answer that
    /// with a reduced page. The app shares Safari's engine, so it says so the
    /// way Safari does.
    private static var userAgentApplicationName: String {
        let version = Bundle(path: "/Applications/Safari.app")?
            .infoDictionary?["CFBundleShortVersionString"] as? String
        return "Version/\(version ?? "18.0") Safari/605.1.15"
    }

    // MARK: Showing and closing

    func show() {
        guard let window else { return }
        if !retainsActivation {
            WindowActivationPolicy.retain()
            retainsActivation = true
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        installKeyMonitor()
    }

    /// A new selection while the panel is open replaces what it shows.
    func load(_ request: ScreenSearchRequest) {
        self.request = request
        model.mode = request.mode
        model.query = request.recognizedText ?? ""
        model.thumbnail = NSImage(cgImage: request.image, size: .zero)
        navigateForCurrentMode()
    }

    func close(returningFocus: Bool) {
        close(returningFocus: returningFocus, windowIsClosing: false)
    }

    private func close(returningFocus: Bool, windowIsClosing: Bool) {
        guard !closing else { return }
        closing = true
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        observations.removeAll()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        // The page goes with the window: no audio or script keeps running.
        webView.loadHTMLString("", baseURL: nil)
        window?.delegate = nil
        if !windowIsClosing {
            window?.orderOut(nil)
            window?.close()
        }
        window = nil
        ScreenSearchUploadFiles.removeAll()
        if retainsActivation {
            retainsActivation = false
            WindowActivationPolicy.release()
        }
        if returningFocus { onClose?() }
    }

    func windowWillClose(_ notification: Notification) {
        close(returningFocus: true, windowIsClosing: true)
    }

    private func buildWindow() {
        let screen = NSScreen.screens.first { $0.frame == request.screenFrame } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let size = CGSize(width: min(1000, visible.width - 80), height: min(780, visible.height - 60))
        let frame = CGRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
                           width: size.width, height: size.height)
        let window = NSWindow(contentRect: frame,
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = strings.title
        window.minSize = CGSize(width: 560, height: 420)
        window.delegate = self
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenPrimary]
        window.tabbingMode = .disallowed
        let root = ScreenSearchBrowserView(model: model, strings: strings, webView: webView, actions: actions)
        window.contentViewController = NSHostingController(rootView: root)
        window.setFrame(frame, display: false)
        self.window = window
    }

    private var actions: ScreenSearchBrowserView.Actions {
        ScreenSearchBrowserView.Actions(
            back: { [weak self] in self?.webView.goBack() },
            forward: { [weak self] in self?.webView.goForward() },
            reloadOrStop: { [weak self] in self?.reloadOrStop() },
            submitQuery: { [weak self] in self?.submitQuery() },
            setMode: { [weak self] mode in self?.setMode(mode) },
            setTextProvider: { [weak self] provider in self?.setTextProvider(provider) },
            setImageProvider: { [weak self] provider in self?.setImageProvider(provider) },
            openInBrowser: { [weak self] in self?.openInBrowser() },
            copyImage: { [weak self] in self?.copyImage() },
            close: { [weak self] in self?.window?.performClose(nil) })
    }

    // MARK: Navigation

    private func navigateForCurrentMode() {
        model.loadFailed = false
        switch model.mode {
        case .text:
            if let url = model.textProvider.searchURL(for: model.query) {
                webView.load(URLRequest(url: url))
            } else {
                webView.loadHTMLString("", baseURL: nil)
                model.focusQueryRequest += 1
            }
        case .image:
            webView.load(URLRequest(url: model.imageProvider.uploadPageURL))
        }
    }

    private func reloadOrStop() {
        if webView.isLoading {
            webView.stopLoading()
        } else if webView.url == nil || webView.url?.absoluteString == "about:blank" {
            navigateForCurrentMode()
        } else {
            webView.reload()
        }
    }

    private func submitQuery() {
        model.query = ScreenSearchSupport.normalizedQuery(model.query)
        model.mode = .text
        navigateForCurrentMode()
    }

    private func setMode(_ mode: ScreenSearchMode) {
        guard model.mode != mode else { return }
        model.mode = mode
        navigateForCurrentMode()
    }

    private func setTextProvider(_ provider: ScreenSearchTextProvider) {
        model.textProvider = provider
        UserDefaults.standard.set(provider.rawValue, forKey: DefaultsKey.screenSearchTextProvider)
        if model.mode == .text { navigateForCurrentMode() }
    }

    private func setImageProvider(_ provider: ScreenSearchImageProvider) {
        model.imageProvider = provider
        UserDefaults.standard.set(provider.rawValue, forKey: DefaultsKey.screenSearchImageProvider)
        if model.mode == .image { navigateForCurrentMode() }
    }

    /// An explicit choice to leave the panel; nothing goes to the default
    /// browser otherwise.
    private func openInBrowser() {
        guard let url = webView.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        NSWorkspace.shared.open(url)
    }

    /// Puts the selection on the clipboard, for a page that accepts a paste.
    /// Only on the person's click, like every other copy in the app.
    private func copyImage() {
        guard let png = Self.pngData(request.image) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.declareVorssaintSource()
        pasteboard.setData(png, forType: .png)
        QuickToolHUD.show(icon: "doc.on.doc", message: strings.imageCopied)
    }

    private static func pngData(_ image: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    private func observeWebView() {
        observations = [
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                DispatchQueue.main.async { self?.model.progress = view.estimatedProgress }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                DispatchQueue.main.async { self?.model.isLoading = view.isLoading }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                DispatchQueue.main.async { self?.model.canGoBack = view.canGoBack }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                DispatchQueue.main.async { self?.model.canGoForward = view.canGoForward }
            },
            webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                DispatchQueue.main.async { self?.updateTitle(view) }
            },
            webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                DispatchQueue.main.async { self?.updateTitle(view) }
            },
        ]
    }

    private func updateTitle(_ view: WKWebView) {
        guard let window else { return }
        let title = view.title ?? ""
        window.title = title.isEmpty ? strings.title : title
        window.subtitle = ScreenSearchSupport.uploadHost(for: view.url) ?? ""
    }

    // MARK: Keyboard

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, event.window === window,
                  window.attachedSheet == nil else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags == .command else { return event }
            switch Int(event.keyCode) {
            case kVK_ANSI_W: window.performClose(nil)
            case kVK_ANSI_LeftBracket: self.webView.goBack()
            case kVK_ANSI_RightBracket: self.webView.goForward()
            case kVK_ANSI_R: self.reloadOrStop()
            case kVK_ANSI_L: self.model.focusQueryRequest += 1
            case kVK_ANSI_Period: self.webView.stopLoading()
            default: return event
            }
            return nil
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let clicked = navigationAction.navigationType == .linkActivated
        switch ScreenSearchSupport.navigationDecision(for: navigationAction.request.url, userClicked: clicked) {
        case .allow:
            decisionHandler(.allow)
        case .openExternally:
            decisionHandler(.cancel)
            if let url = navigationAction.request.url { NSWorkspace.shared.open(url) }
        case .deny:
            decisionHandler(.cancel)
        }
    }

    /// The panel shows pages, it does not download files.
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        model.loadFailed = false
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        noteFailure(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        noteFailure(error)
    }

    private func noteFailure(_ error: Error) {
        let nsError = error as NSError
        // A navigation replaced by another, or one the policy cancelled, is
        // not a failure the person needs to see.
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        model.loadFailed = true
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    // MARK: WKUIDelegate

    /// Links that ask for a new window open here, in the same panel.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url,
           ScreenSearchSupport.navigationDecision(for: url, userClicked: true) == .allow {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    /// The page's own upload control asked for a file. This is the only way
    /// the selection can leave the Mac, and only after the person says so.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        guard let window else {
            completionHandler(nil)
            return
        }
        let host = ScreenSearchSupport.uploadHost(for: frame.request.url ?? webView.url)
            ?? model.imageProvider.displayName
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(format: strings.uploadTitleFormat, host)
        alert.informativeText = String(format: strings.uploadMessageFormat, host)
        alert.addButton(withTitle: strings.uploadSelection)
        alert.addButton(withTitle: strings.chooseOtherFile)
        alert.addButton(withTitle: strings.cancel)
        alert.accessoryView = Self.thumbnailView(for: request.image, label: strings.selection)
        let image = request.image
        alert.beginSheetModal(for: window) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn:
                guard let png = Self.pngData(image), let url = ScreenSearchUploadFiles.write(pngData: png) else {
                    completionHandler(nil)
                    return
                }
                completionHandler([url])
            case .alertSecondButtonReturn:
                self?.chooseFile(parameters: parameters, completionHandler: completionHandler)
            default:
                completionHandler(nil)
            }
        }
    }

    private func chooseFile(parameters: WKOpenPanelParameters, completionHandler: @escaping ([URL]?) -> Void) {
        guard let window else {
            completionHandler(nil)
            return
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.image]
        panel.beginSheetModal(for: window) { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }

    private static func thumbnailView(for image: CGImage, label: String) -> NSView {
        let maxSide: CGFloat = 240
        let scale = min(1, maxSide / CGFloat(max(image.width, image.height, 1)))
        let size = CGSize(width: max(1, CGFloat(image.width) * scale), height: max(1, CGFloat(image.height) * scale))
        let view = NSImageView(frame: CGRect(origin: .zero, size: size))
        view.image = NSImage(cgImage: image, size: size)
        view.imageScaling = .scaleProportionallyUpOrDown
        view.wantsLayer = true
        view.layer?.cornerRadius = 6
        view.layer?.masksToBounds = true
        view.setAccessibilityLabel(label)
        return view
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        guard let window else {
            completionHandler()
            return
        }
        let alert = NSAlert()
        alert.messageText = ScreenSearchSupport.uploadHost(for: frame.request.url) ?? ""
        alert.informativeText = message
        alert.beginSheetModal(for: window) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard let window else {
            completionHandler(false)
            return
        }
        let alert = NSAlert()
        alert.messageText = ScreenSearchSupport.uploadHost(for: frame.request.url) ?? ""
        alert.informativeText = message
        alert.addButton(withTitle: strings.continueAction)
        alert.addButton(withTitle: strings.cancel)
        alert.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn) }
    }
}

// MARK: - View

private struct ScreenSearchWebView: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct ScreenSearchBrowserView: View {
    struct Actions {
        let back: () -> Void
        let forward: () -> Void
        let reloadOrStop: () -> Void
        let submitQuery: () -> Void
        let setMode: (ScreenSearchMode) -> Void
        let setTextProvider: (ScreenSearchTextProvider) -> Void
        let setImageProvider: (ScreenSearchImageProvider) -> Void
        let openInBrowser: () -> Void
        let copyImage: () -> Void
        let close: () -> Void
    }

    @ObservedObject var model: ScreenSearchBrowserModel
    let strings: ScreenSearchFeatureStrings
    let webView: WKWebView
    let actions: Actions
    @FocusState private var queryFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            ZStack(alignment: .top) {
                Divider()
                if model.isLoading {
                    ProgressView(value: max(0.05, model.progress))
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                }
            }
            .frame(height: 4)
            if model.mode == .image { imageBanner }
            if model.loadFailed {
                Label(strings.loadFailed, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
            ScreenSearchWebView(webView: webView)
        }
        .frame(minWidth: 560, minHeight: 420)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: model.focusQueryRequest) { _, _ in queryFocused = true }
    }

    private var header: some View {
        HStack(spacing: 8) {
            ControlGroup {
                Button(action: actions.back) { Image(systemName: "chevron.backward") }
                    .disabled(!model.canGoBack)
                    .help(strings.back)
                    .accessibilityLabel(strings.back)
                Button(action: actions.forward) { Image(systemName: "chevron.forward") }
                    .disabled(!model.canGoForward)
                    .help(strings.forward)
                    .accessibilityLabel(strings.forward)
            }
            .fixedSize()
            Button(action: actions.reloadOrStop) {
                Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
            }
            .help(model.isLoading ? strings.stop : strings.reload)
            .accessibilityLabel(model.isLoading ? strings.stop : strings.reload)

            Image(nsImage: model.thumbnail)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fill)
                .frame(width: 28, height: 28)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.15)))
                .accessibilityLabel(strings.selection)

            TextField(strings.searchPlaceholder, text: $model.query)
                .textFieldStyle(.roundedBorder)
                .focused($queryFocused)
                .onSubmit(actions.submitQuery)
                .frame(minWidth: 160)

            Picker(strings.searchPlaceholder, selection: Binding(
                get: { model.mode }, set: { actions.setMode($0) })) {
                Text(strings.modeText).tag(ScreenSearchMode.text)
                Text(strings.modeImage).tag(ScreenSearchMode.image)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            providerMenu

            Button(action: actions.openInBrowser) { Image(systemName: "safari") }
                .help(strings.openInBrowser)
                .accessibilityLabel(strings.openInBrowser)
            Button(action: actions.close) { Image(systemName: "xmark.circle") }
                .help(strings.close)
                .accessibilityLabel(strings.close)
        }
        .buttonStyle(.borderless)
        .controlSize(.large)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var providerMenu: some View {
        switch model.mode {
        case .text:
            Menu(model.textProvider.displayName) {
                ForEach(ScreenSearchTextProvider.allCases) { provider in
                    Button(provider.displayName) { actions.setTextProvider(provider) }
                }
            }
            .help(strings.textProvider)
            .accessibilityLabel(strings.textProvider)
            .fixedSize()
        case .image:
            Menu(model.imageProvider.displayName) {
                ForEach(ScreenSearchImageProvider.allCases) { provider in
                    Button(provider.displayName) { actions.setImageProvider(provider) }
                }
            }
            .help(strings.imageProvider)
            .accessibilityLabel(strings.imageProvider)
            .fixedSize()
        }
    }

    private var imageBanner: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(String(format: strings.imageBannerFormat, model.imageProvider.displayName))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(strings.copyImage, action: actions.copyImage)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.08))
        .accessibilityElement(children: .contain)
    }
}
