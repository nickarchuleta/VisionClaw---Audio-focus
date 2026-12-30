# Setup: Travel Guide + VisionClaw (one iPhone app, two systems)

Branch `feat/two-systems`. Bundle id `com.nickarchuleta.visionclaw`.
Box copy / bundle: `/workspace/visionclaw-rayban-live.bundle`.

The app opens on two big buttons:
- **Travel Guide** — AirPods head tracking + location + map. One **Talk** button. Voice is Gemini Live, audio only, straight from the phone.
- **VisionClaw** — Ray-Ban glasses camera + GPT-Live-1.2 (default). Gemini stays in Settings as a fallback.

The only link: Travel Guide publishes "what Nick is facing" (name, category, address, distance). A GPT-Live call includes it at start, and sends updates with `session.thinking.append` (`delegation_id: null`). Opening VisionClaw stops Travel Guide's voice; head tracking keeps running.

## 1. Nick does these himself

1. Meta Wearables Developer Center: identity verification + test account, then Developer Mode in the Meta AI app (needed for glasses only).
2. Xcode: sign in with your Apple ID and pick your Team.
3. Gemini API key (Travel Guide, and the Gemini fallback).
4. OpenAI API key with GPT-Live access — only when you approve spend. $0.05/min audio, $0.07/min with video, $0.02/min standby. The app caps a GPT-Live call at 10 minutes and turns video off when idle.

## 2. Get the code on the Mac

```bash
git clone /path/to/visionclaw-rayban-live.bundle visionclaw
cd visionclaw
git checkout feat/two-systems
```

## 3. Run live-server

```bash
cp live-server/.env.example live-server/.env
# set ACCESS_TOKEN, GEMINI_API_KEY
# set OPENAI_API_KEY only for GPT-Live
# Gemini fallback only: LIVEKIT_URL, LIVEKIT_API_KEY, LIVEKIT_API_SECRET
node live-server/server.mjs
curl http://127.0.0.1:8787/health
```

Travel Guide and GPT-Live do not need LiveKit or `agent/main.py`. Those are only for the Gemini fallback inside VisionClaw (`livekit-server --dev`, then `python3 agent/main.py dev`).

## 4. Build in Xcode

1. Open `samples/CameraAccess/CameraAccess.xcodeproj`.
2. Let packages resolve. Target **CameraAccess** → Signing & Capabilities → your Team.
3. Pick the iPhone 17 Pro → Run.
4. Access-code screen: own/self-hosted gateway, URL `http://<mac-or-box-ip>:8787`, code = `ACCESS_TOKEN`.
5. Tap **Travel Guide**, tap **Talk**.
6. Tap **VisionClaw** for glasses. Default model is GPT-Live.

## Notes

- VisionClaw pins Meta DAT **0.9.0**; **1.2.0** is current. Not upgraded here.
- Glasses path starts the GPT-Live mic/audio route before the glasses camera stream.
- No bundled trip places: the Camino checklist has named places but no coordinates, so none were added.
- Not compiled on the box (no Xcode). First Mac build may need small Swift fixes.
