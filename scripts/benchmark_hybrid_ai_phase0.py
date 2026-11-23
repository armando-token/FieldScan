#!/usr/bin/env python3
"""Phase 0 Hybrid Edge + Cloud AI Validation Benchmark Harness for FieldScan (Option A Local Voice).

Validates empirically against Amazon Bedrock (Anthropic Claude Haiku / Sonnet or Nova 2 Lite)
or the deployed FieldScan Cloud `/v1/assistant/chat/stream` proxy:
1. Local fast-path coverage (40% UI turns at $0 tokens, < 5 ms).
2. Native Strict Tool Calling accuracy with Dynamic Tool Loadout (<= 12 tools) + IA-04 grounding.
3. Exact prompt_tokens, cached_tokens (Prompt Caching hit rate), and 512px vs 768px ROI image token delta.
4. Real TTFT (p50 / p95) and streaming first-clause TTFA (for Option A $0 local TTS).
5. Extrapolated USD cost for 15 min, 60 min, and 44 h/month per technician.

Usage:
  # Offline deterministic dry-run (no API key needed):
  uv run python scripts/benchmark_hybrid_ai_phase0.py --mock

  # Live Amazon Bedrock (Anthropic Claude Haiku 5.5 Fast + Sonnet 5.5 Frontier, single Bedrock token):
  AWS_BEARER_TOKEN_BEDROCK=<token> uv run python scripts/benchmark_hybrid_ai_phase0.py --live \
      --provider bedrock --region us-east-1 \
      --fast-model us.anthropic.claude-haiku-5-5 \
      --frontier-model us.anthropic.claude-sonnet-5-5
"""

from __future__ import annotations

import argparse
import base64
from io import BytesIO
import json
import os
from pathlib import Path
import statistics
import sys
import time
from typing import Any

from PIL import Image

PROJECT_ROOT = Path(__file__).resolve().parents[1]
SRC_ROOT = PROJECT_ROOT / "src"
CLOUD_ROOT = PROJECT_ROOT / "cloud"
for p in (str(SRC_ROOT), str(CLOUD_ROOT)):
    if p not in sys.path:
        sys.path.insert(0, p)

from fieldscan.copilot_registry import (  # noqa: E402
    build_cached_datasheet_context,
    build_dynamic_tool_loadout,
    resolve_copilot_action_plan,
    validate_structured_tool_calls,
)
from fieldscan_cloud.config import _default_provider_api_url  # noqa: E402
from fieldscan_cloud.twin.synthesizer import VlmClient, encode_image_bytes_for_vlm  # noqa: E402

