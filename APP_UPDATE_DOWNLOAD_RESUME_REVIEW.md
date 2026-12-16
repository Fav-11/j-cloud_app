# App-Update Phase 1 & Download-Resume — fav-engineering Review

Reviewed against `fav-engineering/SKILL.md` (skills directory, `fav-engineering`), §10
output format. Reviewed files:

| File | Status |
|---|---|
| `lib/services/app_update_service.dart` | untracked (new, 698 lines) |
| `lib/widgets/app_update_card.dart` | untracked (new, 384 lines) |
| `test/app_update_service_test.dart` | untracked (new) |
| `test/app_update_download_resume_test.dart` | untracked (new) |
| `test/app_update_card_test.dart` | untracked (new) |
| `android/app/src/sideload/…/InstallBridge.kt` | untracked (new) |
| `android/app/src/play/…/InstallBridge.kt` | untracked (new) |
| `android/app/src/sideload/AndroidManifest.xml` | untracked (new) |
| `android/app/src/main/kotlin/…/SharedFileProvider.kt` | modified |
| `android/app/src/main/kotlin/…/MainActivity.kt` | modified |
| `android/app/build.gradle.kts`, `pubspec.yaml`, `pubspec.lock` | modified |
| `lib/screens/settings_tab.dart`, `lib/screens/root_shell.dart` | modified |

Backend counterpart (`GET /api/v1/app/update`, `POST /api/v1/app/releases`,
`app_releases`) is already committed as `66cbf4a7`.

---

### 1. Executive Summary

The design is sound and correctly scoped: no security control is weakened, the
install remains Android's own and user-confirmed, and the resume rules are the
exact ones already proven on the laptop transfer path. Two items must be
resolved before the download-resume design is called final:

- **Finding A (blocking for design sign-off, low severity)** — a `readyToInstall`
  state is trusted across a background period without re-checking that the APK is
  still on disk, so a wiped temp file produces a misleading "installer" error.
- **Finding B (release-blocking, operational)** — `pubspec.yaml` build number is
  not tied to `app_releases.version_code`, and no test asserts the link.

Everything else is a pass. Recommendation: apply the Finding A fix, then finalise.

---

### 2. Existing System Analysis

**Phone flow (complete path traced, SKILL.md Phase 1):**
Settings tab (`settings_tab.dart:1230`) → `AppUpdateCard` (`activeTab` from
`root_shell.dart:85`) → `AppUpdateService.check()`
(`app_update_service.dart:441`) → `fetchLatestAppRelease()` (GET
`/api/v1/app/update`) → `download()` → `downloadUpdateFile()`
(`app_update_service.dart:246`) → `verifyApkFile()` → `install()` →
`MethodChannel('com.jcloud.mycloud/hand_over')` → `InstallBridge.installApk`
(sideload `MainActivity.kt:35`) → `Intent.ACTION_VIEW` + `SharedFileProvider`
content URI → Android package installer → user confirms.

**Server side (already committed):** `latest_app_release()` at
`online_backend.py:2913` is public, read-only, no account data — documented as
"Same trust level as `/api/v1/plans`". `publish_app_release()` at
`online_backend.py:2939` is service-only, gated on the `APP_RELEASE_SECRET`
header.

**Resume design:** `downloadUpdateFile` is the phone half of the gap recorded in
`APP_UPDATE_ROLLOUT.md` §4 — a dropped 69 MB APK restarting from byte 0. It
adopts the three rules `ApiService.downloadFileStreamed` proved for the laptop
path in `RELAY_DOWNLOAD_STABILITY_FIX_DESIGN.md` §4.3.

---

### 3. Findings

#### A. A trusted `readyToInstall` can point at a file that no longer exists

Evidence — `check()` (`app_update_service.dart:441-495`):

```dart
final wasReady = phase == AppUpdatePhase.readyToInstall && _downloadedPath != null;
final readyVersion = availableUpdate?.versionCode;
…
} else if (wasReady && release.versionCode == readyVersion) {
  availableUpdate = release;
  errorMessage = null;
  phase = AppUpdatePhase.readyToInstall;   // no file re-check
}
```

