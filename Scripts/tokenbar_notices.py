#!/usr/bin/env python3
"""Generate Best Dock Energy's notices from the actual licence files.

Writes two resources under Sources/CodexBar/Resources/TokenBar, which packaging copies with the other app resources:

  TokenBarAcknowledgements.json  CodexBar's own licence (from LICENSE), shown first in Settings -> About ->
                                 Acknowledgements ahead of upstream's list of dependencies
  THIRD_PARTY_NOTICES.txt        every notice as plain text: the fork's copyright line, CodexBar's licence, and
                                 each third-party component's licence and NOTICE files

Third-party texts come from upstream's Acknowledgements.json, which Scripts/acknowledgements.py generates from the
licence files at the revisions Package.resolved pins and from the vendored sources. Where SwiftPM's checkouts are
present, each of those texts is also compared with the file on disk. No network access.

    Scripts/tokenbar_notices.py            write both files
    Scripts/tokenbar_notices.py --check    fail if either is out of date
"""
import argparse
import importlib.util
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
OUTPUT = Path('Sources/CodexBar/Resources/TokenBar')
UPSTREAM_NAME = 'CodexBar'
UPSTREAM_AUTHOR = 'Peter Steinberger'
UPSTREAM_URL = 'https://github.com/steipete/CodexBar'
FORK_URL = 'https://github.com/meerkatmonster/best-dock-energy'
YEAR = 2026

spec = importlib.util.spec_from_file_location('acknowledgements', Path(__file__).with_name('acknowledgements.py'))
upstream = importlib.util.module_from_spec(spec)
spec.loader.exec_module(upstream)


def app_name(root):
    """The packaging script's APP_NAME, so a rename happens in one place."""
    match = re.search(r'^APP_NAME="([^"$`\\]+)"$', (root / 'Scripts/package_tokenbar.sh').read_text(), flags=re.M)
    if not match:
        raise ValueError('Scripts/package_tokenbar.sh declares no APP_NAME')
    return match[1]


def upstream_entry(root):
    data = (root / 'LICENSE').read_bytes()
    if f'Copyright (c) {YEAR} {UPSTREAM_AUTHOR}'.encode() not in data:
        raise ValueError(f"LICENSE no longer carries {UPSTREAM_AUTHOR}'s copyright line")
    if f'Copyright (c) {YEAR} the {app_name(root)} contributors (fork changes)'.encode() not in data:
        raise ValueError('Update the fork copyright in LICENSE')
    return upstream.entry(UPSTREAM_NAME, [UPSTREAM_AUTHOR], UPSTREAM_URL, 'MIT', [upstream.source('LICENSE', data)])


def ccusage_entry(root):
    revision = '7c35dbcba051ef1e7e7794a2c244e3d9b5ad130d'
    url = f'https://github.com/ryoppippi/ccusage/blob/{revision}/LICENSE'
    data = (root / 'Resources/TokenBar/Licences/ccusage.txt').read_bytes()
    if upstream.digest(data) != 'ffa4dd2d15c2e9f87d21367a007593002366c308d90b4a666d5bd43f57df7563':
        raise ValueError('ccusage licence differs from pinned source')
    # Conservative: CodexBar's README says its cost tracking was "inspired by ccusage (MIT)".
    credit = (b"CodexBar's README says it was \"Inspired by ccusage (MIT), specifically the cost usage tracking.\" "
              + f"{app_name(root)}'s cost scanner comes from CodexBar and may be derived from or inspired by "
              "ccusage, so ccusage's licence is reproduced here.".encode())
    return upstream.entry('ccusage', ['ryoppippi'], url, 'MIT',
                          [upstream.source('Attribution', credit), upstream.source('LICENSE', data)])


def verify_checkouts(entries, checkouts):
    """Compare the notices of SwiftPM packages with the licence files in their checkouts; returns the count."""
    verified = 0
    for item in entries:
        if 'identity' not in item:
            continue
        directory = checkouts / item['url'].rstrip('/').split('/')[-1]
        if not directory.is_dir():
            continue
        recorded = {notice['path'] for notice in item['sources']}
        for path in directory.iterdir():
            if path.is_file() and path.stem.upper() == 'NOTICE' and path.name not in recorded:
                raise ValueError(f'{item["name"]}: missing {path.name} in acknowledgements')
        for notice in item['sources']:
            if (directory / notice['path']).read_bytes() != notice['text'].encode('utf-8'):
                raise ValueError(f'{item["name"]}: {notice["path"]} differs from the checkout; '
                                 'run Scripts/acknowledgements.py --write')
        verified += 1
    return verified


def render(name, entries):
    header = (f'{name} — licences and notices\n\n'
              f'{name} changes © {YEAR} the {name} contributors\n{FORK_URL}\n\n'
              f'{name} is based on {UPSTREAM_NAME} by {UPSTREAM_AUTHOR} (MIT). It is not affiliated with '
              f'{UPSTREAM_NAME}. Provider names and marks belong to their respective owners. Claude and Claude '
              "Platform are shown with Anthropic's Claude logo, unmodified from Anthropic's press kit "
              "(https://www.anthropic.com/press-kit); Codex and the OpenAI API with OpenAI's logo, unmodified from "
              "OpenAI's brand guidelines (https://openai.com/brand/); every other provider with initials in place "
              'of a logo. Claude is a trademark of Anthropic, PBC. The OpenAI logo belongs to OpenAI; OpenAI and '
              "Codex are trademarks of OpenAI. Provider logos are used only to identify each provider's usage. "
              f'{name} is not affiliated with or endorsed by these companies, and any logo will be removed promptly '
              'on request.\n')
    rule = '\n' + '=' * 78 + '\n'
    sections = [
        f'{item["name"]} ({item["license"]})\n{item["url"]}\n\n' + '\n\n'.join(
            f'--- {notice["path"]} ---\n{notice["text"]}' for notice in item['sources'])
        for item in entries]
    return header + rule + rule.join(sections).rstrip('\n') + '\n'


def generate(root):
    third_party = json.loads((root / upstream.RESOURCE).read_text())
    upstream.check(root, third_party)
    own = [upstream_entry(root), ccusage_entry(root)]
    return {
        'TokenBarAcknowledgements.json': json.dumps(own, ensure_ascii=False, indent=2) + '\n',
        'THIRD_PARTY_NOTICES.txt': render(app_name(root), [*own, *third_party]),
    }, third_party


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--check', action='store_true', help='Fail if the generated files are out of date')
    parser.add_argument('--checkouts', type=Path, default=ROOT / '.build/checkouts', help='SwiftPM checkouts to compare')
    args = parser.parse_args()
    files, third_party = generate(ROOT)
    verified = verify_checkouts(third_party, args.checkouts)
    for filename, text in files.items():
        path = ROOT / OUTPUT / filename
        if args.check:
            if not path.is_file() or path.read_text() != text:
                sys.exit(f'{path.relative_to(ROOT)} is out of date; run Scripts/tokenbar_notices.py')
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
    print(f'{app_name(ROOT)} notices OK: {UPSTREAM_NAME}, ccusage and {len(third_party)} third-party components; '
          f'{verified} SwiftPM packages compared with their checkouts')


if __name__ == '__main__':
    main()
