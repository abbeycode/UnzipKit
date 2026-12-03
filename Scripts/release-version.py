#!/usr/bin/env python3
"""Create UnzipKit release tags and read the metadata recorded at tagging time."""

import argparse
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
from urllib.parse import unquote, urlsplit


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


def swiftpm_release_version(tag):
    # Toolchain-specific tags can take precedence over the plain release.
    # Neither an optional v nor SemVer build metadata changes the version.
    match = re.fullmatch(r'v?([^+@]+)(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?'
                         r'(?:@swift-[0-9]+(?:\.[0-9]+){0,2})?', tag)
    if match:
        release = match[1]
        version = marketing_version(release)
        if version:
            return version, release.partition('-')[2]
    return None


def create_tag(tag, version, notes_file):
    core = tag.partition('-')[0]
    if any(part != str(int(part)) for part in core.split('.')):
        raise ValueError('SwiftPM version components must not have leading zeroes.')
    if git('rev-parse', '--is-shallow-repository').strip() == 'true':
        raise ValueError('Create release tags in a full checkout with all release tags fetched.')
    tags = git('for-each-ref', '--format=%(refname:strip=2)', 'refs/tags/').splitlines()
    requested_version = swiftpm_release_version(tag)
    for other in tags:
        if swiftpm_release_version(other) == requested_version:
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

    build = 1 + sum(marketing_version(other) == version for other in tags)
    git('tag', '-a', '--cleanup=verbatim', '-F', '-', tag, 'HEAD',
        input_text=f'{notes}\n\n{BUILD_KEY}: {build}\n')
    print(f'Created {tag} ({version}, build {build}) at HEAD.')


def read_tag(tag, git_dir=None, verify_head=True):
    # Source managers may store the annotated tag only in their local bare repository.
    repo = [f'--git-dir={git_dir}'] if git_dir is not None else []
    ref = f'refs/tags/{tag}'
    if git(*repo, 'cat-file', '-t', ref).strip() != 'tag':
        raise ValueError(f'{tag} must be an annotated release tag.')
    revision = git(*repo, 'rev-parse', f'{ref}^{{commit}}')
    if verify_head and revision != git('rev-parse', 'HEAD'):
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


def repository_identity(url, base):
    # Git's FETCH_HEAD can omit the .git suffix and uses host:path for SSH.
    if '://' not in url:
        scp = re.fullmatch(r'(?:[^@/]+@)?([^/:]+):(.+)', url)
        if scp:
            url = f'ssh://{scp[1]}/{scp[2]}'
    remote = urlsplit(url)
    if remote.scheme in ('', 'file'):
        path = str((base / (unquote(remote.path) if remote.scheme else url)).resolve())
        host = ''
    else:
        host = remote.hostname or ''
        if remote.port and remote.port != {'https': 443, 'ssh': 22, 'http': 80}.get(remote.scheme):
            host += f':{remote.port}'
        path = unquote(remote.path).rstrip('/')
        if host == 'github.com':
            path = path.lower()
    return host, re.sub(r'\.git$', '', path)


def carthage_pin(lock, checkout_name):
    matches = []
    for line in lock.read_text(encoding='utf-8').splitlines():
        fields = shlex.split(line, comments=True)
        if len(fields) != 3 or fields[0] not in ('git', 'github'):
            continue
        kind, url, pin = fields
        if kind == 'github' and '://' not in url:
            url = 'https://github.com/' + url
        if kind == 'github' and not url.endswith('.git'):
            url += '.git'
        _, path = repository_identity(url, lock.parent)
        if Path(path).name.casefold() == checkout_name.casefold():
            matches.append((url, pin))
    if len(matches) != 1:
        raise ValueError(f'Expected one resolved Git dependency for {checkout_name} in {lock}.')
    return matches[0]


