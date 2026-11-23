"""FieldScan Cloud FastAPI HTTP service (Megaplan §6 & §11.3)."""

from __future__ import annotations

import base64
import binascii
from contextlib import asynccontextmanager
import hashlib
import hmac
import json
import logging
from pathlib import Path
import re
import secrets
import sqlite3
import threading
import time
from typing import Any
import uuid

from fastapi import Depends, FastAPI, Header, HTTPException, Request, Response
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse, StreamingResponse

from fieldscan_cloud import get_release_revision
from fieldscan_cloud.config import ApiConfig, load_api_config
from fieldscan_cloud.db import (
    connect_sqlite,
    enqueue_or_get_active_job,
    enroll_device_credential,
    ensure_default_tenant_and_credential,
    find_matching_variants,
    get_authorized_blob,
    get_current_publication,
    lookup_active_credential,
    verify_schema,
)
from fieldscan_cloud.models import (
    AssistantChatRequest,
    AssistantChatResponse,
    AssistantStatusResponse,
    CachedPublicationRef,
    CandidateVariant,
    CapabilitiesStatus,
    DeviceEnrollRequest,
    DeviceEnrollResponse,
    HealthResponse,
    IdentityInfo,
    JobStatusResponse,
    ResolveAcceptedResponse,
    ResolveRequest,
)
from fieldscan_cloud.publication.storage import resolve_object_path
from fieldscan_cloud.twin.synthesizer import VlmClient, VlmSynthesisError, encode_image_bytes_for_vlm

logger = logging.getLogger("fieldscan_cloud.api")
_SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
_RANGE_RE = re.compile(r"^bytes=(\d*)-(\d*)$")
_DEFAULT_ASSISTANT_SYSTEM_PROMPT = (
    "You are FieldScan AI, an industrial field engineering assistant for sensors, wiring, Modbus/RS-485, "
    "and 3D Digital Twin guided repairs. Answer concisely, accurately, and strictly grounded in the provided "
    "context, datasheet citations, and camera frame. Never invent unverified registers or measurements."
)
_FRONTIER_VISUAL_ESCALATION_RE = re.compile(
    r"\b(corrosi\w*|burn\w*|charred|melted|damage\w*|broken|frayed|short\s*circuit|"
    r"solder|pcb\s+fault|diagnos\w*\s+fault|root\s+cause|compare|multi[\-\s]?step|inspect\s+closely|"
    r"read\s+the\s+label|serial\s+number|part\s+number|identify\s+this)\b",
    re.IGNORECASE,
)


class _SessionBudgetTracker:
    """Thread-safe rolling 1-hour token guardrail per device/session key."""

    def __init__(self, window_sec: float = 3600.0) -> None:
        self._lock = threading.Lock()
        self._window_sec = window_sec
        self._buckets: dict[str, tuple[float, int]] = {}

    def check_remaining(self, key: str, budget: int) -> int:
        now = time.monotonic()
        with self._lock:
            ts, used = self._buckets.get(key, (now, 0))
            if (now - ts) >= self._window_sec:
                self._buckets[key] = (now, 0)
                return budget
            return max(0, budget - used)

    def record_usage(self, key: str, tokens: int, budget: int) -> int:
        now = time.monotonic()
        add = max(0, int(tokens))
        with self._lock:
            ts, used = self._buckets.get(key, (now, 0))
            if (now - ts) >= self._window_sec:
                ts, used = now, 0
            new_used = used + add
            self._buckets[key] = (ts, new_used)
            return max(0, budget - new_used)


def _build_visual_summary_stub(reply_text: str, *, image_role: str, has_roi: bool) -> str:
    """Produce a compact <=40-token text stub so clients purge binary images from chat history."""
    cleaned = " ".join((reply_text or "").split())
    words = cleaned.split()[:26]
    snippet = " ".join(words)
    if len(words) >= 26:
        snippet += "..."
    tag = "CONTEXT+ROI" if has_roi else ("ROI" if image_role == "roi" else "CONTEXT")
    return f"[VISUAL_{tag}: {snippet or 'Frame inspected'}]"


def _decode_and_encode_b64_image(raw_b64_in: str, *, media_type: str, max_dim: int) -> tuple[str, str]:
    raw_b64 = raw_b64_in.strip()
    if raw_b64.startswith("data:") and "," in raw_b64:
        raw_b64 = raw_b64.split(",", 1)[1].strip()
    try:
        raw_bytes = base64.b64decode(raw_b64, validate=True)
    except (binascii.Error, ValueError):
        raise ApiAppError(422, "INVALID_IMAGE", "image_b64 is not valid base64")
    try:
        out_fmt = "PNG" if media_type == "image/png" else "JPEG"
        return encode_image_bytes_for_vlm(raw_bytes, max_dim=max_dim, out_format=out_fmt)
    except VlmSynthesisError:
        raise ApiAppError(422, "INVALID_IMAGE", "Invalid or unsupported image attachment")


