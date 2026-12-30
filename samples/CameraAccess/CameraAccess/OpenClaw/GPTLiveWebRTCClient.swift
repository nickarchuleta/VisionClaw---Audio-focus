import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
#if canImport(LiveKitWebRTC)
import LiveKitWebRTC
#endif

/// Direct WebRTC client for OpenAI GPT-Live-1.2 (`POST /v1/live/sessions` via local `live-server`).
///
/// Protocol references:
/// - https://developers.openai.com/api/docs/guides/live
/// - https://developers.openai.com/api/docs/guides/voice-webrtc?api=live
/// - https://developers.openai.com/api/docs/guides/live-conversations
/// - https://developers.openai.com/api/docs/models/gpt-live-1.2
///
/// Cost guardrails:
/// - Hard session time cap (default 10 minutes / 600s) sends `session.close` and tears down.
/// - Idle video shutoff detaches the video sender track on `session.paused` or after
///   `idleVideoOffSeconds` without speech/transcripts so $0.07/min video drops to audio/standby.
@MainActor
final class GPTLiveWebRTCClient: NSObject {
  struct Callbacks {
    var onStateChange: (LiveKitSession.State) -> Void = { _ in }
    var onAgentStatusChange: (LiveKitSession.AgentStatus) -> Void = { _ in }
    var onCaption: (String, Bool) -> Void = { _, _ in }
    var onSessionEnded: (String?) -> Void = { _ in }
  }

  var callbacks = Callbacks()

  private(set) var sessionId: String?
  private(set) var usageSeconds: Int = 0
  private(set) var isVideoSharing: Bool = false
  private var userPausedVideo: Bool = false

  private var hardCapTask: Task<Void, Never>?
  private var idleVideoTask: Task<Void, Never>?
  private var closeContinuation: CheckedContinuation<Void, Never>?

  private var maxSessionSeconds: Int = 600
  private var idleVideoOffSeconds: Int = 30
  private var userTranscriptBuffer: String = ""
  private var assistantTranscriptBuffer: String = ""

  // Thread-safe frame sink for DAT glasses CVPixelBuffers arriving off main actor.
  private final class FrameBox: @unchecked Sendable {
    let lock = NSLock()
    var enabled: Bool = false
    var lastFrameTime: CFAbsoluteTime = 0
    #if canImport(LiveKitWebRTC)
    weak var videoSource: LKRTCVideoSource?
    var videoCapturer: LKRTCVideoCapturer?
    #endif
  }
  private let frameBox = FrameBox()

  #if canImport(LiveKitWebRTC)
  private var factory: LKRTCPeerConnectionFactory?
  private var peerConnection: LKRTCPeerConnection?
  private var dataChannel: LKRTCDataChannel?
  private var audioTrack: LKRTCAudioTrack?
  private var videoSource: LKRTCVideoSource?
  private var videoTrack: LKRTCVideoTrack?
  private var videoTransceiver: LKRTCRtpTransceiver?
  private var cameraCapturer: LKRTCCameraVideoCapturer?
  private var iceGatheringContinuation: CheckedContinuation<Void, Never>?
  #endif

  func start(
    serverBaseURL: String,
    bearerToken: String,
    usingGlassesSource: Bool,
    maxSessionSeconds: Int = 600,
    idleVideoOffSeconds: Int = 30,
    facingContext: String? = nil
  ) async throws {
    #if !canImport(LiveKitWebRTC)
    throw NSError(
      domain: "GPTLiveWebRTCClient",
      code: -1,
      userInfo: [NSLocalizedDescriptionKey: "LiveKitWebRTC framework is unavailable in this build."]
    )
    #else
    self.maxSessionSeconds = max(30, maxSessionSeconds)
    self.idleVideoOffSeconds = max(5, min(60, idleVideoOffSeconds))
    self.usageSeconds = 0
    self.sessionId = nil
    self.userPausedVideo = false
    self.userTranscriptBuffer = ""
    self.assistantTranscriptBuffer = ""

    callbacks.onStateChange(.connecting)
    callbacks.onAgentStatusChange(.starting)

    // 1. Configure audio session (speaker for phone mode; HFP/AirPods for glasses).
    let audioSession = AVAudioSession.sharedInstance()
    var options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP]
    if !usingGlassesSource { options.insert(.defaultToSpeaker) }
    try? audioSession.setCategory(.playAndRecord, mode: .voiceChat, options: options)
    try? audioSession.setActive(true)

