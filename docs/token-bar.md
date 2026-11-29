---
summary: "Token Bar: the fork's Dock panels, how to build, test, package and verify them."
read_when:
  - Working on the Dock panels, widgets, or capacity advice
  - Packaging or installing Token Bar
  - Merging upstream CodexBar into the fork
---

# Token Bar

Token Bar is a fork of [CodexBar](https://github.com/steipete/CodexBar). It keeps everything CodexBar does and adds
two floating panels beside the macOS Dock:

- **Usage panel** (after the Dock by default): session quota on the left, weekly on the right, one row per
  provider. Clicking it opens CodexBar's own usage menu above the panel.
- **Widget strip** (the Dock's other end): CPU, memory, GPU, temperature, network, battery, calendar, clock, disk
  and volume. Each is optional and ranked in **Settings → Dock**; when the Dock grows, the lowest-ranked widgets
  hide first.

It also records memory and disk history and, after a week, says whether more memory or storage would help
("Is this Mac enough?").

## Where the code lives

The fork is kept additive so `upstream/main` stays mergeable.

| Path | What it is |
| --- | --- |
| `Sources/TokenBarDock` | AppKit-only module with no package dependencies: panels, placement math, widgets, system readers, calendar, capacity advisor. |
| `Sources/TokenBarDockDemo` | Runs the panels with sample usage data, for checking layout without the full app. |
| `Sources/CodexBar/TokenBar` | The app-side glue: coordinator, shared settings object, Settings pane, app name. |
| `Tests/TokenBarDockTests` | Swift Testing suites for the module. |

Hooks in upstream files, to re-check after every upstream merge:

- `Package.swift`: the `TokenBarDock` targets, and the app's dependency on the module.
- `Sources/CodexBar/CodexbarApp.swift`: `startTokenBarDock`.
- `Sources/CodexBar/Settings/PreferencesView.swift`, `PreferencesSidebar.swift`, `PreferencesSelection.swift`: the
  `.dock` settings pane.
- `Sources/CodexBar/StatusItem/StatusItemMenu.swift`: `onCancelTracking`, so a usage menu the Dock panel opened can
  tell a deliberate close from one nobody asked for.
- `PreferencesAboutPane.swift`, `ShareStatsCardView.swift`, `StatusItemController.swift`: `AppBrand.name` in place of
  the hard-coded app name.
- `README.md`: the fork notice at the very top. Everything below it is upstream's README, unchanged.
- `.gitignore`: `Token Bar.app/` and exported signing identities (`*.p12`, `*.pfx`).
- `Sources/CodexBarCore/Providers/Claude/ClaudeOAuth/ClaudeOAuthKeychainPromptMode.swift` and
  `ClaudeOAuthCredentials.swift`: a rebranded build declares its defaults domain in Info.plist
  (`CodexBarDefaultsDomain`). Without this the app saves Claude sign-in consent in its own domain but reads it
  from CodexBar's. The declaration counts only when it equals the bundle identifier of the app that holds the
  real, symlink-resolved executable, and never for identifiers in upstream's namespace; the launch path cannot
  select it. The consent revocation marker deliberately stays in `com.steipete.codexbar` for every build,
  because it guards a Keychain cache all builds share.

## Build and test

Full Xcode is required for the app target (the SwiftUI macro plugins are not in Command Line Tools).

```bash
swift build --disable-sandbox --product CodexBar      # the app, debug
Scripts/tokenbar_dock_test.sh                         # the module's tests; also works without Xcode
swift run --disable-sandbox TokenBarDockDemo          # panels with sample usage; see the file header for flags
```

`swiftformat` and `swiftlint` are not installed on the original development Mac, so `make check` has not been run
against the fork's code.

## Package and install

```bash
Scripts/package_tokenbar.sh release
```

This wraps upstream's `Scripts/package_app.sh`, then rebrands the result as `Token Bar.app` in the repository
root: bundle identifier `dev.tokenbar.TokenBar`, version 1.0, its own app-group prefix, no widget extension, and
user-facing "CodexBar" text renamed. Technical names such as `CodexBarCLI` and repository URLs are left alone.

The rebrand and signing happen in a staging directory under `.build`. Only after the staged bundle passes every
check does it replace `Token Bar.app` in a single atomic swap, so a failed or interrupted run leaves the previous
package untouched. The checks are: a strict deep signature verification, the designated requirement (bundle
identifier and certificate fingerprint), the Info.plist postconditions (bundle identifier, version, build,
`CodexBarDefaultsDomain`, the Calendar usage description, no `SUFeedURL`, automatic update checks and updates
off), and the signed app-group entitlement. Only `Localizable.strings` and `Localizable.stringsdict` in the app's
own resource bundles are renamed; symlinks and paths that resolve elsewhere are skipped, each table is validated
after parsing, and each file is replaced atomically.

The default signer is the local self-signed **Token Bar Dev** identity in the login keychain. Set
`TOKENBAR_IDENTITY` to an exact certificate name or its 40-character SHA-1 fingerprint; a name must match exactly
one fingerprint, and the script stops if two certificates share it. A stable signature lets Keychain and
Accessibility grants survive rebuilds. `TOKENBAR_IDENTITY=-` selects ad-hoc signing.

### Signing on your own Mac

Token Bar has no prebuilt download, so each Mac that builds it signs it with its own identity. Two choices:

- **A self-signed certificate (recommended).** In Keychain Access choose Keychain Access → Certificate Assistant →
  Create a Certificate, name it `Token Bar Dev`, set Identity Type to Self-Signed Root and Certificate Type to
  Code Signing, and create it in the login keychain. The packaging script then finds it by name. Because the
  signature stays the same across rebuilds, the Accessibility and Keychain permissions you grant survive them.
- **Ad-hoc signing.** `TOKENBAR_IDENTITY=- Scripts/package_tokenbar.sh release` needs no certificate, but macOS
  treats every rebuild as a new app and asks for the permissions again.

Either way the app only runs unchallenged on the Mac that built it. Giving other people a download that opens
without a Gatekeeper warning needs an Apple Developer ID certificate and notarization, which this repository
does not set up. Never commit an exported identity (`.p12`); `.gitignore` excludes them.

Hardened Runtime is off for the local package. The Token Bar Dev certificate has no Team ID, and with
`--options runtime` library validation makes dyld refuse the embedded Sparkle framework before the app reaches
`main` ("mapping process and mapped file (non-platform) have different Team IDs"). Turning library validation off
with an entitlement lets it start, but the runtime would then also need the calendars and Apple Events
entitlements, and that startup path has no isolated check. Enable it with a signing identity that has a Team ID.

`TOKENBAR_SKIP_BUILD=1` reuses the repository's `CodexBar.app`, or a bundle at `TOKENBAR_INPUT_APP`. Before
re-signing, the script verifies the input's existing code seal, its CodexBar bundle metadata, and that the app,
helpers, and Sparkle executables are Mach-O files of the expected type. An ad-hoc seal proves integrity, not
origin, so use a build you made.

`TOKENBAR_BUNDLE_ID` accepts dot-separated ASCII letters, digits, and hyphens. `TOKENBAR_VERSION` and
`TOKENBAR_BUILD` accept one to three dot-separated decimal components. `TOKENBAR_GROUP_PREFIX` accepts ten
uppercase ASCII letters or digits. The script signs exactly the app group the runtime (`AppGroupSupport`) derives
for the packaged bundle: the signature's Team ID, or `TOKENBAR_GROUP_PREFIX` for a teamless signature, then
`.com.steipete.codexbar`, plus `.debug` when the bundle identifier contains `.debug`. Whether macOS grants a
teamless signature that group container is not verified.

`Scripts/test_package_tokenbar.sh` exercises the checks against a synthetic bundle with stubbed `codesign`,
`security`, and `otool`, so it needs no certificate and makes no Keychain access.

Install by replacing `/Applications/Token Bar.app` with the built bundle and relaunching.

## Verify on a running app

```bash
Scripts/tokenbar_verify.sh wait-visible 300
Scripts/tokenbar_verify.sh capture /tmp/dock.png
Scripts/tokenbar_verify.sh click usage /tmp/usage-menu.png --timeout 6
```

The panels are borderless, non-activating windows. They do not appear in the accessibility tree and ignore events
posted directly to the process, so the tool sends real clicks; the pointer jumps briefly and returns. The panels
hide with the Dock in full-screen Spaces and on a locked screen, which is why `wait-visible` exits with code 2
if they stay hidden. `click` and `context-menu` check the exact window ID, owner, and topmost window at the panel's
center immediately before posting the click. If the original panel moved away from that point, is covered, or is
off-display, the tool exits with code 4.

Both commands wait up to 6 seconds for a new Token Bar menu window and print `timeToOpenMs`, measured from mouse-up
to the first observation. `--timeout seconds` overrides the wait. A timeout exits with code 3. `click` sends Escape
only while the newly opened menu is still verified as the current menu. `context-menu` invokes a unique, enabled,
case-insensitive title-prefix match through Accessibility. If the menu or item cannot be verified, the tool exits
with code 7.

`capture <out.png> [usage|widgets]` uses the usage panel's display by default and frames the Dock and panels on that
display. Menu screenshots are also clamped to the clicked panel's display. Screenshot failures exit with code 5.

### Tracing panel clicks

To find out why a click on a panel opened no menu, turn on the click trace:

```bash
defaults write dev.tokenbar.TokenBar tokenBarDockClickTracing -bool true    # off: -bool false, or delete the key
```

The setting is checked on every click, so no relaunch is needed. Each step of the click path is appended to
`~/Library/Logs/Token Bar/dock-click-trace.log` with a timestamp and the milliseconds since the previous step:
mouse down and up (with how long each event waited), the click callback, the menu lookup (whether a menu came back
and how many menus CodexBar believed were open), `menu.update()`, the measured menu size, and the `popUp` call and
its result. The file keeps its last 300 lines and holds no usage figures, account names, or calendar text. The setting
lives in the app's own defaults domain, so a build with another bundle identifier needs that identifier instead.

## Things that will surprise you

- **Shared state with CodexBar.** Token Bar reads the same provider config (`~/.config/codexbar/config.json`) and
  history folder. Running both apps doubles the polling.
- **Claude sign-in.** The OAuth source reads Claude Code's Keychain item. macOS asks the user to approve that
  read, and only a manual refresh (right-click a panel → Refresh Now) raises the prompt.
- **Temperature** comes from private IOKit sensor calls, looked up at runtime. If a future macOS removes them,
  only that reading disappears.
- **Network download** can read low: on some Macs the Wi-Fi interface reports no received bytes, so the widget
  falls back to the tunnel interface's counters. When neither counts while upload traffic moves, the widget shows
  "–" and the menu says "unavailable" rather than 0 KB/s.
- **Widget sampling** reads only the sensors the widgets on screen need, and stops while the displays sleep, the
  screen is locked, the user session is switched away, or the strip is hidden (full-screen Spaces). A strip of
  clocks and the calendar reads no sensor. The widget menu takes a full reading and runs `ps` in the background
  when it opens.
- **Calendar access** is never requested at launch, although the Calendar widget is on by default. The system
  prompt appears when the user turns the widget on, or chooses "Allow Calendar Access…" in the widget menu. Calendar
  data is read only while the widget is on screen.
- **Capacity history** is stored at `~/Library/Application Support/Token Bar/capacity-history.json` (folder 0700,
  file 0600, tightened at launch). The first reading after launch is saved within seconds, then every ten
  readings, on quit, and on SIGTERM; `SIGKILL` or a crash can lose up to ten minutes. Failed saves are retried and
  logged by the `token-bar-capacity` logger with the failing step and errno. If Clear History cannot delete
  everything, it keeps the whole history, says so in Settings, and logs the errno. Swap traffic is recorded per
  hour since this change; older history has only allocated swap, which counts toward advice only under pressure.
- **The process is named `CodexBar`.** Upstream's `pkill -x CodexBar` (AGENTS.md, `Scripts/compile_and_run.sh`)
  also ends a running Token Bar. To stop only Token Bar, match its path:
  `pkill -f "Token Bar.app/Contents/MacOS/CodexBar"`. Never give `pkill -f` a short pattern: `-f` matches the whole
  command line, so `cat` matches everything under `/Applications`.
