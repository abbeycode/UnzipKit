#!/usr/bin/env python3
"""Create UnzipKit release tags and read the metadata recorded at tagging time."""

import argparse
from pathlib import Path
import re
import subprocess
import sys


RELEASE_TAG = re.compile(r'([0-9]+)\.([0-9]+)(?:\.([0-9]+))?(?:-beta[0-9]*)?')
BUILD_KEY = 'UnzipKit-Build'
BUILD_LINE = re.compile(rf'^{BUILD_KEY}:', re.MULTILINE | re.IGNORECASE)
BUILD_TRAILER = re.compile(rf'\n\n{BUILD_KEY}: ([1-9][0-9]*)\Z')


def git(*args, input_text=None):
    return subprocess.run(['git', *args], input=input_text, stdout=subprocess.PIPE,
                          check=True, encoding='utf-8').stdout


def marketing_version(tag):
    match = RELEASE_TAG.fullmatch(tag)
    if match:
        major, minor, patch = match.groups('0')
        return f'{int(major)}.{int(minor)}.{int(patch)}'
    return None


def create_tag(tag, version, notes_file):
    core, _, prerelease = tag.partition('-')
    if any(part != str(int(part)) for part in core.split('.')):
        raise ValueError('SwiftPM version components must not have leading zeroes.')
    if git('rev-parse', '--is-shallow-repository').strip() == 'true':
        raise ValueError('Create release tags in a full checkout with all release tags fetched.')
    tags = git('for-each-ref', '--format=%(refname:strip=2)', 'refs/tags/').splitlines()
    release_tags = [other for other in tags if marketing_version(other) == version]
    for other in release_tags:
        if other.partition('-')[2] == prerelease:
            raise ValueError(f'Tag {other} already represents this SwiftPM version.')
    # SwiftPM reports a tag on the commit, which can differ from the selected version
    # when several tags share a commit (including tags unrelated to a release).
    other_tags = git('tag', '--points-at', 'HEAD').splitlines()
    if other_tags:
        raise ValueError(f'HEAD already has a tag ({other_tags[0]}). SwiftPM requires a unique tag.')
    notes = sys.stdin.read() if notes_file == '-' else Path(notes_file).read_text(encoding='utf-8')
    notes = notes.rstrip()
    if not notes.strip() or BUILD_LINE.search(notes):
        raise ValueError(f'Provide nonempty release notes without a {BUILD_KEY}: trailer.')

    build = 1 + len(release_tags)
    git('tag', '-a', '--cleanup=verbatim', '-F', '-', tag, 'HEAD',
        input_text=f'{notes}\n\n{BUILD_KEY}: {build}\n')
    print(f'Created {tag} ({version}, build {build}) at HEAD.')


def read_tag(tag, git_dir=None):
    # A SwiftPM update can keep the tag ref only in its local bare mirror.
    repo = [f'--git-dir={git_dir}'] if git_dir is not None else []
    ref = f'refs/tags/{tag}'
    if git(*repo, 'cat-file', '-t', ref).strip() != 'tag':
        raise ValueError(f'{tag} must be an annotated release tag.')
    if git(*repo, 'rev-parse', f'{ref}^{{commit}}') != git('rev-parse', 'HEAD'):
        raise ValueError(f'{tag} does not point to HEAD.')
    # Ask Git to identify the signature so signed annotations work with any signing backend.
    contents, signature = git(*repo, 'for-each-ref', '--format=%(contents)%00%(contents:signature)',
                              ref)[:-1].split('\0')
    message = (contents[:-len(signature)] if signature else contents).rstrip('\n')
    trailer = BUILD_TRAILER.search(message)
    if not trailer:
        raise ValueError(f'{tag} requires a final {BUILD_KEY}: <positive integer> trailer.')
    notes = message[:trailer.start()]
    if not notes.strip() or BUILD_LINE.search(notes):
        raise ValueError(f'{tag} requires release notes and exactly one {BUILD_KEY}: trailer.')
    return notes, trailer.group(1)


def swiftpm_mirror():
    # On an update SwiftPM can check out a SHA without copying its new tag ref.
    # Look only in the local bare origin alongside SwiftPM's checkout directory.
    checkout = Path.cwd().resolve()
    if checkout.parent.name != 'checkouts':
        return None
    origin = Path(git('config', '--default', '', '--get', 'remote.origin.url').strip())
    repositories = checkout.parent.parent / 'repositories'
    if not origin.is_absolute() or origin.resolve().parent != repositories.resolve():
        return None
    if git(f'--git-dir={origin}', 'rev-parse', '--is-bare-repository').strip() == 'true':
        return origin
    return None


def swiftpm_version(tag):
    mirror = None
    if not tag:
        mirror = swiftpm_mirror()
        if mirror is None:
            return 'dev', '0'
        head = git('rev-parse', 'HEAD').strip()
        tags = git(f'--git-dir={mirror}', 'tag', '--points-at', head).splitlines()
        if not any(marketing_version(candidate) for candidate in tags):
            return 'dev', '0'
        if len(tags) != 1:
            raise ValueError('Multiple tags on this dependency commit. SwiftPM needs a unique release tag.')
        tag = tags[0]
    if marketing_version(tag):
        return tag, read_tag(tag, mirror)[1]
    return 'dev', '0'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    create = commands.add_parser('create', help='create an annotated release tag at HEAD')
    create.add_argument('tag')
    create.add_argument('notes_file', help='UTF-8 Markdown notes, or - for standard input')
    settings = commands.add_parser('settings', help='print Xcode build settings')
    settings.add_argument('tag', nargs='?', help='release tag on HEAD (omit for development builds)')
    notes = commands.add_parser('notes', help='print the release notes from an annotated tag on HEAD')
    notes.add_argument('tag')
    swiftpm = commands.add_parser('swiftpm-version', help='print the SwiftPM release label and build number')
    swiftpm.add_argument('tag', nargs='?', help='current tag reported by SwiftPM, if available')
    args = parser.parse_args()

    if args.command == 'swiftpm-version':
        print(*swiftpm_version(args.tag))
        return

    if args.tag is None:
        tag, version, build = 'dev', '0.0.0', '0'
    else:
        tag = args.tag
        version = marketing_version(tag)
        if version is None:
            parser.error('expected a release tag of the form MAJOR.MINOR[.PATCH][-beta[N]]')
        if args.command == 'create':
            create_tag(tag, version, args.notes_file)
            return
        release_notes, build = read_tag(tag)
        if args.command == 'notes':
            print(release_notes)
            return

    print(f'MARKETING_VERSION={version}')
    print(f'CURRENT_PROJECT_VERSION={build}')
    print(f'UNZIPKIT_RELEASE_VERSION={tag}')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
