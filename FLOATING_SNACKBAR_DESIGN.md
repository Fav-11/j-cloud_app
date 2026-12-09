# J-Cloud — Persistent Floating Snackbar Design

## 0. Executive Summary

Replace the existing inline banners in `RootShell` (laptop-offline banner, online-service-offline banner, pair prompt) with a **single, premium floating snackbar** anchored at the top of the app, directly below the system status bar. The snackbar uses a deep burgundy/red background with subtle red border/glow, smooth slide-down/up animations, and remains visible until manually dismissed. It preserves all existing actions (Pair Now, Try Again) and connection state logic.

**Scope:** Modify only the snackbar UI and the minimum integration in `RootShell`. Do not redesign Home, change connection architecture, alter pairing logic, or touch unrelated components.

---

## 1. Current State Analysis

### 1.1 Existing Banners in `RootShell` (lib/screens/root_shell.dart)

| Banner | Lines | Trigger | Current Appearance |
|--------|-------|---------|-------------------|
| Laptop Offline | 331-343, 240-261 | `ApiService.isOffline == true` | Red-bordered card with `wifiOff` icon, no action |
| Online Service Unreachable | 331-343, 263-292 | `ApiService.onlineUnreachable == true && !isOffline` | Red-bordered card with `cloudOff` icon, "Try again" button |
| Pair Prompt | 345-355, 294-326 | `widget.showPairPrompt && !_pairPromptDismissed` | Yellow-bordered card with `laptop` icon, "Pair now"/"Resume pairing" button, X dismiss |

### 1.2 Connection State Sources (`ApiService` — lib/services/api_service.dart)

```dart
// ValueNotifiers that drive banner visibility
static final ValueNotifier<bool> connectionRestored = ValueNotifier<bool>(false);
static final ValueNotifier<bool> onlineUnreachable = ValueNotifier<bool>(false);

// Derived getters
static bool get isConnected => _connectionMode != 'offline';
static bool get isOffline => _connectionMode == 'offline';
static String get connectionMode => _connectionMode; // 'offline' | 'local' | 'remote'
```

### 1.3 Pairing State

- `PairDeviceScreen.dismissed` (static bool) — survives hot reload, reset on sign-out (`main.dart:87`)
- `widget.showPairPrompt` — passed from `LoginScreen` when signed in but unpaired
- `_pairPromptDismissed` (local to `RootShell`) — dismissed per session
- `_recoveryPending` — read-only from `ApiService.checkPendingRecovery()`

### 1.4 Theme Tokens Available

| Token | Value | Use |
|-------|-------|-----|
| `AppColors.background` | `0xFF0D0E12` | App background |
| `AppColors.surface` | `0xFF1A1C23` | Card surface |
| `AppColors.surfaceLight` | `0xFF252833` | Raised surface |
| `AppColors.accent` | `0xFFFFD60A` | Yellow accent |
| `AppColors.danger` | `0xFFFF7675` | Red for errors |
| `AppColors.textPrimary` | `0xFFEEEEF0` | Primary text |
| `AppColors.textSecondary` | `0xFFA0A5B5` | Secondary text |
| `AppRadius.md` | `12.0` | Standard radius |
| `AppRadius.lg` | `16.0` | Large radius |
| `AppRadius.xl` | `24.0` | XL radius |
| `AppSpacing.lg` | `16.0` | Standard padding |
| `AppMotion.normal` | `200ms` | Standard animation |
| `AppMotion.arrive` | `easeOutCubic` | Entrance curve |
| `AppMotion.leave` | `easeInCubic` | Exit curve |
| `AppGlow.of(Color, alpha)` | — | Custom color glow |

---

## 2. Design Specification

### 2.1 Visual Design

| Property | Value |
|----------|-------|
| **Background** | Existing error snackbar red: `Color.fromARGB(255, 133, 6, 6)` (`#850606`) |
| **Border** | 1px `Color(0xFFB22222)` (firebrick) with subtle glow via `AppGlow.of(Color(0xFFB22222), alpha: 0.3)` |
| **Border Radius** | `AppRadius.xl` (24dp) — fully rounded capsule |
| **Padding** | Horizontal: `AppSpacing.lg` (16), Vertical: `AppSpacing.md` (12) |
| **Margin** | Top: `AppSpacing.lg` (16) + status bar, Horizontal: `AppSpacing.lg` (16) |
| **Elevation/Shadow** | `AppGlow.of(borderColor, alpha: 0.25)` + subtle `BoxShadow(blurRadius: 20, offset: Offset(0, 4))` |
| **Icon** | `LucideIcons.alertTriangle` (warning) — red: `AppColors.danger` |
| **Title Text** | `AppColors.textPrimary`, 14sp, weight 600 |
| **Message Text** | `AppColors.textSecondary`, 12sp, height 1.3 |
| **Action Button** | Text: `AppColors.accent` (yellow), weight 600, underline on press |
| **Close Button** | `LucideIcons.x`, `AppColors.textTertiary`, 18dp, tap target 40dp |

