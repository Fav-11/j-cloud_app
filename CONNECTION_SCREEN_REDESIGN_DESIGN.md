# CONNECTION_SCREEN_REDESIGN_DESIGN.md

Design note for the redesign of the Flutter connection status screen
(`lib/screens/connection_screen.dart`), the first screen after the splash.

Owner instruction: reproduce the designer mock's layout, but in the app's
EXISTING theme (accent yellow + dark surfaces), NOT the mock's lime green.
Only the presentation layer changes; the decision chain is untouched.

## 1. Findings (from the actual source, not from memory)

Evidence is quoted from the working copy at the time of writing.

1.1 The screen is one vertically centred column per state.
- `lib/screens/connection_screen.dart`: `enum _ConnectionState` (checking,
  connected, connectionFailed, pairingInvalidated, verificationFailed).
- Five `_build*` methods, each returning `Column(mainAxisAlignment:
  MainAxisAlignment.center, ...)` with a 64 px Material icon, a headline, a
  body and fixed 52 px `ElevatedButton` / `OutlinedButton` rows.
- Icons used today: `Icons.check_circle`, `Icons.wifi_off`, `Icons.link`,
  `Icons.wifi` (Material icons).

1.2 The decision chain is the security-relevant part and lives in one
method.
- `_connectAutomatically()` performs, in this exact order:
  account check (`ApiService.fetchSubscriptionStatus()`), then
  `ApiService.resolveActiveUrl()`, then `ApiService.hasValidLocalSession()`.
- The five states map to that chain as follows:
  - `connectionFailed`: `ApiService.isOffline` (laptop unreachable).
  - `verificationFailed`: reachable laptop, but
    `ApiService.lastLocalSessionCheckTemporary` is true (timeout / socket
    error / 5xx). This state means "could not confirm", NEVER "not paired".
  - `pairingInvalidated`: reachable laptop, no usable local session.
  - `connected`: reachable + paired -> `RootShell()`.
- The state -> copy mapping is therefore a security statement, not a
  cosmetic one: `verificationFailed` must never say "Pair your laptop",
  "Pair now" or "Continue Offline", and must never claim the saved pairing
  is gone ("Offline" / "Not paired").

1.3 Callers of the code that is being reshaped.
- `lib/main.dart`: `ConnectionScreen` is pushed as the post-splash route.
- Tests that drive the real screen:
  `test/connection_screen_state_test.dart` (state semantics),
  `test/continue_offline_test.dart` (offline state + navigation, and the
  landscape scroll contract),
  `test/pairing_restart_test.dart` (cold start -> RootShell),
  `test/widget_test.dart` (post-splash routing).
- No test references the `_build*` methods (they are private), so their
  removal is safe; the strings, the navigation verbs and the scroll
  contract are referenced and must stay.

1.4 The scroll contract exists because of a real device defect.
`test/continue_offline_test.dart` drags
`find.byType(SingleChildScrollView).first` to reach the third action in
landscape (2400x1080 @3.0). The current tree is
`SafeArea -> LayoutBuilder -> SingleChildScrollView -> ConstrainedBox(minHeight)
-> Center -> Padding -> Column`. The redesign keeps a single
`SingleChildScrollView` (still the first one in the tree) and the same
`ConstrainedBox(minHeight: constraints.maxHeight)` + `Center` pair, so the
content stays centred when it fits and scrolls when it does not.

1.5 Theme tokens available (no new colours may be invented).
- `lib/theme/app_colors.dart`: `background`, `surface`, `accent`,
  `accentLight`, `onAccent`, `textPrimary`, `textSecondary`, `textTertiary`,
  `divider`, `warning`, `authBackdropTop`, `authBackdropBottom`,
  `accentGlow(double)`.
- `lib/theme/app_tokens.dart`: `AppSpacing` (xs 4 .. xxxl 32),
  `AppRadius` (sm 8 .. full 999), `AppGlow.soft` / `AppGlow.strong`.
- `lib/screens/auth/auth_scaffold.dart`: the same backdrop pair
  (`authBackdropTop -> background`) and the same panel cap (430) used by
  the auth screens, so splash -> connection -> login reads as one flow.
