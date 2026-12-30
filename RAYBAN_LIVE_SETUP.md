# VisionClaw — Ray-Ban Meta Live Setup (Gemini 3.8 Live + GPT-Live-1.2)

Branch: `feat/rayban-live` (branched off `feat/airpods-spatial-look`)
Bundle ID: `com.nickarchuleta.visionclaw`

---

## 1. What You Must Do Yourself First

1. **Meta Wearables Developer Center (required since Dec 9, 2026):**
   - Complete identity verification and create a test account in the Meta Wearables Developer Center.
   - In the **Meta AI** app on your iPhone 17 Pro, enable **Developer Mode** on your Gen 1 Ray-Ban Meta Wayfarers.
2. **Apple Signing (Xcode on your Mac):**
   - Sign in with your Apple ID / Developer team in Xcode (**Signing & Capabilities** -> select your Team for `CameraAccess`).
   - Connect your iPhone 17 Pro via USB and enable **Developer Mode** on iOS if prompted.
3. **API Keys (no spend until you add them):**
   - **Phase 1 (Gemini 3.8 Live):** Get a `GOOGLE_API_KEY` from Google AI Studio.
   - **Phase 2 (GPT-Live-1.2 — only when you approve spend):** Get an `OPENAI_API_KEY` with GPT-Live access. Pricing: **$0.05/min audio**, **$0.07/min with video**, **$0.02/min standby**. Built-in guardrails: **10-minute hard cap** + **30s idle video shutoff**.

---

## 2. Copy Repo to Your Mac (from the git bundle)

```bash
git clone /path/to/visionclaw-rayban-live.bundle visionclaw-rayban-live
cd visionclaw-rayban-live
git checkout feat/rayban-live
```

---

## 3. Run the Local Server Stack (Box or Mac)

No Anthropic key or cloud gateway needed.

### Step A — Start LiveKit (Phase 1: Gemini 3.8 Live)
- **Option 1 (Self-hosted dev mode):**
  ```bash
  livekit-server --dev --bind 0.0.0.0
  ```
  Uses `LIVEKIT_URL=ws://<tailscale-or-lan-ip>:7880`, `LIVEKIT_API_KEY=devkey`, `LIVEKIT_API_SECRET=secret`.
- **Option 2 (LiveKit Cloud free tier):**
  Use your `wss://...livekit.cloud` URL, API key, and API secret.

### Step B — Start `live-server/` (Node 22+, zero npm install)
```bash
cp live-server/.env.example live-server/.env
# Edit live-server/.env:
#   ACCESS_TOKEN=<random-secret-you-pick>
#   LIVEKIT_URL=ws://<your-ip>:7880
#   LIVEKIT_API_KEY=devkey
#   LIVEKIT_API_SECRET=secret
#   # Optional Phase 2 only:
#   # OPENAI_API_KEY=sk-...
node live-server/server.mjs
```
Smoke check: `curl http://127.0.0.1:8787/health`

### Step C — Start the Gemini 3.8 Live Agent Worker (Phase 1)
```bash
cd agent
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
export LIVEKIT_URL=ws://127.0.0.1:7880
export LIVEKIT_API_KEY=devkey
export LIVEKIT_API_SECRET=secret
export GOOGLE_API_KEY=<your-gemini-key>
# Optional (defaults to gemini-3.8-live; gateway is optional):
export GEMINI_MODEL=gemini-3.8-live
export GATEWAY_URL=http://127.0.0.1:8787
export GATEWAY_SERVICE_TOKEN=<same-as-ACCESS_TOKEN>
python3 main.py dev
```

---

## 4. Build & Sideload in Xcode (iPhone 17 Pro)

1. Create the required secrets file: `cp samples/CameraAccess/CameraAccess/Secrets.swift.example samples/CameraAccess/CameraAccess/Secrets.swift` (leave placeholders; the server holds the keys). Then open `samples/CameraAccess/CameraAccess.xcodeproj` in Xcode on your Mac.
2. Wait for Swift Packages (`meta-wearables-dat-ios`, `client-sdk-swift`, `webrtc-xcframework`) to finish resolving.
3. Select the `CameraAccess` target -> **Signing & Capabilities** -> pick your **Team** (Bundle ID is already `com.nickarchuleta.visionclaw`).
4. Pick your **iPhone 17 Pro** as the run destination and hit **Run (Cmd+R)**.
5. On the Access Code screen:
   - Open **Have an access code or your own gateway?**, then **Using your own gateway?**.
   - Enter **Gateway URL**: `http://<your-mac>.local:8787` on the same Wi-Fi. Over Tailscale use an `https://` URL from Tailscale Serve, because plain http to a Tailscale IP may be blocked by iOS.
   - Enter **Access Code**: your `ACCESS_TOKEN` from `live-server/.env`.
6. In **Settings**:
   - **Camera**: pick **Glasses** (or test with **iPhone Camera** first).
   - **Intelligence**: defaults to **Gemini** (Gemini 3.8 Live).
7. Prove the glasses camera + voice link on **Gemini** first.
8. When ready to test **GPT-Live-1.2**:
   - Add `OPENAI_API_KEY` to `live-server/.env` and restart `node live-server/server.mjs`.
   - In iOS **Settings** -> **Intelligence**, switch to **GPT-Live** and start a call.

---

## 5. Docs Referenced

- OpenAI GPT-Live overview: https://developers.openai.com/api/docs/guides/live
- OpenAI GPT-Live WebRTC + Video: https://developers.openai.com/api/docs/guides/voice-webrtc?api=live
- OpenAI GPT-Live Sessions, Standby & Graceful Close: https://developers.openai.com/api/docs/guides/live-conversations
- OpenAI GPT-Live-1.2 Model & Pricing: https://developers.openai.com/api/docs/models/gpt-live-1.2
- Google Gemini 3.8 Live: https://ai.google.dev/gemini-api/docs/models/gemini-3.8-live
