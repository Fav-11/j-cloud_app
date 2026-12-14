# Remote transport pairing gate and relay → Quick Tunnel fallback — design record

**Owner request, 2026-12-13.** Two tasks, investigated first and approved for
implementation:

1. Confirm whether the three fixes in `RELAY_TRANSFER_UI_LATENCY_FIX.md`
   (relay repo) also apply to Quick Tunnel transfers.
2. A fresh install that signs in but is **not paired** with the laptop was
   observed connecting over the Quick Tunnel when the laptop was on the phone's
   hotspot. No connection should be established before pairing, and automatic
   priority must be LAN → relay → Quick Tunnel with fallback.

Everything below is in the phone working copy only. Nothing is committed,
deployed or built for release, and no schema change is involved.

---

## 1. Findings (evidence)

### 1.1 Task 1 — the three relay fixes against the Quick Tunnel

| Finding | Mechanism | Quick Tunnel |
|---|---|---|
| A — data requests time out during a transfer | App-side `dataRequestTimeout` (45 s busy / 15 s idle) used by every laptop read | **Applies and is already active.** Transport-agnostic; `lib/services/api_service.dart:729-741`, call sites `:4681`, `:7421`, `:7502`, `:7846`, `:8510`, `:8612`; `beginLaptopTransfer()` `:8030` / `finally` `:8278`. |
| B — no download progress | The phone's loopback proxy re-emitted the response without `Content-Length` (`relay_service.dart:887-890`) | **Not applicable.** No loopback hop: the phone calls `<tunnel>/api/v1/files/download` with a bare client (`api_service.dart:8026`, `:8077`), and the laptop answers with `FileResponse` (`server.py:10542-10548`), which sets `Content-Length`. |
| C — jank on the UI isolate | Relay mux: `List<int>` copies + `removeRange`, a cipher per 16 KB envelope, unconditional prints | **No per-frame Dart work in a tunnel download.** The mux/E2E wrapper is only `_pooled` (`api_service.dart:2598`, `:9353+`); the download client bypasses it. |

The tunnel's own analogue of A is **not** app-side: on the laptop,
`require_subscription_access` forces a live, unbounded, fail-closed subscription
fetch for every Cloudflare request (`server.py:6190-6215`,
`get_online_subscription_status(force=True, fail_closed=True)` at `:5754+`),
while relay traffic is exempt via `X-JCloud-Relay`
(`relay_client.py:1866`, `server.py:6190`). During a saturated tunnel upload
those checks serialise and contend with the file. Changing that is a
laptop-server, security-sensitive decision and is **out of scope here**.

Also confirmed: the manual Quick Tunnel tile used to call the relay-first
lookup, so a "Quick Tunnel" transfer could silently be a relay transfer. That
ambiguity is removed by this change.

### 1.2 Task 2 — why an unpaired phone connected

1. Step 3 of `_resolveActiveUrlUnlocked()` (remote) ran for any signed-in
   Premium account with **no pairing condition** (`api_service.dart:2055-2082`).
   Steps 1–2 are pin-gated (`:1687-1694`; init drops a LAN address without a
   pin at `:1193-1200`).
2. `_fetchRemoteAddress()` opened a relay session first and otherwise took
   `tunnel_url` plus `tunnel_e2e_key` from `/api/v1/devices`
   (`api_service.dart:1278-1320`). The backend issues those to any
   account-authenticated phone (`online_backend.py:5901-5943`, key at `:8916`)
   — no laptop-pairing test.
3. `/api/v1/health` is public by design (`server.py:5255-5268`), so it answered
   200 to the unpaired phone; `_checkHealth()` then made the app commit
   `_connectionMode = 'remote'` and mark a method connected
   (`api_service.dart:2088-2122`). `_markMethodConnected` maps an `https` URL to
   the Quick Tunnel tile (`:2359-2370`).
4. `ConnectionScreen` only asked about pairing **after** connecting
   (`connection_screen.dart:98`, `:108-137`), and left the transport up on
   `pairingInvalidated`.
5. Retries/resume re-ran the resolve with no user action
   (`main.dart:120,130`; `connectivity_service.dart:216-220`, `:256-268`,
   `:379-390`, `:431-448`).
6. Data endpoints still returned 401 without the laptop session
   (`require_auth`, `server.py:2410-2437`), so the harm was the false
   "connected" state and pre-pairing issuance of the tunnel E2E key.

