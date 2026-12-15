# X Browser Feature Catalog

Product positioning: **dual primary** — a **private browser** and a **multi-account browser**. Ads and trackers are blocked by default; Spaces keep logins from mixing.  
**Website emphasis:** highlight the dual ad-free claim up front — (1) **no in-app ads** on Free or Premium, and (2) **built-in web ad & tracker blocking** (best-effort).  
YouTube experience and the built-in player remain strong acquisition hooks, not a third brand identity.  
Honest boundary: isolation, blocking, and local locks — not a VPN, not IP anonymity, and not “blocks all trackers” / “ad-free YouTube.”

This document lists **core** vs **non-core** features. Each row is one user-facing capability with a short description.  
Premium (current): unlimited Spaces, Space Lock, and saving songs to My songs, via Yearly/Monthly subscription or Lifetime one-time purchase. Free tier includes up to **3** Spaces.

---

## 1. Core features

Capabilities that define X Browser’s identity, or that are essential to being a credible daily browser.

### 1.1 Multi-identity (Spaces)

| Feature | Description |
| --- | --- |
| **Spaces** | Separate browsing identities. Each Space keeps its own cookies, site data, history, bookmarks, tabs, Watch Later, Reading List, and passwords so accounts do not mix. The same page URL can stay open in more than one Space at once. |
| **Space switcher** | Quick switch between Spaces from browser chrome (space chip / account UI) without losing isolation. |
| **Space Hub / home per Space** | Per-Space home surface with favorites and space-oriented entry points. |
| **Favorites (per Space)** | Home shortcuts (WhatsApp, Instagram, Facebook, Messenger, Telegram, YouTube) scoped to the active Space. |
| **Manage Spaces** | Create, rename, duplicate, and delete Spaces. Duplicate copies settings into a new session ID so you can sign in separately (e.g. second Facebook). Deleting a Space plays the same full-page burn for about 1.5s, then the Space is removed. Creating beyond the free cap requires Premium. |
| **Isolated vs Shared explanation** | In-product education: what is isolated per Space vs shared app-wide (e.g. Downloads). |
| **Split View (dual Space)** | Two panes at once, each bound to a different Space—side by side on wide displays (iPhone Duo unfolded / iPad / landscape), stacked on narrow phones; useful for dual WhatsApp/Facebook/IG or comparing two logins. First-run Wow lets users pick WhatsApp, Facebook, or Instagram. Layout work is skipped when Duo/fold only re-layouts at the same size. |
| **Private Browsing** | Incognito tabs that do not keep history, cookies, or site data after they are closed; downloads off. Does not hide network IP. |

### 1.2 Protection for identities (locks)

| Feature | Description |
| --- | --- |
| **App Lock** | Lock the whole app on launch / after background with PIN, pattern, and optional biometrics. |
| **Second Lock (decoy / secondary password)** | Alternate App Lock PIN or pattern (must differ from the primary). Unlocking with it opens a decoy session where locked Spaces and lock feature entry points stay completely hidden. |
| **Space Lock** | PIN/pattern lock for an individual Space. **Premium.** Opening the tab switcher from a Space you are already viewing does not ask for that Space's lock again; switching to another locked Space still does. Locked Spaces stay hidden under Second Lock sessions. |

### 1.3 Essential browsing

