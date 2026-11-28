"""Hybrid Cloud AI Assistant tests: Bedrock Converse/Anthropic native tools, prompt caching, SSE streaming, cascade & token budget."""

from __future__ import annotations

import base64
from dataclasses import replace
from io import BytesIO
import json

from fastapi.testclient import TestClient
import httpx
from PIL import Image

from fieldscan_cloud.api import create_app
from fieldscan_cloud.twin.synthesizer import VlmClient


def _make_jpeg_b64(width: int = 800, height: int = 600) -> str:
    img = Image.new("RGB", (width, height), (30, 110, 180))
    buf = BytesIO()
    img.save(buf, format="JPEG", quality=88)
    return base64.b64encode(buf.getvalue()).decode("ascii")


def test_bedrock_converse_native_tools_prompt_caching_and_fallback(api_config, api_token):
    captured: list[dict] = []

    def _bedrock_handler(req: httpx.Request) -> httpx.Response:
        body = json.loads(req.content.decode("utf-8"))
        captured.append(body)
        # First call simulates a model rejecting cachePoint -> VlmClient retries cleanly without cachePoint
        if len(captured) == 1:
            return httpx.Response(400, text="ValidationException: cachePoint is not supported for this model")
        return httpx.Response(
            200,
            json={
                "output": {
                    "message": {
                        "role": "assistant",
                        "content": [
                            {"text": "Opening Datasheet Page 5 for the SW1 DIP-8 switches."},
                            {
                                "toolUse": {
                                    "toolUseId": "tu_1",
                                    "name": "manual__open_page",
                                    "input": {"page": 5, "open_lightbox": True},
                                }
                            },
                        ],
                    }
                },
                "usage": {
                    "inputTokens": 240,
                    "outputTokens": 32,
                    "totalTokens": 272,
                    "cacheReadInputTokens": 1800,
                    "cacheWriteInputTokens": 0,
                },
            },
        )

    client_vlm = VlmClient(
        provider="bedrock",
        api_url="https://bedrock-runtime.us-east-1.amazonaws.com/model/{model}/converse",
        model="us.anthropic.claude-haiku-4-5-20251001-v1:0",
        api_key="bedrock-test-token",
        transport=httpx.MockTransport(_bedrock_handler),
    )
    cfg = replace(
        api_config,
        assistant_enabled=True,
        assistant_provider="bedrock",
        assistant_model="us.anthropic.claude-haiku-4-5-20251001-v1:0",
        assistant_api_key="bedrock-test-token",
        assistant_prompt_caching=True,
        assistant_session_token_budget=5000,
    )
    auth_hdr = {"Authorization": f"Bearer {api_token}"}

    with TestClient(create_app(cfg, assistant_client=client_vlm)) as http:
        resp = http.post(
            "/v1/assistant/chat",
            headers=auth_hdr,
            json={
                "cached_context": "TZ THT-02 Datasheet V1.1 verified summary.",
                "user_text": "Open the DIP switch page in the manual",
                "tools": [
                    {
                        "name": "manual__open_page",
                        "description": "Open verified manual page",
                        "input_schema": {"type": "object", "properties": {"page": {"type": "integer"}}, "required": ["page"]},
                    }
                ],
                "session_key": "sess-bedrock-1",
            },
        )
        assert resp.status_code == 200
        body = resp.json()
        assert body["tier_used"] == "fast"
        assert body["cached_tokens"] == 1800
        assert body["visual_summary_stub"] is None
        assert len(body["tool_calls"]) == 1
        assert body["tool_calls"][0]["name"] == "manual__open_page"
        assert body["tool_calls"][0]["arguments"]["page"] == 5
        assert body["budget_remaining_tokens"] == 5000 - 272
        # Verify first attempt sent cachePoint + toolConfig and second stripped cachePoint cleanly
        assert any("cachePoint" in item for item in captured[0]["system"])
        assert "toolConfig" in captured[0]
        assert not any("cachePoint" in item for item in captured[1]["system"])