def carthage_tag_origin(cache, tag, error):
    repo = f'--git-dir={cache}'
    if not (cache / 'HEAD').is_file() or git(repo, 'rev-parse', '--is-bare-repository').strip() != 'true':
        raise ValueError(error)

    # Carthage shares its cache by dependency name. After fetching a fork the
    # configured origin can still be the first repository cloned into the cache.
    tag_object = git(repo, 'for-each-ref', '--format=%(objectname)', f'refs/tags/{tag}').strip()
    if not tag_object:
        raise ValueError(error)
    fetch_head = cache / 'FETCH_HEAD'
    prefix = f"tag '{tag}' of "
    if fetch_head.is_file():
        for line in fetch_head.read_text(encoding='utf-8').splitlines():
            sha, _, description = line.split('\t', 2)
            if description.startswith(prefix):
                if sha != tag_object:
                    raise ValueError(error)
                return description[len(prefix):]
    return git(repo, 'config', '--get', 'remote.origin.url').strip()


def carthage_version(checkout):
    project = checkout.parents[2]
    lock = project / 'Cartfile.resolved'
    if not lock.is_file():
        return 'dev', '0'
    locked_url, tag = carthage_pin(lock, checkout.name)
    if not marketing_version(tag):
        return 'dev', '0'  # Branch and revision pins use a commit SHA in Cartfile.resolved.

    cache = Path.home() / 'Library/Caches/org.carthage.CarthageKit/dependencies' / checkout.name
    error = f'Restore the cached release tag for {checkout.name} {tag} with carthage checkout.'
    origin = repository_identity(carthage_tag_origin(cache, tag, error), project)
    if origin != repository_identity(locked_url, project):
        # Git may have used an insteadOf rewrite when populating FETCH_HEAD.
        # --get-url expands the configured spelling locally, without fetching.
        expanded = git(f'--git-dir={cache}', 'ls-remote', '--get-url', '--', locked_url).strip()
        if origin != repository_identity(expanded, project):
            raise ValueError(f'The cached {tag} belongs to a different repository. '
                             f'Move {cache} aside and run carthage checkout.')
    return tag, read_tag(tag, cache, verify_head=False)[1]


def source_version():
    root = Path.cwd().resolve()
    if (root / '.git').exists():
        # Ignore generated, untracked build products. Never inherit the Git
        # metadata of a parent project containing an exported source tree.
        if git('status', '--porcelain', '--untracked-files=no'):
            return 'dev', '0'
        tags = [tag for tag in git('tag', '--points-at', 'HEAD').splitlines() if marketing_version(tag)]
        if len(tags) > 1:
            raise ValueError('Multiple release tags point at this checkout.')
        if tags:
            return tags[0], read_tag(tags[0])[1]
    elif root.parent.name == 'Checkouts' and root.parent.parent.name == 'Carthage':
        return carthage_version(root)
    return 'dev', '0'


def xcode_header(destination):
    # Release CI may supply all three Xcode settings explicitly. In that case
    # the derived header's fallback values are unused.
    settings = ('MARKETING_VERSION', 'CURRENT_PROJECT_VERSION', 'UNZIPKIT_RELEASE_VERSION')
    explicit = all(os.environ.get(key) for key in settings)
    tag, build = ('dev', '0') if explicit else source_version()
    text = (f'#define UZK_GIT_RELEASE_VERSION {tag}\n'
            f'#define UZK_GIT_BUILD_NUMBER {build}\n'
            f'#define UZK_GIT_MARKETING_VERSION {marketing_version(tag) or "0.0.0"}\n')
    path = Path(destination)
    if not path.exists() or path.read_text(encoding='utf-8') != text:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding='utf-8')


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
    commands.add_parser('source-settings', help='print versions for an Xcode or Carthage source checkout')
    header = commands.add_parser('xcode-header', help='write a derived Xcode version header')
    header.add_argument('destination')
    args = parser.parse_args()

    if args.command == 'xcode-header':
        xcode_header(args.destination)
        return

    if args.command == 'swiftpm-version':
        print(*swiftpm_version(args.tag))
        return

    if args.command == 'source-settings':
        tag, build = source_version()
        version = marketing_version(tag) or '0.0.0'
    elif args.tag is None:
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