| Feature | Description |
| --- | --- |
| **Tabs** | Open, switch, and manage tabs (including address-bar swipe between page tabs). Distinct page URLs open as separate tabs even on the same domain; an exact URL already open in the same Space is selected instead (other Spaces keep their own copy). Long-press a tab in the switcher for Move to Space or Open in Space (opens the page in another Space without closing the original). In the tab switcher, Space chips, Add Space, and Settings sit above the bottom bar; the selected chip uses that Space's color. Opening the switcher scrolls the chip row so the current Space is fully visible. Dragging left or right on the tab list switches Spaces, with the page following the finger. |
| **Address bar (search / URL)** | Search with the selected engine or open a URL; supports keyboard shortcut chips (e.g. `https://`, `.com`). Page-load progress follows the address-bar / compact-pill border instead of a full-width bar. |
| **App Tracking Transparency** | On first launch (while authorization is still undecided), shows the system ATT prompt so the user can allow or deny use of the advertising identifier. |
| **History suggestions** | Address-bar suggestions from recent visits (deduped by site for autocomplete). |
| **Bookmarks** | Save and open bookmarks (isolated per Space). |
| **History** | Browsing history (isolated per Space). The History page also has a Playback tab listing videos and songs played in the built-in player, newest first. |
| **Default browser** | iOS app (`com.goodcraft.browser`) includes `com.apple.developer.web-browser`. Info.plist registers `http`/`https` (plus `xbrowser`) and opens those links in a tab. Settings stays available. The menu, home banner, and dismissible prompt are hidden when the app is already the default browser (iOS 18.2+). The prompt opens iPhone Default Apps (iOS 18.3+) or this app’s Settings. Not offered on the Mac build. Custom wallpaper uses the privacy-preserving Photos picker (no `NSPhotoLibraryUsageDescription`); screenshots only use Add-only photo access. |
| **Search engines** | Privacy-friendly (DuckDuckGo) and General groups. One-time picker does not change an existing engine until Continue. |
| **HTTPS First** | Prefer HTTPS navigation by default; no automatic HTTP fallback. |
| **Site camera & microphone** | Websites can request camera/microphone (e.g. Facebook Take Photo); the system permission prompt is shown. |
| **My songs** | Save a video or song from the playlist page with the heart on its row (isolated per Space). **Saving requires Premium.** The list uses the same song rows as the player. Each row’s menu can edit the title, cover, and artist, move the song to the top or bottom, or delete it. Those edits replace the title, artist, and cover on the playback page. The menu button before Downloads opens My songs and Play history. Deleting a Space asks for confirmation when that Space still has saved songs. Play history is the same newest-first list as the History page’s Playback tab. |
| **Downloads** | App-wide shared download list (not per Space); unavailable in Private Browsing. Open from the page tools menu (Downloads shortcut) or the app menu. |
| **Home ↔ page Back restore** | After leaving a webpage via Home (or Back-to-Home), Back on the home screen can return to that page tab. |
| **Back history menu** | Long-press the toolbar Back button to open a popup above the address bar listing pages you can go back to; tap a row to jump there. |
| **Open links in other apps** | A tapped link that uses another app’s address (or Phone, Mail, Messages, or the App Store) stays on the current page and opens that app. If no app can handle it, the page stays put. Automatic deeplinks from ads and embedded frames are ignored. |

### 1.4 Premium (current membership)

| Feature | Description |
| --- | --- |
| **Unlimited Spaces** | Remove the free 3-Space limit. |
| **Space Lock** | Per-Space PIN/pattern protection (see above). |
| **My songs** | Saving a playlist song with the heart (see above). Opening the list does not require Premium. |
| **Paywall / trial** | Premium paywall with Yearly / Monthly subscriptions (optional free trial) and Lifetime one-time purchase (`xbrowser.lifetime`); restore purchases; optional cold-start present. |
| **Debug VIP switch** | Debug builds only. A switch at the bottom of Settings forces Premium on without an App Store purchase. |

---

## 2. Non-core features

Valuable for acquisition, retention, or polish. Listed in full so media, ads, Web Editor, and tools are not collapsed into vague buckets.

### 2.1 Ads & tracker blocking / ad-free product

