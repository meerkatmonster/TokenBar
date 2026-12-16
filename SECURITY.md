# Security policy

This policy covers Best Dock Energy, the fork in this repository. For a problem in upstream CodexBar that also affects
Best Dock Energy, please report it here as well; it will be passed upstream with your permission.

## Supported versions

Only the latest release on [Releases](https://github.com/meerkatmonster/best-dock-energy/releases/latest) receives security
fixes. Please update before reporting.

## Reporting a vulnerability

Please report security problems **privately**, not in a public issue, pull request or discussion.

1. Open this repository's [Security tab](https://github.com/meerkatmonster/best-dock-energy/security).
2. Choose **Report a vulnerability** and fill in the form (GitHub's
   [private vulnerability reporting](https://docs.github.com/en/code-security/security-advisories/guidance-on-reporting-and-writing-information-about-vulnerabilities/privately-reporting-a-security-vulnerability)).
   Only you and the maintainers can see the report.

If the button is not there, open a public issue that says only that you have a security report and asks for a
private channel. Do not include any details in it.

Helpful details: the Best Dock Energy version (Settings → About), the macOS version, what an attacker could do, and steps
to reproduce. Please never send real tokens, cookies, API keys or other people's data; redact them.

## What to expect

Best Dock Energy is maintained by one volunteer in their spare time, so there is no guaranteed response time. You should
get an acknowledgement within about a week. Please give a reasonable time to release a fix before publishing
details; you will be credited in the release notes unless you prefer not to be.

## Scope

In scope: the Best Dock Energy app and its bundled helpers, its packaging and release scripts, and this repository's
workflows. Problems in the AI providers' services, Orca, or the `claude` and `codex` tools should go to their owners.
