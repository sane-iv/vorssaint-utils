// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import CoreGraphics
import Foundation

/// A public results page that takes the query in its address. Loading it in
/// the panel is the same request a browser makes from the provider's own
/// search box: no key, no private endpoint, nothing read back from the page.
enum ScreenSearchTextProvider: String, CaseIterable, Identifiable {
    case google, bing, duckDuckGo

    static let fallback = ScreenSearchTextProvider.google

    var id: String { rawValue }

    /// Brand names, shown as they are in every language.
    var displayName: String {
        switch self {
        case .google: return "Google"
        case .bing: return "Bing"
        case .duckDuckGo: return "DuckDuckGo"
        }
    }

    private var base: String {
        switch self {
        case .google: return "https://www.google.com/search"
        case .bing: return "https://www.bing.com/search"
        case .duckDuckGo: return "https://duckduckgo.com/"
        }
    }

    func searchURL(for query: String) -> URL? {
        let normalized = ScreenSearchSupport.normalizedQuery(query)
        guard !normalized.isEmpty, var components = URLComponents(string: base) else { return nil }
        components.queryItems = [URLQueryItem(name: "q", value: normalized)]
        // `+` is legal in a query, so URLComponents leaves it alone, and every
        // provider here reads it back as a space. "C++" would search for "C".
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    static func sanitized(_ raw: String?) -> ScreenSearchTextProvider {
        raw.flatMap(ScreenSearchTextProvider.init(rawValue:)) ?? fallback
    }
}

/// A public page where a person searches by an image they choose. None of
/// them takes an image in its address, so the panel opens the page and the
/// person starts the upload with the page's own control; the app only answers
/// the file request that control makes, after asking.
enum ScreenSearchImageProvider: String, CaseIterable, Identifiable {
    case googleImages, tinEye

    static let fallback = ScreenSearchImageProvider.googleImages

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .googleImages: return "Google Images"
        case .tinEye: return "TinEye"
        }
    }

    var uploadPageURL: URL {
        switch self {
        case .googleImages: return URL(string: "https://images.google.com/")!
        case .tinEye: return URL(string: "https://tineye.com/")!
        }
    }

    static func sanitized(_ raw: String?) -> ScreenSearchImageProvider {
        raw.flatMap(ScreenSearchImageProvider.init(rawValue:)) ?? fallback
    }
}

enum ScreenSearchMode: String, Equatable {
    case text, image
}

/// The eight grips on a selection, in reading order.
enum ScreenSearchHandle: CaseIterable {
    case topLeft, top, topRight, left, right, bottomLeft, bottom, bottomRight
}

/// Pure decisions behind the overlay and the panel. Geometry is in the
/// overlay's flipped view space (top-left origin, points), which is also the
/// orientation of the captured image, so mapping to pixels is a plain scale.
enum ScreenSearchSupport {
    /// Long enough for a paragraph, short enough that every provider accepts
    /// the address. Longer recognized text is cut at a word boundary.
    static let maxQueryLength = 400
    /// A press that travels less than this is a tap, not a stroke.
    static let tapTolerance: CGFloat = 6
    /// Room added around a drawn stroke so a circle drawn tight around a word
    /// still includes its edges.
    static let strokePadding: CGFloat = 8
    /// Smallest selection worth searching, in points.
    static let minimumSelectionSide: CGFloat = 12
    static let handleHitRadius: CGFloat = 9

