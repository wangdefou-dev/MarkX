import WebKit
import XCTest
@testable import XArticleArchiverApp
@testable import XArticleArchiverCore

/// Fixtures follow the field names X's web client has used since 2026-12-31.
@MainActor
final class XPageDataTests: XCTestCase {
    private static let author = #"{"rest_id":"u1","result":{"rest_id":"u1","core":{"name":"测试作者","screen_name":"Writer"}}}"#

    private static func tweet(_ id: String, _ text: String, extra: String = "") -> String {
        #"{"__typename":"Tweet","rest_id":"\#(id)","core":{"user_results":\#(author)},"details":{"full_text":"\#(text)","created_at_ms":1798522370000},"url_entities":[],"mention_entities":[],"media_entities2":[]\#(extra)}"#
    }

    private static func page(_ results: [(name: String, body: String)], dom: String = "") -> String {
        let entries = results.enumerated().map { index, item in
            #"{"kind":0,"requestId":\#(index),"key":"k\#(index)","name":"\#(item.name)"},{"kind":1,"requestId":\#(index),"key":"k\#(index)","result":{"kind":0,"value":{"data":\#(item.body)}}}"#
        }
        return """
        <!doctype html><main>\(dom)</main>
        <script type="application/json" data-graphql-request-stream="">[\(entries.joined(separator: ","))]</script>
        """
    }