| Feature | Description |
| --- | --- |
| **Ad-free product chrome** | X Browser does not monetize with in-app ads (no AdMob-style banners / interstitials / app-open ads in the app UI) on Free or Premium. Optional Premium is App Store subscription or Lifetime one-time purchase. Website marketing leads with this alongside web blocking. |
| **Block Ads & Trackers** | Blocks ad/tracker network requests and hides common on-page ad banners. Cosmetic rules avoid known video-player shells; Meta pages keep first-party scripts. Best-effort — some sites may still need per-page allow. Toggle in Settings; address-bar shield reflects protection. Paired on the site with “no in-app ads” as the dual ad-free story. |
| **Filter Facebook Sponsored** | Settings → Privacy & Security toggle (default on). Best-effort hide of Facebook feed Sponsored / 「赞助内容」 posts (handles scrambled letter spans, SVG labels, and ads/about links). Collapses post cards only — does not hide the feed shell. Fragile if Facebook changes markup. |
| **Facebook mobile video layout** | Forces a mobile viewport and expands tiny Reels/watch/overlay video stages in WKWebView (including in-feed video viewers). |
| **Accurate Block Count** | Optional shield badge that counts blocks via a heavier page scan (uses more CPU). |
| **Filter updates** | Downloadable/updatable filter packs so blocking can recover after site changes. |
| **Per-page ad block toggle** | Turn ad blocking on/off for the current page from the page menu without changing the global setting. |

### 2.2 YouTube & video-site hooks

| Feature | Description |
| --- | --- |
| **Hide Shorts (Focus Mode)** | Hides YouTube Shorts shelves and redirects Shorts links to reduce distraction. |
| **Play YouTube in Built-in Player** | Experimental: on a YouTube page, tapping a song, video, or album link resolves the stream first. A spinner appears on the page as soon as that tap starts resolving. Scrolling past one does not start playback. A successful tap opens the playback page and starts playback there; minimizing that page returns to the floating player. The watch page stays closed. A successful album tap does not open the album page. The playlist lists only that album's songs. When the link has no video, playback starts at the first song. If that resolve fails, the watch page opens. Tapping PiP on an already-open watch/Shorts video still uses the built-in player, then system PiP if the stream is missing. Online only, no download. Play, pause, seek, and position stay in sync with the system Now Playing controls, which show the current song title and cover. A headphone double-press plays the next song; a triple-press plays the previous song. Playback does not start PiP by itself. |
| **Play X Videos in Built-in Player** | Experimental: when the user taps PiP on an X/Twitter video, play the on-screen clip in the built-in AV player only from a source that contains both audio and video — online only, no download. Play, pause, seek, and position stay in sync with the system Now Playing controls. Video-only or audio-only streams use system PiP. Playback does not start PiP by itself. |
| **Facebook Reels built-in player** | On a Facebook Reel, PiP plays in the built-in floating player when that reel has one file containing both audio and video, and saves that file to Watch Later. Otherwise it uses system PiP. |
| **Fewer YouTube Video Ads** | Experimental, best-effort reduction of YouTube in-player ads (pre-roll / mid-roll style payloads). May stop working when YouTube changes; remote kill-switch / script updates supported. |
| **YouTube video ad auto-skip** | When a skippable ad UI appears, automatically taps the skip control (alongside payload filtering). Part of the YouTube Ad Shield behavior. |
| **YouTube dark appearance** | Applies a dark look when browsing YouTube. |
| **YouTube filter degraded notice** | Toast/notice path when anti-adblock / locked player behavior is detected so the user knows filtering degraded. |

### 2.3 Built-in video player (custom PiP / AV player)

Native player used for supported streams (alongside system PiP where applicable).

