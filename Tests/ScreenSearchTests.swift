// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import CoreGraphics
import Foundation

/// Screen Search decisions that do not need a screen: the search addresses,
/// how a stroke or tap becomes a selection, how a selection maps to pixels,
/// which navigations stay in the panel, and how the feature joins the
/// catalog, shortcuts, backups and every language.
enum ScreenSearchTests {
    static func run(_ suite: TestSuite) {
        runQueries(suite)
        runGeometry(suite)
        runNavigation(suite)
        runCatalog(suite)
        runStrings(suite)
    }

    private static func query(_ url: URL?) -> String? {
        url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
            .queryItems?.first { $0.name == "q" }?.value
    }

    private static func runQueries(_ suite: TestSuite) {
        let google = ScreenSearchTextProvider.google.searchURL(for: "C++ templates")
        suite.expect(google?.host == "www.google.com" && google?.path == "/search",
                     "Google text searches load the public results page")
        suite.expect(google?.absoluteString.contains("C%2B%2B") == true && query(google) == "C++ templates",
                     "a plus sign is sent encoded, so C++ is not read back as C followed by spaces")
        let duck = ScreenSearchTextProvider.duckDuckGo.searchURL(for: "café & tea #1")
        suite.expect(duck?.host == "duckduckgo.com" && query(duck) == "café & tea #1",
                     "ampersands, hashes and accents survive as part of the query")
        suite.expect(query(ScreenSearchTextProvider.bing.searchURL(for: "  line one\n\nline\ttwo  "))
                        == "line one line two",
                     "recognized line breaks and runs of spaces become one line of words")
        suite.expect(ScreenSearchTextProvider.google.searchURL(for: " \n\t ") == nil,
                     "blank recognized text produces no search instead of an empty results page")

        let long = Array(repeating: "word", count: 200).joined(separator: " ")
        let cut = ScreenSearchSupport.normalizedQuery(long)
        suite.expect(cut.count <= ScreenSearchSupport.maxQueryLength && cut.hasSuffix("word")
                        && !cut.hasSuffix(" "),
                     "an overlong text stops at the last whole word that fits")
        suite.expect(ScreenSearchSupport.normalizedQuery(String(repeating: "x", count: 500)).count
                        == ScreenSearchSupport.maxQueryLength,
                     "a single overlong token is cut at the limit")

        suite.expect(ScreenSearchTextProvider.sanitized("bing") == .bing
                        && ScreenSearchTextProvider.sanitized("altavista") == .google
                        && ScreenSearchTextProvider.sanitized(nil) == .google,
                     "an unknown or missing text provider falls back to the default")
        suite.expect(ScreenSearchImageProvider.sanitized("tinEye") == .tinEye
                        && ScreenSearchImageProvider.sanitized("bingVisual") == .googleImages,
                     "an unknown image provider falls back to the default")
        suite.expect(ScreenSearchImageProvider.allCases.allSatisfy {
                        $0.uploadPageURL.scheme == "https" && $0.uploadPageURL.query == nil
                     },
                     "image providers open their public page over HTTPS and carry nothing in the address")

        suite.expect(ScreenSearchSupport.searchableText("•") == nil
                        && ScreenSearchSupport.searchableText(" — · ") == nil
                        && ScreenSearchSupport.searchableText("•  Step 2\n") == "• Step 2"
                        && ScreenSearchSupport.searchableText("東京") == "東京",
                     "marks Vision reads off a picture are not text, but real words in any script are")
        suite.expect(ScreenSearchSupport.preferredMode(recognizedText: "•") == .image,
                     "a picture that Vision reads as a bullet stays an image search")
        suite.expect(ScreenSearchSupport.preferredMode(recognizedText: "hello") == .text
                        && ScreenSearchSupport.preferredMode(recognizedText: "  \n") == .image
                        && ScreenSearchSupport.preferredMode(recognizedText: nil) == .image,
                     "a selection starts as a text search only when text was recognized")
    }

    private static func runGeometry(_ suite: TestSuite) {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)

