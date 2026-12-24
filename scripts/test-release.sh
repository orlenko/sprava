#!/bin/sh
# Exercises release.sh in a throwaway checkout whose origin is a local folder, with stand-ins for gh, codesign, the
# build, notarization and Sparkle's tools; nothing is built, signed, uploaded or published. Run: ./scripts/test-release.sh
set -eu
repo=$(cd "$(dirname "$0")/.." && pwd -P)
python3 - "$repo" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import plistlib
import pty
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

REPO = Path(sys.argv[1])
SUITE_INPUTS = ["Sources", "Tests", "Resources", "Package.swift", "Package.resolved", "scripts/test.sh"]

# gh: one invented repository, whose main is the local origin's and whose releases are in $TEST_STATE/releases.json.
GH = r'''#!/usr/bin/env python3
import hashlib, json, os, subprocess, sys
from pathlib import Path
state = Path(os.environ["TEST_STATE"])
args = sys.argv[1:]
store = state / "releases.json"
releases = json.loads(store.read_text()) if store.exists() else {}
def option(name):
    return args[args.index(name) + 1] if name in args else None
def origin(*command):
    return subprocess.run(["git", "-C", os.environ["TEST_ORIGIN"], *command], capture_output=True, text=True)
def target_allowed(target):
    # GitHub answers 404 to a token without the workflow scope when the resolved target's workflow files differ from main's.
    if target != "main" and origin("diff", "--quiet", target, "main", "--", ".github/workflows").returncode:
        sys.exit("HTTP 404: Not Found")
def save():
    store.write_text(json.dumps(releases))
if (state / "offline").exists():
    sys.exit("error connecting to api.github.com")
if args[:2] == ["repo", "view"]:
    print("orlenko/sprava")
elif args[0] == "api" and args[1].endswith("/commits/main"):
    print(origin("rev-parse", "main").stdout.strip())
elif args[0] == "api" and "/compare/" in args[1]:
    commit = args[1].split("/compare/")[1].split("...")[0]
    print("ahead" if origin("merge-base", "--is-ancestor", commit, "main").returncode == 0 else "diverged")
elif args[0] == "api" and args[1].endswith("/generate-notes"):
    print("* Invented change")
elif args[:2] == ["release", "download"]:
    target = Path(option("-D")) / option("-p")
    target.write_bytes((state / "sparkle.tar.xz").read_bytes())
elif args[0] == "release":
    tag = args[2]
    release = releases.get(tag)
    if args[1] == "create":
        if "--verify-tag" in args and origin("rev-parse", "-q", "--verify", "refs/tags/" + tag).returncode:
            sys.exit("tag missing")
        target_allowed(option("--target") or "main")
        releases[tag] = {"isDraft": "--draft" in args, "targetCommitish": option("--target"), "assets": {}, "latest": False}
    elif release is None:
        sys.exit("release not found")
    elif args[1] == "view":
        release["assets"] = [{"name": n, "digest": d} for n, d in release["assets"].items()]
        value = release.get(option("--json"))
        jq = option("--jq")
        print(json.dumps({option("--json"): value}) if not jq else str(value).lower() if isinstance(value, bool) else value)
        sys.exit(0)
    elif args[1] == "upload":
        for name in args[3:]:
            if name.startswith("/"):
                release["assets"][Path(name).name] = "sha256:" + hashlib.sha256(Path(name).read_bytes()).hexdigest()
    elif args[1] == "edit":
        target_allowed(option("--target") or release["targetCommitish"])
        if "--draft=false" in args: release["isDraft"] = False
        if "--latest" in args: release["latest"] = True
        if "--target" in args: release["targetCommitish"] = option("--target")
    save()
else:
    sys.exit("unexpected: gh " + " ".join(args))
'''


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="sprava-release-tests.")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.origin = self.root / "origin.git"
        self.repo = self.root / "checkout with spaces"
        self.state = self.root / "state"
        self.state.mkdir()
        bin = self.root / "bin"
        bin.mkdir()
        self.script(bin / "gh", GH)
        self.script(bin / "codesign", "#!/bin/sh\nexit 0\n")
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "SPRAVA_"))}
        self.env.update(PATH=f"{bin}:{os.environ['PATH']}", TEST_STATE=str(self.state), TEST_ORIGIN=str(self.origin),
                        GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")
        for role in ["AUTHOR", "COMMITTER"]:
            self.env.update({f"GIT_{role}_NAME": "Invented", f"GIT_{role}_EMAIL": "invented@example.com"})

        scripts = self.repo / "scripts"
        (scripts / "git-hooks").mkdir(parents=True)
        for name in ["release-notes.sed", "git-hooks/lock.sh", "git-hooks/suites.sh"]:
            shutil.copy2(REPO / "scripts" / name, scripts / name)
        tools = self.sparkle_tools()
        text = (REPO / "scripts/release.sh").read_text()
        text, count = re.subn(r'echo "[0-9a-f]{64}  \$archive"', f'echo "{tools}  $archive"', text)
        self.assertEqual(count, 1)
        self.script(scripts / "release.sh", text)
        self.script(scripts / "build-app.sh", '''#!/bin/sh
echo built >> "$TEST_STATE/builds"
mkdir -p "$SPRAVA_APP_BUNDLE/Contents"
cp Resources/App-Info.plist "$SPRAVA_APP_BUNDLE/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :SpravaCommit string $(git rev-parse --short=7 HEAD)" "$SPRAVA_APP_BUNDLE/Contents/Info.plist"
''')
        self.script(scripts / "notarize-release.sh", '#!/bin/sh\ncat "$1/Contents/Info.plist" > "$3"\n')
        self.script(scripts / "test.sh", "#!/bin/sh\nexit 0\n")
        (self.repo / "Resources").mkdir()
        (self.repo / "Resources/App-Info.plist").write_bytes(
            plistlib.dumps({"CFBundleShortVersionString": "1.2.3", "SUPublicEDKey": "invented-key"}))
        (self.repo / ".gitignore").write_text("build/\n")
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(self.origin)], env=self.env, check=True)
        self.git("init", "-q", "-b", "main")
        self.git("remote", "add", "origin", str(self.origin))
        self.commit("Release 1.2.3")
        self.record_suite()

    def script(self, path, text):
        path.write_text(text)
        path.chmod(0o755)

    def sparkle_tools(self):
        tools = self.root / "tools/bin"
        tools.mkdir(parents=True)
        self.script(tools / "generate_keys", "#!/bin/sh\necho invented-key\n")
        self.script(tools / "sign_update", "#!/bin/sh\nexit 0\n")
        self.script(tools / "generate_appcast", '''#!/bin/sh
for folder; do :; done
echo '<rss xmlns:s="urn:invented"><channel><item><enclosure s:edSignature="invented"/></item></channel></rss>' > "$folder/appcast.xml"
''')
        archive = self.state / "sparkle.tar.xz"
        with tarfile.open(archive, "w:xz") as tar:
            tar.add(tools, "./bin")
        return hashlib.sha256(archive.read_bytes()).hexdigest()

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.repo, env=self.env, check=True, capture_output=True,
                              text=True).stdout.strip()

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)
        self.git("push", "-q", "origin", "HEAD:main")
        return self.git("rev-parse", "HEAD")

    def passes(self):
        return self.repo / ".git/sprava-hooks/passed-trees"

    def record_suite(self):
        """What the gate records when the whole suite passes on HEAD's sources (git-hooks/suites.sh)."""
        listing = self.git("ls-tree", "HEAD", "--", *SUITE_INPUTS) + "\n"
        key = subprocess.run(["git", "hash-object", "--stdin"], cwd=self.repo, env=self.env, input=listing,
                             capture_output=True, text=True, check=True).stdout.strip()
        self.passes().parent.mkdir(exist_ok=True)
        with open(self.passes(), "a") as f:
            f.write(f"swift {key}\n")

    def release(self, *args):
        return subprocess.run([str(self.repo / "scripts/release.sh"), *args], env=self.env, cwd=self.repo,
                              stdin=subprocess.DEVNULL, capture_output=True, text=True)

    def in_terminal(self, typed, *args):
        """The same run with a terminal on standard input, where a person types."""
        ours, theirs = pty.openpty()
        os.write(ours, typed.encode())
        try:
            return subprocess.run([str(self.repo / "scripts/release.sh"), *args], env=self.env, cwd=self.repo,
                                  stdin=theirs, capture_output=True, text=True)
        finally:
            os.close(ours)
            os.close(theirs)

    def github(self, tag="v1.2.3"):
        store = self.state / "releases.json"
        return json.loads(store.read_text()).get(tag) if store.exists() else None

    def tag(self):
        result = subprocess.run(["git", "-C", str(self.origin), "rev-parse", "-q", "--verify", "refs/tags/v1.2.3"],
                                env=self.env, capture_output=True, text=True)
        return result.stdout.strip() or None

    def assert_refused(self, result, message):
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(message, result.stderr)
        self.assertIsNone(self.tag())
        self.assertTrue(self.github() is None or self.github()["isDraft"])

    def prepare(self):
        """Prepares a draft; returns the short commit its app shows, which confirms the smoke check."""
        result = self.release("prepare")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.github()["isDraft"])
        return self.short()

    def short(self):
        return self.git("rev-parse", "--short=7", "HEAD")

    def publish(self, commit):
        return self.release("publish", "--smoke-passed", commit)

    def test_a_run_nobody_confirms_stops_at_a_draft(self):
        for args in [[], ["prepare"]]:
            with self.subTest(args):
                result = self.release(*args)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(self.github()["isDraft"])
                self.assertEqual(sorted(self.github()["assets"]), ["Sprava-1.2.3.zip", "appcast.xml"])
                self.assertIsNone(self.tag())
                self.assertIn("./scripts/release.sh publish --smoke-passed " + self.short(), result.stdout)

    def test_a_confirmed_draft_is_published_and_tagged_although_main_moved_on(self):
        commit = self.git("rev-parse", "HEAD")
        tried = self.prepare()
        # What moved includes a workflow file, which GitHub holds against a release that targets an older commit.
        (self.repo / ".github/workflows").mkdir(parents=True)
        (self.repo / ".github/workflows/invented.yml").write_text("on: push\n")
        self.commit("Later work")
        result = self.publish(tried)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.github()["isDraft"])
        self.assertTrue(self.github()["latest"])
        self.assertEqual(self.github()["targetCommitish"], "main")    # so it can still be edited, to withdraw it
        self.assertEqual(self.tag(), commit)
        self.assertEqual((self.state / "builds").read_text(), "built\n")
        for step in [["prepare"], ["publish", "--smoke-passed", tried]]:
            result = self.release(*step)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("already published", result.stderr)

    def test_in_a_terminal_one_command_publishes_once_the_commit_is_typed(self):
        result = self.in_terminal("looks fine\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.github()["isDraft"])
        self.assertIsNone(self.tag())
        result = self.in_terminal(self.short() + "\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.github()["isDraft"])

    def test_publishing_needs_a_smoke_confirmation_for_this_build(self):
        self.prepare()
        self.assert_refused(self.release("publish"), "smoke")
        self.assert_refused(self.publish("1.2.3"), "1.2.3")

    def test_the_whole_suite_must_have_passed_on_these_sources(self):
        self.passes().write_text("swift:SomeTests 0123\n")
        self.assert_refused(self.release("prepare"), "SPRAVA_FULL_SUITE=1 ./scripts/git-hooks/test-tree.sh")
        self.assertFalse((self.state / "builds").exists())
        self.record_suite()
        tried = self.prepare()
        self.passes().unlink()
        self.assert_refused(self.publish(tried), "SPRAVA_FULL_SUITE=1")

    def test_only_the_prepared_draft_is_published(self):
        self.assert_refused(self.publish(self.short()), "release.sh prepare")
        tried = self.prepare()
        releases = json.loads((self.state / "releases.json").read_text())
        releases["v1.2.3"]["assets"]["appcast.xml"] = "sha256:" + "0" * 64
        (self.state / "releases.json").write_text(json.dumps(releases))
        self.assert_refused(self.publish(tried), "appcast.xml")

    def test_a_github_that_does_not_answer_is_not_taken_for_a_missing_draft(self):
        tried = self.prepare()
        (self.state / "offline").touch()
        result = self.publish(tried)
        self.assert_refused(result, "error connecting")
        self.assertNotIn("release.sh prepare", result.stderr)

    def test_a_commit_that_left_main_is_not_published(self):
        first = self.git("rev-parse", "HEAD")
        tried = self.prepare()
        self.git("commit", "-q", "--amend", "-m", "Rewritten")
        self.git("push", "-q", "--force", "origin", "HEAD:main")
        self.assertNotEqual(self.git("rev-parse", "HEAD"), first)
        self.assert_refused(self.publish(tried), "not on main")

    def test_a_fix_after_a_failed_smoke_check_replaces_the_draft_under_the_same_version(self):
        earlier = self.prepare()
        before = self.github()["assets"]["Sprava-1.2.3.zip"]
        (self.repo / "Resources/fix").write_text("fix\n")
        fixed = self.commit("Fix what the smoke check found")
        self.record_suite()
        self.prepare()
        self.assertEqual(self.github()["targetCommitish"], fixed)
        self.assertNotEqual(self.github()["assets"]["Sprava-1.2.3.zip"], before)
        # A smoke check of the replaced build does not cover this one.
        self.assert_refused(self.publish(earlier), earlier)
        self.assertEqual(self.publish(self.short()).returncode, 0)
        self.assertEqual(self.tag(), fixed)

    def test_a_version_whose_tag_names_another_commit_is_not_reused(self):
        self.git("push", "-q", "origin", "HEAD:refs/tags/v1.2.3")
        (self.repo / "Resources/later").write_text("later\n")
        self.commit("Later work")
        self.record_suite()
        result = self.release("prepare")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Bump the app version", result.stderr)
        self.assertFalse((self.state / "builds").exists())


unittest.main(argv=[sys.argv[0]])
PY