### 2.2 Animation

| Phase | Duration | Curve | Details |
|-------|----------|-------|---------|
| **Slide Down (Enter)** | `AppMotion.normal` (200ms) | `AppMotion.arrive` | Transform.translate Y: -100% → 0, opacity 0 → 1 |
| **Slide Up (Exit)** | `AppMotion.fast` (100ms) | `AppMotion.leave` | Transform.translate Y: 0 → -100%, opacity 1 → 0 |
| **Reduced Motion** | `Duration.zero` | — | Jump to end state per `AppMotion.disabledIn(context)` |

### 2.3 Behavior Rules

1. **Single snackbar at a time** — priority order:
   - Laptop offline (highest) → shows "Offline — laptop unavailable" + no action
   - Online service unreachable → shows "Online service unreachable" + "Try again"
   - Pair prompt (lowest) → shows pairing message + "Pair now"/"Resume pairing"

2. **Manual dismiss only** — no auto-dismiss timer.

3. **Dismiss = hide only** — does NOT change connection state, pairing state, or trigger re-resolution.

4. **Re-show conditions** (after dismiss):
   - Laptop offline: re-shows when `ApiService.isOffline` transitions `false → true`
   - Online unreachable: re-shows when `onlineUnreachable` transitions `false → true`
   - Pair prompt: **never re-shows** after dismiss (respects `_pairPromptDismissed`)

5. **Pair Now button** — pushes `PairDeviceScreen` exactly as current `_buildPairPrompt()` does.

6. **Try Again button** — calls `_retryOnline()` exactly as current `_buildOfflineBanner()` does.

---

## 3. Implementation Plan

### 3.1 New Files

#### `lib/widgets/floating_snackbar.dart` (new)
- Self-contained animated floating snackbar widget
- Accepts: `message`, `title`, `actionLabel`, `onAction`, `onDismiss`, `icon`, `backgroundColor`, `borderColor`
- Handles slide animation, reduced motion, safe area inset

#### `lib/widgets/connection_snackbar.dart` (new)
- Connects `RootShell` state to `FloatingSnackbar`
- Listens to `ApiService.connectionRestored`, `ApiService.onlineUnreachable`, `ApiService.isOffline`
- Manages priority, dismiss state, and re-show logic
- Renders `FloatingSnackbar` with correct config per state

### 3.2 Modified Files

#### `lib/screens/root_shell.dart`
- Remove `_buildLaptopOfflineBanner()`, `_buildOfflineBanner()`, `_buildPairPrompt()`
- Remove the `ValueListenableBuilder` stack at lines 331-355
- Add `ConnectionSnackbar` as first child in the `Column` (above `Expanded`)
- Pass required callbacks: `onPairPressed`, `onRetryPressed`, `onDismiss`

#### `lib/main.dart` (optional)
- Ensure `scaffoldMessengerKey` remains for any fallback snackbars (unchanged)

---

## 4. Detailed Component Design

### 4.1 `FloatingSnackbar` Widget

```dart
class FloatingSnackbar extends StatefulWidget {
  const FloatingSnackbar({
    super.key,
    required this.title,
    required this.message,
    required this.icon,
    this.actionLabel,
    this.onAction,
    required this.onDismiss,
    this.backgroundColor = const Color(0xFF8B0000),
    this.borderColor = const Color(0xFFB22222),
    this.iconColor = AppColors.danger,
  });

  final String title;
  final String message;
  final IconData icon;
  final String? actionLabel;
  final VoidCallback? onAction;
  final VoidCallback onDismiss;
  final Color backgroundColor;
  final Color borderColor;
  final Color iconColor;

  @override
  State<FloatingSnackbar> createState() => _FloatingSnackbarState();
}
```

**Animation approach:** `AnimationController` with `CurvedAnimation` driving `SlideTransition` + `FadeTransition`. Single `TickerProviderStateMixin`.

**Reduced motion:** Check `AppMotion.disabledIn(context)` in `initState`; if true, skip controller and render at end state.

### 4.2 `ConnectionSnackbar` Widget