        // A rough circle around a word near (200, 100).
        let circle = stride(from: 0.0, to: 2 * Double.pi, by: 0.2).map {
            CGPoint(x: 200 + 60 * cos($0), y: 100 + 20 * sin($0))
        }
        if let selected = ScreenSearchSupport.selection(fromStroke: circle, in: screen) {
            suite.expect(selected.contains(CGRect(x: 141, y: 81, width: 118, height: 38))
                            && selected.width <= 120 + 2 * ScreenSearchSupport.strokePadding + 2,
                         "a circle selects its bounding box with a little padding")
        } else {
            suite.expect(false, "a circle selects an area")
        }

        let jitter = [CGPoint(x: 50, y: 50), CGPoint(x: 52, y: 49), CGPoint(x: 51, y: 53)]
        suite.expect(ScreenSearchSupport.isTap(jitter)
                        && ScreenSearchSupport.selection(fromStroke: jitter, in: screen) == nil,
                     "a press that barely moves is a tap, not a selection")
        let edge = [CGPoint(x: 990, y: 10), CGPoint(x: 1100, y: -40), CGPoint(x: 1060, y: 60)]
        let clamped = ScreenSearchSupport.selection(fromStroke: edge, in: screen)
        suite.expect(clamped.map { screen.contains($0) } == true,
                     "a stroke that runs off the screen selects only what is on it")
        let line = [CGPoint(x: 100, y: 300), CGPoint(x: 400, y: 301)]
        suite.expect(ScreenSearchSupport.selection(fromStroke: line, in: screen).map {
                        $0.height >= ScreenSearchSupport.minimumSelectionSide
                     } == true,
                     "a straight underline still selects a searchable band around it")

        suite.expect(ScreenSearchSupport.rectangle(from: CGPoint(x: 300, y: 200), to: CGPoint(x: 100, y: 50),
                                                   in: screen)
                        == CGRect(x: 100, y: 50, width: 200, height: 150),
                     "a rectangle dragged up and to the left is normalized")

        let boxes = [CGRect(x: 100, y: 100, width: 300, height: 20),
                     CGRect(x: 120, y: 102, width: 60, height: 16),
                     CGRect(x: 100, y: 400, width: 200, height: 20)]
        suite.expect(ScreenSearchSupport.textBox(at: CGPoint(x: 150, y: 110), in: boxes) == boxes[1],
                     "a tap selects the smallest recognized text under it")
        suite.expect(ScreenSearchSupport.textBox(at: CGPoint(x: 150, y: 98), in: boxes) == boxes[1]
                        || ScreenSearchSupport.textBox(at: CGPoint(x: 150, y: 98), in: boxes) == boxes[0],
                     "a tap just above a thin line still lands on it")
        suite.expect(ScreenSearchSupport.textBox(at: CGPoint(x: 700, y: 700), in: boxes) == nil,
                     "a tap away from text selects nothing rather than inventing an object")

        let flipped = ScreenSearchSupport.viewRect(forNormalizedBox: CGRect(x: 0.1, y: 0.75, width: 0.2, height: 0.25),
                                                   in: CGSize(width: 1000, height: 800))
        suite.expect(flipped == CGRect(x: 100, y: 0, width: 200, height: 200),
                     "Vision's bottom-left boxes land at the top of the flipped overlay")

        let pixels = ScreenSearchSupport.pixelRect(for: CGRect(x: 10, y: 20, width: 100, height: 50),
                                                   viewSize: CGSize(width: 1000, height: 800),
                                                   imageSize: CGSize(width: 2000, height: 1600))
        suite.expect(pixels == CGRect(x: 20, y: 40, width: 200, height: 100),
                     "a Retina capture maps points to twice as many pixels")
        suite.expect(ScreenSearchSupport.pixelRect(for: CGRect(x: 950, y: 750, width: 100, height: 100),
                                                   viewSize: CGSize(width: 1000, height: 800),
                                                   imageSize: CGSize(width: 1000, height: 800))
                        == CGRect(x: 950, y: 750, width: 50, height: 50),
                     "a crop is clamped to the captured image")
        suite.expect(ScreenSearchSupport.pixelRect(for: CGRect(x: 2000, y: 2000, width: 10, height: 10),
                                                   viewSize: CGSize(width: 1000, height: 800),
                                                   imageSize: CGSize(width: 1000, height: 800)) == nil,
                     "a selection entirely off the image has no pixels")

