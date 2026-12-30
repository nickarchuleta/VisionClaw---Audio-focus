# VisionClaw — AirPods Spatial Look (`feat/airpods-spatial-look`)

Adds **AirPods Spatial Look ("Looking as input")** to VisionClaw's LiveKit + Gemini Live architecture so your **iPhone 17 Pro** can stay in your pocket while **AirPods** track where you're looking and **Gen 1 Meta Ray-Bans** stay battery-idle until visual detail is actually needed.

## Architecture

```
iPhone 17 Pro (in pocket)
 ├── CoreLocation (GPS + true compass heading)
 ├── CMHeadphoneMotionManager (AirPods head yaw offset; falls back to device heading)
 ├── MapKit (MKLocalPointsOfInterestRequest, 150m radius)
 │    └── SpatialRaycastMath + CurrentPOILock (30° FOV cone + hysteresis)
 ├── AudioRouteGuard (pins AVAudioSession voice I/O to AirPods when worn;
 │    leaves Meta Ray-Bans camera-only over DAT; falls back to Ray-Ban HFP if AirPods off)
 └── LiveKitSession (client-sdk-swift 2.x)
      ├── Topic `vc.spatial` (reliable data): JSON snapshot (lat/lon, heading, locked current POI, top 3 possible POIs)
      ├── RPC `vc.capture_frame`: agent requests an on-demand still when visual detail is needed
      ├── Topic `vc.spatial.frame` (byte stream, image/jpeg): fresh Meta Ray-Ban DAT photo (or phone fallback)
      └── Video gate: mutes continuous glasses video track while Spatial Look is ON (unless 1fps toggle is ON)
                │
                ▼
VisionClaw LiveKit Agent Worker (`agent/main.py`, Gemini Live)
 ├── `data_received` (`vc.spatial`) -> stores latest `SpatialLookState`
 ├── `get_spatial_look` tool -> returns formatted `[SPATIAL_LOOK]` context on demand
 ├── `capture_rayban_frame` tool -> invokes `vc.capture_frame` RPC on the phone
 └── `register_byte_stream_handler("vc.spatial.frame")` -> decodes JPEG and calls `realtime_llm_session.push_video(...)`
```

## File Map

### New iOS Files (`samples/CameraAccess/`)
- `CameraAccess/Spatial/SpatialRaycastMath.swift` — Pure-Swift bearing/Haversine math, 359°/1° wrap-around delta, FOV cone filter, confidence scoring, and `CurrentPOILock` hysteresis state machine.
- `CameraAccess/Spatial/SpatialLookManager.swift` — `CLLocationManager` + `CMHeadphoneMotionManager` + `MKLocalSearch` manager that emits `SpatialContextSnapshot` updates.
- `CameraAccess/Spatial/AudioRouteGuard.swift` — Observes `AVAudioSession.routeChangeNotification` and pins voice I/O to AirPods when both AirPods and Meta Ray-Bans are connected, preventing iOS Bluetooth HFP fights.
- `CameraAccess/Spatial/SpatialLookPill.swift` — Compact call-screen HUD showing locked landmark, audio route badge, **Snap** button, and **1fps** stream toggle.
- `CameraAccessTests/SpatialLookTests.swift` — Unit tests for bearing math, wrap-around angles, FOV cone edges, distance ranking, and `CurrentPOILock` hysteresis.

