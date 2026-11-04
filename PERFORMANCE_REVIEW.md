# J-Cloud Flutter app — performance, speed & smoothness review

**Date:** 2026-11-03
**Scope:** `my_cloud_app/lib/` — 57 Dart files, ~23,500 lines (screens, services, widgets, theme).
**Method:** full static review of the app's startup path, networking layer, list/scroll
implementation, image handling, animation code and lifecycle timers.
`flutter analyze lib` → **No issues found**.

**Limitation:** this is a code review, not a device profile. Frame timings below are *predicted*
from code paths, not measured on a phone. Phase 0 of the plan closes that gap.

---

## 1. Executive summary

The app is structurally sound: lists are lazy, transfer progress is coalesced, logging is
debug-only, and there is no blur/`saveLayer`/heavy-opacity work anywhere. The slow, janky parts
come from three places:

1. **Every single HTTP request opens a new connection** — including a full TLS handshake to the
   laptop. The app makes 6–8 requests at startup and 3–4 per screen refresh, all serialised at the
   TLS layer because none of them share a socket.
2. **Startup is a long serial chain** of unrelated work (Firebase, push registration, subscription
   fetch, saved-address health check with a 10 s timeout, a 40-host LAN sweep, then a second
   subscription fetch and a redundant session check) before the user can touch anything.
3. **Screens have no offline short-circuit**, so when the laptop is off the Home/Files cards sit on
   skeletons for 10–15 s instead of showing an offline state immediately. 19 of the 38 request sites
   in `api_service.dart` have **no timeout at all** — including login, signup and file listing — so
   in the worst case they hang until the OS connect timeout.

Fixing 1 + 2 + 3 changes the app from "spinner for seconds" to "instant, then fills in".

| # | Finding | Where | User impact | Effort | Risk |
|---|---------|-------|-------------|--------|------|
| F1 | No HTTP connection reuse (38 one-shot request sites + 6 ad-hoc clients) | `api_service.dart`, `online_service.dart` | High — every tap pays TCP+TLS | M | Low |
| F2 | Missing request timeouts (19 of 38 sites) | `api_service.dart` | High — indefinite spinners | S | Low |
| F3 | Serial startup chain + duplicate subscription call + 10 s health timeout | `main.dart`, `connection_screen.dart`, `api_service.dart:694` | High — seconds before first screen | M | Medium |
| F4 | All 4 tabs build and fetch at launch | `root_shell.dart:47,201` | High — 7–8 competing requests | S | Low |
| F5 | No offline short-circuit; 10–15 s skeletons when laptop is off | `home_tab.dart:38`, `allowed_folder_browser.dart:29` | High — feels broken offline | S | Low |
| F6 | Full-resolution image decode, no `cacheWidth` | `file_viewer_screen.dart:461` | Medium — jank/OOM on photos | S | Low |
| F7 | Sort/filter on every build + auto-load 2,000 entries on first keystroke | `file_browser_screen.dart:189,234,599,951` | Medium — typing latency, request burst | S | Low |
| F8 | 45 s "verify" runs the full multi-second resolve | `connectivity_service.dart:48,334` | Medium — battery/CPU burst when laptop sleeps | S | Medium |
| F9 | Animation/perceived-motion polish (image spinner flicker, hard tab switch, pop-in content) | viewer, root shell, home | Low–Medium — "feels" less smooth | S | Low |

S = under 2 h, M = half a day.

**Findings are not phases.** The table above lists **9 actionable findings (F1–F9)** plus one item
(F10) that needs no work. They are delivered in **4 implementation phases** (plus Phase 0
measurement). Mapping:

| Implementation phase | Findings it fixes |
|---|---|
| Phase 0 — baseline measurement | none (measure first) |
| Phase 1 — networking foundation | F1 (connection reuse), F2 (missing timeouts) |
| Phase 2 — startup & offline | F3 (serial startup), F4 (all tabs build at once), F5 (no offline short-circuit) |
| Phase 3 — rendering & memory | F6 (image decode), F7 (file browser sort/auto-load), F8 (45 s full resolve), F9 (animation polish) |
| Phase 4 — optional, separate review | none of F1–F9; adds laptop thumbnails (backend change) |
| Not scheduled | F10 (minor items) |