- `lib/widgets/pressable_scale.dart`: press feedback without opacity, safe
  to wrap a shadowed box (it scales, it does not fade).
- `package:lucide_icons_flutter` is already a dependency and is already
  used in the app (auth scaffold, api_service).
- `assets/brand/jc_logo.png` is already declared in `pubspec.yaml`.

## 2. Design

Presentation only. The five `_build*` methods are replaced by one frozen
state -> view mapping plus one renderer.

2.1 Data shape (private to the file)
- `_ConnectionView`: kicker/headline/body, optional device status +
  status colour, `showFootnote`, `List<_ConnectionAction>`, `busy`.
- `_ConnectionAction`: label, icon, style (primary / secondary / tertiary),
  onPressed. The onPressed values are the EXISTING handlers
  (`_retryConnection`, `_openPairing`, `_continueWithoutPairing`,
  `_continueOffline`).

2.2 Frozen mapping
| state | headline | body | device status | actions |
|---|---|---|---|---|
| checking | `Connecting to your laptop...` | `Checking your account and looking for your laptop.` | - | none (`busy` -> DelayedSpinner(22)) |
| connected | `Connected` | `Your laptop is ready.` | - | none |
| connectionFailed | `Could not connect to your laptop` | `Your laptop is offline or not on this network.` | `Offline` (warning) | Try Again (primary), Continue Offline (secondary), Pair anyway (tertiary) |
| pairingInvalidated | `Pair your laptop` | `This phone is not paired with a laptop yet.` | `Not paired` (accent) | Pair now (primary), Continue without pairing (secondary) |
| verificationFailed | `Could not verify your laptop` | saved-pairing copy | `Unverified` (warning) | Try Again (primary), Pair again (tertiary) |

`verificationFailed` deliberately has NO "Pair now" and NO "Continue
Offline": offering to continue offline there would claim the laptop is
gone, which is exactly the claim this state must not make.

2.3 Layout
- `Scaffold(backgroundColor: AppColors.background)` with two static
  decoration layers: the auth linear gradient
  (`authBackdropTop -> background`) and a radial accent glow
  (centre `Alignment(0, -0.55)`, radius 1.1, `accentGlow(0.05)` ->
  transparent).
- `SafeArea -> LayoutBuilder -> SingleChildScrollView -> ConstrainedBox(
  minHeight: constraints.maxHeight) -> Center -> ConstrainedBox(maxWidth:
  430, key: 'connection-panel') -> Column(mainAxisSize: min,
  crossAxisAlignment: stretch)`.
- Header: 28x28 logo chip + "J-Cloud" + a 36x36 circular retry icon
  button (`LucideIcons.rotateCw`, tooltip `Retry connection`) shown in
  every state except `checking`.
- Mark: a 116x116 circle (accent border + static glow) with the app logo
  at 64 dp. The mock's radial-gradient orb is NOT reintroduced - the owner
  replaced orbs with the app logo across the flow.
- Kicker `DEVICE CONNECTION`, headline (26 sp, wraps naturally - never
  split into two `Text` widgets), body (max width 304), device card, pill
  actions, footnote.
- Device card (`key: 'connection-device-card'`), only for the three
  failure states: laptop tile + "YOUR DEVICE" + "J-Cloud for Windows" +
  the frozen status word.
- Actions: full-width pills (52 dp), primary = accent gradient + soft
  glow, secondary = surface + divider border, tertiary = surface + border
  with a trailing chevron. Every label sits in a `Flexible` and wraps.
- Footnote (connectionFailed only): "Your account and settings stay
  available while your laptop is away."

2.4 What is NOT changed
- `_connectAutomatically`, `_retryConnection`, `_openPairing`,
  `_continueWithoutPairing`, `_continueOffline`: logic-identical, character
  for character, including `RootShell(showPairPrompt: true)` and
  `RootShell()`.
- No new network calls, no new storage, no ApiService edit, no changed
  navigation verb.
- No `Expanded` / `Spacer` inside the scrollable column (unbounded height
  -> RenderFlex crash). The header's `Spacer` is inside a `Row`, which is
  fine.