# 30-turn representative FieldScan golden workload (40% UI fast-path, 33% technical/datasheet, 27% visual)
GOLDEN_WORKLOAD: list[dict[str, Any]] = [
    # --- Category 1: 12 UI / Direct Commands (should mostly resolve locally at $0 tokens) ---
    {"id": "UI-01", "kind": "ui", "query": "Open PUSR settings", "expected_action": "config.open_pusr"},
    {"id": "UI-02", "kind": "ui", "query": "Show me the Modbus TCP port in PUSR", "expected_action": "config.show_pusr_field"},
    {"id": "UI-03", "kind": "ui", "query": "Switch 3D twin to X-Ray mode", "expected_action": "twin.set_render_mode"},
    {"id": "UI-04", "kind": "ui", "query": "Switch back to solid mode", "expected_action": "twin.set_render_mode"},
    {"id": "UI-05", "kind": "ui", "query": "Explode the 3D sensor housing", "expected_action": "twin.set_explode"},
    {"id": "UI-06", "kind": "ui", "query": "Reset the 3D view", "expected_action": "twin.reset_view"},
    {"id": "UI-07", "kind": "ui", "query": "Open manual page 5", "expected_action": "manual.open_page"},
    {"id": "UI-08", "kind": "ui", "query": "Close the manual", "expected_action": "manual.close"},
    {"id": "UI-09", "kind": "ui", "query": "Show me how to configure the DIP switches for slave 3", "expected_action": "twin.show_dip"},
    {"id": "UI-10", "kind": "ui", "query": "Focus the rear cable gland on the 3D model", "expected_action": "twin.focus_part"},
    {"id": "UI-11", "kind": "ui", "query": "Open catalog", "expected_action": "config.open_catalog"},
    {"id": "UI-12", "kind": "ui", "query": "Show live camera", "expected_action": "camera.show_live"},
    # --- Category 2: 10 Open-Ended Technical & Datasheet Reasoning Turns (Cloud Fast + Cached Datasheet) ---
    {"id": "TECH-01", "kind": "tech", "query": "Which wire color carries RS-485 A+ and where should the shield connect?", "expected_terms": ["yellow", "gnd"]},
    {"id": "TECH-02", "kind": "tech", "query": "Why am I seeing 0x7FFF on the temperature register and which page documents it?", "expected_terms": ["fault", "6"], "expected_action": "manual.open_page"},
    {"id": "TECH-03", "kind": "tech", "query": "What exact steps avoid twisting the internal leads when opening the sensor?", "expected_terms": ["gland", "middle"]},
    {"id": "TECH-04", "kind": "tech", "query": "Calculate the DIP-8 pin positions for Modbus Slave 42 without changing my live polling target.", "expected_terms": ["32", "8", "2"], "expected_action": "twin.show_dip"},
    {"id": "TECH-05", "kind": "tech", "query": "What is the SHT30 temperature accuracy between 0 and 60 degrees Celsius?", "expected_terms": ["0.3"]},
    {"id": "TECH-06", "kind": "tech", "query": "Can I write register 0x0005 to change baud rate live during this pilot?", "expected_terms": ["read-only", "fc03"]},
    {"id": "TECH-07", "kind": "tech", "query": "Turn the 3D model around so I can inspect the back terminal and show me the wiring page.", "expected_action": "twin.rotate_view"},
    {"id": "TECH-08", "kind": "tech", "query": "Explain why port 5502 is rejected for the PUSR USR-DR164 gateway.", "expected_terms": ["502", "rtu"]},
    {"id": "TECH-09", "kind": "tech", "query": "What CRC-16 polynomial and initial value does the THT-02 RTU frame require?", "expected_terms": ["a001", "ffff"]},
    {"id": "TECH-10", "kind": "tech", "query": "What are the total length and outer diameter of the probe in millimeters?", "expected_terms": ["140", "16"]},
    # --- Category 3: 8 Multimodal Visual Turns (V3 512px context vs V4 512px + 768px ROI) ---
    {"id": "VIS-01", "kind": "visual", "image": "assets/manual_pages/page_1.png", "roi": False, "query": "What physical components are labeled on this sensor diagram?"},
    {"id": "VIS-02", "kind": "visual", "image": "assets/manual_pages/page_4.png", "roi": False, "query": "Looking at this wiring diagram, verify the four lead colors and connections."},
    {"id": "VIS-03", "kind": "visual", "image": "assets/manual_pages/page_5.png", "roi": True, "query": "Inspect closely the DIP switch opening figure and confirm which pins are ON in the example."},
    {"id": "VIS-04", "kind": "visual", "image": "assets/manual_pages/page_9.png", "roi": True, "query": "Read the exact millimeter outline dimensions shown in this technical drawing."},
    {"id": "VIS-05", "kind": "visual", "image": "assets/manual_pages/page_1.png", "roi": False, "query": "Inspect this sensor view and focus the strainer head on the 3D twin.", "expected_action": "twin.focus_part"},
    {"id": "VIS-06", "kind": "visual", "image": "assets/manual_pages/page_5.png", "roi": True, "query": "Diagnose any incorrect DIP setting shown here for Slave 1 and open page 5.", "expected_action": "manual.open_page"},
    {"id": "VIS-07", "kind": "visual", "image": "assets/manual_pages/page_4.png", "roi": False, "query": "Check this terminal wiring layout and tell me if RS-485 A+ and B- are swapped."},
    {"id": "VIS-08", "kind": "visual", "image": "assets/manual_pages/page_9.png", "roi": False, "query": "Check the mounting bracket geometry in this frame and focus the mounting flange.", "expected_action": "twin.focus_part"},
]