        let selection = CGRect(x: 100, y: 100, width: 200, height: 100)
        let dragged = ScreenSearchSupport.resized(selection, dragging: .topLeft, to: CGPoint(x: 500, y: 500),
                                                  in: screen)
        suite.expect(dragged.width == ScreenSearchSupport.minimumSelectionSide
                        && dragged.height == ScreenSearchSupport.minimumSelectionSide
                        && dragged.maxX == selection.maxX && dragged.maxY == selection.maxY,
                     "dragging a grip past the opposite corner stops at the minimum instead of inverting")
        let widened = ScreenSearchSupport.resized(selection, dragging: .right, to: CGPoint(x: 5000, y: 0),
                                                  in: screen)
        suite.expect(widened.maxX == screen.maxX && widened.minY == selection.minY
                        && widened.height == selection.height,
                     "an edge grip changes one dimension and stays on screen")
        suite.expect(ScreenSearchSupport.handle(at: CGPoint(x: 301, y: 151), of: selection) == .right
                        && ScreenSearchSupport.handle(at: CGPoint(x: 200, y: 150), of: selection) == nil,
                     "grips are hit near their dot, not in the middle of the selection")
        suite.expect(ScreenSearchSupport.moved(selection, by: CGSize(width: -500, height: 2000), in: screen)
                        == CGRect(x: 0, y: 700, width: 200, height: 100),
                     "moving a selection keeps all of it on screen")
    }

    private static func runNavigation(_ suite: TestSuite) {
        typealias Decision = ScreenSearchSupport.NavigationDecision
        func decision(_ raw: String, clicked: Bool) -> Decision {
            ScreenSearchSupport.navigationDecision(for: URL(string: raw), userClicked: clicked)
        }
        suite.expect(decision("https://www.google.com/search?q=a", clicked: false) == .allow
                        && decision("http://example.com", clicked: true) == .allow
                        && decision("about:blank", clicked: false) == .allow,
                     "web pages, including redirects nobody clicked, stay in the panel")
        suite.expect(decision("mailto:someone@example.com", clicked: true) == .openExternally
                        && decision("mailto:someone@example.com", clicked: false) == .deny,
                     "another app opens only from a link the person clicked")
        suite.expect(decision("file:///etc/hosts", clicked: true) == .deny
                        && decision("javascript:alert(1)", clicked: true) == .deny,
                     "local files and script addresses never load from a results page")
        suite.expect(ScreenSearchSupport.navigationDecision(for: nil, userClicked: true) == .deny,
                     "a navigation without an address is refused")

        suite.expect(ScreenSearchSupport.uploadHost(for: URL(string: "https://www.google.com/x")) == "google.com"
                        && ScreenSearchSupport.uploadHost(for: URL(string: "https://tineye.com/")) == "tineye.com"
                        && ScreenSearchSupport.uploadHost(for: nil) == nil,
                     "the upload confirmation names the receiving site")
        suite.expect(ScreenSearchSupport.isUploadDirectoryName(ScreenSearchSupport.uploadDirectoryPrefix + "A1")
                        && !ScreenSearchSupport.isUploadDirectoryName(ScreenSearchSupport.uploadDirectoryPrefix)
                        && !ScreenSearchSupport.isUploadDirectoryName("com.apple.something"),
                     "the launch sweep only matches folders Screen Search created")
    }

    private static func runCatalog(_ suite: TestSuite) {
        let feature = AppFeature.screenSearch
        suite.expect(feature.group == .tools && feature.permissions == [.screenRecording]
                        && feature.onboardingPermissions.isEmpty && !feature.installedByDefault,
                     "Screen Search is an opt-in tool that asks for Screen Recording only when used")
        suite.expect(feature.enabledKeys == [DefaultsKey.screenSearchShortcutEnabled]
                        && Defaults.registeredDefaults[DefaultsKey.screenSearchShortcutEnabled] as? Bool == false,
                     "its shortcut is off until the feature is installed")
        suite.expect(!feature.monitorsPermissionChanges(boolFor: { _ in true }),
                     "an installed Screen Search does not poll permissions in the background")
        suite.expect(feature.settingsDestination
                        == FeatureSettingsDestination(.quickTools, sectionAnchor: .screenSearch),
                     "the hub row opens the Screen Search section in Quick tools")

        let suiteName = "com.vorssaint.tests.screen-search.\(UUID().uuidString)"
        if let defaults = UserDefaults(suiteName: suiteName) {
            feature.enableOnFirstInstall(in: defaults, savedValues: [:])
            suite.expect(defaults.bool(forKey: DefaultsKey.screenSearchShortcutEnabled),
                         "installing Screen Search turns its shortcut on")
            defaults.set(false, forKey: DefaultsKey.screenSearchShortcutEnabled)
            feature.enableOnFirstInstall(in: defaults,
                                         savedValues: [DefaultsKey.screenSearchShortcutEnabled: false])
            suite.expect(!defaults.bool(forKey: DefaultsKey.screenSearchShortcutEnabled),
                         "reinstalling keeps a shortcut the person turned off")
            defaults.removePersistentDomain(forName: suiteName)
        }

        let role = GlobalShortcutRole.screenSearch
        suite.expect(role.feature == .screenSearch
                        && role.requiredEnableKeys == [DefaultsKey.screenSearchShortcutEnabled]
                        && role.storageKey == DefaultsKey.screenSearchShortcut
                        && Defaults.registeredDefaults[DefaultsKey.screenSearchShortcut] as? String
                            == GlobalShortcut.screenSearchDefault.storageValue,
                     "the shortcut role follows the feature and its own switch")
        suite.expect(!GlobalShortcutRole.allCases.contains { $0 != role && $0.defaultShortcut == role.defaultShortcut },
                     "the default combination is not another shortcut's default")
        suite.expect(GlobalShortcutRole.featuresToSilenceWhileRecording.contains(.screenSearch),
                     "recording another shortcut silences Screen Search's key")

        let backup = SettingsBackupSupport.exportKeys()
        suite.expect(backup.contains(DefaultsKey.screenSearchShortcut)
                        && backup.contains(DefaultsKey.screenSearchShortcutEnabled)
                        && backup.contains(DefaultsKey.screenSearchTextProvider)
                        && backup.contains(DefaultsKey.screenSearchImageProvider)
                        && backup.contains(feature.availabilityKey),
                     "Screen Search choices travel with the settings backup")
        suite.expect(Defaults.registeredDefaults[DefaultsKey.screenSearchTextProvider] as? String
                        == ScreenSearchTextProvider.fallback.rawValue
                        && Defaults.registeredDefaults[DefaultsKey.screenSearchImageProvider] as? String
                        == ScreenSearchImageProvider.fallback.rawValue,
                     "provider defaults are registered")
    }

    private static func runStrings(_ suite: TestSuite) {
        for language in AppLanguage.allCases {
            let s = FeatureStrings.screenSearch(language)
            let all = Mirror(reflecting: s).children.compactMap { $0.value as? String }
            suite.expect(all.count == Mirror(reflecting: s).children.count && all.allSatisfy {
                            !$0.trimmingCharacters(in: .whitespaces).isEmpty
                         },
                         "\(language.rawValue): every Screen Search string is filled in")
            for format in [s.imageBannerFormat, s.uploadTitleFormat, s.uploadMessageFormat] {
                suite.expect(format.components(separatedBy: "%@").count == 2
                                && !format.contains("%d") && !format.contains("%s"),
                             "\(language.rawValue): '\(format.prefix(30))' takes exactly one name")
            }
        }
    }
}