- No looping animation, no `AnimatedSwitcher`, no `EntranceItem` /
  `FadeTransition` around a shadowed box (Impeller rejects inherited
  opacity on shadow-drawing layers). All shadows are static.
- Icons come from `package:lucide_icons_flutter`; the Material icons are
  removed.

## 3. Why this does not weaken security

- No check moves. The screen still asks the online backend for the
  account, then the laptop, then the saved local session; the same
  handler functions run, in the same order, with the same arguments.
- The redesign changes WORDS and SHAPES, and the words are pinned to the
  states they already belonged to. The one copy change is additive: the
  `verificationFailed` device card says "Unverified" - never "Offline" or
  "Not paired" - and `pairingInvalidated` keeps its existing body
  ("This phone is not paired with a laptop yet.") so it cannot duplicate
  the headline.
- The device card is a display of the state the chain already decided. It
  grants nothing: the laptop still enforces its own authorization on every
  request, and the phone holds no entitlement of its own.
- Navigation verbs are unchanged, so "Continue Offline" still enters
  `RootShell()` (account reachable, laptop features not) and "Continue
  without pairing" still enters `RootShell(showPairPrompt: true)`.

## 4. Rejected alternatives

1. **Keep the Material icons and only restyle the buttons.** Rejected: the
   owner asked for the mock's presentation, and the icon set is part of
   it; mixing Lucide pills with Material status icons would look
   unfinished.
2. **Reintroduce the mock's lime-green accent.** Rejected: it would
   introduce a second brand colour. Everything is derived from
   `AppColors.accent` / `accentGlow`, so the app keeps one source of
   truth for the accent.
3. **Bring the mock's radial-gradient orb back for the mark.** Rejected:
   the owner replaced orbs with the app logo across the splash /
   connection / login flow.
4. **Animate the state change (AnimatedSwitcher / entrance items).**
   Rejected: inherited opacity on shadowed layers is rejected by Impeller
   on the target device, and the screen must stay a calm, static status
   page.
5. **A test-only seam that forces a state.** Rejected: the probe test
   drives the REAL decision chain with a scripted http.Client (as
   `test/connection_screen_state_test.dart` does), so the test proves the
   production path rather than a parallel one.

## 5. Risks

- **Layout overflow at 1.3x text scale.** Mitigation: every button label
  is in a `Flexible` with wrapping allowed, pills use a 52 dp MINIMUM
  height, and the body is width-capped at 304 dp. Verified by the new
  probe test at 360x800 / 1.3x.
- **Landscape (800x360) content taller than the viewport.** Mitigation:
  the single `SingleChildScrollView` and the `ConstrainedBox(minHeight)`
  pair stay exactly as they are, and no `Expanded`/`Spacer` is used in the
  scrollable column.
- **A lost tap target.** The retry button is an `IconButton` with a
  tooltip; the pills are full-width, 52 dp tall.
- **Glow / logo rendering on the real device.** The headless tests can
  prove layout, strings and absence of exceptions, but NOT how the radial
  glow and the logo composite on the owner's hardware. The owner must
  confirm that on the physical device.

## 6. Verification

Run from the app repo (`C:\Users\FAV-11\Documents\j_cloud_app\my_cloud_app`),
in this order:

```
flutter analyze lib
flutter test test/connection_screen_state_test.dart
flutter test test/continue_offline_test.dart
flutter test test/pairing_restart_test.dart
flutter test test/widget_test.dart
flutter test test/connection_screen_redesign_probe_test.dart
flutter test test/root_shell_navigation_test.dart
flutter test
```

New test `test/connection_screen_redesign_probe_test.dart` (modelled on
`test/auth_screens_probe_test.dart`): a scripted http.Client and the
production decision chain drive each of the five states; each state is
pumped at 360x800, 800x360 and 1280x900 at text scale 1.0, plus 360x800 at
1.3x, asserting `tester.takeException()` is null; the panel width is
asserted to be <= 430 on 1280x900; exactly one `SingleChildScrollView` is
asserted; the `verificationFailed` pump must contain
"Could not verify your laptop" and none of "Pair your laptop", "Pair now",
"Continue Offline"; the footnote text must appear only in
`connectionFailed`.

## 7. Results (run in this working copy, in this order)

