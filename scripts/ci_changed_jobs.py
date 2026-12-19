#!/usr/bin/env python3
"""Determine which GitHub Actions CI jobs and sub-checks need to run.

Maps changed repository paths to the exact jobs and checks affected by them.
Fails closed (runs every job) when:
  - triggered manually (workflow_dispatch) or labeled for a full run;
  - CI orchestration itself changed (.github/workflows/ci.yml or this script);
  - git history cannot prove the exact diff (force-push, missing base commit);
  - any changed file is not recognized by either a component rule or the
    explicit non-CI documentation/metadata allowlist.
"""

from __future__ import annotations

import argparse
import os
import posixpath
import subprocess
import sys
from pathlib import Path
from typing import Iterable, Sequence

ZERO_SHA = "0" * 40

# Outputs emitted to GITHUB_OUTPUT in stable order.
OUTPUT_KEYS: tuple[str, ...] = (
    "run_all",
    "tailnet_probe",
    "relay",
    "relay_go",
    "protocol",
    "workflows",
    "scripts",
    "web",
    "web_admin",
    "container",
    "mobile_ios",
    "mobile_ios_app",
    "native_host",
)

# Paths that trigger a full CI run across every job.
FULL_CI_PATHS: frozenset[str] = frozenset(
    {
        ".github/workflows/ci.yml",
        "scripts/ci_changed_jobs.py",
    }
)

# Directories where protocol/generate.mjs emits generated sources.
# Any hand-edit to a generated file here must re-run protocol/generate.mjs --check.
GENERATED_PROTOCOL_PREFIXES: tuple[str, ...] = (
    "core/protocol/",
    "mobile/ios/Modules/RctlProtocol/Sources/RctlProtocol/",
    "relay/internal/relay/",
    "relay/web-admin/src/lib/",
    "web/src/lib/",
)

# Explicit non-CI repository metadata and documentation files.
IGNORED_EXACT_PATHS: frozenset[str] = frozenset(
    {
        ".github/CODEOWNERS",
        ".github/dependabot.yml",
        ".github/pull_request_template.md",
        "LICENSE",
        "relay.env.example",
    }
)

IGNORED_PREFIXES: tuple[str, ...] = (
    ".github/ISSUE_TEMPLATE/",
    "docs/",
    "mobile/android/",
    "scripts/experiments/",
    "web/legacy/",
)

# Protocol tooling/dependency files that only affect protocol validation itself.
PROTOCOL_TOOLING_PATHS: frozenset[str] = frozenset(
    {
        "protocol/check.mjs",
        "protocol/package-lock.json",
        "protocol/package.json",
    }
)

# Scripts verified by the Linux `relay` job (shell syntax, release/deploy tests,
# package staging, and CI path-filter unit tests).
LINUX_SCRIPT_PATHS: frozenset[str] = frozenset(
    {
        "scripts/assemble_release_set.sh",
        "scripts/deploy-relay.sh",
        "scripts/deploy.sh",
        "scripts/install.sh",
        "scripts/release.sh",
        "scripts/release_check.sh",
        "scripts/stage_package.py",
        "scripts/test_ci_changed_jobs.py",
        "scripts/test_release_scripts.sh",
        "scripts/test_release_tooling.sh",
        "scripts/test_stage_package.py",
        "scripts/verify_release_draft.sh",
    }
)

# Scripts executed by `relay` Go tests.
RELAY_GO_SCRIPT_PATHS: frozenset[str] = frozenset(
    {
        "scripts/assemble_release_set.sh",
        "scripts/verify_update_catalog.sh",
    }
)

# Scripts dedicated to the native iOS controller build/test workflow.
MOBILE_IOS_SCRIPT_PATHS: frozenset[str] = frozenset(
    {
        "scripts/build-libghostty-vt.sh",
        "scripts/publish-libghostty-vt.sh",
        "scripts/test-mobile-ios.sh",
        "scripts/typecheck-mobile-ios13.sh",
    }
)

