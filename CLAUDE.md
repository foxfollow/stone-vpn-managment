# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Personal macOS Bash tooling to manage VPN tunnels from one place. Three backends:

- **WireGuard** via `wg-quick` (configs live in system paths, not the repo).
- **OpenVPN** via the Homebrew binary `/opt/homebrew/sbin/openvpn` — used instead of
  the OpenVPN Connect GUI because the brew CLI writes routes into the kernel correctly.
- **Defguard** via `defguard-client` (ships inside `Defguard.app`; NetworkExtension, no sudo).

`main-vpn-manager.sh` is the single entry point that dispatches to all of them (plus Cisco Secure Client via its own CLI). The
scripts have no build, no test framework, and no package — they run directly. `app/` holds the
native menubar app (StoneVPN Manager), which has its own build and tests (see its section).
GitHub repo: `foxfollow/stone-vpn-managment` ("StoneVPN Management"; the local folder still has the old
name). `README.md` is English (main), `README.uk.md` Ukrainian, `OPENVPN_CLI.md` Ukrainian; the app UI
is English + Ukrainian (String Catalogs, see "Localization"), CLI output is Ukrainian. This file is the
AI-facing reference.

## Project layout & purpose of each file

```
main-vpn-manager.sh   Central dispatcher. Commands: status | list | up <t|openvpn|cisco [host]|defguard [loc]>
                      | down [t|openvpn|cisco|defguard [loc]]
                      | cert <wg|openvpn> | dns [fix [servers] | split ...] | route | net [auto |
                      top <svc>] | help. WireGuard via wg-quick; "openvpn" and "cert"
                      delegate to scripts/*.sh.
README.md             User-facing overview + install/usage (English). README.uk.md = Ukrainian.
OPENVPN_CLI.md        Detailed OpenVPN reference (Ukrainian).
config.env.example    Template for config.env (committed).
config.env            Local defaults (LAN_GATEWAY, OVPN_USERNAME, RESTORE_DNS, DNS_SERVICES,
                      DEFGUARD_CLI, DISABLED_BACKENDS). GITIGNORED.
state.env             Auto-written last choices (LAST_GATEWAY, LAST_USERNAME). GITIGNORED.
auth.txt.example      Template for auth.txt (committed).
auth.txt              Optional default OpenVPN username, one line, chmod 600. GITIGNORED.
LICENSE               MIT license.
SECURITY.md           Personal-use disclaimer + secret-handling rules.
scripts/
  vpn-up.sh           OpenVPN connect: dynamic profile menu, optional login, route-fix.
  vpn-down.sh         OpenVPN disconnect: kill by PID file, fallback pkill -x openvpn.
  vpn-cert.sh         OpenVPN profile/cert management (list/add/replace-cert/delete).
  wg-cert.sh          WireGuard config management (list/generate/import/delete).
  fix-ovpnagent.sh    Restart the OpenVPN Connect agent daemon if its socket vanished.
  nuclear-clean-dns.sh   Force-clear DNS from Wi-Fi / iPhone USB + flush resolver.
  com.local.ovpnagent-watchdog.plist   LaunchDaemon watchdog for the agent socket.
docs/                 GitHub Pages site (branch main, /docs): index.html (EN) / index-ua.html,
                      installation(-ua).html, resources/site.{css,js} (mock UI, motion), appcast.xml
                      (Sparkle feed), RELEASING.md (one-time setup + how to cut a release).
                      git-release-hint-note.md — LOCAL, gitignored release cheat sheet (current
                      version/state, pre-flight checks); read it before cutting a release if present.
tools/render-screens.sh   site mockups → docs/resources/screens/{en,uk}/*.png + og-image.png (headless Chrome).
tools/check-localization.py   catalogs complete + no hard-coded Cyrillic in Swift (CI).
tools/coverage-to-sonar.sh    swift test coverage → Sonar generic XML.
.github/workflows/    ci.yml (bash syntax, localization check, swift test, unsigned build) · shellcheck.yml
                      · codeql.yml (swift, js, actions) · sonar.yml (SonarCloud; skips without SONAR_TOKEN,
                      passes MARKETING_VERSION as sonar.projectVersion) · release.yml (tag vX.Y.Z → release).
                      SonarCloud's new analysis scope ignores sonar.sources/sonar.tests and does not
                      recognise Swift tests: keep Tests/** in sonar.coverage.exclusions, or they count
                      as uncovered main code and fail the new-code coverage gate.
app/
  Makefile            build | install | test | test-ui | status (xcodebuild / swift test / background self-test).
  Packages/StoneVPNKit/  Local Swift package, no UI.
    Sources/StoneVPNCore/   Model/ Parsing/ System/ (Shell, SystemStore, StatusReader)
                            Actions/ Config/ (config.env, standalone dir) Backends/ (Cisco)
    Sources/StoneVPNShared/ PrivOp + HelperConst (XPC protocol, bundle ids).
    Tests/StoneVPNCoreTests/
  StoneVPNManager/
    StoneVPNManager.xcodeproj   synced groups; shared scheme StoneVPNManager.
    StoneVPNManager/   App/ (entry, AppModel, Prefs) Services/ (HelperClient)
                       Views/{Popover,Windows,Settings,Shared}/ Resources/ (Assets, AppIcon.icon)
    StoneVPNManagerHelper/   root daemon (Executor validates every PrivOp).
    Config/            Info.plist additions, launchd plist of the helper.
```

## app/ — StoneVPNManager (SwiftUI menubar app, macOS 26+)

Xcode project `app/StoneVPNManager/StoneVPNManager.xcodeproj` (file-system synchronized groups:
files dropped into a target folder are compiled automatically) + local package
`app/Packages/StoneVPNKit`. `make -C app build|install|test|status` (install → /Applications,
which SMAppService needs for the helper; test = `swift test` in the package).
- Targets: `StoneVPNManager` (app, LSUIElement, no sandbox, hardened runtime) embeds
  `StoneVPNManagerHelper` (tool, root daemon) into Contents/MacOS and
  `Config/com.foxfollow.stonevpnmanager.helper.plist` into Contents/Library/LaunchDaemons via
  Copy Files phases. Modules: `StoneVPNShared` (PrivOp XPC protocol, HelperConst ids),
  `StoneVPNCore` (Parse = 1:1 ports of the bash awk/sed, SystemStore = SCDynamicStore/getifaddrs
  instead of scutil/ifconfig, StatusReader, Actions, ConfigStore, Cisco). New app files go into
  the matching folder under `StoneVPNManager/StoneVPNManager/` — synced groups pick them up, no
  pbxproj edits. App icon: `Resources/AppIcon.icon` (Icon Composer; ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon).
- Bundle ids `com.foxfollow.stonevpnmanager` / `.helper`; changing them means changing
  HelperConst, the launchd plist and PRODUCT_BUNDLE_IDENTIFIER together. Repo path for
  config.env is baked into Info.plist (`StoneVPNRepoPath`) from build setting `STONEVPN_REPO_PATH = $(SRCROOT)/../..`.