class ApiAppError(Exception):
    def __init__(
        self,
        status_code: int,
        code: str,
        message: str,
        *,
        headers: dict[str, str] | None = None,
    ) -> None:
        super().__init__(message)
        self.status_code = status_code
        self.code = code
        self.message = message
        self.headers = headers


def _request_id(request: Request) -> str:
    rid = getattr(request.state, "request_id", None)
    if not rid:
        rid = f"req_{uuid.uuid4().hex[:12]}"
        request.state.request_id = rid
    return rid


def _error_response(
    request: Request,
    status_code: int,
    code: str,
    message: str,
    *,
    headers: dict[str, str] | None = None,
) -> JSONResponse:
    resp_headers = {"X-Request-Id": _request_id(request)}
    if headers:
        resp_headers.update(headers)
    return JSONResponse(
        status_code=status_code,
        content={
            "error": {"code": code, "message": message},
            "request_id": _request_id(request),
        },
        headers=resp_headers,
    )


def _format_pub_status(pub_row: sqlite3.Row) -> JobStatusResponse:
    product_id = str(pub_row["product_id"])
    variant_id = str(pub_row["variant_id"])
    return JobStatusResponse(
        job_id=None,
        job_state="completed",
        phase="cached",
        availability=str(pub_row["availability"]),  # type: ignore[arg-type]
        identity=IdentityInfo(product_id=product_id, variant_id=variant_id, resolution="exact"),
        capabilities=CapabilitiesStatus(
            documentation="available" if pub_row["cap_documentation"] else "unavailable",
            interactive_twin="available" if pub_row["cap_interactive_twin"] else "unavailable",
            procedures="available" if pub_row["cap_procedures"] else "unavailable",
        ),
        reason_codes=json.loads(pub_row["reason_codes_json"]),
        candidates=[],
        publication_seq=int(pub_row["publication_seq"]),
        manifest_url=f"/v1/catalog/products/{product_id}/variants/{variant_id}/manifest",
    )


def _etag_matches_if_none_match(if_none_match: str | None, current_etag: str) -> bool:
    """RFC 9110 §13.1.2 weak comparison for If-None-Match (handles Cloudflare/Caddy W/ gzip ETags)."""
    if not if_none_match:
        return False
    norm_cur = current_etag.strip()
    if norm_cur.startswith("W/"):
        norm_cur = norm_cur[2:].strip()
    for part in if_none_match.split(","):
        cand = part.strip()
        if cand == "*":
            return True
        if cand.startswith("W/"):
            cand = cand[2:].strip()
        if cand == norm_cur:
            return True
    return False


def _parse_single_byte_range(range_header: str, total_size: int) -> tuple[int, int]:
    """Parse RFC 9110 single byte range; raise ValueError for invalid or unsatisfiable ranges."""
    m = _RANGE_RE.match(range_header.strip())
    if not m or total_size <= 0:
        raise ValueError("Invalid byte range")
    start_s, end_s = m.group(1), m.group(2)
    if not start_s and not end_s:
        raise ValueError("Empty byte range")
    if not start_s:
        suffix = int(end_s)
        if suffix <= 0:
            raise ValueError("Zero suffix length")
        start = max(0, total_size - suffix)
        end = total_size - 1
    else:
        start = int(start_s)
        end = int(end_s) if end_s else total_size - 1
        if start >= total_size or end < start:
            raise ValueError("Unsatisfiable byte range")
        end = min(end, total_size - 1)
    return start, end


