#!/usr/bin/env python3
"""Unit tests for scripts/ci_changed_jobs.py."""

from __future__ import annotations

import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

import ci_changed_jobs as ci  # noqa: E402


class ClassifyPathsTests(unittest.TestCase):
    def assert_enabled(self, paths: list[str], expected_true: set[str]) -> None:
        result, reasons = ci.classify_paths(paths)
        actual_true = {k for k, v in result.items() if v}
        self.assertEqual(
            actual_true,
            expected_true,
            f"paths={paths!r} reasons={reasons!r}",
        )

    def test_docs_and_metadata_skip_all_jobs(self) -> None:
        self.assert_enabled(
            [
                "README.md",
                "CHANGELOG.md",
                "AGENTS.md",
                "CONTRIBUTING.md",
                "LICENSE",
                "docs/DEVELOPMENT.md",
                "web/README.md",
                "mobile/ios/README.md",
                "mobile/android/README.md",
                "relay/README.md",
                ".gitignore",
                ".github/CODEOWNERS",
                ".github/dependabot.yml",
                ".github/pull_request_template.md",
                ".github/ISSUE_TEMPLATE/bug_report.yml",
                "relay.env.example",
                "web/legacy/index.html",
                "scripts/experiments/LocalTLSProbe.swift",
            ],
            set(),
        )

    def test_web_control_only_runs_web_and_container(self) -> None:
        self.assert_enabled(
            ["web/src/App.tsx", "web/tests/streamAndEngine.test.mjs"],
            {"web", "container"},
        )

    def test_web_admin_only_runs_web_admin_and_container(self) -> None:
        self.assert_enabled(
            ["relay/web-admin/src/App.tsx", "relay/web-admin/tests/lib.test.mjs"],
            {"web_admin", "container"},
        )

    def test_relay_go_only_runs_relay_go_and_container(self) -> None:
        self.assert_enabled(
            ["relay/internal/relay/server.go"],
            {"relay", "relay_go", "container"},
        )

    def test_mobile_ios_only_runs_mobile_ios_full(self) -> None:
        self.assert_enabled(
            ["mobile/ios/App/Application/AppRouter.swift"],
            {"mobile_ios", "mobile_ios_app"},
        )
        self.assert_enabled(
            ["scripts/build-libghostty-vt.sh"],
            {"mobile_ios", "mobile_ios_app"},
        )
        self.assert_enabled(
            ["scripts/publish-libghostty-vt.sh"],
            {"mobile_ios", "mobile_ios_app"},
        )
        self.assert_enabled(
            ["scripts/test-mobile-ios.sh"],
            {"mobile_ios", "mobile_ios_app"},
        )

    def test_native_daemon_change_runs_native_host_only(self) -> None:
        self.assert_enabled(
            ["core/net/HttpStreamServer.mm", "tests/BenchDaemonRegression.mm"],
            {"native_host"},
        )

    def test_deploy_relay_script_only_runs_linux_scripts(self) -> None:
        self.assert_enabled(
            ["scripts/deploy-relay.sh", "scripts/test_release_scripts.sh"],
            {"relay", "scripts"},
        )

    def test_release_check_runs_scripts_and_native_host(self) -> None:
        self.assert_enabled(
            ["scripts/release_check.sh"],
            {"relay", "scripts", "native_host"},
        )

    def test_tailnet_probe_is_isolated(self) -> None:
        self.assert_enabled(
            ["tools/tailnet-probe/main.go"],
            {"tailnet_probe"},
        )

    def test_non_ci_workflow_only_runs_actionlint(self) -> None:
        self.assert_enabled(
            [".github/workflows/release-draft.yml"],
            {"relay", "workflows"},
        )

    def test_ci_workflow_triggers_full_run(self) -> None:
        self.assert_enabled(
            [".github/workflows/ci.yml"],
            set(ci.OUTPUT_KEYS),
        )
        self.assert_enabled(
            ["scripts/ci_changed_jobs.py"],
            set(ci.OUTPUT_KEYS),
        )

    def test_protocol_tooling_only_runs_protocol_check(self) -> None:
        self.assert_enabled(
            ["protocol/package.json", "protocol/package-lock.json", "protocol/check.mjs"],
            {"relay", "protocol"},
        )

    def test_protocol_fixture_runs_every_consumer_except_tailnet_and_ios_ui(self) -> None:
        self.assert_enabled(
            ["protocol/fixtures/capabilities/valid.json"],
            {
                "relay",
                "relay_go",
                "protocol",
                "web",
                "web_admin",
                "container",
                "mobile_ios",
                "native_host",
            },
        )

    def test_protocol_change_with_generated_swift_also_runs_ios_app(self) -> None:
        self.assert_enabled(
            [
                "protocol/limits.json",
                "mobile/ios/Modules/RctlProtocol/Sources/RctlProtocol/WireLimits.generated.swift",
            ],
            {
                "relay",
                "relay_go",
                "protocol",
                "web",
                "web_admin",
                "container",
                "mobile_ios",
                "mobile_ios_app",
                "native_host",
            },
        )

    def test_hand_edited_generated_file_triggers_protocol_check(self) -> None:
        self.assert_enabled(
            ["web/src/lib/guestPermissions.generated.ts"],
            {"relay", "protocol", "web", "container"},
        )
        self.assert_enabled(
            ["core/protocol/ProtocolVersion.generated.h"],
            {"relay", "protocol", "native_host"},
        )
        self.assert_enabled(
            ["core/protocol/ControllerOperations.generated.h"],
            {"relay", "protocol", "native_host"},
        )
        self.assert_enabled(
            ["mobile/ios/Modules/RctlProtocol/Sources/RctlProtocol/ControllerOperations.generated.swift"],
            {"relay", "protocol", "mobile_ios", "mobile_ios_app"},
        )
        # Non-protocol generated files (like Lucide icon paths) should not trigger protocol checks.
        self.assert_enabled(
            ["mobile/ios/App/DesignSystem/Icons/RCIconPaths.generated.swift"],
            {"mobile_ios", "mobile_ios_app"},
        )

    def test_layout_readme_still_triggers_staging_tests(self) -> None:
        self.assert_enabled(
            ["layout/README.md"],
            {"relay", "scripts", "native_host"},
        )

    def test_update_public_key_triggers_relay_go_too(self) -> None:
        self.assert_enabled(
            ["layout/usr/local/share/rctl/update-public-key.pem"],
            {"relay", "relay_go", "scripts", "native_host"},
        )

    def test_control_updates_web_container_scripts_and_native(self) -> None:
        self.assert_enabled(
            ["control"],
            {"relay", "scripts", "web", "container", "native_host"},
        )

    def test_unknown_file_fails_closed_to_all_jobs(self) -> None:
        self.assert_enabled(
            ["mystery-new-component/foo.txt"],
            set(ci.OUTPUT_KEYS),
        )

    def test_all_tracked_files_are_explicitly_classified(self) -> None:
        """No existing tracked file should accidentally trigger fail-closed fallback."""
        tracked = subprocess.check_output(
            ["git", "ls-files"], cwd=ROOT, text=True
        ).splitlines()
        self.assertTrue(tracked)
        unexpected_fallbacks: list[str] = []
        for path in tracked:
            if path in ci.FULL_CI_PATHS:
                continue
            result, reasons = ci.classify_paths([path])
            if result["run_all"]:
                unexpected_fallbacks.append(f"{path}: {reasons}")
        self.assertEqual(
            unexpected_fallbacks,
            [],
            "Tracked files fell through to fail-closed fallback:\n"
            + "\n".join(unexpected_fallbacks),
        )

    def test_generated_protocol_matcher_covers_generator(self) -> None:
        """Ensure every output of protocol/generate.mjs is detected as a generated protocol file."""
        source = (ROOT / "protocol/generate.mjs").read_text(encoding="utf-8")
        quoted = set(re.findall(r"['\"]([a-zA-Z0-9_./-]+\.generated\.[a-z]+|[a-zA-Z0-9_./-]+_generated\.go)['\"]", source))
        self.assertTrue(quoted)
        uncovered = sorted(path for path in quoted if not ci.is_generated_protocol_file(path))
        self.assertEqual(
            uncovered,
            [],
            f"protocol/generate.mjs outputs not recognized by is_generated_protocol_file: {uncovered}",
        )