- **Helper never execs arbitrary commands**: the app sends a Codable `PrivOp`, the helper
  validates every argument (WG paths inside WG dirs, IPs via inet_pton, service names against
  networksetup, kill only tunnel-proc PIDs) and accepts XPC only from the same Team ID — or, in
  ad-hoc builds (CI releases have no Team ID), only from the designated requirement (= cdhash) of the
  app bundle it lives in, re-read per connection (`clientRequirement()` in helper `main.swift`) **and**
  only from a process running from that very bundle (`peerBundle()`: audit token → `SecCodeCopyPath`).
  The path check matters because ad-hoc releases carry `disable-library-validation`: the cdhash covers
  only the main executable, so a copy of the bundle elsewhere (another user's home) with a patched
  Sparkle.framework would pass the requirement. Never
  fall back to a bare `identifier "…"`: anyone can `codesign -s - -i com.foxfollow.stonevpnmanager`, and
  `ovpnStart` runs openvpn with `--script-security 2` as root. Without
  the daemon, the same binary runs once as root via `osascript … with administrator privileges`
  (`--run-file`, request in a 600 temp file — passwords never in argv; always exits 0 so
  `do shell script` returns the JSON).
- **The code check says *what* connected, `Access` (helper, protocol v7) says *who***: any local user
  can launch the genuine /Applications bundle, and `ovpnStart` (root, `--script-security 2`) would run
  their profile's `up` script as root. So the daemon serves only its **owner** — a uid in root-owned
  `/Library/Application Support/StoneVPNManager/helper-access.json` — unless the owner chose
  `HelperAccessPolicy` admins/everyone (Settings → Helper → Access). The owner is recorded on the first
  XPC request from the uid that owns the enclosing bundle (brew cask / drag-install = the installing
  user; a root-owned bundle assigns nobody); `accessClaim` (take over) works only via `--run-file`, i.e.
  with the administrator password, which is never gated. A refused request returns `PrivResult.denied`:
  `HelperClient.isEnabled` turns false (background helper-only work stops, status reads return nil) and
  user actions fall back to the password prompt. `ovpnStart` also requires the profile to belong to the
  caller and hands openvpn a root copy (`/var/run/stonevpn/<id>.ovpn`, read via O_NOFOLLOW + fstat,
  `--cd` = original dir for relative files) so the path can't be swapped after the check; `<id>` = the
  profile basename, which is all `--config` parsing (app, CLI, vpn-down.sh) uses.
- **WG config paths in the helper go through `WGConfGuard`** (StoneVPNShared, helper protocol v5):
  path directly inside one of `WGPaths.dirs`, no `.`/`..`; the dir may be a symlink, but if it
  resolves outside `WGPaths.canonical` both dir and file must belong to the requesting uid (XPC
  `effectiveUserIdentifier` / owner of the `--run-file` request) — a brew dir swapped for a link
  to `/etc` is refused, `~/dotfiles/wireguard` works. File: not a symlink, regular, nlink 1.
  Read/delete go through the opened dir fd (`openat`/`unlinkat`, O_NOFOLLOW); wg-quick gets the
  resolved path. Don't "simplify" back to a realpath-prefix check: `realpath(wgDir)` of a swapped
  dir matches whatever it points at. This does not make a user-owned conf safe from its own
  `PostUp` (root) — same-user code can also replace brew's wg-quick; that is the accepted model.
- **Helper registration is per binary**: after the app is updated or rebuilt, launchd keeps the old
  registration and refuses to start the new helper binary (taskgated: "no eligible provisioning profiles"),
  XPC silently fails and every action falls back to the password prompt. The app stores the helper's cdhash
  at `register()` (UserDefaults `helperRegisteredHash`). It **never re-registers by itself**: registering
  starts whatever helper binary is in the (user-owned) bundle as root, so a swapped binary would become
  root silently — re-registration is always the user's "Reinstall Helper". A registered daemon that is
  outdated, unreachable, lost after an update (`helperWanted` but not registered) or awaiting approval →
  `helperProblem`: popover banner + notification with "Reinstall Helper" (category `helper`); a daemon
  owned by another user → `.notAllowed`, dismissable banner with "Take Over…", no notification. `HelperClient.onUnreachable` fires when XPC to an enabled
  daemon fails. The helper allowlists the client's `lang` (no paths into `<lang>.lproj`).
- **Status never prompts**: root-only reads go through `PrivilegedReader.readIfAvailable`,
  which returns nil unless the daemon is installed.
- **Everything external has a hard upper time bound** (`BoundedProcess` in StoneVPNShared, used by `Shell`
  and by the helper's `Executor.run`): the deadline covers stdin, output and exit; SIGTERM to the child's own
  process group → grace → SIGKILL. Don't go back to `readDataToEndOfFile` + `waitUntilExit`: EOF never comes while
  any descendant holds the pipe, SIGTERM can be ignored, and a timed-out command came back with **status 0**.
  Timeout ≠ answer: check `ShellResult.ok/timedOut` before reading absence into the output ("no route",
  "no session"). Helper: `PrivOp.budget` = one deadline for all commands of an op, mutating ops run one at a time
  (`Executor.perform`, 20 s queue, then "busy"); the app waits `replyDeadline` (> queue + budget). An XPC
  *timeout* means "result unknown" — never replayed through the password fallback (only *unreachable* is).
- **`refresh()` = a snapshot started after the call**, coalesced; diagnostics and background repairs run
  separately (`runDiagnostics`, one at a time) and never hold it — or Disconnect. Need their result →
  `refreshAndDiagnose()`. Backends are read in parallel; a silent client keeps its last known session with
  `Session.unconfirmed` (shown as "unknown", `state` unchanged, so no "tunnel dropped" and no repairs);
  `SlowCache` serves the old list and reloads in the background. A WG `.name` without its utun/.sock and an
  OpenVPN log whose utun is gone are not "up". Server names for the route check go through `HostResolver`
  (3 s for all, one getaddrinfo per host, last known address when DNS is dead).
- **Sleep/wake** (`AppModel+Power`): `networkEpoch` changes on sleep, wake and primary interface/router change —
  a background check started in another epoch must not apply its conclusion. After wake: health = unknown,
  snapshot at once ("Checking connections after sleep…"), diagnostics and repairs only once enN has an address
  and a primary exists for ~2 s (max 20 s). Background changes require `repairsAllowed` and use `quietActions`
  (never a password prompt). Tunnels are never reconnected automatically. Durations > 3 s and XPC failures:
  `log show --predicate 'subsystem == "com.foxfollow.stonevpnmanager"'` (no addresses, names or arguments there).
- **Test the app in the background, never in the user's way**: `make -C app test-ui` (low priority) runs the
  Debug build with `--test-mode --self-test build/selftest`: snapshot → simulated sleep/wake → PNGs of the
  windows (incognito), exit code = result. `--test-mode` alone keeps the windows open. In this mode (`TestMode`)
  windows sit one level *below* normal windows, nothing activates or notifies, there is no menu bar icon, prefs
  are a copy in a separate suite, and every change (helper ops, connect/disconnect, config, files) is refused —
  so it can run next to the installed app. A new `NSApp.activate()`, notification, panel or change that bypasses
  the helper needs a `TestMode.on` guard.
- **Interop with the CLI is deliberate**: OpenVPN is launched with exactly vpn-up.sh's flags and
  `/tmp/openvpn-<id>.{pid,log}` (log root:staff 640), config.env/state.env are shared.
- **Cisco connects in-app** through `CiscoDriver`: `vpn connect <host>` under a pty
  (`/usr/bin/script -q /dev/null …`), answering Group/Username/Password/banner prompts as they
  appear. A pty is required: over plain pipes (`vpn -s`) the password/second factor never reach
  the server → instant "Login failed", Duo push never starts. Duo prompts (Second Password,
  passcode, "Passcode or option") get the user's OTP or `push` / option `1`; after the password
  the driver waits up to 2 min for the phone approval (this head-end auto-pushes: Password →
  Connecting). **Pacing matters**: answer a prompt only after ~0.6 s of output silence — the
  client prints `Password:` before switching echo off with TCSAFLUSH (an instant answer is
  wiped → empty password → "Login failed" in <1 s), and a group change reloads the login form.
  Groups are answered by their menu number (`Group: [VPN1] 1`, as typed in the CLI); the name
  made the head-end fall back to another group. The group probe still uses `vpn -s`
  (no secrets involved) and stops at the first prompt. A group with browser (SAML/SSO) login
  makes the CLI print `The requested authentication type is not supported in AnyConnect CLI` and
  re-show the menu (under a pty; `vpn -s` prints only the error when it is the server's default
  group) — the probe then re-reads the menu under a pty and drops that group (`ssoGroup`), and the
  driver fails fast naming the other groups instead of answering Enter until the timeout.
  **One session at a time**: the agent holds a single Cisco session. Connecting to another host
  shows a warning + "Switch Session" in the Connect window (`ConnectRequest.ciscoSwitchFrom`,
  `Prefs.ciscoSame`: case and `:443` ignored); `perform` disconnects the live one explicitly
  first (marked in `stopping`, so no "tunnel dropped"). The group probe is skipped while any Cisco
  session is up. **MFA memory per host** (UserDefaults `ciscoMFA`): a Duo/OTP prompt or > 5 s of
  silence after the password (`mfaHold`, auto-push) = MFA; `false` is stored only after a successful
  connect. It only picks the "waiting" text — the Duo answers are unchanged. **Head-end-forced client
  update**: `Downloading Cisco Secure Client <ver>` → `Exiting. Upgrade in progress` ends the `vpn`
  run; the driver explains it (wait for the installer, connect again) instead of "vpn exited". Defaults come from
  Cisco's own prefs (`~/.vpn/.anyconnect`, `/opt/cisco/secureclient/vpn/.anyconnect_global`:
  DefaultUser/DefaultGroup/DefaultHostName + port from DefaultHostAddress).
  `defaultClientProfile.xml` is useless for custom ports — the head-end rewrites it on every
  connect — so custom hosts (`host:port`) and any seen live Cisco host are kept in the app
  (UserDefaults `ciscoHosts`). Writes to child stdin must ignore SIGPIPE (`vpn` exits on
  "Login failed"; an unguarded write killed the process).
- **Cancel in the Connect window aborts the attempt, not just the window** (`startConnect` /
  `cancelConnect`, also on the titlebar ✕ via `onDisappear`). A live `vpn connect` child is not an
  orphan, so `reapOrphans` never killed it and the next connect failed with "Another Cisco Secure Client
  application acquired it". Cancellation reaches the processes: `CiscoDriver.connect` (cancel flag
  polled in its loop → `stop()`), `defguard-client connect` via `Shell.runCancellable` (opt-in — plain
  `Shell.run` is never killed, so a cancelled debounce can't leave a half-built snapshot), `ovpnUp`
  stops its openvpn. `perform` then cleans up in a fresh Task (cancellation is inherited otherwise):
  WG/OpenVPN session down, Defguard `dgDown` unless Disconnected, Cisco `ciscoAbort(host:)` —
  disconnect only if the agent is connecting or connected to *this* host (a switch that never reached
  its disconnect keeps the old session).
- **Works without the repo**: `RepoConfig.load(explicitRepo:standalone:)` uses the CLI repo
  (sharedWithCLI) when found and not disabled, else `~/Library/Application Support/StoneVPNManager/`
  with the same config.env/state.env format. Switching to standalone copies the repo files once.
  Only "manage certs" (runs `main-vpn-manager.sh cert` in Terminal) needs the repo.
- **Auto DNS fix** (pref `autoDNSFix`, default off): DNS dead + no sessions, no foreign tunnels,
  no live utun → `runDNSFix()` by itself; helper-only (no password prompts), 2-minute cooldown.
- The "find devices on local networks" prompt is Local Network privacy, triggered by `dig` to a
  LAN resolver and `ping -b <iface>` / `curl --interface` probes (children are attributed to the
  app). `NSLocalNetworkUsageDescription` explains it; the grant is per signing identity + path,
  so Debug builds from DerivedData and the /Applications copy are asked separately.
- **Primary DNS switch** (`PrivOp.dnsOverride`, helper protocol v3): the helper publishes
  `State:/Network/Service/com.foxfollow.stonevpnmanager.dns/DNS` (`SupplementalMatchDomains [""]`)
  **and strips `""` from every other catch-all State DNS entry** (Cisco, Defguard…), keeping the
  originals in `State:/Network/StoneVPNManager/DisplacedDNS` (`CatchAllDNS` in StoneVPNShared).
  Why: configd sorts resolvers with `compareDomain` (Plugins/IPMonitor/dns-configuration.c), which
  returns "less" for *any* entry without a domain — so among several catch-all entries SearchOrder
  is ignored and insertion (hash) order of service IDs wins (observed: ours got order 104200 and
  sat behind Defguard; Cisco's "order 1" only ever won by luck). Being the *only* catch-all is the
  one deterministic way to be resolver #1. `dnsOverrideClear` puts `""` back (or removes the entry
  if its service lost IPv4/IPv6). If a VPN client re-asserts its entry (reconnect, new Defguard
  UUID), the app re-applies via the helper (≤6×/min, then one notification). Candidates = DNS of
  up tunnels: WG `DNS =` from the conf, Cisco `State:/…/com.cisco.anyconnect/DNS`, Defguard
  session DNS (brew openvpn applies no pushed DNS). The chosen candidate id is kept in
  UserDefaults `primaryDNSChoice`. The override is dropped when its tunnel goes down; it is
  excluded from `orphanDNS` in the app, but the CLI `dns fix` still treats it as an orphan.
- **DNS guard after WireGuard** (`DNSGuard` in StoneVPNCore, pref `dnsGuard`, default on): wg-quick
  writes the tunnel DNS into the *Setup* DNS of every service and does not always restore it
  (Wi-Fi left on a dead `10.x` resolver → next VPN's hostname doesn't resolve). The app keeps a
  baseline (UserDefaults `dnsBaseline`, service → servers, [] = DHCP), learned once a minute
  while no WG tunnel is up and the resolver answers; values containing a WG-conf `DNS =` address
  (`wgDNSSeen`, public resolvers excluded) are never learned. A WG session disappearing (any
  cause) arms a ~60 s watcher: services still holding tunnel DNS are bounced back to the baseline
  (fallback RESTORE_DNS, else DHCP) + orphans purged + flush; still dead after that → DNS Fix.
  `connect()` runs the same restore first (password prompt allowed — user action), then the doctor
  if no tunnel is up and DNS is dead, then warns if the endpoint host doesn't resolve. Background
  restores are helper-only. Only Setup is touched, so NE VPNs (Cisco/Defguard, State layer) are
  unaffected. While busy/guarding, a dead resolver shows as "busy", not "problem".
- **Stale Defguard MFA session** (`checkDefguardStale` in AppModel): if the Mac sleeps longer than
  the location's *Client disconnect threshold* (Defguard web UI), the gateway drops the MFA peer, but
  NE keeps showing Connected. Every 90 s the adapter logs `ConnectionExpired` and the session goes
  reasserting → connected; traffic and the tunnel DNS are black-holed, and since Defguard DNS is
  catch-all, *all* DNS dies. Detection: the session's DNS is dead + `]: status changed to reasserting`
  for that location name in `log show` (nesessionmanager, sudo-free, ~1.5 s; the adapter's own lines
  don't name the location) after our last connect, older than 15 s; no DNS in the session → ≥2
  reasserting events. Then: status `.stale`, red icon, banner + "Оновити" (MFA → asks only for the
  TOTP; perform quits Defguard.app, `dgDown`, `dgUp`), and a DNS failover via the helper's
  `dnsOverride` to a live candidate / the primary service DNS. It is undone once the session is
  renewed or gone. DNS Fix does not help here and says so.
- **Cisco deletes other tunnels' routes** (`AppModel+NERoutes`, helper protocol v8 `routeNetAdd`).
  vpnagentd "automatically corrects the routing table" on every change and removes routes of other
  interfaces into networks it considers its own (split-include) — log: `Routing table - fixed - deleted
  route … <net> <mask> … utunN`. Defguard (NE) then stays Connected with only its scoped default: its
  traffic and DNS (often the primary DNS) go out en0 and die, and NE never re-adds the routes, even after
  Cisco disconnects (ClearVPN looked guilty but only held the default). Detection: the session's IPv4
  `AdditionalRoutes` from `scutil --nc status` (`Parse.ncStatusRoutes` → `Session.declaredRoutes`) vs
  the kernel table (`Parse.missingRoutes`, scoped rows ignored); who deleted — `log show` for vpnagentd
  — in a background Task, off the refresh path, with the window starting at the session's connect /
  the problem's first sighting, not hours back (`Parse.ciscoDeletedRoutes`); until it answers no
  auto re-add while Cisco is up. Cisco up and confirmed → red banner "Disconnect Cisco"
  (re-adding would just be deleted again, so no fight); otherwise re-added via the helper
  (`route add -net <net> -interface utunN`; the helper accepts only a live utun/ipsec with IPv4 and
  prefixes /8–/32) at most every 30 s — in the background only via `quietActions` when `helperQuiet`, or by the banner's "Restore Routes" (password without the
  helper). The DNS-problem banner is suppressed meanwhile (Fix DNS would not help). CLI: `status`
  prints "маршрути стерто", `route restore` re-adds them. Under `pipefail` never pipe into `grep -q`
  for membership — its early exit (SIGPIPE) makes the pipeline fail.
  Cisco deletes such a route in the *same millisecond* it appears (`sudo route add` included), so the
  banner offers a choice: **"Prefer Defguard"** (`prefs.tunnelPriority`, per Defguard profileKey) or
  "Disconnect Cisco". Prefer = **local proxy** (`TunnelProxy` + `ProxyPlan` in StoneVPNCore, in the app
  process, no root): SOCKS5 / SOCKS4a / HTTP CONNECT + `GET /stonevpn.pac` on `127.0.0.1:<prefs.proxyPort,
  default 47080, +9 if busy>`. Connections to the tunnel's domains / declared nets are opened with
  `requiredLocalEndpoint` = the tunnel's IPv4 — the kernel then routes them *scoped* via that utun's scoped
  default, past Cisco's table; names in the tunnel's domains are resolved by an A query to the tunnel's DNS
  sent from the same address; everything else goes direct. Domains = split rules pointing at the tunnel's
  DNS + `prefs.tunnelDomains` (Routes → Decisions). The PAC (domains, IP literals, and `dnsResolve` →
  `isInNet` for the nets; rest DIRECT; `?v=<hash>` so browsers reload it) is made system-wide by
  `PrivOp.proxyPAC` (helper protocol v10, `ProxyPAC` in StoneVPNShared): global proxies come from the
  *primary* service, so the helper writes PAC keys into `State:/Network/Service/<primary>/Proxies` (NE/IKEv2
  primaries like ClearVPN have one) and, if `State:/Network/Global/Proxies` doesn't pick it up within ~1.5 s,
  into Setup via `networksetup -setautoproxyurl`. Originals (never our own URL — `ProxyPAC.strippingOurs`)
  go to the **root-owned file** `ProxyPAC.backupFile` (`/Library/Application Support/StoneVPNManager/
  proxy-backup.plist`, 0600; the Setup change survives a reboot, so the copy must too — a State-only copy
  left a permanent dead PAC); `HelperConst.proxyDisplacedKey` is only an indicator for the app.
  `proxyPAC(nil)` restores them and then *sweeps* any PAC of ours left without a copy (State and Setup).
  A network with its own proxy (`ProxyPAC.isForeign`: foreign PAC or manual HTTP/HTTPS/SOCKS) is left
  alone — the helper refuses, the app keeps the proxy for apps pointed at it and says so in the banner.
  The PAC lists `SOCKS5 …; SOCKS …; DIRECT` (a stale PAC after a quit falls back to direct), is served
  only with a loopback `Host` and without `Origin`/`Sec-Fetch-*` (no DNS rebinding / `<script>` reads),
  with `nosniff`. Cleared: on quit (`releaseProxyOnQuit`, helper only), on disconnect of Cisco or of the
  *last* preferred Defguard (password allowed), in the background when nothing needs it. Priority applies
  as soon as the user preferred the location and Cisco is up — no wait for the vpnagentd log (after a
  relaunch it isn't confirmed yet). A version-only change of the PAC URL (`?v=`) on the same port still
  counts as steered. The listener must not set `allowLocalEndpointReuse`; `start` runs off the main actor;
  the tunnel-DNS UDP socket is `connect()`ed (only the server's replies). Only
  `http://127.0.0.1:<port>/stonevpn.pac[?v=hex]` is accepted. CLI tools: `ALL_PROXY=socks5h://127.0.0.1:<port>`,
  ssh `ProxyCommand nc -X 5 -x …`. Any local process (any uid) can use the proxy while it runs — same
  reach as binding the tunnel address itself. Live check without
  UI: `STONEVPN_PROXY_LIVE="<src>|<dns>|<net>,<net>|<domain>|<https url>" swift test --filter TunnelProxyLive`.
  **Why not pf** (tried, diagnosed live, removed): `route-to` + `nat` to the tunnel address does steer the
  packets, but (1) Cisco's anchor `cisco.anyconnect.vpn` comes *before* `com.apple/*` in /etc/pf.conf and
  passes port 53 on its utun with `quick`, and (2) TCP replies after reverse nat on an NE utun are dropped
  as `discarded for bad checksums` (`hwcksum_rx=0` doesn't help) — only ICMP survives.
  **Defguard DNS is not dead here**: its resolver has `if_index` = its utun, mDNSResponder sends scoped
  queries, and scoped routing by source address reaches it — so `dnsProbeSources` probes NE tunnels'
  DNS with `dig -b <tunnel IP>`. The primary-DNS override for a Defguard/Cisco candidate carries
  `InterfaceName` (`dnsOverride(iface:)`, `scopedIface`) so it stays scoped; `/etc/resolver` files can't be
  scoped, so `splitCarried` doesn't count the DNS of a session in `neRouteIssues` (auto split parks them).
- **ClearVPN in IKEv2 mode is `ipsec0`, not a utun** (personal VPN, no Setup service — only a UUID
  State service, so it is labelled via the running app: `StatusReader.foreignVPNApp`). Everything that
  meant "tunnel interface" goes through `Parse.isTunnelIface` (utun|ipsec). It owns a real `default`
  (not 0/1) and a *non*-supplemental DNS, so a catch-all Defguard DNS still wins resolver #1.
- **Route issues (`AppModel+Routes`)**: a server of one of *our* up sessions whose best non-scoped
  route is another tunnel's full default (`Parse.fullTunnelCapture`, plen ≤ 1; specific routes =
  deliberate VPN-in-VPN, ignored) → `routeIssues`, yellow "?" icon, banner + notification with
  actions (category `route`, `NotificationHandler`). "Погодити" = `routeDecisions[profileKey|owner|net:<router MAC>]
  = keep`; "напряму" = `direct`: `-host <server> <LAN gw>` now and automatically later (helper only),
  tracked in `directRoutes` and removed once its gateway is not on-link. Decisions are per local
  network: the id is the router MAC from `ARPResolvedHardwareAddress` in the Wi-Fi service's State IPv4
  (`SystemStore.lanNetwork`) — *not* netstat's ARP rows (hidden from child processes without Local
  Network permission) and not the SSID (redacted without Location). Old keys without `net:` migrate to
  the current network. Check host routes in the netstat table, not `route -n get <ip>` (it returns a
  cloned IFSCOPE entry without STATIC). Allowed foreign VPNs
  (`allowedForeign`) don't turn the icon purple. DNS picker also offers the foreign VPN's DNS,
  Cloudflare and a custom list (`customDNS`), all via the same `dnsOverride`.
- **Split rules are editable** (`splitReplace`: write new + remove old in one batch) and checked:
  a server that equals a local interface address (the tunnel's own IP instead of its DNS) or a
  "domain" without a dot that looks like an interface name (`utun3`) gets a warning.
- **A split rule must not catch the VPN's own servers → Automatic split DNS** (`AppModel+AutoSplit`,
  pref `autoSplitDNS`, default on; CLI `AUTO_SPLIT_DNS`, default 1). `example.com → 10.x` (the tunnel's
  DNS) also catches `vpn.example.com` and the Defguard instance/proxy: while the tunnel is down 10.x is
  silent, getaddrinfo hangs (~30 s), Defguard.app shows "One or more external services are
  unavailable" (MFA start goes through the proxy) and `defguard-client connect` hangs. `dig` still
  resolves (it asks the global resolver directly, ignoring /etc/resolver) — test with `curl`/`dscacheutil`.
  App: managed rules (UserDefaults `managedSplit`, domain → servers) live in /etc/resolver only while
  a live tunnel carries one of their servers (`splitCarried`: the server is the DNS of one of *our* up
  sessions, or `Parse.tunnelCarries` = a *specific* route via utun/ipsec; another VPN's full tunnel —
  default, 0/1+128/1 — does not count). `Parse.autoSplitPlan` → apply / park / adopt / update / drop.
  Park only when the rule's DNS really fails a probe (`autoSplitProbeTargets` → `probeAll`): a LAN DNS
  on 10.x/192.168.x that answers stays. Adopt only an unmanaged rule that catches a VPN server
  (`vpnServerHosts`, `splitCoveredServers`: all servers private) *and* whose DNS is silent, and never a
  domain in `manualSplit` (saved with "Only while its tunnel is up" unchecked). `parkedSplit` = what
  the app itself lifted: a managed file that vanished otherwise is a user `dns split rm` → drop; a file
  whose servers changed (CLI `dns split add`) → take its servers (never overwrite with the stored copy).
  Turning the setting off writes parked rules back as plain rules, then forgets managed/parked.
  Reconciled on every refresh — background only via `quietActions` (`QuietRunner`: XPC only, never the
  osascript password fallback) when `helperQuiet` (enabled, current version, no `helperProblem`), 5 min
  backoff after a failure — and in `connect()` *before* the dead-route purge, after a Defguard renew's
  down and after a successful connect (password allowed). `checkEndpointResolves` refuses only when the
  catching rule's DNS is private and fails a probe; otherwise a toast. CLI has no daemon: `split_prepare`
  in `dg_up`/`cisco_up`/WG `up` (Endpoint read via `sudo` when the conf is root 600) removes trap rules
  whose nameservers fail `dns_probe`, `split_unpark` writes them back right after the connect attempt
  (success or not) and on EXIT; with AUTO_SPLIT_DNS=0 → `split_trap_check` refuses.
  `vpn-up.sh` (OpenVPN) does not do this.
- **Cmd+Tab while a window is open** (`AppSwitcherPolicy`, pref `showInAppSwitcher`, default on):
  the app switcher only lists `.regular` apps, which always also get a Dock icon — there is no
  public API for one without the other. So the policy flips to `.regular` while a titled non-panel
  window (Profiles/Settings/Connect) is visible and back to `.accessory` after the last one closes
  (checked on the next runloop turn — `willClose` fires while the window is still visible).
  Every such window gets `.moveToActiveSpace` + `.fullScreenAuxiliary`: otherwise the flip to
  `.regular` + `activate()` switched the user to the Space where the window last lived (or to a
  separate desktop when opened over a full-screen app) just to type a 2FA code.
- **Profile files are managed in-app** (`OvpnFiles` in StoneVPNCore): OpenVPN import (new ms-id),
  replace *this* file (whole .ovpn or one inline `<cert>/<key>/<ca>/tls-*` block, old copy →
  `<id>.ovpn.bak`), delete → Trash; the profiles dir is user-owned, no helper. WireGuard delete goes
  through `PrivOp.wgDelete` (helper protocol v4; refused while `/var/run/wireguard/<name>.name`
  exists). Never match the target by `remote`: several profiles share one server (different
  logins/certs) — that is how the old `vpn-cert.sh` replaced the wrong file. `vpn-cert.sh` menus
  print to stderr because `pick_profile` is called inside `$(...)`.
- Per-profile settings (alias, favourite, route-fix policy ask/LAN/fixed/off) live in UserDefaults;
  route-fix defaults: OpenVPN = ask, WireGuard = off.
- Logins are remembered per VPN (pref `rememberUser`): OpenVPN in `ProfileSettings.lastUsername`,
  Cisco per host in UserDefaults `ciscoUsers`/`ciscoGroups` (key = lowercased host incl. port).
  A profile with no saved login falls back to OVPN_USERNAME/auth.txt — never to the shared
  `LAST_USERNAME` (still written to state.env for the CLI); Cisco's own DefaultUser/Group are used
  only when its DefaultHostName is the same host.
- **Releases & updates** (`docs/RELEASING.md`): tag `vX.Y.Z` → `release.yml` builds unsigned with
  `STONEVPN_UPDATES=YES`, empty `STONEVPN_REPO_PATH` and `SPARKLE_PUBLIC_KEY` from the repo variable,
  ad-hoc signs with the hardened runtime (Sparkle.framework deep → helper with `--identifier
  com.foxfollow.stonevpnmanager.helper` → app with `Config/AdHocRelease.entitlements`), checks the app
  launches (`--dump-status`), zips, Sparkle-signs and verifies the signature against the built `SUPublicEDKey` (openssl),
  prepends an item to `docs/appcast.xml` (notes from its `<new>` block — never put a literal `<new>`
  in a comment there, the sed range would start in it), creates the GitHub release, inserts that item
  into `main`'s *current* appcast (never overwrites it; drops `main`'s `<new>` block only if it is the
  one the tag consumed), bumps `version`/`sha256` of `Casks/stone-vpn-manager.rb` in
  `foxfollow/homebrew-stone` (deploy key `HOMEBREW_TAP_DEPLOY_KEY`, PAT `HOMEBREW_TAP_TOKEN` fallback).
  **Hardened runtime is required**: without it `DYLD_INSERT_LIBRARIES` runs code inside the app, past
  the helper's cdhash pin. With it, library validation refuses the ad-hoc Sparkle.framework ("different
  Team IDs" — ad-hoc code has none) and dyld aborts at launch; the entitlements file lifts only
  `disable-library-validation`. Never add `allow-dyld-environment-variables`.
  Tag must equal `MARKETING_VERSION`; `CURRENT_PROJECT_VERSION` must exceed the newest appcast build.
  Sparkle (`Updater.swift`, SPM 2.10.x; the pinned `sign_update` checksum in release.yml must match)
  only starts when Info.plist `StoneVPNUpdates` = YES — local Team-signed builds keep it off, since an
  ad-hoc release can't replace them. Landing mockups use only RFC 5737 IPs / example.* hosts.
- **Localization** (EN development language + uk): String Catalogs — app `Resources/Localizable.xcstrings`,
  `InfoPlist.xcstrings`, `Helper.xcstrings` (manual entries: the helper target has no resources; the app
  bundle carries the table and the helper reads `<lang>.lproj/Helper.strings` from it), StoneVPNCore
  `Resources/Localizable.xcstrings` (`bundle: .module`). Source strings are English; Ukrainian plurals
  need one/few/many/other, multi-argument plurals use substitutions. The language override
  (`AppLanguage`) writes `AppleLanguages` in the app domain + relaunch. `Locale.current` ignores the
  per-app language → views get `.environment(\.locale, .app)` and counted strings `locale: .app`.
  The helper answers in the client's language: `PrivRequest{op, lang}` (helper protocol v6; the client
  sends the envelope only to a daemon ≥ 6), thread-local language, PIDs/uids interpolated as `String`
  (no digit grouping). No new UI text in Ukrainian: `python3 tools/check-localization.py` (CI) fails on
  untranslated keys, mismatched specifiers/plural categories and hard-coded Cyrillic
  (`// l10n-ignore`, `// l10n-ignore-file` for deliberate cases). `STRING_CATALOG_GENERATE_SYMBOLS = NO`.
