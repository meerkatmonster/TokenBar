<!--
  Public README for the Best Dock Energy fork. GitHub shows `.github/README.md` in preference to the root README.md
  (https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/about-readmes),
  so upstream CodexBar's root README stays untouched. Links start with "/" so they resolve from the repository root.
  Renaming: the product name appears only as "Best Dock Energy" (and the repository path meerkatmonster/best-dock-energy).
  "BDE" is at most an informal nickname, never the product name.
-->

<img src="/docs/token-bar-icon.png" alt="Best Dock Energy's icon: a smiling gold coin on a red bar stool" width="96" height="96" align="right" />

# Best Dock Energy

**Your AI coding limits, beside the macOS Dock.** Best Dock Energy shows how much of your Claude, Codex and other AI plans
you have left in two small panels next to the Dock, plus an optional strip of system widgets (CPU, memory,
temperature, network, calendar and more). If you use [Orca](https://orca.dev), it also shows how many of your agents
are working or waiting for you.

Best Dock Energy is an **unofficial fork of [CodexBar](https://github.com/steipete/CodexBar)** by Peter Steinberger
(MIT License). It keeps what CodexBar does in the menu bar and adds the Dock panels. It is not affiliated with,
endorsed by or supported by CodexBar or its author: please report Best Dock Energy problems here, not upstream.

<!-- TODO(coordinator): add a screenshot of the Dock panels here, saved under docs/ with a name that does not
     include the product name (for example docs/screenshots/dock-panels.png). Use synthetic or your own usage data,
     and keep provider logos out of it: no marketing image should carry another company's marks. Then replace this
     comment with: ![The usage panel and widget strip beside the Dock](/docs/screenshots/dock-panels.png) -->

## Requirements

- macOS 14 (Sonoma) or later, on Apple silicon or Intel.
- For Claude usage: [Claude Code](https://code.claude.com) installed and signed in (`claude`).
- For Codex usage: the [Codex CLI](https://developers.openai.com/codex) installed and signed in (`codex`).
- Other providers need their own account, set up in Settings → Providers.

## Install

1. Download the latest `.dmg` from [Releases](https://github.com/meerkatmonster/best-dock-energy/releases/latest).
   You can check it against the `SHA256SUMS.txt` file on the same page: download both into one folder, then run
   `shasum -a 256 -c --ignore-missing SHA256SUMS.txt` there.
2. Open the disk image and drag **Best Dock Energy** into **Applications**.
3. Open Best Dock Energy from Applications. macOS asks whether to open an app downloaded from the Internet; choose
   **Open**. Best Dock Energy lives in the menu bar and beside the Dock; it has no Dock icon of its own.

Best Dock Energy does not update itself. To update, quit it, download the new version and replace the app in Applications.

### What it asks permission for, and why

| Permission | When | Why |
| --- | --- | --- |
| **Notifications** | At first launch | To tell you when a quota is running low or has reset. You can decline. |
| **Accessibility** | Once, at first launch | To read where the Dock's ends are, so the panels sit right beside it as it grows and shrinks. Without it the panels park in the screen corners. If you turn on Agent sessions and click a session, it also uses Accessibility to bring that session's window to the front; otherwise it does not use it to read or control other apps. |
| **Calendars** | Only when you turn the Calendar widget on or choose **Allow Calendar Access…** in it | To show your next event. Events are read only while the widget is on screen, and never leave your Mac. |
| **Automation** (Terminal or your chosen terminal app) | Only when you pick a menu action that runs a command, such as signing in | To open your terminal with that command. |
| **Keychain** | Only if you choose a sign-in source that reads another app's saved sign-in or a browser's cookies (see below) | macOS asks you before Best Dock Energy can read that item. |

Best Dock Energy does not ask for Screen Recording, location, contacts, the camera or the microphone. (Reading Safari's
cookies, for a provider whose cookie source you set to Automatic, needs Full Disk Access, which you would have to
grant yourself in System Settings.)

## How it gets your usage

By default Best Dock Energy asks the tools you already use:

- **Claude**: it runs your own `claude` command and reads its `/usage` screen.
- **Codex**: it asks your own `codex` command.

**No saved sign-in is used to reach a provider until you turn it on.** By default it reads only your Codex account's
email and plan from `~/.codex/auth.json`, on your Mac, to label the account; it never sends that file's tokens anywhere
unless you choose Codex's OAuth source. It does not read Claude Code's saved sign-in unless you choose such a source,
never renews Claude Code's sign-in token, and does not turn on by itself any provider that would read one. Other sources are still there, off until you pick them in
Settings → Providers:

- **Claude: OAuth API or Web (browser cookies); Codex: OAuth API; OpenAI web extras (ChatGPT cookies).** These read
  a saved sign-in or a browser session and call the provider's **unofficial, undocumented** endpoints. Anthropic's
  and OpenAI's terms restrict third-party use of account credentials and automated access, so using them **may break
  without notice or put your account at risk**. With Codex's OAuth source Best Dock Energy may also renew Codex's saved
  sign-in at OpenAI. Settings shows a warning next to each one. Use them at your own risk.
- **API keys** you paste (for example an Anthropic Admin API key) use the provider's documented API.

- **Gemini and Antigravity** stay off until you turn them on, even when their tools are installed (CodexBar turns
  them on by itself). Once on, Gemini reads the Gemini CLI's saved sign-in, or your browser's Google cookies, and can
  renew that sign-in on the Gemini CLI's behalf; Antigravity reads the Antigravity app's local session and saved
  Google sign-in. Settings shows a warning on their usage source.

## Privacy, in short

- **Nothing is sent to the developer.** No analytics, tracking, crash reporting or update checks.
- Best Dock Energy talks **directly** to the services you use (Anthropic, OpenAI, Google and any other provider you turn on)
  with your own sign-in, to fetch your usage. Their privacy policies apply to those requests.
- By default it also checks the public **status pages** of the providers you use (for example
  `status.openai.com`); turn that off in Settings → General.
- Everything else stays on your Mac: settings, usage history, temperature history, calendar events and the Orca
  agent list.

The full statement, with every service and file, is in **[PRIVACY.md](/PRIVACY.md)**.

## Orca agents and Pause All Agents

When [Orca](https://orca.dev) is installed, the usage panel counts your Orca agents (working, waiting for you,
failed) by reading Orca's local runtime on your Mac, using the local access token Orca keeps for it. It reads
states, times and workspace names, never your prompts or replies. Choose an agent to open it in Orca.

**Pause All Agents** freezes the processes of Orca's Claude Code and Codex agents (so they stop using CPU) until you
resume them. It only ever runs when you choose it, shows what it will freeze first, and resumes them if Best Dock Energy
quits or crashes. Pausing can interrupt work: a reply that was streaming may fail, command timeouts can fire right
after resuming, and a frozen `git` command keeps its lock until resumed. See
[docs/token-bar.md](/docs/token-bar.md#pause-all-agents) for the details.

Best Dock Energy is not affiliated with Orca or Stably AI, and Orca may change how it reports agents at any time.

## Uninstall

1. If agents are paused, resume them first (right-click a panel → **Resume All Agents**).
2. Quit Best Dock Energy (menu bar icon → **Quit**), and remove it from **System Settings → General → Login Items** if
   you added it there.
3. Delete `/Applications/Best Dock Energy.app`.
4. Remove its settings and data in Terminal:

   ```bash
   defaults delete io.github.meerkatmonster.BestDockEnergy
   rm -rf ~/Library/Application\ Support/Best\ Dock\ Energy ~/Library/Logs/Best\ Dock\ Energy
   tccutil reset All io.github.meerkatmonster.BestDockEnergy   # forgets the permissions you granted
   ```

5. Its shared app-group folder is in `~/Library/Group Containers/`, named `<Team ID>.com.steipete.codexbar`, where
   the Team ID is the one shown by `codesign -dv "/Applications/Best Dock Energy.app"` before you delete the app. Delete that
   folder.
6. **Only if CodexBar is not installed either** (these are shared with it, because Best Dock Energy runs CodexBar's code):
   `~/.config/codexbar/`, `~/Library/Application Support/CodexBar/`, `~/Library/Caches/CodexBar/`,
   `~/Library/Logs/CodexBar/`, and the Keychain items named `com.steipete.codexbar.cache` and `com.steipete.CodexBar`
   (in Keychain Access).

Best Dock Energy installs nothing outside these places: its helpers live inside the app.

## Support

Ask questions and report bugs in [GitHub Issues](https://github.com/meerkatmonster/best-dock-energy/issues). Please do not
contact CodexBar's author or the AI providers about Best Dock Energy. Report security problems privately, as described in
[SECURITY.md](/SECURITY.md).

## Build from source

See [docs/token-bar.md](/docs/token-bar.md): `swift build` for a debug build, `Scripts/package_tokenbar.sh` to make
the app, and `Scripts/tokenbar_dock_test.sh` for the panel tests.

## Licence

MIT. Best Dock Energy's changes are © 2026 the Best Dock Energy contributors; CodexBar is © 2026 Peter Steinberger. See
[LICENSE](/LICENSE). The licences of every third-party component are in
[THIRD_PARTY_NOTICES.txt](/Sources/CodexBar/Resources/TokenBar/THIRD_PARTY_NOTICES.txt), which also ships inside the
app (Settings → About → Acknowledgements) and next to it in every download.

## Trademarks and non-affiliation

Best Dock Energy is an independent, unofficial project. It is **not affiliated with, endorsed by or sponsored by** any of
the companies or people below.

- Claude and Claude Code are trademarks of Anthropic, PBC. The Claude logo belongs to Anthropic.
- OpenAI, ChatGPT and Codex are trademarks of OpenAI. The OpenAI logo belongs to OpenAI.
- Google, Gemini, Antigravity and Vertex AI are trademarks of Google LLC.
- GitHub and GitHub Copilot are trademarks of GitHub, Inc.; Azure is a trademark of Microsoft Corporation.
- Orca is a product of Stably AI.
- Apple, Mac and macOS are trademarks of Apple Inc.
- CodexBar is Peter Steinberger's project.
- Every other product name shown in the app belongs to its owner.

Product names appear in the app only to identify the service whose usage you are looking at. Claude and Claude
Platform are shown with Anthropic's Claude logo, unmodified from Anthropic's press kit; Codex and the OpenAI API with
OpenAI's logo, unmodified from [OpenAI's brand guidelines](https://openai.com/brand/); every other provider with
initials in place of a logo. Provider logos are used only to identify each provider's usage. Best Dock Energy is not affiliated with or endorsed by these companies, and any logo will be removed promptly on request. If you own one of these marks and want it shown differently, please
open an issue.

## No warranty

Best Dock Energy is free software provided **"as is", without warranty of any kind**, under the MIT License. Use it at your
own risk. Usage figures come from the providers and their tools and **may be late, incomplete or wrong**; check your
provider's own dashboard before relying on them. Several sources use unofficial endpoints that the providers can
change or block at any time, and Pause All Agents can interrupt your agents' work.
