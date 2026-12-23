import Foundation

/// "Play X on YouTube" as one step: open the results page, press the first
/// video, prove the watch page loaded.
///
/// The planner could not do this by looking: the first video sits ~940 nodes
/// deep in Chrome's AX tree, past what a screen listing holds (measured
/// 2026-09-28). Owner decision: the command ends with the first result
/// playing.
enum YouTubeSkill {
    private static let hosts: Set<String> = [
        "youtube.com", "www.youtube.com", "m.youtube.com",
    ]
    private static let resultsPath = "/results"
    private static let queryKey = "search_query"
    private static let watchPath = "/watch"
    private static let videoKey = "v"

    /// `lofi beats` → https://www.youtube.com/results?search_query=lofi%20beats
    static func resultsURL(query: String) -> URL? {
        var parts = URLComponents(string: "https://www.youtube.com\(resultsPath)")
        parts?.queryItems = [URLQueryItem(name: queryKey, value: query)]
        return parts?.url
    }

    /// A YouTube watch page: `/watch?v=<id>`.
    static func isWatchURL(_ url: URL) -> Bool {
        guard isYouTube(url),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.path == watchPath
        else { return false }
        return parts.queryItems?.contains {
            $0.name == videoKey && !($0.value ?? "").isEmpty
        } == true
    }

    /// Whether `page` shows the search `opened` asked for. The browser may
    /// re-encode the query ("+" vs "%20"), so the decoded words compare.
    static func sameSearch(_ page: URL, _ opened: URL) -> Bool {
        guard let shown = searchQuery(of: page) else { return false }
        return shown == searchQuery(of: opened)
    }

    /// The decoded, case-folded search words of a results URL.
    private static func searchQuery(of url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", isYouTube(url),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.path == resultsPath,
              let raw = parts.percentEncodedQueryItems?
                .first(where: { $0.name == queryKey })?.value
        else { return nil }

        // Form encoding: "+" is a space, then percent escapes.
        let decoded = raw.replacingOccurrences(of: "+", with: " ")
            .removingPercentEncoding ?? raw
        let words = decoded.lowercased().split(whereSeparator: \.isWhitespace)
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    private static func isYouTube(_ url: URL) -> Bool {
        hosts.contains(url.host?.lowercased() ?? "")
    }
}

/// What playing a video proved: this browser now shows a watch page.
struct ActionVideoReceipt: Equatable {
    let appName: String
    let bundleID: String
    let watchURL: URL
}