- **Settings** (`Views/Settings/`): `NavigationSplitView` with pages grouped App / VPN / Network / System
  (`SettingsNavigation.swift`) and a sidebar search over `SettingsSearchIndex` (localized titles + English
  and Ukrainian keywords, config.env keys). **A new setting needs an index entry and
  `.settingsAnchor("<id>")` on its row** — the search opens the page, scrolls to the anchor, highlights it.
- **Incognito mode** (`App/Incognito.swift`, `Redactor` in StoneVPNCore): Option-click on the menubar icon
  (PopoverView `onAppear` reads `NSEvent.modifierFlags` — MenuBarExtra exposes no click) toggles it; a strip
  on top of the popover says so and has "Turn Off". In memory only, never persisted. Display-only: views
  pass sensitive strings through `redact(_:)` / `model.shown(profile)` (and `notify` masks notifications);
  actions and prefs keep the real values. `Redactor` maps each real value to a stable fake for the session:
  IPv4 → 10.x (private, nets keep the prefix) / RFC 5737 (public), IPv6 → 2001:db8::, MAC → 00:00:5e:00:53:xx,
  domains → `<generic label or host-a>.example.{com,net,org}`, `/Users/<login>` → `/Users/me`; public
  resolvers, loopback, 0/1, file names (`config.env`) and reverse-DNS ids stay. Text fields that would show a
  real value (Cisco host, gateway, ConfigField, tunnel domains) become read-only text, the split-rule edit button hides.
  **New UI that shows a host, IP, path or server-derived text must go through `redact`.**
