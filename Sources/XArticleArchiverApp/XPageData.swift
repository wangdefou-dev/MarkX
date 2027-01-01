import WebKit

/// X replaced its web client on 2026-12-31: the rendered page no longer
/// carries the `data-testid` markers the DOM extractors rely on. The page
/// still receives the full content as structured data, either embedded in the
/// document (`<script data-graphql-request-stream>`, signed in) or through its
/// own GraphQL responses (signed out, pagination). This script is installed
/// before X's code runs, keeps a reference to that data, and turns it into the
/// same payload the DOM extractors produce. It sends no requests of its own.
@MainActor
enum XPageData {
    static func install(in configuration: WKWebViewConfiguration) {
        configuration.userContentController.addUserScript(
            WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
    }

    static let script = #"""
    (() => {
      if (window.__markxPageData) return;
      const host = location.hostname.replace(/^(?:www|mobile)\./, '');
      if (host !== 'x.com' && host !== 'twitter.com') return;
      const operations = /\/graphql\/[^/]+\/(ArticleByTweetId|TweetResultByRestId|TweetDetail|UserArticlesTweets)\b/;
      const scripts = new Set(), parsedScripts = new Map(), responses = [];

      const noteScripts = () => document.querySelectorAll('script[data-graphql-request-stream]').forEach(node => scripts.add(node));
      new MutationObserver(records => {
        for (const record of records) for (const node of record.addedNodes)
          if (node.nodeName === 'SCRIPT' && node.hasAttribute('data-graphql-request-stream')) scripts.add(node);
      }).observe(document, {childList: true, subtree: true});

      const keep = (url, text) => {
        const operation = String(url).match(operations)?.[1];
        if (!operation) return;
        try { responses.push({operation, body: JSON.parse(text)}); } catch (_) {}
      };
      const nativeFetch = window.fetch;
      window.fetch = function (...args) {
        const pending = nativeFetch.apply(this, args);
        pending.then(reply => {
          if (operations.test(reply.url)) reply.clone().text().then(text => keep(reply.url, text)).catch(() => {});
        }).catch(() => {});
        return pending;
      };
      const nativeOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function (method, url, ...rest) {
        if (operations.test(String(url)))
          this.addEventListener('load', () => { try { keep(url, this.responseText); } catch (_) {} });
        return nativeOpen.call(this, method, url, ...rest);
      };

      // Embedded entries look like {kind, requestId, key, name?, result:{value:{data}}}.
      // The name appears only on the entry that opens a request.
      const payloads = () => {
        noteScripts();
        const names = new Map(), entries = [];
        for (const node of scripts) {
          const text = node.textContent || '';
          let parsed = parsedScripts.get(node);
          if (!parsed || parsed.length !== text.length) {
            try { parsed = {length: text.length, value: JSON.parse(text)}; parsedScripts.set(node, parsed); }
            catch (_) { continue; }
          }
          for (const entry of Array.isArray(parsed.value) ? parsed.value : []) {
            if (entry?.name) names.set(entry.key, entry.name);
            if (entry?.result?.value) entries.push(entry);
          }
        }
        return [...entries.map(entry => ({operation: names.get(entry.key) || '', body: entry.result.value})), ...responses];
      };

      const unwrap = value => value?.__typename === 'TweetWithVisibilityResults' ? value.tweet : value;
      const userOf = tweet => {
        const user = tweet?.core?.user_results;
        return {id: user?.rest_id || user?.result?.rest_id || '', name: user?.result?.core?.name || '', handle: user?.result?.core?.screen_name || ''};
      };
      const merge = (known, next) => {
        const merged = {...known};
        for (const [key, value] of Object.entries(next)) {
          const old = known[key];
          merged[key] = key === 'details' ? {...value, ...old}
            : old === undefined || old === null || (Array.isArray(old) && !old.length) ? value : old;
        }
        return merged;
      };
      const walk = (value, visit, depth = 0) => {
        if (!value || typeof value !== 'object' || depth > 80) return;
        if (!Array.isArray(value)) visit(value);
        for (const item of Object.values(value)) walk(item, visit, depth + 1);
      };
      const collect = () => {
        const posts = new Map(), bodies = new Map();
        for (const {body} of payloads()) walk(body, node => {
          if (typeof node.rest_id !== 'string') return;
          if (typeof node.details?.full_text === 'string')
            posts.set(node.rest_id, posts.has(node.rest_id) ? merge(posts.get(node.rest_id), node) : node);
          const article = unwrap(node.result)?.article?.article_results?.result || node.article?.article_results?.result;
          if (Array.isArray(article?.content_state?.blocks)) bodies.set(node.rest_id, article);
        });
        return {posts, bodies};
      };

      const https = value => {
        try { const url = new URL(value); if (url.protocol === 'http:') url.protocol = 'https:'; return url.protocol === 'https:' ? url.href : null; }
        catch (_) { return null; }
      };
      const makeBlock = (kind, extra = {}) => ({
        kind, text: '', level: 0, depth: 0, styles: [], links: [], imageURL: null, imageID: null, altText: null, language: null, ...extra
      });
      const videoBlock = (id, variants, poster, milliseconds) => makeBlock('embedded_media', {
        text: '视频', links: [{offset: 0, length: 2, url: location.href}], embeddedMediaType: 'video', embeddedMediaID: id ? String(id) : null,
        embeddedMediaURLs: (variants || []).map(item => item.url).filter(url => /\.mp4(?:\?|$)/.test(url || '')),
        posterURL: poster || null, durationSeconds: milliseconds > 0 ? milliseconds / 1000 : null
      });
      const postURL = (id, posts) => `https://x.com/${userOf(posts.get(String(id))).handle || 'i'}/status/${id}`;
      const embeddedPost = (id, posts) => {
        const url = postURL(id, posts);
        return makeBlock('embedded_post', {text: url, links: [{offset: 0, length: url.length, url}]});
      };
      // X counts Unicode code points; the payload uses UTF-16 offsets.
      const pointTable = text => { const table = [0]; for (const char of text) table.push(table[table.length - 1] + char.length); return table; };
      const styleNames = {bold: 'BOLD', italic: 'ITALIC', underline: 'UNDERLINE', strikethrough: 'STRIKETHROUGH', code: 'CODE'};

      const inlineRanges = (block, entities) => {
        const table = pointTable(block.text || '');
        const at = point => table[Math.max(0, Math.min(point, table.length - 1))];
        const span = (start, end) => ({offset: at(start), length: at(end) - at(start)});
        const styles = (block.inline_style_ranges || []).flatMap(item => {
          const style = styleNames[String(item.style).toLowerCase()];
          const range = span(item.offset, item.offset + item.length);
          return style && range.length > 0 ? [{...range, style}] : [];
        });
        const links = (block.entity_ranges || []).flatMap(item => {
          const entity = entities.get(String(item.key));
          const url = entity?.type === 'LINK' && https(entity.data?.url);
          const range = span(item.offset, item.offset + item.length);
          return url && range.length > 0 ? [{...range, url}] : [];
        });
        const add = (item, url) => {
          if (!url || !Number.isInteger(item.from_index) || !Number.isInteger(item.to_index)) return;
          const range = span(item.from_index, item.to_index);
          const overlaps = links.some(link => range.offset < link.offset + link.length && link.offset < range.offset + range.length);
          if (range.length > 0 && !overlaps) links.push({...range, url});
        };
        for (const item of block.data?.urls || []) if (item.text) add(item, https(/^https?:\/\//i.test(item.text) ? item.text : 'https://' + item.text));
        for (const item of block.data?.mentions || []) if (item.text) add(item, 'https://x.com/' + item.text.replace(/^@/, ''));
        return {styles, links: links.sort((a, b) => a.offset - b.offset)};
      };
      const inlineMarkdown = source => {
        const output = {text: '', styles: [], links: []};
        let cursor = 0;
        for (const match of source.matchAll(/\*\*(.+?)\*\*|`([^`]+)`|\[([^\]]+)\]\((https?:[^\s)]+)\)/g)) {
          output.text += source.slice(cursor, match.index);
          const value = match[1] ?? match[2] ?? match[3], range = {offset: output.text.length, length: value.length};
          if (match[4]) output.links.push({...range, url: https(match[4]) || match[4]});
          else output.styles.push({...range, style: match[1] ? 'BOLD' : 'CODE'});
          output.text += value;
          cursor = match.index + match[0].length;
        }
        output.text += source.slice(cursor);
        return output;
      };
      // Code blocks and tables arrive as one Markdown entity.
      const markdownBlocks = source => {
        const blocks = [], lines = String(source ?? '').replace(/\r\n?/g, '\n').split('\n'), plain = [];
        const flush = () => { const text = plain.splice(0).join('\n').trim(); if (text) blocks.push(makeBlock('paragraph', inlineMarkdown(text))); };
        const row = (line, isHeader) => line.trim().replace(/^\||(?<!\\)\|$/g, '').split(/(?<!\\)\|/)
          .map(cell => ({...inlineMarkdown(cell.trim().replace(/\\\|/g, '|')), isHeader, columnSpan: 1, rowSpan: 1}));
        for (let i = 0; i < lines.length; i++) {
          const fence = lines[i].match(/^\s*(`{3,}|~{3,})\s*([\w+#.-]*)/);
          if (fence) {
            flush();
            const body = [];
            const closes = line => { const text = line.trim(); return text.length >= fence[1].length && [...text].every(char => char === fence[1][0]); };
            for (i++; i < lines.length && !closes(lines[i]); i++) body.push(lines[i]);
            blocks.push(makeBlock('code', {text: body.join('\n'), language: fence[2] || null}));
          } else if (lines[i].includes('|') && (lines[i + 1] || '').includes('|') && /^[\s|:-]*-[\s|:-]*$/.test(lines[i + 1])) {
            flush();
            const tableRows = [row(lines[i], true)];
            for (i += 2; i < lines.length && lines[i].includes('|'); i++) tableRows.push(row(lines[i], false));
            i--;
            blocks.push(makeBlock('table', {text: tableRows.flat().map(cell => cell.text).join('\n'), tableRows}));
          } else plain.push(lines[i]);
        }
        flush();
        return blocks;
      };
      const articleMedia = (id, info, caption) => {
        if (info?.__typename === 'ApiImage' && info.original_img_url)
          return makeBlock('image', {imageURL: info.original_img_url, imageID: id ? String(id) : null, altText: caption || null});
        return Array.isArray(info?.variants) ? videoBlock(id, info.variants, info.preview_image?.original_img_url, info.duration_millis) : null;
      };

      const articleBlocks = (article, posts) => {
        const state = article.content_state;
        const list = Array.isArray(state.entity_map) ? state.entity_map : Object.entries(state.entity_map || {}).map(([key, value]) => ({key, value}));
        const entities = new Map(list.map(item => [String(item.key), item.value]));
        const media = new Map((article.media_entities || []).map(item => [String(item.media_id), item.media_info]));
        const headings = {'header-one': 1, 'header-two': 2, 'header-three': 3, 'header-four': 4, 'header-five': 5, 'header-six': 6};
        const blocks = [], counters = [];
        // Modules this version does not know keep a pointer to the source
        // instead of failing the whole Article.
        const unknownModule = () => {
          const prefix = '此处内容暂不支持保存，请在原文查看：', url = location.origin + location.pathname;
          return makeBlock('paragraph', {text: prefix + url, links: [{offset: prefix.length, length: url.length, url}]});
        };
        const cover = articleMedia(article.cover_media_results?.result?.media_id, article.cover_media_results?.result?.media_info);
        if (cover) blocks.push(cover);
        for (const source of state.blocks) {
          const text = source.text || '', depth = source.depth || 0, type = source.type, inline = inlineRanges(source, entities);
          const ordered = type === 'ordered-list-item', isList = ordered || type === 'unordered-list-item';
          if (!isList) counters.length = 0;
          if (type === 'atomic') {
            const entity = entities.get(String(source.entity_ranges?.[0]?.key)), data = entity?.data || {};
            const added = entity?.type === 'DIVIDER' ? [makeBlock('divider')]
              : entity?.type === 'MARKDOWN' ? markdownBlocks(data.markdown)
              : entity?.type === 'MEDIA' ? (data.media_items || []).map(item => articleMedia(item.media_id, media.get(String(item.media_id)), data.caption))
              : entity?.type === 'TWEET' && data.tweet_id ? [embeddedPost(data.tweet_id, posts)] : null;
            blocks.push(...(added?.length ? added.map(block => block || unknownModule()) : [unknownModule()]));
          } else if (isList) {
            counters.length = Math.min(counters.length, depth + 1);
            const count = counters[depth]?.ordered === ordered ? counters[depth].count + 1 : 1;
            counters[depth] = {ordered, count};
            blocks.push(makeBlock(ordered ? 'ordered_list_item' : 'unordered_list_item', {text, depth, ...inline, listMarker: ordered ? `${count}.` : null}));
          } else if (type === 'code-block') blocks.push(makeBlock('code', {text}));
          else if (!text.trim()) blocks.push(makeBlock('blank_line'));
          else if (headings[type]) blocks.push(makeBlock('heading', {text, level: headings[type], ...inline}));
          else if (type === 'blockquote') blocks.push(makeBlock('quote', {text, ...inline}));
          else blocks.push(makeBlock('paragraph', {text, ...inline}));
        }
        return blocks;
      };

      // Post text with real link targets, without trailing media short links.
      const postLines = tweet => {
        const note = tweet.note_tweet?.note_tweet_results?.result, details = tweet.details;
        const text = note?.text ?? details.full_text, table = pointTable(text), decode = value => note ? value
          : value.replace(/&(amp|lt|gt|quot|#39);/g, (_, name) => ({amp: '&', lt: '<', gt: '>', quot: '"', '#39': "'"})[name]);
        const locate = (indices, expected) => {
          const [from, to] = indices || [];
          for (const range of [[table[from], table[to]], [from, to]])
            if (range[0] < range[1] && text.slice(...range).toLowerCase() === expected.toLowerCase()) return range;
          const found = text.toLowerCase().indexOf(expected.toLowerCase());
          return found < 0 ? null : [found, found + expected.length];
        };
        const quotedID = tweet.quoted_tweet_results?.rest_id, edits = [];
        if (!note) for (const item of tweet.media_entities2 || []) {
          const start = table[item.indices?.[0]], end = table[item.indices?.[1]];
          if (start < end && text.slice(start, end).startsWith('https://t.co/') && !edits.some(edit => edit.range[0] === start)) edits.push({range: [start, end], text: ''});
        }
        for (const item of (note ? note.entity_set?.urls : tweet.url_entities) || []) {
          const range = item.url && locate(item.indices, item.url), url = https(item.expanded_url || item.url);
          if (!range || !url) continue;
          const isQuote = quotedID && new RegExp(`/status/${quotedID}(?:\\D|$)`).test(url);
          edits.push(isQuote ? {range, text: ''} : {range, text: url, url});
        }
        for (const item of (note ? note.entity_set?.user_mentions : tweet.mention_entities) || []) {
          const range = item.screen_name && locate(item.indices, '@' + item.screen_name);
          if (range) edits.push({range, url: 'https://x.com/' + item.screen_name});
        }
        edits.sort((a, b) => a.range[0] - b.range[0]);
        let output = '', cursor = 0;
        const links = [], positions = [];
        for (const edit of edits) {
          const [start, end] = edit.range;
          if (start < cursor) continue;
          positions.push([cursor, output.length]);
          output += decode(text.slice(cursor, start));
          const value = edit.text ?? decode(text.slice(start, end));
          if (edit.url && value) links.push({offset: output.length, length: value.length, url: edit.url});
          positions.push([start, output.length]);
          output += value;
          cursor = end;
        }
        positions.push([cursor, output.length]);
        output += decode(text.slice(cursor));
        const mapped = raw => { const mark = positions.filter(item => item[0] <= raw).pop() || [0, 0]; return Math.min(output.length, mark[1] + raw - mark[0]); };
        const styles = (note?.richtext?.richtext_tags || []).flatMap(tag => {
          const offset = mapped(table[tag.from_index] ?? 0), length = mapped(table[tag.to_index] ?? 0) - offset;
          return length > 0 ? (tag.richtext_types || []).flatMap(type => styleNames[type.toLowerCase()] ? [{offset, length, style: styleNames[type.toLowerCase()]}] : []) : [];
        });
        const blocks = [];
        let position = 0;
        for (const line of output.split('\n')) {
          const start = position + line.length - line.trimStart().length, end = position + line.trimEnd().length;
          const clip = ranges => ranges.flatMap(range => {
            const left = Math.max(range.offset, start), right = Math.min(range.offset + range.length, end);
            return right > left ? [{...range, offset: left - start, length: right - left}] : [];
          });
          if (end > start) blocks.push(makeBlock('paragraph', {text: output.slice(start, end), styles: clip(styles), links: clip(links)}));
          else if (blocks.length && blocks[blocks.length - 1].kind !== 'blank_line') blocks.push(makeBlock('blank_line'));
          position += line.length + 1;
        }
        while (blocks.length && blocks[blocks.length - 1].kind === 'blank_line') blocks.pop();
        return blocks;
      };
      const postBlocks = (chain, posts) => {
        const blocks = [];
        for (const tweet of chain) {
          if (blocks.length) blocks.push(makeBlock('blank_line'));
          blocks.push(...postLines(tweet));
          for (const item of tweet.media_entities2 || []) {
            if (item.type === 'photo' && item.media_url_https)
              blocks.push(makeBlock('image', {imageURL: item.media_url_https, imageID: item.id_str || null, altText: item.ext_alt_text || null}));
            else if (item.video_info) blocks.push(videoBlock(item.id_str, item.video_info.variants, item.media_url_https, item.video_info.duration_millis));
          }
          const quoted = tweet.quoted_tweet_results?.rest_id;
          if (quoted) blocks.push(embeddedPost(quoted, posts));
        }
        return blocks;
      };

      const publishedAt = (tweet, article) => {
        const time = Number(tweet?.details?.created_at_ms) || Number(article?.metadata?.first_published_at_secs) * 1000;
        return time > 0 ? new Date(time).toISOString() : null;
      };
      // What X shows around the text (author line, labels, counters), used only
      // to recognise the paid partnership label. Body lines are removed so a
      // mention inside the text never counts, and so are counters: they change
      // while the page is open and would keep the capture from settling.
      const disclosureSignals = (title, blocks) => {
        const root = [...document.querySelectorAll('main article')].find(node => (node.innerText || '').includes(title));
        if (!root) return {disclosureChromeText: '', disclosureLinkURLs: [], disclosureTestIDs: []};
        const clean = value => value.replace(/\u00a0/g, ' ').trim();
        const body = new Set([title, ...blocks.map(block => block.text)].flatMap(value => value.split('\n')).map(clean));
        const bodyLinks = new Set(blocks.flatMap(block => block.links.map(link => link.url)));
        const labels = [...root.querySelectorAll('[aria-label]')].map(node => node.getAttribute('aria-label') || '');
        return {
          disclosureChromeText: [...(root.innerText || '').split('\n'), ...labels].map(clean).filter(line => line && line.length <= 80 && !body.has(line) && (!/\d/.test(line) || line.includes('@'))).join('\n').slice(0, 4000),
          disclosureLinkURLs: [...root.querySelectorAll('a[href]')].map(anchor => anchor.href).filter(url => !bodyLinks.has(url)).slice(0, 80),
          disclosureTestIDs: []
        };
      };

      const currentPostID = () => location.pathname.match(/\/(?:status|article)\/(\d{1,19})(?:\/|$)/i)?.[1] || null;
      const describe = (id, title, tweet, article, blocks, extra) => {
        const author = userOf(tweet);
        return {
          postID: id, title, authorHandle: author.handle || null, authorName: author.name || null, publishedAt: publishedAt(tweet, article),
          pageURL: location.href, blocks, unsupportedBlockCount: 0, ...extra
        };
      };

      window.__markxPageData = {
        // The Article on this page, or null while (or if) it is not available.
        article(metadataOnly = false) {
          const id = currentPostID();
          if (!id) return null;
          const {posts, bodies} = collect();
          const article = bodies.get(id);
          if (!article?.title) return null;
          const blocks = articleBlocks(article, posts);
          return describe(id, article.title, posts.get(id), article, metadataOnly ? [] : blocks, disclosureSignals(article.title, blocks));
        },
        // The focal post and the author's own consecutive replies.
        post() {
          const id = currentPostID(), {posts} = collect(), focal = posts.get(id);
          if (!focal || focal.article) return null;
          const author = userOf(focal), chain = [focal];
          while (chain.length < 300) {
            const tail = chain[chain.length - 1].rest_id;
            const next = [...posts.values()].filter(tweet => tweet.reply_to_results?.rest_id === tail && userOf(tweet).id === author.id && !tweet.article && !chain.includes(tweet))
              .sort((a, b) => a.rest_id.length - b.rest_id.length || (a.rest_id < b.rest_id ? -1 : 1))[0];
            if (!next) break;
            chain.push(next);
          }
          const blocks = postBlocks(chain, posts);
          if (!blocks.some(block => block.text.trim() || block.kind === 'image')) return null;
          const firstLine = blocks.find(block => block.kind === 'paragraph')?.text || '';
          const title = (firstLine.length > 60 ? firstLine.slice(0, 60) + '…' : firstLine) || (author.name ? `${author.name} 的帖子` : '图片帖子');
          return describe(id, title, focal, null, blocks, {
            contentType: chain.length > 1 ? 'thread' : 'long_post', disclosureChromeText: '', disclosureLinkURLs: [], disclosureTestIDs: []
          });
        },
        // Articles tab of one creator, in the order X lists them.
        articleList(handle) {
          const expected = String(handle || '').replace(/^@/, '').toLowerCase(), items = new Map();
          let pages = 0, lastPageCount = 0, ended = false;
          for (const {operation, body} of payloads()) {
            if (operation !== 'UserArticlesTweets') continue;
            pages++;
            lastPageCount = 0;
            ended = false;
            walk(body, node => {
              if (node.__typename === 'TimelineTerminateTimeline' && node.direction !== 'Top') ended = true;
              const tweet = unwrap(node.itemContent?.tweet_results?.result);
              if (!tweet?.rest_id) return;
              lastPageCount++;
              const title = tweet.article?.article_results?.result?.title;
              if (title === undefined || userOf(tweet).handle.toLowerCase() !== expected) return;
              items.set(tweet.rest_id, {title: title || '', url: `https://x.com/${expected}/status/${tweet.rest_id}`});
            });
          }
          return {loaded: pages > 0, items: [...items.values()], mayHaveMore: pages > 0 && lastPageCount > 0 && !ended};
        }
      };
    })();
    """#
}