| Feature | Description |
| --- | --- |
| **Picture in Picture (system)** | System/WK Picture in Picture for supported web video when enabled in Settings. |
| **Custom floating player** | In-app floating AV player window over the browser (drag, resize/window sizes, dock to screen edge). Remembers last float position and small/large size for the next playback. The first time it appears, an animation shows that swiping left hides it on the left edge and swiping right hides it on the right edge. Shuffle, repeat, and playback speed match the playlist page; shuffle and repeat-all start on. Headphone double-press plays the next song; triple-press plays the previous song. The heart on the right edge of the overlay, vertically centered, adds the current song to My songs and requires Premium. Leaving the app keeps playback going and does not open Picture in Picture. |
| **Playlist player** | The floating player's top-right control opens a built-in playback page: video on top, shuffle / previous / play / next / repeat, and the playlist from the current page. Album playback lists only that album's songs. Choosing a track keeps playback in the built-in player. Tapping the video shows a control overlay: speed, sleep timer beside speed, full screen, back 10 seconds, previous, play, next, forward 30 seconds, and a scrubber. The minimize button on the video stays visible. The next song is resolved after 10 seconds, and again in the final 30 seconds if that result is expired or about to expire. The current song title uses the current Space theme color. The heart beside the playing song’s title, and the heart on a song row, adds that song to My songs and requires Premium. Shuffle, repeat, and playback speed stay in sync with the floating player and start with shuffle and repeat-all on. |
| **Floating play / pause** | Play or pause from the floating chrome. |
| **Skip back / forward 10s** | Rewind or forward about 10 seconds from floating or fullscreen chrome. |
| **Playback speed** | Speed menu (e.g. 0.5x–3x, including 0.75 / 1.25 / 1.5) on floating and fullscreen players. |
| **Progress scrubbing** | Seek via progress bar / gestures on the floating player. |
| **Volume gesture (floating)** | Adjust volume from the floating player chrome. |
| **Expand to fullscreen player** | Bottom-right control on the floating player opens the shared AVPlayer in an in-app fullscreen player. |
| **Fullscreen controls** | Fullscreen overlay: close, play/pause, ±10s, speed, scrubber, elapsed/remaining time. |
| **Hide Toolbar (chrome bubble)** | Manually hide address bar + toolbar for H5 games / fixed pages (circle-dot address-bar icon or page menu); restores via a draggable AssistiveTouch-style floating circle. |
| **Fullscreen brightness / volume gestures** | Vertical drag on left/right regions to adjust brightness (where supported) or system volume. |
| **Fullscreen controls lock** | Side lock button to block accidental taps; only unlock remains available until unlocked. |
| **Sleep Timer** | Pause playback automatically after 10 / 15 / 30 / 45 / 60 minutes or a custom duration. On the playback page it sits beside speed; the fullscreen player still has it. |
| **Sticky Picture in Picture** | Prefer keeping PiP / advancing to the next video when sticky mode is on (including background handoff helpers). |
| **Background Audio** | Keep supported video/audio playing after leaving the app (Settings toggle; works with media keep-alive paths). |
| **Manual PiP from toolbar** | Start PiP from the bottom toolbar. When the viewport has one video, that video is the one that enters PiP. |
| **PiP button** | Draggable PiP chip shown only when the page has one primary non-ad player. Thumbnails, previews, hidden videos, and ads do not count. Tap it to PiP the single video in the viewport; videos do not enter PiP on their own. When that tap plays in the built-in floating player, the video is saved to Watch Later. |

### 2.4 Web Editor

| Feature | Description |
| --- | --- |
| **Web Editor mode** | Enter pick mode from the rich menu (“Web Editor”) to customize the current page. Address bar and toolbar hide; the Web Editor bar floats and can be dragged freely. |
| **This site / This page scope** | Choose whether new hide/edit rules apply to the whole site or only the current page URL. |
| **Rule lifetime** | On the Web Editor bar, choose how long new hide and edit rules stay in effect: 1, 6, 12, or 24 hours, 3 or 7 days, or until removed. The choice is remembered. When the time is up the rule is deleted automatically, including while that page is still open. |
| **Element pick & highlight** | Tap page elements to select the smallest practical text/control under the finger (not always the whole row). Native button/link actions are blocked while picking so Edit/Delete can run safely. |
| **Delete (hide element)** | Hide the selected element and save a persistent hide rule (session-only in Private). |
| **Edit text** | Change the selected element’s visible text; saves a persistent edit rule (session-only in Private) and reapplies on later loads. |
| **Reset** | Clear Web Editor rules that apply to the current page/site context and reload so the page returns to its original state. |
| **Rules list** | Open saved Web Editor rules (from the Web Editor title or Settings); preview hide rules when a snapshot exists. |
| **Single / batch / clear rules** | Swipe-delete one rule, multi-select delete, or clear all rules. |
| **Reapply on load** | Hide CSS and text edits are reapplied when matching pages load (with short retries for late-rendered DOM). A saved rule that would hide the page shell, such as a stale Facebook selector blanking the feed, is skipped, and a prompt offers to remove it. |

