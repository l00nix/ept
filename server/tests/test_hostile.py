"""Hostile input to the builder and eptrepo, which run as root: recipes must
be read without running anything in them, and a package's file names must not
make eptrepo touch files outside the package. Needs only bash."""
import hashlib
import os
import shlex
import subprocess
import tempfile
import unittest
from pathlib import Path

SERVER = Path(__file__).resolve().parents[1]
RECIPES = SERVER.parent / 'recipes'
FUNCTIONS = (SERVER / 'build.sh').read_text().split('\ncase "$1" in\n')[0]
EPTREPO = os.environ.get('EPT_TEST_EPTREPO', str(SERVER / 'eptrepo'))   # to check an old one fails
GOOD = 'GIT=https://example.org/a.git\nBUILD="make"\nFILES="a:/bin/a"\n'


class RecipeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.pwned = self.root / 'PWNED'
        (self.root / 'functions.sh').write_text(FUNCTIONS)

    def read(self, recipe_text=None, path=None):
        """read_recipe on a recipe; the result and its fields"""
        if path is None:
            path = self.root / 'pkg.pkg'
            path.write_text(recipe_text)
        script = '''. %s
read_recipe %s || exit 1
for v in $RECIPE_FIELDS; do printf '%%s=%%s\\0' "$v" "${!v}"; done
''' % (shlex.quote(str(self.root / 'functions.sh')), shlex.quote(str(path)))
        result = subprocess.run(['bash'], input=script, capture_output=True, text=True)
        fields = dict(f.split('=', 1) for f in result.stdout.split('\0') if '=' in f)
        return result, fields

    def assertRefused(self, text, why):
        result, _ = self.read(text.replace('PWNED', str(self.pwned)))
        self.assertNotEqual(result.returncode, 0, text)
        self.assertIn(why, result.stdout)
        self.assertFalse(self.pwned.exists(), 'something in the recipe ran')

    def test_every_recipe_in_the_repository_is_read(self):
        for recipe in sorted(RECIPES.glob('*.pkg')):
            result, fields = self.read(path=recipe)
            self.assertEqual(result.returncode, 0, '%s: %s' % (recipe.name, result.stdout))
            self.assertTrue(fields['GIT'].startswith('https://'), recipe.name)

    def test_values_are_taken_as_written(self):
        result, fields = self.read('# a comment\n\nGIT=https://example.org/a.git\n'
                                   "BUILD='make ELKS=\"$ELKS\"\nmake install'\n"
                                   'FILES="a:/bin/a\nb:/lib/b"\nSTABLE=no\nDESC="it\'s small"\n')
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(fields['BUILD'], 'make ELKS="$ELKS"\nmake install')
        self.assertEqual(fields['FILES'], 'a:/bin/a\nb:/lib/b')
        self.assertEqual(fields['DESC'], "it's small")

    def test_commands_are_never_run(self):
        self.assertRefused(GOOD + 'touch PWNED\n', 'not a comment or KEY=value line')
        self.assertRefused('GIT="https://example.org/$(touch PWNED)"\nBUILD="make"\nFILES="a:/bin/a"\n',
                           'only BUILD may contain $')
        self.assertRefused(GOOD + 'DESC="`touch PWNED`"\n', 'contains `')
        self.assertRefused('GIT=https://example.org/a.git\nBUILD="make"; touch PWNED\nFILES="a:/bin/a"\n',
                           'text after the closing quote')
        self.assertRefused(GOOD + 'STABLE=$(touch PWNED)\n', 'quote a value')

    def test_only_recipe_fields(self):
        self.assertRefused(GOOD + 'PATH=/tmp\n', 'PATH is not a recipe field')
        self.assertRefused(GOOD + 'IFS=x\n', 'IFS is not a recipe field')
        self.assertRefused(GOOD + 'GIT=https://example.org/b.git\n', 'GIT is set twice')

    def test_git_urls(self):
        for url in ['--upload-pack=touch', 'ext::sh', 'ssh://git@example.org/a.git',
                    'file:///etc', 'http://example.org/a.git']:
            self.assertRefused('GIT=%s\nBUILD="make"\nFILES="a:/bin/a"\n' % url, 'GIT must be an https:// URL')

    def test_branch_and_tag_names(self):
        self.assertRefused(GOOD + 'BRANCH=--output=/tmp/x\n', 'BRANCH must be a branch or tag name')
        self.assertRefused(GOOD + 'BRANCH=a/../../b\n', 'BRANCH must be a branch or tag name')
        self.assertRefused(GOOD + 'STABLE_TAG=-v1\n', 'STABLE_TAG must be a branch or tag name')

    def test_files_entries(self):
        for files in ['*:/bin/a', 'a:bin/a', 'a', 'a:/bin/a?', ':/bin/a']:
            self.assertRefused('GIT=https://example.org/a.git\nBUILD="make"\nFILES="%s"\n' % files, 'FILES')


