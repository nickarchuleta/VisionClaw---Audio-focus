import AVFoundation
import Foundation

/// Gemini Live, audio only, straight from the phone over WebSocket.
///
/// Auth: live-server mints a short-lived ephemeral token (POST /gemini-live/token),
/// so the Gemini API key never lives on the phone.
/// Docs:
/// - https://ai.google.dev/gemini-api/docs/live-api/ephemeral-tokens
/// - https://ai.google.dev/gemini-api/docs/live-api/get-started-websocket
///   (wss://.../v1beta.GenerativeService.BidiGenerateContentConstrained?access_token=...)
/// - Audio: input raw 16-bit PCM 16 kHz little-endian, output 24 kHz
///   (https://ai.google.dev/gemini-api/docs/live-api/capabilities)
@MainActor
final class TravelGuideGeminiLive: NSObject, ObservableObject {
  enum Status: Equatable {
    case idle
    case connecting
    case listening
    case speaking
    case failed(String)
  }

  @Published private(set) var status: Status = .idle
  @Published private(set) var lastReply: String = ""

  var isActive: Bool { status == .connecting || status == .listening || status == .speaking }

  private var socket: URLSessionWebSocketTask?
  private var receiveTask: Task<Void, Never>?
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let playbackFormat = AVAudioFormat(
    commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
  private var converter: AVAudioConverter?
  private var tapInstalled = false
  private var setupDone = false
  private var modelSpeaking = false
  private var pendingFacing: FacingPlace??
  private var lastSentFacingKey: String?
  private var generation = 0

  static let instructions = """
  You are Nick's travel guide. He walks with his phone in his pocket and AirPods in, and asks   what is in front of him. You are told quietly which place he is facing (name, category, address, distance).   Treat that as a good hint, not certainty; if it seems wrong, say what else might be there.   Answer briefly, in two to five spoken sentences. Give concise history, sacred-site context and   visitor etiquette for churches and holy places, and nearby food recommendations when asked.   If you are not sure of a fact, say so instead of inventing it. Do not announce the facing updates.
  """

  // MARK: - Lifecycle

  func start(facing: FacingPlace?) async {
    guard !isActive else { return }
    generation &+= 1
    let gen = generation
    status = .connecting
    lastReply = ""
    setupDone = false
    modelSpeaking = false
    pendingFacing = nil
    lastSentFacingKey = nil

    do {
      let ticket = try await fetchToken()
      guard gen == generation else { return }
      guard let url = URL(string: ticket.websocketUrl) else { throw URLError(.badURL) }
      let task = URLSession.shared.webSocketTask(with: url)
      socket = task
      task.resume()
      startReceiving(task: task)

      var instruction = Self.instructions
      if let facing { instruction += "\n\n" + facing.contextLine }
      lastSentFacingKey = facing?.name
      let setup: [String: Any] = [
        "setup": [
          "model": "models/\(ticket.model)",
          "generationConfig": ["responseModalities": ["AUDIO"]],
          "outputAudioTranscription": [:],
          "systemInstruction": ["parts": [["text": instruction]]],
        ]
      ]
      try await send(setup)
      try startAudio()
    } catch {
      guard gen == generation else { return }
      await stop()
      status = .failed(error.localizedDescription)
    }
  }

  func stop() async {
    generation &+= 1
    receiveTask?.cancel()
    receiveTask = nil
    socket?.cancel(with: .normalClosure, reason: nil)
    socket = nil
    stopAudio()
    setupDone = false
    if status != .idle { status = .idle }
  }

  /// Quietly tells Gemini which place Nick faces now. Deferred while Gemini is speaking
  /// because a clientContent message interrupts current model generation.
  func facingChanged(_ facing: FacingPlace?) {
    guard isActive, setupDone else { return }
    let key = facing?.name
    guard key != lastSentFacingKey else { return }
    if modelSpeaking {
      pendingFacing = .some(facing)
      return
    }
    sendFacing(facing)
  }

  // MARK: - Token

  private struct TokenTicket: Decodable {
    let token: String
    let model: String
    let websocketUrl: String
  }

  private func fetchToken() async throws -> TokenTicket {
    guard let url = URL(string: "\(GeminiConfig.agentBaseURL)/gemini-live/token") else {
      throw URLError(.badURL)
    }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.timeoutInterval = 15
    req.setValue("Bearer \(GeminiConfig.agentToken)", forHTTPHeaderField: "Authorization")
    let (data, response) = try await URLSession.shared.data(for: req)
    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
      let code = (response as? HTTPURLResponse)?.statusCode ?? 0
      throw NSError(domain: "TravelGuide", code: code, userInfo: [
        NSLocalizedDescriptionKey: code == 503
          ? "Server has no Gemini key yet."
          : "Could not get a Gemini Live token (HTTP \(code)). Check the server URL and access code.",
      ])
    }
    return try JSONDecoder().decode(TokenTicket.self, from: data)
  }