def create_app(
    config: ApiConfig | None = None,
    *,
    assistant_client: VlmClient | None = None,
    assistant_frontier_client: VlmClient | None = None,
) -> FastAPI:
    state: dict[str, Any] = {
        "config": config,
        "assistant_client": assistant_client,
        "assistant_frontier_client": assistant_frontier_client,
        "budget_tracker": _SessionBudgetTracker(),
    }

    def _get_config() -> ApiConfig:
        if state["config"] is None:
            state["config"] = load_api_config()
        return state["config"]

    def _get_assistant_client(cfg: ApiConfig) -> VlmClient | None:
        if state["assistant_client"] is not None:
            return state["assistant_client"]
        if not cfg.assistant_enabled or not cfg.assistant_api_key:
            return None
        client = VlmClient(
            provider=cfg.assistant_provider,
            api_url=cfg.assistant_api_url,
            model=cfg.assistant_model,
            api_key=cfg.assistant_api_key,
            timeout_sec=cfg.assistant_timeout_sec,
        )
        state["assistant_client"] = client
        return client

    def _get_assistant_frontier_client(cfg: ApiConfig) -> VlmClient | None:
        if state["assistant_frontier_client"] is not None:
            return state["assistant_frontier_client"]
        if not cfg.assistant_enabled or not cfg.assistant_api_key or not cfg.assistant_frontier_model:
            return None
        client = VlmClient(
            provider=cfg.assistant_provider,
            api_url=cfg.assistant_api_url,
            model=cfg.assistant_frontier_model,
            api_key=cfg.assistant_api_key,
            timeout_sec=cfg.assistant_timeout_sec,
        )
        state["assistant_frontier_client"] = client
        return client

    def _select_assistant_client_and_tier(
        cfg: ApiConfig,
        req: AssistantChatRequest,
    ) -> tuple[VlmClient, str]:
        fast_client = _get_assistant_client(cfg)
        if not cfg.assistant_enabled or fast_client is None:
            raise ApiAppError(503, "ASSISTANT_DISABLED", "Remote AI assistant is not enabled on this server")
        frontier_client = _get_assistant_frontier_client(cfg)
        if frontier_client is None or req.tier == "fast":
            return fast_client, "fast"
        if req.tier == "frontier":
            return frontier_client, "frontier"
        # Auto cascade: escalate ~15% complex visual/ROI fault diagnostics to Frontier tier
        wants_frontier = bool(req.roi_image_b64) or req.image_role == "roi" or (
            bool(req.image_b64) and bool(_FRONTIER_VISUAL_ESCALATION_RE.search(req.user_text))
        )
        if wants_frontier:
            return frontier_client, "frontier"
        return fast_client, "fast"

    def _open_db() -> sqlite3.Connection:
        cfg = _get_config()
        return connect_sqlite(cfg.db_path, expected_journal_mode=cfg.sqlite_journal_mode)

    @asynccontextmanager
    async def lifespan(_app: FastAPI):
        cfg = _get_config()
        logging.basicConfig(
            level=getattr(logging, cfg.log_level, logging.INFO),
            format="%(asctime)s %(levelname)s %(name)s %(message)s",
        )
        conn = _open_db()
        try:
            schema_ver, mode = verify_schema(conn, expected_journal_mode=cfg.sqlite_journal_mode)
            ensure_default_tenant_and_credential(
                conn,
                tenant_id=cfg.default_tenant_id,
                channel=cfg.channel,
                token_sha256=cfg.api_token_sha256,
            )
            logger.info(
                "API started env=%s channel=%s schema=%s journal=%s",
                cfg.env,
                cfg.channel,
                schema_ver,
                mode,
            )
        finally:
            conn.close()
        yield

    app = FastAPI(title="FieldScan Cloud API", version="0.1.0", lifespan=lifespan)

    @app.middleware("http")
    async def request_guard_middleware(request: Request, call_next):
        rid = f"req_{uuid.uuid4().hex[:12]}"
        request.state.request_id = rid
        cfg = _get_config()
        body_limit = (
            cfg.assistant_max_body_bytes
            if request.url.path in {"/v1/assistant/chat", "/v1/assistant/chat/stream"}
            else cfg.max_body_bytes
        )
        cl = request.headers.get("content-length")
        if cl and cl.isdigit() and int(cl) > body_limit:
            return _error_response(request, 413, "PAYLOAD_TOO_LARGE", "Request body exceeds allowed limit")
        if request.method in {"POST", "PUT", "PATCH"}:
            total_read = 0
            chunks: list[bytes] = []
            async for chunk in request.stream():
                total_read += len(chunk)
                if total_read > body_limit:
                    return _error_response(request, 413, "PAYLOAD_TOO_LARGE", "Request body exceeds allowed limit")
                chunks.append(chunk)
            request._body = b"".join(chunks)
        resp = await call_next(request)
        resp.headers["X-Request-Id"] = rid
        return resp

    @app.exception_handler(ApiAppError)
    async def handle_api_error(request: Request, exc: ApiAppError):
        return _error_response(
            request,
            exc.status_code,
            exc.code,
            exc.message,
            headers=exc.headers,
        )

    @app.exception_handler(RequestValidationError)
    async def handle_validation_error(request: Request, _exc: RequestValidationError):
        return _error_response(request, 422, "VALIDATION_ERROR", "Invalid request payload or parameters")

    @app.exception_handler(HTTPException)
    async def handle_http_exception(request: Request, exc: HTTPException):
        return _error_response(request, exc.status_code, "HTTP_ERROR", str(exc.detail))

    def require_auth(authorization: str | None = Header(default=None)) -> dict[str, Any]:
        if not authorization or not authorization.startswith("Bearer "):
            raise ApiAppError(401, "UNAUTHORIZED", "Missing or malformed Bearer token")
        raw_token = authorization[7:].strip()
        if not raw_token:
            raise ApiAppError(401, "UNAUTHORIZED", "Empty Bearer token")
        digest = hashlib.sha256(raw_token.encode("utf-8")).hexdigest()

        conn = _open_db()
        try:
            row = lookup_active_credential(conn, digest)
            if row is None or not hmac.compare_digest(str(row["token_sha256"]), digest):
                raise ApiAppError(401, "UNAUTHORIZED", "Invalid API credential")
            return {
                "credential_id": str(row["id"]),
                "tenant_id": str(row["tenant_id"]),
                "channel": str(row["channel"]),
                "max_active_jobs": int(row["max_active_jobs"]),
            }
        finally:
            conn.close()

    @app.get("/healthz", response_model=HealthResponse)
    def healthz(request: Request):
        cfg = _get_config()
        try:
            conn = _open_db()
            try:
                schema_ver, mode = verify_schema(conn, expected_journal_mode=cfg.sqlite_journal_mode)
            finally:
                conn.close()
        except Exception:
            return _error_response(request, 503, "SERVICE_UNAVAILABLE", "Catalog database unavailable")
        return HealthResponse(
            status="ok",
            revision=get_release_revision(),
            schema_version=schema_ver,
            journal_mode=mode,
        )

    @app.post("/v1/devices/enroll", response_model=DeviceEnrollResponse)
    def enroll_device(req: DeviceEnrollRequest):
        cfg = _get_config()
        if not cfg.allow_device_auto_enroll:
            raise ApiAppError(403, "AUTO_ENROLL_DISABLED", "Automatic device enrollment is disabled on this server")
        raw_token = secrets.token_hex(32)
        digest = hashlib.sha256(raw_token.encode("utf-8")).hexdigest()
        conn = _open_db()
        try:
            try:
                cred_id = enroll_device_credential(
                    conn,
                    tenant_id=cfg.default_tenant_id,
                    channel=cfg.channel,
                    device_id=req.device_id,
                    token_sha256=digest,
                    max_devices=cfg.max_enrolled_devices,
                    max_active_jobs=cfg.max_active_jobs_per_tenant,
                )
            except PermissionError:
                raise ApiAppError(
                    429,
                    "RATE_LIMITED",
                    "Maximum enrolled devices reached for this pilot environment",
                    headers={"Retry-After": "60"},
                )
        finally:
            conn.close()
        logger.info("Enrolled device credential_id=%s platform=%s", cred_id, req.platform)
        return DeviceEnrollResponse(
            access_token=raw_token,
            tenant_id=cfg.default_tenant_id,
            channel=cfg.channel,
            credential_id=cred_id,
            key_id=cfg.signing_key_id,
        )

    @app.post("/v1/catalog/resolve")
    def resolve_catalog(
        req: ResolveRequest,
        auth: dict[str, Any] = Depends(require_auth),
    ):
        cfg = _get_config()
        tenant_id = auth["tenant_id"]
        channel = auth["channel"]
        conn = _open_db()
        try:
            matches = find_matching_variants(
                conn,
                manufacturer=req.manufacturer,
                model=req.model,
                variant=req.variant,
                hardware_revision=req.hardware_revision,
            )

            # Case 1: Multiple plausible variants in catalog -> needs_identification (§6.2)
            # Exception for live force_refresh onboarding when operator spoke brand+model without variant:
            # if exactly one variant has a full ready 3D twin publication, resolve directly to it instead of dead-ending.
            effective_req_payload = req.model_dump()
            if len(matches) > 1 and req.force_refresh and not req.variant and not req.hardware_revision:
                full_matches = []
                for cand_row in matches:
                    cand_pub = get_current_publication(
                        conn,
                        tenant_id=tenant_id,
                        channel=channel,
                        product_id=str(cand_row["product_id"]),
                        variant_id=str(cand_row["id"]),
                    )
                    if cand_pub is not None and bool(cand_pub["cap_interactive_twin"]):
                        full_matches.append(cand_row)
                if len(full_matches) == 1:
                    matches = full_matches
                    effective_req_payload["variant"] = str(full_matches[0]["id"])
                    if full_matches[0]["hardware_revision"]:
                        effective_req_payload["hardware_revision"] = str(full_matches[0]["hardware_revision"])

            if len(matches) > 1:
                candidates = [
                    CandidateVariant(
                        product_id=str(r["product_id"]),
                        variant_id=str(r["id"]),
                        variant_code=str(r["variant_code"]),
                        hardware_revision=r["hardware_revision"],
                        display_name=str(r["display_name"]),
                        discriminant_hint=str(r["discriminant_hint"] or ""),
                    )
                    for r in matches
                ]
                return JobStatusResponse(
                    job_id=None,
                    job_state="completed",
                    phase="needs_identification",
                    availability="needs_identification",
                    identity=IdentityInfo(
                        product_id=str(matches[0]["product_id"]),
                        variant_id=None,
                        resolution="ambiguous",
                    ),
                    capabilities=CapabilitiesStatus(
                        documentation="unavailable",
                        interactive_twin="unavailable",
                        procedures="unavailable",
                    ),
                    reason_codes=["DOCUMENT_VARIANT_AMBIGUOUS"],
                    candidates=candidates,
                    publication_seq=None,
                )

            cached_pub_ref: CachedPublicationRef | None = None
            # Case 2: Exact single variant match -> return cached publication if available and not force_refresh
            if len(matches) == 1:
                var_row = matches[0]
                pub_row = get_current_publication(
                    conn,
                    tenant_id=tenant_id,
                    channel=channel,
                    product_id=str(var_row["product_id"]),
                    variant_id=str(var_row["id"]),
                )
                if pub_row is not None:
                    if not req.force_refresh:
                        return _format_pub_status(pub_row)
                    cached_pub_ref = CachedPublicationRef(
                        product_id=str(pub_row["product_id"]),
                        variant_id=str(pub_row["variant_id"]),
                        publication_seq=int(pub_row["publication_seq"]),
                        availability=str(pub_row["availability"]),  # type: ignore[arg-type]
                        manifest_url=f"/v1/catalog/products/{pub_row['product_id']}/variants/{pub_row['variant_id']}/manifest",
                    )

            # Case 3: Unknown model or refresh requested -> deduplicated async worker job (202 Accepted)
            purpose = "refresh" if req.force_refresh else "resolve"
            max_jobs = min(cfg.max_active_jobs_per_tenant, auth["max_active_jobs"])
            try:
                job_row, _created = enqueue_or_get_active_job(
                    conn,
                    tenant_id=tenant_id,
                    channel=channel,
                    request_payload=effective_req_payload,
                    purpose=purpose,
                    max_active_jobs=max_jobs,
                )
            except PermissionError:
                raise ApiAppError(
                    429,
                    "RATE_LIMITED",
                    "Too many concurrent catalog jobs for this credential",
                    headers={"Retry-After": "5"},
                )

            accepted = ResolveAcceptedResponse(
                job_id=str(job_row["id"]),
                job_state=str(job_row["state"]),  # type: ignore[arg-type]
                availability=cached_pub_ref.availability if cached_pub_ref else None,
                retry_after_seconds=2,
                cached_publication=cached_pub_ref,
            )
            payload_202: dict[str, Any] = {
                "job_id": accepted.job_id,
                "job_state": accepted.job_state,
                "availability": accepted.availability,
                "retry_after_seconds": accepted.retry_after_seconds,
            }
            if accepted.cached_publication is not None:
                payload_202["cached_publication"] = accepted.cached_publication.model_dump()
            return JSONResponse(status_code=202, content=payload_202)
        finally:
            conn.close()

    @app.get("/v1/jobs/{job_id}", response_model=JobStatusResponse)
    def get_job_status(job_id: str, auth: dict[str, Any] = Depends(require_auth)):
        conn = _open_db()
        try:
            row = conn.execute(
                "SELECT * FROM jobs WHERE id = ? AND tenant_id = ?;",
                (job_id, auth["tenant_id"]),
            ).fetchone()
            if row is None:
                raise ApiAppError(404, "JOB_NOT_FOUND", "Job not found")

            state_str = str(row["state"])
            if state_str in {"queued", "running"}:
                return JobStatusResponse(
                    job_id=str(row["id"]),
                    job_state=state_str,  # type: ignore[arg-type]
                    phase=str(row["phase"]),
                    availability=None,
                    retry_after_seconds=2,
                )

            if state_str == "failed":
                return JobStatusResponse(
                    job_id=str(row["id"]),
                    job_state="failed",
                    phase=str(row["phase"]),
                    availability=None,
                    reason_codes=[str(row["error_code"] or "JOB_FAILED")],
                )

            result = json.loads(row["result_json"] or "{}")
            return JobStatusResponse(
                job_id=str(row["id"]),
                job_state="completed",
                phase=str(row["phase"]),
                availability=result.get("availability"),
                identity=IdentityInfo(**result["identity"]) if result.get("identity") else None,
                capabilities=CapabilitiesStatus(**result["capabilities"]) if result.get("capabilities") else None,
                reason_codes=list(result.get("reason_codes", [])),
                candidates=[CandidateVariant(**c) for c in result.get("candidates", [])],
                publication_seq=result.get("publication_seq"),
                manifest_url=result.get("manifest_url"),
            )
        finally:
            conn.close()

    @app.get("/v1/catalog/products/{product_id}/variants/{variant_id}/manifest")
    def get_manifest(
        product_id: str,
        variant_id: str,
        if_none_match: str | None = Header(default=None),
        auth: dict[str, Any] = Depends(require_auth),
    ):
        # Authorization is already enforced by Depends(require_auth) BEFORE 304 check (§6.1)
        conn = _open_db()
        try:
            pub_row = get_current_publication(
                conn,
                tenant_id=auth["tenant_id"],
                channel=auth["channel"],
                product_id=product_id,
                variant_id=variant_id,
            )
            if pub_row is None:
                raise ApiAppError(404, "PUBLICATION_NOT_FOUND", "No active publication for this product variant")

            etag = str(pub_row["envelope_etag"])
            if _etag_matches_if_none_match(if_none_match, etag):
                return Response(
                    status_code=304,
                    headers={"ETag": etag, "Cache-Control": "private, must-revalidate"},
                )

            envelope_bytes = bytes(pub_row["envelope_bytes"])
            return Response(
                content=envelope_bytes,
                status_code=200,
                media_type="application/json",
                headers={
                    "ETag": etag,
                    "Content-Length": str(len(envelope_bytes)),
                    "Cache-Control": "private, must-revalidate",
                },
            )
        finally:
            conn.close()

    def _serve_blob(
        sha256: str,
        *,
        auth: dict[str, Any],
        range_header: str | None,
        head_only: bool,
    ) -> Response:
        digest = sha256.lower()
        if not _SHA256_RE.match(digest):
            raise ApiAppError(400, "INVALID_SHA256", "Blob identifier must be a 64-character hex SHA-256")

        cfg = _get_config()
        conn = _open_db()
        try:
            obj = get_authorized_blob(conn, tenant_id=auth["tenant_id"], sha256=digest)
        finally:
            conn.close()

        if obj is None:
            raise ApiAppError(404, "BLOB_NOT_FOUND", "Object not found or not authorized for this scope")

        file_path = resolve_object_path(cfg.data_dir, str(obj["storage_relpath"]))
        if not file_path.is_file():
            raise ApiAppError(503, "BLOB_STORAGE_MISSING", "Object temporarily unavailable")

        total_size = file_path.stat().st_size
        media_type = str(obj["media_type"])
        base_headers = {
            "ETag": f'"{digest}"',
            "Accept-Ranges": "bytes" if cfg.enable_range_requests else "none",
            "Cache-Control": "private, immutable",
        }

        if head_only:
            base_headers["Content-Length"] = str(total_size)
            return Response(status_code=200, media_type=media_type, headers=base_headers)

        if range_header and cfg.enable_range_requests:
            try:
                start, end = _parse_single_byte_range(range_header, total_size)
            except ValueError:
                return Response(
                    status_code=416,
                    headers={"Content-Range": f"bytes */{total_size}", **base_headers},
                )
            length = end - start + 1
            with file_path.open("rb") as handle:
                handle.seek(start)
                chunk = handle.read(length)
            return Response(
                content=chunk,
                status_code=206,
                media_type=media_type,
                headers={
                    **base_headers,
                    "Content-Range": f"bytes {start}-{end}/{total_size}",
                    "Content-Length": str(len(chunk)),
                },
            )

        data = file_path.read_bytes()
        return Response(
            content=data,
            status_code=200,
            media_type=media_type,
            headers={**base_headers, "Content-Length": str(len(data))},
        )

    @app.get("/v1/catalog/blobs/{sha256}")
    def get_blob(
        sha256: str,
        range_header: str | None = Header(default=None, alias="Range"),
        auth: dict[str, Any] = Depends(require_auth),
    ):
        return _serve_blob(sha256, auth=auth, range_header=range_header, head_only=False)

    @app.head("/v1/catalog/blobs/{sha256}")
    def head_blob(
        sha256: str,
        auth: dict[str, Any] = Depends(require_auth),
    ):
        return _serve_blob(sha256, auth=auth, range_header=None, head_only=True)

    @app.get("/v1/assistant/status", response_model=AssistantStatusResponse)
    def get_assistant_status(auth: dict[str, Any] = Depends(require_auth)):
        _ = auth
        cfg = _get_config()
        is_ready = bool(cfg.assistant_enabled and (state["assistant_client"] is not None or cfg.assistant_api_key))
        return AssistantStatusResponse(
            enabled=is_ready,
            provider=cfg.assistant_provider if is_ready else None,
            model=cfg.assistant_model if is_ready else None,
            frontier_model=cfg.assistant_frontier_model if is_ready else None,
            vision_supported=True,
            streaming_supported=True,
            native_tools_supported=True,
            prompt_caching_enabled=bool(cfg.assistant_prompt_caching),
            max_image_bytes=cfg.assistant_max_body_bytes,
            session_token_budget=cfg.assistant_session_token_budget,
        )

    def _prepare_assistant_invocation(
        req: AssistantChatRequest,
        auth: dict[str, Any],
    ) -> tuple[ApiConfig, VlmClient, str, str, list[tuple[str, str]], str, list[dict[str, str]], int, bool]:
        cfg = _get_config()
        client, tier_used = _select_assistant_client_and_tier(cfg, req)
        budget_key = f"{auth['tenant_id']}:{req.session_key or auth['credential_id']}"
        tracker: _SessionBudgetTracker = state["budget_tracker"]
        remaining = tracker.check_remaining(budget_key, cfg.assistant_session_token_budget)
        if remaining <= 0:
            raise ApiAppError(
                429,
                "BUDGET_EXCEEDED",
                "Session cloud token budget reached; continuing in offline local mode.",
                headers={"Retry-After": "60"},
            )

        encoded_images: list[tuple[str, str]] = []
        if req.image_b64:
            max_dim = cfg.assistant_roi_image_dim if req.image_role == "roi" else cfg.assistant_max_image_dim
            encoded_images.append(
                _decode_and_encode_b64_image(req.image_b64, media_type=req.image_media_type, max_dim=max_dim)
            )
        if req.roi_image_b64:
            encoded_images.append(
                _decode_and_encode_b64_image(
                    req.roi_image_b64,
                    media_type=req.roi_image_media_type,
                    max_dim=cfg.assistant_roi_image_dim,
                )
            )

        effective_max_tokens = min(req.max_tokens or cfg.assistant_max_tokens, cfg.assistant_max_tokens)
        sys_prompt = (req.system_prompt or "").strip() or _DEFAULT_ASSISTANT_SYSTEM_PROMPT
        history = [{"role": m.role, "content": m.content} for m in req.messages]
        use_cache = bool(cfg.assistant_prompt_caching and req.enable_prompt_caching)
        return cfg, client, tier_used, budget_key, encoded_images, sys_prompt, history, effective_max_tokens, use_cache

    @app.post("/v1/assistant/chat", response_model=AssistantChatResponse)
    def post_assistant_chat(
        req: AssistantChatRequest,
        auth: dict[str, Any] = Depends(require_auth),
    ):
        cfg, client, tier_used, budget_key, encoded_images, sys_prompt, history, effective_max_tokens, use_cache = (
            _prepare_assistant_invocation(req, auth)
        )
        tracker: _SessionBudgetTracker = state["budget_tracker"]

        t0 = time.monotonic()
        try:
            res = client.generate_chat(
                system_prompt=sys_prompt,
                user_prompt=req.user_text,
                history=history,
                encoded_images=encoded_images,
                cached_context=req.cached_context,
                tools=req.tools,
                enable_prompt_caching=use_cache,
                max_tokens=effective_max_tokens,
                temperature=req.temperature,
            )
        except VlmSynthesisError as exc:
            if exc.code == "VLM_RATE_LIMITED":
                raise ApiAppError(
                    429,
                    "UPSTREAM_RATE_LIMITED",
                    "Remote AI provider rate limited; retry shortly",
                    headers={"Retry-After": "5"},
                )
            if exc.code == "VLM_INVALID_IMAGE":
                raise ApiAppError(422, "INVALID_IMAGE", "Invalid or unsupported image attachment")
            logger.warning(
                "Remote assistant upstream failure tenant=%s provider=%s code=%s",
                auth["tenant_id"],
                cfg.assistant_provider,
                exc.code,
            )
            raise ApiAppError(502, "ASSISTANT_UPSTREAM_ERROR", f"Remote AI provider error ({exc.code})")

        elapsed_ms = max(1, int(round((time.monotonic() - t0) * 1000.0)))
        usage = res.get("usage")
        total_tok = int((usage or {}).get("total_tokens") or 0)
        budget_rem = tracker.record_usage(budget_key, total_tok, cfg.assistant_session_token_budget)
        reply_text = str(res.get("reply_text") or "")
        vis_stub = (
            _build_visual_summary_stub(reply_text, image_role=req.image_role, has_roi=bool(req.roi_image_b64))
            if encoded_images
            else None
        )
        return AssistantChatResponse(
            reply_text=reply_text,
            model=str(res["model"]),
            provider=str(res["provider"]),
            tier_used=tier_used,
            tool_calls=list(res.get("tool_calls") or []),
            usage=usage,
            cached_tokens=int(res.get("cached_tokens") or 0),
            cache_creation_tokens=int(res.get("cache_creation_tokens") or 0),
            visual_summary_stub=vis_stub,
            budget_remaining_tokens=budget_rem,
            latency_ms=elapsed_ms,
        )

    @app.post("/v1/assistant/chat/stream")
    def post_assistant_chat_stream(
        req: AssistantChatRequest,
        auth: dict[str, Any] = Depends(require_auth),
    ):
        cfg, client, tier_used, budget_key, encoded_images, sys_prompt, history, effective_max_tokens, use_cache = (
            _prepare_assistant_invocation(req, auth)
        )
        tracker: _SessionBudgetTracker = state["budget_tracker"]
        has_images = bool(encoded_images)

        def _sse(event_name: str, data_obj: dict[str, Any]) -> str:
            return f"event: {event_name}\ndata: {json.dumps(data_obj, separators=(',', ':'))}\n\n"

        def _event_gen():
            t0 = time.monotonic()
            yield _sse("meta", {"tier_used": tier_used, "model": client.model, "provider": client.provider})
            try:
                for ev in client.stream_chat(
                    system_prompt=sys_prompt,
                    user_prompt=req.user_text,
                    history=history,
                    encoded_images=encoded_images,
                    cached_context=req.cached_context,
                    tools=req.tools,
                    enable_prompt_caching=use_cache,
                    max_tokens=effective_max_tokens,
                    temperature=req.temperature,
                ):
                    etype = ev.get("type")
                    if etype == "delta" and ev.get("text"):
                        yield _sse("delta", {"text": str(ev["text"])})
                    elif etype == "tool_call" and ev.get("tool_call"):
                        yield _sse("tool_call", {"tool_call": ev["tool_call"]})
                    elif etype == "done":
                        elapsed_ms = max(1, int(round((time.monotonic() - t0) * 1000.0)))
                        usage = ev.get("usage")
                        total_tok = int((usage or {}).get("total_tokens") or 0)
                        budget_rem = tracker.record_usage(budget_key, total_tok, cfg.assistant_session_token_budget)
                        reply_text = str(ev.get("reply_text") or "")
                        vis_stub = (
                            _build_visual_summary_stub(
                                reply_text,
                                image_role=req.image_role,
                                has_roi=bool(req.roi_image_b64),
                            )
                            if has_images
                            else None
                        )
                        yield _sse(
                            "done",
                            {
                                "reply_text": reply_text,
                                "model": str(ev.get("model") or client.model),
                                "provider": str(ev.get("provider") or client.provider),
                                "tier_used": tier_used,
                                "tool_calls": list(ev.get("tool_calls") or []),
                                "usage": usage,
                                "cached_tokens": int(ev.get("cached_tokens") or 0),
                                "cache_creation_tokens": int(ev.get("cache_creation_tokens") or 0),
                                "visual_summary_stub": vis_stub,
                                "budget_remaining_tokens": budget_rem,
                                "latency_ms": elapsed_ms,
                            },
                        )
            except VlmSynthesisError as exc:
                logger.warning(
                    "Remote assistant stream failure tenant=%s provider=%s code=%s",
                    auth["tenant_id"],
                    cfg.assistant_provider,
                    exc.code,
                )
                yield _sse("error", {"code": exc.code, "message": f"Remote AI provider error ({exc.code})"})

        return StreamingResponse(
            _event_gen(),
            media_type="text/event-stream",
            headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
        )

    return app


app = create_app()