Priority was relay-first inside the one lookup (`api_service.dart:1278-1301`)
then tunnel (`:1301-1335`), but: a relay URL that failed its health check went
straight to offline with no tunnel attempt (`:2088-2121`); the manual Quick
Tunnel tile could use the relay; and neither transport required pairing.

---

## 2. Design

### 2.1 Pairing is a precondition

`_remoteTransportAllowed` = the phone holds a laptop session token
(`hasLaptopToken`). The token is the pairing credential the laptop enforces;
`init()` already uses the TLS pin for the LAN address. A pin-only requirement
is rejected: it would strand a phone whose token survived but whose pin did not.

Enforced in `_relayRemoteAddress()`, `_fetchTunnelAddress()` and `_tryRelay()`.
`_resolveActiveUrlUnlocked()` returns offline before the remote step when it is
false, so no relay session is opened, no device list is read for the tunnel,
and no E2E key is installed.

### 2.2 Candidates, not one lookup

- `_relayRemoteAddress()` — the existing `RelayService.ensureRelayBaseUrl()`
  call, with the existing "relay traffic is not HTTP-E2E" key clearing.
- `_fetchTunnelAddress()` — the `/api/v1/devices` lookup and tunnel key/epoch
  install (the old tunnel half of `_fetchRemoteAddress`).
- Resolution: relay → health check → tunnel → health check. The first healthy
  candidate is committed with the existing side effects. `_remoteAddress` and
  the `remote_address` preference are written only **after** a successful
  commit, so a dead relay loopback URL is no longer persisted.
- If the tunnel is committed after a relay attempt, `RelayService.shutdown()`
  runs after the commit — mirroring the existing LAN rule — but only when
  `!hasActiveLaptopTransfer`. Transport is never switched while a transfer is
  in flight.
- `_tryQuickTunnel()` now uses `_fetchTunnelAddress()` only, so the tile's
  transport matches its label.
- The duplicate `_markMethodConnected('remote')` call is removed.
- `_exportBaseUrl()` / `checkExportSupport()` use `_fetchTunnelAddress()`
  directly. The laptop refuses exports that are not Cloudflare requests
  (`server.py:13760-13780`), and the old relay-first lookup could never return
  an `https` URL while relay was active; this is the correct lookup for that
  flow.

### 2.3 Connection screen

An unpaired phone shows `pairingInvalidated` **before** the
`isOffline → connectionFailed` branch. The existing copy ("This phone is not
paired with a laptop yet", "Pair now", "Continue without pairing") is accurate
whether or not the laptop is reachable, so no new state or wording is added.
The temporary/verification distinction is unchanged for phones that hold a
token.

### 2.4 Security argument

The gate only removes reachability from a phone with no laptop session; it
grants nothing and relaxes no TLS, bearer, relay-secret or entitlement check.
A stolen account token can no longer open a relay session or collect the
tunnel E2E key without the laptop pairing.

### 2.5 Rejected

- Backend-side gate: wider blast radius, deployment needed, and the phone would
  still create a relay session.
- Keeping the pre-pairing tunnel to decide "is the laptop reachable": pairing
  state does not depend on reachability, and the pairing screen explains the
  next step.
- Gating only in `ConnectionScreen`: the retry timer and resume hook bypass it.

---

## 3. Verification

New `test/remote_transport_pairing_gate_test.dart` covers: unpaired remote is
refused with no relay ensure and no tunnel probe; paired relay wins; failed
relay falls back to the tunnel and tears the relay down; no switch during a
transfer; manual Quick Tunnel is tunnel-only; unpaired manual selection is
refused; the connection screen shows pairing, not "connection failed".

Also run: `flutter analyze`, the new suite, `connection_screen_state_test`,
`connection_screen_redesign_probe_test`, `lan_recovery_test`,
`continue_offline_test`, `pairing_restart_test`, `relay_transfer_latency_test`,
`download_resume_test`, `upload_resume_test`, then the full suite.

**Not verifiable here:** no live laptop, phone, relay or tunnel. The gate and
the fallback order are proven with the scripted-client suites only. The
laptop's forced entitlement check during tunnel transfers is source-level
evidence, unmeasured. The 60 ms relay figure still has no after-measurement.