  // MARK: - Socket

  private func send(_ object: [String: Any]) async throws {
    guard let socket else { return }
    let data = try JSONSerialization.data(withJSONObject: object)
    try await socket.send(.string(String(decoding: data, as: UTF8.self)))
  }

  private func startReceiving(task: URLSessionWebSocketTask) {
    receiveTask = Task { [weak self] in
      while !Task.isCancelled {
        do {
          let message = try await task.receive()
          let data: Data
          switch message {
          case .data(let d): data = d
          case .string(let s): data = Data(s.utf8)
          @unknown default: continue
          }
          self?.handle(data)
        } catch {
          guard let self, !Task.isCancelled, self.socket === task else { return }
          self.stopAudio()
          self.socket = nil
          self.status = .failed("Gemini Live connection closed.")
          return
        }
      }
    }
  }

  private func handle(_ data: Data) {
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
    if obj["setupComplete"] != nil {
      setupDone = true
      status = .listening
      return
    }
    guard let content = obj["serverContent"] as? [String: Any] else { return }
    if let turn = content["modelTurn"] as? [String: Any],
       let parts = turn["parts"] as? [[String: Any]] {
      for part in parts {
        if let inline = part["inlineData"] as? [String: Any],
           let b64 = inline["data"] as? String,
           let pcm = Data(base64Encoded: b64) {
          modelSpeaking = true
          status = .speaking
          play(pcm)
        }
      }
    }
    if let out = content["outputTranscription"] as? [String: Any],
       let text = out["text"] as? String {
      lastReply += text
    }
    if (content["interrupted"] as? Bool) == true {
      player.stop()
      player.play()
      modelSpeaking = false
    }
    if (content["turnComplete"] as? Bool) == true {
      modelSpeaking = false
      status = .listening
      if let pending = pendingFacing {
        pendingFacing = nil
        if pending?.name != lastSentFacingKey { sendFacing(pending) }
      }
    }
  }

  private func sendFacing(_ facing: FacingPlace?) {
    lastSentFacingKey = facing?.name
    let text = facing?.contextLine ?? "Nick is not facing a known place right now."
    let message: [String: Any] = [
      "clientContent": [
        "turns": [["role": "user", "parts": [["text": "[FACING UPDATE] \(text)"]]]],
        "turnComplete": false,
      ]
    ]
    Task { try? await send(message) }
  }

  // MARK: - Audio

  private func startAudio() throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
    try session.setActive(true)

    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)

    let input = engine.inputNode
    let inFormat = input.outputFormat(forBus: 0)
    let target = AVAudioFormat(
      commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    converter = AVAudioConverter(from: inFormat, to: target)

    input.installTap(onBus: 0, bufferSize: 1_600, format: inFormat) { [weak self] buffer, _ in
      guard let self, let converter = self.converter else { return }
      let ratio = target.sampleRate / inFormat.sampleRate
      let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
      guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
      var fed = false
      var error: NSError?
      converter.convert(to: out, error: &error) { _, outStatus in
        if fed {
          outStatus.pointee = .noDataNow
          return nil
        }
        fed = true
        outStatus.pointee = .haveData
        return buffer
      }
      guard error == nil, out.frameLength > 0, let channel = out.int16ChannelData else { return }
      let pcm = Data(bytes: channel[0], count: Int(out.frameLength) * MemoryLayout<Int16>.size)
      Task { @MainActor [weak self] in self?.sendMic(pcm) }
    }
    tapInstalled = true
    engine.prepare()
    try engine.start()
    player.play()
  }

  private func stopAudio() {
    if tapInstalled {
      engine.inputNode.removeTap(onBus: 0)
      tapInstalled = false
    }
    player.stop()
    engine.stop()
    engine.detach(player)
    converter = nil
  }

  private func sendMic(_ pcm: Data) {
    guard isActive, setupDone else { return }
    let message: [String: Any] = [
      "realtimeInput": [
        "audio": ["data": pcm.base64EncodedString(), "mimeType": "audio/pcm;rate=16000"]
      ]
    ]
    Task { try? await send(message) }
  }

  private func play(_ pcm: Data) {
    let frames = pcm.count / MemoryLayout<Int16>.size
    guard frames > 0,
          let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(frames)),
          let channel = buffer.int16ChannelData else { return }
    buffer.frameLength = AVAudioFrameCount(frames)
    pcm.withUnsafeBytes { raw in
      if let base = raw.baseAddress { memcpy(channel[0], base, frames * MemoryLayout<Int16>.size) }
    }
    if !engine.isRunning { try? engine.start() }
    player.scheduleBuffer(buffer, completionHandler: nil)
    if !player.isPlaying { player.play() }
  }
}