# Scripts tested by `make test` on macOS (packaging, personalization, signing,
# APT publishing, and native WebRTC ownership) or used to build device packages.
NATIVE_HOST_SCRIPT_PATHS: frozenset[str] = frozenset(
    {
        "scripts/build-packages.sh",
        "scripts/build-rootless.sh",
        "scripts/inspect_public_deb.py",
        "scripts/make-device-deb.sh",
        "scripts/personalize_deb.sh",
        "scripts/publish_apt_release.sh",
        "scripts/release_check.sh",
        "scripts/stage_package.py",
        "scripts/test-webrtc-ownership.sh",
        "scripts/test_build_packages.py",
        "scripts/test_personalize_deb.sh",
        "scripts/test_publish_apt_release.sh",
        "scripts/test_stage_package.py",
        "scripts/test_verify_update_signing_key.sh",
        "scripts/verify-update-signing-key.sh",
        "scripts/verify_update_catalog.sh",
    }
)

# Developer-only helper scripts not exercised by automated CI suites.
MANUAL_HELPER_SCRIPT_PATHS: frozenset[str] = frozenset(
    {
        "scripts/audio.sh",
        "scripts/grab_frame.py",
        "scripts/smoke_relay.sh",
    }
)

NATIVE_PREFIXES: tuple[str, ...] = (
    "app/",
    "audio/",
    "core/",
    "daemon/",
    "mk/",
    "springboard/",
    "tests/",
    "third_party/",
    "updater/",
)


def _all_enabled() -> dict[str, bool]:
    return {key: True for key in OUTPUT_KEYS}


def _all_disabled() -> dict[str, bool]:
    return {key: False for key in OUTPUT_KEYS}


def normalize_path(raw: str) -> str:
    path = raw.strip().replace("\\", "/")
    while path.startswith("./"):
        path = path[2:]
    return path


def is_generated_protocol_file(path: str) -> bool:
    if not any(path.startswith(prefix) for prefix in GENERATED_PROTOCOL_PREFIXES):
        return False
    base = posixpath.basename(path)
    return (
        base.endswith((".generated.h", ".generated.swift", ".generated.ts"))
        or base.endswith("_generated.go")
    )


def is_ignored_path(path: str) -> bool:
    if path in IGNORED_EXACT_PATHS:
        return True
    if any(path.startswith(prefix) for prefix in IGNORED_PREFIXES):
        return True
    base = posixpath.basename(path)
    if base == ".gitignore":
        return True
    # layout/README.md is explicitly verified by scripts/test_stage_package.py.
    if path.endswith(".md") and not path.startswith("layout/"):
        return True
    return False