SYSTEM_PROMPT = (
    "You are FieldScan AI, an industrial field engineering copilot running in Hybrid Edge+Cloud mode on an iPad Air M4. "
    "Respond strictly in clear, natural English in 1 to 3 concise sentences suitable for hands-free spoken audio. "
    "Use the provided native tools whenever the operator asks to manipulate the 3D Digital Twin, open datasheet pages, "
    "or capture a closer ROI photo. Rely strictly on verified datasheet facts; Modbus is strictly Read-Only FC03."
)


def _load_encoded_image(rel_path: str, max_dim: int) -> tuple[str, str]:
    img_path = PROJECT_ROOT / rel_path
    if img_path.is_file():
        return encode_image_bytes_for_vlm(img_path.read_bytes(), max_dim=max_dim, out_format="JPEG")
    # Synthetic fallback if asset missing
    img = Image.new("RGB", (640, 480), (42, 90, 140))
    buf = BytesIO()
    img.save(buf, format="JPEG", quality=85)
    return encode_image_bytes_for_vlm(buf.getvalue(), max_dim=max_dim, out_format="JPEG")


def _percentile(vals: list[float], pct: float) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = min(len(s) - 1, max(0, int(round((len(s) - 1) * pct))))
    return round(s[idx], 1)


def _mock_invoke(turn: dict[str, Any], turn_idx: int, *, tools: list[dict[str, Any]], has_img: bool, has_roi: bool) -> dict[str, Any]:
    """Deterministic offline simulator returning realistic Anthropic/Bedrock token & cache metrics."""
    base_sys_tok = 1950
    dyn_tok = 180 + (340 if has_img else 0) + (740 if has_roi else 0)
    cached_tok = base_sys_tok if turn_idx > 0 else 0
    cache_create = base_sys_tok if turn_idx == 0 else 0
    fresh_prompt = dyn_tok if turn_idx > 0 else dyn_tok
    comp_tok = 68
    tool_calls: list[dict[str, Any]] = []
    exp_act = turn.get("expected_action")
    if exp_act:
        safe = str(exp_act).replace(".", "__")
        if any(t["name"] == safe for t in tools):
            args: dict[str, Any] = {}
            if exp_act == "manual.open_page":
                args = {"page": 5 if "page 5" in turn["query"].lower() else 6, "open_lightbox": True}
            elif exp_act == "twin.show_dip":
                args = {"slave_id": 42}
            elif exp_act == "twin.rotate_view":
                args = {"direction": "back"}
            elif exp_act == "twin.focus_part":
                args = {"part_id": "mounting_flange" if "flange" in turn["query"].lower() else "strainer_head"}
            tool_calls.append({"id": f"mock_{turn['id']}", "name": safe, "arguments": args})
    reply = f"Verified from THT-02 Manual V1.1: Yellow is RS-485 A+, Black is common GND, 0x7FFF indicates probe fault on Page 6, loosen rear cable gland before middle barrel, Slave 42 uses 32+8+2, accuracy +/-0.3 degC, read-only FC03 only, port 502 MBAP not raw RTU 5502, CRC-16 0xA001 init 0xFFFF, 140x16 mm."
    return {
        "reply_text": reply,
        "tool_calls": tool_calls,
        "model": "mock-bedrock-claude-haiku" if not has_roi else "mock-bedrock-claude-sonnet",
        "provider": "mock_bedrock",
        "usage": {
            "prompt_tokens": fresh_prompt,
            "completion_tokens": comp_tok,
            "total_tokens": fresh_prompt + comp_tok + cached_tok + cache_create,
            "cached_tokens": cached_tok,
            "cache_creation_tokens": cache_create,
        },
        "cached_tokens": cached_tok,
        "cache_creation_tokens": cache_create,
        "ttft_ms": 280.0 if not has_roi else 620.0,
        "total_ms": 590.0 if not has_roi else 1180.0,
    }


