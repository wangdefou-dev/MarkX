import AppKit
import SwiftUI
import WebKit
import XArticleArchiverCore

@MainActor
private final class BrowserArticleCaptureController: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published var isLoading = false
    private var loadingSince: Date?
    /// True once the page can be read, even if the navigation never finishes.
    var isPageInspectable: Bool {
        ArticleCaptureStabilityPolicy.canInspectPage(isLoading: isLoading, loadingSince: loadingSince)
    }
    @Published var isCapturing = false
    @Published var isImportingBrowserSession = false
    @Published var isAutomaticCaptureRunning = false
    @Published var pageStatus = "正在准备 X 页面…"
    private var lastPageStatusPublish = Date.distantPast
    @Published var currentURL: URL?
    @Published var popupWebView: WKWebView?
    @Published private(set) var webViewEpoch = 0

    private(set) var webView: WKWebView
    private var pagesSinceRecycle = 0
    private var hasImportedBrowserSession = false

    var visibleWebView: WKWebView { popupWebView ?? webView }
    var canGoBack: Bool { visibleWebView.canGoBack }

    override init() {
        webView = IsolatedXWebView.make(allowPopups: true)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.customUserAgent = nil
    }

    private func recycleWebView() {
        IsolatedXWebView.retire(webView)
        closeLoginWindow(reloadArticle: false)
        webView = IsolatedXWebView.make(allowPopups: true)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.customUserAgent = nil
        hasImportedBrowserSession = false
        pagesSinceRecycle = 0
        currentArticleURL = nil
        webViewEpoch += 1
    }

    func load(_ request: BrowserCaptureRequest) {
        let canonical = XArticleNavigationURL.captureURL(for: request.link)
        currentArticleURL = canonical
        if webView.url != canonical {
            closeLoginWindow(reloadArticle: false)
            pageStatus = "正在加载《\(request.displayTitle)》…"
            webView.load(URLRequest(url: canonical, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: 60))
        }
    }

    func reload() {
        pageStatus = "正在重新加载…"
        visibleWebView.reload()
    }

    func goBack() {
        if visibleWebView.canGoBack { visibleWebView.goBack() }
    }

    func closeLoginWindow(reloadArticle: Bool = true) {
        guard let popupWebView else { return }
        popupWebView.stopLoading()
        popupWebView.navigationDelegate = nil
        popupWebView.uiDelegate = nil
        self.popupWebView = nil
        if reloadArticle {
            pageStatus = "登录窗口已关闭，正在刷新文章页…"
            webView.reload()
        }
    }

    func importBrowserSession() async throws -> ChromeXSession {
        guard !isImportingBrowserSession else {
            throw BrowserArticleCaptureError.pageNotReady("正在从本机浏览器导入登录状态")
        }
        isImportingBrowserSession = true
        pageStatus = "正在读取本机浏览器中的 X 登录状态…"
        defer { isImportingBrowserSession = false }

        let session = try await Task.detached(priority: .userInitiated) {
            try BrowserSessionAccess.readActiveSession()
        }.value
        try Task.checkCancellation()
        await BrowserSessionAccess.install(session, in: webView.configuration.websiteDataStore.httpCookieStore)
        closeLoginWindow(reloadArticle: false)
        hasImportedBrowserSession = true
        pageStatus = "已导入 \(session.sourceDescription)的 X 登录状态"
        return session
    }

    func capture(
        updateStatus: Bool = true,
        expectedCreatorHandle: String? = nil,
        allowPostFallback: Bool = false,
        mediaGraceExpired: Bool = false
    ) async throws -> BrowserArticleCapturePayload {
        isCapturing = true
        if updateStatus {
            pageStatus = "正在按页面顺序读取段落、列表、表格、代码和图片…"
        }
        defer { isCapturing = false }
        let flags = "window.__markxAllowPostFallback = \(allowPostFallback); "
            + "window.__markxMediaGraceExpired = \(mediaGraceExpired);\n"
        let raw = try await webView.evaluateJavaScript(flags + BrowserArticleExtractionScript.source)
        guard let json = raw as? String else {
            throw BrowserArticleCaptureError.pageNotReady("页面返回了无法识别的结果")
        }
        if json.hasPrefix(Self.errorPrefix) {
            throw BrowserArticleCaptureError.pageNotReady(String(json.dropFirst(Self.errorPrefix.count)))
        }
        if json.hasPrefix(Self.diagnosticPrefix) {
            let diagnosticJSON = String(json.dropFirst(Self.diagnosticPrefix.count))
            let diagnostic = try await Task.detached(priority: .userInitiated) {
                try JSONDecoder().decode(
                    BrowserArticlePageDiagnostic.self,
                    from: Data(diagnosticJSON.utf8)
                )
            }.value
            if BrowserArticleAccessGateDetector.isSubscriptionRequired(diagnostic) {
                let creatorHandle = HandleParser.normalize(diagnostic.authorHandle ?? "")
                    ?? HandleParser.normalize(expectedCreatorHandle ?? "")
                throw BrowserArticleCaptureError.subscriptionRequired(creatorHandle: creatorHandle)
            }
            throw BrowserArticleCaptureError.pageNotReady(Self.missingBodyReason(diagnostic))
        }
        let payload = try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode(BrowserArticleCapturePayload.self, from: Data(json.utf8))
        }.value
        let imageCount = payload.blocks.filter { $0.kind == .image }.count
        let codeCount = payload.blocks.filter { $0.kind == .code }.count
        let tableCount = payload.blocks.filter { $0.kind == .table }.count
        let embeddedMediaCount = payload.blocks.filter { $0.kind == .embeddedMedia }.count
        if updateStatus {
            setPageStatus(
                "已读取 \(payload.blocks.count) 个排版块、\(imageCount) 张图片、\(tableCount) 个表格、\(codeCount) 个代码块、\(embeddedMediaCount) 个嵌入媒体",
                force: true
            )
        }
        return payload
    }

    private func setPageStatus(_ text: String, force: Bool = false) {
        let now = Date()
        guard force || text != pageStatus || now.timeIntervalSince(lastPageStatusPublish) >= 0.4 else {
            return
        }
        lastPageStatusPublish = now
        pageStatus = text
    }

    /// Default capture path: copy the already-authenticated X cookies from
    /// Chrome, wait until the rendered Article structure is stable, then hand
    /// the verified payload to the archive pipeline without asking the user to
    /// sign in or press another save button.
    func captureAutomatically(_ request: BrowserCaptureRequest) async throws -> BrowserArticleCapturePayload {
        guard !isAutomaticCaptureRunning else {
            throw BrowserArticleCaptureError.pageNotReady("自动采集正在进行")
        }
        isAutomaticCaptureRunning = true
        defer { isAutomaticCaptureRunning = false }

        if request.disclosureOnly {
            return try await captureDisclosure(request)
        }

        if BrowserProcessBudget.shouldRecycleCapture(pagesSinceRecycle: pagesSinceRecycle) {
            setPageStatus("正在释放浏览器内存后继续保存…", force: true)
            recycleWebView()
            await Task.yield()
        }
        var didJustImportCookies = false
        if !hasImportedBrowserSession, await BrowserSessionAccess.hasLocalBrowserData() {
            let session = try await importBrowserSession()
            pageStatus = "已自动使用 \(session.sourceDescription)登录状态，正在等待完整排版…"
            didJustImportCookies = true
        } else if !hasImportedBrowserSession {
            pageStatus = "未发现可读取的本机浏览器配置，正在尝试读取公开文章…"
        }
        var lastNotReadyReason = "X 页面一直没有加载出来"
        for attempt in 1...ArticleCaptureStabilityPolicy.maxAttempts {
            if attempt > 1 {
                MarkXLog.info("capture", "《\(request.displayTitle)》第一次未读到正文（\(lastNotReadyReason)），换新页面重试")
                setPageStatus("第一次没有读到正文，正在重新打开页面…", force: true)
                recycleWebView()
                await Task.yield()
                if await BrowserSessionAccess.hasLocalBrowserData() {
                    _ = try? await importBrowserSession()
                }
                didJustImportCookies = true
            }
            load(request)
            pagesSinceRecycle += 1
            if ArticleCaptureStabilityPolicy.shouldSettleAfterLoad(didJustImportCookies: didJustImportCookies) {
                try await Task.sleep(nanoseconds: ArticleCaptureStabilityPolicy.cookieImportSettleNanoseconds)
            }
            do {
                return try await pollForStablePayload(request)
            } catch BrowserArticleCaptureError.pageNotReady(let detail) {
                lastNotReadyReason = detail
                if detail.hasPrefix("原文已删除") { break }
            }
        }

        MarkXLog.warning("capture", "《\(request.displayTitle)》未能读取正文（页面仍在加载：\(isLoading ? "是" : "否")）：\(lastNotReadyReason)")
        throw BrowserArticleCaptureError.pageNotReady(lastNotReadyReason)
    }

    private func pollForStablePayload(_ request: BrowserCaptureRequest) async throws -> BrowserArticleCapturePayload {
        var previousPayload: BrowserArticleCapturePayload?
        var stableMatches = 0
        var inspectablePolls = 0
        var lastNotReadyReason = "X 页面一直没有加载出来"

        for _ in 0..<ArticleCaptureStabilityPolicy.maxPolls {
            try Task.checkCancellation()
            if isPageInspectable {
                inspectablePolls += 1
                let mediaGraceExpired = inspectablePolls >= ArticleCaptureStabilityPolicy.mediaGracePolls
                do {
                    let payload = try await capture(
                        updateStatus: false,
                        expectedCreatorHandle: request.creator.username,
                        allowPostFallback: request.allowsPostFallback
                            && inspectablePolls >= ArticleCaptureStabilityPolicy.postFallbackPolls,
                        mediaGraceExpired: mediaGraceExpired
                    )
                    let complete = ArticleCaptureStabilityPolicy.isStructurallyComplete(
                        payload,
                        allowUnresolvedVideo: mediaGraceExpired
                    )
                    if complete, payload == previousPayload {
                        stableMatches += 1
                    } else {
                        previousPayload = payload
                        stableMatches = 0
                    }
                    if !complete {
                        lastNotReadyReason = ArticleCaptureStabilityPolicy.incompleteReason(payload)
                    }
                    let required = ArticleCaptureStabilityPolicy.requiredConsecutiveMatches(
                        blockCount: payload.blocks.count,
                        structurallyComplete: complete
                    )
                    let imageCount = payload.blocks.filter { $0.kind == .image }.count
                    if complete, stableMatches >= required {
                        setPageStatus("完整排版已稳定，正在自动保存…", force: true)
                        return payload
                    }
                    setPageStatus(
                        complete
                            ? (payload.blocks.count == 1
                                ? "已读取单块长文，正在确认内容不再变化…"
                                : "已读取 \(payload.blocks.count) 个排版块、\(imageCount) 张图片，正在确认内容完整…")
                            : "正在等待图片和正文加载完整…"
                    )
                } catch BrowserArticleCaptureError.pageNotReady(let detail) {
                    lastNotReadyReason = detail
                    previousPayload = nil
                    stableMatches = 0
                    setPageStatus("正在等待正文完整加载：\(detail)")
                } catch where isLoading && !(error is BrowserArticleCaptureError) {
                    // The page is still mid-navigation; the script result is not final.
                    previousPayload = nil
                    stableMatches = 0
                }
            }
            try await Task.sleep(
                nanoseconds: ArticleCaptureStabilityPolicy.pollNanoseconds(isLoading: !isPageInspectable)
            )
        }
        throw BrowserArticleCaptureError.pageNotReady(lastNotReadyReason)
    }

    /// Turns the page snapshot taken when no Article body exists into a
    /// reason the user can act on.
    private static func missingBodyReason(_ diagnostic: BrowserArticlePageDiagnostic) -> String {
        let text = diagnostic.visibleText.lowercased()
        let loginHints = ["sign in", "log in", "登录", "登入", "create account", "注册"]
        if loginHints.contains(where: text.contains) && text.count < 2_000 {
            return "X 要求登录才能查看。请在浏览器里登录 X 后重试。"
        }
        let goneHints = ["this post is unavailable", "this page doesn’t exist", "this page doesn't exist",
                         "hmm...this page", "此帖子不可用", "此页面不存在", "post was deleted", "帖子已被删除"]
        if goneHints.contains(where: text.contains) {
            return "原文已删除或不可访问。"
        }
        if text.contains("something went wrong") || text.contains("出错了") {
            return "X 页面加载出错（可能被限流），稍后重试即可。"
        }
        return "页面里没有找到文章或帖子正文。请确认已登录 X，且链接指向一篇文章或帖子。"
    }

    private func captureDisclosure(_ request: BrowserCaptureRequest) async throws -> BrowserArticleCapturePayload {
        if !hasImportedBrowserSession, await BrowserSessionAccess.hasLocalBrowserData() {
            let session = try await importBrowserSession()
            pageStatus = "已自动使用 \(session.sourceDescription)登录状态，正在核对商单内容…"
        } else if !hasImportedBrowserSession {
            pageStatus = "未发现可读取的本机浏览器配置，正在尝试核对公开文章的商单标记…"
        }
        load(request)
        try await Task.sleep(for: .milliseconds(700))

        var lastNotReadyReason = "X Article 页面仍在加载"
        for _ in 0..<40 {
            try Task.checkCancellation()
            if isPageInspectable {
                do {
                    let payload = try await captureDisclosurePayload()
                    pageStatus = payload.isPaidPartnership
                        ? "已识别商单内容标记，不重复下载正文和媒体"
                        : "已核对，不是商单内容，不重复下载正文和媒体"
                    return payload
                } catch BrowserArticleCaptureError.pageNotReady(let detail) {
                    lastNotReadyReason = detail
                    pageStatus = "正在等待文章页加载，以便核对商单内容…"
                } catch where isLoading && !(error is BrowserArticleCaptureError) {
                    pageStatus = "正在等待文章页加载，以便核对商单内容…"
                }
            }
            try await Task.sleep(for: .milliseconds(400))
        }
        throw BrowserArticleCaptureError.pageNotReady(lastNotReadyReason)
    }

    private func captureDisclosurePayload() async throws -> BrowserArticleCapturePayload {
        let raw = try await webView.evaluateJavaScript(BrowserArticleDisclosureScript.source)
        guard let json = raw as? String else {
            throw BrowserArticleCaptureError.pageNotReady("页面返回了无法识别的结果")
        }
        if json.hasPrefix(Self.errorPrefix) {
            throw BrowserArticleCaptureError.pageNotReady(String(json.dropFirst(Self.errorPrefix.count)))
        }
        return try JSONDecoder().decode(BrowserArticleCapturePayload.self, from: Data(json.utf8))
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        loadingSince = Date()
        currentURL = webView.url
        pageStatus = webView === popupWebView
            ? "正在加载 X 登录窗口…"
            : "正在加载 X Article…"
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        currentURL = webView.url
        if webView === popupWebView {
            pageStatus = "请在独立窗口完成登录；应用不会保存密码或验证码。"
        } else {
            pageStatus = isAutomaticCaptureRunning
                ? "页面已加载，正在自动检查完整排版…"
                : "页面已加载，可重新导入浏览器登录状态或立即保存。"
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        if (error as NSError).code != NSURLErrorCancelled {
            MarkXLog.warning("capture", "X Article 页面加载中断：\((error as NSError).domain) \((error as NSError).code)")
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isLoading = false
        MarkXLog.warning("capture", "X Article 网页进程意外退出，正在重新加载")
        webView.reload()
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        isLoading = false
        if (error as NSError).code != NSURLErrorCancelled {
            MarkXLog.warning("capture", "X Article 页面打开失败：\((error as NSError).domain) \((error as NSError).code) \(error.localizedDescription)")
        }
        pageStatus = "页面加载失败：\(error.localizedDescription)"
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard navigationAction.targetFrame == nil else { return nil }
        if let popupWebView {
            popupWebView.load(navigationAction.request)
            return nil
        }
        // Keep OAuth/login popups in the same ephemeral session as the article
        // page so a completed login is immediately visible without persisting
        // a duplicate set of browser cookies on disk.
        configuration.websiteDataStore = self.webView.configuration.websiteDataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let popup = WKWebView(frame: .zero, configuration: configuration)
        popup.navigationDelegate = self
        popup.uiDelegate = self
        popup.allowsMagnification = true
        popupWebView = popup
        pageStatus = "已打开独立登录窗口…"
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard webView === popupWebView else { return }
        closeLoginWindow(reloadArticle: true)
    }

    private static let errorPrefix = "__X_CAPTURE_ERROR__:"
    private static let diagnosticPrefix = "__X_CAPTURE_DIAGNOSTIC__:"
    private var currentArticleURL: URL?

    /// X currently renders published Articles as DraftJS blocks below
    /// `longformRichTextComponent`. We intentionally read only those explicit
    /// blocks, rather than broad page text, so replies/navigation never leak
    /// into the archive. Unknown block types fail closed in Core.
    fileprivate static let extractionScript = #"""
    (() => {
      const ERROR = "__X_CAPTURE_ERROR__:";
      const DIAGNOSTIC = "__X_CAPTURE_DIAGNOSTIC__:";
      const embeddedMediaID = element => {
        const values = [
          element.getAttribute('poster') || '',
          element.currentSrc || '',
          element.getAttribute('src') || ''
        ];
        for (const value of values) {
          const match = value.match(/\/(?:amplify_video(?:_thumb)?|ext_tw_video(?:_thumb)?|tweet_video)\/(\d{1,19})(?:\/|\.)/);
          if (match) return match[1];
        }
        return null;
      };
      const downloadableVideoURLs = (video, block) => {
        const output = new Set();
        const add = value => {
          if (typeof value !== 'string' || !value.includes('video.twimg.com')) return;
          try {
            const parsed = new URL(value, location.href);
            if (parsed.protocol !== 'https:' || parsed.hostname.toLowerCase() !== 'video.twimg.com') return;
            if (!/\.(?:mp4|m3u8)$/i.test(parsed.pathname)) return;
            output.add(parsed.href);
          } catch (_) {}
        };
        add(video.currentSrc || '');
        add(video.getAttribute('src') || '');
        [...video.querySelectorAll('source[src]')].forEach(source => add(source.getAttribute('src') || ''));

        // X plays HLS through a blob: URL, while the progressive MP4 variants
        // remain in the React media payload attached to the rendered player.
        // Read only video.twimg.com URL strings from that local component data;
        // no cookies, headers, or unrelated page state leave the web view.
        const seen = new WeakSet();
        let remaining = 25000;
        const visit = (value, depth) => {
          if (--remaining < 0 || depth > 8 || value == null) return;
          if (typeof value === 'string') { add(value); return; }
          if ((typeof value !== 'object' && typeof value !== 'function') || seen.has(value)) return;
          seen.add(value);
          let keys = [];
          try { keys = Object.keys(value); } catch (_) { return; }
          for (const key of keys.slice(0, 200)) {
            try { visit(value[key], depth + 1); } catch (_) {}
          }
        };
        let current = video;
        while (current) {
          const reactKeys = Object.keys(current).filter(key => key.startsWith('__react'));
          for (const key of reactKeys) {
            try { visit(current[key], 0); } catch (_) {}
          }
          if (current === block) break;
          current = current.parentElement;
        }

        const id = embeddedMediaID(video);
        if (id) {
          performance.getEntriesByType('resource')
            .map(entry => entry.name)
            .filter(value => value.includes(`/${id}/`))
            .forEach(add);
        }
        return [...output];
      };

      const articleView = document.querySelector('[data-testid="twitterArticleReadView"]');
      const richRoot = articleView?.querySelector('[data-testid="longformRichTextComponent"]')
        || articleView?.querySelector('[data-testid="twitterArticleRichTextView"]');
      if (!articleView || !richRoot) {
        // X's current web client has no such markers; read its page data.
        const structured = window.__markxPageData?.article();
        if (structured) return JSON.stringify(structured);
        // Not (yet) an Article. Once the Swift side has waited long enough for
        // an Article to appear, fall back to the focal post: long posts and
        // the author's own thread are archived as plain text + media.
        if (window.__markxAllowPostFallback === true && !articleView) {
          const structuredPost = window.__markxPageData?.post();
          if (structuredPost) return JSON.stringify(structuredPost);
          const post = (() => {
            const pathID = location.pathname.match(/\/status\/(\d{1,19})(?:\/|$)/i)?.[1];
            if (!pathID) return null;
            const statusIDOf = anchor => (anchor.getAttribute('href') || '')
              .match(/^\/(?:[A-Za-z0-9_]{1,15}|i)\/status\/(\d{1,19})\/?$/)?.[1] || null;
            const tweets = [...document.querySelectorAll('article[data-testid="tweet"]')];
            const ownTimeLink = tweet => [...tweet.querySelectorAll('a[href] time')]
              .map(time => time.closest('a[href]'))
              .find(anchor => anchor && !anchor.closest('[role="link"]') && statusIDOf(anchor));
            const focalIndex = tweets.findIndex(tweet => statusIDOf(ownTimeLink(tweet) || document.createElement('a')) === pathID);
            if (focalIndex < 0) return null;
            const focal = tweets[focalIndex];
            // An Article's status page renders a cover card first; never
            // archive that card as a post while the Article view is loading.
            if (focal.querySelector('a[href*="/article/"], [data-testid="article-cover-image"]')) return 'article';
            const handleOf = tweet => [...tweet.querySelectorAll('[data-testid="User-Name"] a[href]')]
              .map(a => (a.getAttribute('href') || '').match(/^\/([A-Za-z0-9_]{1,15})\/?$/)?.[1])
              .find(Boolean) || null;
            const authorHandle = handleOf(focal);
            const authorName = (focal.querySelector('[data-testid="User-Name"] a[href] span')?.innerText || '').trim() || null;
            const chain = [focal];
            for (let i = focalIndex + 1; i < tweets.length; i++) {
              const next = tweets[i];
              if (!authorHandle || handleOf(next) !== authorHandle) break;
              if (next.querySelector('a[href*="/article/"]')) break;
              chain.push(next);
            }
            const absolute = value => { try { return new URL(value, location.href).href; } catch (_) { return null; } };
            const blocks = [];
            const insideQuote = (tweet, node) => {
              const quote = node.closest('[role="link"]');
              return Boolean(quote && tweet.contains(quote) && quote !== tweet);
            };
            const pushText = (tweet, textRoot) => {
              let text = '';
              const links = [];
              const walk = node => {
                if (node.nodeType === Node.TEXT_NODE) { text += node.nodeValue || ''; return; }
                if (node.nodeType !== Node.ELEMENT_NODE) return;
                if (node.tagName === 'IMG') { text += node.getAttribute('alt') || ''; return; }
                if (node.tagName === 'BR') { text += '\n'; return; }
                const anchor = node.tagName === 'A' ? node : null;
                const start = text.length;
                node.childNodes.forEach(walk);
                if (anchor) {
                  const label = text.slice(start);
                  const href = absolute(anchor.getAttribute('href') || '');
                  // X truncates displayed URLs ("example.com/abc…"); keep the
                  // full t.co target so the Markdown link still works.
                  if (href && label) links.push({offset:start, length:label.length, url:href});
                }
              };
              textRoot.childNodes.forEach(walk);
              let cursor = 0;
              for (const line of text.split('\n')) {
                const lineStart = cursor;
                cursor += line.length + 1;
                const trimmed = line.trim();
                if (!trimmed) {
                  if (blocks.length && blocks[blocks.length - 1].kind !== 'blank_line')
                    blocks.push({kind:'blank_line', text:'', level:0, depth:0, styles:[], links:[], imageURL:null, imageID:null, altText:null, language:null});
                  continue;
                }
                const lead = line.length - line.trimStart().length;
                const lineLinks = links
                  .filter(link => link.offset >= lineStart && link.offset + link.length <= lineStart + line.length)
                  .map(link => ({offset:link.offset - lineStart - lead, length:link.length, url:link.url}))
                  .filter(link => link.offset >= 0 && link.offset + link.length <= trimmed.length);
                blocks.push({kind:'paragraph', text:trimmed, level:0, depth:0, styles:[], links:lineLinks, imageURL:null, imageID:null, altText:null, language:null});
              }
            };
            let pending = null;
            for (const tweet of chain) {
              if (blocks.length && blocks[blocks.length - 1].kind !== 'divider' && tweet !== focal)
                blocks.push({kind:'blank_line', text:'', level:0, depth:0, styles:[], links:[], imageURL:null, imageID:null, altText:null, language:null});
              const textRoot = [...tweet.querySelectorAll('[data-testid="tweetText"]')].find(node => !insideQuote(tweet, node));
              if (textRoot) pushText(tweet, textRoot);
              const seen = new Set();
              for (const image of tweet.querySelectorAll('[data-testid="tweetPhoto"] img')) {
                if (insideQuote(tweet, image)) continue;
                const value = absolute(image.currentSrc || image.src || '');
                if (!value || !value.startsWith('https://pbs.twimg.com/media/')) continue;
                if (!image.complete || image.naturalWidth <= 0) {
                  image.loading = 'eager';
                  image.scrollIntoView({block:'center'});
                  pending = pending || '帖子图片还没有完整加载。';
                }
                const id = (image.closest('a[href*="/photo/"]')?.getAttribute('href') || '').match(/\/photo\/(\d+)/)?.[1];
                const key = value.split('?')[0];
                if (seen.has(key)) continue;
                seen.add(key);
                blocks.push({kind:'image', text:'', level:0, depth:0, styles:[], links:[], imageURL:value, imageID:null, altText:image.getAttribute('alt') || null, language:null});
              }
              for (const video of tweet.querySelectorAll('video')) {
                if (insideQuote(tweet, video)) continue;
                const source = absolute(location.href);
                blocks.push({
                  kind:'embedded_media', text:'视频', level:0, depth:0, styles:[],
                  links:source ? [{offset:0, length:2, url:source}] : [],
                  imageURL:null, imageID:null, altText:null, language:null,
                  embeddedMediaType:'video', embeddedMediaID:embeddedMediaID(video),
                  embeddedMediaURLs:downloadableVideoURLs(video, tweet),
                  posterURL:absolute(video.getAttribute('poster') || ''), durationSeconds:null
                });
              }
              const quote = [...tweet.querySelectorAll('[role="link"]')].find(node => tweet.contains(node));
              if (quote) {
                const quoted = [...quote.querySelectorAll('a[href]')]
                  .map(anchor => absolute(anchor.getAttribute('href') || ''))
                  .find(href => href && /^https:\/\/(?:x|twitter)\.com\/[A-Za-z0-9_]{1,15}\/status\/\d{1,19}$/.test(href));
                if (quoted) blocks.push({kind:'embedded_post', text:quoted, level:0, depth:0, styles:[], links:[{offset:0, length:quoted.length, url:quoted}], imageURL:null, imageID:null, altText:null, language:null});
              }
            }
            while (blocks.length && blocks[blocks.length - 1].kind === 'blank_line') blocks.pop();
            if (pending) return ERROR + pending;
            if (!blocks.some(block => block.text.trim() || block.kind === 'image')) return null;
            const firstLine = blocks.find(block => block.kind === 'paragraph')?.text || '';
            const title = (firstLine.length > 60 ? firstLine.slice(0, 60) + '…' : firstLine)
              || (authorName ? `${authorName} 的帖子` : '图片帖子');
            return JSON.stringify({
              postID: pathID, title, authorHandle, authorName,
              publishedAt: ownTimeLink(focal)?.querySelector('time')?.getAttribute('datetime') || null,
              pageURL: location.href, blocks, unsupportedBlockCount: 0,
              contentType: chain.length > 1 ? 'thread' : 'long_post',
              disclosureChromeText: '',
              disclosureLinkURLs: [], disclosureTestIDs: []
            });
          })();
          if (typeof post === 'string' && post !== 'article') return post;
        }
        const diagnosticRoot = document.querySelector('main') || document.body;
        const authorHandle = location.pathname
          .match(/^\/([A-Za-z0-9_]{1,15})\/(?:status|article)\//i)?.[1] || null;
        const visibleText = (diagnosticRoot?.innerText || '')
          .replace(/\s+/g, ' ')
          .trim()
          .slice(0, 12000);
        const linkURLs = [...(diagnosticRoot?.querySelectorAll('a[href]') || [])]
          .map(anchor => {
            try { return new URL(anchor.getAttribute('href') || '', location.href).href; }
            catch (_) { return null; }
          })
          .filter(Boolean)
          .slice(0, 300);
        return DIAGNOSTIC + JSON.stringify({ visibleText, linkURLs, authorHandle });
      }

      const pathMatch = location.pathname.match(/\/(?:status|article)\/(\d{1,19})(?:\/|$)/i);
      if (!pathMatch) return ERROR + "当前地址中没有可识别的 Article Post ID。";

      const titleNode = articleView.querySelector('[data-testid="twitter-article-title"]');
      const title = (titleNode?.innerText || '').trim();
      if (!title) return ERROR + "文章标题还没有加载。";

      const outerArticle = articleView.parentElement?.closest('article') || articleView;
      const timeNode = outerArticle.querySelector('time[datetime]');
      const profileLinks = [...outerArticle.querySelectorAll('a[href]')]
        .map(a => ({a, m:(a.getAttribute('href') || '').match(/^\/([A-Za-z0-9_]{1,15})\/?$/)}))
        .filter(x => x.m);
      const authorHandle = profileLinks[0]?.m?.[1] || null;
      const authorName = profileLinks
        .map(x => (x.a.innerText || '').trim())
        .find(x => x && !x.startsWith('@')) || null;

      const collectDisclosureSignals = (root, ignoredRoots) => {
        const ignored = node => ignoredRoots.some(ignoredRoot => ignoredRoot && ignoredRoot.contains(node));
        const hidden = [];
        const hide = node => {
          if (!node) return;
          hidden.push([node, node.style.display]);
          node.style.display = 'none';
        };
        ignoredRoots.forEach(hide);
        let chromeText = '';
        let linkURLs = [];
        let testIDs = [];
        try {
          const ariaLabels = [...root.querySelectorAll('[aria-label]')]
            .filter(node => !ignored(node))
            .map(node => node.getAttribute('aria-label') || '')
            .filter(Boolean);
          chromeText = [(root.innerText || ''), ...ariaLabels]
            .join('\n')
            .replace(/\u00a0/g, ' ')
            .trim()
            .slice(0, 4000);
          linkURLs = [...root.querySelectorAll('a[href]')]
            .filter(anchor => !ignored(anchor))
            .map(anchor => {
              try { return new URL(anchor.getAttribute('href') || '', location.href).href; }
              catch (_) { return null; }
            })
            .filter(Boolean)
            .slice(0, 80);
          testIDs = [...root.querySelectorAll('[data-testid]')]
            .filter(node => !ignored(node))
            .map(node => node.getAttribute('data-testid') || '')
            .filter(Boolean)
            .slice(0, 80);
        } finally {
          hidden.forEach(([node, display]) => { node.style.display = display; });
        }
        return { chromeText, linkURLs, testIDs };
      };
      const disclosure = collectDisclosureSignals(outerArticle, [richRoot, titleNode]);

      const absoluteURL = value => {
        try { return new URL(value, location.href).href; } catch (_) { return null; }
      };
      const canonicalXContentURL = value => {
        try {
          const parsed = new URL(value, location.href);
          const host = parsed.hostname.toLowerCase().replace(/^(?:www\.|mobile\.)/, '');
          if (host !== 'x.com' && host !== 'twitter.com') return null;
          const parts = parsed.pathname.split('/').filter(Boolean);
          const isHandleRoute = parts.length >= 3
            && /^[A-Za-z0-9_]{1,15}$/.test(parts[0])
            && (parts[1] === 'status' || parts[1] === 'article')
            && /^\d{1,19}$/.test(parts[2]);
          const isIdentityRoute = parts.length >= 3
            && parts[0] === 'i'
            && (parts[1] === 'status' || parts[1] === 'article')
            && /^\d{1,19}$/.test(parts[2]);
          if (!isHandleRoute && !isIdentityRoute) return null;
          return `https://x.com/${parts.slice(0, 3).join('/')}`;
        } catch (_) {
          return null;
        }
      };
      const mediaID = image => {
        const href = image.closest('a[href*="/media/"]')?.getAttribute('href') || '';
        return href.match(/\/media\/(\d+)/)?.[1] || null;
      };
      const currentArticleMediaID = anchor => {
        try {
          const parsed = new URL(anchor.getAttribute('href') || '', location.href);
          const host = parsed.hostname.toLowerCase().replace(/^(?:www\.|mobile\.)/, '');
          if (host !== 'x.com' && host !== 'twitter.com') return null;
          const match = parsed.pathname.match(
            /^\/(?:[A-Za-z0-9_]{1,15}|i)\/(?:article|status)\/(\d{1,19})\/media\/(\d{1,19})\/?$/i
          );
          return match && match[1] === pathMatch[1] ? match[2] : null;
        } catch (_) {
          return null;
        }
      };
      const articleMediaURL = image => {
        const value = absoluteURL(image.currentSrc || image.src || '');
        if (!value) return null;
        try {
          const parsed = new URL(value);
          // X also renders avatars, emoji and interface artwork as <img>
          // elements. Only pbs.twimg.com/media/ belongs to the Article body.
          if (parsed.hostname.toLowerCase() !== 'pbs.twimg.com') return null;
          if (!parsed.pathname.startsWith('/media/')) return null;
          return value;
        } catch (_) {
          return null;
        }
      };
      const imageBlock = image => {
        const imageURL = articleMediaURL(image);
        if (!imageURL) return null;
        return {
          kind: 'image', text: '', level: 0, depth: 0, styles: [], links: [],
          imageURL,
          imageID: mediaID(image),
          altText: image.getAttribute('alt') || null,
          language: null
        };
      };
      const belongsToQuotedCard = element => {
        const card = element.closest('article, [data-testid="tweet"], [data-testid="card.wrapper"]');
        return Boolean(
          card &&
          card !== articleView &&
          card !== outerArticle &&
          richRoot.contains(card)
        );
      };
      const isVideoChromeAnchor = anchor => Boolean(
        anchor.closest('video, audio, [data-testid="videoPlayer"], [data-testid="videoComponent"], [data-testid="previewInterstitial"]')
      );
      const pbsMediaURLFromNode = element => {
        const seen = new WeakSet();
        let remaining = 8000;
        let found = null;
        const visit = (value, depth) => {
          if (found || value == null || --remaining < 0 || depth > 8) return;
          if (typeof value === 'string') {
            try {
              const parsed = new URL(value, location.href);
              if (parsed.protocol === 'https:'
                  && parsed.hostname.toLowerCase() === 'pbs.twimg.com'
                  && parsed.pathname.startsWith('/media/')) {
                found = parsed.href;
              }
            } catch (_) {}
            return;
          }
          if ((typeof value !== 'object' && typeof value !== 'function') || seen.has(value)) return;
          seen.add(value);
          let keys = [];
          try { keys = Object.keys(value); } catch (_) { return; }
          for (const key of keys.slice(0, 120)) {
            try { visit(value[key], depth + 1); } catch (_) {}
          }
        };
        let current = element;
        for (let i = 0; i < 5 && current; i++) {
          Object.keys(current).filter(key => key.startsWith('__react')).forEach(key => {
            try { visit(current[key], 0); } catch (_) {}
          });
          current = current.parentElement;
        }
        return found;
      };
      const appendCapturedImage = (imageURL, imageID, altText) => {
        const key = imageID || imageURL;
        if (!imageURL || !key || capturedImageKeys.has(key)) return false;
        capturedImageKeys.add(key);
        blocks.push({
          kind:'image', text:'', level:0, depth:0, styles:[], links:[],
          imageURL, imageID:imageID || null, altText:altText || null, language:null
        });
        return true;
      };
      const mergeRanges = ranges => {
        const sorted = ranges
          .filter(r => r.length > 0)
          .sort((a,b) => a.offset - b.offset || a.length - b.length);
        const output = [];
        for (const current of sorted) {
          const previous = output[output.length - 1];
          const same = previous && (previous.style ? previous.style === current.style : previous.url === current.url);
          if (same && previous.offset + previous.length === current.offset) previous.length += current.length;
          else output.push({...current});
        }
        return output;
      };

      const inlineContent = block => {
        const leaves = [...block.querySelectorAll('[data-text="true"]')];
        if (!leaves.length) return {text:(block.innerText || '').trim(), styles:[], links:[]};
        let text = '';
        const styles = [];
        const links = [];
        for (const leaf of leaves) {
          const value = leaf.textContent || '';
          if (!value) continue;
          const offset = text.length;
          text += value;
          const computed = getComputedStyle(leaf);
          const weight = parseInt(computed.fontWeight || '400', 10);
          if ((Number.isFinite(weight) && weight >= 600) || computed.fontWeight === 'bold')
            styles.push({offset, length:value.length, style:'BOLD'});
          if (computed.fontStyle === 'italic')
            styles.push({offset, length:value.length, style:'ITALIC'});
          if ((computed.textDecorationLine || '').includes('underline'))
            styles.push({offset, length:value.length, style:'UNDERLINE'});
          if ((computed.textDecorationLine || '').includes('line-through'))
            styles.push({offset, length:value.length, style:'STRIKETHROUGH'});
          const anchor = leaf.closest('a[href]');
          const href = anchor ? absoluteURL(anchor.getAttribute('href')) : null;
          if (href) links.push({offset, length:value.length, url:href});
        }
        return {text, styles:mergeRanges(styles), links:mergeRanges(links)};
      };

      const tableCellContent = cell => {
        let text = '';
        const styles = [];
        const links = [];
        const walker = document.createTreeWalker(cell, NodeFilter.SHOW_TEXT);
        while (walker.nextNode()) {
          const textNode = walker.currentNode;
          const parent = textNode.parentElement;
          if (!parent || parent.closest('script, style, [aria-hidden="true"]')) continue;
          const value = textNode.nodeValue || '';
          if (!value) continue;
          const offset = text.length;
          text += value;
          const computed = getComputedStyle(parent);
          const weight = parseInt(computed.fontWeight || '400', 10);
          if ((Number.isFinite(weight) && weight >= 600) || computed.fontWeight === 'bold')
            styles.push({offset, length:value.length, style:'BOLD'});
          if (computed.fontStyle === 'italic')
            styles.push({offset, length:value.length, style:'ITALIC'});
          if ((computed.textDecorationLine || '').includes('underline'))
            styles.push({offset, length:value.length, style:'UNDERLINE'});
          if ((computed.textDecorationLine || '').includes('line-through'))
            styles.push({offset, length:value.length, style:'STRIKETHROUGH'});
          const anchor = parent.closest('a[href]');
          const href = anchor ? absoluteURL(anchor.getAttribute('href')) : null;
          if (href) links.push({offset, length:value.length, url:href});
        }
        const leading = text.length - text.trimStart().length;
        const trailingEnd = text.trimEnd().length;
        const trimRange = range => {
          const start = Math.max(range.offset, leading);
          const end = Math.min(range.offset + range.length, trailingEnd);
          return end > start ? {...range, offset:start - leading, length:end - start} : null;
        };
        return {
          text:text.trim(),
          styles:mergeRanges(styles.map(trimRange).filter(Boolean)),
          links:mergeRanges(links.map(trimRange).filter(Boolean))
        };
      };

      const blocks = [];
      const capturedImageKeys = new Set();
      const appendImage = image => {
        const captured = imageBlock(image);
        if (!captured) return false;
        const key = captured.imageID || captured.imageURL;
        if (!key || capturedImageKeys.has(key)) return false;
        capturedImageKeys.add(key);
        blocks.push(captured);
        return true;
      };
      let unsupportedBlockCount = 0;
      const appendFallbackText = (node, rawText, inline) => {
        if (inline && inline.text) {
          blocks.push({kind:'paragraph', text:inline.text, level:0, depth:0, styles:inline.styles, links:inline.links, imageURL:null, imageID:null, altText:null, language:null});
          return;
        }
        const lines = String(rawText || '').split('\n').map(line => line.trim()).filter(Boolean);
        if (!lines.length) return;
        const href = [...node.querySelectorAll('a[href]')]
          .map(anchor => absoluteURL(anchor.getAttribute('href')))
          .find(value => value && value.startsWith('https://'));
        lines.forEach((text, index) => {
          blocks.push({
            kind:'paragraph', text, level:0, depth:0, styles:[],
            links: href && index === 0 ? [{offset:0, length:text.length, url:href}] : [],
            imageURL:null, imageID:null, altText:null, language:null
          });
        });
      };
      const cover = [...articleView.querySelectorAll('[data-testid="tweetPhoto"] img')]
        .find(img => {
          if (richRoot.contains(img)) return false;
          return articleMediaURL(img) !== null;
        });
      if (cover) {
        appendImage(cover);
      }
      const coverBlockCount = blocks.length;

      const renderedBlocks = [...richRoot.querySelectorAll('[data-block="true"]')]
        .filter(node => !node.parentElement?.closest('[data-block="true"]'));

      for (const node of renderedBlocks) {
        const tag = node.tagName.toLowerCase();
        const className = String(node.className || '');
        const depthMatch = className.match(/(?:^|\s)public-DraftStyleDefault-depth(\d+)(?:\s|$)/);
        const depth = depthMatch ? Number(depthMatch[1]) : 0;

        if (tag === 'section') {
          const tombstone = node.querySelector('[data-testid="tombstone"]');
          if (tombstone) {
            const detail = (tombstone.innerText || '').trim() || '引用内容已不可用';
            blocks.push({
              kind:'unavailable_embedded_post', text:detail, level:0, depth:0,
              styles:[], links:[], imageURL:null, imageID:null, altText:null, language:null
            });
            continue;
          }
          const table = node.querySelector('table');
          if (table) {
            const tableRows = [...table.rows]
              .map(row => [...row.children]
                .filter(cell => cell.matches('th, td'))
                .map(cell => {
                  const inline = tableCellContent(cell);
                  return {
                    text:inline.text, styles:inline.styles, links:inline.links,
                    isHeader:cell.tagName.toLowerCase() === 'th',
                    columnSpan:Math.max(1, Number(cell.getAttribute('colspan') || '1')),
                    rowSpan:Math.max(1, Number(cell.getAttribute('rowspan') || '1'))
                  };
                }))
              .filter(row => row.length > 0);
            if (!tableRows.length) { appendFallbackText(node, (node.innerText || '').trim()); continue; }
            blocks.push({
              kind:'table',
              text:tableRows.flat().map(cell => cell.text).join('\n'),
              level:0, depth:0, styles:[], links:[], imageURL:null, imageID:null,
              altText:null, language:null, tableRows
            });
            continue;
          }
          // A quoted X Article is a complete nested <article> with many
          // profile, analytics and media links. Preserve its exact position,
          // but archive only the canonical status/article URL. Selecting the
          // first anchor used to save the author's profile and the entire card
          // UI (date, excerpt and counters), which corrupted the Markdown.
          const quotedCard = node.querySelector('article, [data-testid="tweet"]');
          if (quotedCard) {
            const href = [...node.querySelectorAll('a[href]')]
              .map(anchor => canonicalXContentURL(anchor.getAttribute('href')))
              .find(Boolean);
            if (!href) { appendFallbackText(node, (node.innerText || '').trim()); continue; }
            blocks.push({
              kind:'embedded_post', text:href, level:0, depth:0, styles:[],
              links:[{offset:0, length:href.length, url:href}],
              imageURL:null, imageID:null, altText:null, language:null
            });
            continue;
          }
          const embedded = node.querySelector('iframe, video, audio');
          if (embedded) {
            // Preserve an Article image when X exposes one separately from
            // the player. Videos continue through the verified MP4 pipeline;
            // audio and other embeds keep a visible source-linked marker.
            const posterImage = node.querySelector('[data-testid="tweetPhoto"] img, img');
            if (posterImage) {
              const capturedPoster = imageBlock(posterImage);
              if (capturedPoster) blocks.push(capturedPoster);
            }
            const mediaType = embedded.tagName.toLowerCase() === 'video'
              ? 'video'
              : (embedded.tagName.toLowerCase() === 'audio' ? 'audio' : 'embedded-media');
            const sourceURL = canonicalXContentURL(location.href);
            const detail = (node.innerText || '').trim().slice(0, 200);
            const mediaURLs = mediaType === 'video'
              ? downloadableVideoURLs(embedded, node)
              : [];
            const hasProgressiveMP4 = mediaURLs.some(value => {
              try {
                const path = new URL(value).pathname;
                return /\/(?:avc1|vp9)\/\d+x\d+\/[^/]+\.mp4$/i.test(path)
                  || /\/tweet_video\/[^/]+\.mp4$/i.test(path);
              } catch (_) { return false; }
            });
            // Give X time to expose the MP4 variants; after the grace period
            // keep the video as a source-linked placeholder instead of
            // failing the whole Article.
            if (mediaType === 'video' && !hasProgressiveMP4 && window.__markxMediaGraceExpired !== true)
              return ERROR + "视频正在解析真实 MP4 地址。";
            blocks.push({
              kind:'embedded_media', text:detail, level:0, depth:0, styles:[],
              links:sourceURL ? [{offset:0, length:detail.length, url:sourceURL}] : [],
              imageURL:null, imageID:null, altText:null, language:null,
              embeddedMediaType:mediaType,
              embeddedMediaID:embeddedMediaID(embedded),
              embeddedMediaURLs:mediaURLs,
              posterURL:absoluteURL(embedded.getAttribute('poster') || ''),
              durationSeconds:Number.isFinite(embedded.duration) && embedded.duration > 0
                ? embedded.duration
                : null
            });
            continue;
          }
          const images = [...node.querySelectorAll('[data-testid="tweetPhoto"] img, img')]
            .filter(image => !belongsToQuotedCard(image) && articleMediaURL(image) !== null);
          if (images.length) {
            images.forEach(appendImage);
            if (!node.querySelector('[data-testid="ScrollSnap-SwipeableList"]')) continue;
          }
          const carousel = node.querySelector('[data-testid="ScrollSnap-SwipeableList"]');
          if (carousel) {
            const slides = [...carousel.querySelectorAll('a[href*="/media/"]')];
            let pendingCarousel = false;
            for (const slide of slides) {
              const id = currentArticleMediaID(slide);
              if (id && capturedImageKeys.has(id)) continue;
              const img = slide.querySelector('img');
              if (img && appendImage(img)) continue;
              const reactURL = pbsMediaURLFromNode(slide);
              if (reactURL && appendCapturedImage(reactURL, id, img?.getAttribute('alt'))) continue;
              slide.scrollIntoView({inline:'center', block:'nearest'});
              pendingCarousel = true;
            }
            if (pendingCarousel) return ERROR + "轮播图片还没有完整加载。";
            continue;
          }
          const code = node.querySelector('pre code, pre');
          if (code) {
            const languageClass = [...code.classList].find(x => x.startsWith('language-')) || '';
            blocks.push({
              kind:'code', text:code.textContent || '', level:0, depth:0, styles:[], links:[],
              imageURL:null, imageID:null, altText:null,
              language:languageClass.replace(/^language-/, '') || null
            });
            continue;
          }
          if (node.querySelector('[role="separator"]')) {
            blocks.push({kind:'divider', text:'', level:0, depth:0, styles:[], links:[], imageURL:null, imageID:null, altText:null, language:null});
            continue;
          }
          // X can leave deleted DraftJS atomic entities behind as completely
          // empty <section data-block="true"> nodes. They have no children,
          // text, media identity, or rendered height, so they are not visible
          // article content and must not be reported as an unknown block.
          // A real lazy placeholder normally reserves height or has children;
          // those still fail closed until their content finishes loading.
          const leftoverText = (node.innerText || '').trim();
          const leftoverMedia = node.querySelector('img, video, audio, iframe, table, pre');
          if (!node.firstElementChild && !leftoverText && node.getBoundingClientRect().height <= 0.5) {
            continue;
          }
          if (!leftoverText && !leftoverMedia) continue;

          const quotedHref = [...node.querySelectorAll('a[href]')]
            .map(anchor => canonicalXContentURL(anchor.getAttribute('href')))
            .find(href => {
              if (!href) return false;
              const id = href.match(/\/(?:status|article)\/(\d{1,19})(?:\/|$)/)?.[1];
              return id && id !== pathMatch[1];
            });
          if (quotedHref) {
            blocks.push({
              kind:'embedded_post', text:quotedHref, level:0, depth:0, styles:[],
              links:[{offset:0, length:quotedHref.length, url:quotedHref}],
              imageURL:null, imageID:null, altText:null, language:null
            });
            continue;
          }

          const externalHref = [...node.querySelectorAll('a[href]')]
            .map(anchor => absoluteURL(anchor.getAttribute('href')))
            .find(href => {
              if (!href) return false;
              try {
                const host = new URL(href).hostname.toLowerCase().replace(/^(?:www\.|mobile\.)/, '');
                return host !== 'x.com' && host !== 'twitter.com' && host !== 't.co';
              } catch (_) { return false; }
            });
          if (externalHref) {
            const label = leftoverText.split('\n').map(line => line.trim()).find(Boolean) || externalHref;
            const text = label.slice(0, 300);
            blocks.push({
              kind:'paragraph', text, level:0, depth:0, styles:[],
              links:[{offset:0, length:text.length, url:externalHref}],
              imageURL:null, imageID:null, altText:null, language:null
            });
            continue;
          }
          // New X modules (callouts, link cards, polls…) still carry
          // readable text. Keep it in place rather than rejecting the
          // whole Article.
          appendFallbackText(node, leftoverText);
          continue;
        }

        const inline = inlineContent(node);
        let kind = 'paragraph';
        let level = 0;
        let listMarker = null;
        if (/^h[1-6]$/.test(tag)) { kind = 'heading'; level = Number(tag.slice(1)); }
        else if (tag === 'blockquote' || className.includes('longform-blockquote')) kind = 'quote';
        else if (tag === 'li') {
          const exactClasses = node.classList;
          const explicitlyOrdered = exactClasses.contains('longform-ordered-list-item')
            || exactClasses.contains('public-DraftStyleDefault-orderedListItem');
          const isOrdered = node.parentElement?.tagName.toLowerCase() === 'ol' || explicitlyOrdered;
          kind = isOrdered ? 'ordered_list_item' : 'unordered_list_item';
          if (isOrdered) {
            const list = node.parentElement;
            const siblings = list ? [...list.children].filter(child => child.tagName.toLowerCase() === 'li') : [];
            const start = Math.max(1, Number(list?.getAttribute('start') || '1'));
            const explicitValue = Number(node.getAttribute('value') || '');
            const ordinal = Number.isFinite(explicitValue) && explicitValue > 0
              ? explicitValue
              : start + Math.max(0, siblings.indexOf(node));
            listMarker = `${ordinal}.`;
          }
        } else if ((tag === 'ul' || tag === 'ol') && node.querySelector(':scope > [data-block="true"]')) {
          continue;
        } else if (tag === 'figure') {
          const figureImages = [...node.querySelectorAll('img')]
            .filter(image => articleMediaURL(image) !== null);
          if (figureImages.length) {
            figureImages.forEach(appendImage);
            continue;
          }
        } else if (tag === 'hr') {
          blocks.push({kind:'divider', text:'', level:0, depth:0, styles:[], links:[], imageURL:null, imageID:null, altText:null, language:null});
          continue;
        } else if (!inline.text) kind = 'blank_line';
        else if (tag !== 'div' && tag !== 'p') { appendFallbackText(node, inline.text, inline); continue; }

        blocks.push({
          kind, text:inline.text, level, depth, styles:inline.styles, links:inline.links,
          imageURL:null, imageID:null, altText:null, language:null, listMarker
        });
      }

      if (!blocks.slice(coverBlockCount).some(b => b.text.trim().length > 0 || b.kind === 'image' || b.kind === 'embedded_media'))
        return ERROR + "正文块还没有完整加载。";

      const visibleArticleImages = [...articleView.querySelectorAll('[data-testid="tweetPhoto"] img')]
        .filter(image => !belongsToQuotedCard(image) && articleMediaURL(image) !== null);
      const pendingImages = visibleArticleImages.filter(image => !image.complete || image.naturalWidth <= 0);
      if (pendingImages.length) {
        // The capture web view is only one screen tall, so lazily loaded
        // images further down never start. Force them to load and bring the
        // first pending one into view; the next poll checks again.
        pendingImages.forEach(image => { image.loading = 'eager'; });
        pendingImages[0].scrollIntoView({block:'center'});
        return ERROR + `文章原图还没有完整加载（还差 ${pendingImages.length} 张）。`;
      }

      const expectedMediaIDs = new Set(
        [...articleView.querySelectorAll('a[href*="/media/"]')]
          .filter(anchor => !belongsToQuotedCard(anchor))
          .filter(anchor => !isVideoChromeAnchor(anchor))
          .filter(anchor => {
            const img = anchor.querySelector('img');
            if (img) return articleMediaURL(img) !== null;
            // Virtualized carousel slides keep their /media/ links even when
            // the <img> has not mounted. Those still belong to the Article.
            return Boolean(anchor.closest('[data-testid="ScrollSnap-SwipeableList"]'));
          })
          .map(currentArticleMediaID)
          .filter(Boolean)
      );
      const capturedMediaIDs = new Set(
        blocks.filter(block => block.kind === 'image').map(block => block.imageID).filter(Boolean)
      );
      const missingMediaIDs = [...expectedMediaIDs]
        .filter(mediaID => !capturedMediaIDs.has(mediaID));
      if (missingMediaIDs.length)
        return ERROR + `文章图片尚未齐全（${capturedMediaIDs.size}/${expectedMediaIDs.size}）。`;

      return JSON.stringify({
        postID:pathMatch[1], title, authorHandle, authorName,
        publishedAt:timeNode?.getAttribute('datetime') || null,
        pageURL:location.href, blocks, unsupportedBlockCount,
        disclosureChromeText: disclosure.chromeText,
        disclosureLinkURLs: disclosure.linkURLs,
        disclosureTestIDs: disclosure.testIDs
      });
    })()
    """#

    fileprivate static let disclosureScript = #"""
    (() => {
      const ERROR = "__X_CAPTURE_ERROR__:";
      const articleView = document.querySelector('[data-testid="twitterArticleReadView"]');
      if (!articleView) {
        const structured = window.__markxPageData?.article(true);
        return structured ? JSON.stringify(structured) : ERROR + "文章页还没有加载。";
      }
      const titleNode = articleView.querySelector('[data-testid="twitter-article-title"]');
      const title = (titleNode?.innerText || '').trim();
      if (!title) return ERROR + "文章标题还没有加载。";
      const pathMatch = location.pathname.match(/\/(?:status|article)\/(\d{1,19})(?:\/|$)/i);
      if (!pathMatch) return ERROR + "当前地址中没有可识别的 Article Post ID。";
      const richRoot = articleView.querySelector('[data-testid="longformRichTextComponent"]')
        || articleView.querySelector('[data-testid="twitterArticleRichTextView"]');
      const outerArticle = articleView.parentElement?.closest('article') || articleView;
      const hidden = [];
      const hide = node => {
        if (!node) return;
        hidden.push([node, node.style.display]);
        node.style.display = 'none';
      };
      hide(richRoot);
      hide(titleNode);
      let chromeText = '';
      let linkURLs = [];
      let testIDs = [];
      try {
        const ignored = node => (richRoot && richRoot.contains(node)) || (titleNode && titleNode.contains(node));
        const ariaLabels = [...outerArticle.querySelectorAll('[aria-label]')]
          .filter(node => !ignored(node))
          .map(node => node.getAttribute('aria-label') || '')
          .filter(Boolean);
        chromeText = [(outerArticle.innerText || ''), ...ariaLabels]
          .join('\n')
          .replace(/\u00a0/g, ' ')
          .trim()
          .slice(0, 4000);
        linkURLs = [...outerArticle.querySelectorAll('a[href]')]
          .filter(anchor => !ignored(anchor))
          .map(anchor => {
            try { return new URL(anchor.getAttribute('href') || '', location.href).href; }
            catch (_) { return null; }
          })
          .filter(Boolean)
          .slice(0, 80);
        testIDs = [...outerArticle.querySelectorAll('[data-testid]')]
          .filter(node => !ignored(node))
          .map(node => node.getAttribute('data-testid') || '')
          .filter(Boolean)
          .slice(0, 80);
      } finally {
        hidden.forEach(([node, display]) => { node.style.display = display; });
      }
      return JSON.stringify({
        postID: pathMatch[1],
        title,
        pageURL: location.href,
        blocks: [],
        unsupportedBlockCount: 0,
        disclosureChromeText: chromeText,
        disclosureLinkURLs: linkURLs,
        disclosureTestIDs: testIDs
      });
    })()
    """#
}

@MainActor
enum BrowserArticleExtractionScript {
    static let source = BrowserArticleCaptureController.extractionScript
}

@MainActor
enum BrowserArticleDisclosureScript {
    static let source = BrowserArticleCaptureController.disclosureScript
}

struct BrowserWebView: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct BrowserArticleCaptureView: View {
    @EnvironmentObject private var model: AppViewModel
    @StateObject private var controller = BrowserArticleCaptureController()

    private var request: BrowserCaptureRequest? { model.currentBrowserCaptureRequest }

    var body: some View {
        VStack(spacing: 0) {
            // Header strip set apart by tone, not a divider line.
            header.padding(MarkXSpace.xxl)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MarkXInterface.surface)
            summaryCard.padding(.horizontal, MarkXSpace.xxl).padding(.vertical, MarkXSpace.xl)
            downloadQueue.padding(.horizontal, MarkXSpace.xxl).padding(.bottom, MarkXSpace.xl)
            footer
        }
        .frame(minWidth: 760, maxWidth: .infinity, maxHeight: .infinity)
        .background(MarkXInterface.canvas)
        .background {
            // Keep the Article DOM alive at desktop width while fully covering
            // both the main page and any X popup with the native progress UI.
            ZStack {
                BrowserWebView(webView: controller.webView)
                    .id(controller.webViewEpoch)
                    .frame(width: 1_100, height: 820)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                if let popup = controller.popupWebView {
                    BrowserWebView(webView: popup)
                        .frame(width: 1_100, height: 820)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                Color(nsColor: .windowBackgroundColor)
            }
        }
        .clipped()
        .task(id: request?.id) {
            guard let request else { return }
            do {
                let payload = try await controller.captureAutomatically(request)
                try Task.checkCancellation()
                if model.isCaptureStopRequested {
                    controller.pageStatus = "采集已停止，未覆盖本地文件"
                    return
                }
                await model.scheduleCapturedArticleArchive(payload, request: request)
                model.advanceBrowserCapture()
            } catch is CancellationError {
                return
            } catch {
                if request.disclosureOnly {
                    controller.pageStatus = "未能核对商单内容，已保留本地归档，继续下一篇"
                    await model.recordDisclosureCheckSkipped(error, request: request)
                } else {
                    controller.pageStatus = "这篇文章未完成，正在继续下一篇"
                    await model.recordBrowserCaptureFailure(error, request: request)
                }
                model.advanceBrowserCapture()
            }
        }
        .interactiveDismissDisabled(controller.isAutomaticCaptureRunning)
    }

    private var header: some View {
        HStack(spacing: MarkXSpace.l) {
            VStack(alignment: .leading, spacing: MarkXSpace.s) {
                Text(model.isSyncingTrackedCreators ? "正在同步文章" : "正在保存文章").font(MarkXFont.title).lineLimit(2)
                Text("完整保存正文、图片和视频，保留原文顺序。").font(MarkXFont.meta).foregroundStyle(MarkXInterface.text2).lineLimit(2)
            }
            Spacer(minLength: MarkXSpace.l)
            VStack(alignment: .trailing, spacing: MarkXSpace.s) {
                Text("\(currentDownloadNumber) / \(downloadCount)").font(MarkXFont.detailStrong).monospacedDigit()
                Text("X API · 0").font(MarkXFont.badge).foregroundStyle(MarkXInterface.text3)
            }
        }
    }

    private var summaryCard: some View {
        HStack(spacing: MarkXSpace.l) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: MarkXSpace.s) {
                Text(progressHeadline).font(MarkXFont.detailStrong).lineLimit(2)
                Text(captureSummaryText).font(MarkXFont.meta).monospacedDigit().foregroundStyle(MarkXInterface.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(MarkXSpace.l).markxSurface()
    }

    private var downloadQueue: some View {
        List {
            ForEach(model.visibleBrowserCaptureRequests) { item in
                let state = model.browserCaptureState(for: item)
                HStack(alignment: .firstTextBaseline, spacing: MarkXSpace.l) {
                    VStack(alignment: .leading, spacing: MarkXSpace.xs) {
                        Text(item.displayTitle)
                            .font(MarkXFont.detailStrong)
                            .lineLimit(2)
                        Text(XArticleNavigationURL.captureURL(for: item.link).absoluteString)
                            .font(MarkXFont.meta)
                            .foregroundStyle(MarkXInterface.text3)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: MarkXSpace.m)
                    HStack(spacing: MarkXSpace.s) {
                        StatusDot(color: color(for: state))
                        Text(state.title)
                    }
                    .font(MarkXFont.metaStrong)
                    .foregroundStyle(MarkXInterface.text2)
                    .fixedSize()
                }
                .padding(.vertical, MarkXSpace.m)
                .contextMenu {
                    if state != .saved, state != .checked, model.isPendingExactCaptureRequest(item) {
                        Button(role: .destructive) {
                            model.requestDeleteExactCaptureTask(item)
                        } label: {
                            Label("删除这个采集任务…", systemImage: "trash")
                        }
                        .help("停止当前队列并删除这个待采集任务；已有归档保留")
                    }
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .frame(minHeight: 200, maxHeight: .infinity)
        .background(MarkXInterface.surface)
        .clipShape(RoundedRectangle(cornerRadius: MarkXRadius.card))
        .overlay {
            if model.visibleBrowserCaptureRequests.isEmpty {
                ContentUnavailableView("正在建立保存队列", systemImage: "tray.and.arrow.down",
                    description: Text("发现文章后会自动开始保存。"))
            }
        }
    }

    private var footer: some View {
        MarkXFooter(note: "隐藏窗口后，任务仍会在后台继续") {
            if model.pendingExactCaptureCount > 0 {
                Menu {
                    Button("清空待处理任务…", role: .destructive) { model.requestDeleteAllExactCaptureTasks() }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).fixedSize().help("更多队列操作")
            }
            Button("停止") { model.closeBrowserCapture() }
                .help("安全停止本次任务，已完成内容保留")
            Button("隐藏到后台") { model.hideDownloadProgressWindow() }
                .buttonStyle(.markxPillProminent).keyboardShortcut(.cancelAction)
                .help("隐藏窗口并继续后台任务")
        }
    }

    private var progressHeadline: String {
        let livePage = controller.pageStatus.trimmingCharacters(in: .whitespacesAndNewlines)
        if (controller.isAutomaticCaptureRunning || controller.isLoading || controller.isCapturing),
           !livePage.isEmpty {
            return livePage
        }
        let stage = model.progress.stage.trimmingCharacters(in: .whitespacesAndNewlines)
        if model.isRunning, !stage.isEmpty {
            return stage
        }
        return livePage.isEmpty ? stage : livePage
    }

    private var downloadCount: Int {
        max(model.sessionQueuedCaptureCount, 1)
    }

    private var currentDownloadNumber: Int {
        model.captureProgressCurrentNumber
    }

    private var captureSummaryText: String {
        let backlog = model.captureBacklogCount
        let backlogNote = backlog > 0 ? " · 磁盘队列 \(backlog)" : ""
        return "保存 \(model.progress.completedArticles) · 跳过 \(model.progress.skippedArticles) · 需订阅 \(model.browserCaptureSubscriptionRequiredCount) · 失败 \(model.progress.failedArticles) · 图片 \(model.progress.uploadedImages) · 视频 \(model.progress.uploadedVideos)\(backlogNote)"
    }

    private func color(for state: BackgroundDownloadItemState) -> Color {
        switch state {
        case .queued: .secondary
        case .running, .checking: .orange
        case .saved, .checked: .green
        case .subscriptionRequired: .purple
        case .failed: .red
        }
    }
}