- Debug parity check without UI: `make -C app status` (= `--dump-status`) vs
  `./main-vpn-manager.sh status`.
- `NetService` clashes with Foundation's — the model type is `NetworkService`.

## How to test the scripts

There are no unit tests. Validate changes like this:

- **Syntax check (no side effects):** `bash -n main-vpn-manager.sh` and the same for each
  `scripts/*.sh`.
- **Sudo-free smoke tests:** `./main-vpn-manager.sh help`, `list`, and `status` all run
  without root and without touching network state — use them to verify parsing/dispatch.
  (`status`/`down` may prompt for `sudo` only if an active WireGuard runtime dir is
  root-readable-only; see below.)
- **`shellcheck scripts/*.sh main-vpn-manager.sh`** if available.
- **Real connect/disconnect** (`up`/`down`) changes routing and needs `sudo` — only run
  when you actually intend to alter the user's network; prefer asking first.

## Architecture & non-obvious facts

- **WireGuard tunnel detection (macOS-specific).** `wg-quick up <name>` writes the tunnel
  name into `/var/run/wireguard/<utunN>.name`. `main-vpn-manager.sh` reads those files to
  map config name → live interface for `status`. That dir / those files may be root-owned,
  so `wg_active_map()` reads sudo-free first and only falls back to `sudo` when the dir is
  genuinely inaccessible (it deliberately avoids a sudo prompt when the dir is just empty).
