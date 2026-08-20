# Bridge UI and Sync Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Deliver faster bridge updates, correct Codex pet synchronization, persistent 60-second network history, and the approved quota UI.

**Architecture:** The Mac bridge exposes a combined snapshot while retaining compatibility routes. Pure helpers own token formatting and network downsampling so behavior is testable. ESP consumes the snapshot, preserves graph state independently of page construction, and renders the same layout as the Mac mirror.

**Tech Stack:** Swift/AppKit/Network, ESP-IDF 5.2.5, C, LVGL 8.3, cJSON

**Spec:** `docs/superpowers/specs/2026-08-20-bridge-ui-sync-design.md`

## Global Constraints

- Do not add SSE, WebSocket, OTA, touch, or authentication.
- Preserve `/status`, `/net`, and `/music` compatibility.
- Keep the ESP screen background pure black.
- Do not commit or push before user hardware validation.

---

### Task 1: Testable presentation and history helpers

**Files:**
- Modify: `mac-app/Sources/AIClockBridge/NetSpeedMonitor.swift`
- Create: `mac-app/Sources/AIClockBridge/Presentation.swift`
- Modify: `mac-app/Tests/AIClockBridgeTests/NetSpeedMonitorTests.swift`
- Create: `mac-app/Tests/AIClockBridgeTests/PresentationTests.swift`
- Modify: `firmware/tests/host/test_core.c`

**Interfaces:**
- Produces: `compactTokenCount(_:) -> String`
- Produces: `NetSpeedMonitor.historyDownsampled(count:windowSamples:) -> [Sample]`

- [ ] Write failing tests for `864`, `17.6K`, `1.2M`, and a 240-to-120 sample network window.
- [ ] Run `swift test` and `firmware/tests/host/run.sh`; verify the new tests fail for missing behavior.
- [ ] Implement the smallest helpers that satisfy the tests.
- [ ] Re-run both suites and verify they pass.

### Task 2: Snapshot protocol and persistent network data

**Files:**
- Modify: `mac-app/Sources/AIClockBridge/main.swift`
- Modify: `mac-app/Sources/AIClockBridge/NetSpeedMonitor.swift`
- Modify: `mac-app/Tests/AIClockBridgeTests/HTTPServerTests.swift`
- Modify: `firmware/components/otakulink_bridge/src/otakulink_bridge.c`
- Modify: `firmware/components/otakulink_display/src/otakulink_display.c`
- Modify: `firmware/components/otakulink_storage/include/otakulink_state.h`
- Modify: `firmware/components/otakulink_storage/src/otakulink_state.c`

**Interfaces:**
- Produces: `GET /snapshot?mode=<mode>` with agent state and optional net/music objects.
- Consumes: 120-point, 60-second initial network history and incremental sequence updates.

- [ ] Add failing Swift route tests and C host tests for snapshot/history semantics.
- [ ] Verify failures.
- [ ] Implement `/snapshot`, one-second ESP polling, and mode-specific parsing.
- [ ] Preserve graph arrays across page switches and hydrate all 120 points on first entry.
- [ ] Run Swift and host C tests.

### Task 3: Current Codex pet source

**Files:**
- Modify: `mac-app/Sources/AIClockBridge/CodexDesktopPetSource.swift`
- Modify: `mac-app/Tests/AIClockBridgeTests/CodexDesktopPetSourceTests.swift`

**Interfaces:**
- Produces: a selected pet ID from the current Codex preference source, with legacy fallback.
- Preserves: official built-in and official custom pet sprite loading.

- [ ] Add fixtures proving current-source selection wins and missing data does not silently misidentify a non-default pet.
- [ ] Verify tests fail.
- [ ] Implement current preference discovery and dynamic official pet IDs.
- [ ] Verify selected pet extraction against this machine and run Swift tests.

### Task 4: Approved UI on ESP and Mac mirror

**Files:**
- Modify: `firmware/components/otakulink_display/src/otakulink_display.c`
- Modify: `firmware/components/otakulink_core/include/otakulink_core.h`
- Modify: `firmware/components/otakulink_core/src/otakulink_core.c`
- Modify: `mac-app/Sources/AIClockBridge/MirrorPopover.swift`
- Modify: `mac-app/Tests/AIClockBridgeTests/StatusServiceTests.swift`

**Interfaces:**
- Consumes: weekly quota, reset minutes, status, pet frames, and token count.
- Produces: matching 480x272 dual, single-agent, and network layouts.

- [ ] Add failing C tests for compact token formatting and Swift presentation tests.
- [ ] Remove pet captions and `TODAY / WEEK`.
- [ ] Add compact Token count only to single-agent pages.
- [ ] Match the approved pure-black layouts on ESP and Mac.
- [ ] Run all unit tests.

### Task 5: Build and hardware verification

**Files:**
- Modify only if build failures reveal defects in files already listed.

**Interfaces:**
- Produces: release Mac app and ESP32-S3 firmware image.

- [ ] Run `swift test` and `mac-app/build-app.sh`.
- [ ] Run `firmware/tests/host/run.sh`.
- [ ] Build firmware with the configured ESP-IDF 5.2.5 environment.
- [ ] Flash without erasing NVS unless the user explicitly requests erase.
- [ ] Capture boot, Wi-Fi, bridge polling, pet revision, and network snapshot logs.
- [ ] Report unverified visual behavior separately for user inspection.