---

## 2. What is already good (do not regress)

- `AppLog` is debug-only and tree-shaken in release (`utils/app_log.dart`). No release-time string work.
- Transfer progress is coalesced to **120 ms** and bypassed only for lifecycle changes
  (`transfer_manager.dart:70–111`).
- File browser uses `SliverList.separated` / `SliverGrid` with builder delegates and server paging
  (`file_browser_screen.dart:960–1060`). Only visible rows build.
- No `BackdropFilter`, `ImageFilter.blur`, `ShaderMask`, `ColorFilter` or `Opacity` widgets. Shadows
  are static theme tokens (`theme/app_tokens.dart:42–63`).
- The file-options dialog honours reduce-motion (`MediaQuery.disableAnimations`) and uses a 350 ms
  transition (`file_browser_screen.dart:456`).
- Tab state is preserved with `IndexedStack` (the cost is in *when* it builds — F4 — not in the choice).
- Video controls only rebuild a small subtree (`file_viewer_screen.dart:512–590`), not the player.

---

## 3. Findings in detail

### F1 — No HTTP connection reuse (biggest single latency win)

`ApiService` uses the `http` package's top-level helpers:

```dart
final res = await http.get(Uri.parse(...), headers: _authHeaders());
```

Top-level `http.get/post/delete` **construct and close an `http.Client` per call**. There are
**38** such call sites in `api_service.dart` alone, plus 6 hand-created `http.Client()` instances
(`api_service.dart:2650, 2956, 3208, 4486`, `online_service.dart:157`,
`push_notification_service.dart:110`). Even the ones that are closed correctly
(`online_service.dart:166`) reuse nothing.

Why it matters more here than in a normal app: on Wi-Fi the laptop is reached over
`https://<ip>:8443` with a self-signed certificate and a custom `connectionFactory`
(`laptop_trust.dart:141–173, 220–234`). Every request performs:

1. a new `HttpClient`,
2. a new TCP connect,
3. a **full TLS handshake**,
4. SHA-256 of the certificate DER for pin comparison (`laptop_trust.dart:123–129`),
5. socket close.

Typical mobile Wi-Fi handshake cost is tens of ms and can spike to hundreds on a busy router; the
online backend over cellular is 150–400 ms per new connection. The startup path alone fires ~8
requests, and each Home refresh fires 3. None of them can share a socket, and TLS session
resumption never applies because each client starts cold.

**Fix:** one long-lived `http.Client` per authority (or a single app-wide client, since the pinned
`connectionFactory` already routes by port), used by every request, closed on app teardown. Add a
default timeout in a thin wrapper instead of repeating `.timeout(...)` at 24 different places.

**Expected effect (estimate):** 30–60 % lower latency for screens that make 2+ requests, a large
reduction in sockets, and noticeably faster pull-to-refresh.

**Research:** the `http` package documentation explicitly recommends this:
> "If you're making multiple requests to the same server, you can keep open a persistent connection
> by using a Client rather than making one-off requests." — <https://pub.dev/packages/http>

**Risk:** low. Mechanical change; the only behavioural difference is that a connection can be
reused, which the server already supports (HTTP/1.1 keep-alive). Must keep `close()` on the
pairing/recording clients so verification sockets are not pooled with wrong pin semantics.

> Note: `LaptopTrust` already pins correctly per connection (`laptop_trust.dart:123–129`), and
> `HttpOverrides.global` is installed once in `main.dart:33`. Neither needs to change; only *who
> owns the client* changes.

---

### F2 — Missing timeouts (indefinite spinners)

`.timeout(...)` appears 24 times in `api_service.dart`, but **19 of its 38 request sites have none**
(verified by scanning each statement). The list includes the critical paths:

- **login** — `api_service.dart:1338`
- **phone session refresh** — `api_service.dart:1914`
- **signup** — `api_service.dart:2087`
- **file listing** (`/api/v1/files`) — `api_service.dart:2316`
- **system info / Home dashboard** — `api_service.dart:3237`
- create folder — `api_service.dart:3048`
- rename — `api_service.dart:4602`
- `hasValidLocalSession()` — `api_service.dart:519`
- `fetchStorageResult()` — `api_service.dart:3092`
- `fetchAllowedFoldersResult()` — `api_service.dart:3707`
- `_checkLaptop` has a 2 s timeout, but `_checkHealth` (the local/remote health probe) uses **10 s**
  (`api_service.dart:917`)

`OnlineService` is not affected: it routes every request through one `_send()` that applies
`_typedTimeout` once (`online_service.dart:157–166`). That is the pattern `ApiService` should adopt.

With no timeout, a dead address (laptop off, stale IP, DNS blackhole) blocks until the platform's
TCP connect timeout — often 30–120 s — while the UI shows a skeleton. This is the difference between
"slow" and "frozen" on a bad network.

**Fix:** default timeout in the shared client wrapper (e.g. 15 s for JSON, 3 s for health probes,
30–45 s for uploads/preview streaming). Explicit per-call overrides where the transfer work is
genuinely long. `OnlineService` already does exactly this — reuse the idea.

**Expected effect:** no screen can hang indefinitely; failure states appear in bounded time.

---

### F3 — Startup is serial, with duplicate work

Current chain, in order:

`main.dart:108 _initializeServices`
1. `ApiService.init()` — `SharedPreferences` + 3 sequential secure-storage reads
   (`api_service.dart:349–440`).
2. `NotificationService.start()` — creates Android channels, then
   `Firebase.initializeApp().timeout(10 s)` (`notification_service.dart:101`).
3. `PushNotificationService.start()` — `FirebaseMessaging` listeners, `_registration()`,
   `_stillCurrent()` (prefs + secure storage), `setAutoInitEnabled`, `getToken()` (network), and
   possibly `enroll()` (network) (`push_notification_service.dart:234–269`). Caller allows 10 s.
4. `ConnectivityService.start()`.

Only then does `SplashScreen` navigate to `ConnectionScreen` (`main.dart:170–186`), which starts the
next serial chain:

5. `fetchSubscriptionStatus()` — HTTPS to the online backend (`connection_screen.dart:47`).
6. `resolveActiveUrl()` (`api_service.dart:694`):
   - `_checkHealth(savedLocal)` — **10 s timeout** (`:917`);
   - `discoverLaptop()` — 40 hosts (`.200`–`.239`) in 2 **sequential** batches, 2 s timeout each
     (`:545–640`), i.e. up to ~4 s plus connect overhead;
   - **`fetchSubscriptionStatus()` again** (`:783`) — the value fetched in step 5 is seconds old;
   - remote lookup + remote health check.
7. `hasValidLocalSession()` — another HTTPS request to `/api/v1/system/info` (`:513`).

Worst realistic case (laptop off, phone on Wi-Fi, no remote): ~10 s health + ~4 s LAN sweep +
online round-trips + duplicate subscription call + remote attempt before `RootShell` appears. On a
healthy LAN the chain is still ~0.6–1.5 s of avoidable serialisation, after which Home issues three
more requests and all four tabs initialise (F4).

**Fix (all low-risk individually):**
- Cache subscription status with a short TTL (30–60 s) and let the resolver reuse the value just
  fetched; only refetch when stale or when a request returns a plan-limit response.
- Use a **2–3 s timeout** for health probes during startup. "Unreachable" is the same answer, 4× faster.
- Race the saved-local check and remote lookup instead of strict local → LAN → remote, or at least
  skip the LAN sweep when the phone is not on Wi-Fi / the saved subnet differs.