- **`wg-quick up/down` is passed a full `.conf` path** when found (`wg_target()`), so tunnels
  in any of the three search dirs work, not only `/etc/wireguard`.
- **OpenVPN scripts resolve repo root from their own location:** `vpn-up.sh` computes
  `REPO_ROOT="$SCRIPT_DIR/.."` to find `auth.txt`. If you move scripts around, keep this
  relationship (scripts live one level under the repo root).
- **Login is optional and auto-detected.** `vpn-up.sh` prompts for user/pass only if the
  chosen profile has a bare `auth-user-pass` line. Default username precedence: `state.env`
  LAST_USERNAME → `config.env` OVPN_USERNAME → `auth.txt` first line; overridable or skippable
  per connect. When needed it writes a temp `/tmp/ovpn-auth.XXXXXX` (user+OTP) for
  `--auth-user-pass` and deletes it once up (and via an EXIT trap). OTP is never stored.
- **Route fix (`vpn-up.sh`) is per-connection, not hardcoded.** On some LANs macOS routes the
  VPN server out the wrong interface; the script can force `-host` routes via a gateway. The
  gateway is prompted each connect (default `state.env` LAST_GATEWAY → `config.env`
  LAN_GATEWAY), can be overridden/skipped, and is remembered. Target hosts are derived from the
  chosen profile's `remote` line(s) — nothing network-specific is committed.
  Hosts reachable through *another* tunnel (VPN-in-VPN, `tunnel_iface_for`: longest-prefix
  match over `netstat -rn`, ignoring our own stale `-host` route via the gateway and utun
  default/def1 routes) are skipped and the stale host route is removed — forcing them via
  the LAN gateway sends the handshake out en0 and it times out (`TLS key negotiation failed`).