### 2.5 Libraries & productivity

| Feature | Description |
| --- | --- |
| **Reading List** | Save pages for later; supports offline-oriented saving (isolated per Space). |
| **Watch Later** | Save videos/pages to watch later (isolated per Space), with offline-oriented options where applicable. Tapping PiP, when playback uses the built-in floating player, also saves that video into Watch Later for the current Space. Empty list shows an intro and how-to (menu → Add to Watch Later; Background Audio tip). |
| **Reader Mode** | Simplified reading view for articles. |
| **Find on Page** | Search text within the current page. |
| **Translate** | Open translation for the current page (e.g. via Google Translate flow). |
| **Text size** | Adjust page text size. |
| **User Agent** | Override browser user agent for the tab/site when needed. |
| **Screenshot** | Capture the current page viewport and open the built-in editor (crop shapes, annotate, save). |
| **Long screenshot** | Capture a tall screenshot of page content (scroll + stitch beyond the viewport), then edit/save. |
| **Save as PDF** | Export the page as a PDF. |
| **Passwords** | Saved passwords vault (isolated per Space), with unlock gating. |

### 2.6 Privacy utilities (beyond Spaces)

| Feature | Description |
| --- | --- |
| **Privacy Report** | Shield sheet for the current page: protection on/off, measured block count when Accurate Block Count is on, Blocking settings, Erase, and clear-this-site. Best-effort; does not hide IP. |
| **Erase browsing data** | One-tap erase for This Space (default) or All Spaces, from the tab switcher (🔥), page menu Clear (🔥), Privacy report, and Settings. A full-page burn plays for about 1.5s, then the cleared page opens. Optional bookmarks and shared Downloads. Private mode closes private tabs. Does not erase App Lock or Space Lock. |
| **Clear data for this site** | Page menu and Privacy report clear one site’s cookies and site data in the current Space only. |
| **Per-site blocking exception** | Allow or block ads and trackers for the current site without changing the global switch. Reversible. Report a broken site opens mail to support. |
| **What we collect** | Settings page and xxxxxbrowser.cc/privacy-data/ describe on-device data and optional Firebase crash/analytics (**off by default**). No in-app ad monetization; we don’t sell browsing history. ATT may still appear when the OS asks about the advertising identifier. |
| **Filter list recovery** | Settings shows Up to date or Last updated, with Update now. |
| **Global Privacy Control** | Sends Sec-GPC and `navigator.globalPrivacyControl` so sites can treat the visit as opted out of sale or sharing. On by default; toggle in Settings. |
| **Dangerous site warning** | Blocks lookalike / phishing-style hosts on main-frame and popup loads. Go Back is recommended; Continue is explicit. |
| **Recommended for privacy** | Settings checklist for private-friendly toggles. Clear Option stays off by default so Spaces keep logins. |
| **Location privacy** | When sites ask for location: deny, use current, or spoof a virtual/custom city (GPS-like APIs only—not network IP). Global and per-Space. |
| **Block Images** | Browse without loading images. |
| **Aggressive image block** | Also scrub images inside iframes (heavier). |
| **Clear Option** | Auto-clear when leaving the app. Cache, cookies, history, local storage, and Close All Tabs on Exit are **off by default** so multi-account Spaces stay signed in; each can be turned on. |
| **Close All Tabs on Exit** | On by default. Leaving the app resets to one fresh New Tab. |
| **Tab preview images** | Thumbnails in the tab switcher, on by default. Toggle in Privacy & Security → Data, under Aggressive Image Block. |
| **Active Background Tabs limit** | Cap how many recently used tabs keep a live WebView in memory (LRU unload of the rest). |
| **Clear browsing data** | Manual clear flows for stored browsing data. |
| **Privacy Explained** | In-app privacy positioning and isolation explanation. |