- Drop `hasValidLocalSession()` from the startup path when the health probe already succeeded — a
  200 from `/api/v1/health` proves the laptop is reachable; pairing is proven by the first 401 (which
  already triggers the pairing prompt).
- Move notification/Firebase/push registration **after** the first navigation
  (`unawaited(...)` in `main.dart`), since `NotificationService` already tolerates failure and the
  UI has local notification state.
- Parallelise the three secure-storage reads in `ApiService.init()`.

**Expected effect (estimate):** first interactive screen in well under a second on a healthy LAN;
the laptop-off case drops from ~15 s of spinner to ~3 s. This is the biggest *perceived* win.

**Risk:** medium — the resolver has careful offline/premium semantics and a test suite. Changes must
preserve "online outage ≠ signed out" (D07a) and the relay fallback.

---

### F4 — All four tabs build and fetch on the first frame

`root_shell.dart:47–61` constructs `HomeTab`, `AllowedFolderBrowser`, `TransfersScreen`,
`SettingsTab`; `IndexedStack` (`:201`) builds **all** of them immediately, plus
`restoreCloudSaves()` in `initState`.

Network calls started by those `initState`s:

| Tab | Calls |
|-----|-------|
| Home | `fetchStorage`, `fetchRecentFiles`, `fetchSystemInfoResult` (`home_tab.dart:38–41`) |
| Files | `fetchAllowedFoldersResult` (`allowed_folder_browser.dart:29`) |
| Settings | profile, reactivation state, download location (`settings_tab.dart:51–56`) |
| Transfers | cloud-save restore (`root_shell.dart:57`) |

That is **6–8 simultaneous requests**, each with its own TLS handshake (F1), competing with the
first frame the user is looking at. Since the user starts on Home, five of them are invisible work.

**Fix:** lazy `IndexedStack` — build a tab on first selection and keep it alive afterwards (a small
`_built` set + placeholder), or defer non-Home tabs with `addPostFrameCallback`. Keep the state
preservation the app already relies on.

**Expected effect (estimate):** Home paints ~100–300 ms sooner and the network burst is cut by
more than half.

**Risk:** low. One behavioural detail: a tab that has never been opened will fetch on first open
instead of having data ready — that is already how `refresh()` on tab tap behaves for Files.

---

### F5 — No offline short-circuit; skeletons instead of an offline state

`HomeTab.initState` unconditionally fires three laptop requests. `AllowedFolderBrowser.initState`
fires one. When `ApiService.connectionMode == 'offline'` all of them go to a stale/unreachable
address and wait for TCP failure or the 10–15 s timeout. During that window the Home dashboard shows
shimmer skeletons (`home_tab.dart:554–570`), which reads as "loading forever", not "laptop is off".

**Fix:** before firing, check `ApiService.isConnected`; if offline, show the existing offline
presentation (Home already has a status pill and RootShell has the unreachable banner) and register
a one-shot listener on the connection state to refresh when `resolveActiveUrl` succeeds. Combine
with F2's short timeouts so the offline detection itself is fast.

**Expected effect:** instant, honest offline UI; automatic recovery without pull-to-refresh.

**Risk:** low; must avoid double-fetch when the connection is changing while the screen opens.

---

### F6 — Full-resolution image decode

`file_viewer_screen.dart:461` renders previews with:

```dart
Image.network(
  ApiService.previewUrl(widget.file.path),
  headers: ApiService.previewHeaders,
  fit: BoxFit.contain,
  ...
)
```