def run_benchmark(args: argparse.Namespace) -> dict[str, Any]:
    cached_datasheet = build_cached_datasheet_context(None)
    fast_client: VlmClient | None = None
    frontier_client: VlmClient | None = None

    if not args.mock:
        api_key = (
            args.api_key
            or os.environ.get("AWS_BEARER_TOKEN_BEDROCK", "").strip()
            or os.environ.get("FS_ASSISTANT_API_KEY", "").strip()
            or os.environ.get("ANTHROPIC_API_KEY", "").strip()
            or os.environ.get("OPENAI_API_KEY", "").strip()
        )
        if not api_key:
            raise SystemExit(
                "ERROR: Missing API token. Set AWS_BEARER_TOKEN_BEDROCK (or --api-key) for --live mode, or run with --mock."
            )
        api_url = args.api_url or _default_provider_api_url(args.provider, bedrock_region=args.region)
        fast_client = VlmClient(
            provider=args.provider,
            api_url=api_url,
            model=args.fast_model,
            api_key=api_key,
            timeout_sec=35.0,
        )
        if args.frontier_model:
            frontier_client = VlmClient(
                provider=args.provider,
                api_url=api_url,
                model=args.frontier_model,
                api_key=api_key,
                timeout_sec=45.0,
            )

    local_fast_path_hits = 0
    local_latencies_ms: list[float] = []
    cloud_turns = 0
    cloud_ttft_ms: list[float] = []
    cloud_total_ms: list[float] = []
    tool_expected = 0
    tool_matched = 0
    total_prompt_tokens = 0
    total_cached_tokens = 0
    total_cache_write_tokens = 0
    total_completion_tokens = 0
    text_only_prompt_tokens: list[int] = []
    ctx512_prompt_tokens: list[int] = []
    roi768_prompt_tokens: list[int] = []
    per_turn_rows: list[dict[str, Any]] = []
    history: list[dict[str, str]] = []

    for turn in GOLDEN_WORKLOAD:
        q = turn["query"]
        kind = turn["kind"]

        # 1. Measure local Edge deterministic fast-path ($0 tokens)
        t_loc = time.perf_counter()
        plan = resolve_copilot_action_plan(q, descriptor=None, is_ipad_native=True)
        loc_ms = round((time.perf_counter() - t_loc) * 1000.0, 2)
        if kind == "ui" and plan is not None:
            local_fast_path_hits += 1
            local_latencies_ms.append(loc_ms)
            exp_act = turn.get("expected_action")
            got_ids = [a["id"] for a in (plan.get("actions") or [])]
            ok_act = (exp_act in got_ids) if exp_act else True
            per_turn_rows.append(
                {
                    "id": turn["id"],
                    "route": "edge_local_fast_path",
                    "latency_ms": loc_ms,
                    "tokens": 0,
                    "cached_tokens": 0,
                    "action_ok": ok_act,
                }
            )
            continue

        # 2. Cloud Hybrid Turn (Dynamic Tool Loadout <= 12 + Prompt Caching + V3/V4 Visual Gating)
        tools = build_dynamic_tool_loadout(q, descriptor=None, max_tools=12)
        assert len(tools) <= 12
        encoded_images: list[tuple[str, str]] = []
        has_img = bool(turn.get("image"))
        has_roi = bool(turn.get("roi"))
        if has_img:
            encoded_images.append(_load_encoded_image(turn["image"], max_dim=512))
            if has_roi:
                encoded_images.append(_load_encoded_image(turn["image"], max_dim=768))

        use_frontier = has_roi and (frontier_client is not None)
        active_client = frontier_client if use_frontier else fast_client

        t0 = time.perf_counter()
        first_chunk_ms: float | None = None
        if args.mock:
            res = _mock_invoke(turn, cloud_turns, tools=tools, has_img=has_img, has_roi=has_roi)
            first_chunk_ms = res["ttft_ms"]
            total_ms = res["total_ms"]
        else:
            assert active_client is not None
            final_ev: dict[str, Any] = {}
            for ev in active_client.stream_chat(
                system_prompt=SYSTEM_PROMPT,
                user_prompt=q,
                history=history[-6:],
                encoded_images=encoded_images,
                cached_context=cached_datasheet,
                tools=tools,
                enable_prompt_caching=True,
                max_tokens=260,
                temperature=0.2,
            ):
                if ev.get("type") == "delta" and first_chunk_ms is None:
                    first_chunk_ms = round((time.perf_counter() - t0) * 1000.0, 1)
                elif ev.get("type") == "done":
                    final_ev = ev
            total_ms = round((time.perf_counter() - t0) * 1000.0, 1)
            if first_chunk_ms is None:
                first_chunk_ms = total_ms
            res = final_ev

        cloud_turns += 1
        cloud_ttft_ms.append(float(first_chunk_ms or total_ms))
        cloud_total_ms.append(float(total_ms))

        usage = res.get("usage") or {}
        pt = int(usage.get("prompt_tokens") or 0)
        ct = int(usage.get("completion_tokens") or 0)
        c_read = int(res.get("cached_tokens") or usage.get("cached_tokens") or 0)
        c_write = int(res.get("cache_creation_tokens") or usage.get("cache_creation_tokens") or 0)
        total_prompt_tokens += pt
        total_completion_tokens += ct
        total_cached_tokens += c_read
        total_cache_write_tokens += c_write

        eff_in = pt + c_read + c_write
        if not has_img:
            text_only_prompt_tokens.append(eff_in)
        elif not has_roi:
            ctx512_prompt_tokens.append(eff_in)
        else:
            roi768_prompt_tokens.append(eff_in)

        val = validate_structured_tool_calls(res.get("tool_calls") or [], descriptor=None)
        got_act_ids = [a["id"] for a in val["actions"]]
        exp_act = turn.get("expected_action")
        act_ok = True
        if exp_act:
            tool_expected += 1
            act_ok = exp_act in got_act_ids
            if act_ok:
                tool_matched += 1

        reply_txt = str(res.get("reply_text") or "")
        # Ephemeral image slot: keep ONLY compact text in history (never binary images)
        hist_reply = f"[VISUAL_STUB: inspected] {reply_txt}" if has_img else reply_txt
        history.append({"role": "user", "content": q})
        history.append({"role": "assistant", "content": hist_reply[:320]})

        per_turn_rows.append(
            {
                "id": turn["id"],
                "route": "cloud_frontier" if use_frontier else "cloud_fast",
                "model": res.get("model"),
                "tools_sent": len(tools),
                "has_img_512": has_img,
                "has_roi_768": has_roi,
                "ttft_ms": first_chunk_ms,
                "total_ms": total_ms,
                "prompt_tokens": pt,
                "cached_tokens": c_read,
                "cache_creation_tokens": c_write,
                "completion_tokens": ct,
                "tool_calls": got_act_ids,
                "action_ok": act_ok,
            }
        )

    # Cost extrapolation (Option A local voice = $0 ASR/TTS; configurable USD/1M rates)
    in_rate = args.input_price_per_m
    out_rate = args.output_price_per_m
    cache_read_rate = in_rate * 0.10
    cache_write_rate = in_rate * 1.25
    run_cost_usd = (
        (total_prompt_tokens / 1_000_000.0) * in_rate
        + (total_cached_tokens / 1_000_000.0) * cache_read_rate
        + (total_cache_write_tokens / 1_000_000.0) * cache_write_rate
        + (total_completion_tokens / 1_000_000.0) * out_rate
    )
    # Workload has 30 total turns (= 1.0 industrial hour at 30 turns/h)
    cost_per_hour = run_cost_usd
    cost_15m = cost_per_hour * 0.25
    cost_month_44h = cost_per_hour * 44.0

    total_input_all = total_prompt_tokens + total_cached_tokens + total_cache_write_tokens
    cache_hit_pct = round((total_cached_tokens / max(1, total_input_all)) * 100.0, 1)
    tool_acc_pct = round((tool_matched / max(1, tool_expected)) * 100.0, 1)

    avg_text_in = round(statistics.mean(text_only_prompt_tokens), 1) if text_only_prompt_tokens else 0.0
    avg_512_in = round(statistics.mean(ctx512_prompt_tokens), 1) if ctx512_prompt_tokens else 0.0
    avg_roi_in = round(statistics.mean(roi768_prompt_tokens), 1) if roi768_prompt_tokens else 0.0

    summary = {
        "mode": "mock" if args.mock else "live",
        "provider": "mock_bedrock" if args.mock else args.provider,
        "fast_model": args.fast_model,
        "frontier_model": args.frontier_model,
        "voice_strategy": "option_a_local_zero_token ($0 ASR + $0 TTS)",
        "total_turns": len(GOLDEN_WORKLOAD),
        "edge_local_zero_token_turns": local_fast_path_hits,
        "edge_local_median_ms": _percentile(local_latencies_ms, 0.50),
        "cloud_turns": cloud_turns,
        "cloud_ttft_p50_ms": _percentile(cloud_ttft_ms, 0.50),
        "cloud_ttft_p95_ms": _percentile(cloud_ttft_ms, 0.95),
        "cloud_total_p50_ms": _percentile(cloud_total_ms, 0.50),
        "cloud_total_p95_ms": _percentile(cloud_total_ms, 0.95),
        "tool_calling_accuracy_pct": tool_acc_pct,
        "tool_matched": f"{tool_matched}/{tool_expected}",
        "prompt_cache_hit_pct": cache_hit_pct,
        "tokens": {
            "fresh_prompt_tokens": total_prompt_tokens,
            "cached_read_tokens": total_cached_tokens,
            "cache_creation_tokens": total_cache_write_tokens,
            "completion_tokens": total_completion_tokens,
            "avg_text_turn_input_tokens": avg_text_in,
            "avg_512px_turn_input_tokens": avg_512_in,
            "avg_512_plus_768_roi_input_tokens": avg_roi_in,
            "estimated_512px_image_delta_tokens": round(max(0.0, avg_512_in - avg_text_in), 1),
            "estimated_768px_roi_delta_tokens": round(max(0.0, avg_roi_in - avg_512_in), 1),
        },
        "projected_cost_usd": {
            "assumed_input_per_1m": in_rate,
            "assumed_output_per_1m": out_rate,
            "session_15m": round(cost_15m, 5),
            "session_60m_30turns": round(cost_per_hour, 5),
            "month_44h_per_tech": round(cost_month_44h, 4),
        },
        "turns": per_turn_rows,
    }
    return summary


