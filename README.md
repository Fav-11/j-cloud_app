# my_cloud_app

A new Flutter project.

## Getting Started

This project is a starting point for a Flutter application.

A few resources to get you started if this is your first Flutter project:

- [Learn Flutter](https://docs.flutter.dev/get-started/learn-flutter)
- [Write your first Flutter app](https://docs.flutter.dev/get-started/codelab)
- [Flutter learning resources](https://docs.flutter.dev/reference/learning-resources)

For help getting started with Flutter development, view the
[online documentation](https://docs.flutter.dev/), which offers tutorials,
samples, guidance on mobile development, and a full API reference.

## Pairing response contract (Package B / 2B-1R)

Read this before changing any initial-pairing or recovery code in
`lib/services/api_service.dart` or `lib/screens/pairing_screen.dart`.

**Rule 1 - classify by code, never by status number.** An initial pairing
response is classified by its stable `code` field *before* any HTTP status
fallback. A bare 409 means nothing on its own. `finishSecurePairing` and
`startSecurePairing` both follow this order.

**Rule 2 - `pairing_in_progress` is a busy state, not a removal.** It sets
`ApiService.lastPairInProgress` and nothing else. It must never set
reactivation, never produce removed-laptop text, and never trigger a second
request. The old `lastPairNeedsReactivation` flag was deleted outright so no
response can reach the reactivation prompt again; do not reintroduce a
409-to-reactivation mapping.

**Rule 3 - exactly one request per user action.** No code path retries after
any HTTP response (Decision 29). A lost response is not a retry trigger.

**Rule 4 - an unknown or uncoded 409 makes no state claim.** It is an honest
generic stop: no removal, no reactivation, no restart, no rollback, no success.

**Rule 5 - recovery keeps its own meaning.** `recovery_*` refusals keep the
existing Decision 25 / Recovery Step 3 handling and never reach the busy path.
The explicit user-chosen Resume path is unchanged and is never started
automatically.

### Current classification table

| Code | State set | UI |
|---|---|---|
| `pairing_in_progress` | `lastPairInProgress` | Busy branch: code field and "Start again" hidden, message "Another pairing step is still running. Wait a moment, then open this screen again.", only "Not now" offered |
| `pairing_session_ended` | restart | Start a new pairing; stale code cleared |
| `pairing_locked` | restart | Wait for the lockout |
| `pairing_code_changed` | restart | Read the new code on the laptop |
| `pairing_code_invalid` | restart | Ordinary wrong code |
| `app_update_required` | restart | Update required |
| `device_registered_to_other_account` | restart, named conflict | Named account conflict - never presented as removal |
| bare 400 | restart | Generic restart |
| unknown / uncoded 409 | none | Honest generic stop, no state claim |
| `recovery_*` | existing recovery handling | Unchanged |
| `online_unreachable` (503) | none | Unchanged |

### Tests

`test/package_b_pairing_outcomes_test.dart` owns this contract. Run it after
any change to pairing response handling:

```
flutter test test/package_b_pairing_outcomes_test.dart
```

It asserts: busy stops with one request and no reactivation; the
foreign-account conflict is named and never removal; an uncoded 409 makes no
removal, reactivation or restart claim; `pairing_session_ended` and
`pairing_code_invalid` stay distinct; a `recovery_*` refusal stays distinct
from busy; and the busy screen hides the code and offers only a safe exit.

Regression suites that must keep passing: `test/local_renewal_test.dart`,
`test/pairing_restart_test.dart`,
`test/secure_pairing_laptop_identity_test.dart`,
`test/pairing_recovery_test.dart`.

### Known limitations

- Installed builds that predate this change have no `pairing_in_progress`
  state and still collapse any 409 to reactivation. See
  `PAIRING_COMPATIBILITY_ROLLOUT.md` in the laptop repository for the E-3
  compatibility window and the client-version gate sequence.
- A second phone can no longer open its own independent session while a
  live one exists: Package C (laptop-wide single pairing transaction) is
  implemented and locally tested on the laptop, but it is not deployed. Until
  the laptop runs that build, the old independent-session behaviour remains.
- Physical-device verification of the busy message is still outstanding.

