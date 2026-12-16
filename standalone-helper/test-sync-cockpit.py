"""Exercise source update staging against a local fixture repository."""
import importlib.util
import hashlib
import json
import unittest
from unittest.mock import patch
import cockpit_update as updater
from pathlib import Path
from tempfile import TemporaryDirectory

spec = importlib.util.spec_from_file_location("cockpit_sync", Path(__file__).with_name("sync-cockpit.py"))
sync = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sync)


class SyncTests(unittest.TestCase):
    def setUp(self):
        # Keep synthetic repository data under this project's runtime directory.
        owner = sync.PROJECT_ROOT / ".runtime" / "cockpit-sync-tests"
        owner.mkdir(parents=True, exist_ok=True)
        self.owner = owner.resolve()
        self.temp = TemporaryDirectory(dir=owner)
        self.root = Path(self.temp.name)
        self.repo = self.root / "repo"
        self.project = self.root / "project"
        self.repo.mkdir()
        self.project.mkdir()
        sync.git(self.repo, "init", "--quiet")
        sync.git(self.repo, "config", "user.name", "Fixture")
        sync.git(self.repo, "config", "user.email", "fixture@example.invalid")
        self.module = "src-tauri/src/modules/process_codex_package_launcher.rs"
        self.windows = "src-tauri/src/modules/process_codex_windows_launch.rs"
        self.write(self.repo, self.module, b"baseline helper\n")
        self.write(self.repo, self.windows, b"baseline windows\n")
        self.write(self.repo, "README.md", b"fixture license\n")
        self.write(self.repo, "unrelated.txt", b"baseline\n")
        self.commit("baseline")
        self.baseline = sync.git(self.repo, "rev-parse", "HEAD").decode().strip()
        self.manifest = {
            "baseline_commit": self.baseline,
            "tracked_paths": ["src-tauri/src/modules/process_codex_*.rs", "README.md"],
            "local_files": ["standalone-helper/src/main.rs"],
        }
        self.write(self.project, "standalone-helper/src/main.rs", b"local adaptation\n")

    def tearDown(self):
        if self.root.resolve().parent != self.owner:
            raise ValueError("Fixture cleanup escaped its owner.")
        # Git object files can be read-only on Windows; let Git clean its fixture,
        # then remove the verified, test-owned temporary directory.
        git_dir = self.repo / ".git"
        for path in git_dir.rglob("*"):
            if path.is_file():
                path.chmod(0o666)
        self.temp.cleanup()

    def write(self, root, relative, content):
        target = root / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(content)

    def commit(self, message):
        sync.git(self.repo, "add", ".")
        sync.git(self.repo, "commit", "--quiet", "-m", message)

    def test_current_source_and_unrelated_commit(self):
        self.assertEqual(sync.inspect(self.repo, self.manifest, "HEAD")["Status"], "current")
        self.write(self.repo, "unrelated.txt", b"updated\n")
        self.commit("unrelated")
        report = sync.inspect(self.repo, self.manifest, "HEAD")
        self.assertEqual(report["ChangedFiles"], [])
        self.assertTrue(report["BaselineAdvanceAvailable"])

    def test_prepare_captures_source_versions_and_preserves_dirty_checkout(self):
        self.write(self.repo, self.module, b"new upstream\n")
        self.commit("new helper")
        self.write(self.repo, self.module, b"uncommitted work\n")
        before = sync.git(self.repo, "status", "--porcelain")
        report = sync.inspect(self.repo, self.manifest, "HEAD")
        self.assertEqual(report["Status"], "needs_review")
        self.assertEqual(report["ChangedFiles"], [self.module])
        output = self.project / ".runtime" / "cockpit-sync" / "candidate"
        sync.prepare(self.repo, self.project, self.manifest, report, output)
        self.assertEqual((output / "baseline" / self.module).read_bytes(), b"baseline helper\n")
        self.assertEqual((output / "upstream" / self.module).read_bytes(), b"new upstream\n")
        self.assertEqual((output / "upstream" / self.windows).read_bytes(), b"baseline windows\n")
        self.assertEqual((output / "local/standalone-helper/src/main.rs").read_bytes(), b"local adaptation\n")
        self.assertEqual(sync.git(self.repo, "status", "--porcelain"), before)
        self.assertEqual((self.repo / self.module).read_bytes(), b"uncommitted work\n")
        with self.assertRaises(FileExistsError):
            sync.prepare(self.repo, self.project, self.manifest, report, output)

    def test_deleted_upstream_module_and_output_boundary(self):
        (self.repo / self.windows).unlink()
        self.commit("remove windows module")
        report = sync.inspect(self.repo, self.manifest, "HEAD")
        self.assertEqual(report["ChangedFiles"], [self.windows])
        with self.assertRaises(ValueError):
            sync.prepare(self.repo, self.project, self.manifest, report, self.root / "outside")
        self.assertFalse((self.root / "outside").exists())
        output = self.project / ".runtime" / "cockpit-sync" / "deletion"
        sync.prepare(self.repo, self.project, self.manifest, report, output)
        self.assertTrue((output / "baseline" / self.windows).exists())
        self.assertFalse((output / "upstream" / self.windows).exists())


    def update_fixture(self):
        import difflib
        helper = self.project / "standalone-helper"
        self.manifest.update({
            "imported_module": self.module,
            "vendored_module": "cockpit-upstream/process_codex_package_launcher.rs",
            "generated_module": "src/cockpit_package_launcher.rs",
            "patch": "patches/package-launcher.patch",
            "recipe_files": ["Cargo.toml", "Cargo.lock", "src/main.rs", "src/instance_launch.rs", "patches/package-launcher.patch", "test-package-helper.ps1"],
        })
        source = b"header0\nheader1\nheader2\nheader3\nheader4\nheader5\nbaseline helper\nfooter0\nfooter1\nfooter2\nfooter3\nfooter4\n"
        adapted = source.replace(b"baseline helper\n", b"baseline helper\nlocal adapter\n")
        self.write(self.repo, self.module, source)
        self.commit("update fixture baseline")
        self.manifest["baseline_commit"] = sync.git(self.repo, "rev-parse", "HEAD").decode().strip()
        self.helper_source = source
        patch = "".join(difflib.unified_diff(
            source.decode().splitlines(True), adapted.decode().splitlines(True),
            fromfile="a/src/cockpit_package_launcher.rs", tofile="b/src/cockpit_package_launcher.rs",
        ))
        for relative in self.manifest["recipe_files"]:
            self.write(helper, relative, b"fixture recipe\n")
        self.write(helper, self.manifest["patch"], patch.encode())
        self.write(helper, self.manifest["vendored_module"], source)
        self.write(helper, self.manifest["generated_module"], adapted)
        self.write(helper, "cockpit-upstream/README.upstream.md", b"fixture license\n")
        self.write(helper, "cockpit-upstream.json", json.dumps(self.manifest).encode())
        self.write(helper, "package-launchers/old/codex-instance-helper.exe", b"old-launcher")
        previous = {
            "schema_version": 1, "upstream_commit": "old",
            "recipe_sha256": "old",
            "relative_path": "package-launchers/old/codex-instance-helper.exe",
            "sha256": hashlib.sha256(b"old-launcher").hexdigest(),
        }
        self.write(helper, "package-launcher-active.json", json.dumps(previous).encode())
        return helper

    def prepared(self, name):
        report = sync.inspect(self.repo, self.manifest, "HEAD")
        output = self.project / ".runtime/cockpit-sync" / name
        sync.prepare(self.repo, self.project, self.manifest, report, output)
        return report, output

    def fake_builder(self, failure=None, on_verified=None):
        original = updater.run_logged

        def run(args, cwd, log):
            if args[0] == "git":
                return original(args, cwd, log)
            if args[0] == "cargo":
                if failure == "build":
                    raise ValueError("fixture compiler failure")
                target = Path(args[args.index("--target-dir") + 1])
                if "build" in args:
                    self.write(target, "release/codex-instance-helper.exe", b"verified-new-launcher")
                return b"fixture build passed"
            if failure == "preflight":
                raise ValueError("fixture preflight failure")
            if on_verified:
                on_verified()
            return b'{"Status":"passed","NoWindow":true}'
        return run

    def test_update_preserves_previous_binary_and_reuses_verified_recipe(self):
        helper = self.update_fixture()
        previous = (helper / "package-launcher-active.json").read_bytes()
        latest_source = self.helper_source.replace(b"header0", b"upstream-header0")
        self.write(self.repo, self.module, latest_source)
        self.commit("compatible helper update")
        report, stage = self.prepared("update")
        with patch.object(updater, "run_logged", side_effect=self.fake_builder()):
            result = updater.update(helper, self.manifest, report, stage)
        self.assertEqual(result["Status"], "updated")
        self.assertEqual((helper / "package-launchers/old/codex-instance-helper.exe").read_bytes(), b"old-launcher")
        self.assertEqual((helper / "package-launcher-previous.json").read_bytes(), previous)
        self.assertEqual(Path(result["HelperPath"]).read_bytes(), b"verified-new-launcher")
        self.assertEqual((helper / self.manifest["generated_module"]).read_bytes(), latest_source.replace(b"baseline helper\n", b"baseline helper\nlocal adapter\n"))
        manifest = json.loads((helper / "cockpit-upstream.json").read_text())
        self.manifest = manifest
        report, stage = self.prepared("cached")
        with patch.object(updater, "run_logged", side_effect=self.fake_builder()) as commands:
            self.assertEqual(updater.update(helper, manifest, report, stage)["Verification"], "cached")
            self.assertTrue(all(call.args[0][0] == "git" for call in commands.call_args_list))

    def test_build_and_preflight_failures_leave_active_source_unchanged(self):
        helper = self.update_fixture()
        previous = (helper / "package-launcher-active.json").read_bytes()
        generated = (helper / self.manifest["generated_module"]).read_bytes()
        for failure in ("build", "preflight"):
            report, stage = self.prepared("fail-" + failure)
            with patch.object(updater, "run_logged", side_effect=self.fake_builder(failure)):
                with self.assertRaises(ValueError):
                    updater.update(helper, self.manifest, report, stage)
            self.assertEqual((helper / "package-launcher-active.json").read_bytes(), previous)
            self.assertEqual((helper / self.manifest["generated_module"]).read_bytes(), generated)

    def test_conflicting_upstream_patch_and_local_changes_require_review(self):
        helper = self.update_fixture()
        previous = (helper / "package-launcher-active.json").read_bytes()
        self.write(self.repo, self.module, b"conflicting upstream\n")
        self.commit("incompatible helper")
        report, stage = self.prepared("conflict")
        with self.assertRaises(updater.ReviewRequired):
            updater.update(helper, self.manifest, report, stage)
        self.assertEqual((helper / "package-launcher-active.json").read_bytes(), previous)
        self.write(helper, self.manifest["generated_module"], b"local work outside patch\n")
        report, stage = self.prepared("local-work")
        with self.assertRaises(updater.ReviewRequired):
            updater.update(helper, self.manifest, report, stage)
        self.assertEqual((helper / self.manifest["generated_module"]).read_bytes(), b"local work outside patch\n")

    def test_concurrent_edit_and_other_startup_changes_keep_old_activation(self):
        helper = self.update_fixture()
        previous = (helper / "package-launcher-active.json").read_bytes()
        report, stage = self.prepared("concurrent")
        change = lambda: self.write(helper, "src/main.rs", b"user edit during build\n")
        with patch.object(updater, "run_logged", side_effect=self.fake_builder(on_verified=change)):
            with self.assertRaises(updater.ReviewRequired):
                updater.update(helper, self.manifest, report, stage)
        self.assertEqual((helper / "package-launcher-active.json").read_bytes(), previous)
        self.assertEqual((helper / "src/main.rs").read_bytes(), b"user edit during build\n")
        self.write(self.repo, self.windows, b"changed registration\n")
        self.commit("changed registration")
        report, stage = self.prepared("registration")
        with self.assertRaises(updater.ReviewRequired):
            updater.update(helper, self.manifest, report, stage)

    def test_activation_write_failure_rolls_back_source_metadata(self):
        helper = self.update_fixture()
        previous = (helper / "package-launcher-active.json").read_bytes()
        original_manifest = (helper / "cockpit-upstream.json").read_bytes()
        report, stage = self.prepared("activation-failed")
        original_write = updater.atomic_write
        failed = False

        def write(path, data):
            nonlocal failed
            if path.name == "package-launcher-active.json" and not failed:
                failed = True
                raise OSError("fixture activation failure")
            original_write(path, data)

        with patch.object(updater, "run_logged", side_effect=self.fake_builder()):
            with patch.object(updater, "atomic_write", side_effect=write):
                with self.assertRaises(OSError):
                    updater.update(helper, self.manifest, report, stage)
        self.assertEqual((helper / "package-launcher-active.json").read_bytes(), previous)
        self.assertEqual((helper / "cockpit-upstream.json").read_bytes(), original_manifest)
        self.assertFalse((helper / "package-launcher-previous.json").exists())

    def test_review_covers_changed_companion_files_for_exact_revisions(self):
        helper = self.update_fixture()
        self.write(self.repo, self.windows, b"reviewed registration change\n")
        self.commit("companion update")
        report, stage = self.prepared("reviewed")
        review = {
            "baseline_commit": report["Baseline"],
            "upstream_commit": report["Latest"],
            "reviewed_paths": {self.windows: "Registration is owned by the fixture host."},
        }
        with patch.object(updater, "run_logged", side_effect=self.fake_builder()):
            with self.assertRaises(updater.ReviewRequired):
                updater.update(helper, self.manifest, report, stage, review={**review, "upstream_commit": "stale"})
            with self.assertRaises(updater.ReviewRequired):
                updater.update(helper, self.manifest, report, stage, review={**review, "reviewed_paths": {}})
            result = updater.update(helper, self.manifest, report, stage, review=review)
        self.assertEqual(result["Status"], "updated")
        self.assertEqual(json.loads((stage / "review.json").read_text(encoding="utf-8")), review)

    def test_existing_license_copy_edit_is_preserved(self):
        helper = self.update_fixture()
        self.write(helper, "cockpit-upstream/README.upstream.md", b"local license notes\n")
        report, stage = self.prepared("license-edit")
        with self.assertRaises(updater.ReviewRequired):
            updater.update(helper, self.manifest, report, stage)
        self.assertEqual((helper / "cockpit-upstream/README.upstream.md").read_bytes(), b"local license notes\n")

    def test_interrupted_source_publish_recovers_before_next_update(self):
        helper = self.update_fixture()
        old_manifest = (helper / "cockpit-upstream.json").read_bytes()
        old_active = (helper / "package-launcher-active.json").read_bytes()
        self.write(self.repo, self.module, self.helper_source.replace(b"header0", b"upstream-header0"))
        self.commit("compatible source before interruption")
        report, stage = self.prepared("interrupted")
        original_write = updater.atomic_write

        class PowerLoss(BaseException):
            pass

        def write(path, data):
            if path.name == "cockpit-upstream.json":
                raise PowerLoss()
            original_write(path, data)

        with patch.object(updater, "run_logged", side_effect=self.fake_builder()):
            with patch.object(updater, "atomic_write", side_effect=write):
                with self.assertRaises(PowerLoss):
                    updater.update(helper, self.manifest, report, stage)
        self.assertTrue((helper / "package-launcher-update.pending.json").exists())
        updater.recover_pending(helper)
        self.assertEqual((helper / self.manifest["vendored_module"]).read_bytes(), self.helper_source)
        self.assertEqual((helper / "cockpit-upstream.json").read_bytes(), old_manifest)
        self.assertEqual((helper / "package-launcher-active.json").read_bytes(), old_active)
        self.assertFalse((helper / "package-launcher-update.pending.json").exists())

if __name__ == "__main__":
    unittest.main()