    /// One line of the query: whitespace and line breaks collapse to single
    /// spaces, and an overlong text stops at the last word that fits.
    static func normalizedQuery(_ text: String, limit: Int = maxQueryLength) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        let prefix = String(collapsed.prefix(limit))
        if let lastSpace = prefix.lastIndex(of: " "), lastSpace > prefix.startIndex {
            return String(prefix[..<lastSpace])
        }
        return prefix
    }

    /// Recognized text worth searching, as one line. Vision reads round
    /// shapes and marks as "•", "O" or "—" now and then; text with no letter
    /// or digit in it is treated as no text, so a picture stays an image
    /// search instead of a search for a bullet.
    static func searchableText(_ recognized: String?) -> String? {
        let query = normalizedQuery(recognized ?? "")
        guard query.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains) else { return nil }
        return query
    }

    /// The mode a finished selection starts in: text when any was recognized.
    static func preferredMode(recognizedText: String?) -> ScreenSearchMode {
        searchableText(recognizedText) == nil ? .image : .text
    }

    static func isTap(_ points: [CGPoint], tolerance: CGFloat = tapTolerance) -> Bool {
        guard let first = points.first else { return false }
        return points.allSatisfy { abs($0.x - first.x) <= tolerance && abs($0.y - first.y) <= tolerance }
    }

    static func boundingRect(of points: [CGPoint]) -> CGRect? {
        guard let first = points.first else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x); maxX = max(maxX, point.x)
            minY = min(minY, point.y); maxY = max(maxY, point.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// The area a circle or scribble asks for: the stroke's bounds with a
    /// little padding, kept on the screen. A stroke too small to mean an area
    /// returns nil so the caller can treat it as a tap.
    static func selection(fromStroke points: [CGPoint],
                          in bounds: CGRect,
                          padding: CGFloat = strokePadding,
                          minimumSide: CGFloat = minimumSelectionSide) -> CGRect? {
        guard !isTap(points), let rect = boundingRect(of: points) else { return nil }
        let padded = rect.insetBy(dx: -padding, dy: -padding).intersection(bounds)
        guard !padded.isNull, padded.width >= minimumSide, padded.height >= minimumSide else { return nil }
        return padded.integral.intersection(bounds)
    }

    /// The rectangle between a press and the pointer, kept on the screen.
    static func rectangle(from start: CGPoint, to end: CGPoint, in bounds: CGRect) -> CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
               width: abs(end.x - start.x), height: abs(end.y - start.y))
            .intersection(bounds)
    }

    /// The recognized text line under a tap: the smallest box containing the
    /// point, allowing a few points of slack around thin lines. Nil when the
    /// tap is not on text, so a tap never pretends to have found an object.
    static func textBox(at point: CGPoint, in boxes: [CGRect], slack: CGFloat = 4) -> CGRect? {
        boxes
            .filter { $0.insetBy(dx: -slack, dy: -slack).contains(point) }
            .min { $0.width * $0.height < $1.width * $1.height }
    }

    /// A tapped text line as a selection: padded like a stroke, on screen.
    static func selection(forTextBox box: CGRect, in bounds: CGRect) -> CGRect {
        box.insetBy(dx: -strokePadding / 2, dy: -strokePadding / 2).intersection(bounds).integral
            .intersection(bounds)
    }

    /// Vision reports boxes normalized with a bottom-left origin. The overlay
    /// is flipped, so y is mirrored while scaling.
    static func viewRect(forNormalizedBox box: CGRect, in size: CGSize) -> CGRect {
        CGRect(x: box.minX * size.width,
               y: (1 - box.maxY) * size.height,
               width: box.width * size.width,
               height: box.height * size.height)
    }

    /// The pixels behind a selection. Display captures are taken at the
    /// screen's backing scale, so the factor comes from the two sizes rather
    /// than from the screen, which also covers a capture that came back at
    /// another size.
    static func pixelRect(for viewRect: CGRect, viewSize: CGSize, imageSize: CGSize) -> CGRect? {
        guard viewSize.width > 0, viewSize.height > 0 else { return nil }
        let sx = imageSize.width / viewSize.width
        let sy = imageSize.height / viewSize.height
        let scaled = CGRect(x: viewRect.minX * sx, y: viewRect.minY * sy,
                            width: viewRect.width * sx, height: viewRect.height * sy).integral
        let clamped = scaled.intersection(CGRect(origin: .zero, size: imageSize))
        guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else { return nil }
        return clamped
    }

    /// Which grip, if any, a press lands on.
    static func handle(at point: CGPoint, of rect: CGRect,
                       radius: CGFloat = handleHitRadius) -> ScreenSearchHandle? {
        ScreenSearchHandle.allCases.first { handle in
            let center = handlePoint(handle, of: rect)
            return abs(center.x - point.x) <= radius && abs(center.y - point.y) <= radius
        }
    }

    static func handlePoint(_ handle: ScreenSearchHandle, of rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .top: return CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        }
    }

    /// Drags one grip to `point`. The opposite edges stay put, the result
    /// never inverts or shrinks below the minimum, and it stays on screen.
    static func resized(_ rect: CGRect, dragging handle: ScreenSearchHandle, to point: CGPoint,
                        in bounds: CGRect, minimumSide: CGFloat = minimumSelectionSide) -> CGRect {
        let x = min(max(point.x, bounds.minX), bounds.maxX)
        let y = min(max(point.y, bounds.minY), bounds.maxY)
        var minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY
        switch handle {
        case .topLeft, .left, .bottomLeft: minX = min(x, maxX - minimumSide)
        case .topRight, .right, .bottomRight: maxX = max(x, minX + minimumSide)
        case .top, .bottom: break
        }
        switch handle {
        case .topLeft, .top, .topRight: minY = min(y, maxY - minimumSide)
        case .bottomLeft, .bottom, .bottomRight: maxY = max(y, minY + minimumSide)
        case .left, .right: break
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).intersection(bounds)
    }

    /// Moves a selection by a delta without letting any part leave the screen.
    static func moved(_ rect: CGRect, by delta: CGSize, in bounds: CGRect) -> CGRect {
        var origin = CGPoint(x: rect.minX + delta.width, y: rect.minY + delta.height)
        origin.x = min(max(origin.x, bounds.minX), bounds.maxX - rect.width)
        origin.y = min(max(origin.y, bounds.minY), bounds.maxY - rect.height)
        return CGRect(origin: origin, size: rect.size)
    }

    /// What a navigation inside the panel may do. Web pages stay in the
    /// panel; a link to another kind of app (mail, phone, an app store) is
    /// handed to macOS only when the person clicked it; anything else, such
    /// as `file:` or a page script opening an app on its own, is refused.
    enum NavigationDecision: Equatable {
        case allow, openExternally, deny
    }

    static func navigationDecision(for url: URL?, userClicked: Bool) -> NavigationDecision {
        guard let scheme = url?.scheme?.lowercased() else { return .deny }
        switch scheme {
        case "https", "http", "about", "blob", "data":
            return .allow
        case "file", "javascript":
            return .deny
        default:
            return userClicked ? .openExternally : .deny
        }
    }

    /// The host named in the upload confirmation: where the image would go.
    static func uploadHost(for url: URL?) -> String? {
        guard let host = url?.host, !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// Temporary upload folders carry this prefix so a launch can sweep any
    /// that a crash left behind, and nothing else.
    static let uploadDirectoryPrefix = "vorssaint-screen-search-"

    static func isUploadDirectoryName(_ name: String) -> Bool {
        name.hasPrefix(uploadDirectoryPrefix) && name.count > uploadDirectoryPrefix.count
    }
}
