# FieldScan System Architecture

FieldScan is a dual-tier **Offline-First Edge + Opt-In Cryptographic Cloud** platform for industrial sensor inspection, 3D Digital Twin interaction, hands-free multimodal voice guidance, and read-only Modbus SCADA diagnostics.

This document contains **6 architectural diagrams** covering the end-to-end topology, Python acyclic module dependency graph, hands-free voice & copilot action pipeline, read-only Modbus safety gate, session lifecycle state machine, and Ed25519 Cloud CAD v2 PBR synthesis pipeline.

---

## 1. End-to-End Architecture Overview

```mermaid
flowchart TB
    subgraph FIELD["Physical Field Layer"]
        SENS["Industrial Sensor<br/>(TZONE TZ THT-02 · SW1 DIP-8 · RS-485)"]
        GW["PUSR USR-DR164 Direct AP (:502)<br/>or FT2232HL USB-RS485"]
        CAM["iPad Air M4 Back Camera (30 FPS)<br/>or UVC 1080p Bench Camera"]
        SENS <-->|"RS-485 A+/B- (9600 8N1)"| GW
    end

    subgraph EDGE["Edge Runtime (100% Offline Airplane Mode · Zero External CDNs)"]
        direction TB
        HMI["UX v4 Responsive HMI (static/)<br/>60 FPS Three.js Digital Twin · Spatial CV HUD<br/>Pinch/Zoom PDF Lightbox · 8-State DIP Bar"]
        SRV["Local Loopback Engine (127.0.0.1:8088)<br/>Swift NWListener (iPad M4) / FastAPI (Workstation)"]
        VIS["Optical Vision Pipeline<br/>1.96 ms O(1) Integral-Image Detector (M4)<br/>YCrCb+HSV Skin/Tool Masking"]
        COP["Unified Copilot Action Registry (32 Actions)<br/>Deterministic Router + Local LLM [[ACTION:...]] Tool Calling<br/>en-US PTT + .voiceChat Hardware AEC Barge-In"]
        MOD["Read-Only Modbus Engine (FC03 Only)<br/>NWConnection MBAP TCP (:502) / CRC-16 RTU<br/>Bus-Target Isolation · 6-Tier Link Diagnostics"]
        SES["Authoritative Session Engine (SQLite)<br/>IA-04 Grounding Filter · Manifest Pinning<br/>PDF / JSON / DXF / STL / ZIP Dossier Export"]
        PKG["Verified Local Package Store<br/>Ed25519 Curve25519 + SHA-256 Verification<br/>206 Byte-Range GLB & PDF Serving"]

        HMI <-->|"REST + MJPEG + Action Ack"| SRV
        SRV --> VIS & COP & MOD & SES & PKG
    end

    subgraph CLOUD["Opt-In FieldScan Cloud (cloud/fieldscan_cloud/)"]
        direction TB
        API["FastAPI Control Plane (:8080)<br/>Device Enrollment · /v1/catalog/resolve<br/>/v1/jobs/{id} · CAS Blobs · /v1/assistant/chat"]
        WRK["Async Build Worker (5-Stage CAD v2 PBR Pipeline)<br/>1. PDF Rasterizer (150 DPI PNG) + OCR<br/>2. Context.dev Multi-Angle Harvester (Ephemeral)<br/>3. VLM Synthesizer (Bedrock Mantle/Converse)<br/>4. Universal CAD v2 PBR GLB Generator<br/>5. glTF Validator + 3-View CPU Render Review"]
        SIGN["Ed25519 Publisher (pilot-1)<br/>Immutable CAS + Signed Release Manifests"]

        API <--> WRK --> SIGN --> API
    end

    CAM -->|"AVFoundation / UVC"| VIS
    GW <-->|"Read-Only FC03 (:502)"| MOD
    PKG -. "Opt-In HTTPS (sync_enabled=true)" .-> API
```

---

## 2. Python Edge Acyclic Module Dependency Graph (DAG)