def test_bedrock_mantle_anthropic_sse_streaming_cascade_and_budget(api_config, api_token):
    fast_calls: list[dict] = []
    frontier_calls: list[dict] = []

    def _fast_sse_handler(req: httpx.Request) -> httpx.Response:
        body = json.loads(req.content.decode("utf-8"))
        fast_calls.append(body)
        assert req.url.path.endswith("/anthropic/v1/messages")
        sse_lines = [
            'event: message_start\ndata: {"type":"message_start","message":{"model":"us.anthropic.claude-haiku-4-5-20251001-v1:0","usage":{"input_tokens":180,"cache_read_input_tokens":1600,"cache_creation_input_tokens":0}}}\n\n',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Yellow is RS-485 A+. "}}\n\n',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Green is RS-485 B-."}}\n\n',
            'event: content_block_start\ndata: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_01","name":"manual__open_page","input":{}}}\n\n',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\"page\\":4,\\"open_lightbox\\":true}"}}\n\n',
            'event: content_block_stop\ndata: {"type":"content_block_stop","index":1}\n\n',
            'event: message_delta\ndata: {"type":"message_delta","usage":{"output_tokens":28}}\n\n',
        ]
        return httpx.Response(200, headers={"Content-Type": "text/event-stream"}, content="".join(sse_lines).encode("utf-8"))

    def _frontier_handler(req: httpx.Request) -> httpx.Response:
        body = json.loads(req.content.decode("utf-8"))
        frontier_calls.append(body)
        return httpx.Response(
            200,
            json={
                "model": "us.anthropic.claude-sonnet-4-5-20250929-v1:0",
                "content": [{"type": "text", "text": "The cropped PCB ROI shows DIP Pin 8 ON for Slave 1 with clean solder joints."}],
                "usage": {"input_tokens": 900, "output_tokens": 35, "cache_read_input_tokens": 1600, "cache_creation_input_tokens": 0},
            },
        )

    fast_vlm = VlmClient(
        provider="bedrock_mantle",
        api_url="https://bedrock-mantle.us-east-1.api.aws/v1/chat/completions",
        model="us.anthropic.claude-haiku-4-5-20251001-v1:0",
        api_key="bedrock-mantle-key",
        transport=httpx.MockTransport(_fast_sse_handler),
    )
    frontier_vlm = VlmClient(
        provider="bedrock_mantle",
        api_url="https://bedrock-mantle.us-east-1.api.aws/v1/chat/completions",
        model="us.anthropic.claude-sonnet-4-5-20250929-v1:0",
        api_key="bedrock-mantle-key",
        transport=httpx.MockTransport(_frontier_handler),
    )
    cfg = replace(
        api_config,
        assistant_enabled=True,
        assistant_provider="bedrock_mantle",
        assistant_model="us.anthropic.claude-haiku-4-5-20251001-v1:0",
        assistant_frontier_model="us.anthropic.claude-sonnet-4-5-20250929-v1:0",
        assistant_api_key="bedrock-mantle-key",
        assistant_session_token_budget=3000,
    )
    auth_hdr = {"Authorization": f"Bearer {api_token}"}

    with TestClient(create_app(cfg, assistant_client=fast_vlm, assistant_frontier_client=frontier_vlm)) as http:
        # 1. Status advertises frontier_model, SSE streaming, native tools & caching
        st = http.get("/v1/assistant/status", headers=auth_hdr).json()
        assert st["enabled"] is True
        assert st["frontier_model"] == "us.anthropic.claude-sonnet-4-5-20250929-v1:0"
        assert st["streaming_supported"] is True
        assert st["native_tools_supported"] is True

        # 2. Fast SSE stream turn (text only -> stays on Fast tier, emits delta + tool_call + done)
        r_sse = http.post(
            "/v1/assistant/chat/stream",
            headers=auth_hdr,
            json={
                "cached_context": "TZ THT-02 Datasheet V1.1",
                "user_text": "What are the RS-485 wire colors? Open page 4.",
                "tools": [{"name": "manual__open_page", "description": "Open manual page", "input_schema": {"type": "object", "properties": {"page": {"type": "integer"}}}}],
                "session_key": "sess-stream-1",
            },
        )
        assert r_sse.status_code == 200
        assert "text/event-stream" in r_sse.headers["content-type"]
        raw_sse = r_sse.text
        assert "event: delta" in raw_sse
        assert "event: tool_call" in raw_sse
        assert "event: done" in raw_sse
        done_line = [ln for ln in raw_sse.splitlines() if ln.startswith("data:")][-1]
        done_obj = json.loads(done_line[5:].strip())
        assert done_obj["tier_used"] == "fast"
        assert done_obj["cached_tokens"] == 1600
        assert done_obj["tool_calls"][0]["name"] == "manual__open_page"
        assert len(fast_calls) == 1
        assert fast_calls[0]["system"][-1]["cache_control"] == {"type": "ephemeral"}

        # 3. Auto cascade escalation when ROI image is attached -> routes to Frontier tier + emits visual_summary_stub
        r_roi = http.post(
            "/v1/assistant/chat",
            headers=auth_hdr,
            json={
                "user_text": "Inspect closely the PCB solder joints and DIP switches",
                "image_b64": _make_jpeg_b64(1280, 720),
                "roi_image_b64": _make_jpeg_b64(900, 900),
                "tier": "auto",
                "session_key": "sess-stream-1",
            },
        )
        assert r_roi.status_code == 200
        j_roi = r_roi.json()
        assert j_roi["tier_used"] == "frontier"
        assert "claude-sonnet" in j_roi["model"]
        assert j_roi["visual_summary_stub"] and j_roi["visual_summary_stub"].startswith("[VISUAL_CONTEXT+ROI:")
        assert len(frontier_calls) == 1
        # Verify 2 images were attached (512px context + 768px ROI)
        u_content = frontier_calls[0]["messages"][-1]["content"]
        assert sum(1 for item in u_content if item.get("type") == "image") == 2

        # 4. Budget exhausted (1808 + 2535 > 3000) -> next turn returns 429 BUDGET_EXCEEDED
        r_over = http.post(
            "/v1/assistant/chat",
            headers=auth_hdr,
            json={"user_text": "Another question", "session_key": "sess-stream-1"},
        )
        assert r_over.status_code == 429
        assert r_over.json()["error"]["code"] == "BUDGET_EXCEEDED"