```dart
class ConnectionSnackbar extends StatefulWidget {
  const ConnectionSnackbar({
    super.key,
    required this.onPairPressed,
    required this.onRetryPressed,
    required this.showPairPrompt,
    this.recoveryPending = false,
  });

  final VoidCallback onPairPressed;
  final VoidCallback onRetryPressed;
  final bool showPairPrompt;
  final bool recoveryPending;

  @override
  State<ConnectionSnackbar> createState() => _ConnectionSnackbarState();
}
```

**State machine:**

```
State: { currentBanner: None | LaptopOffline | OnlineUnreachable | PairPrompt,
         dismissed: Set<BannerType> }

Transitions:
- ApiService.isOffline becomes true
    → if LaptopOffline not dismissed: show LaptopOffline
- ApiService.isOffline becomes false
    → hide LaptopOffline
- onlineUnreachable becomes true && !isOffline
    → if OnlineUnreachable not dismissed: show OnlineUnreachable
- onlineUnreachable becomes false
    → hide OnlineUnreachable
- showPairPrompt == true && PairPrompt not dismissed
    → show PairPrompt
- User presses dismiss
    → add current type to dismissed set, hide
- User presses Pair Now
    → onPairPressed (navigates to PairDeviceScreen)
- User presses Try Again
    → onRetryPressed (calls ApiService.fetchSubscriptionStatus(forceRefresh: true))
```

**Dismiss persistence:**
- LaptopOffline / OnlineUnreachable: dismissed per **session only** (reset when state clears and returns)
- PairPrompt: dismissed **persistently** via `_pairPromptDismissed` in `RootShell` (existing behavior)

---

## 5. Integration Points

| Connection Point | Current | New |
|------------------|---------|-----|
| `RootShell` build | Three `ValueListenableBuilder` + conditional `Padding` | Single `ConnectionSnackbar` widget |
| Pair Now action | `_buildPairPrompt()` → `Navigator.push(PairDeviceScreen)` | Callback → same navigation |
| Try Again action | `_retryOnline()` → `ApiService.fetchSubscriptionStatus(forceRefresh: true)` | Callback → same call |
| Dismiss pair prompt | `setState(() => _pairPromptDismissed = true)` | Callback → same `setState` |
| Recovery pending text | `_recoveryPending` checked in `_buildPairPrompt()` | Passed as prop to `ConnectionSnackbar` |

---

## 6. Migration Checklist

- [ ] Create `lib/widgets/floating_snackbar.dart`
- [ ] Create `lib/widgets/connection_snackbar.dart`
- [ ] Update `lib/screens/root_shell.dart`:
  - [ ] Remove banner build methods
  - [ ] Remove `ValueListenableBuilder` stack
  - [ ] Add `ConnectionSnackbar` in `Column`
  - [ ] Wire callbacks
- [ ] Verify animations work with reduced motion setting
- [ ] Verify dismiss behavior per spec
- [ ] Verify no regression in pairing flow, retry flow, connection state

---

## 7. Rejected Alternatives

| Alternative | Reason Rejected |
|-------------|-----------------|
| Reuse `AppSnackBar` / `ScaffoldMessenger` | Not persistent, auto-dismisses, bottom-anchored, cannot stay visible during tab navigation |
| Single `OverlayEntry` managed by `RootShell` | More boilerplate; `FloatingSnackbar` as a proper widget is cleaner and testable |
| Keep three separate banners, just restyle | Violates "single floating snackbar" requirement; three stacked banners would overlap status bar |
| Use `showGeneralDialog` | Overkill for a persistent top banner; dialog semantics don't match |

---

## 8. Risk Assessment

| Risk | Likelihood | Impact | Mitigation |
|------|------------|--------|------------|
| Animation jank on low-end devices | Low | Medium | Transform/opacity only; `AppMotion.disabledIn` short-circuits |
| Dismiss state desync across hot reload | Low | Low | Pair prompt uses static `PairDeviceScreen.dismissed`; others are session-only |
| Z-index conflict with `SafeArea` / status bar | Low | Medium | Place snackbar as first child in `Column` inside `SafeArea`; margin accounts for status bar |
| `ValueListenableBuilder` double-build | Low | Low | `ConnectionSnackbar` uses single `setState` on consolidated state |

---

## 9. Approval Required

Please confirm:
1. **Visual design** — deep burgundy (`0xFF8B0000`) background, firebrick border, yellow action text, red warning icon
2. **Animation** — 200ms slide-down, 100ms slide-up, reduced-motion respect
3. **Behavior** — manual dismiss only; re-show on state transition for connection banners; never re-show for pair prompt
4. **Scope** — only `RootShell` integration, two new widget files, no other screens touched

Once approved, I will implement the two new widgets and update `RootShell`.