- **Route-fix host routes outlive the network they were made in.** They are never removed on
  `down`; after switching Wi-Fi the `-host <server> <old gw>` route points at a gateway that is
  not on-link → *every* VPN to that server dies (Cisco "Unable to contact", the group probe times
  out) — OpenVPN and Cisco share server IPs here. "Dead" = static HOST+GATEWAY route whose gateway
  itself is reached via a gateway (`route -n get <gw>` has GATEWAY). Purged before every connect:
  app `purgeDeadHostRoutes` (all backends + the Cisco group probe), CLI `purge_dead_host_route`
  (`cisco_up`) and inline in `vpn-up.sh`.
- **Cisco connect capability is exclusive.** An orphaned `vpn -s` / `script … vpn` (ppid 1, our
  uid — left when a child ignored SIGTERM) holds it → "Connect capability is unavailable. Another
  Cisco Secure Client application acquired it". `CiscoDriver.reapOrphans` kills those before
  probe/connect; `stop()` escalates to SIGKILL.
- **OpenVPN profile menu is dynamic** in `vpn-up.sh` — built by scanning the profiles dir and
  reading each `remote` line (no hardcoded filenames/hosts). Profiles live in
  `~/Library/Application Support/OpenVPN Connect/profiles/` (shared with the GUI, named by
  ms-timestamp); override the dir via `config.env` OVPN_PROFILES_DIR.
- **Local config/state.** `vpn-up.sh` sources `config.env` (optional defaults) and `state.env`
  (written via the inline `set_state KEY VAL` helper, which rewrites one key). Both gitignored;
  `state.env` is created on first connect. `main-vpn-manager.sh` also sources `config.env`.
- **DNS restore after `down`.** `wg-quick` can leave a dead WG DNS after teardown, so `cmd_down`
  calls `restore_dns()`: if `config.env` RESTORE_DNS is non-empty it `dns_bounce()`es each
  service in the `DNS_SERVICES` array (default `Wi-Fi`), then purges orphaned resolvers and
  flushes. Empty RESTORE_DNS = DNS left untouched.
- **`dns` command (`cmd_dns`).** Interactive audit: lists every enabled network service
  (`networksetup -listallnetworkservices`, skipping `*`-disabled) with its current DNS, then
  sets a chosen DNS (default `RESTORE_DNS`) on selected services or `all`. Complements the
  automatic `restore_dns()` for interfaces not in `DNS_SERVICES` (Ethernet/USB LAN, etc.).
  It also prints the *effective* resolver (`dns_global_servers`) and the primary service,
  because per-service DNS in the list is often not what the resolver actually uses.

- **macOS DNS has two layers, and `networksetup` only touches the weaker one.**
  `Setup:/Network/Service/<uuid>/DNS` = preferences (what `networksetup -setdnsservers`
  writes). `State:/Network/Service/<uuid>/DNS` = runtime, written directly by
  NetworkExtension VPNs (ClearVPN, FortiClient). **State beats Setup.** So setting DNS on a
  VPN service via `networksetup` is a silent no-op while the extension holds its State entry.
  Ground truth is `State:/Network/Global/DNS` (`scutil`), never `-getdnsservers`.