class DropNamesTests(unittest.TestCase):
    """A directory name with a newline once made eptrepo's line-by-line symlink
    list read as a path outside the package, which it then replaced."""

    def test_names_cannot_point_outside_the_package(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            victim_dir = root / 'outside'
            victim_dir.mkdir()
            (victim_dir / 'victim').symlink_to('/payload')
            pkg = root / 'pkg'
            (pkg / 'bin').mkdir(parents=True)
            (pkg / 'payload').write_text('attacker\n')
            (pkg / 'bin' / 'tool').write_text('tool\n')
            # pkg/"a\n<outside>"/victim: one line of find's output is <outside>/victim
            evil = Path(str(pkg / 'a') + '\n' + str(victim_dir))
            evil.mkdir(parents=True)
            (evil / 'victim').symlink_to('/payload')
            repo = root / 'repo'
            (repo / 'pool').mkdir(parents=True)
            result = subprocess.run([EPTREPO, 'add', '-s', str(repo), 'evil', '1.0',
                                     str(pkg), '/'], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue((victim_dir / 'victim').is_symlink(), 'a file outside the package changed')
            self.assertEqual(str((victim_dir / 'victim').readlink()), '/payload')
            published = sorted(str(p.relative_to(repo / 'pool' / 'evil'))
                               for p in (repo / 'pool' / 'evil').rglob('*') if p.is_file())
            self.assertEqual(published, ['VERSION', 'bin/tool', 'payload'])



class TreeTests(unittest.TestCase):
    """eptrepo tree publishes ELKS's own build output (for ept install bin/ls)
    as root, so the tree it is given is treated as a package's files are."""

    def test_hostile_tree(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            outside = root / 'outside'
            outside.mkdir()
            (outside / 'victim').symlink_to('/payload')
            src = root / 'target'
            (src / 'bin').mkdir(parents=True)
            (src / 'etc').mkdir()
            (src / 'bin' / 'ps').write_text('ps\n')
            (src / 'bin' / 'uptime').symlink_to('ps')                   # a link within the tree
            (src / 'etc' / 'passwd').write_text('elks passwd\n')
            (src / 'bin' / 'abs').symlink_to('/etc/passwd')            # absolute: ELKS's own /etc/passwd
            (src / 'bin' / 'escape').symlink_to('../../../../../../etc/hostname')
            (src / 'bin' / 'dangling').symlink_to('nosuch')
            evil = Path(str(src / 'a') + '\n' + str(outside))
            evil.mkdir(parents=True)
            (evil / 'victim').symlink_to('/payload')
            (src / 'payload').write_text('attacker\n')
            dest = root / 'repo' / 'elks'
            dest.mkdir(parents=True)
            (dest / 'old').write_text('replaced\n')
            (src / '.sum' / 'bin').mkdir(parents=True)                  # a forged checksum
            (src / '.sum' / 'bin' / 'ps').write_text('0' * 32 + ' 3\n')
            result = subprocess.run([EPTREPO, 'tree', str(src), str(dest)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(str((outside / 'victim').readlink()), '/payload')
            files = sorted(str(p.relative_to(dest)) for p in dest.rglob('*')
                           if p.is_file() and '.sum' not in p.parts)
            self.assertEqual(files, ['bin/abs', 'bin/ps', 'bin/uptime', 'etc/passwd', 'payload'])
            # each file's "<md5> <size>" in .sum/, the forged one replaced
            for f in files:
                data = (dest / f).read_bytes()
                self.assertEqual((dest / '.sum' / f).read_text(),
                                 '%s %d\n' % (hashlib.md5(data).hexdigest(), len(data)), f)
            sums = sorted(str(p.relative_to(dest / '.sum')) for p in (dest / '.sum').rglob('*') if p.is_file())
            self.assertEqual(sums, files)
            self.assertEqual((dest / 'bin' / 'uptime').read_text(), 'ps\n')
            self.assertEqual((dest / 'bin' / 'abs').read_text(), 'elks passwd\n')
            self.assertFalse([p for p in dest.rglob('*') if p.is_symlink()])
            self.assertEqual(sorted(p.name for p in (root / 'repo').iterdir()), ['elks'])


if __name__ == '__main__':
    unittest.main()