`scripts/audit_no_regressions.py` parses the AST of all **19 modules** in `src/fieldscan/` on every CI run and enforces zero circular imports. Leaf modules (`manual_navigator`, `twin_controller`, `copilot_registry`, `scene_and_chat_router`, `profiles_and_manual`, `catalog_store`, `catalog_client`) are strictly forbidden from importing top-level orchestrators (`server`, `lfm_engine`).

```mermaid
flowchart LR
    SRV["server.py<br/>(FastAPI Orchestrator)"]

    subgraph DOMAIN["Domain & Orchestration Layer"]
        COP["copilot_registry.py"]
        SCR["scene_and_chat_router.py"]
        MAN["manual_navigator.py"]
        SES["session_engine.py"]
        REP["live_repair.py"]
        CCL["catalog_client.py"]
        MTCP["modbus_tcp.py"]
    end

    subgraph LEAF["Pure Leaf Modules (Zero Internal Imports)"]
        TWIN["twin_controller.py"]
        PROF["profiles_and_manual.py"]
        CSTR["catalog_store.py"]
        OFF["offline_guard.py"]
        MRTU["modbus_rtu.py"]
        CAD["cad_exporter.py"]
        VIS["vision_scanner.py"]
        LFM["lfm_engine.py"]
        PDF["pdf_ingest.py"]
        CAL["calibration_planned.py"]
        UVC["mac_uvc_worker.py"]
    end

    SRV --> COP & MAN & SES & REP & CCL & CSTR & PROF & CAD & VIS & LFM & PDF & CAL & MRTU & OFF
    COP --> MAN & TWIN
    SCR --> MAN
    MAN --> CSTR & PROF
    SES --> CSTR & PROF
    REP --> CAD & MRTU
    CCL --> CSTR & OFF
    MTCP --> MRTU
```

### Edge 1:1 Python ↔ Swift Parity Matrix

| Subsystem | Python Workstation (`src/fieldscan/`) | Native iPad Air M4 (`ios/FieldScanM4/`) | Responsibility |
|---|---|---|---|
| **HTTP / Voice Loopback** | `server.py` (FastAPI) | `StandaloneFieldScanServer.swift` (`NWListener`) | Loopback REST API (`127.0.0.1:8088`), MJPEG stream, PTT, Hands-Free `.voiceChat` Barge-In |
| **Multimodal LLM & Routing** | `lfm_engine.py`, `scene_and_chat_router.py` | `FieldScanConversationEngine.swift`, `LlamaServerBridge.swift` | On-device VLM (`Qwen3-VL-4B` / `LFM3` / Apple FoundationModels), `scene_vision`, tool-prompt injection |
| **Copilot Action Registry** | `copilot_registry.py` | `FieldScanCopilotRegistry.swift` | 32 bounded actions (`show`/`explain`/`propose`/`apply`), LLM `[[ACTION:...]]` parsing & validation |
| **3D Digital Twin Control** | `twin_controller.py` | `FieldScanTwinController.swift` | 6 canonical zones, DIP-8 binary weight solver (`128..1`), explode/rotate/X-Ray actions |
| **Datasheet Navigator** | `manual_navigator.py`, `pdf_ingest.py` | `FieldScanManualNavigator.swift` | SHA-256 verified manual lookup, section banners & fullscreen lightbox routing |
| **Optical Vision** | `vision_scanner.py`, `mac_uvc_worker.py` | `FieldScanVisionDetector.swift`, `NativeCameraBridge.swift` | 30 FPS capture, carpet-proof integral-image probe lock (`< 2 ms` on M4), skin/tool masking |
| **Read-Only Modbus** | `modbus_tcp.py`, `modbus_rtu.py` | `ModbusTCPClient.swift` | Bounded MBAP TCP (`:502`), FT2232HL RTU CRC-16, `0x7FFF` fault sentinel, 6-tier link diagnostics |
| **Session & Compliance** | `session_engine.py`, `cad_exporter.py`, `live_repair.py` | `FieldScanSessionEngine.swift` | SQLite session state machine, `IA-04` grounding filter, PDF/JSON/DXF/STL dossier exports |
| **Cryptographic Store** | `catalog_store.py`, `catalog_client.py`, `offline_guard.py` | `FieldScanPackageStore.swift`, `FieldScanCatalogClient.swift` | Ed25519 + SHA-256 verification, anti-rollback, clean-slate workspace reset, Cloud polling |