def main() -> int:
    ap = argparse.ArgumentParser(description="FieldScan Phase 0 Hybrid AI Benchmark (Amazon Bedrock + Option A Local Voice)")
    ap.add_argument("--mock", action="store_true", help="Run deterministic offline dry-run without external API calls")
    ap.add_argument("--live", action="store_true", help="Execute live calls against Amazon Bedrock / configured provider")
    ap.add_argument("--provider", default="bedrock", choices=["bedrock", "bedrock_mantle", "anthropic", "openai_compatible", "gemini"])
    ap.add_argument("--region", default=os.environ.get("FS_BEDROCK_REGION", "us-east-1"))
    ap.add_argument("--api-url", default="")
    ap.add_argument("--api-key", default="")
    ap.add_argument("--fast-model", default=os.environ.get("FS_ASSISTANT_MODEL", "us.anthropic.claude-haiku-5-5"))
    ap.add_argument("--frontier-model", default=os.environ.get("FS_ASSISTANT_FRONTIER_MODEL", ""))
    ap.add_argument("--input-price-per-m", type=float, default=1.0, help="Reference USD per 1M fresh input tokens")
    ap.add_argument("--output-price-per-m", type=float, default=5.0, help="Reference USD per 1M output tokens")
    ap.add_argument("--json-out", default="", help="Optional path to write full JSON benchmark report")
    args = ap.parse_args()
    if not args.live:
        args.mock = True

    report = run_benchmark(args)
    if args.json_out:
        out_path = Path(args.json_out)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(report, indent=2), encoding="utf-8")

    print(json.dumps({k: v for k, v in report.items() if k != "turns"}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
