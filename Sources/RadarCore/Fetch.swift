import Foundation
import PDFKit
import SwiftSoup
import FeedKit

public struct FetchedEntry {
    public var externalKey: String
    public var url: String
    public var title: String
    public var summary: String = ""
    public var text: String = ""
    public var publishedAt: Date?
    public var meta: [String: String] = [:]
    public var contentHash: String { sha256(text.isEmpty ? title + "\n" + summary : text) }
}

public struct FetchResult {
    public var entries: [FetchedEntry]
    public var notModified = false
    public var etag: String?
    public var lastModified: String?
    public var title: String?
}

public enum RadarError: LocalizedError {
    case http(Int, String)
    case rateLimited(until: Date)
    case unsupported(String)
    case parse(String)
    public var errorDescription: String? {
        switch self {
        case .http(let c, let m): return "HTTP \(c)\(m.isEmpty ? "" : "：" + m)"
        case .rateLimited(let d): return "被限流，\(d.formatted(date: .omitted, time: .shortened)) 后重试"
        case .unsupported(let m), .parse(let m): return m
        }
    }
}

/// Spaces out GitHub search calls (10/min without a token, 30/min with one) so a burst never trips the limit.
actor Throttle {
    var next = Date.distantPast
    func wait(_ gap: TimeInterval) async {
        let now = Date(), at = max(now, next)
        next = at.addingTimeInterval(gap)
        if at > now { try? await Task.sleep(nanoseconds: UInt64(at.timeIntervalSince(now) * 1e9)) }
    }
}

public final class Fetcher {
    let searchGate = Throttle()
    public var searchGap: TimeInterval?    // nil = by GitHub's limits; tests set 0
    private var injected: URLSession?
    /// Tests inject a stub session; otherwise requests go out through the current route (direct, or the local proxy core).
    public var session: URLSession {
        get { injected ?? NetworkRoute.shared.session(request: 20, resource: 40) }
        set { injected = newValue }
    }
    public var githubToken: () -> String?
    public var searchKey: () -> String?
    public var searchEndpoint = "https://api.exa.ai/search"
    public var githubBase = "https://api.github.com"   // overridable for local end-to-end runs
    /// Overridable JS renderer hook for tests; defaults to `PageRenderer.render` when no stub URLSession is injected.
    public var jsRenderer: (@Sendable (URL) async throws -> String)?

    public init(session: URLSession? = nil, githubToken: @escaping () -> String? = { nil }, searchKey: @escaping () -> String? = { nil }) {
        self.injected = session
        self.githubToken = githubToken
        self.searchKey = searchKey
    }

    struct Response { var data: Data; var status: Int; var headers: [String: String]; var url: URL }