---

## 3. Unified Copilot Action Pipeline & Hands-Free Barge-In

Every operator input channel — **LIVE Hands-Free Voice** (`.voiceChat` hardware AEC), **Push-to-Talk**, **Text Chat**, and **Touch UI** — flows through the same bounded 32-action contract with monotonic `scene_generation` fencing and verified UI execution receipts:

```mermaid
sequenceDiagram
    autonumber
    actor Tech as Technician
    participant Audio as Audio Engine (.voiceChat AEC)
    participant Router as Unified Copilot (32 Actions)
    participant LLM as On-Device VLM / FoundationModels
    participant HMI as UX v4 HMI (Three.js + PDF)

    Tech->>Audio: Speaks mid-sentence (LIVE Barge-In or PTT)
    Audio->>Audio: stopTtsImmediatelyOnMain() + flush endAudio()
    Audio->>Router: Transcript + turn_context (scene_generation, manifest_sha256)
    alt Deterministic Fast Path (DIP-8, PDF Page, Reset, PUSR)
        Router-->>HMI: Bounded action_plan + twin_action (< 10 ms)
    else Open-Ended Request
        Router->>LLM: Prompt + Live 32-Action Manifest + Camera Frame
        LLM-->>Router: Reply + validated [[ACTION:id|{json}]] directives
        Router-->>HMI: Filtered response (IA-04 Grounding) + action_plan
    end
    HMI->>HMI: Verify scene_generation + run COPILOT_ACTION_HANDLERS sequentially
    HMI->>Router: POST /api/copilot/action_ack (visual completion verified)
    Router->>Audio: Release en-US TTS playback
```

---

## 4. Read-Only Pilot Modbus Safety & 6-Tier Diagnostics

FieldScan enforces a strict **zero-write pilot boundary** across both direct Wi-Fi AP (`PUSR USR-DR164`) and USB-RS485 (`FT2232HL`) paths while keeping visual 3D DIP-8 previews completely isolated from the authorized bus target:

```mermaid
flowchart LR
    subgraph PHYS["Field Bus & Gateways"]
        PUSR["PUSR USR-DR164 Direct AP<br/>10.10.100.254:502 (MBAP TCP)"]
        FTDI["FT2232HL Isolated USB-RS485<br/>9600 8N1 (Modbus-RTU)"]
    end

    subgraph GATE["Fail-Closed Pilot Safety Gate"]
        FC["Function Code Allowlist<br/>ONLY 0x03 (Read Holding Registers)<br/>Blocks 0x05 / 0x06 / 0x0F / 0x10"]
        ISO["Bus-Target Isolation<br/>simulatedVisualDipAddress != targetSlaveId"]
        PARSE["Bounded Frame Validator<br/>4096 B MBAP Buffer · TxID/UnitID Match<br/>CRC-16 (0xA001) · Rejects :5502 Raw RTU"]
    end

    subgraph DIAG["Telemetry & 6-Tier Diagnostics"]
        DEC["Signed 0.1 C / 0.1 %RH Decoder<br/>0x7FFF Open-Probe Fault Sentinel"]
        STATE["Two-Layer Link State<br/>Amber (Gateway Reachable) -> Green (Sensor Validated)<br/>uPlot Charts with spanGaps: false"]
    end

    PUSR & FTDI --> FC --> ISO --> PARSE --> DEC --> STATE
```

---

## 5. Session Lifecycle & DIP-8 Guidance State Machines