Environment: Flutter 3.47.2 (stable), Windows, no device attached.

| command | result |
|---|---|
| `flutter analyze lib` | exit 0 - "No issues found!" |
| `flutter test test/connection_screen_state_test.dart` | exit 0 - +5 all passed |
| `flutter test test/continue_offline_test.dart` | exit 0 - +2 all passed |
| `flutter test test/pairing_restart_test.dart` | exit 0 - +4 all passed |
| `flutter test test/widget_test.dart` | exit 0 - +3 all passed |
| `flutter test test/connection_screen_redesign_probe_test.dart` | exit 0 - +27 all passed |
| `flutter test test/root_shell_navigation_test.dart` | exit 0 - +11 all passed |
| `flutter test test/root_shell_navigation_test.dart test/connection_screen_redesign_probe_test.dart` | exit 0 - +38 all passed |
| `flutter test` (full suite) | exit 0 - **+432 all passed, 0 failures** (re-run after the font fix and the new 360x800 probe) |

No existing assertion was weakened, skipped or deleted to reach these
results. The probe test failed 27/27 on its first draft and the failures
were resolved in the implementation and in the test's own harness, not by
relaxing an assertion:

1. `ApiService.init()` restores tokens from the (empty) test secure
   storage, so seeding the signed-in state before `init()` is a no-op and
   the screen just goes to login. The probe seeds after `init()`.
2. The `checking` state leaves `_onlineGet`'s 10 s `.timeout()` timer
   pending if its request never answers. The probe scripts a 1 s *delayed*
   response instead of a never-completing one, and spends that fake time at
   teardown so the timer cancels.

## 8. The RootShell "overflow": resolved as a test-font artifact

Earlier drafts of this document recorded a limitation: once RootShell's tab
data loaded, `RootShell()` at 360x800 raised `RenderFlex overflowed by 14
pixels on the bottom`, so the probe stopped at the transition frame and did
not assert RootShell's layout.

That diagnosis was wrong, and the evidence is now recorded here so it is
not repeated. RootShell's layout does **not** overflow at 360 dp on a
device. The overflow was a property of the **test harness**: the app
bundles no fonts (the `fonts:` section of `pubspec.yaml` is commented out),
so a widget test renders text with the square test font, whose glyphs are a
full em wide. That inflates every label. Re-running the probe with the
square font produced two overflows in `lib/screens/home_tab.dart`:

- `home_tab.dart:413` - the connection type/status Row, 55 px on the right;
- `home_tab.dart:1573` - the quick-access card Column, 14 px on the bottom
  (a title wrapped to an extra line because 11 glyphs x 13 px exceeded the
  card's 124 px inner width).

Loading the real Roboto TTFs Android falls back to (regular / medium /
bold, copied from the Flutter SDK's `bin/cache/artifacts/material_fonts`
into `test/assets/fonts/`, registered by
`test/support/production_fonts.dart`) removes both overflows **with zero
changes to `lib/`**. `test/root_shell_navigation_test.dart` now loads those
fonts in `setUpAll`, and its `lays out at 360x800 without overflow` probe
passes.

The `connected` handoff test in
`test/connection_screen_redesign_probe_test.dart` now pumps at 360x800 with
the same fonts, lets the route replacement finish and asserts the app lands
on `RootShell` with `HomeTab` mounted and no exception. That is the
end-to-end handoff assertion the earlier limitation had blocked. No
production layout code was changed to achieve it.

## 9. What is NOT verified here

- **Glow and logo rendering on the physical device.** The headless tests
  prove layout, strings, absence of overflow and the state -> copy mapping.
  They cannot prove how the static radial glow, the marked circle and
  `assets/brand/jc_logo.png` composite on the owner's hardware, or how the
  accent gradient reads on that panel. **The owner must confirm that on the
  device.**
- **Font metrics are pinned to Android's Roboto.** `production_fonts.dart`
  loads Roboto; iOS renders SF Pro, whose glyph widths differ. The 360 dp
  probe now measures text like an Android device, not like an iPhone.
- Nothing was built, installed or run on a phone for this change.
- No migration, backend, service or theme file was touched, so nothing
  server-side was exercised.
