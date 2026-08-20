# Bridge UI and Sync Design

## Goal

Improve the Mac bridge-to-ESP update path, synchronize the currently selected official Codex pet, keep one minute of network history across page switches, and align the ESP and Mac mirror layouts.

## Decisions

- Keep the ESP as an HTTP polling client on the trusted LAN.
- Add one `/snapshot` response carrying agent state plus mode-specific net or music metadata. Keep existing endpoints for compatibility.
- Poll `/snapshot` once per second. Fetch music bitmaps and pet frame packages only when their revision changes.
- Show weekly quota only. Remove `TODAY / WEEK`; single-agent pages show the current token count at the bottom with adaptive units.
- Do not render explanatory text below pets.
- Load the current Codex pet from the current ChatGPT/Codex preference source, with the legacy global-state key only as fallback.
- Hydrate the network graph with the most recent 60 seconds, downsampled to 120 points, and preserve it when switching pages.
- Use a pure black background on ESP and the Mac mirror.

## Acceptance

- Agent status changes are visible within about one second under normal LAN conditions.
- The bridge and ESP render the selected official Codex pet rather than silently falling back to `codex`.
- Entering the network page immediately displays up to 60 seconds of history.
- Single-agent pages contain no `TODAY` label and display compact token units such as `864`, `17.6K`, or `1.2M`.
- Mac tests, host firmware tests, Mac release build, and ESP-IDF build pass before flashing.
