#!/usr/bin/env python3
"""Exercise the release workflow against disposable Git repositories."""

from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = str(Path(__file__).resolve().parents[1] / 'Scripts/release-version.py')
NOTES = '# Fixes\n\n- Preserve paths, including naïve filenames.\n- Keep **Markdown**.\n'


class ReleaseVersionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.repo = self.root / 'repository'
        self.repo.mkdir()
        self.git('init', '-q')
        self.git('config', 'user.name', 'Tag Test')
        self.git('config', 'user.email', 'test@example.invalid')
        self.git('config', 'tag.gpgSign', 'false')
        self.git('config', 'commit.gpgSign', 'false')
        self.git('config', 'core.hooksPath', '/dev/null')
        self.git('commit', '-q', '--allow-empty', '-m', 'Fixture')

    def git(self, *args):
        return subprocess.check_output(['git', *args], cwd=self.repo, encoding='utf-8')

    def release(self, *args, stdin=None, success=True):
        result = subprocess.run([SCRIPT, *args], cwd=self.repo, input=stdin,
                                capture_output=True, encoding='utf-8')
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0)
        return result.stdout

    def assert_settings(self, tag, version, build):
        self.assertEqual(self.release('settings', tag), f'MARKETING_VERSION={version}\n'
                         f'CURRENT_PROJECT_VERSION={build}\nUNZIPKIT_RELEASE_VERSION={tag}\n')

    def test_count_aliases_once_and_freeze_build_at_tag_creation(self):
        for tag in ['2.0-beta', '2.0-beta2', '2.0-beta3', '2.0.0-beta4', '2.1', '1.9.1',
                    'v2.0', '2.0.0-rc1', '2.0-not-a-release', '2.0.0-beta4-backup']:
            self.git('tag', tag)
        self.git('commit', '-q', '--allow-empty', '-m', 'First release commit')
        head = self.git('rev-parse', 'HEAD')
        self.release('create', '2.0.0-beta', '-', stdin=NOTES, success=False)
        self.release('create', '2.0.0-beta5', '-', stdin=NOTES)
        self.assert_settings('2.0.0-beta5', '2.0.0', 5)
        self.assertEqual(self.release('notes', '2.0.0-beta5'), NOTES)
        self.release('create', '2.0.0-beta5', '-', stdin=NOTES, success=False)
        self.assertEqual(self.git('rev-parse', 'HEAD'), head)
        self.assertEqual(self.git('status', '--porcelain'), '')
        self.release('create', '2.0.0', '-', stdin=NOTES, success=False)
        self.git('commit', '-q', '--allow-empty', '-m', 'Stable')
        notes_file = self.root / 'notes.md'
        notes_file.write_text('Stable release', encoding='utf-8')
        self.release('create', '2.0', str(notes_file))
        self.assert_settings('2.0', '2.0.0', 6)
        stable = self.git('rev-parse', 'HEAD').strip()
        self.git('checkout', '-q', '2.0.0-beta5')
        self.assert_settings('2.0.0-beta5', '2.0.0', 5)
        self.git('checkout', '-q', stable)
        self.git('commit', '-q', '--allow-empty', '-m', 'Next patch')
        self.release('create', '2.0.1', '-', stdin=NOTES)
        self.assert_settings('2.0.1', '2.0.1', 1)
        self.assertEqual(self.release('swiftpm-version', '2.0.1'), '2.0.1 1\n')
        self.assertEqual(self.release('swiftpm-version', 'unrelated'), 'dev 0\n')
        self.assertEqual(self.git('status', '--porcelain'), '')
        self.assertEqual(self.release('settings'), 'MARKETING_VERSION=0.0.0\n'
                         'CURRENT_PROJECT_VERSION=0\nUNZIPKIT_RELEASE_VERSION=dev\n')

    def test_tag_only_push_and_shallow_rebuild_without_other_tags(self):
        self.git('tag', '2.0-beta')
        self.git('commit', '-q', '--allow-empty', '-m', 'Next beta')
        remote = self.root / 'remote.git'
        self.git('clone', '-q', '--bare', '.', str(remote))
        self.git('remote', 'add', 'origin', remote.as_uri())
        self.git('fetch', '-q', 'origin', '--tags')
        self.release('create', '2.0.0-beta2', '-', stdin=NOTES)
        self.git('push', '-q', 'origin', 'refs/tags/2.0.0-beta2')
        shallow = self.root / 'checkout'
        self.git('clone', '-q', '--no-tags', '--depth=1', remote.as_uri(), str(shallow))
        self.repo = shallow
        self.git('fetch', '-q', '--depth=1', 'origin', 'tag', '2.0.0-beta2')
        self.assertEqual(self.git('tag', '--list').splitlines(), ['2.0.0-beta2'])
        self.assert_settings('2.0.0-beta2', '2.0.0', 2)
        self.release('create', '2.0.0-beta3', '-', stdin=NOTES, success=False)

    def test_swiftpm_reused_checkout_without_new_tag_ref(self):
        self.release('create', '1.0.0-beta1', '-', stdin=NOTES)
        mirror = self.root / 'repositories' / 'fixture'
        checkout = self.root / 'checkouts' / 'fixture'
        self.git('clone', '--quiet', '--bare', '.', str(mirror))
        self.git('clone', '--quiet', '--shared', str(mirror), str(checkout))
        self.git('commit', '-q', '--allow-empty', '-m', 'Next beta')
        self.release('create', '1.0.0-beta2', '-', stdin=NOTES)
        head = self.git('rev-parse', 'HEAD').strip()
        self.git('push', '-q', str(mirror), 'HEAD', 'refs/tags/1.0.0-beta2')
        self.repo = checkout
        self.git('checkout', '-q', '--detach', head)
        self.assertEqual(self.git('tag', '--points-at', 'HEAD'), '')
        self.assertEqual(self.release('swiftpm-version'), '1.0.0-beta2 2\n')
        self.git('remote', 'set-url', 'origin', 'https://example.invalid/fixture.git')
        self.assertEqual(self.release('swiftpm-version'), 'dev 0\n')

    def test_reject_invalid_input_and_wrong_checkout(self):
        self.release('create', 'v1.0', '-', stdin=NOTES, success=False)
        self.release('create', '01.0.0', '-', stdin=NOTES, success=False)
        self.release('create', '1.0.0', '-', stdin='  \n', success=False)
        self.release('create', '1.0.0', '-', stdin='Notes\n\nUnzipKit-Build: 2', success=False)
        self.assertEqual(self.git('tag', '--list'), '')
        self.git('tag', '1.0')
        self.release('notes', '1.0', success=False)
        for tag, message in [('1.0.1', 'Missing trailer'), ('1.0.2', 'Wrong\n\nUnzipKit-Build: 0'),
                             ('1.0.3', 'Two\n\nUnzipKit-Build: 2\n\nUnzipKit-Build: 1')]:
            self.git('tag', '-a', tag, '-m', message)
            self.release('settings', tag, success=False)
        self.git('commit', '-q', '--allow-empty', '-m', 'Untagged commit')
        self.git('tag', 'unrelated')
        self.release('create', '1.1.0', '-', stdin=NOTES, success=False)
        self.git('commit', '-q', '--allow-empty', '-m', 'Release')
        self.release('create', '1.1.0', '-', stdin=NOTES)
        self.git('commit', '-q', '--allow-empty', '-m', 'Next')
        self.release('settings', '1.1.0', success=False)


if __name__ == '__main__':
    unittest.main()
