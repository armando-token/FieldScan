"""Edge Hybrid AI Contract Tests: Dynamic Tool Loadout (<= 12), Native Tool Validation, Cached Datasheet & Assistant Routes."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

from fastapi.testclient import TestClient

from fieldscan.copilot_registry import (
    build_cached_datasheet_context,
    build_dynamic_tool_loadout,
    validate_structured_tool_calls,
)
import fieldscan.server as server_mod

PROJECT_ROOT = Path(__file__).resolve().parents[1]


def test_dynamic_tool_loadout_bounds_and_safety() -> None:
    # Bundled THT-02: never exceeds 12 tools, valid Bedrock/Anthropic names, no Modbus write tools
    tools_default = build_dynamic_tool_loadout("Inspect the rear cable and open wiring page", descriptor=None, max_tools=12)
    assert 1 <= len(tools_default) <= 12
    names = {t["name"] for t in tools_default}
    assert "camera__capture_roi" in names
    assert "manual__open_page" in names
    assert "twin__focus_part" in names
    for t in tools_default:
        assert "." not in t["name"]
        assert t["input_schema"]["type"] == "object"
        assert "write" not in t["name"]

    # Empty workspace adapts strictly to onboarding/setup tools (no 3D twin tools)
    empty_desc = {"scene_origin": "empty_workspace", "documents": []}
    tools_empty = build_dynamic_tool_loadout("What sensor is this?", descriptor=empty_desc, max_tools=12)
    empty_names = {t["name"] for t in tools_empty}
    assert "catalog__identify_new_sensor" in empty_names
    assert "twin__show_dip" not in empty_names


def test_validate_structured_tool_calls_clamps_and_separates_roi() -> None:
    raw = [
        {"id": "c1", "name": "manual__open_page", "arguments": {"page": 99}},
        {"id": "c2", "name": "twin__show_dip", "arguments": {"slave_id": 500}},
        {"id": "c3", "name": "camera__capture_roi", "arguments": {"focus": "dip_pcb"}},
        {"id": "c4", "name": "modbus__write_register", "arguments": {"addr": 5, "val": 1}},
    ]
    res = validate_structured_tool_calls(raw, descriptor=None)
    assert res["requested_roi_capture"] is True
    assert res["roi_focus"] == "dip_pcb"
    acts = res["actions"]
    assert len(acts) == 2
    assert acts[0]["id"] == "manual.open_page"
    assert acts[0]["params"]["page"] == 9
    assert acts[0]["params"]["open_lightbox"] is True
    assert acts[1]["id"] == "twin.show_dip"
    assert acts[1]["params"]["slave_id"] == 247
    assert acts[1]["params"]["visual_preview_only"] is True


def test_cached_datasheet_context_and_local_assistant_routes() -> None:
    ctx = build_cached_datasheet_context(None)
    assert "TZONE TZ THT-02" in ctx
    assert "Read-Only FC03" in ctx
    assert "0x7FFF" in ctx
    assert len(ctx) >= 1500  # Large enough to exceed Anthropic/Bedrock >=512 token cache minimum

    with TestClient(server_mod.app) as client:
        # Reset to cold-boot default
        server_mod._CATALOG_CLIENT.configure_assistant(enabled=False, tier="auto", streaming=True)
        server_mod._CATALOG_CLIENT.set_sync_enabled(False)

        st0 = client.get("/api/assistant/status").json()
        assert st0["ok"] is True
        assert st0["voice_strategy"] == "option_a_local_zero_token"
        assert st0["telemetry"]["hybrid_active"] is False

        cfg_on = client.post("/api/assistant/config", json={"enabled": True, "tier": "auto", "streaming": True}).json()
        assert cfg_on["ok"] is True
        assert cfg_on["telemetry"]["cloud_assistant_enabled"] is True
        assert cfg_on["telemetry"]["hybrid_active"] is True

        # Clean teardown back to air-gapped defaults
        client.post("/api/assistant/config", json={"enabled": False})
        server_mod._CATALOG_CLIENT.set_sync_enabled(False)


def test_phase0_benchmark_harness_mock_dry_run() -> None:
    import json

    proc = subprocess.run(
        [sys.executable, str(PROJECT_ROOT / "scripts" / "benchmark_hybrid_ai_phase0.py"), "--mock"],
        cwd=str(PROJECT_ROOT),
        capture_output=True,
        text=True,
        check=True,
    )
    data = json.loads(proc.stdout)
    assert data["mode"] == "mock"
    assert data["tool_calling_accuracy_pct"] == 100.0
    assert data["edge_local_zero_token_turns"] >= 10
    assert data["cloud_turns"] >= 18
    assert data["prompt_cache_hit_pct"] > 50.0
    assert data["projected_cost_usd"]["month_44h_per_tech"] < 2.0
