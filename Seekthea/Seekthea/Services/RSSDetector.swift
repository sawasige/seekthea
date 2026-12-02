import Foundation
import FeedKit

struct RSSDetector {
    /// 応答しないサイトで長く待たないよう、通信の待ち時間に上限を付けたセッション。
    /// URLSession.shared の既定は 60 秒で、検出（HTML＋よくあるパス）だけで 2 分待つサイトがあった
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config)
    }()

    /// サイトURLからRSSフィードを自動検出
    static func detectFeed(from siteURL: URL) async -> URL? {
        // 1. HTMLから<link rel="alternate">を探す
        if let feedURL = await detectFromHTML(siteURL) {
            return feedURL
        }

        // 2. よくあるパスを並行で試す
        return await detectFromCommonPaths(siteURL)
    }

    /// フィードURLから記事タイトルを取得
    static func articleTitles(from url: URL, limit: Int = 3) async -> [String] {
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.cachePolicy = .returnCacheDataElseLoad
        guard let (data, _) = try? await session.data(for: request) else { return [] }
        let parser = FeedKit.FeedParser(data: data)
        guard case .success(let feed) = parser.parse() else { return [] }
        let titles: [String]
        switch feed {
        case .rss(let rss):
            titles = (rss.items ?? []).compactMap { $0.title }
        case .atom(let atom):
            titles = (atom.entries ?? []).compactMap { $0.title }
        case .json(let json):
            titles = (json.items ?? []).compactMap { $0.title }
        }
        return titles
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(limit)
            .map { $0 }
    }

    struct FeedMetadata {
        let title: String?
        /// channel/atom alternate link / json homePageURL から取得したサイトURL
        let siteURL: URL?
        /// フィードに含まれる記事件数。ソース発見時に「空のフィード」を弾くのに使う
        let itemCount: Int
    }

    /// フィードURLからタイトルとサイトURLを取得（RSSでなければnil）
    static func feedMetadata(from url: URL) async -> FeedMetadata? {
        guard let (data, _) = try? await session.data(from: url) else { return nil }
        let parser = FeedKit.FeedParser(data: data)
        guard case .success(let feed) = parser.parse() else { return nil }

        let rawTitle: String?
        let rawSiteURL: String?
        let itemCount: Int
        switch feed {
        case .rss(let rss):
            rawTitle = rss.title
            rawSiteURL = rss.link
            itemCount = rss.items?.count ?? 0
        case .atom(let atom):
            rawTitle = atom.title
            // alternate（または rel未指定）リンクを優先
            rawSiteURL = atom.links?.first(where: { ($0.attributes?.rel ?? "alternate") == "alternate" })?.attributes?.href
                ?? atom.links?.first?.attributes?.href
            itemCount = atom.entries?.count ?? 0
        case .json(let json):
            rawTitle = json.title
            rawSiteURL = json.homePageURL
            itemCount = json.items?.count ?? 0
        }

        let trimmedTitle = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (trimmedTitle?.isEmpty == false) ? trimmedTitle : nil
        let siteURL = rawSiteURL.flatMap { URL(string: $0) }
        return FeedMetadata(title: title, siteURL: siteURL, itemCount: itemCount)
    }

    /// フィードURLからタイトルを取得（RSSでなければnil）
    static func feedTitle(from url: URL) async -> String? {
        await feedMetadata(from: url)?.title
    }

    // MARK: - Private

    private static func detectFromHTML(_ url: URL) async -> URL? {
        guard let (data, _) = try? await session.data(from: url),
              let html = String(data: data, encoding: .utf8) else { return nil }

        let patterns = [
            "<link[^>]+type=\"application/rss\\+xml\"[^>]+href=\"([^\"]*)\"",
            "<link[^>]+type=\"application/atom\\+xml\"[^>]+href=\"([^\"]*)\"",
            "<link[^>]+type=\"application/feed\\+json\"[^>]+href=\"([^\"]*)\"",
            "<link[^>]+href=\"([^\"]*)\"[^>]+type=\"application/rss\\+xml\"",
            "<link[^>]+href=\"([^\"]*)\"[^>]+type=\"application/atom\\+xml\"",
            "<link[^>]+href=\"([^\"]*)\"[^>]+type=\"application/feed\\+json\"",
        ]

        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
               let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               let range = Range(match.range(at: 1), in: html) {
                let href = String(html[range])
                if let feedURL = URL(string: href, relativeTo: url)?.absoluteURL,
                   await isValidFeed(feedURL) {
                    return feedURL
                }
            }
        }
        return nil
    }

    private static func detectFromCommonPaths(_ url: URL) async -> URL? {
        let commonPaths = [
            "/feed", "/rss", "/rss.xml", "/feed.xml", "/feed/rss2",
            "/atom.xml", "/index.xml", "/blog/feed", "/blog/rss",
            "/news/feed", "/news/rss", "/?feed=rss2",
        ]

        return await withTaskGroup(of: URL?.self) { group in
            for path in commonPaths {
                guard let testURL = URL(string: path, relativeTo: url)?.absoluteURL else { continue }
                group.addTask {
                    await isValidFeed(testURL) ? testURL : nil
                }
            }
            for await result in group {
                if let url = result {
                    group.cancelAll()
                    return url
                }
            }
            return nil
        }
    }

    /// FeedKitで実際にパースして有効なフィードか確認
    private static func isValidFeed(_ url: URL) async -> Bool {
        await feedTitle(from: url) != nil
    }
}
