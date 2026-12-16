# Best Dock Energy privacy statement

Last updated: 16 December 2026. Applies to Best Dock Energy 1.0.0 and later builds downloaded from
[this repository's Releases](https://github.com/meerkatmonster/best-dock-energy/releases).

Best Dock Energy is a free, open-source Mac app. This statement says, in plain language, what it reads, where it connects
and what it keeps. Its [source code](https://github.com/meerkatmonster/best-dock-energy) is the final word.

## The short version

- **The developer collects nothing.** Best Dock Energy has no analytics, tracking, advertising, crash reporting or account
  of its own, does not check for updates, and has no server. Nothing you do in it reaches the developer.
- To show your usage, Best Dock Energy connects **directly from your Mac to the AI services you use**, with your own
  sign-in. Those services see those requests under their own privacy policies.
- Everything else it reads or records **stays on your Mac**.

## Where Best Dock Energy connects, and when

| Service | When | What is sent |
| --- | --- | --- |
| **The AI providers you turn on** (for example Anthropic, OpenAI, Google, GitHub, Cursor) | Each time it refreshes your usage, for each provider turned on | Your sign-in for that provider (token, cookie or API key) and a request for your usage. Your IP address is visible to the provider, as with any connection. |
| **Their public status pages** (for example `status.openai.com`, `status.claude.com`, Google's status feed) | Regularly, for each provider turned on, unless you turn off status checks in Settings → General | A plain request with no account data; the page sees your IP address. |
| **open.er-api.com** (exchange rates) | Only if you choose a currency other than US dollars or Auto; at most once a day | A plain request with no account data. |
| **models.dev** (public model price list) | Only with cost tracking turned on, when a price is missing | A plain request with no account data. |
| **GitHub** | Only when you click a link (About, Help, an error message) | Opens in your browser. |
| **Hosts you add for remote agent sessions** | Only if you turn on Agent sessions and Remote sessions in Settings | An SSH connection made with your own `ssh` and keys, which runs `codexbar sessions` on that host. To find hosts it may also run your own `tailscale status --json`. |
| **Local HTTP server** | Only if you enable it in Settings → Advanced | Listens on this Mac only (`127.0.0.1`) unless you choose another address and accept its unencrypted-HTTP warning. It answers requests that carry the token you set with your usage figures. |
| **Provider plugins you install** | Only for a plugin you add and approve | Requests to the web addresses that plugin declares, with the settings and secrets you gave it, and, if you allow it, that site's browser cookies. |

**Which providers are turned on.** At first launch Best Dock Energy turns on Codex and Claude when it finds their
command-line tool or app on your Mac (Codex also when it finds nothing else), set to run that tool. It never turns on
by itself a provider that would read another app's saved sign-in or your browser's cookies: Gemini, Antigravity and
every other provider stay off until you turn them on in Settings → Providers. You can turn any of them off there.

**Your own tools.** For Claude and Codex, Best Dock Energy by default runs your own `claude` and `codex` commands and reads
what they print; those tools then talk to Anthropic and OpenAI themselves, under their own terms and privacy
policies. The same applies to other tools you point it at, such as `cswap` or `tcr` for Claude accounts, and to hooks
you set up: a hook runs the command you chose and passes it your usage figures; what that command does with them is
up to you.

**Optional sign-in sources.** If you choose a source that reads a saved sign-in (Claude Code's or Codex's), or turn
on a provider that does (Gemini, Antigravity), or use browser cookies, Best Dock Energy reads that sign-in on your Mac and
sends it only to the provider it belongs to. Codex's OAuth source and the Gemini provider can also renew that sign-in
with OpenAI (`auth.openai.com`) or Google on the tool's behalf. macOS asks you before Best Dock Energy can read a Keychain
item.

The providers' own privacy policies apply to what they receive, for example
[Anthropic](https://www.anthropic.com/legal/privacy), [OpenAI](https://openai.com/policies/privacy-policy/),
[Google](https://policies.google.com/privacy) and [GitHub](https://docs.github.com/site-policy/privacy-policies/github-general-privacy-statement).

## What Best Dock Energy reads on your Mac

It reads these only to show them to you, and does not send them anywhere unless the table above says so:

- **Provider sign-in data you have enabled**: the output of `claude` and `codex`. By default it reads only your Codex
  account's email and plan from `~/.codex/auth.json`, on your Mac, to label the account; it never sends that file's
  tokens anywhere unless you choose Codex's OAuth source. Only for sources you choose: Claude Code's Keychain item,
  the rest of Codex's sign-in, the Gemini CLI's and Antigravity's sign-in files, and browser cookies (or the Claude
  desktop app's) for the provider's website.
- **Local usage logs** written by Claude Code, Codex and similar tools, to estimate token costs when cost tracking is
  on.
- **Your calendar**, only if you allow Calendar access for the Calendar widget, and only while the widget is shown:
  the titles and times of today's and tomorrow's events, and whether you declined them.
- **The Dock's position and size**, through Accessibility, to place the panels. If you turn on Agent sessions and click
  a session, it also uses Accessibility to read that app's window list and bring the session's window to the front.
- **Agent sessions**, only if you turn them on: the running Codex, Claude Code, pi and OMP processes and their
  working folders, and limited metadata from their local session files (a thread or session title only if you choose
  a descriptive label).
- **Orca's local agent list**, if Orca is installed: each agent's state and times, and workspace and project names
  and folders. Best Dock Energy uses Orca's local access token to read it. It never reads your prompts, replies or tool
  output.
- **The list of running processes**, their CPU and memory use, and (for Pause All Agents) which processes belong to
  Orca's agents.
- **System sensors**: CPU, memory, battery, network counters and, only if you turn it on, CPU temperature.

## What Best Dock Energy keeps on your Mac

| What | Where |
| --- | --- |
| Settings | `~/Library/Preferences/io.github.meerkatmonster.BestDockEnergy.plist` |
| Memory and swap history, temperature history, agent peaks, the pause journal | `~/Library/Application Support/Best Dock Energy/` |
| Diagnostic logs | `~/Library/Logs/Best Dock Energy/` and the macOS unified log |
| Shared with CodexBar: provider settings, usage history, cost caches | `~/.config/codexbar/`, `~/Library/Application Support/CodexBar/`, `~/Library/Caches/CodexBar/`, `~/Library/Logs/CodexBar/` |
| Saved cookies, tokens and API keys you entered | Your login Keychain (items `com.steipete.codexbar.cache` and `com.steipete.CodexBar`) |

None of this is uploaded. iCloud sync, which CodexBar offers, does not work in Best Dock Energy builds.

## Your choices

- Turn providers, status checks, cost tracking and widgets on or off in Settings.
- Refuse or withdraw Accessibility, Calendar, Notifications or Automation in System Settings → Privacy & Security.
- Delete everything by following [Uninstall](.github/README.md#uninstall) in the README.

## Children

Best Dock Energy is a developer tool and is not directed at children.

## Changes and contact

Changes to this statement are made in this file, so its history shows every change. Questions: open an issue in
[GitHub Issues](https://github.com/meerkatmonster/best-dock-energy/issues). Security problems: see [SECURITY.md](SECURITY.md).