    private func load(_ html: String, path: String) async throws -> WKWebView {
        let webView = IsolatedXWebView.make()
        webView.loadHTMLString(html, baseURL: URL(string: "https://x.com" + path)!)
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(50))
            let ready = try? await webView.evaluateJavaScript("location.hostname === 'x.com' && document.readyState === 'complete'") as? Bool
            if ready == true { return webView }
        }
        throw XCTSkip("WebKit did not load the fixture")
    }

    private func decode(_ raw: Any?) throws -> BrowserArticleCapturePayload {
        let json = try XCTUnwrap(raw as? String)
        XCTAssertTrue(json.hasPrefix("{"), json)
        return try JSONDecoder().decode(BrowserArticleCapturePayload.self, from: Data(json.utf8))
    }

    private static let articleBody = #"""
    {"tweet_result_by_rest_id":{"rest_id":"100","result":{"__typename":"Tweet","article":{"article_results":{"result":{
      "title":"新版文章","metadata":{"first_published_at_secs":1798522370},
      "cover_media_results":{"result":{"media_id":"9","media_info":{"__typename":"ApiImage","original_img_url":"https://pbs.twimg.com/media/cover.jpg"}}},
      "media_entities":[
        {"media_id":"1","media_info":{"__typename":"ApiImage","original_img_url":"https://pbs.twimg.com/media/a.jpg"}},
        {"media_id":"2","media_info":{"__typename":"ApiVideo","preview_image":{"original_img_url":"https://pbs.twimg.com/poster.jpg"},"variants":[
          {"url":"https://video.twimg.com/ext_tw_video/2/pu/pl/a.m3u8"},{"url":"https://video.twimg.com/ext_tw_video/2/pu/vid/avc1/1280x720/a.mp4?tag=12"}]}}],
      "content_state":{"blocks":[
        {"type":"header-one","text":"小节"},{"type":"unstyled","text":""},
        {"type":"unstyled","text":"🔥 粗体 链接 @friend","inline_style_ranges":[{"offset":2,"length":2,"style":"Bold"}],"entity_ranges":[{"key":5,"offset":5,"length":2}],"data":{"mentions":[{"from_index":8,"to_index":15,"text":"friend"}]}},
        {"type":"ordered-list-item","text":"甲"},{"type":"ordered-list-item","text":"乙"},
        {"type":"atomic","text":" ","entity_ranges":[{"key":0,"offset":0,"length":1}]},
        {"type":"atomic","text":" ","entity_ranges":[{"key":2,"offset":0,"length":1}]},
        {"type":"atomic","text":" ","entity_ranges":[{"key":3,"offset":0,"length":1}]},
        {"type":"atomic","text":" ","entity_ranges":[{"key":4,"offset":0,"length":1}]},
        {"type":"atomic","text":" ","entity_ranges":[{"key":6,"offset":0,"length":1}]},{"type":"new-type","text":"新模块文字"}],
      "entity_map":[
        {"key":"0","value":{"type":"MEDIA","data":{"media_items":[{"media_id":"1"},{"media_id":"2"}]}}},
        {"key":"2","value":{"type":"MARKDOWN","data":{"markdown":"```js\nconst a = 1;\n```"}}},
        {"key":"3","value":{"type":"MARKDOWN","data":{"markdown":"| 列 | 值 |\n| --- | --- |\n| **甲** | 1 |"}}},
        {"key":"4","value":{"type":"TWEET","data":{"tweet_id":"200"}}},
        {"key":"5","value":{"type":"LINK","data":{"url":"https://example.com/"}}},
        {"key":"6","value":{"type":"SOMETHING_NEW","data":{}}}]}
    }}}}}}
    """#

    func testReadsAnArticleFromPageDataAndArchivesIt() async throws {
        let html = Self.page([
            ("tweetQuery", "{\"a\":\(Self.tweet("100", "https://t.co/x", extra: #","article":{"article_results":{"result":{"title":"新版文章"}}}"#)),\"b\":\(Self.tweet("200", "被引用"))}"),
            ("articleByTweetId", Self.articleBody)
        ], dom: "<article><div>测试作者</div><div>Paid partnership</div><h1>新版文章</h1><p>小节</p><div>359404 次观看</div></article>")
        let webView = try await load(html, path: "/Writer/status/100")
        let payload = try decode(try await webView.evaluateJavaScript(BrowserArticleExtractionScript.source))
        XCTAssertEqual(payload.blocks.map(\.kind), [
            .image, .heading, .blankLine, .paragraph, .orderedListItem, .orderedListItem, .image, .embeddedMedia, .code, .table, .embeddedPost, .paragraph, .paragraph
        ])
        XCTAssertEqual(payload.publishedAt, "2026-12-29T05:32:50.000Z")
        XCTAssertEqual(payload.authorHandle, "Writer")
        XCTAssertEqual(payload.blocks.compactMap(\.listMarker), ["1.", "2."])
        let text = payload.blocks[3]
        XCTAssertEqual(text.styles, [InlineStyleRange(offset: 3, length: 2, style: .bold)])
        XCTAssertEqual(text.links.map(\.url), ["https://example.com/", "https://x.com/friend"])
        XCTAssertEqual(text.links.map(\.offset), [6, 9])
        XCTAssertEqual(payload.blocks.last?.text, "新模块文字")
        XCTAssertTrue(payload.isPaidPartnership)
        XCTAssertFalse(payload.disclosureChromeText?.contains("359404") ?? true)
        XCTAssertTrue(ArticleCaptureStabilityPolicy.isStructurallyComplete(payload))

        let link = try XCTUnwrap(XArticleURLParser.parse("https://x.com/Writer/status/100").first)
        let document = try BrowserArticleCaptureDecoder.decode(payload, context: BrowserArticleCaptureContext(
            link: link, creator: Creator(xUserID: "u1", username: "Writer", displayName: "测试作者")
        ))
        XCTAssertEqual(document.media.map(\.id), ["9", "1"])
        XCTAssertEqual(document.videos?.first?.sourceURL.lastPathComponent, "a.mp4")

        let disclosure = try decode(try await webView.evaluateJavaScript(BrowserArticleDisclosureScript.source))
        XCTAssertTrue(disclosure.isPaidPartnership)
        XCTAssertTrue(disclosure.blocks.isEmpty)
    }

    func testReadsAThreadOnlyWhenPostsAreAllowed() async throws {
        let reply = #","reply_to_results":{"rest_id":"100"}"#
        let other = Self.tweet("102", "别人的回复", extra: reply).replacingOccurrences(of: "u1", with: "u2")
        let html = Self.page([("tweetDetail", "{\"items\":[\(Self.tweet("100", "第一条\\n\\n看 &amp; 听")),\(other),\(Self.tweet("101", "第二条", extra: reply))]}")])
        let webView = try await load(html, path: "/Writer/status/100")
        let waiting = try await webView.evaluateJavaScript(BrowserArticleExtractionScript.source) as? String
        XCTAssertTrue(waiting?.hasPrefix("__X_CAPTURE_DIAGNOSTIC__:") ?? false)
        let payload = try decode(try await webView.evaluateJavaScript("window.__markxAllowPostFallback = true;\n" + BrowserArticleExtractionScript.source))
        XCTAssertEqual(payload.resolvedContentType, .thread)
        XCTAssertEqual(payload.blocks.map(\.text), ["第一条", "", "看 & 听", "", "第二条"])
    }

    func testReadsTheCreatorListWithTitlesAndPagination() async throws {
        func list(_ tweets: [String], end: String = "") -> String {
            let items = tweets.map { #"{"content":{"itemContent":{"tweet_results":{"result":\#($0)}}}}"# }.joined(separator: ",")
            return #"{"instructions":[{"__typename":"TimelineAddEntries","entries":[\#(items)]}\#(end)]}"#
        }
        let article = { (id: String, title: String) in
            Self.tweet(id, "https://t.co/x", extra: #","article":{"article_results":{"result":{"title":"\#(title)"}}}"#)
        }
        struct Snapshot: Decodable {
            struct Item: Decodable, Equatable { var title: String; var url: String }
            var items: [Item]; var isLoadingMore: Bool; var explicitEmpty: Bool
        }
        func snapshot(_ bodies: [String]) async throws -> Snapshot {
            let webView = try await load(Self.page(bodies.map { ("UserArticlesTweets", $0) }), path: "/Writer/articles")
            let raw = try await webView.callAsyncJavaScript(
                CreatorArticlesListExtractor.script, arguments: ["expectedHandle": "writer"], in: nil, contentWorld: .page
            )
            return try JSONDecoder().decode(Snapshot.self, from: Data(try XCTUnwrap(raw as? String).utf8))
        }
        let growing = try await snapshot([list([article("100", "第一篇"), article("99", "第二篇")])])
        XCTAssertEqual(growing.items, [
            .init(title: "第一篇", url: "https://x.com/writer/status/100"), .init(title: "第二篇", url: "https://x.com/writer/status/99")
        ])
        XCTAssertTrue(growing.isLoadingMore)
        let finished = try await snapshot([list([article("100", "第一篇")]), list([])])
        XCTAssertEqual(finished.items.count, 1)
        XCTAssertFalse(finished.isLoadingMore)
        let empty = try await snapshot([list([])])
        XCTAssertTrue(empty.explicitEmpty)
    }
}