    // 2. PeerConnectionFactory + PeerConnection
    LKRTCPeerConnectionFactory.initialize()
    let encoderFactory = LKRTCDefaultVideoEncoderFactory()
    let decoderFactory = LKRTCDefaultVideoDecoderFactory()
    let factory = LKRTCPeerConnectionFactory(
      encoderFactory: encoderFactory,
      decoderFactory: decoderFactory
    )
    self.factory = factory

    let rtcConfig = LKRTCConfiguration()
    rtcConfig.sdpSemantics = .unifiedPlan
    rtcConfig.continualGatheringPolicy = .gatherOnce
    let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    guard let pc = factory.peerConnection(with: rtcConfig, constraints: constraints, delegate: self) else {
      throw NSError(
        domain: "GPTLiveWebRTCClient",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Failed to create WebRTC peer connection."]
      )
    }
    self.peerConnection = pc

    // 3. Microphone audio track
    let audioSource = factory.audioSource(with: constraints)
    let localAudio = factory.audioTrack(with: audioSource, trackId: "gptlive-audio0")
    pc.add(localAudio, streamIds: ["gptlive-stream"])
    self.audioTrack = localAudio

    // 4. Send-only video transceiver negotiated BEFORE createOffer() per OpenAI docs:
    // https://developers.openai.com/api/docs/guides/voice-webrtc?api=live#add-video-to-an-existing-app
    let videoInit = LKRTCRtpTransceiverInit()
    videoInit.direction = .sendOnly
    let transceiver = pc.addTransceiver(of: .video, init: videoInit)
    self.videoTransceiver = transceiver

    let vSource = factory.videoSource()
    let vTrack = factory.videoTrack(with: vSource, trackId: "gptlive-video0")
    self.videoSource = vSource
    self.videoTrack = vTrack

    if usingGlassesSource {
      let capturer = LKRTCVideoCapturer(delegate: vSource)
      frameBox.lock.lock()
      frameBox.videoSource = vSource
      frameBox.videoCapturer = capturer
      frameBox.enabled = false
      frameBox.lock.unlock()
    } else {
      let cam = LKRTCCameraVideoCapturer(delegate: vSource)
      self.cameraCapturer = cam
      startBackCamera(capturer: cam)
    }

    // 5. Data channel ("oai-events") created BEFORE createOffer()
    let dcConfig = LKRTCDataChannelConfiguration()
    dcConfig.isOrdered = true
    let dc = pc.dataChannel(forLabel: "oai-events", configuration: dcConfig)
    dc?.delegate = self
    self.dataChannel = dc

    // 6. Create SDP offer + wait for ICE gathering
    let offerConstraints = LKRTCMediaConstraints(
      mandatoryConstraints: [
        "OfferToReceiveAudio": "true",
        "OfferToReceiveVideo": "false",
      ],
      optionalConstraints: nil
    )
    let offer = try await pc.offer(for: offerConstraints)
    try await pc.setLocalDescription(offer)
    await waitForIceGatheringComplete(pc: pc, timeoutSeconds: 2.5)

    guard let localSDP = pc.localDescription?.sdp, !localSDP.isEmpty else {
      throw NSError(
        domain: "GPTLiveWebRTCClient",
        code: 2,
        userInfo: [NSLocalizedDescriptionKey: "Local SDP offer was empty."]
      )
    }

    // 7. Exchange SDP offer via local live-server -> OpenAI POST /v1/live/sessions
    let exchange = try await exchangeSDP(
      serverBaseURL: serverBaseURL,
      bearerToken: bearerToken,
      sdp: localSDP,
      facingContext: facingContext
    )
    self.sessionId = exchange.session.id
    if let serverCap = exchange.limits?.max_session_seconds {
      self.maxSessionSeconds = min(self.maxSessionSeconds, max(30, serverCap))
    }
    if let serverIdle = exchange.limits?.idle_timeout_s {
      self.idleVideoOffSeconds = max(5, min(60, serverIdle))
    }

