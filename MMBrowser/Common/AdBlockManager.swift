import Foundation
import WebKit

final class AdBlockManager {
    static let shared = AdBlockManager()
    static let blockCountHandlerName = "mmBlockCount"

    private let networkRuleListID = "MMBrowserAdNetworkBlock"
    private let cosmeticRuleListID = "MMBrowserAdCosmeticBlock"
    private var cachedNetworkList: WKContentRuleList?
    private var cachedCosmeticList: WKContentRuleList?
    private var isCompiling = false
    private var waiters: [(WKContentRuleList?, WKContentRuleList?) -> Void] = []
    private var compiledFingerprint: String = ""

    var isEnabled: Bool {
        get { AppSettings.trackerProtectionEnabled }
        set { AppSettings.trackerProtectionEnabled = newValue }
    }

    private init() {}

    func prepare() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Always warm the compiled lists when tracker protection is on so the first
            // WebView can attach them synchronously and start loading without waiting.
            guard self.isEnabled else { return }
            self.resolveRuleLists { _, _ in }
        }
    }

    func invalidateCompiledLists() {
        cachedNetworkList = nil
        cachedCosmeticList = nil
        compiledFingerprint = ""
        guard let store = WKContentRuleListStore.default() else {
            prepare()
            return
        }
        store.removeContentRuleList(forIdentifier: networkRuleListID) { _ in }
        store.removeContentRuleList(forIdentifier: cosmeticRuleListID) { _ in }
        prepare()
    }

    /// Attach rule lists without blocking WebView creation.
    /// Uses cache immediately when warm; otherwise starts compile and adds lists when ready
    /// (applies to in-flight / subsequent resource loads on the same configuration).
    func apply(to configuration: WKWebViewConfiguration, completion: @escaping () -> Void) {
        let ucc = configuration.userContentController
        let attachScriptsIfNeeded = {
            if AppSettings.trackerProtectionEnabled, AppSettings.accurateBlockCountEnabled {
                ucc.addUserScript(Self.blockCountUserScript)
            }
        }
        let attachLists: (WKContentRuleList?, WKContentRuleList?) -> Void = { network, cosmetic in
            if let network { ucc.add(network) }
            if let cosmetic { ucc.add(cosmetic) }
        }

        let run: () -> Void = {
            guard self.isEnabled else {
                completion()
                return
            }
            let fingerprint = self.currentFingerprint()
            if let n = self.cachedNetworkList, let c = self.cachedCosmeticList, fingerprint == self.compiledFingerprint {
                attachLists(n, c)
                attachScriptsIfNeeded()
                completion()
                return
            }
            // Do not wait for compile — create the WebView and start navigation now.
            completion()
            self.resolveRuleLists { network, cosmetic in
                attachLists(network, cosmetic)
                attachScriptsIfNeeded()
            }
        }
        if Thread.isMainThread {
            run()
        } else {
            DispatchQueue.main.async(execute: run)
        }
    }

    /// Hot-swap content rule lists on live WebViews (AdBlock + Image Block) without destroying them.
    func refreshContentRuleLists(on webViews: [WKWebView], completion: @escaping () -> Void) {
        let finishApply: (WKContentRuleList?, WKContentRuleList?, WKContentRuleList?) -> Void = { network, cosmetic, image in
            for webView in webViews {
                let ucc = webView.configuration.userContentController
                ucc.removeAllContentRuleLists()
                let blockTrackers = SiteBlockingStore.isProtectionOn(for: webView.url)
                if blockTrackers {
                    if let network { ucc.add(network) }
                    if let cosmetic { ucc.add(cosmetic) }
                }
                if let image { ucc.add(image) }
            }
            completion()
        }
        DispatchQueue.main.async {
            let withImage: (WKContentRuleList?, WKContentRuleList?) -> Void = { network, cosmetic in
                ImageBlockManager.shared.currentRuleList { image in
                    finishApply(network, cosmetic, image)
                }
            }
            if AppSettings.trackerProtectionEnabled {
                self.resolveRuleLists { network, cosmetic in
                    withImage(network, cosmetic)
                }
            } else {
                withImage(nil, nil)
            }
        }
    }

    private func resolveRuleLists(completion: @escaping (WKContentRuleList?, WKContentRuleList?) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        let fingerprint = currentFingerprint()
        if let n = cachedNetworkList, let c = cachedCosmeticList, fingerprint == compiledFingerprint {
            completion(n, c)
            return
        }
        waiters.append(completion)
        guard !isCompiling else { return }
        isCompiling = true
        compiledFingerprint = fingerprint

        let networkJSON = Self.encodeRules(Self.networkRules())
        let cosmeticJSON = Self.encodeRules(Self.cosmeticRules())

        guard let store = WKContentRuleListStore.default() else {
            isCompiling = false
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0(nil, nil) }
            return
        }
        store.compileContentRuleList(forIdentifier: networkRuleListID, encodedContentRuleList: networkJSON) { [weak self] networkList, networkError in
            if let networkError = networkError {
                print("[AdBlock] network compile failed: \(networkError.localizedDescription)")
            }
            store.compileContentRuleList(forIdentifier: self?.cosmeticRuleListID ?? "MMBrowserAdCosmeticBlock", encodedContentRuleList: cosmeticJSON) { cosmeticList, cosmeticError in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if let cosmeticError = cosmeticError {
                        print("[AdBlock] cosmetic compile failed: \(cosmeticError.localizedDescription)")
                    }
                    self.cachedNetworkList = networkList
                    self.cachedCosmeticList = cosmeticList
                    self.isCompiling = false
                    let pending = self.waiters
                    self.waiters.removeAll()
                    pending.forEach { $0(networkList, cosmeticList) }
                }
            }
        }
    }

    private func currentFingerprint() -> String {
        let f = FilterUpdateManager.shared
        // v5: Narrow video cosmetic selectors; VideoAdShield no longer strips player shells.
        // Meta first-party documents exempt from network blocks (except pure pixels)
        // + cosmetic unless-domain on Meta hosts.
        return "v5-\(f.manifestVersion)-\(f.networkDomains.count)-\(f.cosmeticSelectors.count)"
    }

    /// Document hosts where Meta first-party apps must not be content-blocked.
    private static let metaFirstPartyDocumentDomains = [
        "*facebook.com", "*fb.com", "*fb.watch", "*messenger.com", "*instagram.com"
    ]

    private static func networkRules() -> [[String: Any]] {
        FilterUpdateManager.shared.networkDomains.map { domain in
            let escaped = domain.replacingOccurrences(of: ".", with: "\\.")
            var trigger: [String: Any] = ["url-filter": ".*\(escaped).*"]
            let lowered = domain.lowercased()
            var unless = Set<String>()
            // On X/Twitter pages, allow first-party analytics used by the cookie consent flow.
            if lowered.contains("twitter") || lowered.contains("t.co") {
                unless.formUnion(["*x.com", "*twitter.com", "*t.co", "*twimg.com"])
            }
            // Keep pure Meta pixels blocked even on Facebook; allow everything else on Meta
            // documents so m.facebook.com CSS/JS/CDN boot is never collateral damage.
            let isPurePixel =
                lowered.contains("facebook.com/tr")
                || lowered.hasPrefix("pixel.facebook")
            let isMetaBootstrap =
                lowered == "connect.facebook.net"
                || lowered.hasSuffix(".connect.facebook.net")
                || lowered == "ep2.facebook.com"
                || lowered == "an.facebook.com"
            if !isPurePixel {
                unless.formUnion(metaFirstPartyDocumentDomains)
            }
            if isMetaBootstrap {
                unless.formUnion(metaFirstPartyDocumentDomains)
            }
            if !unless.isEmpty {
                trigger["unless-domain"] = Array(unless).sorted()
            }
            return [
                "trigger": trigger,
                "action": ["type": "block"]
            ]
        }
    }

    private static func cosmeticRules() -> [[String: Any]] {
        let selectors = FilterUpdateManager.shared.cosmeticSelectors
        // WKContentRuleList has practical selector length limits — chunk.
        var rules: [[String: Any]] = []
        let chunkSize = 40
        var i = 0
        while i < selectors.count {
            let end = min(i + chunkSize, selectors.count)
            let chunk = Array(selectors[i..<end]).joined(separator: ", ")
            // Broad cosmetic selectors break Facebook/Instagram class names — skip on Meta.
            rules.append([
                "trigger": [
                    "url-filter": ".*",
                    "unless-domain": metaFirstPartyDocumentDomains
                ] as [String: Any],
                "action": [
                    "type": "css-display-none",
                    "selector": chunk
                ] as [String: Any]
            ])
            i = end
        }
        return rules
    }

    private static func encodeRules(_ rules: [[String: Any]]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: rules, options: [])
        return String(data: data, encoding: .utf8)!
    }

    /// Counts cosmetic ad nodes for the shield badge. Debounced; main frame only.
    private static var blockCountUserScript: WKUserScript {
        let selectors = FilterUpdateManager.shared.cosmeticSelectors
        let json = (try? JSONSerialization.data(withJSONObject: selectors, options: [])).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let source = """
        (function() {
          if (window.__mmBlockCountInstalled) return;
          window.__mmBlockCountInstalled = true;
          var SELECTORS = \(json);
          var last = -1;
          var pending = null;
          function countNow() {
            var n = 0;
            try {
              for (var i = 0; i < SELECTORS.length; i++) {
                try { n += document.querySelectorAll(SELECTORS[i]).length; } catch (e) {}
              }
            } catch (e) {}
            if (n !== last) {
              last = n;
              try {
                if (window.webkit && webkit.messageHandlers && webkit.messageHandlers.mmBlockCount) {
                  webkit.messageHandlers.mmBlockCount.postMessage({ count: n });
                }
              } catch (e) {}
            }
          }
          function scheduleCount() {
            if (pending) return;
            pending = setTimeout(function() {
              pending = null;
              countNow();
            }, 750);
          }
          document.addEventListener('DOMContentLoaded', scheduleCount, { once: true });
          setInterval(scheduleCount, 5000);
          try {
            new MutationObserver(scheduleCount).observe(document.documentElement, { childList: true, subtree: true });
          } catch (e) {}
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
    }
}

/// Expands tiny Facebook video viewers without touching the news-feed homepage layout.
/// Only mutates videos inside `[role="dialog"]` or on explicit watch/reel routes.
enum FacebookVideoLayoutFix {
    static var userScript: WKUserScript {
        WKUserScript(source: scriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    static var scriptSourceForEvaluation: String { scriptSource }

    private static let scriptSource: String = #"""
    (function() {
      if (window.__mmFbVideoLayoutFixV3) return;
      window.__mmFbVideoLayoutFixV3 = true;
      try {
        var h = (location.hostname || '').toLowerCase();
        if (h !== 'facebook.com' && h.indexOf('.facebook.com') === -1
            && h !== 'fb.com' && h.indexOf('.fb.com') === -1
            && h !== 'fb.watch' && h.indexOf('.fb.watch') === -1) {
          return;
        }
      } catch (e) { return; }

      var VIEWPORT = 'width=device-width, initial-scale=1, minimum-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover';

      function applyViewport() {
        try {
          var metas = document.querySelectorAll('meta[name="viewport"]');
          if (!metas.length) {
            var meta = document.createElement('meta');
            meta.name = 'viewport';
            meta.content = VIEWPORT;
            (document.head || document.documentElement).appendChild(meta);
            return;
          }
          for (var i = 0; i < metas.length; i++) {
            // Do not shrink an already-mobile viewport; only normalize obvious desktop widths.
            var cur = metas[i].getAttribute('content') || '';
            if (/width\s*=\s*device-width/i.test(cur) && /initial-scale\s*=\s*1/i.test(cur)) return;
            metas[i].setAttribute('content', VIEWPORT);
          }
        } catch (e) {}
      }

      function isWatchURL() {
        try {
          var p = (location.pathname || '').toLowerCase();
          if (/\/(reel|reels|watch|videos)\b/.test(p)) return true;
          if (/story\.php/.test(p)) return true;
        } catch (e) {}
        return false;
      }

      /// Strict gate: never restyle the homepage feed — only dialog overlays or watch routes.
      function viewerScope(video) {
        if (!video) return null;
        var dialog = video.closest('[role="dialog"]');
        if (dialog) return dialog;
        if (isWatchURL()) {
          // On dedicated watch/reel pages, scope to the nearest large dark stage if possible.
          var node = video.parentElement;
          for (var i = 0; i < 8 && node && node !== document.body; i++) {
            try {
              var r = node.getBoundingClientRect();
              if (r.width >= window.innerWidth * 0.85 && r.height >= window.innerHeight * 0.55) {
                return node;
              }
            } catch (e) {}
            node = node.parentElement;
          }
          return video.parentElement;
        }
        return null;
      }

      function sizeWithin(scope, video) {
        if (!scope || !video || !scope.contains(video)) return;
        try {
          video.removeAttribute('width');
          video.removeAttribute('height');
          video.style.setProperty('width', '100%', 'important');
          video.style.setProperty('height', '100%', 'important');
          video.style.setProperty('max-width', '100%', 'important');
          video.style.setProperty('max-height', '100%', 'important');
          video.style.setProperty('object-fit', 'contain', 'important');
        } catch (e) {}

        // Only restyle ancestors inside the scoped viewer — never climb into the feed shell.
        var node = video.parentElement;
        for (var depth = 0; depth < 8 && node && scope.contains(node); depth++) {
          try {
            var r = node.getBoundingClientRect();
            if (r.width < window.innerWidth * 0.6 || r.height < window.innerHeight * 0.4) {
              node.style.setProperty('width', '100%', 'important');
              node.style.setProperty('max-width', '100%', 'important');
              node.style.setProperty('height', '100%', 'important');
              node.style.setProperty('min-height', '60vh', 'important');
              node.style.setProperty('flex', '1 1 auto', 'important');
            }
          } catch (e2) {}
          if (node === scope) break;
          node = node.parentElement;
        }

        try {
          if (scope.getAttribute('role') === 'dialog') {
            scope.style.setProperty('width', '100vw', 'important');
            scope.style.setProperty('height', '100vh', 'important');
            scope.style.setProperty('max-width', '100vw', 'important');
            scope.style.setProperty('max-height', '100vh', 'important');
          }
        } catch (e3) {}
      }

      function fix() {
        applyViewport();
        try {
          var videos = document.querySelectorAll('video');
          for (var i = 0; i < videos.length; i++) {
            var v = videos[i];
            var scope = viewerScope(v);
            if (!scope) continue;
            var r = v.getBoundingClientRect();
            if (r.width <= 0) continue;
            if (r.width >= window.innerWidth * 0.7 && r.height >= window.innerHeight * 0.45) continue;
            sizeWithin(scope, v);
          }
        } catch (e) {}
      }

      applyViewport();
      document.addEventListener('DOMContentLoaded', fix, { once: true });
      var pending = null;
      function schedule() {
        if (pending) return;
        pending = setTimeout(function() {
          pending = null;
          fix();
        }, 400);
      }
      setInterval(schedule, 2000);
      try {
        new MutationObserver(schedule).observe(document.documentElement, { childList: true, subtree: true });
      } catch (e4) {}
    })();
    """#
}

/// Hides Facebook feed Sponsored / 「赞助内容」 cards.
/// Handles FB's scrambled letter spans, invisible Unicode, and SVG sprite labels.
/// Collapses only rendered post cards (never the feed shell) to avoid black screens.
enum FacebookSponsoredShield {
    static func isFacebookFeedHost(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased() else { return false }
        if host == "facebook.com" || host.hasSuffix(".facebook.com") { return true }
        if host == "fb.com" || host.hasSuffix(".fb.com") { return true }
        if host == "fb.watch" || host.hasSuffix(".fb.watch") { return true }
        return false
    }

    static var userScript: WKUserScript {
        WKUserScript(source: scriptSource, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
    }

    /// For already-loaded Facebook documents (Meta skips cancel+reload).
    static var scriptSourceForEvaluation: String { scriptSource }

    private static let scriptSource: String = #"""
    (function() {
      if (window.__mmFbSponsoredShieldV3) return;
      window.__mmFbSponsoredShieldV3 = true;
      try {
        var h = (location.hostname || '').toLowerCase();
        if (h !== 'facebook.com' && h.indexOf('.facebook.com') === -1
            && h !== 'fb.com' && h.indexOf('.fb.com') === -1
            && h !== 'fb.watch' && h.indexOf('.fb.watch') === -1) {
          return;
        }
      } catch (e) { return; }

      var LABELS = {
        'sponsored': 1, '赞助内容': 1, '贊助': 1, '贊助內容': 1,
        'gesponsert': 1, 'gesponsord': 1, 'sponsorisé': 1, 'sponsorise': 1,
        'sponsorisée': 1, 'patrocinado': 1, 'patrocinada': 1, 'publicidad': 1,
        'sponsorizzata': 1, 'anzeige': 1, 'bersponsor': 1, 'スポンサー': 1,
        '광고': 1, 'promoted': 1
      };
      // Cf/Mn/Co — FB pads every letter so plain textContent never equals "Sponsored".
      var INVISIBLE_RE = /[\u200B-\u200F\u202A-\u202E\u2060-\u206F\uFEFF\u00AD\u034F\u061C]|[\u0300-\u036F]|[\uE000-\uF8FF]/g;
      var SEP_RE = /^[\s·•|．.]+|[\s·•|．.]+$/g;

      function clean(s) {
        return String(s || '').replace(INVISIBLE_RE, '').replace(/\s+/g, ' ').trim().replace(SEP_RE, '');
      }
      function isLabel(s) {
        var t = clean(s);
        if (!t || t.length > 28) return false;
        return !!LABELS[t.toLowerCase()] || !!LABELS[t];
      }
      function collectOrderedLeaves(node, depth) {
        if (!node) return [];
        if (node.nodeType === 3) return [{ text: node.textContent || '', n: null }];
        if (node.nodeType !== 1) return [];
        if (depth > 4) return [];
        var kids = Array.prototype.slice.call(node.childNodes || []);
        var withOrder = kids.map(function(child, index) {
          var order = index, hidden = false;
          if (child.nodeType === 1) {
            try {
              var cs = getComputedStyle(child);
              var parsed = parseInt(cs.order, 10);
              if (!isNaN(parsed)) order = parsed;
              hidden = cs.display === 'none' || cs.visibility === 'hidden';
            } catch (e) {}
          }
          return { child: child, order: order, hidden: hidden };
        });
        withOrder.sort(function(a, b) { return a.order - b.order; });
        var leaves = [];
        for (var i = 0; i < withOrder.length; i++) {
          var item = withOrder[i];
          if (item.hidden) continue;
          var child = item.child;
          if (child.nodeType === 1 && child.tagName === 'SPAN' && (!child.children || !child.children.length)) {
            leaves.push({ text: child.textContent || '', n: child.classList ? child.classList.length : 0 });
          } else {
            leaves = leaves.concat(collectOrderedLeaves(child, depth + 1));
          }
        }
        return leaves;
      }
      function labelVariants(el) {
        var leaves = collectOrderedLeaves(el, 0);
        if (!leaves.length) return [];
        function assemble(keep) {
          var out = '';
          for (var i = 0; i < leaves.length; i++) {
            if (leaves[i].n === null || keep(leaves[i].n)) out += leaves[i].text;
          }
          return clean(out);
        }
        return [assemble(function() { return true; }), assemble(function(n) { return n > 10; }), assemble(function(n) { return n <= 10; })];
      }
      function elementLooksSponsored(el) {
        if (!el) return false;
        if (isLabel(el.getAttribute && el.getAttribute('aria-label'))) return true;
        var variants = labelVariants(el);
        for (var i = 0; i < variants.length; i++) if (isLabel(variants[i])) return true;
        if (isLabel(el.textContent)) return true;
        return false;
      }
      function resolveSvgLabel(useEl) {
        try {
          var href = useEl.getAttribute('href') || useEl.getAttributeNS('http://www.w3.org/1999/xlink', 'href') || '';
          if (!href || href.charAt(0) !== '#') return '';
          var target = document.getElementById(href.slice(1));
          return target ? clean(target.textContent) : '';
        } catch (e) { return ''; }
      }
      function isUnsafeUnit(unit) {
        if (!unit || unit === document.body || unit === document.documentElement) return true;
        if (unit.id === 'root' || unit.id === 'mount_0_0') return true;
        var role = unit.getAttribute && unit.getAttribute('role');
        if (role === 'main' || role === 'navigation' || role === 'banner') return true;
        try {
          var r = unit.getBoundingClientRect();
          if (r.height >= window.innerHeight * 0.92) return true;
          if (unit.querySelectorAll('[aria-posinset]').length > 3) return true;
          if (unit.querySelectorAll('[role="article"]').length > 2) return true;
        } catch (e) {}
        return false;
      }
      function findUnit(el) {
        if (!el || !el.closest) return null;
        if (el.closest('[role="dialog"]')) return null;
        var article = el.closest('[role="article"], [data-pagelet^="FeedUnit"]');
        if (article && !isUnsafeUnit(article)) return article;
        var pos = el.closest('[aria-posinset]');
        if (pos && !isUnsafeUnit(pos)) return pos;
        // Mobile feed: post is last ancestor before a many-child feed container.
        var node = el;
        for (var i = 0; i < 12 && node && node.parentElement; i++) {
          var parent = node.parentElement;
          if (parent === document.body) break;
          if (parent.childElementCount >= 8) {
            if (node.offsetWidth === 0) return null; // virtualised — wait until revealed
            if (node.offsetWidth < parent.clientWidth * 0.55) return null;
            if (isUnsafeUnit(node)) return null;
            return node;
          }
          node = parent;
        }
        return null;
      }
      function collapse(unit) {
        if (!unit || unit.getAttribute('data-mm-fb-sponsored') === '1') return false;
        if (isUnsafeUnit(unit)) return false;
        // Prefer collapse over display:none so FB's virtualised feed swap-in keeps working.
        unit.setAttribute('data-mm-fb-sponsored', '1');
        unit.style.setProperty('height', '0', 'important');
        unit.style.setProperty('max-height', '0', 'important');
        unit.style.setProperty('min-height', '0', 'important');
        unit.style.setProperty('overflow', 'hidden', 'important');
        unit.style.setProperty('opacity', '0', 'important');
        unit.style.setProperty('margin', '0', 'important');
        unit.style.setProperty('padding', '0', 'important');
        unit.style.setProperty('border', '0', 'important');
        unit.setAttribute('aria-hidden', 'true');
        return true;
      }
      function hideFrom(el) {
        var unit = findUnit(el);
        return unit ? collapse(unit) : false;
      }

      var pending = null;
      var revealObserver = null;
      function scanRoot(root) {
        var scope = root && root.querySelectorAll ? root : document;
        var hidden = 0;
        var maxHide = 20;
        function hit(el) {
          if (hidden >= maxHide || !el) return;
          if (hideFrom(el)) hidden++;
        }
        try {
          var links = scope.querySelectorAll('a[href*="/ads/about"]');
          for (var i = 0; i < links.length; i++) hit(links[i]);
        } catch (e) {}
        try {
          var uses = scope.querySelectorAll('use');
          for (var u = 0; u < uses.length; u++) {
            if (isLabel(resolveSvgLabel(uses[u]))) hit(uses[u]);
          }
        } catch (e2) {}
        try {
          var labeled = scope.querySelectorAll('[aria-label]');
          for (var j = 0; j < labeled.length; j++) {
            if (isLabel(labeled[j].getAttribute('aria-label'))) hit(labeled[j]);
          }
        } catch (e3) {}
        try {
          // Scrambled letter labels live in short span trees near the byline.
          var spans = scope.querySelectorAll('span');
          for (var k = 0; k < spans.length; k++) {
            var sp = spans[k];
            if (!sp.children || sp.children.length < 4 || sp.children.length > 24) continue;
            if (elementLooksSponsored(sp)) hit(sp);
          }
        } catch (e4) {}
      }
      function schedule(root) {
        if (pending) return;
        pending = setTimeout(function() {
          pending = null;
          scanRoot(root || document);
        }, 450);
      }
      function watchReveals() {
        try {
          if (revealObserver) return;
          revealObserver = new IntersectionObserver(function(entries) {
            for (var i = 0; i < entries.length; i++) {
              if (entries[i].isIntersecting) schedule(entries[i].target);
            }
          }, { rootMargin: '600px' });
          var feedKids = document.querySelectorAll('[role="feed"] > *, [aria-posinset], [data-pagelet^="FeedUnit"]');
          for (var i = 0; i < feedKids.length; i++) revealObserver.observe(feedKids[i]);
        } catch (e) {}
      }

      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', function() { schedule(); watchReveals(); }, { once: true });
      } else {
        schedule();
        watchReveals();
      }
      setInterval(function() { schedule(); watchReveals(); }, 2800);
      try {
        new MutationObserver(function() { schedule(); }).observe(document.documentElement, { childList: true, subtree: true });
      } catch (e5) {}
    })();
    """#
}