class GitResolutionTests(unittest.TestCase):
    def _init_repo(self, root: pathlib.Path) -> None:
        subprocess.run(["git", "init", "-q", "-b", "main"], cwd=root, check=True)
        subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=root, check=True)
        subprocess.run(["git", "config", "user.name", "Test"], cwd=root, check=True)

    def test_pull_request_merge_commit_diff_ignores_unrelated_main_commits(self) -> None:
        with tempfile.TemporaryDirectory(prefix="rctl-ci-git-") as tmp:
            repo = pathlib.Path(tmp)
            self._init_repo(repo)
            (repo / "README.md").write_text("base\n", encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=repo, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "base"], cwd=repo, check=True)

            # PR branch changes only web/src/a.ts.
            subprocess.run(["git", "checkout", "-q", "-b", "pr"], cwd=repo, check=True)
            (repo / "web/src").mkdir(parents=True)
            (repo / "web/src/a.ts").write_text("export const a = 1\n", encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=repo, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "pr change"], cwd=repo, check=True)
            pr_head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()

            # Main advances independently with an iOS file.
            subprocess.run(["git", "checkout", "-q", "main"], cwd=repo, check=True)
            (repo / "mobile/ios/App").mkdir(parents=True)
            (repo / "mobile/ios/App/X.swift").write_text("// x\n", encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=repo, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "main ios"], cwd=repo, check=True)
            base_sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()

            # Synthetic PR merge commit (HEAD^1 = main, HEAD^2 = pr_head).
            subprocess.run(["git", "merge", "-q", "--no-ff", "pr", "-m", "merge pr"], cwd=repo, check=True)

            files, _ = ci.resolve_changed_files(
                event_name="pull_request",
                base_sha=base_sha,
                head_sha=pr_head,
                cwd=repo,
            )
            self.assertEqual(files, ["web/src/a.ts"])

    def test_push_range_and_force_push_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory(prefix="rctl-ci-git-") as tmp:
            repo = pathlib.Path(tmp)
            self._init_repo(repo)
            (repo / "README.md").write_text("v1\n", encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=repo, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "c1"], cwd=repo, check=True)
            c1 = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()

            (repo / "docs").mkdir()
            (repo / "docs/a.md").write_text("doc\n", encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=repo, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "c2"], cwd=repo, check=True)
            c2 = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()

            files, _ = ci.resolve_changed_files(
                event_name="push", before_sha=c1, after_sha=c2, forced=False, cwd=repo
            )
            self.assertEqual(files, ["docs/a.md"])

            forced_files, _ = ci.resolve_changed_files(
                event_name="push", before_sha=c1, after_sha=c2, forced=True, cwd=repo
            )
            self.assertIsNone(forced_files)

            zero_files, _ = ci.resolve_changed_files(
                event_name="push", before_sha=ci.ZERO_SHA, after_sha=c2, forced=False, cwd=repo
            )
            self.assertIsNone(zero_files)

    def test_cross_directory_rename_reports_both_old_and_new_paths(self) -> None:
        with tempfile.TemporaryDirectory(prefix="rctl-ci-rename-") as tmp:
            repo = pathlib.Path(tmp)
            self._init_repo(repo)
            (repo / "web/src").mkdir(parents=True)
            (repo / "web/src/move_me.ts").write_text("export const x = 'identical content for git rename detection';\n", encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=repo, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "add web file"], cwd=repo, check=True)
            c1 = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()

            (repo / "docs").mkdir()
            subprocess.run(["git", "mv", "web/src/move_me.ts", "docs/moved.md"], cwd=repo, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "move web file to docs"], cwd=repo, check=True)
            c2 = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()

            files, _ = ci.resolve_changed_files(
                event_name="push", before_sha=c1, after_sha=c2, forced=False, cwd=repo
            )
            self.assertEqual(sorted(files or []), ["docs/moved.md", "web/src/move_me.ts"])
            result, _ = ci.classify_paths(files or [])
            self.assertTrue(result["web"])
            self.assertTrue(result["container"])


if __name__ == "__main__":
    unittest.main()