    // 8. Apply SDP answer
    let answer = LKRTCSessionDescription(type: .answer, sdp: exchange.transport.sdp)
    try await pc.setRemoteDescription(answer)

    callbacks.onStateChange(.connected)
    callbacks.onAgentStatusChange(.listening)
    startHardCapTimer()
    resetIdleVideoTimer()
    #endif
  }

  /// Pushes a decoded Ray-Ban Meta DAT frame into the WebRTC video track when active.
  /// Throttled to ~2 fps to conserve battery and bandwidth while keeping GPT-Live visual context fresh.
  nonisolated func pushVideoFrame(_ pixelBuffer: CVPixelBuffer) {
    #if canImport(LiveKitWebRTC)
    frameBox.lock.lock()
    let enabled = frameBox.enabled
    let now = CFAbsoluteTimeGetCurrent()
    guard enabled, now - frameBox.lastFrameTime >= 0.5,
          let source = frameBox.videoSource,
          let capturer = frameBox.videoCapturer else {
      frameBox.lock.unlock()
      return
    }
    frameBox.lastFrameTime = now
    frameBox.lock.unlock()

    let rtcBuffer = LKRTCCVPixelBuffer(pixelBuffer: pixelBuffer)
    let timeStampNs = Int64(now * 1_000_000_000)
    let frame = LKRTCVideoFrame(buffer: rtcBuffer, rotation: ._0, timeStampNs: timeStampNs)
    source.capturer(capturer, didCapture: frame)
    #endif
  }

  /// The one link from Travel Guide: quietly tells GPT-Live what Nick faces now.
  /// session.thinking.append with delegation_id null (general session context),
  /// content limited to 500 tokens.
  /// https://developers.openai.com/api/docs/guides/live-delegation
  func sendFacingUpdate(_ line: String) {
    let content = String(line.prefix(1500))
    sendEvent([
      "type": "session.thinking.append",
      "event_id": "evt_facing_\(UUID().uuidString.prefix(8))",
      "delegation_id": NSNull(),
      "content": content,
    ])
  }

  func setMicrophoneMuted(_ muted: Bool) {
    #if canImport(LiveKitWebRTC)
    audioTrack?.isEnabled = !muted
    #endif
  }

  func setVideoEnabled(_ enabled: Bool, announceToModel: Bool = true) {
    userPausedVideo = !enabled
    applyVideoAttachment(enabled, announceToModel: announceToModel)
  }

  func stop(reason: String? = nil) async {
    hardCapTask?.cancel()
    hardCapTask = nil
    idleVideoTask?.cancel()
    idleVideoTask = nil

    #if canImport(LiveKitWebRTC)
    // Graceful close per OpenAI Live API docs: send session.close and wait briefly for session.closed.
    if let dc = dataChannel, dc.readyState == .open {
      sendEvent([
        "type": "session.close",
        "event_id": "evt_close_(UUID().uuidString.prefix(8))",
      ])
      await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        self.closeContinuation = cont
        Task { [weak self] in
          try? await Task.sleep(nanoseconds: 2_500_000_000)
          await self?.finishCloseWait()
        }
      }
    }

    frameBox.lock.lock()
    frameBox.enabled = false
    frameBox.videoSource = nil
    frameBox.videoCapturer = nil
    frameBox.lock.unlock()

    cameraCapturer?.stopCapture()
    cameraCapturer = nil
    videoTransceiver?.sender.track = nil
    videoTransceiver = nil
    videoTrack = nil
    videoSource = nil
    audioTrack = nil
    dataChannel?.delegate = nil
    dataChannel?.close()
    dataChannel = nil
    peerConnection?.delegate = nil
    peerConnection?.close()
    peerConnection = nil
    factory = nil
    #endif

    isVideoSharing = false
    sessionId = nil
    callbacks.onAgentStatusChange(.none)
    if let reason {
      callbacks.onStateChange(.failed(reason))
    } else {
      callbacks.onStateChange(.disconnected)
    }
    callbacks.onSessionEnded(reason)
  }

  // MARK: - Private helpers

  private func finishCloseWait() {
    closeContinuation?.resume()
    closeContinuation = nil
  }

  private func applyVideoAttachment(_ attach: Bool, announceToModel: Bool) {
    #if canImport(LiveKitWebRTC)
    guard attach != isVideoSharing else { return }
    if attach {
      videoTransceiver?.sender.track = videoTrack
      frameBox.lock.lock()
      frameBox.enabled = true
      frameBox.lock.unlock()
      isVideoSharing = true
      if announceToModel {
        sendInstructionAppend(
          "Sharing has resumed. Use new frames to describe the current view. Don't announce this change."
        )
      }
    } else {
      videoTransceiver?.sender.track = nil
      frameBox.lock.lock()
      frameBox.enabled = false
      frameBox.lock.unlock()
      isVideoSharing = false
      if announceToModel {
        sendInstructionAppend(
          "The camera is off. Treat earlier images as history. If asked what's visible now, say you have no live view. Don't announce this change."
        )
      }
    }
    #endif
  }

  private func startHardCapTimer() {
    hardCapTask?.cancel()
    let capSeconds = maxSessionSeconds
    hardCapTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(capSeconds) * 1_000_000_000)
      guard !Task.isCancelled, let self else { return }
      NSLog("[GPTLive] Hard session cap (%ds) reached; closing session.", capSeconds)
      await self.stop(reason: "Session ended ((capSeconds / 60)-minute cost cap reached).")
    }
  }

  private func resetIdleVideoTimer() {
    idleVideoTask?.cancel()
    let idleS = idleVideoOffSeconds
    idleVideoTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(idleS) * 1_000_000_000)
      guard !Task.isCancelled, let self else { return }
      if self.isVideoSharing {
        NSLog("[GPTLive] Idle for %ds; turning video off to bound cost.", idleS)
        self.applyVideoAttachment(false, announceToModel: true)
      }
    }
  }

  private func sendInstructionAppend(_ content: String) {
    sendEvent([
      "type": "session.instructions.append",
      "event_id": "evt_instr_(UUID().uuidString.prefix(8))",
      "delegation_id": NSNull(),
      "content": content,
    ])
  }

  private func sendEvent(_ payload: [String: Any]) {
    #if canImport(LiveKitWebRTC)
    guard let dc = dataChannel, dc.readyState == .open,
          let data = try? JSONSerialization.data(withJSONObject: payload) else {
      return
    }
    dc.sendData(LKRTCDataBuffer(data: data, isBinary: false))
    #endif
  }

  private func handleServerEvent(_ data: Data) {
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let type = obj["type"] as? String else {
      return
    }
    switch type {
    case "session.started":
      callbacks.onAgentStatusChange(.listening)
      if !userPausedVideo {
        applyVideoAttachment(true, announceToModel: false)
      }
      resetIdleVideoTimer()

    case "session.resumed":
      callbacks.onAgentStatusChange(.listening)
      if !userPausedVideo {
        applyVideoAttachment(true, announceToModel: true)
      }
      resetIdleVideoTimer()

    case "session.paused":
      // Server entered standby ($0.02/min): drop video track immediately.
      callbacks.onAgentStatusChange(.listening)
      applyVideoAttachment(false, announceToModel: true)

    case "session.input_transcript.delta":
      if let delta = obj["delta"] as? String, !delta.isEmpty {
        assistantTranscriptBuffer = ""
        userTranscriptBuffer += delta
        callbacks.onCaption(userTranscriptBuffer, false)
        if !userPausedVideo && !isVideoSharing {
          applyVideoAttachment(true, announceToModel: true)
        }
        resetIdleVideoTimer()
      }

    case "session.output_transcript.delta":
      if let delta = obj["delta"] as? String, !delta.isEmpty {
        userTranscriptBuffer = ""
        assistantTranscriptBuffer += delta
        callbacks.onAgentStatusChange(.speaking)
        callbacks.onCaption(assistantTranscriptBuffer, true)
        resetIdleVideoTimer()
      }

    case "session.usage.updated":
      if let usage = obj["usage"] as? [String: Any],
         let seconds = usage["seconds"] as? Int {
        usageSeconds = seconds
        if seconds >= maxSessionSeconds {
          Task { [weak self] in
            await self?.stop(reason: "Session ended ((self?.maxSessionSeconds ?? 600)s usage cap reached).")
          }
        }
      }

    case "session.closed":
      finishCloseWait()

    default:
      break
    }
  }

  #if canImport(LiveKitWebRTC)
  private func startBackCamera(capturer: LKRTCCameraVideoCapturer) {
    let devices = LKRTCCameraVideoCapturer.captureDevices()
    guard let back = devices.first(where: { $0.position == .back }) ?? devices.first else { return }
    let formats = LKRTCCameraVideoCapturer.supportedFormats(for: back)
    let target = formats.min { a, b in
      let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
      let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
      return abs(Int(da.width) - 640) < abs(Int(db.width) - 640)
    } ?? formats.first
    if let target {
      capturer.startCapture(with: back, format: target, fps: 15)
    }
  }

  private func waitForIceGatheringComplete(pc: LKRTCPeerConnection, timeoutSeconds: Double) async {
    if pc.iceGatheringState == .complete { return }
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      self.iceGatheringContinuation = cont
      Task { [weak self] in
        try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
        await self?.finishIceWait()
      }
    }
  }

  private func finishIceWait() {
    iceGatheringContinuation?.resume()
    iceGatheringContinuation = nil
  }
  #endif

  private struct SessionExchangeResponse: Decodable {
    struct SessionInfo: Decodable { let id: String }
    struct TransportInfo: Decodable { let type: String; let sdp: String }
    struct LimitsInfo: Decodable {
      let max_session_seconds: Int?
      let idle_timeout_s: Int?
    }
    let session: SessionInfo
    let transport: TransportInfo
    let limits: LimitsInfo?
  }

  private func exchangeSDP(
    serverBaseURL: String,
    bearerToken: String,
    sdp: String,
    facingContext: String?
  ) async throws -> SessionExchangeResponse {
    guard let url = URL(string: "(serverBaseURL)/gpt-live/session") else {
      throw URLError(.badURL)
    }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.timeoutInterval = 25
    req.setValue("Bearer (bearerToken)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    var payload: [String: Any] = ["sdp": sdp]
    if let facingContext, !facingContext.isEmpty { payload["facing"] = String(facingContext.prefix(1500)) }
    req.httpBody = try JSONSerialization.data(withJSONObject: payload)

    let (data, response) = try await URLSession.shared.data(for: req)
    guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
      let detail = OpenClawBridge.errorMessage(from: data) ?? "GPT-Live session failed"
      throw NSError(
        domain: "GPTLiveWebRTCClient",
        code: (response as? HTTPURLResponse)?.statusCode ?? 502,
        userInfo: [NSLocalizedDescriptionKey: detail]
      )
    }
    return try JSONDecoder().decode(SessionExchangeResponse.self, from: data)
  }
}

#if canImport(LiveKitWebRTC)
extension GPTLiveWebRTCClient: LKRTCPeerConnectionDelegate {
  nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange stateChanged: LKRTCSignalingState) {}
  nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {}
  nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
  nonisolated func peerConnectionShouldNegotiate(_ peerConnection: LKRTCPeerConnection) {}
  nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceConnectionState) {
    if newState == .failed || newState == .disconnected {
      Task { @MainActor [weak self] in
        guard let self, self.sessionId != nil else { return }
        await self.stop(reason: "GPT-Live WebRTC connection dropped.")
      }
    }
  }
  nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceGatheringState) {
    if newState == .complete {
      Task { @MainActor [weak self] in self?.finishIceWait() }
    }
  }
  nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {}
  nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}
  nonisolated func peerConnection(_ peerConnection: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {}
}

extension GPTLiveWebRTCClient: LKRTCDataChannelDelegate {
  nonisolated func dataChannelDidChangeState(_ dataChannel: LKRTCDataChannel) {}
  nonisolated func dataChannel(_ dataChannel: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) {
    guard !buffer.isBinary else { return }
    let payload = buffer.data
    Task { @MainActor [weak self] in
      self?.handleServerEvent(payload)
    }
  }
}
#endif