```mermaid
stateDiagram-v2
    [*] --> EmptyWorkspace: Clean-Slate Reset (PUSR Preserved)
    EmptyWorkspace --> CloudOnboarding: Photo + Voice / Model Query
    CloudOnboarding --> Identify: Ed25519 Verified Package Hot-Loaded
    [*] --> Identify: Bundled Profile Loaded Offline
    Identify --> AsFound: Capture As-Found Evidence
    AsFound --> Inspect: 3D Twin + DIP-8 Guided Inspection
    Inspect --> VerifyModbus: Read-Only FC03 Bus Telemetry Check
    VerifyModbus --> Review: Technician Confirms Physical Change (DAT-03)
    Review --> Close: Export PDF / JSON / DXF / STL Dossier
    Close --> [*]
```

### 8-State Physical DIP-8 Guidance Tracker
When guiding an operator through physical `SW1 DIP-8` reconfiguration (`#dipGuidanceBar`), the HMI enforces an 8-state progression (`preparing` -> `target_locked` -> `opening_housing` -> `dip_visible` -> `verifying_pins` -> `occluded_hold` -> `awaiting_confirm` -> `complete`) with occlusion debouncing, non-live camera rejection, and zero automatic bus-target mutation.

---

## 6. FieldScan Cloud 5-Stage Multimodal CAD v2 PBR Pipeline & Ed25519 Trust

When an operator encounters an unknown sensor in the field and opts in to Cloud onboarding, FieldScan runs a 5-stage synthesis pipeline and verifies the resulting package fail-closed on the Edge before hot-loading:

```mermaid
sequenceDiagram
    autonumber
    actor Tech as Field Technician (iPad M4)
    participant Edge as iPad Edge Server (127.0.0.1:8088)
    participant API as FieldScan Cloud API (:8080)
    participant Worker as Cloud CAD v2 Worker
    participant Ext as Context.dev + Amazon Bedrock VLM

    Tech->>Edge: Capture sensor photo + speak manufacturer & model
    Edge->>API: POST /v1/catalog/resolve (force_refresh: true)
    API-->>Edge: 202 Accepted { job_id, phase: "matching_catalog" }
    loop Poll every 650 ms (live TTS narration)
        Edge->>API: GET /v1/jobs/{job_id}
        Worker->>Ext: Stage 1-2: OEM PDF raster (150 DPI) + ephemeral multi-angle refs
        Worker->>Ext: Stage 3: Bedrock Mantle/Converse VLM -> CAD v2 JSON recipe
        Worker->>Worker: Stage 4-5: PBR GLB build + glTF validator + 3-view review
        Worker->>API: Sign manifest (Ed25519 pilot-1) & publish CAS blobs
        API-->>Edge: matching_catalog -> searching_oem_docs -> extracting_manual_pdf -> building_3d_twin -> signing_package -> published
    end
    Edge->>API: Download signed manifest + SHA-256 verified artifacts
    Edge->>Edge: Verify Curve25519 signature, anti-rollback & hot-load GLB + PDF
    Edge-->>Tech: Active 100% offline on iPad (PUSR gateway untouched)
```

### Key Cloud Design Invariants
- **8 Universal CAD v2 Primitives:** `lathe_profile`, `extruded_polygon`, `slotted_cylinder`, `hex_prism`, `rounded_box`, `tube_path`, `pattern`, and `composite_part` compiled with glTF 2.0 `PBRMaterial`, embedded Pillow `procedural_label` textures, and pure-NumPy crease-angle normals.
- **Fail-Closed Edge Verification:** Every package passes detached `Ed25519` (`pilot-1`) signature verification, strict duplicate-JSON-key rejection, `SHA-256` digest verification across all CAS blobs, sequence anti-rollback checks, and external-URI rejection inside `.glb` files.
- **Deterministic Anti-Regression for Verified Fixtures:** Verified OEM recipes bypass nondeterministic VLM degradation during `force_refresh: true`, while newly discovered sensors invoke the full Bedrock Mantle/Converse multimodal synthesis pipeline with automatic image-cap contact-sheet tiling (`_pack_images_to_limit`).
- **Zero-Leak Storage:** Ephemeral reference images are deleted immediately after Stage 5; only OEM datasheet artifacts, generated `.glb` geometry, and signed JSON manifests are persisted in content-addressed storage (`CAS`).