### 2.7 Appearance & onboarding

| Feature | Description |
| --- | --- |
| **Themes** | Theme packs (e.g. Default, Minimal, Cute, Steady, Feminine). |
| **Home wallpaper** | Space home / New Tab wallpapers: Default, Deep Blue, Forest & Midnight photos, plus Custom photo via the system PHPicker (no full Photo Library permission). Display modes Fit / Tile / Stretch / Fill, with adjustable dark overlay mask for readability. |
| **Background gallery** | Menu shortcut into Appearance → Wallpaper. |
| **Onboarding (Feature Highlights)** | First-run Highlights lead with private-by-default protections, then Spaces, locks, and background playback. Split View Wow waits until the first toolbar page-menu tap. No auto VIP paywall on the install calendar day; home crown remains available for non-Premium users. |
| **Tips** | Lightweight UX tips (address-bar tab swipe; post-onboarding ads shield and Background Audio toasts for new users). |
| **App Store rating prompt** | After a calm Spaces “aha” (e.g. switching Spaces or finishing Split View), not on install day: system `requestReview` with cooldown. Apple may suppress the dialog. |
| **Product analytics (feature use)** | Firebase events for core journeys: Spaces create/switch (with space count), Split View, Privacy report, menu tools (`feature_use`), locks; gated by diagnostics toggle. |
| **What's New / about copy** | In-app feature summary strings for releases and settings. |
| **Settings (hub IA)** | Root Settings uses a Brave-style layout: Premium VIP card, then Features / General / Display / Spaces / Support / About. The X Browser row shows the marketing version, such as 1.1.0, without the build number. Detail toggles live on secondary pages. Open from the toolbar menu, tab switcher, or the page menu Settings shortcut (before Clear). |
| **Language** | In-app UI language under Settings → Display → Language. Supports System, English, 简体中文, 繁體中文, Español, Português (Brazil), العربية (RTL), Français, 한국어, 日本語, and Русский. Changing language refreshes the interface immediately. |

---

## 3. Quick reference

| Tier | Role in product/marketing |
| --- | --- |
| **Core — Private + Spaces** | Dual primary: blocked-by-default browsing and isolated accounts |
| **Core — Essential browsing** | Table stakes so X Browser feels like a real browser |
| **Non-core — Ads / YouTube / Player / Web Editor** | Strong hooks and retention; list explicitly in store & content |
| **Non-core — Libraries & tools** | Completeness and power-user depth |
| **Non-core — Appearance** | Personalization; low differentiation |

---

## 4. Notes for future Premium expansion

Today **unlimited Spaces**, **Space Lock**, and **saving songs to My songs** are Premium-gated.  
Candidates often discussed for membership later: deeper locks, Web Editor sync/limits, video/player Pro, richer privacy packs.  
Keep a clear **free “aha” path** (enough Spaces + dual-login demo) so marketing stays honest.

---

## 5. Compliance wording (hooks)

When describing YouTube ad reduction / auto-skip / built-in player publicly:

- Prefer: *Fewer YouTube interruptions*, *best-effort*, *experimental*, *online playback only (no download)*.
- Avoid: *ad-free YouTube*, *guaranteed no ads*, *blocks all video ads*, *download YouTube videos*.

When describing the product as ad-free:

- Prefer: *no in-app ads on Free or Premium*, *we don’t sell your browsing data*, *analytics off by default*, *ads and trackers blocked on the web (best-effort)*, *accounts never mix*, *HTTPS First*, *not a VPN*.
- Keep clear: Free is already ad-free in the product chrome; Premium unlocks unlimited Spaces, Space Lock, and saving songs to My songs; website blocking is best-effort; Spaces do not change your IP; YouTube video ads may still appear; optional diagnostics are opt-in, not advertising.

---

*Generated from the X Browser / MMBrowser iOS product surface. UI strings in the app remain English.*
