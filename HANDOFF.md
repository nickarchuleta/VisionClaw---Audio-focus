# Handoff: feat/two-systems

One iPhone app with two separate systems, chosen from the home screen:
- **Travel Guide**: AirPods head tracking, location and a map, with audio-only Gemini Live voice.
- **VisionClaw**: Ray-Ban Meta glasses and GPT-Live. Gemini is available as a fallback.

The only data shared between them is the place the wearer is facing. **The Swift code has never been compiled.**

## Build and run

1. Follow [SETUP.md](SETUP.md).
2. Before building in Xcode, copy `samples/CameraAccess/CameraAccess/Secrets.swift.example` to `samples/CameraAccess/CameraAccess/Secrets.swift`. Do not commit `Secrets.swift`.
3. Use an https URL or a `.local` host for the server URL in the app, not a plain http IP address.
4. The project pins Meta DAT SDK 0.9.0. 1.2.0 is current. The SDK has not been upgraded.

## GPT-Live version

The code uses **`gpt-live-1.2`** (GPT-Live-1.2), set by default in `live-server/server.mjs` and overridable with `GPT_LIVE_MODEL`. This model was referred to as GPT-Live-1.1 in the request; confirm the intended version before changing it.

## Known issues

- **Head-direction double counting** (`samples/CameraAccess/CameraAccess/Spatial/SpatialLookManager.swift`): the app adds AirPods head turn on top of the phone's live compass. Turning the whole body counts twice, and a sideways phone in a pocket throws the direction off. Suggested fix: align the head with the compass once, then follow only the AirPods.
- **No background location**: `samples/CameraAccess/CameraAccess/Info.plist` has no location background mode. The Travel Guide needs it to keep updating location while the phone is in a pocket.

## Later direction (not built)

- GPT-Live as the voice front end, with idle standby.
- Quick lookups handed to Luna; heavier audio and video analysis sent to GPT-6.3 Astra in the background.
- A second model checks answers.
- Exact names and numbers also shown on screen.