def classify_paths(paths: Iterable[str]) -> tuple[dict[str, bool], list[str]]:
    """Classify changed repository paths into CI job flags and reasons."""
    result = _all_disabled()
    reasons: list[str] = []
    unclassified: list[str] = []

    normalized = [p for p in (normalize_path(raw) for raw in paths) if p]
    if not normalized:
        reasons.append("No changed files detected.")
        return result, reasons

    for path in normalized:
        if path in FULL_CI_PATHS:
            reasons.append(f"Full CI triggered by `{path}`.")
            return _all_enabled(), reasons

        if is_ignored_path(path):
            continue

        matched = False

        if is_generated_protocol_file(path):
            result["protocol"] = True
            matched = True

        if path.startswith(".github/workflows/"):
            result["workflows"] = True
            matched = True

        elif path == ".dockerignore":
            result["container"] = True
            matched = True

        elif path == "control":
            result["scripts"] = True
            result["web"] = True
            result["container"] = True
            result["native_host"] = True
            matched = True

        elif path == "Makefile":
            result["native_host"] = True
            matched = True

        elif path.startswith("layout/"):
            result["scripts"] = True
            result["native_host"] = True
            if path == "layout/usr/local/share/rctl/update-public-key.pem":
                result["relay_go"] = True
            matched = True

        elif path in PROTOCOL_TOOLING_PATHS:
            result["protocol"] = True
            matched = True

        elif path.startswith("protocol/"):
            result["protocol"] = True
            result["relay_go"] = True
            result["web"] = True
            result["web_admin"] = True
            result["container"] = True
            result["mobile_ios"] = True
            result["native_host"] = True
            matched = True

        elif path.startswith("tools/tailnet-probe/"):
            result["tailnet_probe"] = True
            matched = True

        elif path.startswith("relay/web-admin/"):
            result["web_admin"] = True
            result["container"] = True
            matched = True

        elif path.startswith("relay/"):
            result["relay_go"] = True
            result["container"] = True
            matched = True

        elif path.startswith("web/"):
            result["web"] = True
            result["container"] = True
            matched = True

        elif path.startswith("mobile/ios/"):
            result["mobile_ios"] = True
            result["mobile_ios_app"] = True
            matched = True

        elif any(path.startswith(prefix) for prefix in NATIVE_PREFIXES):
            result["native_host"] = True
            matched = True

        elif path.startswith("scripts/"):
            if path in LINUX_SCRIPT_PATHS:
                result["scripts"] = True
                matched = True
            if path in RELAY_GO_SCRIPT_PATHS:
                result["relay_go"] = True
                matched = True
            if path in MOBILE_IOS_SCRIPT_PATHS:
                result["mobile_ios"] = True
                result["mobile_ios_app"] = True
                matched = True
            if path in NATIVE_HOST_SCRIPT_PATHS:
                result["native_host"] = True
                matched = True
            if path in MANUAL_HELPER_SCRIPT_PATHS:
                matched = True

        if not matched:
            unclassified.append(path)

    if unclassified:
        sample = ", ".join(f"`{p}`" for p in unclassified[:5])
        suffix = f" (+{len(unclassified) - 5} more)" if len(unclassified) > 5 else ""
        reasons.append(f"Fail-closed full CI for unclassified path(s): {sample}{suffix}.")
        return _all_enabled(), reasons

    result["relay"] = any(
        result[key] for key in ("relay_go", "protocol", "workflows", "scripts")
    )
    enabled = [k for k in OUTPUT_KEYS if k != "run_all" and result[k]]
    if enabled:
        reasons.append(
            f"Classified {len(normalized)} changed file(s) -> enabled: {', '.join(enabled)}."
        )
    else:
        reasons.append(
            f"All {len(normalized)} changed file(s) are docs/metadata only; skipping build/test jobs."
        )
    return result, reasons


def _git(args: Sequence[str], cwd: Path | None = None) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(
        ["git", *args],
        cwd=str(cwd) if cwd else None,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )


def _git_commit_exists(rev: str, cwd: Path | None = None) -> bool:
    if not rev or rev == ZERO_SHA:
        return False
    return _git(["cat-file", "-e", f"{rev}^{{commit}}"], cwd=cwd).returncode == 0


def _git_diff_names(args: Sequence[str], cwd: Path | None = None) -> list[str] | None:
    proc = _git(["diff", "--no-renames", "--name-only", "-z", *args], cwd=cwd)
    if proc.returncode != 0:
        return None
    return [item.decode("utf-8", errors="surrogateescape") for item in proc.stdout.split(b"\0") if item]


def resolve_changed_files(
    *,
    event_name: str,
    base_sha: str = "",
    head_sha: str = "",
    before_sha: str = "",
    after_sha: str = "",
    forced: bool = False,
    cwd: Path | None = None,
) -> tuple[list[str] | None, str]:
    """Return (changed_files, note). Returns (None, reason) to fail closed."""
    if event_name == "pull_request":
        # On pull_request events, actions/checkout checks out GitHub's synthetic
        # merge commit (HEAD^1 = base branch, HEAD^2 = PR head). Diffing HEAD^1..HEAD
        # yields the exact file set introduced by merging the PR.
        if _git_commit_exists("HEAD^1", cwd=cwd) and _git_commit_exists("HEAD^2", cwd=cwd):
            files = _git_diff_names(["HEAD^1", "HEAD"], cwd=cwd)
            if files is not None:
                return files, "diffed pull_request merge commit (HEAD^1..HEAD)"
        if _git_commit_exists(base_sha, cwd=cwd) and _git_commit_exists(head_sha, cwd=cwd):
            files = _git_diff_names([f"{base_sha}...{head_sha}"], cwd=cwd)
            if files is not None:
                return files, f"diffed pull_request merge-base ({base_sha[:12]}...{head_sha[:12]})"
        return None, "unable to resolve pull_request git diff range"

    if event_name == "push":
        if forced:
            return None, "push event was force-pushed"
        if not before_sha or before_sha == ZERO_SHA:
            return None, "push event has no previous commit (new branch or zero before SHA)"
        target = after_sha or "HEAD"
        if _git_commit_exists(before_sha, cwd=cwd) and _git_commit_exists(target, cwd=cwd):
            files = _git_diff_names([before_sha, target], cwd=cwd)
            if files is not None:
                return files, f"diffed push range ({before_sha[:12]}..{target[:12]})"
        return None, f"unable to resolve push git diff range ({before_sha[:12]}..{target[:12]})"

    return None, f"unhandled event `{event_name}`"