### Modified Files
- `CameraAccess/Gemini/GeminiConfig.swift` — Added `GeminiConfig.spatialLookInstructions`.
- `CameraAccess/OpenClaw/LiveKitSession.swift` — Integrated `SpatialLookManager`, `AudioRouteGuard`, `vc.spatial` throttled data publish, `vc.capture_frame` RPC handler, `vc.spatial.frame` JPEG byte stream, and battery-saving glasses video mute/1fps gate.
- `CameraAccess/OpenClaw/LiveKitStreamView.swift` — Renders `SpatialLookPill` overlay when Spatial Look is enabled.
- `CameraAccess/ViewModels/StreamSessionViewModel.swift` — Added `capturePhotoForAssistant()` to grab an on-demand DAT JPEG without opening the photo preview sheet.
- `CameraAccess/Views/StreamSessionView.swift` — Wired `liveKit.onCaptureAssistantFrame` and live Settings sync.
- `CameraAccess/Settings/SettingsManager.swift` & `SettingsView.swift` — Added **AirPods Spatial Look** and **1fps glasses stream** toggles.
- `CameraAccess/Info.plist` — Added `NSLocationWhenInUseUsageDescription` and `NSMotionUsageDescription`.
- `CameraAccess.xcodeproj/project.pbxproj` — Registered all 4 new `Spatial/` Swift files.
- `agent/main.py` — Added `SPATIAL_LOOK_INSTRUCTIONS`, `vc.spatial` data handler, `vc.spatial.frame` byte stream handler, `get_spatial_look`, and `capture_rayban_frame` tools.

## Audio Routing & Camera Gating Behavior

1. **AirPods + Meta Ray-Bans worn together:** `AudioRouteGuard` detects AirPods (port name / `CMHeadphoneMotionManager`) and pins `AVAudioSession` preferred input to AirPods once (never re-selecting an already-active input to avoid iOS's HFP deafness bug). Meta DAT SDK (`com.meta.ar.wearable`) runs strictly for camera frames.
2. **Meta Ray-Bans only (AirPods out):** `AudioRouteGuard` releases the AirPods pin and `LiveKitSession` falls back to the existing Ray-Ban Bluetooth HFP voice path.
3. **Glasses battery conservation:** When **AirPods Spatial Look** is ON and **1fps glasses stream** is OFF, the published glasses video track is muted so zero continuous frames stream to Gemini Live. Tapping **Snap** (or letting Gemini call `capture_rayban_frame`) grabs one full-res JPEG via DAT `capturePhoto(format: .jpeg)` and streams it over `vc.spatial.frame`. Turning **1fps** ON unmutes the glasses track and throttles forwarding to ≤1 fps.

## Build & Sideload on MacBook Air M2 → iPhone 17 Pro

1. Copy or pull this local branch onto your M2 Air:
   ```bash
   cd samples/CameraAccess
   cp CameraAccess/Secrets.swift.example CameraAccess/Secrets.swift
   # Fill in your gateway URL / token in Secrets.swift (or enter it on the access-code screen)
   open CameraAccess.xcodeproj
   ```
2. In Xcode, select the **CameraAccess** target → **Signing & Capabilities** → choose your Apple Developer Team (and set `META_APP_ID` / `CLIENT_TOKEN` if not using Meta AI Developer Mode).
3. On **iPhone 17 Pro**: enable **Developer Mode** (Settings → Privacy & Security → Developer Mode) and enable **Developer Mode** in the **Meta AI** app for your Gen 1 Ray-Bans.
4. Select your iPhone 17 Pro as the run destination and press **Cmd+R** to build and sideload.
5. Run unit tests on simulator or device with **Cmd+U** (`SpatialLookTests` lives in the synchronized `CameraAccessTests` target).
6. **Agent worker note:** Because VisionClaw's `main` uses LiveKit + server-side `agent/main.py`, redeploy `agent/` (e.g. `fly deploy` inside `agent/`) with your Gemini Live credentials so the worker handles `vc.spatial`, `vc.capture_frame`, and `vc.spatial.frame`.

## Caveats to Verify on macOS / Hardware

- **Swift compile check:** Linux box has no `xcodebuild` / iOS SDK, so do a quick **Cmd+B** in Xcode on your M2 Air to verify Swift 5 / LiveKit SDK 2.x package resolution and `CMHeadphoneMotionManager` imports.
- **`agent_ref.realtime_llm_session.push_video`:** Verified against `livekit-agents` 1.x + `livekit-plugins-google`, where `push_video` encodes `rtc.VideoFrame` as JPEG into Gemini Live's `LiveClientRealtimeInput`. Verify with your deployed `livekit-agents` / `livekit-plugins-google` versions on Fly.
- **AirPods yaw reference:** `CMHeadphoneMotionManager` reports relative yaw; if compass alignment drifts after pocketing the phone, `SpatialLookManager.recenterHeadYaw()` resets the reference.