- **SystemConfiguration only recomputes global DNS on a *real value change*.** Writing the
  same DNS a service already has produces no notification, so a stale global resolver left by
  a dead tunnel survives. Hence `dns_bounce()`: `-setdnsservers <svc> empty` then the real
  value — two genuine transitions. This is the whole reason the old `restore_dns()` and
  `cmd_dns` appeared to "succeed" while `ping` still hung.

- **`dns fix` (`cmd_dns_fix`) is a three-case doctor** for "VPN broke DNS, ping hangs with no
  output". It probes every effective resolver (`dns_probe`: `dig +time=2 +tries=1`, `nslookup`
  fallback, neither → assume alive). Cases: (1) healthy — resolver answers, no orphans → touch
  nothing, no sudo; (2) dead tunnel left a stale resolver → purge orphans (State `DNS` key
  without State `IPv4`, not primary — `dns_orphan_uuids`) and bounce a *real* service (falls
  back to `DNS_SERVICES` when the primary maps to no networksetup service); (3) primary is a
  *live but broken* VPN utun — see next bullet. It always re-probes at the end and reports
  failure honestly instead of printing success.

- **A live-but-broken NE VPN black-holes everything; no DNS edit can fix it.** When a
  NetworkExtension tunnel (ClearVPN) is primary, it owns both the default route and State DNS.
  If its in-tunnel resolvers (10.1.0.x) don't answer, *all* traffic dies — including other VPN
  clients' control channels (observed: Cisco Secure Client "Unable to contact <head-end>"
  purely because ClearVPN held the route; after reboot Cisco connected fine). Bouncing Wi-Fi
  while the VPN stays primary changes nothing — `dns fix` case 3 instead lists candidate
  tunnel-owner processes and offers to `sudo kill` them, then repairs DNS normally.
  `vpn_tunnel_procs` uses `pgrep -fl` (`ps | grep` would match its own grep — the user's grep
  is aliased to ugrep, whose argv contains the pattern) over `SystemExtensions/` paths matching
  vpn|wireguard|tunnel|anyconnect plus Cisco's `vpnagentd`, excluding ClearVPN's
  `security-monitor`; repo-managed `openvpn`/`wireguard-go` are deliberately not matched (they
  go through `down`). `scutil --nc stop` is not an option: ClearVPN's sessions show `(Invalid)`
  in `scutil --nc list` even while its tunnel is up.

- **Liveness checks on root processes must use `ps -p`, not `kill -0`.** Without root,
  `kill -0 <pid>` returns EPERM for a *live* root-owned process, so a "still alive → kill -9"
  escalation silently never fires. All NE extensions run as root.

- **macOS picks the primary interface by *service order*, not by reachability.** The
  highest-ordered service that has an IPv4 address *with a router* wins — a USB-Ethernet
  plugged into a router with no uplink therefore steals the default route from Wi-Fi
  (gateway present, internet absent). `cmd_net` lists services in order with a real
  per-interface reachability probe (`net_iface_online`: `ping -c1 -W 1200 -b <dev>` to
  1.1.1.1/8.8.8.8, then `curl --interface` to captive.apple.com — ICMP is filtered on some
  LANs), marks the primary, and can reorder. `net auto` = "primary has no internet → put
  the highest service that does on top". Fixing this with `route change default` is
  pointless: `configd` rewrites the route on the next network-state change; only the
  service order is persistent. `networksetup -ordernetworkservices` needs the **full**
  service list (partial list → "parameters were not valid"), so `net_apply_top` re-emits
  every name, disabled ones included.

- **`route -n get default` and `State:/Network/Global/IPv4` can disagree.** With two
  default routes (scoped `UGScIg` + unscoped) `route get` may report the non-primary
  interface. `cmd_route` uses the routing table (what packets actually do); `cmd_net`/
  `dns_primary_iface` use the global state (what SystemConfiguration considers primary).
  Both are needed — do not "unify" them.

- **`cmd_route`'s "no conflict" verdict now includes a liveness probe.** A physical default
  can be just as dead as a VPN one; without the probe the old code cheerfully printed
  "Конфлікту немає" while nothing resolved. It ends with `net_first_online` and points at
  `net auto`.

- **`route` also lists every VPN route** (`route_vpn_table`): per live utun (has IPv4) all
  `netstat -rn` entries through it, labelled by `utun_owner` — WireGuard via
  `/var/run/wireguard/<utunN>.sock` (world-visible; the `<name>.name` file is often root 400,
  so the name is shown only when readable or when exactly one tunnel exists), OpenVPN via
  `ovpn_state`, third-party (Cisco/ClearVPN) via the `State:/Network/Service/*/IPv4` entry whose
  `InterfaceName` matches. Plus static `/32` gateway routes on physical ifaces = route-fix
  host routes to VPN servers.

- **`status` prints a "Мережа:" block first** (primary service + effective resolver) — that,
  not the utun list, is what shows a foreign VPN owning the network.

- **`scutil` always exits 0** — even on `Permission denied`. A successful `remove` prints
  nothing, so `dns_purge_orphans()` treats *any* output as failure. Never check `$?` there.

- **A network service with an empty `Device:` in `networksetup -listnetworkserviceorder` is a
  VPN service** (NE or IPSec) — that's how `svc_is_vpn()` flags rows whose DNS is controlled
  by the tunnel itself. Real interfaces always report a BSD device (`en0`, `bridge0`, …).

- **Cisco Secure Client overrides the global resolver without being primary.** It writes
  `State:/Network/Service/com.cisco.anyconnect/DNS` as a *Supplemental* config with order 1
  (`__CONFIGURATION_ID__` in `State:/Network/Global/DNS` names it — `dns_global_owner`),
  listing its own servers (8.8.8.8) *before* the pre-existing WG DNS. macOS moves to the
  next nameserver only on timeout, not NXDOMAIN, so WG-internal names stop resolving while
  IPs still work. Not fixable via networksetup or by reordering; the durable fix is
  `/etc/resolver/<domain>` (`dns split add`), which neither Cisco nor wg-quick touch.
  `down` detects a live Cisco session via `vpn -s state` (its daemons run 24/7, so process
  presence means nothing) and disconnects it via the same CLI.

- **`networksetup -getdnsservers` shows the WG DNS on *every* service while a WG tunnel is
  up** — wg-quick's darwin backend sets it on all services and restores them on `down`.
  That's expected, not a leak.

- **`scripts/nuclear-clean-dns.sh` is superseded by `dns fix`.** It only ever worked by
  accident: setting Wi-Fi to `empty` is a real change, which forced the recompute. It still
  hardcodes Wi-Fi / iPhone USB and leaves DNS empty.

- **utun parsing in `cmd_status` must reset the interface name on every interface header.**
  Most utuns carry only link-local IPv6; an awk that keeps the last-seen utun name until it
  finds an `inet` line will attribute the *next* interface's IPv4 to that utun (utun0 showing
  en0's address). A utun with no IPv4 is not a live tunnel.
- **`wg-cert.sh` mirrors `vpn-cert.sh`'s UX** for WireGuard: list / generate keypair
  (`wg genkey|pubkey`, optional `wg genpsk`) + scaffold `.conf` from a template / import an
  existing `.conf` / delete. Writes to the wg system dirs via `sudo` (chmod 600); tunnel names
  are validated against wg-quick's `[a-zA-Z0-9_=+.-]{1,15}` interface-name rule.