    func get(_ url: URL, headers: [String: String] = [:], maxBytes: Int = 5_000_000) async throws -> Response {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw RadarError.unsupported("仅支持 http(s) 地址") }
        var req = URLRequest(url: url)
        req.setValue("Radar/0.1 (macOS)", forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw RadarError.http(0, "无响应") }
        var h: [String: String] = [:]
        for (k, v) in http.allHeaderFields { h["\(k)".lowercased()] = "\(v)" }
        guard data.count <= maxBytes else { throw RadarError.unsupported("内容过大") }
        return Response(data: data, status: http.statusCode, headers: h, url: http.url ?? url)
    }

    func check(_ r: Response, allow304: Bool) throws {
        if r.status == 304 && allow304 { return }
        if r.status == 429 || (r.status == 403 && (r.headers["x-ratelimit-remaining"] == "0" || r.headers["retry-after"] != nil)) {
            var until = Date().addingTimeInterval(15 * 60)
            if let ra = r.headers["retry-after"], let s = Double(ra) { until = Date().addingTimeInterval(s) }
            else if let reset = r.headers["x-ratelimit-reset"], let t = Double(reset) { until = Date(timeIntervalSince1970: t) }
            throw RadarError.rateLimited(until: until)
        }
        guard (200..<300).contains(r.status) else {
            var msg = ""
            if let o = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any], let m = o["message"] as? String { msg = m }
            throw RadarError.http(r.status, msg)
        }
    }

    func githubHeaders() -> [String: String] {
        var h = ["Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"]
        if let t = githubToken(), !t.isEmpty { h["Authorization"] = "Bearer \(t)" }
        return h
    }

    public func fetch(_ src: SourceSpec, etag: String? = nil, lastModified: String? = nil) async throws -> FetchResult {
        var cond: [String: String] = [:]
        if let etag { cond["If-None-Match"] = etag }
        if let lastModified { cond["If-Modified-Since"] = lastModified }
        switch src.kind {
        case .githubReleases: return try await fetchReleases(src.endpoint, cond: cond)
        case .githubSearch: return try await fetchSearch(src.endpoint, selector: src.selector, cond: cond)
        case .rss: return try await fetchFeed(src.endpoint, cond: cond)
        case .web where src.selector?.hasPrefix("js:") == true, .list where src.selector?.hasPrefix("js:") == true:
            // selector "js:<css>": let a browser engine run the page's JavaScript first
            guard let url = URL(string: src.endpoint) else { throw RadarError.parse("无效地址") }
            let html = try await PageRenderer.render(url)
            let css = String(src.selector!.dropFirst(3))
            return src.kind == .web ? try extractPage(html: html, url: url, selector: css.isEmpty ? nil : css) : try extractList(html: html, url: url)
        case .web: return try await fetchPage(src.endpoint, selector: src.selector, cond: cond)
        case .list: return try await fetchList(src.endpoint, cond: cond)
        case .hackerNews: return try await fetchHackerNews(src.endpoint)
        case .json: return try await fetchJSON(src.endpoint, mapping: src.selector ?? "")
        }
    }

    // MARK: GitHub

    // Fresh formatter per call: ISO8601DateFormatter is not thread-safe under concurrent Engine.checkAll tasks.
    static var iso: ISO8601DateFormatter { ISO8601DateFormatter() }

    func fetchReleases(_ repo: String, cond: [String: String]) async throws -> FetchResult {
        guard let url = URL(string: "\(githubBase)/repos/\(repo)/releases?per_page=30") else { throw RadarError.parse("无效的仓库名：\(repo)") }
        let r = try await get(url, headers: githubHeaders().merging(cond) { $1 }, maxBytes: 25_000_000)   // release notes can be huge (openai/codex)
        if r.status == 304 { return FetchResult(entries: [], notModified: true, etag: cond["If-None-Match"], lastModified: cond["If-Modified-Since"]) }
        try check(r, allow304: true)
        guard let arr = try JSONSerialization.jsonObject(with: r.data) as? [[String: Any]] else { throw RadarError.parse("Releases 响应格式不符") }
        let entries: [FetchedEntry] = arr.compactMap { o in
            guard let id = o["id"] as? Int, let tag = o["tag_name"] as? String else { return nil }
            let html = o["html_url"] as? String ?? "https://github.com/\(repo)/releases/tag/\(tag)"
            let body = o["body"] as? String ?? ""
            var e = FetchedEntry(externalKey: "\(id)", url: html,
                                 title: (o["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tag,
                                 summary: String(body.prefix(500)), text: tag + "\n" + body)
            e.publishedAt = (o["published_at"] as? String).flatMap { Self.iso.date(from: $0) }
            e.meta = ["tag": tag, "prerelease": (o["prerelease"] as? Bool ?? false) ? "1" : "0", "draft": (o["draft"] as? Bool ?? false) ? "1" : "0"]
            return e
        }
        return FetchResult(entries: entries, etag: r.headers["etag"], title: repo)
    }

    /// Optional selector for `.githubSearch`, e.g. `days=7;top=20` for a single ranked top-N window instead of the 3-band topic crawl.
    public static func parseGitHubSearchOptions(_ selector: String?) -> (days: Int, top: Int)? {
        guard let selector, !selector.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var days: Int?, top: Int?
        for part in selector.split(separator: ";") {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let k = part[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let v = Int(part[part.index(after: eq)...].trimmingCharacters(in: .whitespaces))
            if k == "days", let v { days = min(max(v, 1), 90) }
            else if k == "top", let v { top = min(max(v, 1), 100) }
        }
        guard days != nil || top != nil else { return nil }
        return (days ?? 7, top ?? 20)
    }

    /// Three star bands over recent creation dates, merged: fresh risers (14 days, 5+ stars), the middle band (90 days, 30–400 stars)
    /// and the top band (90 days, 400+). One ranking by stars would be filled by mega-projects and hide everything in the middle.
    /// When `selector` specifies `days=N;top=K` (e.g. `days=7;top=20`), fetches a single ranked Top-K list over the last N days.
    func fetchSearch(_ query: String, selector: String? = nil, cond: [String: String]) async throws -> FetchResult {
        if let opt = Self.parseGitHubSearchOptions(selector) {
            var entries = try await searchRepos(query, days: opt.days, stars: ">=10", perPage: opt.top)
            for i in entries.indices {
                entries[i].meta["rank"] = "\(i + 1)"
                entries[i].meta["windowDays"] = "\(opt.days)"
                entries[i].meta["topN"] = "\(opt.top)"
            }
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = (trimmed.isEmpty || trimmed == "*") ? "GitHub 热门新项目（近 \(opt.days) 天 Top \(opt.top)）" : trimmed
            return FetchResult(entries: entries, title: label)
        }
        var seen = Set<Int>(), entries: [FetchedEntry] = []
        for (days, stars) in [(14, ">=5"), (90, "30..400"), (90, ">400")] {
            for e in try await searchRepos(query, days: days, stars: stars, perPage: 100) where seen.insert(Int(e.externalKey) ?? 0).inserted {
                entries.append(e)
            }
        }
        return FetchResult(entries: entries, title: query)
    }

    /// One cheap query, enough to tell a candidate source works and show samples.
    public func sampleSearch(_ query: String, selector: String? = nil) async throws -> FetchResult {
        if let opt = Self.parseGitHubSearchOptions(selector) {
            let items = try await searchRepos(query, days: opt.days, stars: ">=10", perPage: min(opt.top, 20))
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = (trimmed.isEmpty || trimmed == "*") ? "GitHub 热门新项目（近 \(opt.days) 天 Top \(opt.top)）" : trimmed
            return FetchResult(entries: items, title: label)
        }
        var items = try await searchRepos(query, days: 90, stars: "30..400", perPage: 20)
        // a topic whose only projects are days old with a handful of stars is a working source too
        if items.isEmpty { items = try await searchRepos(query, days: 14, stars: ">=5", perPage: 20) }
        return FetchResult(entries: items, title: query)
    }

    func searchRepos(_ query: String, days: Int, stars: String, perPage: Int) async throws -> [FetchedEntry] {
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"; df.timeZone = TimeZone(identifier: "UTC")
        let since = df.string(from: Date().addingTimeInterval(-Double(days) * 86400))
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = (trimmed.isEmpty || trimmed == "*") ? "" : "\(trimmed) "
        var c = URLComponents(string: "\(githubBase)/search/repositories")!
        c.queryItems = [URLQueryItem(name: "q", value: "\(prefix)created:>=\(since) stars:\(stars) fork:false archived:false"),
                        URLQueryItem(name: "sort", value: "stars"), URLQueryItem(name: "order", value: "desc"),
                        URLQueryItem(name: "per_page", value: String(perPage))]
        if githubBase == "https://api.github.com" {
            await searchGate.wait(searchGap ?? ((githubToken() ?? "").isEmpty ? 6.5 : 2.1))
        }
        let r = try await get(c.url!, headers: githubHeaders(), maxBytes: 8_000_000)   // no conditional: query window moves daily
        try check(r, allow304: false)
        guard let o = try JSONSerialization.jsonObject(with: r.data) as? [String: Any], let items = o["items"] as? [[String: Any]]
        else { throw RadarError.parse("搜索响应格式不符") }
        return items.compactMap { i in
            guard let id = i["id"] as? Int, let name = i["full_name"] as? String, let url = i["html_url"] as? String else { return nil }
            if i["fork"] as? Bool == true || i["archived"] as? Bool == true { return nil }
            let desc = i["description"] as? String ?? ""
            let topics = (i["topics"] as? [String]) ?? []
            var e = FetchedEntry(externalKey: "\(id)", url: url, title: name, summary: desc,
                                 text: name + "\n" + desc + "\n" + topics.joined(separator: " "))
            e.publishedAt = (i["created_at"] as? String).flatMap { Self.iso.date(from: $0) }
            e.meta = ["stars": "\(i["stargazers_count"] as? Int ?? 0)", "forks": "\(i["forks_count"] as? Int ?? 0)",
                      "language": i["language"] as? String ?? "", "fullName": name, "topics": topics.joined(separator: ","),
                      "pushed": i["pushed_at"] as? String ?? ""]
            return e
        }
    }

    // MARK: RSS / Atom

    func fetchFeed(_ urlString: String, cond: [String: String]) async throws -> FetchResult {
        guard let url = URL(string: urlString) else { throw RadarError.parse("无效地址") }
        let r = try await get(url, headers: cond)
        if r.status == 304 { return FetchResult(entries: [], notModified: true, etag: cond["If-None-Match"], lastModified: cond["If-Modified-Since"]) }
        try check(r, allow304: true)
        var res = try parseFeed(r.data, base: url)
        res.etag = r.headers["etag"]; res.lastModified = r.headers["last-modified"]
        return res
    }

    func parseFeed(_ data: Data, base: URL) throws -> FetchResult {
        guard case .success(let feed) = FeedParser(data: data).parse() else { throw RadarError.parse("不是有效的 RSS/Atom 内容") }
        var title: String?
        var entries: [FetchedEntry] = []
        func add(id: String?, link: String?, title t: String?, summary: String?, date: Date?) {
            let linkURL = link.flatMap { URL(string: $0, relativeTo: base)?.absoluteString } ?? ""
            let key = (id?.isEmpty == false ? id! : linkURL)
            guard !key.isEmpty else { return }
            let clean = (try? SwiftSoup.parse(summary ?? "").text()) ?? summary ?? ""
            var e = FetchedEntry(externalKey: key, url: linkURL.isEmpty ? base.absoluteString : linkURL,
                                 title: (t ?? linkURL).trimmingCharacters(in: .whitespacesAndNewlines), summary: String(clean.prefix(500)))
            e.publishedAt = date
            entries.append(e)
        }
        switch feed {
        case .rss(let f):
            title = f.title
            for i in f.items ?? [] {
                add(id: i.guid?.value, link: i.link, title: i.title, summary: i.description, date: i.pubDate)
            }
        case .atom(let f):
            title = f.title
            for i in f.entries ?? [] {
                let href = i.links?.first(where: { $0.attributes?.rel == nil || $0.attributes?.rel == "alternate" })?.attributes?.href
                add(id: i.id, link: href, title: i.title, summary: i.summary?.value ?? i.content?.value, date: i.published ?? i.updated)
            }
        case .json(let f):
            title = f.title
            for i in f.items ?? [] { add(id: i.id, link: i.url, title: i.title, summary: i.summary ?? i.contentText, date: i.datePublished) }
        }
        return FetchResult(entries: entries, title: title)
    }

    /// Hacker News stories matching a query, newest first. endpoint = "<query>|<minimum points>" (official Algolia search API, no key).
    func fetchHackerNews(_ endpoint: String) async throws -> FetchResult {
        let parts = endpoint.split(separator: "|", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
        guard let query = parts.first, !query.isEmpty else { throw RadarError.parse("无效的 Hacker News 查询") }
        let points = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
        var c = URLComponents(string: "https://hn.algolia.com/api/v1/search_by_date")!
        c.queryItems = [URLQueryItem(name: "query", value: query), URLQueryItem(name: "tags", value: "story"),
                        URLQueryItem(name: "numericFilters", value: "points>=\(points)"), URLQueryItem(name: "hitsPerPage", value: "50")]
        let r = try await get(c.url!)
        try check(r, allow304: false)
        guard let o = try JSONSerialization.jsonObject(with: r.data) as? [String: Any], let hits = o["hits"] as? [[String: Any]] else { throw RadarError.parse("Hacker News 响应格式不符") }
        let entries: [FetchedEntry] = hits.compactMap { h in
            guard let id = h["objectID"] as? String, let title = h["title"] as? String, !title.isEmpty else { return nil }
            let discussion = "https://news.ycombinator.com/item?id=\(id)"
            let url = (h["url"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? discussion
            let pts = h["points"] as? Int ?? 0, comments = h["num_comments"] as? Int ?? 0
            var e = FetchedEntry(externalKey: "hn:" + id, url: url, title: title, summary: "\(pts) 分 · \(comments) 条评论 · 讨论：\(discussion)")
            e.publishedAt = (h["created_at"] as? String).flatMap { Fetcher.iso.date(from: $0) }
            e.meta = ["points": String(pts), "comments": String(comments)]
            return e
        }
        return FetchResult(entries: entries, title: "Hacker News · \(query)")
    }

    /// Any JSON API that returns a list. `mapping` says where the list is and which fields are what, e.g.
    /// `items=vulnerabilities;id=cveID;title={cveID} · {vendorProject} {product};url=https://nvd.nist.gov/vuln/detail/{cveID};summary=shortDescription;date=dateAdded`
    /// (`items` empty = the top level is the list; `{field}` fills a template; dotted names reach into nested objects).
    func fetchJSON(_ urlString: String, mapping: String) async throws -> FetchResult {
        guard let url = URL(string: urlString) else { throw RadarError.parse("无效地址") }
        var m: [String: String] = [:]
        for part in mapping.split(separator: ";") { if let i = part.firstIndex(of: "=") { m[String(part[..<i]).trimmingCharacters(in: .whitespaces)] = String(part[part.index(after: i)...]).trimmingCharacters(in: .whitespaces) } }
        guard m["id"] != nil || m["url"] != nil, m["title"] != nil else { throw RadarError.parse("JSON 来源需要至少指定 id（或 url）和 title 字段") }
        let r = try await get(url, maxBytes: 12_000_000)
        try check(r, allow304: false)
        guard let root = try? JSONSerialization.jsonObject(with: r.data) else { throw RadarError.parse("不是有效的 JSON") }
        func dig(_ v: Any?, _ path: String) -> Any? {
            var cur = v
            for key in path.split(separator: ".") where !key.isEmpty {
                if let d = cur as? [String: Any] { cur = d[String(key)] } else if let a = cur as? [Any], let i = Int(key), a.indices.contains(i) { cur = a[i] } else { return nil }
            }
            return cur
        }
        guard let list = dig(root, m["items"] ?? "") as? [[String: Any]] else { throw RadarError.parse("JSON 里没有找到条目列表（items=\(m["items"] ?? "")）") }
        func str(_ v: Any?) -> String? {
            switch v { case let s as String: return s; case let n as NSNumber: return n.stringValue; default: return nil }
        }
        func fill(_ spec: String?, _ item: [String: Any]) -> String? {
            guard let spec, !spec.isEmpty else { return nil }
            if !spec.contains("{") { return str(dig(item, spec)) }
            var out = "", rest = Substring(spec)
            while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
                out += rest[..<open] + (str(dig(item, String(rest[rest.index(after: open)..<close]))) ?? "")
                rest = rest[rest.index(after: close)...]
            }
            return (out + rest).trimmingCharacters(in: .whitespaces)
        }
        func date(_ v: Any?) -> Date? {
            if let n = v as? NSNumber { let t = n.doubleValue; return Date(timeIntervalSince1970: t > 1e11 ? t / 1000 : t) }
            guard let s = v as? String else { return nil }
            if let d = Fetcher.iso.date(from: s) { return d }
            let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: s) { return d }
            let day = DateFormatter(); day.locale = Locale(identifier: "en_US_POSIX"); day.dateFormat = "yyyy-MM-dd"; day.timeZone = TimeZone(identifier: "UTC")
            return day.date(from: s)
        }
        let entries: [FetchedEntry] = list.compactMap { item in
            let link = fill(m["url"], item).flatMap { $0.isEmpty ? nil : $0 }
            guard let title = fill(m["title"], item), !title.isEmpty, let key = fill(m["id"], item).flatMap({ $0.isEmpty ? nil : $0 }) ?? link else { return nil }
            var e = FetchedEntry(externalKey: "json:" + key, url: link ?? urlString, title: title, summary: String((fill(m["summary"], item) ?? "").prefix(500)))
            e.publishedAt = date(dig(item, m["date"] ?? ""))
            for (k, v) in item {
                if let a = v as? [String] { e.meta[k] = String(a.joined(separator: ",").prefix(400)) }   // e.g. a model's tags
                else if let s = str(v), s.count < 80, !(v is [Any]) { e.meta[k] = s }
            }
            return e
        }
        guard !entries.isEmpty || list.isEmpty else { throw RadarError.parse("JSON 条目缺少 title / id 字段，请检查字段映射") }
        return FetchResult(entries: entries, title: url.host)
    }

    // MARK: HTML

    func fetchPage(_ urlString: String, selector: String?, cond: [String: String]) async throws -> FetchResult {
        guard let url = URL(string: urlString) else { throw RadarError.parse("无效地址") }
        let r = try await get(url, headers: cond, maxBytes: 15_000_000)   // long single-page changelogs (Codex / Claude Code) exceed 5 MB
        if r.status == 304 { return FetchResult(entries: [], notModified: true, etag: cond["If-None-Match"], lastModified: cond["If-Modified-Since"]) }
        try check(r, allow304: true)
        var res = try extractPage(html: String(decoding: r.data, as: UTF8.self), url: r.url, selector: selector)
        res.etag = r.headers["etag"]; res.lastModified = r.headers["last-modified"]
        return res
    }

    public func extractPage(html: String, url: URL, selector: String?) throws -> FetchResult {
        let doc = try SwiftSoup.parse(html, url.absoluteString)
        let title = (try? doc.title()) ?? ""
        try doc.select("script, style, noscript, nav, footer, header, template, svg").remove()
        var root: Element?
        if let selector, !selector.isEmpty { root = try doc.select(selector).first() }
        else { for s in ["article", "main", "[role=main]", "body"] { if let e = try doc.select(s).first() { root = e; break } } }
        guard let root else { throw RadarError.parse("没有匹配选择器的正文区域") }
        let text = try root.text().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard text.count >= 20 else { throw RadarError.unsupported("没有提取到静态正文（可能是 JavaScript 动态页面），暂不支持") }
        var e = FetchedEntry(externalKey: "page", url: url.absoluteString, title: title.isEmpty ? url.host ?? "网页" : title,
                             summary: String(text.prefix(300)), text: text)
        e.meta = [:]
        return FetchResult(entries: [e], title: title)
    }

    // MARK: Reading a link the user hands over

    public struct Article { public var title: String; public var url: String; public var text: String }

    /// The readable text of one page or PDF. A GitHub repository page reads as its description plus README (the page itself is mostly chrome).
    /// Static HTML pages with too little text automatically fall back to JS rendering (without bypassing human verification).
    public func readArticle(_ urlString: String, maxChars: Int = 12000) async throws -> Article {
        guard let url = URL(string: urlString) else { throw RadarError.parse("无效地址") }
        let host = (url.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "")
        let parts = url.pathComponents.filter { $0 != "/" }
        let reserved: Set<String> = ["orgs", "topics", "search", "settings", "marketplace", "sponsors", "features", "explore", "trending", "collections"]
        if host == "github.com", parts.count == 2, !reserved.contains(parts[0]) {
            return try await readRepo(owner: parts[0], repo: parts[1].replacingOccurrences(of: ".git", with: ""), maxChars: maxChars)
        }
        let r = try await get(url, maxBytes: 20_000_000)
        try check(r, allow304: false)
        let contentType = (r.headers["content-type"] ?? "").lowercased()
        let looksLikePDF = contentType.contains("pdf") || r.url.pathExtension.lowercased() == "pdf" || r.data.starts(with: Data("%PDF".utf8))
        if looksLikePDF {
            return try extractPDF(data: r.data, url: r.url, maxChars: maxChars)
        }
        do {
            let e = try extractPage(html: String(decoding: r.data, as: UTF8.self), url: r.url, selector: nil).entries[0]
            return Article(title: e.title, url: r.url.absoluteString, text: String(e.text.prefix(maxChars)))
        } catch RadarError.unsupported(let reason) {
            guard jsRenderer != nil || injected == nil else { throw RadarError.unsupported(reason) }
            let rendered: String
            if let custom = jsRenderer { rendered = try await custom(r.url) }
            else { rendered = try await PageRenderer.render(r.url) }
            let e = try extractPage(html: rendered, url: r.url, selector: nil).entries[0]
            return Article(title: e.title, url: r.url.absoluteString, text: String(e.text.prefix(maxChars)))
        }
    }

    public func extractPDF(data: Data, url: URL, maxChars: Int = 12000) throws -> Article {
        guard let doc = PDFDocument(data: data), doc.pageCount > 0 else {
            throw RadarError.unsupported("无法解析这份 PDF（文件可能损坏或需要登录），请先复制正文再贴给我")
        }
        var chunks: [String] = []
        var total = 0
        for i in 0..<doc.pageCount {
            if let pageText = doc.page(at: i)?.string {
                let clean = pageText.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                if !clean.isEmpty {
                    chunks.append(clean)
                    total += clean.count
                    if total >= maxChars { break }
                }
            }
        }
        let body = chunks.joined(separator: "\n\n")
        guard body.count >= 20 else {
            throw RadarError.unsupported("PDF 中未提取到可选中文本（可能是扫描版），请先复制正文再贴给我")
        }
        let metaTitle = (doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = url.lastPathComponent.isEmpty ? (url.host ?? "PDF 文档") : url.lastPathComponent
        return Article(title: (metaTitle?.isEmpty == false ? metaTitle! : fallback), url: url.absoluteString, text: String(body.prefix(maxChars)))
    }

    func readRepo(owner: String, repo: String, maxChars: Int) async throws -> Article {
        let base = "\(githubBase)/repos/\(owner)/\(repo)"
        guard let infoURL = URL(string: base), let readmeURL = URL(string: base + "/readme") else { throw RadarError.parse("无效地址") }
        let info = try await get(infoURL, headers: githubHeaders())
        try check(info, allow304: false)
        let o = (try? JSONSerialization.jsonObject(with: info.data) as? [String: Any]) ?? [:]
        var head = ["项目：\(owner)/\(repo)"]
        if let d = o["description"] as? String, !d.isEmpty { head.append("描述：\(d)") }
        var facts: [String] = []
        if let n = o["stargazers_count"] as? Int { facts.append("★\(n)") }
        if let l = o["language"] as? String { facts.append(l) }
        if let l = (o["license"] as? [String: Any])?["spdx_id"] as? String, l != "NOASSERTION" { facts.append(l) }
        if let d = o["pushed_at"] as? String { facts.append("最近推送 \(d.prefix(10))") }
        if !facts.isEmpty { head.append(facts.joined(separator: " · ")) }
        if let t = o["topics"] as? [String], !t.isEmpty { head.append("主题：" + t.joined(separator: ", ")) }
        var h = githubHeaders(); h["Accept"] = "application/vnd.github.raw"
        let readme = (try? await get(readmeURL, headers: h)).flatMap { $0.status == 200 ? String(decoding: $0.data, as: UTF8.self) : nil } ?? ""
        let text = head.joined(separator: "\n") + (readme.isEmpty ? "\n（没有 README）" : "\n\nREADME：\n" + readme)
        return Article(title: "\(owner)/\(repo)", url: (o["html_url"] as? String) ?? "https://github.com/\(owner)/\(repo)", text: String(text.prefix(maxChars)))
    }

    // MARK: Article / project list pages (no RSS)

    func fetchList(_ urlString: String, cond: [String: String]) async throws -> FetchResult {
        guard let url = URL(string: urlString) else { throw RadarError.parse("无效地址") }
        let r = try await get(url, headers: cond, maxBytes: 10_000_000)
        if r.status == 304 { return FetchResult(entries: [], notModified: true, etag: cond["If-None-Match"], lastModified: cond["If-Modified-Since"]) }
        try check(r, allow304: true)
        var res = try extractList(html: String(decoding: r.data, as: UTF8.self), url: r.url)
        res.etag = r.headers["etag"]; res.lastModified = r.headers["last-modified"]
        return res
    }

    static let skipPath = ["/tag", "/tags", "/category", "/categories", "/author", "/page", "/about", "/contact", "/privacy", "/login", "/signin", "/search", "/terms"]
    static let genericText: Set<String> = ["read more", "learn more", "more", "阅读更多", "查看更多", "了解更多", "下一页", "上一页", "next", "previous", "home", "首页"]

    /// Pull independent items (title, link, blurb, date) out of a static listing page: the biggest group of
    /// same-structure links wins; fewer than 5 means it is an article, not a list.
    public func extractList(html: String, url: URL) throws -> FetchResult {
        let doc = try SwiftSoup.parse(html, url.absoluteString)
        try doc.select("script, style, noscript, nav, footer, aside, template, svg, body > header").remove()
        func host(_ u: URL?) -> String { (u?.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "") }
        let pageHost = host(url)
        var groups: [String: [(Element, URL, String)]] = [:]
        for a in try doc.select("a[href]").array() {
            guard let u = URL(string: (try? a.absUrl("href")) ?? ""), ["http", "https"].contains(u.scheme ?? "") else { continue }
            let h = host(u)
            guard h == pageHost || h == "github.com" else { continue }
            let path = u.path.lowercased()
            if path.count < 2 || normalizeURL(u.absoluteString) == normalizeURL(url.absoluteString) { continue }
            if Self.skipPath.contains(where: { path.hasPrefix($0) }) { continue }
            var title = ((try? a.select("h1,h2,h3,h4").first()?.text()) ?? nil) ?? ((try? a.text()) ?? "")
            title = title.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            let cjk = title.unicodeScalars.contains { $0.value > 0x2E80 }
            // "Read analysis"-style call-to-action links: take the card's single heading instead
            if let box = Self.card(a, title), let hs = try? box.select("h1,h2,h3,h4"), hs.count == 1, ((try? box.select("a[href]").count) ?? 9) <= 4,
               (try? a.select("h1,h2,h3,h4").first()) == nil, let ht = try? hs.first()?.text(), ht.count >= 8 {
                title = ht.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            }
            let low = title.lowercased()
            guard title.count >= (cjk ? 6 : 12), title.count <= 200, !Self.genericText.contains(low),
                  !(low.hasPrefix("read ") && title.count < 24), !low.hasPrefix("continue reading") else { continue }
            let p = a.parent(), g = p?.parent()
            let sig = [p?.tagName(), (try? p?.className()).flatMap { $0 }.map { String($0.split(separator: " ").first ?? "") }, g?.tagName()].compactMap { $0 }.joined(separator: "/")
            groups[sig, default: []].append((a, u, title))
        }
        func size(_ g: [(Element, URL, String)]) -> Int { Set(g.map { normalizeURL($0.1.absoluteString) }).count }
        guard let best = groups.values.max(by: { size($0) < size($1) }) else {
            throw RadarError.unsupported("没有识别出文章/项目列表")
        }
        var seen = Set<String>(), entries: [FetchedEntry] = []
        for (a, u, title) in best where seen.insert(normalizeURL(u.absoluteString)).inserted {
            let box = Self.card(a, title)
            var blurb = (try? box?.text()) ?? ""
            blurb = blurb.replacingOccurrences(of: title, with: "").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            var e = FetchedEntry(externalKey: normalizeURL(u.absoluteString), url: u.absoluteString, title: title, summary: String(blurb.prefix(240)))
            if let t = try? box?.select("time[datetime]").first()?.attr("datetime") { e.publishedAt = Self.iso.date(from: t) ?? Self.day(t) }
            else if let m = blurb.range(of: #"\d{4}-\d{2}-\d{2}"#, options: .regularExpression) { e.publishedAt = Self.day(String(blurb[m])) }
            entries.append(e)
            if entries.count == 60 { break }
        }
        guard entries.count >= 5 else { throw RadarError.unsupported("没有识别出文章/项目列表（只找到 \(entries.count) 条）") }
        return FetchResult(entries: entries, title: (try? doc.title()).flatMap { $0.isEmpty ? nil : $0 })
    }

    /// The small enclosing block that holds a link's title and blurb (grow until it has some text beyond the title).
    static func card(_ a: Element, _ title: String) -> Element? {
        var box: Element? = a.parent()
        for _ in 0..<3 { if let b = box, ((try? b.text().count) ?? 0) > title.count + 30 { break } else { box = box?.parent() } }
        return box
    }

    static func day(_ s: String) -> Date? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        return f.date(from: String(s.prefix(10)))
    }

    /// First page among a few likely ones (site root, the given URL, then /blog /news … links) that reads as a list.
    public func findList(starting: [String]) async -> String? {
        var queue = starting, seen = Set<String>(), tries = 0
        while tries < 3, !queue.isEmpty {
            let u = queue.removeFirst()
            guard seen.insert(normalizeURL(u)).inserted, let url = URL(string: u) else { continue }
            tries += 1
            guard let r = try? await get(url), (200..<300).contains(r.status) else { continue }
            let html = String(decoding: r.data, as: UTF8.self)
            if (try? extractList(html: html, url: r.url)) != nil { return r.url.absoluteString }
            for a in ((try? SwiftSoup.parse(html, r.url.absoluteString).select("a[href]").array()) ?? []) {
                guard let hu = URL(string: (try? a.absUrl("href")) ?? ""), hu.host == r.url.host, hu.pathComponents.count <= 2 else { continue }
                if ["/blog", "/news", "/articles", "/posts", "/changelog", "/releases", "/updates"].contains(where: { hu.path.lowercased().hasPrefix($0) }) { queue.append(hu.absoluteString) }
            }
        }
        return nil
    }

    /// Exa web search results (title, url). Empty when no API key is configured.
    public func webSearch(_ query: String, count: Int = 15) async throws -> [(title: String, url: String)] {
        guard let key = searchKey(), !key.isEmpty else { return [] }
        var req = URLRequest(url: URL(string: searchEndpoint)!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "numResults": count, "type": "auto",
                                                                  "startPublishedDate": ISO8601DateFormatter().string(from: Date().addingTimeInterval(-180 * 86400))])
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw RadarError.http(status, "Exa 搜索失败") }
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any], let results = o["results"] as? [[String: Any]] else { return [] }
        return results.compactMap { x in
            guard let u = x["url"] as? String else { return nil }
            return ((x["title"] as? String) ?? u, u)
        }
    }

    /// Fetch a page and return (looksLikeFeed, feedURLs, title).
    public func sniff(_ urlString: String) async throws -> (isFeed: Bool, feedLinks: [String], title: String?) {
        guard let url = URL(string: urlString) else { throw RadarError.parse("无效地址") }
        let r = try await get(url)
        try check(r, allow304: false)
        let head = String(decoding: r.data.prefix(2000), as: UTF8.self).lowercased()
        if head.contains("<rss") || head.contains("<feed") || head.contains("<rdf:rdf") {
            return (true, [], nil)
        }
        let doc = try SwiftSoup.parse(String(decoding: r.data, as: UTF8.self), r.url.absoluteString)
        let links = try doc.select("link[rel=alternate]").array().compactMap { l -> String? in
            let t = (try? l.attr("type"))?.lowercased() ?? ""
            guard t.contains("rss") || t.contains("atom") else { return nil }
            return try? l.absUrl("href")
        }.filter { !$0.isEmpty }
        return (false, Array(NSOrderedSet(array: links)) as? [String] ?? links, try? doc.title())
    }
}
