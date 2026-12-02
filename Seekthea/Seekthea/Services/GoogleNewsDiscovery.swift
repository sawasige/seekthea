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

        pruneStaleDomains(context: context)

        // RSS検出して提案（1件ずつ保存）
        await detectFeedsForCandidates(context: context, presetFeedURLs: presetFeedURLs, onProgress: onProgress)
    }

    // MARK: - Private

    /// Google ニュースに長く出てこないドメインを削除する。
    /// 削除しないと、一度でも見かけたドメインが永遠に残り、RSS 検出の対象も増え続ける。
    /// - 提案もスキップもしていないドメイン: 最後に見かけてから 30 日
    /// - 提案中のドメイン: 提案してから 30 日（提案中は lastSeenAt を更新しないので、提案した時点の日時になっている）
    /// スキップ・登録したドメイン（isRejected）は、ユーザーの判断の記録なので残す
    private func pruneStaleDomains(context: ModelContext) {
        guard let cutoff = Calendar.current.date(byAdding: .day, value: -Self.retentionDays, to: Date()) else { return }
        let predicate = #Predicate<DiscoveredDomain> { !$0.isRejected && $0.lastSeenAt < cutoff }
        try? context.delete(model: DiscoveredDomain.self, where: predicate)
        try? context.save()
    }

    private static let retentionDays = 30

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
        let existingSuggested = (try? context.fetch(FetchDescriptor(predicate: suggestedPredicate))) ?? []
        var toVerify: [(index: Int, feedURL: URL)] = []
        for (index, d) in existingSuggested.enumerated() {
            guard let feedURL = d.detectedFeedURL else {
                d.isSuggested = false
                continue
            }
            if knownFeedURLs.contains(feedURL) {
                d.isSuggested = false
                continue
            }
            toVerify.append((index, feedURL))
        }
        // 通信は並行して行い、結果の反映はこの actor 上で行う（モデルは actor の外に出さない）
        await forEachConcurrently(toVerify, limit: Self.concurrencyLimit) { item in
            // ネットワークエラーで metadata=nil の場合は判断保留（false）
            let isEmpty = await RSSDetector.feedMetadata(from: item.feedURL)?.itemCount == 0
            return (item, isEmpty)
        } onResult: { done, result in
            onProgress?("提案中のソースを確認中... (\(done)/\(toVerify.count))")
            let (item, isEmpty) = result
            // 空フィードと確定したらリセットして再 detect 対象に戻す
            // (例: WordPress のコメントフィードが拾われていたケース)
            if isEmpty {
                let d = existingSuggested[item.index]
                d.isSuggested = false
                d.detectedFeedURL = nil
                d.feedTitle = nil
                d.lastDetectAttemptAt = nil
            } else {
                suggestedFeedURLs.insert(item.feedURL)
            }
        }
        try? context.save()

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
        let domains = candidates.map(\.domain)
        let known = knownFeedURLs

        var found = 0
        await forEachConcurrently(Array(domains.indices), limit: Self.concurrencyLimit) { index -> (Int, (URL, RSSDetector.FeedMetadata)?) in
            guard let siteURL = URL(string: "https://\(domains[index])"),
                  let feedURL = await RSSDetector.detectFeed(from: siteURL),
                  !known.contains(feedURL),
                  let metadata = await RSSDetector.feedMetadata(from: feedURL) else { return (index, nil) }
            return (index, (feedURL, metadata))
        } onResult: { done, result in
            let (index, detected) = result
            let candidate = candidates[index]
            // 結果に関係なく試行日時を記録する（7日間は再試行しない）
            candidate.lastDetectAttemptAt = Date()
            defer {
                onProgress?("新しいソースを検索中... (\(done)/\(candidates.count))\(found > 0 ? " \(found)件発見" : "")")
                try? context.save()
            }
            guard let (feedURL, metadata) = detected else { return }
            // 発見内で同じ feedURL が既に suggested 済みならスキップ
            // 記事が 0 件のフィード（lmaga.jp, mantan-web.jp 等）は提案しない
            guard !suggestedFeedURLs.contains(feedURL), metadata.itemCount > 0 else { return }
            candidate.detectedFeedURL = feedURL
            candidate.feedTitle = metadata.title
            candidate.isSuggested = true
            suggestedFeedURLs.insert(feedURL)
            found += 1
        }
    }

    /// 同時に処理する件数。サイトごとの通信待ちを重ねて、全体の待ち時間を短くする
    private static let concurrencyLimit = 8

    /// items の各要素に work を最大 limit 件ずつ並行して実行し、終わった順に onResult を呼ぶ。
    /// onResult はこの actor 上で実行されるので、SwiftData のモデルを触ってよい
    private func forEachConcurrently<Item: Sendable, Result: Sendable>(
        _ items: [Item],
        limit: Int,
        work: @escaping @Sendable (Item) async -> Result,
        onResult: (_ done: Int, Result) -> Void
    ) async {
        await withTaskGroup(of: Result.self) { group in
            var iterator = items.makeIterator()
            for _ in 0..<limit {
                guard let item = iterator.next() else { break }
                group.addTask { await work(item) }
            }
            var done = 0
            for await result in group {
                done += 1
                onResult(done, result)
                if let item = iterator.next() {
                    group.addTask { await work(item) }
                }
            }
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
