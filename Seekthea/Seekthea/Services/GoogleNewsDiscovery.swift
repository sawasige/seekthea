import Foundation
import FeedKit
import SwiftData

actor GoogleNewsDiscovery {
    private let modelContainer: ModelContainer

    // Google ニュースのトピック ID (CAAqK…) は不定期に廃止される。
    // section/topic/<NAME> 形式は 302 で最新のトピック ID にリダイレクトされるので、
    // URLSession の自動リダイレクト追跡で常に最新フィードを取得できる。
    static let discoveryFeeds: [(name: String, url: URL)] = [
        ("トップ", URL(string: "https://news.google.com/rss?hl=ja&gl=JP&ceid=JP:ja")!),
        ("国際", URL(string: "https://news.google.com/rss/headlines/section/topic/WORLD?hl=ja&gl=JP&ceid=JP:ja")!),
        ("国内", URL(string: "https://news.google.com/rss/headlines/section/topic/NATION?hl=ja&gl=JP&ceid=JP:ja")!),
        ("テクノロジー", URL(string: "https://news.google.com/rss/headlines/section/topic/TECHNOLOGY?hl=ja&gl=JP&ceid=JP:ja")!),
        ("ビジネス", URL(string: "https://news.google.com/rss/headlines/section/topic/BUSINESS?hl=ja&gl=JP&ceid=JP:ja")!),
        ("エンタメ", URL(string: "https://news.google.com/rss/headlines/section/topic/ENTERTAINMENT?hl=ja&gl=JP&ceid=JP:ja")!),
        ("スポーツ", URL(string: "https://news.google.com/rss/headlines/section/topic/SPORTS?hl=ja&gl=JP&ceid=JP:ja")!),
        ("サイエンス", URL(string: "https://news.google.com/rss/headlines/section/topic/SCIENCE?hl=ja&gl=JP&ceid=JP:ja")!),
        ("健康", URL(string: "https://news.google.com/rss/headlines/section/topic/HEALTH?hl=ja&gl=JP&ceid=JP:ja")!),
    ]

    init(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
    }

    func discoverNewSources(presetFeedURLs: Set<URL> = [], onProgress: (@Sendable (String) -> Void)? = nil) async {
        let context = ModelContext(modelContainer)

        var discoveredDomains: [String: Int] = [:]

        for (index, feed) in Self.discoveryFeeds.enumerated() {
            onProgress?("話題のサイトを収集中... (\(index + 1)/\(Self.discoveryFeeds.count))")
            guard let (data, _) = try? await URLSession.shared.data(from: feed.url) else { continue }
            let parser = FeedParser(data: data)
            guard case .success(.rss(let rssFeed)) = parser.parse() else { continue }

            for item in rssFeed.items ?? [] {
                if let sourceURL = item.source?.attributes?.url,
                   let url = URL(string: sourceURL),
                   let domain = extractDomain(from: url),
                   !domain.contains("google.") {
                    discoveredDomains[domain, default: 0] += 1
                    continue
                }

                if let link = item.link, let url = URL(string: link) {
                    if let domain = extractDomain(from: url), !domain.contains("google.") {
                        discoveredDomains[domain, default: 0] += 1
                        continue
                    }

                    if let resolved = await resolveGoogleNewsURL(url),
                       let domain = extractDomain(from: resolved),
                       !domain.contains("google.") {
                        discoveredDomains[domain, default: 0] += 1
                    }
                }
            }
        }

        // 発見したドメインをDBに記録
        for (domain, count) in discoveredDomains {
            let predicate = #Predicate<DiscoveredDomain> { $0.domain == domain }
            if let existing = try? context.fetch(FetchDescriptor(predicate: predicate)).first {
                if !existing.isRejected {
                    if !existing.isSuggested {
                        existing.lastSeenAt = Date()
                    }
                    existing.mentionCount += count
                }
            } else {
                let discovered = DiscoveredDomain(domain: domain)
                discovered.mentionCount = count
                context.insert(discovered)
            }
        }

        try? context.save()

        // RSS検出して提案（1件ずつ保存）
        await detectFeedsForCandidates(context: context, presetFeedURLs: presetFeedURLs, onProgress: onProgress)
    }

    // MARK: - Private

    private func extractDomain(from url: URL) -> String? {
        guard let host = url.host() else { return nil }
        return host.replacingOccurrences(of: "www.", with: "")
    }

    private func detectFeedsForCandidates(context: ModelContext, presetFeedURLs: Set<URL>, onProgress: (@Sendable (String) -> Void)? = nil) async {
        // 既知 feedURL（登録済みSource + プリセット）を集める
        let allSources = (try? context.fetch(FetchDescriptor<Source>())) ?? []
        var knownFeedURLs = Set(allSources.map(\.feedURL))
        knownFeedURLs.formUnion(presetFeedURLs)

        // 既存の suggested レコードを一括検証して
        // (1) RSS リンク消失 (2) 登録済みと重複 (3) 空フィード(items=0) のいずれかならリセット
        // 生き残った feedURL は発見内重複排除用に集める
        let suggestedPredicate = #Predicate<DiscoveredDomain> {
            $0.isSuggested && !$0.isRejected
        }
        var suggestedFeedURLs = Set<URL>()
        if let existingSuggested = try? context.fetch(FetchDescriptor(predicate: suggestedPredicate)) {
            for (index, d) in existingSuggested.enumerated() {
                onProgress?("提案中のソースを確認中... (\(index + 1)/\(existingSuggested.count))")
                guard let feedURL = d.detectedFeedURL else {
                    d.isSuggested = false
                    continue
                }
                if knownFeedURLs.contains(feedURL) {
                    d.isSuggested = false
                    continue
                }
                // 空フィードと確定したらリセットして再 detect 対象に戻す
                // (例: WordPress のコメントフィードが拾われていたケース)
                // ネットワークエラーで metadata=nil の場合は判断保留
                if let metadata = await RSSDetector.feedMetadata(from: feedURL),
                   metadata.itemCount == 0 {
                    d.isSuggested = false
                    d.detectedFeedURL = nil
                    d.feedTitle = nil
                    d.lastDetectAttemptAt = nil
                    continue
                }
                suggestedFeedURLs.insert(feedURL)
            }
        }

        // detect リトライ間隔（前回試行から 7 日経たないと再試行しない）
        let detectRetryCutoff = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? .distantPast
        // 1回しか言及されてないノイズは候補から除外（2回以上の言及があれば信頼）
        let mentionThreshold = 2

        // SwiftData の #Predicate は強制アンラップ（lastDetectAttemptAt!）を
        // サポートせず、fetch が実行時に unsupportedPredicate で失敗する。
        // nil は「未試行」なので distantPast 扱いにして必ず候補に含める
        let distantPast = Date.distantPast
        let predicate = #Predicate<DiscoveredDomain> {
            !$0.isRejected
                && !$0.isSuggested
                && $0.mentionCount >= mentionThreshold
                && ($0.lastDetectAttemptAt ?? distantPast) < detectRetryCutoff
        }
        guard let candidates = try? context.fetch(FetchDescriptor(predicate: predicate)) else { return }

        var found = 0
        for (index, candidate) in candidates.enumerated() {
            onProgress?("新しいソースを検索中... (\(index + 1)/\(candidates.count))\(found > 0 ? " \(found)件発見" : "")")
            candidate.lastDetectAttemptAt = Date()
            guard let siteURL = URL(string: "https://\(candidate.domain)") else { continue }
            if let feedURL = await RSSDetector.detectFeed(from: siteURL) {
                // 既知 feedURL（登録済み or プリセット）と一致したら候補から外す
                if knownFeedURLs.contains(feedURL) {
                    continue
                }
                // 発見内で同じ feedURL が既に suggested 済みならスキップ
                if suggestedFeedURLs.contains(feedURL) {
                    continue
                }
                // 記事が 0 件のフィード（lmaga.jp, mantan-web.jp 等）は提案しない
                // lastDetectAttemptAt は既に記録済みなので 7日間は再試行されない
                guard let metadata = await RSSDetector.feedMetadata(from: feedURL),
                      metadata.itemCount > 0 else {
                    continue
                }
                candidate.detectedFeedURL = feedURL
                candidate.feedTitle = metadata.title
                candidate.isSuggested = true
                suggestedFeedURLs.insert(feedURL)
                found += 1
            }
            try? context.save()
        }
    }

    /// Google Newsのリダイレクトを追跡して実際のURLを取得
    private func resolveGoogleNewsURL(_ url: URL) async -> URL? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        let delegate = RedirectCatcher()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        // GETで実際にリクエスト（HEADだとリダイレクトしないサイトがある）
        _ = try? await session.data(from: url)
        return delegate.redirectedURL
    }
}

/// リダイレクト先URLをキャッチするデリゲート
private final class RedirectCatcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    var redirectedURL: URL?

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        redirectedURL = request.url
        completionHandler(nil) // リダイレクトを追跡せず止める
    }
}