`install()` (`app_update_service.dart:556-620`) then goes straight to
`_installFile(path)` with no `exists()` or `verifyApkFile()` re-check.

This state is reachable, not theoretical: the APK lives in
`getTemporaryDirectory()`, Android can evict it while the app is backgrounded,
and `_cleanupStaleUpdateFiles` only runs inside `download()` — nothing re-checks
on `check()`. When the file is gone, `InstallBridge.installApk` returns
`result.error("missing", …)`, which Dart maps to `AppInstallOutcome.failed` and
renders as **"Couldn't open the Android installer — Try again."** The installer was
never the problem. That violates SKILL.md §J ("Ensure UI state accurately reflects
backend and application state") and §6 ("Handle errors explicitly", "misleading
success responses" is on the avoid-list).

**Smallest fix:** in `install()`, before flipping to `installing`, re-verify the
file and short-circuit:

```dart
if (!await AppUpdateService.verifyApkFile(File(path), info)) {
  await AppUpdateService._deleteQuietly(path);   // make static or reuse existing
  _downloadedPath = null;
  errorMessage = 'The update file is no longer on this phone — download it again.';
  phase = AppUpdatePhase.available;
  _notify();
  return;
}
```

Rejected alternative: checking `file.exists()` only. Cheaper, but a half-written
or externally-modified file would still reach the installer; the size+SHA-256
re-check is the same code already proven by the download path and costs one
256 KB-stream hash against a file already fully read once.

#### B. `pubspec.yaml` build number is not bound to `app_releases.version_code`

`pubspec.yaml` was bumped `1.0.0+1 → 1.1.0+2` (buildNumber `2`). The backend's
`app_releases.version_code` is an independent value nothing enforces. Failures:
`version_code < 2` → the update never appears; `version_code` reused against a
different APK → the phone silently accepts a mismatched build (size/hash would
reject it, so the harm is a confusing verification failure, not a bad install).

**Fix:** document in `APP_UPDATE_ROLLOUT.md` that the publish step must compute
`version_code` from the release build's `buildNumber`, and have the phone assert
`installedVersion.versionCode` equals the build it was published under on first
run. Optional and cheap; a release-checklist line is enough for Phase 1.

---

### 4. What passed, and why it is not being changed

**Security boundary — highest-weight check (SKILL.md §F):**
- An APK only reaches `readyToInstall` after **both** `sizeBytes` and SHA-256
  match the manifest (`verifyApkFile`, `app_update_service.dart:626`). A tampered
  or truncated file is deleted and the service returns to `available` — it can
  never be handed to the installer. Tested at `app_update_service_test.dart:273`
  (hash mismatch) and `:289` (size mismatch).
- Manifest parsing is fail-closed: `apk_url` must start `https://`, `sha256` must
  match `^[0-9a-f]{64}$`, `version_code >= 1`, `size_bytes >= 1`, and a malformed
  manifest throws `FormatException` rather than yielding a partial object that
  could enable an install. Tested at `:94`. HTTPS is additionally enforced
  app-wide by `network_security_config.xml` (`cleartextTrafficPermitted="false"`).
- No downgrade: `release.versionCode <= installed.versionCode` → `upToDate`.
- Trust domains are correct: the proposal-side service-only write is separated
  from the public read, and the phone contributes no authority — it only reports
  what the backend published, per SKILL.md §9 "the Flutter application …
  must not independently invent authoritative account or device states".

**Install path (least privilege, §F):**
- `InstallBridge.installApk` only builds `Intent.ACTION_VIEW` with the APK MIME;
  J-Cloud never calls `PackageInstaller` itself and Android always asks the user
  to confirm. On API 26+ without `canRequestPackageInstalls()` it routes the user
  to the system toggle and reports `needs_permission` instead of failing.
- Path containment is enforced twice — once in `InstallBridge` and once in
  `SharedFileProvider.fileFor` — both canonicalise and require the target to sit
  under `applicationInfo.dataDir`. No `../` escape, no symlink escape.
- `SharedFileProvider` is `exported="false"` and read-only (`openFile` rejects
  any mode other than `"r"`; `insert`/`delete`/`update` throw
  `UnsupportedOperationException`). Access is only ever granted per-intent via
  `FLAG_GRANT_READ_URI_PERMISSION`.

**Flavor separation (Google Play policy, §F + §H):**
- `sideload/AndroidManifest.xml` declares `REQUEST_INSTALL_PACKAGES`; the `play`
  manifest is **empty** — the permission does not exist in that flavor. `play`
  flavor also supplies a stub `InstallBridge` that always errors `unsupported`,
  and the Dart side disables the whole path with
  `updatesSupported = (kAppUpdateChannel == 'sideload')`. A Phase 1 Play build
  therefore cannot self-update even by accident. The user-visible copy
  ("managed by Google Play") is handled at `app_update_card.dart:154`.

**Reliability (SKILL.md §I):**
- All retry loops are bounded: `_kApkMaxAttempts = 40`,
  `_kApkMaxNoProgressAttempts = 5`, 20 s connect timeout, 2 min stall timeout,
  linear backoff — no unbounded retry (§6 explicitly forbids them). Tested
  directly by "never-progressing drops fail instead of looping forever"
  (`app_update_download_resume_test.dart:249`), which also asserts the partial is
  preserved for the next attempt.
- The stall watchdog resets per chunk, so a slow but moving transfer is not
  killed.

**Resume correctness (the design under review):**
All six resume tests run a real `HttpServer` — no network, no relay, no mocking of
the HTTP layer, so the contract is exercised end to end:

| Scenario | Asserted behaviour | Test |
|---|---|---|
| Mid-body drop | second request carries `bytes=<drop>-`, bytes on disk = offset | `:125` |
| Partial on disk before any request | first request already carries the Range | `:160` |
| `200` on a continuation | partial truncated, restart from zero, Range dropped | `:183` |
| `206` lying about its start offset | Range dropped, restart from zero (never appended) | `:199` |
| Dropped continuation | keeps partial, resumes from the new offset | `:223` |
| No progress at all | fails with a transfer error, partial kept | `:249` |

The "wrong offset" case matters most: it is the one where appending would
silently corrupt the APK — and the SHA-256 check in `verifyApkFile` is the
backstop if a server ever violates the contract. Two independent controls, which
is the right shape.

**Verification evidence (SKILL.md §G, §6 Phase 6):**
Service tests cover manifest parsing, HTTP fetch, concurrent checks, ready-state
preservation, download/verify outcomes, cancel, permission outcomes and install
retry. Widget tests cover the card copy, the up-to-date manual re-check,
tab-visibility re-check, and the non-supported build. 507 Flutter tests run in
this environment without a device, database, relay or network.

---

### 5. Risk Analysis

| Item | Class | Assessment |
|---|---|---|
| Resume loop added | Medium | Bounded retries, proven rules, covered by 6 tests. Residual risk: a server that serves 206 bodies with an unparseable `Content-Range` causes one wasted round-trip and a clean restart — acceptable. |
| Install hand-off | High (security) | Two-layer verification + user confirmation + non-exported read-only provider + system permission gate. No weakening found. |
| Finding A | Low | Misleading error message + a wasted tap. No security impact; the file can never be installed unverified. |
| Finding B | Low | Operational; only bites at the first real release. |
| Flavor split | Medium | Correctly separated; the only residual is that `play` must be built and smoke-tested before any Play submission (Phase 3). |
| `SharedFileProvider` diff | Cosmetic | 114 of 226 changed lines are pure CRLF churn (`--ignore-cr-at-eol` shows one 2-line hunk: the explicit `apk` MIME). Functionally a 2-line change — worth confirming the line endings were not intended to flip repo-wide. |

---

### 6. Decision

**Design is approved for finalisation once Finding A is applied.** It is a
two-line guard in `install()` reusing the verification that already exists; it
does not change the resume design, the security model, or any contract.

Finding B is a documentation/release-checklist item, not a code blocker for the
resume work — but it must be closed before the first sideload release ships.

Per SKILL.md §11 principle 10 ("Never silently expand implementation scope"),
neither fix was applied here. The review stops at the report, as the task asked.