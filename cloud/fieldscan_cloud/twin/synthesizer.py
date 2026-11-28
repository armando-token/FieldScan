"""Generic multimodal CAD v2 recipe synthesizer and VLM client (Stage 3).

ZERO HARDCODING PER SENSOR:
- Operates generically on any manufacturer/model/variant datasheet PNGs + ephemeral reference photos.
- Enforces strict truth hierarchy: official PDF datasheet dimensions, internal anatomy, and citations
  are authoritative; harvested reference photos enrich external silhouette, hardware features, and PBR finishes.
- Supports OpenAI-compatible, Gemini, and Anthropic multimodal REST endpoints via `httpx`.
- Degrades honestly to `docs_only` (`INTERNAL_GEOMETRY_UNCONFIRMED`) when VLM is disabled/unavailable
  and no verified CAD recipe or STEP geometry is present.
"""

from __future__ import annotations

import base64
from collections.abc import Iterator
from dataclasses import dataclass
from io import BytesIO
import json
import logging
import math
from pathlib import Path
import re
from typing import Any
from urllib.parse import quote as url_quote

import httpx
from PIL import Image, ImageDraw, UnidentifiedImageError

from fieldscan_cloud.documents.pipeline import DocumentBuildOutput
from fieldscan_cloud.sources.image_harvester import HarvestedImage

logger = logging.getLogger("fieldscan_cloud.vlm")

SUPPORTED_PRIMITIVE_KINDS: frozenset[str] = frozenset(
    {
        "cylinder",
        "box",
        "lathe_profile",
        "extruded_polygon",
        "slotted_cylinder",
        "hex_prism",
        "rounded_box",
        "tube_path",
        "pattern",
        "composite_part",
    }
)

_ENGINEERING_PAGE_KEYWORDS = re.compile(
    r"\b(dimension|mm|cm|inch|diameter|length|width|height|outline|drawing|mechanical|"
    r"diagram|schematic|wiring|pinout|connector|terminal|mounting|flange|bracket|"
    r"enclosure|housing|dip\s*switch|internal|pcb|sensor|specification|appearance|structure)\b",
    re.IGNORECASE,
)

_CODE_FENCE_RE = re.compile(r"^```(?:json)?\s*|\s*```$", re.IGNORECASE)