No `cacheWidth`/`cacheHeight`, inside an `InteractiveViewer` that allows 5× zoom. A 12 MP phone
photo decodes to roughly 48 MB as RGBA. Flutter's global `ImageCache` is an LRU of **1,000 images or
100 MB** (<https://api.flutter.dev/flutter/painting/ImageCache-class.html>), so two or three photos
evict everything else and can push a mid-range phone into GC churn or an OOM kill. Decoding also
happens each time the entry is evicted and revisited.

**Fix:** pass `cacheWidth` (and/or `cacheHeight`) sized to the viewport × devicePixelRatio, capped
at ~2048 px; keep the full-resolution path only for deliberate zoom if needed. Also set
`filterQuality: FilterQuality.medium`.

**Research:** the `Image.network` API states `cacheWidth`/`cacheHeight` "are primarily intended to
reduce the memory usage of ImageCache."
— <https://api.flutter.dev/flutter/widgets/Image/Image.network.html>

**Expected effect:** ~4–16× lower decoded memory per photo and no full-frame decode on open.

---

### F7 — File browser: sort on every build, auto-load on first keystroke

- `controlled = _applyControls(items)` runs inside `build()` (`file_browser_screen.dart:951`). It
  copies, filters and sorts the whole list on every `setState` — including each character typed in
  the search field (`:599`).
- The first non-empty keystroke makes `_needsAllPages` true and starts `_loadAllRemaining()`, which
  pages **serially, 100 items at a time, up to 2,000 items** (`:189–216`). On a folder with thousands
  of entries that is up to 20 network round-trips (each currently a new TLS connection, F1) started
  while the user is still typing.

**Fix:** memoise the derived list keyed by `(_loaded, query, sort)`; debounce the search field by
~250 ms before triggering loads; consider lowering `_maxAutoLoad` or loading pages concurrently
after the debounce. Keep the deterministic folder-first sort.

**Expected effect:** search keystrokes stay at 16 ms even in huge folders; no request storm.

---

### F8 — The 45 s "connected" verifier does a full resolve

`connectivity_service.dart` is well designed: backoff retry only while offline, paused while
backgrounded, resume/network-change hooks. But while **connected** it calls the full
`recheck() → ApiService.resolveActiveUrl()` every 45 s (`:48, 330–340`). That is a 10 s-timeout
health check, and if the laptop went to sleep it is followed by a 4 s LAN sweep, a subscription
fetch (online) and a remote attempt — every 45 s, in the background, while the app is open.

**Fix:** make the periodic verifier a cheap single health GET against the current base URL with a
2–3 s timeout. Escalate to full `resolveActiveUrl()` only on failure, or after N consecutive
failures. Network-change/resume keep the full resolve.

**Expected effect:** removes periodic 10 s+ network bursts and the battery/data cost they carry;
address-change detection is preserved.

**Risk:** medium — this is the recovery mechanism for DHCP changes and laptop sleep; needs the
"escalate after failure" path tested.

---

### F9 — Animation & perceived smoothness (small but visible)

No pathological animations exist. The remaining polish items:

1. **Image loading flicker.** `loadingBuilder` returns a live `CircularProgressIndicator` for every
   loading event (`file_viewer_screen.dart:466–472`). On a fast LAN the image can arrive in 2–3
   chunks, so the spinner flashes on/off. Use a static placeholder that fades out via
   `frameBuilder`/`AnimatedSwitcher` (150–200 ms), or show the spinner only after ~150 ms.
2. **Hard tab switch.** `IndexedStack` swaps instantly; Material 3 `NavigationBar` or a 150–200 ms
   fade over the stack makes the transition feel intentional. Must not rebuild the tabs (wrap each
   child in a `FadeTransition` driven by a controller, or animate only the incoming tab's opacity).
3. **Content pops in.** Home swaps skeletons for content with no transition
   (`home_tab.dart:554`). An `AnimatedSwitcher` with a 150 ms fade removes the "jump".
4. **Splash logo** uses `filterQuality: FilterQuality.high` for a small asset
   (`splash_screen.dart:115`); `medium` is indistinguishable and cheaper on low-end GPUs.
5. Video controls and scrubber are fine; no action needed.

**Research:** performance best practices recommend keeping `build()` cheap, localising `setState`,
using lazy builders, and avoiding `Opacity`/clipping in animations; the rendering page also notes
that debug-mode jank is not indicative and profiling must be done in profile mode
(<https://docs.flutter.dev/perf/best-practices>,
<https://docs.flutter.dev/perf/rendering-performance>).

---

### F10 — Minor / not worth a dedicated change

- `_refreshData()` calls `setState` from `initState` (`home_tab.dart:31–42`) — legal, redundant.
- Five `FutureBuilder`s listen to the same `_sysInfoFuture` (`home_tab.dart:285,303,335,408,554`);
  they coalesce into one frame, so this is style, not cost.
- Home's recent list uses `ListView.separated(shrinkWrap: true)` inside a `SingleChildScrollView`
  (`home_tab.dart:601`). It builds all 5 rows; a `Column` would be simpler but saves microseconds.
- `_getGreeting()`/`toUpperCase()` per build are negligible.
- JSON parsing of a 100-item file page is small; moving `jsonDecode` to an isolate would add latency
  and complexity for no measurable gain. **Not recommended.**

---

## 4. Research summary — what the guidance says to do

| Recommendation | Why it applies here | Source |
|---|---|---|
| Keep a persistent `http.Client` for repeated requests to one server | 36 one-shot calls, 6–8 per startup | <https://pub.dev/packages/http> |
| Set explicit timeouts on every network request | 12+ request sites have none; health probe is 10 s | Dart `HttpClient`/`.timeout` docs; observed in code |
| Keep `build()` cheap, localise `setState`, use lazy builders | file-browser sort in build; sort/filter on keystroke | <https://docs.flutter.dev/perf/best-practices> |
| Profile in **profile mode** before judging animation | debug builds mislead; current review is static | <https://docs.flutter.dev/perf/rendering-performance> |
| Decode images at display size (`cacheWidth`/`cacheHeight`) | 12 MP previews vs 100 MB ImageCache | <https://api.flutter.dev/flutter/widgets/Image/Image.network.html>, <https://api.flutter.dev/flutter/painting/ImageCache-class.html> |
| Avoid `Opacity`, clipping, `saveLayer`, and oversized rebuilds | already clean — keep it that way in new UI | <https://docs.flutter.dev/perf/best-practices> |
| Do not move small JSON work to isolates | pages are ~100 items; isolate hop costs more | Flutter isolates guidance (same perf docs) |

No third-party package is required for any recommended change. No new dependency is proposed.

**Measurement note:** Flutter's own guidance is explicit that animation smoothness must be judged in
**profile mode**, not debug mode; a debug-build audit is not evidence of jank. Phase 0 exists for
that reason, and the report labels every expected gain as an estimate.

---

## 5. Proposed implementation plan (for approval)

### Phase 0 — Baseline measurement (≈1 h, no product change)
- `flutter run --profile` on the target phone; record cold start to first Home frame and to
  "storage card populated".
- DevTools Performance: frame times while scrolling Files and opening a photo; check
  `saveLayer`/raster times.
- Turn on the existing `Stopwatch` output in `_checkHealth` to log real handshake+response times.
- Record numbers so the improvements are proven, not claimed.

### Phase 1 — Networking foundation (≈half a day)
- Single shared `http.Client` with default timeouts + auth headers; migrate all `ApiService` calls,
  `OnlineService`, and `PushNotificationService`.
- Keep pairing/verification clients separate and explicitly closed.
- Add per-call timeout overrides for uploads/previews.
- Verify: `flutter analyze`, existing tests, manual: sign-in, file listing, upload/download, relay,
  pairing with wrong pin (must still fail).

### Phase 2 — Startup & offline behaviour (≈half a day)
- Parallel init; defer Firebase/push after first navigation.
- Subscription status TTL cache; remove duplicate fetch in `resolveActiveUrl`.
- 2–3 s health timeout; skip LAN sweep when not on Wi-Fi; drop redundant session check.
- Lazy tabs in `RootShell`.
- Offline short-circuit + auto-refresh on reconnect in Home, Files and Settings.
- Expected: interactive screen <1 s on healthy LAN; laptop-off <3 s.

### Phase 3 — Rendering & memory (≈1 day)
- `cacheWidth` on previews; skeleton→content fade; spinner delay/fade.
- Memoised sort/filter + debounced search; lower/cap auto-load.
- Cheap periodic verifier (escalate on failure).
- Optional: tab cross-fade, `RepaintBoundary` around transfer cards.

### Phase 4 — Optional, only if wanted
- Laptop thumbnail endpoint + cached grid thumbnails (biggest remaining *perceived* speed win for
  photo folders, but requires a server change and cache policy).
- Precaching the next/previous image in the viewer.

---

## 6. Not recommended

- Moving `jsonDecode` to isolates for file pages — small payloads, added latency.
- Replacing the app's state management — no evidence it is a bottleneck.
- Adding mDNS discovery — plugin + native work, and the existing LAN sweep is only a problem
  because of its timeout and serial position (fixed in Phase 2).
- Rewriting navigation/animation architecture — the current transitions are fine; polish only.
- `flutter_lints`/analyzer changes — analyzer is already clean for `lib/`.

---

## 7. Approval

No production code has been changed. Reply with the **phase** or **finding** numbers you want.
Phases 1 + 2 cover findings F1–F5; Phase 3 covers F6–F9; Phase 4 (thumbnails) is optional and needs
its own backend security review. I will implement in order, checking each phase with `flutter analyze`
and the existing test suite before moving on.

---

## 8. Security impact assessment (Phases 1–4)

**Verdict:** Phases 1–3 are client-side performance refactors. Implemented with the invariants
below, they do **not** change the project's trust model, authentication, authorization, token
handling, or backend behaviour. Phase 4 (thumbnails) is the only item that touches the backend and
is **not** covered by that statement — it needs its own authorization review.

### 8.1 Controls that must stay exactly as they are

| Control | Implementation today | Why the plan must not alter it |
|---|---|---|
| Wi-Fi certificate pinning | `main.dart:33` installs `LaptopHttpOverrides`; `laptop_trust.dart:220–234` sets `connectionFactory` for port 8443 and compares SHA-256 to the saved pin | A shared client still gets this override, but only if it is created **after** the override is installed. Never route traffic through a raw `HttpClient` created earlier or a client with a relaxed callback |
| Pairing-only trust | `clientPinnedTo` / `clientRecordingInto` (`laptop_trust.dart:177–214`) accept the cert being verified and are used only before the pin is saved | These must stay **separate, ephemeral, unpooled** and carry no bearer token. They must never become the shared client |
| Relay TLS pin | Backend-delivered fingerprint, `SecureSocket.connect` in `relay_service.dart:321–336`, `relay_tls_trust.dart` | The relay does not use `package:http`; the shared client must not touch it |
| Two separate auth boundaries | Laptop bearer (`_authHeaders`, `api_service.dart:1097`) vs online bearer (`_onlineGet`) | Headers stay per-request. No default `Authorization` header on the shared client, and never send one token to the other authority |
| 401 semantics | `_handleUnauthorized` (`:1232`) clears the laptop token and opens pairing; `_forceSignOut` (`:1245`) clears everything on a refused refresh | The wrapper must not swallow 401/403, auto-retry with another credential, or classify 401 as "offline" |
| Single-use refresh rotation | Backend revokes the whole family when a spent token is replayed (`online_backend.py:3745–3890`); client already single-flights (`api_service.dart:1887–1899`) | **No automatic retry of `/auth/phone-refresh`**, no parallel refresh, no logging of the refresh body. A timeout must set `_lastRefreshUnreachable`, not force a sign-out |
| Server is the authority | Laptop `require_auth` (`server.py:1467`), allowed-folder containment (`server.py:5060+`, `:6216`), online `get_current_user` on every private route | Client caching, lazy tabs and offline short-circuits may only avoid *requests*; they must never substitute for a server decision |
| Secure token storage | `flutter_secure_storage` for access/refresh/laptop tokens | Untouched. No token in prefs, logs, image cache keys, or query strings |

### 8.2 Per-phase impact

**Phase 1 — shared client + timeouts.** No change to which host is contacted, which credential is
sent, or how a certificate is accepted. `HttpClient` pools per origin, so a socket opened to the
laptop cannot carry a request for the online backend. Timeouts reduce the window of a hung request;
they do not retry. Required guardrails: lazy client creation after `HttpOverrides`, per-request
auth only, separate pairing clients, no automatic retry on non-idempotent POSTs or refresh, and
`client.close()` on `clearSession`/`_forceSignOut`/unpair so no authenticated socket outlives the
session. **Result: no security regression; small improvement from explicit socket teardown.**

**Phase 2 — startup + offline.** Parallelising independent reads does not skip `ApiService.init()`;
token and pin loading must still finish before the first request. Deferring Firebase/push does not
weaken push validation: `_stillCurrent`, the backend claim, and the `@pragma('vm:entry-point')`
handler are unchanged. Reusing the subscription value **within the same startup flow** preserves the
current remote-access gate; a long TTL must not gate remote access, because the backend/laptop remain
authoritative. Dropping `hasValidLocalSession()` only removes an early UX check — it must not be
replaced by treating a public `/api/v1/health` 200 as proof of pairing. Offline short-circuits must
only trigger when the app knows it is offline, and must attach a single reconnect listener; a 401
must still clear the laptop token and open pairing. **Result: no security regression if these
conditions hold.**

**Phase 3 — rendering.** `cacheWidth` is a memory-only decode hint; it adds no storage and does not
change the URL or headers. Memoised sorting/debouncing is local. The cheap periodic verifier must
still use the pinned client and escalate to a full resolve when the target may have changed; it must
never fall back to accepting an arbitrary certificate. **Result: no security impact.**

**Phase 4 — thumbnails (optional).** This adds a backend endpoint and a cache of file-derived
images. It must reuse the preview endpoint's authorization and path containment, require the same
bearer, cap size/type, avoid user-controlled cache keys, store only in app-private storage, and be
cleared on sign-out/account change. Do not implement it under a "performance only" change. **Result:
excluded from the no-security-impact confirmation; separate review required.**

### 8.3 Backend impact

Phases 1–3 change **no backend code**. The backend sees the same requests, headers, and tokens, with
fewer redundant calls and reused connections. Two implementation rules: keep upload/download
timeouts generous enough not to abort legitimate transfers (the laptop already treats an incomplete
upload as "write nothing"), and do not introduce retries that could amplify rate-limited endpoints.
No change to `server.py`, `online_backend.py`, migrations, or entitlement checks is proposed.

### 8.4 Pre-existing observations (not introduced by this plan)

- `_onlineBaseUrl` is read from `SharedPreferences` (`api_service.dart:355–360`) and is the
  destination for the online bearer. On a tampered device this could redirect tokens. Hardening it
  (enforce the known HTTPS host, or only allow overrides in debug) is a separate change.
- `Image.network` caches by URL, not by `Authorization` header, so previews can remain in the
  in-memory `ImageCache` after sign-out. `imageCache.clear()`/`clearLiveImages()` on sign-out is a
  cheap hardening (Phase 3 or separate).
- Debug-only body logging exists for some auth responses (`kDebugMode`, tree-shaken in release).
  Keep any new networking wrapper free of header/body logging.

### 8.5 Security verification to run with the implementation

1. Wrong-pin laptop: connection still fails; pairing discovery still cannot be used for file access.
2. Expired access token: exactly one refresh, request retried once, rotated refresh token stored.
3. Replayed/refused refresh: full sign-out, laptop token cleared, no retry storm.
4. 401 on a file request: laptop token cleared, pairing opens once (existing guard).
5. Sign-out/unpair: pooled sockets closed; no request can reuse an authenticated connection.
6. Airplane mode: offline UI appears, no spinner hang, no request to an unvalidated host.
7. Header audit: no token in logs, no cross-authority header, no token in URLs.