def render_summary(result: dict[str, bool], reasons: Sequence[str], changed_count: int | None) -> str:
    lines = ["### CI Path Filter", ""]
    for reason in reasons:
        lines.append(f"- {reason}")
    if changed_count is not None:
        lines.append(f"- Changed files inspected: `{changed_count}`")
    lines.extend(
        [
            "",
            "| Job / Scope | Run |",
            "| --- | --- |",
        ]
    )
    labels = [
        ("relay (Go)", "relay_go"),
        ("relay (protocol)", "protocol"),
        ("relay (workflows)", "workflows"),
        ("relay (scripts)", "scripts"),
        ("web (web)", "web"),
        ("web (relay/web-admin)", "web_admin"),
        ("container", "container"),
        ("tailnet-probe", "tailnet_probe"),
        ("mobile-ios-contracts (packages)", "mobile_ios"),
        ("mobile-ios-contracts (simulator app/UI)", "mobile_ios_app"),
        ("native-host-tests", "native_host"),
    ]
    for label, key in labels:
        state = "run" if result[key] else "skip"
        lines.append(f"| `{label}` | {state} |")
    lines.append("")
    return "\n".join(lines)


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--event-name", default=os.environ.get("GITHUB_EVENT_NAME", ""))
    parser.add_argument("--base-sha", default="")
    parser.add_argument("--head-sha", default="")
    parser.add_argument("--before-sha", default="")
    parser.add_argument("--after-sha", default=os.environ.get("GITHUB_SHA", ""))
    parser.add_argument("--forced", default="false")
    parser.add_argument("--force-all", default="false")
    parser.add_argument("--files-file", default="")
    parser.add_argument("--github-output", default=os.environ.get("GITHUB_OUTPUT", ""))
    parser.add_argument(
        "--github-step-summary", default=os.environ.get("GITHUB_STEP_SUMMARY", "")
    )
    args = parser.parse_args(argv)

    force_all = args.force_all.lower() == "true" or args.event_name in {
        "workflow_dispatch",
        "schedule",
    }
    forced_push = args.forced.lower() == "true"

    changed_count: int | None = None
    if force_all:
        result = _all_enabled()
        reasons = [f"Full CI requested (event=`{args.event_name}`, force_all=`{args.force_all}`)."]
    elif args.files_file:
        raw_lines = Path(args.files_file).read_text(encoding="utf-8").splitlines()
        changed_count = len([line for line in raw_lines if line.strip()])
        result, reasons = classify_paths(raw_lines)
    else:
        files, note = resolve_changed_files(
            event_name=args.event_name,
            base_sha=args.base_sha,
            head_sha=args.head_sha,
            before_sha=args.before_sha,
            after_sha=args.after_sha,
            forced=forced_push,
        )
        if files is None:
            result = _all_enabled()
            reasons = [f"Fail-closed full CI: {note}."]
        else:
            changed_count = len(files)
            result, cls_reasons = classify_paths(files)
            reasons = [note, *cls_reasons]

    output_lines = [f"{key}={'true' if result[key] else 'false'}" for key in OUTPUT_KEYS]
    if args.github_output:
        with open(args.github_output, "a", encoding="utf-8") as fh:
            fh.write("\n".join(output_lines) + "\n")
    else:
        sys.stdout.write("\n".join(output_lines) + "\n")

    summary = render_summary(result, reasons, changed_count)
    if args.github_step_summary:
        with open(args.github_step_summary, "a", encoding="utf-8") as fh:
            fh.write(summary)
    else:
        sys.stderr.write(summary)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