- **Multiple OpenVPN tunnels can run at once** (one per profile). Running instances are
  discovered from the process table (`pgrep -x openvpn` + `--config` in `ps -o command=`),
  not from PID files, so legacy/foreign launches are visible too; `vpn-down.sh [all|<id>|<PID>]`
  stops one/all/menu. Same profile twice is refused.
  A live process ≠ a live tunnel (it may loop on TLS retries). `ovpn_state` parses the
  instance's log (path from `--log` in its argv): `Initialization Sequence Completed` after
  the last restart → up + `Opened utun device utunN`; otherwise connecting + last error.
  `vpn-up.sh` makes the log `root:staff 640` so `status` reads it sudo-free; legacy/foreign
  logs (root 600) fall back to `sudo -n`, else "стан невідомий". `status` then lists the
  utun's live routes (`iface_routes`).
- **State files:** per profile — PID `/tmp/openvpn-<id>.pid`, log `/tmp/openvpn-<id>.log`
  (`<id>` = profile basename). `vpn-up.sh` polls the log
  for `Initialization Sequence Completed` (success) vs `AUTH_FAILED`/`fatal error`.
- **Defguard on macOS is a NetworkExtension, not wg-quick.** System extension
  `net.defguard.VPNExtension` runs 24/7 (process presence means nothing). Each location is a
  VPN network service (`Hardware Port: net.defguard`, Setup `Interface/SubType net.defguard`).
  Live state: `scutil --nc list` lines tagged `[VPN:net.defguard]` (`dg_sessions`, real
  Connected/Connecting/Disconnecting — unlike ClearVPN's `(Invalid)`). utun/address/DNS:
  `scutil --nc status <uuid>` (`dg_info`), sudo-free. **Not** the State store: the live tunnel
  writes `State:/Network/Service/<different uuid>` with no Setup entry and no link to the
  session UUID; and `defguard-client status --json` reports `"interface": ""` on macOS.
  `utun_owner` therefore matches utun → session via `dg_info`. Never print raw
  `scutil --nc show <uuid>` — it contains the tunnel's `privateKey`.
- **Defguard DNS is Supplemental with MatchDomains `[""]`** → it is resolver #1 for all domains
  while up (like Cisco). `__CONFIGURATION_ID__` names the runtime UUID, so `dns_owner_hint`
  resolves UUID owners whose State DNS `InterfaceName` is a utun via `utun_owner`.
- **`defguard-client` must be exec'd by its real in-bundle path.** NetworkExtension derives the
  app bundle from the exec path; via a symlink (`/opt/homebrew/bin`) it can't find the provider
  → `Failed to save tunnel configuration … to system settings` (log: `NEVPNErrorDomain Code=1
  "Missing plugin type"`). Non-MFA locations still connect (the previously saved profile stays valid); MFA
  locations then fail with `WireGuardError error 8` (observed; presumably the post-MFA session
  key never reaches the profile).
  `dg_cli` prefers the bundle path and `realpath`s symlinks. The CLI prints `Connected to …`
  even when the tunnel then dies, so `dg_up` waits on the session state (`dg_wait`).
  Connect/disconnect via the CLI (shares the GUI's DB, handles MFA prompts itself), but
  **`disconnect` judges by its own DB, not NE**: for an expired MFA session (NE still Connected)
  it prints `'X' is not currently connected` with **exit 0** and sends no stop — the toggle "did
  nothing". So `dg_down` / `Actions.dgDown` verify `scutil --nc list` afterwards and fall back to
  `scutil --nc stop <uuid>` (also the no-CLI path), then wait for Disconnected. After `down`, Defguard (like
  Cisco) restores its own DNS → `dns_flush` only, not `restore_dns` (`down_is_foreign`).
  Bare names in `up`/`down` go to Defguard only when no WG config/active WG tunnel has that name.
- **`DISABLED_BACKENDS` (config.env or env) turns backends off entirely**: wireguard | openvpn |
  defguard | cisco (aliases wg/ovpn/dg/anyconnect, space- or comma-separated; default empty =
  all on). A disabled backend is neither shown nor *probed* — every status/list/down-menu
  block, `utun_owner` probe and the `net` Defguard label is gated by `backend_on`; explicit
  `up`/`down`/`cert` for it die via `backend_need`. `status`/`list` print what is off.
  It's a string, not an array, because `/bin/bash` is 3.2 and an empty array under `set -u`
  is "unbound". Unknown names warn (`backends_validate`) instead of silently doing nothing.
- **Cisco connect goes through its CLI** (`cisco_up`: `vpn connect <host>`, interactive — the
  `vpn` binary prompts for group/user/password/banner itself; nothing is stored). Hosts come
  from `vpn -s hosts` (`cisco_hosts`, may include `:port` — compare hosts sans port). The GUI
  (`/Applications/Cisco/Cisco Secure Client.app`) and the CLI can't both drive the agent (known
  AnyConnect behaviour, not yet reproduced here), so `cisco_up` offers to quit the GUI first (`osascript quit`); the tunnel lives in `vpnagentd`.
- **A running Defguard GUI kills CLI-started MFA sessions.** Observed on 2.1.0: ~300 ms after
  the CLI's session reaches Connected, nesessionmanager logs `stop command from
  defguard-client[<GUI pid>] with reason 1`, and the GUI pops its own TOTP prompt (then
  reconnects itself if you enter it). Non-MFA locations are left alone. `dg_gui_pid` finds the
  GUI as the bundle binary with *no* args (`pgrep -fx`); `dg_up` warns before spending a code
  and re-checks the session 2 s after Connected. An empty MFA code in the CLI is simply sent and
  rejected (`MFA rejected: unauthorized`) — there is no hand-off to the GUI. Diagnose with
  `/usr/bin/log show … 'eventMessage CONTAINS "<location>"'` (zsh's builtin `log` shadows it).
  In `dns fix` case 3, a Defguard-owned primary utun is disconnected via the CLI instead of
  killing processes (`fix_kill_tunnel_procs` is the generic NE path).
- **`iface_routes` hides scoped defaults' meaning unless labelled**: NE tunnels always add a
  scoped `default` (flag `I`) — shown as `default (scoped)`; cloned host entries (`W`),
  multicast and broadcast are dropped.
- **The ovpnagent watchdog is a separate concern** from the brew-CLI connection path: the
  plist + `fix-ovpnagent.sh` keep the *GUI* agent's socket alive and are independent.

## Cautions

- **TOP RULE: only anonymized data in git, on GitHub and on the landing.** No emails, client / VPN
  head-end hostnames or domains, internal or client IPs, logins, people's names, real profile or
  Defguard location names, router MACs or Claude session URLs, anywhere: files, tests, code
  comments, commit messages, PR / issue titles, bodies and comments, release notes, `docs/`.
  Placeholders only: `vpn-a.example.com`, RFC 5737 IPs (192.0.2.x, 198.51.100.x, 203.0.113.x),
  `user@example.com`, `SSO-GROUP`. Describe a bug by its shape ("a head-end with a custom port"),
  not by the server it happened on. What shows up in screenshots, logs, `defaults read`, `vpn -s`
  or `scutil` output stays in the chat. Re-read every commit message, diff and PR text for it
  before committing or publishing: commit messages can only be fixed by rewriting history, and
  GitHub keeps PR refs and edit history.
- **Do not change WireGuard system paths.** `wg-quick` expects configs in its standard dirs
  (`/etc/wireguard`, `/usr/local/etc/wireguard`, `/opt/homebrew/etc/wireguard`); the manager
  searches those. Don't relocate configs into the repo or rewrite these paths.
- **Never commit secrets.** `auth.txt`, `config.env`, `state.env`, `*.key`, `*.conf`,
  `*.ovpn`/`*.ovpn.bak`, WG keys (`privatekey`/`publickey`/`*.psk`), `secrets/`, `.env` are
  gitignored (logins / private keys / embedded certs / network details). Commit the `*.example`
  templates, not the real files.
- **Permissions / privileges.** `up`/`down` and live status need root: creating the tun
  interface and `wg-quick` require `sudo` (or membership in the `wheel` group). Read-only
  `help`/`list` (and basic `status`) do not.
```
