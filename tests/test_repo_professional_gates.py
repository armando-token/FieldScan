"""Automated repository professionalism, documentation, Mermaid, and CI workflow tests."""

from __future__ import annotations

from pathlib import Path
import re
import yaml

REPO_ROOT = Path(__file__).resolve().parents[1]

MD_LINK_RE = re.compile(r"\[[^\]]*\]\(([^)]+)\)")
HTML_SRC_HREF_RE = re.compile(r'(?:src|href)="([^"]+)"')


def _extract_relative_targets(markdown_text: str) -> list[str]:
    targets: list[str] = []
    # Strip fenced code blocks before scanning links
    stripped = re.sub(r"```[\s\S]*?```", "", markdown_text)
    for raw in MD_LINK_RE.findall(stripped) + HTML_SRC_HREF_RE.findall(stripped):
        target = raw.strip().split("#", 1)[0].strip()
        if not target:
            continue
        if target.startswith(("http://", "https://", "mailto:", "data:")):
            continue
        targets.append(target)
    return targets


def test_required_governance_files_exist() -> None:
    required = [
        "README.md",
        "ARCHITECTURE.md",
        "SECURITY.md",
        "CONTRIBUTING.md",
        "LICENSE",
        ".github/PULL_REQUEST_TEMPLATE.md",
        ".github/ISSUE_TEMPLATE/bug_report.yml",
        ".github/ISSUE_TEMPLATE/feature_request.yml",
        "docs/images/fieldscan_hero.jpg",
    ]
    missing = [rel for rel in required if not (REPO_ROOT / rel).exists()]
    assert not missing, f"Missing required repository files: {missing}"


def test_ci_workflow_yaml_if_present_covers_edge_and_cloud() -> None:
    ci_path = REPO_ROOT / ".github" / "workflows" / "ci.yml"
    if not ci_path.exists():
        return
    workflow = yaml.safe_load(ci_path.read_text(encoding="utf-8"))
    assert isinstance(workflow, dict)
    assert "jobs" in workflow
    jobs = workflow["jobs"]
    assert "edge-audit-and-tests" in jobs
    assert "cloud-cad-v2-tests" in jobs
    edge_steps = "\n".join(str(s.get("run", "")) for s in jobs["edge-audit-and-tests"]["steps"])
    assert "audit_no_regressions.py" in edge_steps
    assert "sync_manifest.py" in edge_steps
    assert "pytest" in edge_steps
    cloud_steps = "\n".join(str(s.get("run", "")) for s in jobs["cloud-cad-v2-tests"]["steps"])
    assert "pytest" in cloud_steps


def test_readme_and_architecture_have_no_broken_relative_links() -> None:
    broken: list[str] = []
    for doc_name in ("README.md", "ARCHITECTURE.md", "SECURITY.md", "CONTRIBUTING.md"):
        doc_path = REPO_ROOT / doc_name
        text = doc_path.read_text(encoding="utf-8")
        for rel in _extract_relative_targets(text):
            resolved = (doc_path.parent / rel).resolve()
            if not resolved.exists():
                broken.append(f"{doc_name} -> {rel}")
    assert not broken, f"Broken relative documentation links: {broken}"


def test_mermaid_diagrams_are_present_and_balanced() -> None:
    readme = (REPO_ROOT / "README.md").read_text(encoding="utf-8")
    arch = (REPO_ROOT / "ARCHITECTURE.md").read_text(encoding="utf-8")

    for name, content, min_blocks in (
        ("README.md", readme, 2),
        ("ARCHITECTURE.md", arch, 6),
    ):
        mermaid_starts = len(re.findall(r"^```mermaid\s*$", content, flags=re.MULTILINE))
        fence_count = len(re.findall(r"^```", content, flags=re.MULTILINE))
        assert mermaid_starts >= min_blocks, (
            f"{name} expected at least {min_blocks} Mermaid diagrams, found {mermaid_starts}"
        )
        assert fence_count % 2 == 0, f"{name} has unbalanced fenced code blocks ({fence_count})"


def test_readme_references_real_python_edge_modules() -> None:
    readme = (REPO_ROOT / "README.md").read_text(encoding="utf-8")
    arch = (REPO_ROOT / "ARCHITECTURE.md").read_text(encoding="utf-8")
    # Ensure deprecated/non-existent module filenames do not reappear
    for stale in ("cad_builder.py", "video_scanner.py", "escalator.py"):
        assert stale not in readme, f"Stale filename `{stale}` found in README.md"
        assert stale not in arch, f"Stale filename `{stale}` found in ARCHITECTURE.md"