class VlmSynthesisError(RuntimeError):
    """Raised when a configured VLM API call fails or returns unusable output."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code


@dataclass(frozen=True)
class RecipeSynthesisResult:
    recipe: dict[str, Any] | None
    origin: str  # "vlm_synthesized" | "existing_recipe" | "existing_recipe_fallback" | "oem_step" | "degraded_docs_only"
    reason_codes: list[str]
    validation_errors: list[str]
    selected_pages: list[int]
    ref_image_count: int


def encode_image_bytes_for_vlm(
    raw_bytes: bytes,
    *,
    max_dim: int = 1024,
    out_format: str = "PNG",
) -> tuple[str, str]:
    """Validate raw image bytes via Pillow, clamp dimensions for token efficiency, and return (mime_type, base64_str)."""
    if not raw_bytes:
        raise VlmSynthesisError("VLM_INVALID_IMAGE", "Image payload is empty")
    try:
        with Image.open(BytesIO(raw_bytes)) as img:
            rgb = img.convert("RGB")
            w, h = rgb.size
            if w <= 0 or h <= 0:
                raise VlmSynthesisError("VLM_INVALID_IMAGE", "Image has invalid dimensions")
            if max(w, h) > max_dim:
                scale = max_dim / float(max(w, h))
                rgb = rgb.resize(
                    (max(1, int(round(w * scale))), max(1, int(round(h * scale)))),
                    Image.Resampling.LANCZOS,
                )
            buf = BytesIO()
            fmt = out_format.upper()
            if fmt == "JPEG":
                rgb.save(buf, format="JPEG", quality=85, optimize=True)
                return "image/jpeg", base64.b64encode(buf.getvalue()).decode("ascii")
            rgb.save(buf, format="PNG", optimize=True)
            return "image/png", base64.b64encode(buf.getvalue()).decode("ascii")
    except VlmSynthesisError:
        raise
    except (UnidentifiedImageError, OSError, ValueError) as exc:
        raise VlmSynthesisError("VLM_INVALID_IMAGE", f"Invalid image data: {exc}") from exc


def _encode_image_for_vlm(path: Path, *, max_dim: int = 1024) -> tuple[str, str]:
    """Read an image from disk, clamp dimensions for token efficiency, and return (mime_type, base64_str)."""
    return encode_image_bytes_for_vlm(path.read_bytes(), max_dim=max_dim, out_format="PNG")


def _extract_json_object(raw_text: str) -> dict[str, Any]:
    """Parse a JSON object from model output, tolerating optional markdown code fences."""
    cleaned = raw_text.strip()
    if cleaned.startswith("```"):
        cleaned = _CODE_FENCE_RE.sub("", cleaned).strip()
    try:
        parsed = json.loads(cleaned)
    except json.JSONDecodeError:
        start = cleaned.find("{")
        end = cleaned.rfind("}")
        if start == -1 or end == -1 or end <= start:
            raise VlmSynthesisError("VLM_INVALID_JSON", "VLM response did not contain a valid JSON object")
        try:
            parsed = json.loads(cleaned[start : end + 1])
        except json.JSONDecodeError as exc:
            raise VlmSynthesisError("VLM_INVALID_JSON", f"Failed to parse VLM JSON object: {exc}") from exc
    if not isinstance(parsed, dict):
        raise VlmSynthesisError("VLM_INVALID_JSON", "VLM JSON response root must be an object")
    return parsed


def _normalize_openai_chat_url(raw_url: str) -> str:
    """Allow either full `/chat/completions` URLs or OpenAI-compatible base URLs ending in `/v1`."""
    cleaned = raw_url.strip().rstrip("/")
    if cleaned.endswith("/v1") or cleaned.endswith("/openai/v1"):
        return f"{cleaned}/chat/completions"
    return raw_url.strip()


def _resolve_mantle_anthropic_url(raw_url: str) -> str:
    """Route `anthropic.*` models on Bedrock Mantle to `/anthropic/v1/messages`."""
    cleaned = raw_url.strip().rstrip("/")
    if cleaned.endswith("/anthropic/v1/messages"):
        return cleaned
    for suffix in ("/v1/chat/completions", "/openai/v1/chat/completions", "/v1", "/openai/v1"):
        if cleaned.endswith(suffix):
            base = cleaned[: -len(suffix)].rstrip("/")
            return f"{base}/anthropic/v1/messages"
    return cleaned


def _resolve_bedrock_converse_url(raw_url: str, model: str) -> str:
    """Resolve Amazon Bedrock Converse REST URL with mandatory percent-encoding for `modelId`."""
    quoted_model = url_quote(model.strip(), safe="")
    cleaned = raw_url.strip()
    if "{model}" in cleaned:
        return cleaned.replace("{model}", quoted_model)
    stripped = cleaned.rstrip("/")
    if stripped.endswith("/converse"):
        return stripped
    return f"{stripped}/model/{quoted_model}/converse"


_IMAGE_LIMIT_RE = re.compile(
    r"(?:at most|maximum(?:\s+of)?|max(?:imum)?\s+images?\s*(?:is|of|:)?)\s*(\d+)\s*image",
    re.IGNORECASE,
)


def _pack_images_to_limit(
    encoded_images: list[tuple[str, str]],
    max_images: int,
    *,
    cell_px: int = 768,
) -> list[tuple[str, str]]:
    """
    Preserve all visual references when an upstream VLM enforces a strict per-prompt image cap
    (e.g. Bedrock Mantle `At most 3 image(s)`) by tiling excess images into labeled contact sheets.
    """
    if max_images < 1 or len(encoded_images) <= max_images:
        return list(encoded_images)

    # Distribute images across `max_images` balanced buckets preserving original order
    n = len(encoded_images)
    base_size, rem = divmod(n, max_images)
    buckets: list[list[tuple[int, tuple[str, str]]]] = []
    idx = 0
    for b in range(max_images):
        sz = base_size + (1 if b < rem else 0)
        buckets.append([(idx + k + 1, encoded_images[idx + k]) for k in range(sz)])
        idx += sz

    packed: list[tuple[str, str]] = []
    header_h = 26
    for bucket in buckets:
        if len(bucket) == 1:
            packed.append(bucket[0][1])
            continue
        cols = 2 if len(bucket) >= 2 else 1
        rows = int(math.ceil(len(bucket) / float(cols)))
        canvas = Image.new("RGB", (cols * cell_px, rows * (cell_px + header_h)), (248, 249, 251))
        draw = ImageDraw.Draw(canvas)
        for slot, (orig_idx, (_mime, b64)) in enumerate(bucket):
            r_idx, c_idx = divmod(slot, cols)
            x0 = c_idx * cell_px
            y0 = r_idx * (cell_px + header_h)
            draw.rectangle([x0, y0, x0 + cell_px - 1, y0 + header_h - 1], fill=(32, 41, 56))
            draw.text((x0 + 10, y0 + 7), f"REF IMAGE #{orig_idx}", fill=(245, 247, 250))
            try:
                with Image.open(BytesIO(base64.b64decode(b64))) as im:
                    rgb = im.convert("RGB")
                    rgb.thumbnail((cell_px - 8, cell_px - 8), Image.Resampling.LANCZOS)
                    ox = x0 + (cell_px - rgb.width) // 2
                    oy = y0 + header_h + (cell_px - rgb.height) // 2
                    canvas.paste(rgb, (ox, oy))
            except Exception:
                pass
            draw.rectangle([x0, y0, x0 + cell_px - 1, y0 + header_h + cell_px - 1], outline=(180, 188, 198), width=1)
        buf = BytesIO()
        canvas.save(buf, format="PNG", optimize=True)
        packed.append(("image/png", base64.b64encode(buf.getvalue()).decode("ascii")))
    return packed


def _mime_to_bedrock_image_format(mime: str) -> str:
    low = mime.strip().lower()
    if low in {"image/jpeg", "image/jpg"}:
        return "jpeg"
    if low == "image/webp":
        return "webp"
    if low == "image/gif":
        return "gif"
    return "png"


class VlmClient:
    """Provider-agnostic multimodal client over httpx (Bedrock Mantle, Bedrock Converse, OpenAI-compatible, Gemini, Anthropic)."""

    def __init__(
        self,
        *,
        provider: str,
        api_url: str,
        model: str,
        api_key: str,
        timeout_sec: float = 90.0,
        transport: httpx.BaseTransport | None = None,
    ) -> None:
        self.provider = provider.strip().lower()
        self.api_url = api_url.strip()
        self.model = model.strip()
        self.api_key = api_key.strip()
        self.timeout_sec = timeout_sec
        self._transport = transport
        self._max_images_per_prompt: int | None = None
        self.call_count: int = 0
        self.total_prompt_tokens: int = 0
        self.total_completion_tokens: int = 0
        self.total_tokens: int = 0
        self.last_usage: dict[str, int] | None = None

    def usage_summary(self) -> dict[str, int]:
        return {
            "calls": self.call_count,
            "prompt_tokens": self.total_prompt_tokens,
            "completion_tokens": self.total_completion_tokens,
            "total_tokens": self.total_tokens,
        }

    def _record_usage(self, result: dict[str, Any], *, json_mode: bool) -> dict[str, Any]:
        self.call_count += 1
        usage = result.get("usage")
        self.last_usage = usage if isinstance(usage, dict) else None
        if isinstance(usage, dict):
            pt = int(usage.get("prompt_tokens", 0))
            ct = int(usage.get("completion_tokens", 0))
            tt = int(usage.get("total_tokens", pt + ct))
            self.total_prompt_tokens += pt
            self.total_completion_tokens += ct
            self.total_tokens += tt
            logger.info(
                "VLM call ok provider=%s model=%s json_mode=%s prompt_tokens=%d completion_tokens=%d total_tokens=%d",
                self.provider,
                result.get("model", self.model),
                json_mode,
                pt,
                ct,
                tt,
            )
        return result

    def generate_json(
        self,
        *,
        system_prompt: str,
        user_prompt: str,
        image_paths: list[Path],
        max_tokens: int = 4096,
    ) -> dict[str, Any]:
        encoded_images = [_encode_image_for_vlm(p) for p in image_paths if p.is_file()]
        result = self._invoke_multimodal(
            system_prompt=system_prompt,
            user_prompt=user_prompt,
            history=[],
            encoded_images=encoded_images,
            max_tokens=max_tokens,
            temperature=0.1,
            json_mode=True,
        )
        return _extract_json_object(str(result["reply_text"]))

    def generate_chat(
        self,
        *,
        system_prompt: str,
        user_prompt: str,
        history: list[dict[str, str]] | None = None,
        image_paths: list[Path] | None = None,
        encoded_images: list[tuple[str, str]] | None = None,
        cached_context: str | None = None,
        tools: list[dict[str, Any]] | None = None,
        enable_prompt_caching: bool = True,
        max_tokens: int = 512,
        temperature: float = 0.2,
    ) -> dict[str, Any]:
        imgs: list[tuple[str, str]] = list(encoded_images or [])
        for p in image_paths or []:
            if p.is_file():
                imgs.append(_encode_image_for_vlm(p))
        return self._invoke_multimodal(
            system_prompt=system_prompt,
            user_prompt=user_prompt,
            history=list(history or []),
            encoded_images=imgs,
            cached_context=cached_context,
            tools=tools,
            enable_prompt_caching=enable_prompt_caching,
            max_tokens=max_tokens,
            temperature=temperature,
            json_mode=False,
        )

    @staticmethod
    def _normalize_tool_defs(tools: list[dict[str, Any]] | None) -> list[dict[str, Any]]:
        if not tools:
            return []
        normalized: list[dict[str, Any]] = []
        seen: set[str] = set()
        for raw in tools:
            if not isinstance(raw, dict):
                continue
            raw_name = str(raw.get("name") or raw.get("id") or "").strip()
            if not raw_name:
                continue
            safe_name = re.sub(r"[^a-zA-Z0-9_-]", "_", raw_name.replace(".", "__"))[:64]
            if not safe_name or safe_name in seen:
                continue
            seen.add(safe_name)
            desc = str(raw.get("description") or f"Execute FieldScan action {raw_name}").strip()[:512]
            schema = raw.get("input_schema") or raw.get("parameters") or {"type": "object", "properties": {}}
            if not isinstance(schema, dict):
                schema = {"type": "object", "properties": {}}
            schema_clean = dict(schema)
            schema_clean.setdefault("type", "object")
            schema_clean.setdefault("properties", {})
            normalized.append(
                {
                    "name": safe_name,
                    "original_name": raw_name,
                    "description": desc,
                    "input_schema": schema_clean,
                }
            )
        return normalized

    @staticmethod
    def _is_mantle_anthropic_model(provider: str, model: str) -> bool:
        if provider != "bedrock_mantle":
            return False
        low = model.strip().lower()
        return low.startswith("anthropic.") or ".anthropic." in low

    def _invoke_multimodal(
        self,
        *,
        system_prompt: str,
        user_prompt: str,
        history: list[dict[str, str]],
        encoded_images: list[tuple[str, str]],
        cached_context: str | None = None,
        tools: list[dict[str, Any]] | None = None,
        enable_prompt_caching: bool = True,
        max_tokens: int,
        temperature: float,
        json_mode: bool,
    ) -> dict[str, Any]:
        norm_tools = self._normalize_tool_defs(tools)
        if self._is_mantle_anthropic_model(self.provider, self.model):
            return self._record_usage(
                self._call_anthropic(
                    system_prompt,
                    user_prompt,
                    history,
                    encoded_images,
                    cached_context=cached_context,
                    tools=norm_tools,
                    enable_prompt_caching=enable_prompt_caching,
                    max_tokens=max_tokens,
                    temperature=temperature,
                    api_url=_resolve_mantle_anthropic_url(self.api_url),
                    use_bearer_auth=True,
                ),
                json_mode=json_mode,
            )
        if self.provider in {"openai_compatible", "bedrock_mantle"}:
            return self._record_usage(
                self._call_openai_compatible(
                    system_prompt,
                    user_prompt,
                    history,
                    encoded_images,
                    cached_context=cached_context,
                    tools=norm_tools,
                    max_tokens=max_tokens,
                    temperature=temperature,
                    json_mode=json_mode,
                ),
                json_mode=json_mode,
            )
        if self.provider == "bedrock":
            return self._record_usage(
                self._call_bedrock_converse(
                    system_prompt,
                    user_prompt,
                    history,
                    encoded_images,
                    cached_context=cached_context,
                    tools=norm_tools,
                    enable_prompt_caching=enable_prompt_caching,
                    max_tokens=max_tokens,
                    temperature=temperature,
                ),
                json_mode=json_mode,
            )
        if self.provider == "gemini":
            return self._record_usage(
                self._call_gemini(
                    system_prompt,
                    user_prompt,
                    history,
                    encoded_images,
                    cached_context=cached_context,
                    tools=norm_tools,
                    max_tokens=max_tokens,
                    temperature=temperature,
                    json_mode=json_mode,
                ),
                json_mode=json_mode,
            )
        if self.provider == "anthropic":
            return self._record_usage(
                self._call_anthropic(
                    system_prompt,
                    user_prompt,
                    history,
                    encoded_images,
                    cached_context=cached_context,
                    tools=norm_tools,
                    enable_prompt_caching=enable_prompt_caching,
                    max_tokens=max_tokens,
                    temperature=temperature,
                ),
                json_mode=json_mode,
            )
        raise VlmSynthesisError("VLM_UNSUPPORTED_PROVIDER", f"Unsupported VLM provider: {self.provider!r}")

    def stream_chat(
        self,
        *,
        system_prompt: str,
        user_prompt: str,
        history: list[dict[str, str]] | None = None,
        encoded_images: list[tuple[str, str]] | None = None,
        cached_context: str | None = None,
        tools: list[dict[str, Any]] | None = None,
        enable_prompt_caching: bool = True,
        max_tokens: int = 512,
        temperature: float = 0.2,
    ) -> Iterator[dict[str, Any]]:
        """Yield incremental streaming deltas (`delta`, `tool_call`, `done`) for low-latency clause TTS."""
        hist = list(history or [])
        imgs = list(encoded_images or [])
        norm_tools = self._normalize_tool_defs(tools)

        # Native SSE streaming for Anthropic / Bedrock Mantle Anthropic & OpenAI-compatible endpoints
        if self.provider == "anthropic" or self._is_mantle_anthropic_model(self.provider, self.model):
            yield from self._stream_anthropic(
                system_prompt=system_prompt,
                user_prompt=user_prompt,
                history=hist,
                encoded_images=imgs,
                cached_context=cached_context,
                tools=norm_tools,
                enable_prompt_caching=enable_prompt_caching,
                max_tokens=max_tokens,
                temperature=temperature,
                api_url=_resolve_mantle_anthropic_url(self.api_url) if self.provider == "bedrock_mantle" else self.api_url,
                use_bearer_auth=(self.provider == "bedrock_mantle"),
            )
            return

        if self.provider in {"openai_compatible", "bedrock_mantle"}:
            yield from self._stream_openai_compatible(
                system_prompt=system_prompt,
                user_prompt=user_prompt,
                history=hist,
                encoded_images=imgs,
                cached_context=cached_context,
                tools=norm_tools,
                max_tokens=max_tokens,
                temperature=temperature,
            )
            return

        # Uniform clause-streaming wrapper for non-SSE protocols (e.g. Bedrock Converse / Gemini)
        res = self.generate_chat(
            system_prompt=system_prompt,
            user_prompt=user_prompt,
            history=hist,
            encoded_images=imgs,
            cached_context=cached_context,
            tools=tools,
            enable_prompt_caching=enable_prompt_caching,
            max_tokens=max_tokens,
            temperature=temperature,
        )
        reply_text = str(res.get("reply_text") or "")
        for clause in [c for c in re.split(r"(?<=[.!?;:])\s+", reply_text) if c]:
            yield {"type": "delta", "text": clause + " "}
        for tc in res.get("tool_calls") or []:
            yield {"type": "tool_call", "tool_call": tc}
        yield {
            "type": "done",
            "reply_text": reply_text,
            "tool_calls": list(res.get("tool_calls") or []),
            "model": str(res.get("model") or self.model),
            "provider": str(res.get("provider") or self.provider),
            "usage": res.get("usage"),
            "cached_tokens": int(res.get("cached_tokens") or 0),
            "cache_creation_tokens": int(res.get("cache_creation_tokens") or 0),
        }

    def _post_raw(self, url: str, *, headers: dict[str, str], payload: dict[str, Any]) -> httpx.Response:
        try:
            with httpx.Client(timeout=self.timeout_sec, transport=self._transport) as client:
                return client.post(url, headers=headers, json=payload)
        except httpx.HTTPError as exc:
            raise VlmSynthesisError("VLM_NETWORK_ERROR", f"VLM request failed: {exc.__class__.__name__}") from exc

    def _parse_response(self, resp: httpx.Response) -> dict[str, Any]:
        if resp.status_code == 429:
            raise VlmSynthesisError("VLM_RATE_LIMITED", "VLM provider returned HTTP 429")
        if resp.status_code in {401, 403}:
            raise VlmSynthesisError("VLM_AUTH_ERROR", f"VLM provider rejected credentials (HTTP {resp.status_code})")
        if resp.status_code >= 400:
            raise VlmSynthesisError("VLM_HTTP_ERROR", f"VLM provider returned HTTP {resp.status_code}: {resp.text[:300]}")
        try:
            data = resp.json()
        except Exception as exc:
            raise VlmSynthesisError("VLM_BAD_RESPONSE", "VLM response was not valid JSON") from exc
        if not isinstance(data, dict):
            raise VlmSynthesisError("VLM_BAD_RESPONSE", "VLM response body must be a JSON object")
        return data

    def _post(self, url: str, *, headers: dict[str, str], payload: dict[str, Any]) -> dict[str, Any]:
        resp = self._post_raw(url, headers=headers, payload=payload)
        return self._parse_response(resp)

    def _call_openai_compatible(
        self,
        system_prompt: str,
        user_prompt: str,
        history: list[dict[str, str]],
        encoded_images: list[tuple[str, str]],
        *,
        cached_context: str | None = None,
        tools: list[dict[str, Any]] | None = None,
        max_tokens: int,
        temperature: float,
        json_mode: bool,
    ) -> dict[str, Any]:
        full_system = system_prompt.strip()
        if cached_context and cached_context.strip():
            full_system = (full_system + "\n\n" + cached_context.strip()).strip()

        def _build_messages(imgs: list[tuple[str, str]]) -> list[dict[str, Any]]:
            msgs: list[dict[str, Any]] = []
            if full_system:
                msgs.append({"role": "system", "content": full_system})
            for turn in history:
                role = turn.get("role", "")
                content = str(turn.get("content", "")).strip()
                if role in {"user", "assistant"} and content:
                    msgs.append({"role": role, "content": content})

            if imgs:
                user_content: list[dict[str, Any]] = [{"type": "text", "text": user_prompt}]
                for mime, b64 in imgs:
                    user_content.append({"type": "image_url", "image_url": {"url": f"data:{mime};base64,{b64}"}})
                msgs.append({"role": "user", "content": user_content})
            else:
                msgs.append({"role": "user", "content": user_prompt})
            return msgs

        active_images = list(encoded_images)
        if self._max_images_per_prompt is not None and len(active_images) > self._max_images_per_prompt:
            active_images = _pack_images_to_limit(active_images, self._max_images_per_prompt)
        payload: dict[str, Any] = {
            "model": self.model,
            "temperature": temperature,
            "max_tokens": max_tokens,
            "messages": _build_messages(active_images),
        }
        if json_mode:
            payload["response_format"] = {"type": "json_object"}
        if tools:
            payload["tools"] = [
                {
                    "type": "function",
                    "function": {
                        "name": t["name"],
                        "description": t["description"],
                        "parameters": t["input_schema"],
                    },
                }
                for t in tools
            ]
            payload["tool_choice"] = "auto"

        url = _normalize_openai_chat_url(self.api_url)
        headers = {"Authorization": f"Bearer {self.api_key}", "Content-Type": "application/json"}

        # Retry gracefully on HTTP 400 parameter-dialect or image-cap mismatches across Bedrock Mantle / frontier models
        resp = self._post_raw(url, headers=headers, payload=payload)
        for _ in range(4):
            if resp.status_code != 400:
                break
            err_lower = resp.text.lower()
            adjusted = False
            img_cap_match = _IMAGE_LIMIT_RE.search(err_lower)
            if img_cap_match:
                cap = int(img_cap_match.group(1))
                if cap >= 1 and len(active_images) > cap:
                    self._max_images_per_prompt = cap
                    logger.info(
                        "VLM enforces max %d images/prompt; tiling %d images into labeled contact sheets",
                        cap,
                        len(active_images),
                    )
                    active_images = _pack_images_to_limit(active_images, cap)
                    payload = {**payload, "messages": _build_messages(active_images)}
                    adjusted = True
            if not adjusted and "response_format" in payload and ("response_format" in err_lower or "json_object" in err_lower):
                payload = {k: v for k, v in payload.items() if k != "response_format"}
                adjusted = True
            elif not adjusted and "max_tokens" in payload and "max_completion_tokens" in err_lower:
                payload = {k: v for k, v in payload.items() if k != "max_tokens"}
                payload["max_completion_tokens"] = max_tokens
                adjusted = True
            elif not adjusted and "temperature" in payload and "temperature" in err_lower:
                payload = {k: v for k, v in payload.items() if k != "temperature"}
                adjusted = True
            elif not adjusted and "tools" in payload and ("tool" in err_lower or "function" in err_lower):
                payload = {k: v for k, v in payload.items() if k not in {"tools", "tool_choice"}}
                adjusted = True
            if not adjusted:
                break
            resp = self._post_raw(url, headers=headers, payload=payload)

        data = self._parse_response(resp)
        choices = data.get("choices") or []
        if not choices or not isinstance(choices[0], dict):
            raise VlmSynthesisError("VLM_EMPTY_RESPONSE", "OpenAI-compatible response missing choices")
        msg_obj = choices[0].get("message", {}) or {}
        content = msg_obj.get("content") or ""
        if isinstance(content, list):
            text = "\n".join(str(item.get("text", "")) for item in content if isinstance(item, dict) and "text" in item)
        else:
            text = str(content)
        text = text.strip()

        parsed_tool_calls: list[dict[str, Any]] = []
        for raw_tc in msg_obj.get("tool_calls") or []:
            if not isinstance(raw_tc, dict):
                continue
            fn = raw_tc.get("function") or {}
            tname = str(fn.get("name") or "").strip()
            if not tname:
                continue
            raw_args = fn.get("arguments")
            args_obj: dict[str, Any] = {}
            if isinstance(raw_args, dict):
                args_obj = raw_args
            elif isinstance(raw_args, str) and raw_args.strip():
                try:
                    dec = json.loads(raw_args)
                    if isinstance(dec, dict):
                        args_obj = dec
                except json.JSONDecodeError:
                    args_obj = {}
            parsed_tool_calls.append(
                {
                    "id": str(raw_tc.get("id") or f"call_{len(parsed_tool_calls) + 1}"),
                    "name": tname,
                    "arguments": args_obj,
                }
            )

        if not text and not parsed_tool_calls:
            raise VlmSynthesisError("VLM_EMPTY_RESPONSE", "OpenAI-compatible response returned empty text")

        usage_raw = data.get("usage")
        usage: dict[str, int] | None = None
        cached_tokens = 0
        if isinstance(usage_raw, dict):
            usage = {
                k: int(usage_raw[k])
                for k in ("prompt_tokens", "completion_tokens", "total_tokens")
                if isinstance(usage_raw.get(k), (int, float))
            } or None
            details = usage_raw.get("prompt_tokens_details")
            if isinstance(details, dict) and isinstance(details.get("cached_tokens"), (int, float)):
                cached_tokens = int(details["cached_tokens"])
            elif isinstance(usage_raw.get("cached_tokens"), (int, float)):
                cached_tokens = int(usage_raw["cached_tokens"])

        return {
            "reply_text": text,
            "tool_calls": parsed_tool_calls,
            "model": str(data.get("model") or self.model),
            "provider": self.provider,
            "usage": usage,
            "cached_tokens": cached_tokens,
            "cache_creation_tokens": 0,
        }

    @staticmethod
    def _is_claude5_or_no_temp_model(model: str) -> bool:
        low = model.strip().lower()
        return any(
            tok in low
            for tok in (
                "claude-haiku-5",
                "claude-sonnet-5",
                "claude-opus-5",
                "claude-fable-5",
                "claude-opus-4-7",
                "claude-opus-4-8",
            )
        )

    @staticmethod
    def _default_claude5_thinking_type(model: str) -> str | None:
        low = model.strip().lower()
        if "claude-haiku-5" in low:
            return "disabled"
        if any(k in low for k in ("claude-sonnet-5", "claude-opus-5", "claude-fable-5")):
            return "between_tools"
        return None

    def _call_bedrock_converse(
        self,
        system_prompt: str,
        user_prompt: str,
        history: list[dict[str, str]],
        encoded_images: list[tuple[str, str]],
        *,
        cached_context: str | None = None,
        tools: list[dict[str, Any]] | None = None,
        enable_prompt_caching: bool = True,
        max_tokens: int,
        temperature: float,
    ) -> dict[str, Any]:
        messages: list[dict[str, Any]] = []
        for turn in history:
            role = turn.get("role", "")
            content = str(turn.get("content", "")).strip()
            if role in {"user", "assistant"} and content:
                messages.append({"role": role, "content": [{"text": content}]})

        user_blocks: list[dict[str, Any]] = []
        for mime, b64 in encoded_images:
            user_blocks.append(
                {
                    "image": {
                        "format": _mime_to_bedrock_image_format(mime),
                        "source": {"bytes": b64},
                    }
                }
            )
        user_blocks.append({"text": user_prompt})
        messages.append({"role": "user", "content": user_blocks})

        is_claude5 = self._is_claude5_or_no_temp_model(self.model)

        def _build_payload(
            *,
            with_cache_points: bool,
            with_tools: bool,
            with_temperature: bool,
            thinking_type: str | None,
        ) -> dict[str, Any]:
            inf_cfg: dict[str, Any] = {"maxTokens": max_tokens}
            if with_temperature:
                inf_cfg["temperature"] = temperature
            pl: dict[str, Any] = {
                "messages": messages,
                "inferenceConfig": inf_cfg,
            }
            if thinking_type:
                pl["additionalModelRequestFields"] = {"thinking": {"type": thinking_type}}
            sys_blocks: list[dict[str, Any]] = []
            if system_prompt.strip():
                sys_blocks.append({"text": system_prompt.strip()})
            if cached_context and cached_context.strip():
                sys_blocks.append({"text": cached_context.strip()})
            if sys_blocks:
                if with_cache_points:
                    sys_blocks.append({"cachePoint": {"type": "default"}})
                pl["system"] = sys_blocks

            if with_tools and tools:
                tool_entries: list[dict[str, Any]] = [
                    {
                        "toolSpec": {
                            "name": t["name"],
                            "description": t["description"],
                            "inputSchema": {"json": t["input_schema"]},
                        }
                    }
                    for t in tools
                ]
                if with_cache_points:
                    tool_entries.append({"cachePoint": {"type": "default"}})
                pl["toolConfig"] = {"tools": tool_entries}
            return pl

        url = _resolve_bedrock_converse_url(self.api_url, self.model)
        headers = {"Authorization": f"Bearer {self.api_key}", "Content-Type": "application/json"}
        use_cache = bool(enable_prompt_caching)
        use_tools = bool(tools)
        use_temp = not is_claude5
        thinking_type = self._default_claude5_thinking_type(self.model)
        resp = self._post_raw(
            url,
            headers=headers,
            payload=_build_payload(
                with_cache_points=use_cache,
                with_tools=use_tools,
                with_temperature=use_temp,
                thinking_type=thinking_type,
            ),
        )
        for _ in range(4):
            if resp.status_code != 400:
                break
            err_low = resp.text.lower()
            changed = False
            if use_temp and "temperature" in err_low:
                use_temp = False
                changed = True
            elif thinking_type == "disabled" and "between_tools" in err_low:
                thinking_type = "between_tools"
                changed = True
            elif thinking_type is not None and ("thinking" in err_low or "additionalmodelrequestfields" in err_low):
                thinking_type = None
                changed = True
            elif use_cache and ("cache" in err_low or "cachepoint" in err_low):
                use_cache = False
                changed = True
            elif use_tools and "tool" in err_low:
                use_tools = False
                changed = True
            if not changed:
                break
            resp = self._post_raw(
                url,
                headers=headers,
                payload=_build_payload(
                    with_cache_points=use_cache,
                    with_tools=use_tools,
                    with_temperature=use_temp,
                    thinking_type=thinking_type,
                ),
            )

        data = self._parse_response(resp)
        out_blocks = data.get("output", {}).get("message", {}).get("content", [])
        text_parts: list[str] = []
        parsed_tool_calls: list[dict[str, Any]] = []
        for b in out_blocks:
            if not isinstance(b, dict):
                continue
            if "text" in b and b.get("text") is not None:
                text_parts.append(str(b["text"]))
            elif isinstance(b.get("toolUse"), dict):
                tu = b["toolUse"]
                tname = str(tu.get("name") or "").strip()
                if tname:
                    parsed_tool_calls.append(
                        {
                            "id": str(tu.get("toolUseId") or f"call_{len(parsed_tool_calls) + 1}"),
                            "name": tname,
                            "arguments": tu.get("input") if isinstance(tu.get("input"), dict) else {},
                        }
                    )

        text = "\n".join(text_parts).strip()
        if not text and not parsed_tool_calls:
            raise VlmSynthesisError("VLM_EMPTY_RESPONSE", "Bedrock Converse response returned empty text")

        usage_raw = data.get("usage")
        usage: dict[str, int] | None = None
        cached_tokens = 0
        cache_creation_tokens = 0
        if isinstance(usage_raw, dict):
            mapped: dict[str, int] = {}
            if isinstance(usage_raw.get("inputTokens"), (int, float)):
                mapped["prompt_tokens"] = int(usage_raw["inputTokens"])
            if isinstance(usage_raw.get("outputTokens"), (int, float)):
                mapped["completion_tokens"] = int(usage_raw["outputTokens"])
            if isinstance(usage_raw.get("totalTokens"), (int, float)):
                mapped["total_tokens"] = int(usage_raw["totalTokens"])
            if isinstance(usage_raw.get("cacheReadInputTokens"), (int, float)):
                cached_tokens = int(usage_raw["cacheReadInputTokens"])
                mapped["cached_tokens"] = cached_tokens
            if isinstance(usage_raw.get("cacheWriteInputTokens"), (int, float)):
                cache_creation_tokens = int(usage_raw["cacheWriteInputTokens"])
                mapped["cache_creation_tokens"] = cache_creation_tokens
            usage = mapped or None

        return {
            "reply_text": text,
            "tool_calls": parsed_tool_calls,
            "model": self.model,
            "provider": self.provider,
            "usage": usage,
            "cached_tokens": cached_tokens,
            "cache_creation_tokens": cache_creation_tokens,
        }

    def _call_gemini(
        self,
        system_prompt: str,
        user_prompt: str,
        history: list[dict[str, str]],
        encoded_images: list[tuple[str, str]],
        *,
        cached_context: str | None = None,
        tools: list[dict[str, Any]] | None = None,
        max_tokens: int,
        temperature: float,
        json_mode: bool,
    ) -> dict[str, Any]:
        contents: list[dict[str, Any]] = []
        for turn in history:
            role = turn.get("role", "")
            content = str(turn.get("content", "")).strip()
            if role in {"user", "assistant"} and content:
                contents.append(
                    {
                        "role": "model" if role == "assistant" else "user",
                        "parts": [{"text": content}],
                    }
                )
        parts: list[dict[str, Any]] = [{"text": user_prompt}]
        for mime, b64 in encoded_images:
            parts.append({"inlineData": {"mimeType": mime, "data": b64}})
        contents.append({"role": "user", "parts": parts})

        gen_cfg: dict[str, Any] = {
            "temperature": temperature,
            "maxOutputTokens": max_tokens,
        }
        if json_mode:
            gen_cfg["responseMimeType"] = "application/json"

        payload: dict[str, Any] = {
            "contents": contents,
            "generationConfig": gen_cfg,
        }
        full_sys = system_prompt.strip()
        if cached_context and cached_context.strip():
            full_sys = (full_sys + "\n\n" + cached_context.strip()).strip()
        if full_sys:
            payload["systemInstruction"] = {"parts": [{"text": full_sys}]}
        if tools:
            payload["tools"] = [
                {
                    "functionDeclarations": [
                        {
                            "name": t["name"],
                            "description": t["description"],
                            "parameters": t["input_schema"],
                        }
                        for t in tools
                    ]
                }
            ]

        url = self.api_url
        if "{model}" in url:
            url = url.replace("{model}", self.model)
        data = self._post(
            url,
            headers={"x-goog-api-key": self.api_key, "Content-Type": "application/json"},
            payload=payload,
        )
        candidates = data.get("candidates") or []
        if not candidates or not isinstance(candidates[0], dict):
            raise VlmSynthesisError("VLM_EMPTY_RESPONSE", "Gemini response missing candidates")
        resp_parts = candidates[0].get("content", {}).get("parts", [])
        text = "\n".join(str(p.get("text", "")) for p in resp_parts if isinstance(p, dict) and "text" in p).strip()
        parsed_tool_calls: list[dict[str, Any]] = []
        for p in resp_parts:
            if isinstance(p, dict) and isinstance(p.get("functionCall"), dict):
                fc = p["functionCall"]
                tname = str(fc.get("name") or "").strip()
                if tname:
                    parsed_tool_calls.append(
                        {
                            "id": f"call_{len(parsed_tool_calls) + 1}",
                            "name": tname,
                            "arguments": fc.get("args") if isinstance(fc.get("args"), dict) else {},
                        }
                    )
        if not text and not parsed_tool_calls:
            raise VlmSynthesisError("VLM_EMPTY_RESPONSE", "Gemini response returned empty text")

        usage_raw = data.get("usageMetadata")
        usage: dict[str, int] | None = None
        cached_tokens = 0
        if isinstance(usage_raw, dict):
            mapped: dict[str, int] = {}
            if isinstance(usage_raw.get("promptTokenCount"), (int, float)):
                mapped["prompt_tokens"] = int(usage_raw["promptTokenCount"])
            if isinstance(usage_raw.get("candidatesTokenCount"), (int, float)):
                mapped["completion_tokens"] = int(usage_raw["candidatesTokenCount"])
            if isinstance(usage_raw.get("totalTokenCount"), (int, float)):
                mapped["total_tokens"] = int(usage_raw["totalTokenCount"])
            if isinstance(usage_raw.get("cachedContentTokenCount"), (int, float)):
                cached_tokens = int(usage_raw["cachedContentTokenCount"])
                mapped["cached_tokens"] = cached_tokens
            usage = mapped or None

        return {
            "reply_text": text,
            "tool_calls": parsed_tool_calls,
            "model": self.model,
            "provider": self.provider,
            "usage": usage,
            "cached_tokens": cached_tokens,
            "cache_creation_tokens": 0,
        }

    def _build_anthropic_payload(
        self,
        *,
        system_prompt: str,
        user_prompt: str,
        history: list[dict[str, str]],
        encoded_images: list[tuple[str, str]],
        cached_context: str | None,
        tools: list[dict[str, Any]] | None,
        enable_prompt_caching: bool,
        max_tokens: int,
        temperature: float,
        stream: bool = False,
    ) -> dict[str, Any]:
        messages: list[dict[str, Any]] = []
        for turn in history:
            role = turn.get("role", "")
            content = str(turn.get("content", "")).strip()
            if role in {"user", "assistant"} and content:
                messages.append({"role": role, "content": content})

        content_blocks: list[dict[str, Any]] = []
        for mime, b64 in encoded_images:
            content_blocks.append(
                {
                    "type": "image",
                    "source": {"type": "base64", "media_type": mime, "data": b64},
                }
            )
        content_blocks.append({"type": "text", "text": user_prompt})
        messages.append({"role": "user", "content": content_blocks})

        payload: dict[str, Any] = {
            "model": self.model,
            "max_tokens": max_tokens,
            "messages": messages,
        }
        if not self._is_claude5_or_no_temp_model(self.model):
            payload["temperature"] = temperature
        elif (t_type := self._default_claude5_thinking_type(self.model)) is not None:
            payload["thinking"] = {"type": t_type}
        if stream:
            payload["stream"] = True

        sys_clean = system_prompt.strip()
        ctx_clean = (cached_context or "").strip()
        if sys_clean or ctx_clean:
            if enable_prompt_caching or ctx_clean:
                sys_blocks: list[dict[str, Any]] = []
                if sys_clean:
                    sys_blocks.append({"type": "text", "text": sys_clean})
                if ctx_clean:
                    sys_blocks.append({"type": "text", "text": ctx_clean})
                if enable_prompt_caching and sys_blocks:
                    # Explicit ephemeral cache breakpoint (compatible with both direct Anthropic & Bedrock!)
                    sys_blocks[-1]["cache_control"] = {"type": "ephemeral"}
                payload["system"] = sys_blocks
            else:
                payload["system"] = sys_clean

        if tools:
            tool_defs: list[dict[str, Any]] = [
                {
                    "name": t["name"],
                    "description": t["description"],
                    "input_schema": t["input_schema"],
                }
                for t in tools
            ]
            if enable_prompt_caching and tool_defs:
                tool_defs[-1]["cache_control"] = {"type": "ephemeral"}
            payload["tools"] = tool_defs
        return payload

    def _call_anthropic(
        self,
        system_prompt: str,
        user_prompt: str,
        history: list[dict[str, str]],
        encoded_images: list[tuple[str, str]],
        *,
        cached_context: str | None = None,
        tools: list[dict[str, Any]] | None = None,
        enable_prompt_caching: bool = True,
        max_tokens: int,
        temperature: float,
        api_url: str | None = None,
        use_bearer_auth: bool = False,
    ) -> dict[str, Any]:
        headers = {
            "anthropic-version": "2023-06-01",
            "Content-Type": "application/json",
        }
        if use_bearer_auth:
            headers["Authorization"] = f"Bearer {self.api_key}"
        else:
            headers["x-api-key"] = self.api_key

        target_url = api_url or self.api_url
        use_cache = bool(enable_prompt_caching)
        payload = self._build_anthropic_payload(
            system_prompt=system_prompt,
            user_prompt=user_prompt,
            history=history,
            encoded_images=encoded_images,
            cached_context=cached_context,
            tools=tools,
            enable_prompt_caching=use_cache,
            max_tokens=max_tokens,
            temperature=temperature,
            stream=False,
        )
        resp = self._post_raw(target_url, headers=headers, payload=payload)
        if resp.status_code == 400 and use_cache and "cache_control" in resp.text.lower():
            payload = self._build_anthropic_payload(
                system_prompt=system_prompt,
                user_prompt=user_prompt,
                history=history,
                encoded_images=encoded_images,
                cached_context=cached_context,
                tools=tools,
                enable_prompt_caching=False,
                max_tokens=max_tokens,
                temperature=temperature,
                stream=False,
            )
            resp = self._post_raw(target_url, headers=headers, payload=payload)

        data = self._parse_response(resp)
        blocks = data.get("content") or []
        text = "\n".join(str(b.get("text", "")) for b in blocks if isinstance(b, dict) and b.get("type") == "text").strip()
        parsed_tool_calls: list[dict[str, Any]] = []
        for b in blocks:
            if isinstance(b, dict) and b.get("type") == "tool_use":
                tname = str(b.get("name") or "").strip()
                if tname:
                    parsed_tool_calls.append(
                        {
                            "id": str(b.get("id") or f"call_{len(parsed_tool_calls) + 1}"),
                            "name": tname,
                            "arguments": b.get("input") if isinstance(b.get("input"), dict) else {},
                        }
                    )
        if not text and not parsed_tool_calls:
            raise VlmSynthesisError("VLM_EMPTY_RESPONSE", "Anthropic response returned empty text")

        usage_raw = data.get("usage")
        usage: dict[str, int] | None = None
        cached_tokens = 0
        cache_creation_tokens = 0
        if isinstance(usage_raw, dict):
            mapped: dict[str, int] = {}
            if isinstance(usage_raw.get("input_tokens"), (int, float)):
                mapped["prompt_tokens"] = int(usage_raw["input_tokens"])
            if isinstance(usage_raw.get("output_tokens"), (int, float)):
                mapped["completion_tokens"] = int(usage_raw["output_tokens"])
            if isinstance(usage_raw.get("cache_read_input_tokens"), (int, float)):
                cached_tokens = int(usage_raw["cache_read_input_tokens"])
                mapped["cached_tokens"] = cached_tokens
            if isinstance(usage_raw.get("cache_creation_input_tokens"), (int, float)):
                cache_creation_tokens = int(usage_raw["cache_creation_input_tokens"])
                mapped["cache_creation_tokens"] = cache_creation_tokens
            if "prompt_tokens" in mapped and "completion_tokens" in mapped:
                mapped["total_tokens"] = mapped["prompt_tokens"] + mapped["completion_tokens"] + cached_tokens + cache_creation_tokens
            usage = mapped or None

        return {
            "reply_text": text,
            "tool_calls": parsed_tool_calls,
            "model": str(data.get("model") or self.model),
            "provider": self.provider,
            "usage": usage,
            "cached_tokens": cached_tokens,
            "cache_creation_tokens": cache_creation_tokens,
        }

    def _stream_anthropic(
        self,
        *,
        system_prompt: str,
        user_prompt: str,
        history: list[dict[str, str]],
        encoded_images: list[tuple[str, str]],
        cached_context: str | None,
        tools: list[dict[str, Any]],
        enable_prompt_caching: bool,
        max_tokens: int,
        temperature: float,
        api_url: str,
        use_bearer_auth: bool,
    ) -> Iterator[dict[str, Any]]:
        headers = {
            "anthropic-version": "2023-06-01",
            "Content-Type": "application/json",
            "Accept": "text/event-stream",
        }
        if use_bearer_auth:
            headers["Authorization"] = f"Bearer {self.api_key}"
        else:
            headers["x-api-key"] = self.api_key

        payload = self._build_anthropic_payload(
            system_prompt=system_prompt,
            user_prompt=user_prompt,
            history=history,
            encoded_images=encoded_images,
            cached_context=cached_context,
            tools=tools,
            enable_prompt_caching=enable_prompt_caching,
            max_tokens=max_tokens,
            temperature=temperature,
            stream=True,
        )

        text_chunks: list[str] = []
        active_tools: dict[int, dict[str, Any]] = {}
        final_tool_calls: list[dict[str, Any]] = []
        usage: dict[str, int] = {}
        cached_tokens = 0
        cache_creation_tokens = 0
        out_model = self.model

        try:
            with httpx.Client(timeout=self.timeout_sec, transport=self._transport) as client:
                with client.stream("POST", api_url, headers=headers, json=payload) as resp:
                    if resp.status_code == 429:
                        raise VlmSynthesisError("VLM_RATE_LIMITED", "VLM provider returned HTTP 429")
                    if resp.status_code in {401, 403}:
                        raise VlmSynthesisError("VLM_AUTH_ERROR", f"VLM provider rejected credentials (HTTP {resp.status_code})")
                    if resp.status_code >= 400:
                        body_txt = resp.read().decode("utf-8", errors="replace")[:300]
                        raise VlmSynthesisError("VLM_HTTP_ERROR", f"VLM provider returned HTTP {resp.status_code}: {body_txt}")

                    ctype = (resp.headers.get("content-type") or "").lower()
                    if "text/event-stream" not in ctype:
                        raw_data = json.loads(resp.read().decode("utf-8"))
                        blocks = raw_data.get("content") or []
                        reply_text = "\n".join(str(b.get("text", "")) for b in blocks if isinstance(b, dict) and b.get("type") == "text").strip()
                        for clause in [c for c in re.split(r"(?<=[.!?;:])\s+", reply_text) if c]:
                            yield {"type": "delta", "text": clause + " "}
                        for b in blocks:
                            if isinstance(b, dict) and b.get("type") == "tool_use":
                                tc = {"id": str(b.get("id") or "call_1"), "name": str(b.get("name") or ""), "arguments": b.get("input") or {}}
                                final_tool_calls.append(tc)
                                yield {"type": "tool_call", "tool_call": tc}
                        u_raw = raw_data.get("usage") or {}
                        pt = int(u_raw.get("input_tokens", 0) or 0)
                        ct = int(u_raw.get("output_tokens", 0) or 0)
                        cached_tokens = int(u_raw.get("cache_read_input_tokens", 0) or 0)
                        cache_creation_tokens = int(u_raw.get("cache_creation_input_tokens", 0) or 0)
                        usage_out = {"prompt_tokens": pt, "completion_tokens": ct, "total_tokens": pt + ct + cached_tokens + cache_creation_tokens, "cached_tokens": cached_tokens, "cache_creation_tokens": cache_creation_tokens}
                        self._record_usage({"model": str(raw_data.get("model") or self.model), "usage": usage_out}, json_mode=False)
                        yield {"type": "done", "reply_text": reply_text, "tool_calls": final_tool_calls, "model": str(raw_data.get("model") or self.model), "provider": self.provider, "usage": usage_out, "cached_tokens": cached_tokens, "cache_creation_tokens": cache_creation_tokens}
                        return

                    for line in resp.iter_lines():
                        if not line or not line.startswith("data:"):
                            continue
                        raw_ev = line[5:].strip()
                        if not raw_ev or raw_ev == "[DONE]":
                            continue
                        try:
                            ev = json.loads(raw_ev)
                        except json.JSONDecodeError:
                            continue
                        etype = str(ev.get("type") or "")
                        if etype == "message_start":
                            msg = ev.get("message") or {}
                            if msg.get("model"):
                                out_model = str(msg["model"])
                            u0 = msg.get("usage") or {}
                            if isinstance(u0.get("input_tokens"), (int, float)):
                                usage["prompt_tokens"] = int(u0["input_tokens"])
                            if isinstance(u0.get("cache_read_input_tokens"), (int, float)):
                                cached_tokens = int(u0["cache_read_input_tokens"])
                                usage["cached_tokens"] = cached_tokens
                            if isinstance(u0.get("cache_creation_input_tokens"), (int, float)):
                                cache_creation_tokens = int(u0["cache_creation_input_tokens"])
                                usage["cache_creation_tokens"] = cache_creation_tokens
                        elif etype == "content_block_start":
                            idx = int(ev.get("index", 0))
                            cb = ev.get("content_block") or {}
                            if cb.get("type") == "tool_use":
                                active_tools[idx] = {
                                    "id": str(cb.get("id") or f"call_{idx + 1}"),
                                    "name": str(cb.get("name") or ""),
                                    "json_buf": "",
                                }
                        elif etype == "content_block_delta":
                            idx = int(ev.get("index", 0))
                            delta = ev.get("delta") or {}
                            if delta.get("type") == "text_delta" and delta.get("text"):
                                piece = str(delta["text"])
                                text_chunks.append(piece)
                                yield {"type": "delta", "text": piece}
                            elif delta.get("type") == "input_json_delta" and idx in active_tools:
                                active_tools[idx]["json_buf"] += str(delta.get("partial_json") or "")
                        elif etype == "content_block_stop":
                            idx = int(ev.get("index", 0))
                            if idx in active_tools:
                                entry = active_tools.pop(idx)
                                args_obj: dict[str, Any] = {}
                                if entry["json_buf"].strip():
                                    try:
                                        dec = json.loads(entry["json_buf"])
                                        if isinstance(dec, dict):
                                            args_obj = dec
                                    except json.JSONDecodeError:
                                        args_obj = {}
                                tc = {"id": entry["id"], "name": entry["name"], "arguments": args_obj}
                                if tc["name"]:
                                    final_tool_calls.append(tc)
                                    yield {"type": "tool_call", "tool_call": tc}
                        elif etype == "message_delta":
                            u1 = ev.get("usage") or {}
                            if isinstance(u1.get("output_tokens"), (int, float)):
                                usage["completion_tokens"] = int(u1["output_tokens"])
        except VlmSynthesisError:
            raise
        except httpx.HTTPError as exc:
            raise VlmSynthesisError("VLM_NETWORK_ERROR", f"VLM stream failed: {exc.__class__.__name__}") from exc

        reply_text = "".join(text_chunks).strip()
        if "prompt_tokens" in usage or "completion_tokens" in usage:
            usage["total_tokens"] = usage.get("prompt_tokens", 0) + usage.get("completion_tokens", 0) + cached_tokens + cache_creation_tokens
        usage_out_opt = usage or None
        self._record_usage({"model": out_model, "usage": usage_out_opt}, json_mode=False)
        yield {
            "type": "done",
            "reply_text": reply_text,
            "tool_calls": final_tool_calls,
            "model": out_model,
            "provider": self.provider,
            "usage": usage_out_opt,
            "cached_tokens": cached_tokens,
            "cache_creation_tokens": cache_creation_tokens,
        }

    def _stream_openai_compatible(
        self,
        *,
        system_prompt: str,
        user_prompt: str,
        history: list[dict[str, str]],
        encoded_images: list[tuple[str, str]],
        cached_context: str | None,
        tools: list[dict[str, Any]],
        max_tokens: int,
        temperature: float,
    ) -> Iterator[dict[str, Any]]:
        full_system = system_prompt.strip()
        if cached_context and cached_context.strip():
            full_system = (full_system + "\n\n" + cached_context.strip()).strip()
        msgs: list[dict[str, Any]] = []
        if full_system:
            msgs.append({"role": "system", "content": full_system})
        for turn in history:
            role = turn.get("role", "")
            content = str(turn.get("content", "")).strip()
            if role in {"user", "assistant"} and content:
                msgs.append({"role": role, "content": content})
        if encoded_images:
            u_blocks: list[dict[str, Any]] = [{"type": "text", "text": user_prompt}]
            for mime, b64 in encoded_images:
                u_blocks.append({"type": "image_url", "image_url": {"url": f"data:{mime};base64,{b64}"}})
            msgs.append({"role": "user", "content": u_blocks})
        else:
            msgs.append({"role": "user", "content": user_prompt})

        payload: dict[str, Any] = {
            "model": self.model,
            "temperature": temperature,
            "max_tokens": max_tokens,
            "messages": msgs,
            "stream": True,
        }
        if tools:
            payload["tools"] = [
                {"type": "function", "function": {"name": t["name"], "description": t["description"], "parameters": t["input_schema"]}}
                for t in tools
            ]
            payload["tool_choice"] = "auto"

        url = _normalize_openai_chat_url(self.api_url)
        headers = {"Authorization": f"Bearer {self.api_key}", "Content-Type": "application/json", "Accept": "text/event-stream"}
        text_chunks: list[str] = []
        tc_acc: dict[int, dict[str, str]] = {}
        usage: dict[str, int] | None = None
        cached_tokens = 0
        out_model = self.model

        try:
            with httpx.Client(timeout=self.timeout_sec, transport=self._transport) as client:
                with client.stream("POST", url, headers=headers, json=payload) as resp:
                    if resp.status_code == 429:
                        raise VlmSynthesisError("VLM_RATE_LIMITED", "VLM provider returned HTTP 429")
                    if resp.status_code in {401, 403}:
                        raise VlmSynthesisError("VLM_AUTH_ERROR", f"VLM provider rejected credentials (HTTP {resp.status_code})")
                    if resp.status_code >= 400:
                        body_txt = resp.read().decode("utf-8", errors="replace")[:300]
                        raise VlmSynthesisError("VLM_HTTP_ERROR", f"VLM provider returned HTTP {resp.status_code}: {body_txt}")

                    ctype = (resp.headers.get("content-type") or "").lower()
                    if "text/event-stream" not in ctype:
                        res = self.generate_chat(
                            system_prompt=system_prompt,
                            user_prompt=user_prompt,
                            history=history,
                            encoded_images=encoded_images,
                            cached_context=cached_context,
                            tools=tools,
                            max_tokens=max_tokens,
                            temperature=temperature,
                        )
                        reply_text = str(res.get("reply_text") or "")
                        for clause in [c for c in re.split(r"(?<=[.!?;:])\s+", reply_text) if c]:
                            yield {"type": "delta", "text": clause + " "}
                        for tc in res.get("tool_calls") or []:
                            yield {"type": "tool_call", "tool_call": tc}
                        yield {
                            "type": "done",
                            "reply_text": reply_text,
                            "tool_calls": list(res.get("tool_calls") or []),
                            "model": str(res.get("model") or self.model),
                            "provider": self.provider,
                            "usage": res.get("usage"),
                            "cached_tokens": int(res.get("cached_tokens") or 0),
                            "cache_creation_tokens": 0,
                        }
                        return

                    for line in resp.iter_lines():
                        if not line or not line.startswith("data:"):
                            continue
                        raw_ev = line[5:].strip()
                        if not raw_ev or raw_ev == "[DONE]":
                            continue
                        try:
                            ev = json.loads(raw_ev)
                        except json.JSONDecodeError:
                            continue
                        if ev.get("model"):
                            out_model = str(ev["model"])
                        u_raw = ev.get("usage")
                        if isinstance(u_raw, dict):
                            usage = {
                                k: int(u_raw[k])
                                for k in ("prompt_tokens", "completion_tokens", "total_tokens")
                                if isinstance(u_raw.get(k), (int, float))
                            } or usage
                            det = u_raw.get("prompt_tokens_details")
                            if isinstance(det, dict) and isinstance(det.get("cached_tokens"), (int, float)):
                                cached_tokens = int(det["cached_tokens"])
                        for ch in ev.get("choices") or []:
                            delta = ch.get("delta") or {}
                            if delta.get("content"):
                                piece = str(delta["content"])
                                text_chunks.append(piece)
                                yield {"type": "delta", "text": piece}
                            for tcd in delta.get("tool_calls") or []:
                                idx = int(tcd.get("index", 0))
                                slot = tc_acc.setdefault(idx, {"id": f"call_{idx + 1}", "name": "", "arguments": ""})
                                if tcd.get("id"):
                                    slot["id"] = str(tcd["id"])
                                fn = tcd.get("function") or {}
                                if fn.get("name"):
                                    slot["name"] += str(fn["name"])
                                if fn.get("arguments"):
                                    slot["arguments"] += str(fn["arguments"])
        except VlmSynthesisError:
            raise
        except httpx.HTTPError as exc:
            raise VlmSynthesisError("VLM_NETWORK_ERROR", f"VLM stream failed: {exc.__class__.__name__}") from exc

        final_tool_calls: list[dict[str, Any]] = []
        for idx in sorted(tc_acc):
            slot = tc_acc[idx]
            if not slot["name"]:
                continue
            args_obj: dict[str, Any] = {}
            if slot["arguments"].strip():
                try:
                    dec = json.loads(slot["arguments"])
                    if isinstance(dec, dict):
                        args_obj = dec
                except json.JSONDecodeError:
                    args_obj = {}
            tc = {"id": slot["id"], "name": slot["name"], "arguments": args_obj}
            final_tool_calls.append(tc)
            yield {"type": "tool_call", "tool_call": tc}

        reply_text = "".join(text_chunks).strip()
        self._record_usage({"model": out_model, "usage": usage}, json_mode=False)
        yield {
            "type": "done",
            "reply_text": reply_text,
            "tool_calls": final_tool_calls,
            "model": out_model,
            "provider": self.provider,
            "usage": usage,
            "cached_tokens": cached_tokens,
            "cache_creation_tokens": 0,
        }


def select_key_datasheet_pages(doc_out: DocumentBuildOutput, *, max_pages: int = 4) -> list[tuple[int, Path]]:
    """
    Generically choose the most informative rasterized datasheet PNG pages for multimodal analysis
    (cover/overview page + pages with highest engineering/dimension/diagram keyword density).
    """
    available = [
        p for p in doc_out.pages if p.image_local_path is not None and p.image_local_path.is_file()
    ]
    if not available or max_pages <= 0:
        return []

    chosen: dict[int, Path] = {}
    # Always include page 1 if available (product photo / overview / cover)
    for p in available:
        if p.page == 1 and p.image_local_path is not None:
            chosen[1] = p.image_local_path
            break

    scored: list[tuple[int, int, Path]] = []
    for p in available:
        if p.page in chosen or p.image_local_path is None:
            continue
        hits = len(_ENGINEERING_PAGE_KEYWORDS.findall(p.text))
        # Extra boost when numeric millimeter values appear in page text
        mm_hits = len(re.findall(r"\b\d+(?:\.\d+)?\s*mm\b", p.text, re.IGNORECASE))
        score = hits + (mm_hits * 3)
        scored.append((score, -p.page, p.image_local_path))

    scored.sort(reverse=True)
    for _score, neg_page, path in scored:
        if len(chosen) >= max_pages:
            break
        chosen[-neg_page] = path

    return sorted(chosen.items(), key=lambda kv: kv[0])


def _validate_geometry_node(node: dict[str, Any], *, path: str, errors: list[str], depth: int = 0) -> None:
    if depth > 6:
        errors.append(f"{path}: geometry nesting depth exceeds 6")
        return
    if not isinstance(node, dict):
        errors.append(f"{path}: geometry entry must be an object")
        return
    kind = str(node.get("kind", "")).strip()
    if kind not in SUPPORTED_PRIMITIVE_KINDS:
        errors.append(f"{path}: unsupported geometry kind {kind!r}")
        return

    if kind == "composite_part":
        children = node.get("children")
        if not isinstance(children, list) or not children:
            errors.append(f"{path}: composite_part requires non-empty children[]")
            return
        for idx, child in enumerate(children):
            _validate_geometry_node(child, path=f"{path}.children[{idx}]", errors=errors, depth=depth + 1)
    elif kind == "pattern":
        count = node.get("count")
        if not isinstance(count, int) or count < 1 or count > 256:
            errors.append(f"{path}: pattern count must be an integer in 1..256")
        item = node.get("item")
        if not isinstance(item, dict):
            errors.append(f"{path}: pattern requires an item object")
        else:
            _validate_geometry_node(item, path=f"{path}.item", errors=errors, depth=depth + 1)
    elif kind == "lathe_profile":
        pts = node.get("points_mm")
        if not isinstance(pts, list) or len(pts) < 2:
            errors.append(f"{path}: lathe_profile requires at least 2 [r, z] points_mm")
    elif kind == "extruded_polygon":
        outer = node.get("outer_mm")
        if not isinstance(outer, list) or len(outer) < 3:
            errors.append(f"{path}: extruded_polygon requires outer_mm with >= 3 [x, y] points")
    elif kind == "slotted_cylinder":
        if float(node.get("outer_diameter_mm", 0)) <= 0:
            errors.append(f"{path}: slotted_cylinder requires positive outer_diameter_mm")
    elif kind == "hex_prism":
        if float(node.get("across_flats_mm", node.get("diameter_mm", 0))) <= 0:
            errors.append(f"{path}: hex_prism requires positive across_flats_mm or diameter_mm")
    elif kind in {"box", "rounded_box"}:
        sz = node.get("size_mm")
        if not isinstance(sz, list) or len(sz) != 3 or any(float(v) <= 0 for v in sz):
            errors.append(f"{path}: {kind} requires positive 3-element size_mm")
    elif kind == "tube_path":
        pts = node.get("points_mm")
        if not isinstance(pts, list) or len(pts) < 2:
            errors.append(f"{path}: tube_path requires at least 2 [x, y, z] points_mm")
        if float(node.get("diameter_mm", 0)) <= 0:
            errors.append(f"{path}: tube_path requires positive diameter_mm")
    elif kind == "cylinder":
        if float(node.get("diameter_mm", 0)) <= 0:
            errors.append(f"{path}: cylinder requires positive diameter_mm")


def validate_recipe_schema(
    recipe: dict[str, Any],
    *,
    document_page_count: int | None = None,
) -> tuple[bool, list[str]]:
    """Validate declarative CAD recipe v1/v2 structure generically before building a GLB."""
    errors: list[str] = []
    if not isinstance(recipe, dict):
        return False, ["Recipe root must be a JSON object"]

    schema_ver = int(recipe.get("recipe_schema_version", recipe.get("schema_version", 1)))
    if schema_ver not in {1, 2}:
        errors.append(f"Unsupported recipe schema version: {schema_ver}")

    for field in ("product_id", "variant_id"):
        if not str(recipe.get(field, "")).strip():
            errors.append(f"Missing required field: {field}")

    parts = recipe.get("parts")
    if not isinstance(parts, list) or not parts:
        errors.append("Recipe must contain a non-empty parts[] array")
        return False, errors

    seen_part_ids: set[str] = set()
    seen_node_ids: set[str] = set()
    for idx, part in enumerate(parts):
        if not isinstance(part, dict):
            errors.append(f"parts[{idx}] must be an object")
            continue
        pid = str(part.get("part_id", "")).strip()
        nid = str(part.get("node_id", "")).strip()
        if not pid:
            errors.append(f"parts[{idx}] missing part_id")
        elif pid in seen_part_ids:
            errors.append(f"Duplicate part_id: {pid}")
        else:
            seen_part_ids.add(pid)

        if not nid:
            errors.append(f"parts[{idx}] missing node_id")
        elif nid in seen_node_ids:
            errors.append(f"Duplicate node_id: {nid}")
        else:
            seen_node_ids.add(nid)

        if not str(part.get("citation_id", "")).strip():
            errors.append(f"parts[{idx}] ({pid}) missing citation_id")

        page = part.get("page")
        if page is None:
            errors.append(f"parts[{idx}] ({pid}) missing page")
        elif document_page_count is not None:
            try:
                p_int = int(page)
                if p_int < 1 or p_int > document_page_count:
                    errors.append(f"parts[{idx}] ({pid}) page {p_int} outside 1..{document_page_count}")
            except (TypeError, ValueError):
                errors.append(f"parts[{idx}] ({pid}) has non-integer page {page!r}")

        _validate_geometry_node(part, path=f"parts[{idx}]", errors=errors)

    for idx, act in enumerate(recipe.get("actions", [])):
        if not isinstance(act, dict):
            errors.append(f"actions[{idx}] must be an object")
            continue
        pid = str(act.get("part_id", "")).strip()
        if pid and pid not in seen_part_ids:
            errors.append(f"actions[{idx}] references unknown part_id: {pid}")
        if document_page_count is not None and "page" in act and act["page"] is not None:
            try:
                p_int = int(act["page"])
                if p_int < 1 or p_int > document_page_count:
                    errors.append(f"actions[{idx}] page {p_int} outside 1..{document_page_count}")
            except (TypeError, ValueError):
                errors.append(f"actions[{idx}] has non-integer page {act['page']!r}")

    return len(errors) == 0, errors


def _normalize_vlm_recipe(raw_recipe: dict[str, Any]) -> dict[str, Any]:
    """Flatten common harmless VLM nesting/alias variants before strict schema & semantic validation."""
    parts = raw_recipe.get("parts")
    seen_part_ids: set[str] = set()
    if isinstance(parts, list):
        fixed_parts: list[Any] = []
        for part in parts:
            if isinstance(part, dict):
                p = dict(part)
                geom = p.get("geometry")
                if not p.get("kind") and isinstance(geom, dict) and geom.get("kind"):
                    p.pop("geometry", None)
                    for k, v in geom.items():
                        p.setdefault(k, v)
                if not p.get("kind") and isinstance(p.get("children"), list) and p["children"]:
                    p["kind"] = "composite_part"
                pid = str(p.get("part_id", "")).strip()
                if pid:
                    seen_part_ids.add(pid)
                fixed_parts.append(p)
            else:
                fixed_parts.append(part)
        raw_recipe["parts"] = fixed_parts

    actions = raw_recipe.get("actions")
    if isinstance(actions, list):
        fixed_actions: list[dict[str, Any]] = []
        for idx, act in enumerate(actions):
            if not isinstance(act, dict):
                continue
            a = dict(act)
            pid = str(
                a.get("part_id")
                or a.get("target_part_id")
                or a.get("target_part")
                or a.get("part")
                or ""
            ).strip()
            if not pid or (seen_part_ids and pid not in seen_part_ids):
                continue
            a["part_id"] = pid
            a.setdefault("action_id", f"act_{idx + 1}")
            fixed_actions.append(a)
        raw_recipe["actions"] = fixed_actions
    return raw_recipe


def build_recipe_synthesis_prompts(
    *,
    manufacturer: str,
    model: str,
    variant: str | None,
    product_id: str,
    variant_id: str,
    doc_out: DocumentBuildOutput,
    selected_pages: list[int],
    ref_image_count: int,
    existing_recipe: dict[str, Any] | None = None,
    review_feedback: str | None = None,
) -> tuple[str, str]:
    """Build generic system + user prompts instructing a VLM to emit CAD recipe schema v2 JSON."""
    system_prompt = (
        "You are a precision mechanical CAD engineer generating a declarative JSON v2 parametric CAD recipe "
        "for glTF 2.0 PBR digital twin construction.\n"
        "STRICT TRUTH HIERARCHY (MANDATORY):\n"
        "1. The official OEM PDF datasheet pages and extracted text are the sole authoritative source for "
        "overall dimensions (in millimeters), mechanical drawings, internal components (PCBs, switches, "
        "terminals, sensors), wiring color codes, and physical page citations.\n"
        "2. Multi-angle external product photos may ONLY enrich outer silhouette, chamfers/bevels, "
        "ventilation slots, hex nuts, mounting hole geometry, and PBR surface finishes "
        "(baseColorFactor RGBA 0..1, metallicFactor 0..1, roughnessFactor 0..1).\n"
        "3. NEVER invent internal parts not documented in the datasheet. If dimensions or geometry cannot be "
        "determined with engineering fidelity, return {\"unconfirmed\": true, \"reason\": \"...\"}.\n"
        "4. Output ONLY valid JSON (English keys/labels only) conforming to recipe_schema_version=2.\n"
        "SUPPORTED UNIVERSAL PRIMITIVES (place `kind` and primitive fields DIRECTLY on each item in `parts[]`, NOT nested inside a `geometry` wrapper):\n"
        "- lathe_profile: {kind: 'lathe_profile', points_mm: [[r,z],...], segments: 36, material}\n"
        "- extruded_polygon: {kind: 'extruded_polygon', outer_mm: [[x,y],...], circular_holes_mm: [{x,y,diameter_mm}], z_start_mm, z_end_mm, bevel_mm, material}\n"
        "- slotted_cylinder: {kind: 'slotted_cylinder', outer_diameter_mm, inner_diameter_mm, z_start_mm, z_end_mm, slot_count, slot_rows, core_diameter_mm, material}\n"
        "- hex_prism: {kind: 'hex_prism', across_flats_mm, z_start_mm, z_end_mm, chamfer_mm, material}\n"
        "- rounded_box: {kind: 'rounded_box', size_mm: [sx,sy,sz], center_mm: [cx,cy,cz], bevel_mm, material}\n"
        "- tube_path: {kind: 'tube_path', points_mm: [[x,y,z],...], diameter_mm, sections, material}\n"
        "- pattern: {kind: 'pattern', mode: 'linear'|'radial', count, step_mm: [dx,dy,dz] | radius_mm, item: <primitive>}\n"
        "- composite_part: {kind: 'composite_part', children: [<primitive>, ...]}\n"
        "Every item in `parts[]` MUST include top-level `part_id`, `node_id` (unique PascalCase), `aliases`, `kind`, `citation_id` (format '<document_id>:p<page>:section1'), and `page` (integer 1..page_count).\n"
        "Every item in `actions[]` MUST include `action_id`, `part_id` (MUST exactly match one of `parts[].part_id`), `label`, `citation_id`, and `page`.\n"
        "Use `material: {name, baseColorFactor: [r,g,b,1.0], metallicFactor, roughnessFactor}` for realistic PBR surfaces.\n"
        "Keep `control_measurements_m` consistent with your actual part coordinates in meters (1 mm = 0.001 m)."
    )

    page_snippets = []
    for p in doc_out.pages:
        if p.page in selected_pages or p.page <= 3:
            excerpt = p.text[:1400].strip()
            if excerpt:
                page_snippets.append(f"--- PAGE {p.page} ({p.citation_id}) ---\n{excerpt}")

    user_sections = [
        f"Target Device: manufacturer={manufacturer!r}, model={model!r}, variant={variant!r}",
        f"Canonical IDs: product_id={product_id!r}, variant_id={variant_id!r}",
        f"Document ID: {doc_out.document_id!r}, Revision: {doc_out.revision_label!r}, Total Pages: {doc_out.page_count}",
        f"Attached Images: {len(selected_pages)} datasheet PNG page(s) {selected_pages}, "
        f"plus {ref_image_count} ephemeral multi-angle reference photo(s).",
        "Extracted Datasheet Text Excerpts:\n" + ("\n\n".join(page_snippets) or "(No embedded text; inspect PNGs)"),
    ]
    if existing_recipe is not None:
        user_sections.append(
            "Existing Verified Baseline Recipe (preserve all part_id, node_id, legacy_zone_id, "
            "control_measurements_m, views, and actions while upgrading geometry/PBR fidelity):\n"
            + json.dumps(existing_recipe, indent=2)
        )
    if review_feedback:
        user_sections.append(
            "VISUAL SELF-REVIEW FEEDBACK FROM PREVIOUS ATTEMPT (fix every listed defect):\n" + review_feedback
        )

    user_sections.append(
        "Return a single JSON object with recipe_schema_version=2, scale_to_meters=0.001, "
        "control_measurements_m, parts[], views[], and actions[]."
    )
    return system_prompt, "\n\n".join(user_sections)


def synthesize_cad_recipe(
    *,
    doc_out: DocumentBuildOutput,
    manufacturer: str,
    model: str,
    variant: str | None,
    product_id: str,
    variant_id: str,
    harvested_images: list[HarvestedImage] | None = None,
    existing_recipe: dict[str, Any] | None = None,
    step_path: Path | None = None,
    vlm_client: VlmClient | None = None,
    review_feedback: str | None = None,
) -> RecipeSynthesisResult:
    """
    Generically synthesize or select a validated CAD v2 recipe for any product/variant.
    Never hardcodes sensor-specific geometry in Python.
    """
    refs = list(harvested_images or [])
    key_pages = select_key_datasheet_pages(doc_out, max_pages=4)
    selected_page_nums = [pg for pg, _ in key_pages]

    if step_path is not None and step_path.is_file():
        return RecipeSynthesisResult(
            recipe=existing_recipe,
            origin="oem_step",
            reason_codes=[],
            validation_errors=[],
            selected_pages=selected_page_nums,
            ref_image_count=len(refs),
        )

    if vlm_client is not None:
        system_prompt, user_prompt = build_recipe_synthesis_prompts(
            manufacturer=manufacturer,
            model=model,
            variant=variant,
            product_id=product_id,
            variant_id=variant_id,
            doc_out=doc_out,
            selected_pages=selected_page_nums,
            ref_image_count=len(refs),
            existing_recipe=existing_recipe,
            review_feedback=review_feedback,
        )
        image_inputs = [p for _, p in key_pages] + [h.local_path for h in refs[:6]]
        try:
            raw_recipe = vlm_client.generate_json(
                system_prompt=system_prompt,
                user_prompt=user_prompt,
                image_paths=image_inputs,
            )
        except VlmSynthesisError as exc:
            if existing_recipe is not None:
                ok_ex, ex_errs = validate_recipe_schema(existing_recipe, document_page_count=doc_out.page_count)
                if ok_ex:
                    return RecipeSynthesisResult(
                        recipe=existing_recipe,
                        origin="existing_recipe_fallback",
                        reason_codes=[exc.code],
                        validation_errors=[],
                        selected_pages=selected_page_nums,
                        ref_image_count=len(refs),
                    )
                return RecipeSynthesisResult(
                    recipe=None,
                    origin="degraded_docs_only",
                    reason_codes=[exc.code, "INTERNAL_GEOMETRY_UNCONFIRMED"],
                    validation_errors=ex_errs,
                    selected_pages=selected_page_nums,
                    ref_image_count=len(refs),
                )
            return RecipeSynthesisResult(
                recipe=None,
                origin="degraded_docs_only",
                reason_codes=[exc.code, "INTERNAL_GEOMETRY_UNCONFIRMED"],
                validation_errors=[str(exc)],
                selected_pages=selected_page_nums,
                ref_image_count=len(refs),
            )

        if raw_recipe.get("unconfirmed") is True:
            if existing_recipe is not None:
                ok_ex, _ = validate_recipe_schema(existing_recipe, document_page_count=doc_out.page_count)
                if ok_ex:
                    return RecipeSynthesisResult(
                        recipe=existing_recipe,
                        origin="existing_recipe_fallback",
                        reason_codes=[],
                        validation_errors=[],
                        selected_pages=selected_page_nums,
                        ref_image_count=len(refs),
                    )
            return RecipeSynthesisResult(
                recipe=None,
                origin="degraded_docs_only",
                reason_codes=["INTERNAL_GEOMETRY_UNCONFIRMED"],
                validation_errors=[str(raw_recipe.get("reason", "VLM marked geometry unconfirmed"))],
                selected_pages=selected_page_nums,
                ref_image_count=len(refs),
            )

        raw_recipe = _normalize_vlm_recipe(raw_recipe)
        raw_recipe.setdefault("product_id", product_id)
        raw_recipe.setdefault("variant_id", variant_id)
        raw_recipe.setdefault("recipe_schema_version", 2)
        raw_recipe.setdefault("scale_to_meters", 0.001)

        ok, val_errors = validate_recipe_schema(raw_recipe, document_page_count=doc_out.page_count)
        if ok:
            return RecipeSynthesisResult(
                recipe=raw_recipe,
                origin="vlm_synthesized",
                reason_codes=[],
                validation_errors=[],
                selected_pages=selected_page_nums,
                ref_image_count=len(refs),
            )
        if existing_recipe is not None:
            ok_ex, _ = validate_recipe_schema(existing_recipe, document_page_count=doc_out.page_count)
            if ok_ex:
                return RecipeSynthesisResult(
                    recipe=existing_recipe,
                    origin="existing_recipe_fallback",
                    reason_codes=["VLM_RECIPE_SCHEMA_INVALID"],
                    validation_errors=val_errors,
                    selected_pages=selected_page_nums,
                    ref_image_count=len(refs),
                )
        return RecipeSynthesisResult(
            recipe=None,
            origin="degraded_docs_only",
            reason_codes=["VLM_RECIPE_SCHEMA_INVALID", "INTERNAL_GEOMETRY_UNCONFIRMED"],
            validation_errors=val_errors,
            selected_pages=selected_page_nums,
            ref_image_count=len(refs),
        )

    # VLM disabled: use verified existing recipe if available; otherwise degrade honestly to docs_only
    if existing_recipe is not None:
        ok_ex, ex_errs = validate_recipe_schema(existing_recipe, document_page_count=doc_out.page_count)
        if ok_ex:
            return RecipeSynthesisResult(
                recipe=existing_recipe,
                origin="existing_recipe",
                reason_codes=[],
                validation_errors=[],
                selected_pages=selected_page_nums,
                ref_image_count=len(refs),
            )
        return RecipeSynthesisResult(
            recipe=None,
            origin="degraded_docs_only",
            reason_codes=["RECIPE_SCHEMA_INVALID", "INTERNAL_GEOMETRY_UNCONFIRMED"],
            validation_errors=ex_errs,
            selected_pages=selected_page_nums,
            ref_image_count=len(refs),
        )

    return RecipeSynthesisResult(
        recipe=None,
        origin="degraded_docs_only",
        reason_codes=["INTERNAL_GEOMETRY_UNCONFIRMED"],
        validation_errors=[],
        selected_pages=selected_page_nums,
        ref_image_count=len(refs),
    )
