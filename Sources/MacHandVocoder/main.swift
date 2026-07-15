import AppKit
import AVFoundation
import AudioToolbox
import CoreImage
import QuartzCore
import Vision

private let minimumPointConfidence: VNConfidence = 0.30
private let mirrorCameraFeed = true
private let cameraFrameLimit: CFTimeInterval = 1.0 / 30.0

private func clamp<T: Comparable>(_ value: T, _ lower: T, _ upper: T) -> T {
    min(max(value, lower), upper)
}

private func poseDistance(_ first: CGPoint, _ second: CGPoint) -> CGFloat {
    hypot(first.x - second.x, first.y - second.y)
}

private func aspectFitRect(contentSize: CGSize, in bounds: CGRect) -> CGRect {
    guard contentSize.width > 0, contentSize.height > 0, bounds.width > 0, bounds.height > 0 else {
        return bounds
    }

    let scale = min(bounds.width / contentSize.width, bounds.height / contentSize.height)
    let width = contentSize.width * scale
    let height = contentSize.height * scale
    return CGRect(
        x: bounds.midX - width / 2,
        y: bounds.midY - height / 2,
        width: width,
        height: height
    )
}

private func displayPoint(_ point: CGPoint) -> CGPoint {
    mirrorCameraFeed ? CGPoint(x: 1 - point.x, y: point.y) : point
}

private enum FingerName: String, CaseIterable {
    case index
    case middle
    case ring
    case little

    var tipJoint: VNHumanHandPoseObservation.JointName {
        switch self {
        case .index: return .indexTip
        case .middle: return .middleTip
        case .ring: return .ringTip
        case .little: return .littleTip
        }
    }

    var pipJoint: VNHumanHandPoseObservation.JointName {
        switch self {
        case .index: return .indexPIP
        case .middle: return .middlePIP
        case .ring: return .ringPIP
        case .little: return .littlePIP
        }
    }
}

private enum FingerBendState {
    case folded
    case neutral
    case extended
}

private struct FingerStateSnapshot {
    let states: [FingerName: FingerBendState]

    var foldedCount: Int {
        states.values.filter { $0 == .folded }.count
    }

    var extendedCount: Int {
        states.values.filter { $0 == .extended }.count
    }

    var openness: CGFloat {
        CGFloat(extendedCount) / CGFloat(FingerName.allCases.count)
    }

    var isOpen: Bool {
        extendedCount >= 3
    }

    var isClosed: Bool {
        foldedCount >= 3
    }
}

private struct HandPose {
    let points: [VNHumanHandPoseObservation.JointName: CGPoint]

    func point(_ joint: VNHumanHandPoseObservation.JointName) -> CGPoint? {
        points[joint]
    }

    var center: CGPoint? {
        let palmJoints: [VNHumanHandPoseObservation.JointName] = [
            .wrist, .indexMCP, .middleMCP, .ringMCP, .littleMCP
        ]
        let available = palmJoints.compactMap { point($0) }
        guard !available.isEmpty else {
            return nil
        }

        let total = available.reduce(CGPoint.zero) { current, next in
            CGPoint(x: current.x + next.x, y: current.y + next.y)
        }
        return CGPoint(x: total.x / CGFloat(available.count), y: total.y / CGFloat(available.count))
    }

    var palmWidth: CGFloat {
        guard let index = point(.indexMCP), let little = point(.littleMCP) else {
            return 0.12
        }
        return max(poseDistance(index, little), 0.001)
    }

    var fingerSpread: CGFloat {
        let tips = FingerName.allCases.compactMap { point($0.tipJoint) }
        guard tips.count >= 2 else {
            return 0
        }

        var widest: CGFloat = 0
        for first in tips {
            for second in tips {
                widest = max(widest, poseDistance(first, second))
            }
        }
        return widest
    }
}

private func fingerStateSnapshot(for hand: HandPose) -> FingerStateSnapshot? {
    guard let wrist = hand.point(.wrist), let indexMCP = hand.point(.indexMCP) else {
        return nil
    }

    let palmScale = max(poseDistance(wrist, indexMCP), 0.001)
    var states: [FingerName: FingerBendState] = [:]

    for finger in FingerName.allCases {
        guard let tip = hand.point(finger.tipJoint), let pip = hand.point(finger.pipJoint) else {
            return nil
        }

        let extensionAmount = poseDistance(wrist, tip) - poseDistance(wrist, pip)
        let extendedThreshold: CGFloat = finger == .little ? 0.12 : 0.14
        let foldedThreshold: CGFloat = finger == .little ? 0.08 : 0.10

        if extensionAmount > palmScale * extendedThreshold {
            states[finger] = .extended
        } else if extensionAmount < palmScale * foldedThreshold {
            states[finger] = .folded
        } else {
            states[finger] = .neutral
        }
    }

    return FingerStateSnapshot(states: states)
}

private enum ControlMode: String {
    case starting
    case waiting
    case active
    case bypass
    case paused
    case blocked
}

private struct VocoderControls {
    var mix: Float
    var carrierHz: Float
    var tone: Float
    var shimmer: Float
    var spread: Float
    var outputGain: Float
}

private struct ControlSnapshot {
    let mode: ControlMode
    let handCount: Int
    let details: String
    let openness: CGFloat
    let mix: Float
    let carrierHz: Float
    let tone: Float
    let spread: Float
}

private final class HandGestureController {
    private var smoothedMix: Float = 0
    private var smoothedCarrierHz: Float = 145
    private var smoothedTone: Float = 0.45
    private var smoothedSpread: Float = 0.2

    func update(hands: [HandPose], isPaused: Bool, manualMix: Float, outputGain: Float) -> (ControlSnapshot, VocoderControls) {
        if isPaused {
            return publish(
                mode: .paused,
                handCount: hands.count,
                details: "paused",
                targetMix: 0,
                targetCarrierHz: smoothedCarrierHz,
                targetTone: smoothedTone,
                targetSpread: smoothedSpread,
                openness: 0,
                manualMix: manualMix,
                outputGain: outputGain
            )
        }

        guard let hand = hands.first else {
            return publish(
                mode: .waiting,
                handCount: 0,
                details: "show hand",
                targetMix: 0,
                targetCarrierHz: smoothedCarrierHz,
                targetTone: smoothedTone,
                targetSpread: smoothedSpread,
                openness: 0,
                manualMix: manualMix,
                outputGain: outputGain
            )
        }

        guard let states = fingerStateSnapshot(for: hand), let center = hand.center else {
            return publish(
                mode: .waiting,
                handCount: hands.count,
                details: "hand partly visible",
                targetMix: 0,
                targetCarrierHz: smoothedCarrierHz,
                targetTone: smoothedTone,
                targetSpread: smoothedSpread,
                openness: 0,
                manualMix: manualMix,
                outputGain: outputGain
            )
        }

        let openness = states.openness
        let targetMix: Float
        let mode: ControlMode
        let details: String

        if states.isClosed {
            targetMix = 0.04
            mode = .bypass
            details = "closed"
        } else if states.isOpen {
            targetMix = Float(clamp((openness - 0.45) / 0.55, 0, 1))
            mode = .active
            details = "open palm"
        } else {
            targetMix = Float(clamp(openness * 0.45, 0, 0.35))
            mode = .active
            details = "partial"
        }

        let targetCarrierHz = Float(90 + clamp(center.y, 0, 1) * 280)
        let targetTone = Float(clamp(0.2 + center.y * 0.85, 0.18, 1.0))
        let spreadRatio = clamp((hand.fingerSpread / hand.palmWidth - 1.1) / 2.2, 0, 1)
        let targetSpread = Float(spreadRatio)

        return publish(
            mode: mode,
            handCount: hands.count,
            details: details,
            targetMix: targetMix,
            targetCarrierHz: targetCarrierHz,
            targetTone: targetTone,
            targetSpread: targetSpread,
            openness: openness,
            manualMix: manualMix,
            outputGain: outputGain
        )
    }

    private func publish(
        mode: ControlMode,
        handCount: Int,
        details: String,
        targetMix: Float,
        targetCarrierHz: Float,
        targetTone: Float,
        targetSpread: Float,
        openness: CGFloat,
        manualMix: Float,
        outputGain: Float
    ) -> (ControlSnapshot, VocoderControls) {
        smoothedMix += (targetMix - smoothedMix) * 0.18
        smoothedCarrierHz += (targetCarrierHz - smoothedCarrierHz) * 0.12
        smoothedTone += (targetTone - smoothedTone) * 0.12
        smoothedSpread += (targetSpread - smoothedSpread) * 0.15

        let effectiveMix = clamp(smoothedMix * manualMix, 0, 1)
        let controls = VocoderControls(
            mix: effectiveMix,
            carrierHz: smoothedCarrierHz,
            tone: smoothedTone,
            shimmer: 0.25 + effectiveMix * 0.72,
            spread: smoothedSpread,
            outputGain: outputGain
        )
        let snapshot = ControlSnapshot(
            mode: mode,
            handCount: handCount,
            details: details,
            openness: openness,
            mix: effectiveMix,
            carrierHz: smoothedCarrierHz,
            tone: smoothedTone,
            spread: smoothedSpread
        )
        return (snapshot, controls)
    }
}

private struct Biquad {
    private var b0: Float = 1
    private var b1: Float = 0
    private var b2: Float = 0
    private var a1: Float = 0
    private var a2: Float = 0
    private var z1: Float = 0
    private var z2: Float = 0

    mutating func setBandpass(sampleRate: Double, frequency: Float, q: Float) {
        let safeFrequency = clamp(frequency, 30, Float(sampleRate * 0.45))
        let omega = 2.0 * Float.pi * safeFrequency / Float(sampleRate)
        let alpha = sin(omega) / (2.0 * max(q, 0.1))
        let cosw = cos(omega)
        let a0 = 1.0 + alpha

        b0 = alpha / a0
        b1 = 0
        b2 = -alpha / a0
        a1 = -2.0 * cosw / a0
        a2 = (1.0 - alpha) / a0
    }

    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

private final class VocoderProcessor {
    private let ringLock = NSLock()
    private let paramsLock = NSLock()
    private var inputRing: [Float] = []
    private var ringReadIndex = 0
    private var ringWriteIndex = 0
    private var ringAvailable = 0
    private var sampleRate: Double = 48_000
    private var params = VocoderControls(mix: 0, carrierHz: 145, tone: 0.45, shimmer: 0.4, spread: 0.2, outputGain: 0.8)

    private var delayLine: [Float] = Array(repeating: 0, count: 4096)
    private var delayIndex = 0
    private var phase1: Float = 0
    private var phase2: Float = 0
    private var phase3: Float = 0
    private var lfo1: Float = 0
    private var lfo2: Float = 1.8
    private var envelope: Float = 0
    private var highpassX: Float = 0
    private var highpassY: Float = 0
    private var formantA = Biquad()
    private var formantB = Biquad()
    private var formantC = Biquad()
    private var coefficientCountdown = 0
    private var lastPeak: Float = 0

    func prepare(sampleRate: Double) {
        self.sampleRate = sampleRate
        let ringCapacity = max(Int(sampleRate * 2.0), 8192)
        inputRing = Array(repeating: 0, count: ringCapacity)
        ringReadIndex = 0
        ringWriteIndex = 0
        ringAvailable = 0
        delayLine = Array(repeating: 0, count: max(Int(sampleRate * 0.12), 4096))
        delayIndex = 0
        formantA.setBandpass(sampleRate: sampleRate, frequency: 550, q: 1.2)
        formantB.setBandpass(sampleRate: sampleRate, frequency: 1200, q: 1.8)
        formantC.setBandpass(sampleRate: sampleRate, frequency: 2500, q: 2.2)
    }

    func setControls(_ controls: VocoderControls) {
        paramsLock.lock()
        params = controls
        paramsLock.unlock()
    }

    func peakLevel() -> Float {
        let level = lastPeak
        lastPeak *= 0.82
        return clamp(level, 0, 1)
    }

    func push(buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData, inputRing.count > 0 else {
            return
        }

        let frameLength = Int(buffer.frameLength)
        let channelCount = max(Int(buffer.format.channelCount), 1)
        ringLock.lock()
        for frame in 0..<frameLength {
            var mono: Float = 0
            for channel in 0..<min(channelCount, 2) {
                mono += channelData[channel][frame]
            }
            mono /= Float(min(channelCount, 2))
            pushLocked(mono)
        }
        ringLock.unlock()
    }

    func render(_ outputData: UnsafeMutablePointer<AudioBufferList>, frameCount: AVAudioFrameCount) -> OSStatus {
        paramsLock.lock()
        let activeParams = params
        paramsLock.unlock()

        let frames = Int(frameCount)
        let bufferList = UnsafeMutableAudioBufferListPointer(outputData)

        ringLock.lock()
        for frame in 0..<frames {
            let raw = popLocked()
            let sample = process(raw, controls: activeParams)
            for bufferIndex in 0..<bufferList.count {
                let channelBias: Float = bufferIndex == 0 ? sample.left : sample.right
                if let pointer = bufferList[bufferIndex].mData?.assumingMemoryBound(to: Float.self) {
                    pointer[frame] = channelBias
                }
            }
        }
        ringLock.unlock()

        return noErr
    }

    private func pushLocked(_ sample: Float) {
        inputRing[ringWriteIndex] = sample
        ringWriteIndex = (ringWriteIndex + 1) % inputRing.count
        if ringAvailable == inputRing.count {
            ringReadIndex = (ringReadIndex + 1) % inputRing.count
        } else {
            ringAvailable += 1
        }
    }

    private func popLocked() -> Float {
        guard ringAvailable > 0 else {
            return 0
        }
        let sample = inputRing[ringReadIndex]
        ringReadIndex = (ringReadIndex + 1) % inputRing.count
        ringAvailable -= 1
        return sample
    }

    private func process(_ input: Float, controls: VocoderControls) -> (left: Float, right: Float) {
        let highpassed = input - highpassX + 0.995 * highpassY
        highpassX = input
        highpassY = highpassed

        let absInput = abs(highpassed)
        envelope = max(absInput, envelope * 0.992)
        lastPeak = max(lastPeak, absInput)

        coefficientCountdown -= 1
        if coefficientCountdown <= 0 {
            coefficientCountdown = 96
            let tone = clamp(controls.tone, 0, 1)
            formantA.setBandpass(sampleRate: sampleRate, frequency: 420 + 360 * tone, q: 1.1)
            formantB.setBandpass(sampleRate: sampleRate, frequency: 900 + 820 * tone, q: 1.7)
            formantC.setBandpass(sampleRate: sampleRate, frequency: 1850 + 1600 * tone, q: 2.3)
        }

        let sr = Float(sampleRate)
        let carrier = clamp(controls.carrierHz, 55, 520)
        phase1 = wrapPhase(phase1 + 2 * Float.pi * carrier / sr)
        phase2 = wrapPhase(phase2 + 2 * Float.pi * carrier * 1.498 / sr)
        phase3 = wrapPhase(phase3 + 2 * Float.pi * carrier * 2.003 / sr)
        lfo1 = wrapPhase(lfo1 + 2 * Float.pi * (3.4 + controls.mix * 4.0) / sr)
        lfo2 = wrapPhase(lfo2 + 2 * Float.pi * (4.8 + controls.spread * 3.0) / sr)

        let synth = sin(phase1) * 0.78 + sin(phase2) * 0.36 + sin(phase3) * 0.22
        let voicedCarrier = synth * min(envelope * (2.0 + controls.mix * 2.2), 1.2)
        let formant = formantA.process(voicedCarrier) * 1.4
            + formantB.process(voicedCarrier) * 1.1
            + formantC.process(voicedCarrier) * 0.75

        delayLine[delayIndex] = highpassed
        let modA = (0.016 + 0.006 * sin(lfo1)) * sr
        let modB = (0.028 + 0.010 * sin(lfo2)) * sr
        let chorusA = readDelay(samplesBack: modA)
        let chorusB = readDelay(samplesBack: modB)
        delayIndex = (delayIndex + 1) % delayLine.count

        let grit = tanh(highpassed * (1.2 + controls.mix * 2.3))
        let shimmer = clamp(controls.shimmer, 0, 1)
        let wetCore = tanh(formant * 2.2 + grit * 0.22)
        let wetLeft = wetCore * 0.78 + chorusA * 0.35 * shimmer + chorusB * 0.12 * shimmer
        let wetRight = wetCore * 0.78 + chorusB * 0.35 * shimmer + chorusA * 0.12 * shimmer

        let mix = clamp(controls.mix, 0, 1)
        let dry = highpassed * (1.0 - mix * 0.72)
        let spread = clamp(controls.spread, 0, 1)
        let side = (chorusA - chorusB) * spread * 0.28
        let gain = clamp(controls.outputGain, 0, 1.4)

        let left = tanh((dry * (1 - mix) + wetLeft * mix + side) * gain)
        let right = tanh((dry * (1 - mix) + wetRight * mix - side) * gain)
        return (left, right)
    }

    private func readDelay(samplesBack: Float) -> Float {
        let wrapped = Float(delayLine.count)
        var readPosition = Float(delayIndex) - samplesBack
        while readPosition < 0 {
            readPosition += wrapped
        }

        let indexA = Int(readPosition) % delayLine.count
        let indexB = (indexA + 1) % delayLine.count
        let fraction = readPosition - floor(readPosition)
        return delayLine[indexA] * (1 - fraction) + delayLine[indexB] * fraction
    }

    private func wrapPhase(_ phase: Float) -> Float {
        phase > 2 * Float.pi ? phase - 2 * Float.pi : phase
    }
}

private final class HandVocoderAudio {
    private let engine = AVAudioEngine()
    private let processor = VocoderProcessor()
    private var sourceNode: AVAudioSourceNode?
    private var didInstallTap = false

    var isRunning: Bool {
        engine.isRunning
    }

    func requestMicrophoneAndStart(_ completion: @escaping (Bool, String) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            start(completion)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard granted else {
                        completion(false, "microphone blocked")
                        return
                    }
                    self?.start(completion)
                }
            }
        case .denied, .restricted:
            completion(false, "microphone blocked")
        @unknown default:
            completion(false, "microphone unknown")
        }
    }

    func stop() {
        if didInstallTap {
            engine.inputNode.removeTap(onBus: 0)
            didInstallTap = false
        }
        engine.stop()
        sourceNode = nil
    }

    func setControls(_ controls: VocoderControls) {
        processor.setControls(controls)
    }

    func peakLevel() -> Float {
        processor.peakLevel()
    }

    private func start(_ completion: @escaping (Bool, String) -> Void) {
        if engine.isRunning {
            completion(true, "audio running")
            return
        }

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            completion(false, "no microphone input")
            return
        }

        processor.prepare(sampleRate: inputFormat.sampleRate)
        let outputFormat = AVAudioFormat(
            standardFormatWithSampleRate: inputFormat.sampleRate,
            channels: 2
        )!

        let source = AVAudioSourceNode(format: outputFormat) { [weak self] _, _, frameCount, outputData -> OSStatus in
            self?.processor.render(outputData, frameCount: frameCount) ?? noErr
        }

        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: outputFormat)
        engine.mainMixerNode.outputVolume = 1.0

        input.installTap(onBus: 0, bufferSize: 512, format: inputFormat) { [weak self] buffer, _ in
            self?.processor.push(buffer: buffer)
        }
        didInstallTap = true
        sourceNode = source

        do {
            try engine.start()
            completion(true, "audio running")
        } catch {
            stop()
            completion(false, "audio failed")
        }
    }
}

private final class HandTracker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let request = VNDetectHumanHandPoseRequest()
    private let imageContext = CIContext()
    private let queue = DispatchQueue(label: "local.codex.mac-hand-vocoder.camera")
    private let gestures = HandGestureController()
    private let audio: HandVocoderAudio
    private var lastFrameAt: CFTimeInterval = 0
    private var didStart = false
    private var isPaused = false
    private var manualMix: Float = 1.0
    private var outputGain: Float = 0.82

    var onFrame: ((CGImage) -> Void)?
    var onHands: (([HandPose], ControlSnapshot) -> Void)?

    init(audio: HandVocoderAudio) {
        self.audio = audio
        super.init()
        request.maximumHandCount = 2
    }

    func start() {
        guard !didStart else {
            return
        }
        didStart = true
        publish(hands: [], snapshot: ControlSnapshot(
            mode: .starting,
            handCount: 0,
            details: startupPermissionDetails(),
            openness: 0,
            mix: 0,
            carrierHz: 145,
            tone: 0.45,
            spread: 0
        ))

        requestCameraAccess()
    }

    func requestCameraAccess() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndStart()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard granted else {
                    self?.publishPermissionBlocked()
                    return
                }
                self?.configureAndStart()
            }
        case .denied, .restricted:
            publishPermissionBlocked()
            DispatchQueue.main.async {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                    NSWorkspace.shared.open(url)
                }
            }
        @unknown default:
            publishPermissionBlocked()
        }
    }

    func setPaused(_ paused: Bool) {
        queue.async { [weak self] in
            self?.isPaused = paused
        }
    }

    func setManualMix(_ mix: Float) {
        queue.async { [weak self] in
            self?.manualMix = mix
        }
    }

    func setOutputGain(_ gain: Float) {
        queue.async { [weak self] in
            self?.outputGain = gain
        }
    }

    func stop() {
        queue.sync {
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    private func startupPermissionDetails() -> String {
        let cameraStatus: String
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: cameraStatus = "camera:on"
        case .notDetermined: cameraStatus = "camera:ask"
        case .denied, .restricted: cameraStatus = "camera:off"
        @unknown default: cameraStatus = "camera:unknown"
        }
        return cameraStatus
    }

    private func publishPermissionBlocked() {
        publish(hands: [], snapshot: ControlSnapshot(
            mode: .blocked,
            handCount: 0,
            details: "enable camera",
            openness: 0,
            mix: 0,
            carrierHz: 145,
            tone: 0.45,
            spread: 0
        ))
    }

    private func configureAndStart() {
        queue.async { [weak self] in
            guard let self else {
                return
            }
            guard !self.session.isRunning else {
                return
            }

            self.session.beginConfiguration()
            self.session.sessionPreset = .medium
            for input in self.session.inputs {
                self.session.removeInput(input)
            }
            for output in self.session.outputs {
                self.session.removeOutput(output)
            }

            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(for: .video)
            else {
                self.session.commitConfiguration()
                self.publish(hands: [], snapshot: ControlSnapshot(
                    mode: .blocked,
                    handCount: 0,
                    details: "no camera",
                    openness: 0,
                    mix: 0,
                    carrierHz: 145,
                    tone: 0.45,
                    spread: 0
                ))
                return
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                if self.session.canAddInput(input) {
                    self.session.addInput(input)
                }

                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: self.queue)
                if self.session.canAddOutput(output) {
                    self.session.addOutput(output)
                }

                self.session.commitConfiguration()
                self.session.startRunning()
            } catch {
                self.session.commitConfiguration()
                self.publish(hands: [], snapshot: ControlSnapshot(
                    mode: .blocked,
                    handCount: 0,
                    details: "camera failed",
                    openness: 0,
                    mix: 0,
                    carrierHz: 145,
                    tone: 0.45,
                    spread: 0
                ))
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        guard now - lastFrameAt >= cameraFrameLimit else {
            return
        }
        lastFrameAt = now

        publishFrame(from: sampleBuffer)

        let handler = VNImageRequestHandler(cmSampleBuffer: sampleBuffer, orientation: .up, options: [:])
        do {
            try handler.perform([request])
            let hands = (request.results ?? []).compactMap(makeHandPose)
            let (snapshot, controls) = gestures.update(
                hands: hands,
                isPaused: isPaused,
                manualMix: manualMix,
                outputGain: outputGain
            )
            audio.setControls(controls)
            publish(hands: hands, snapshot: snapshot)
        } catch {
            publish(hands: [], snapshot: ControlSnapshot(
                mode: .blocked,
                handCount: 0,
                details: "hand tracking failed",
                openness: 0,
                mix: 0,
                carrierHz: 145,
                tone: 0.45,
                spread: 0
            ))
        }
    }

    private func makeHandPose(from observation: VNHumanHandPoseObservation) -> HandPose? {
        guard let recognizedPoints = try? observation.recognizedPoints(.all) else {
            return nil
        }

        var points: [VNHumanHandPoseObservation.JointName: CGPoint] = [:]
        for (joint, point) in recognizedPoints where point.confidence >= minimumPointConfidence {
            points[joint] = point.location
        }
        return points.isEmpty ? nil : HandPose(points: points)
    }

    private func publish(hands: [HandPose], snapshot: ControlSnapshot) {
        DispatchQueue.main.async { [weak self] in
            self?.onHands?(hands, snapshot)
        }
    }

    private func publishFrame(from sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let image = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = imageContext.createCGImage(image, from: image.extent) else {
            return
        }

        DispatchQueue.main.async { [weak self] in
            self?.onFrame?(cgImage)
        }
    }
}

private final class CameraPreviewView: NSView {
    var frameImage: CGImage? {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        dirtyRect.fill()

        guard let frameImage, let context = NSGraphicsContext.current?.cgContext else {
            return
        }

        let imageSize = CGSize(width: frameImage.width, height: frameImage.height)
        let imageRect = aspectFitRect(contentSize: imageSize, in: bounds)

        context.saveGState()
        context.interpolationQuality = .high
        context.clip(to: bounds)

        if mirrorCameraFeed {
            context.translateBy(x: imageRect.midX, y: imageRect.midY)
            context.scaleBy(x: -1, y: 1)
            context.draw(frameImage, in: CGRect(
                x: -imageRect.width / 2,
                y: -imageRect.height / 2,
                width: imageRect.width,
                height: imageRect.height
            ))
        } else {
            context.draw(frameImage, in: imageRect)
        }

        context.restoreGState()
    }
}

private final class SkeletonOverlayView: NSView {
    var videoFrameSize: CGSize? {
        didSet { needsDisplay = true }
    }

    var hands: [HandPose] = [] {
        didSet { needsDisplay = true }
    }

    var snapshot: ControlSnapshot? {
        didSet { needsDisplay = true }
    }

    private let chains: [[VNHumanHandPoseObservation.JointName]] = [
        [.wrist, .thumbCMC, .thumbMP, .thumbIP, .thumbTip],
        [.wrist, .indexMCP, .indexPIP, .indexDIP, .indexTip],
        [.wrist, .middleMCP, .middlePIP, .middleDIP, .middleTip],
        [.wrist, .ringMCP, .ringPIP, .ringDIP, .ringTip],
        [.wrist, .littleMCP, .littlePIP, .littleDIP, .littleTip],
        [.indexMCP, .middleMCP, .ringMCP, .littleMCP]
    ]

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()

        for (index, hand) in hands.enumerated() {
            drawHand(hand, color: index == 0 ? .systemCyan : .systemPink)
        }
    }

    private func drawHand(_ hand: HandPose, color: NSColor) {
        color.withAlphaComponent(0.88).setStroke()
        for chain in chains {
            let path = NSBezierPath()
            path.lineWidth = 4
            path.lineCapStyle = .round
            path.lineJoinStyle = .round

            var started = false
            for joint in chain {
                guard let point = hand.point(joint) else {
                    continue
                }
                let converted = convertVisionPoint(point)
                if started {
                    path.line(to: converted)
                } else {
                    path.move(to: converted)
                    started = true
                }
            }
            path.stroke()
        }

        for point in hand.points.values {
            let converted = convertVisionPoint(point)
            let dot = NSBezierPath(ovalIn: CGRect(x: converted.x - 5, y: converted.y - 5, width: 10, height: 10))
            NSColor.white.withAlphaComponent(0.96).setFill()
            dot.fill()
        }

        drawOpenHalo(for: hand)
    }

    private func drawOpenHalo(for hand: HandPose) {
        guard let states = fingerStateSnapshot(for: hand), let center = hand.center else {
            return
        }

        let point = convertVisionPoint(center)
        let radius = 26 + 42 * states.openness
        let halo = NSBezierPath(ovalIn: CGRect(
            x: point.x - radius,
            y: point.y - radius,
            width: radius * 2,
            height: radius * 2
        ))
        (states.isOpen ? NSColor.systemGreen : NSColor.systemGray).withAlphaComponent(0.24 + states.openness * 0.26).setFill()
        halo.fill()
    }

    private func convertVisionPoint(_ point: CGPoint) -> CGPoint {
        let rect = aspectFitRect(contentSize: videoFrameSize ?? bounds.size, in: bounds)
        let display = displayPoint(point)
        return CGPoint(x: rect.minX + display.x * rect.width, y: rect.minY + display.y * rect.height)
    }
}

private final class StatusOverlayView: NSView {
    private let titleLabel = NSTextField(labelWithString: "Mac Hand Vocoder")
    private let modeLabel = NSTextField(labelWithString: "starting")
    private let mixLabel = NSTextField(labelWithString: "mix 0%")
    private let toneLabel = NSTextField(labelWithString: "carrier 145 Hz")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        layer?.cornerRadius = 8

        [titleLabel, modeLabel, mixLabel, toneLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            $0.textColor = .white
            $0.lineBreakMode = .byTruncatingTail
            addSubview($0)
        }

        titleLabel.font = .systemFont(ofSize: 15, weight: .bold)
        modeLabel.font = .monospacedSystemFont(ofSize: 13, weight: .semibold)
        mixLabel.font = .monospacedSystemFont(ofSize: 13, weight: .bold)
        mixLabel.textColor = .systemGreen
        toneLabel.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        toneLabel.textColor = NSColor.white.withAlphaComponent(0.78)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            modeLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            modeLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            modeLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            mixLabel.topAnchor.constraint(equalTo: modeLabel.bottomAnchor, constant: 4),
            mixLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            mixLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            toneLabel.topAnchor.constraint(equalTo: mixLabel.bottomAnchor, constant: 4),
            toneLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            toneLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            toneLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(_ snapshot: ControlSnapshot, audioRunning: Bool) {
        modeLabel.stringValue = "\(snapshot.handCount) hand / \(snapshot.mode.rawValue) / \(audioRunning ? "audio:on" : "audio:off")"
        mixLabel.stringValue = "mix \(Int(snapshot.mix * 100))% / \(snapshot.details)"
        toneLabel.stringValue = "carrier \(Int(snapshot.carrierHz)) Hz / spread \(Int(snapshot.spread * 100))%"
    }
}

private final class LevelMeterView: NSView {
    var level: Float = 0 {
        didSet { needsDisplay = true }
    }

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let background = NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4)
        NSColor.white.withAlphaComponent(0.14).setFill()
        background.fill()

        let width = bounds.width * CGFloat(clamp(level, 0, 1))
        let meterRect = CGRect(x: bounds.minX, y: bounds.minY, width: width, height: bounds.height)
        let fill = NSBezierPath(roundedRect: meterRect, xRadius: 4, yRadius: 4)
        NSColor.systemGreen.withAlphaComponent(0.86).setFill()
        fill.fill()
    }
}

private final class ControlPanelView: NSView {
    var onStartAudio: (() -> Void)?
    var onStopAudio: (() -> Void)?
    var onEnableCamera: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onManualMixChanged: ((Float) -> Void)?
    var onOutputChanged: ((Float) -> Void)?

    private let startButton = NSButton(title: "Start Audio", target: nil, action: nil)
    private let stopButton = NSButton(title: "Stop", target: nil, action: nil)
    private let cameraButton = NSButton(title: "Enable Camera", target: nil, action: nil)
    private let pauseButton = NSButton(title: "Pause Hand", target: nil, action: nil)
    private let audioLabel = NSTextField(labelWithString: "audio off")
    private let cameraLabel = NSTextField(labelWithString: "camera checking")
    private let mixSlider = NSSlider(value: 1.0, minValue: 0.0, maxValue: 1.0, target: nil, action: nil)
    private let outputSlider = NSSlider(value: 0.82, minValue: 0.0, maxValue: 1.2, target: nil, action: nil)
    private let meter = LevelMeterView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        layer?.cornerRadius = 8

        startButton.target = self
        startButton.action = #selector(startAudio)
        stopButton.target = self
        stopButton.action = #selector(stopAudio)
        cameraButton.target = self
        cameraButton.action = #selector(enableCamera)
        pauseButton.target = self
        pauseButton.action = #selector(togglePause)
        [startButton, stopButton, cameraButton, pauseButton].forEach {
            $0.bezelStyle = .rounded
            $0.font = .systemFont(ofSize: 12, weight: .semibold)
        }

        mixSlider.target = self
        mixSlider.action = #selector(mixChanged)
        outputSlider.target = self
        outputSlider.action = #selector(outputChanged)

        let buttonStack = NSStackView(views: [startButton, stopButton, cameraButton, pauseButton])
        buttonStack.translatesAutoresizingMaskIntoConstraints = false
        buttonStack.orientation = .horizontal
        buttonStack.spacing = 8
        buttonStack.distribution = .fillEqually

        let mixLabel = NSTextField(labelWithString: "hand mix")
        let outputLabel = NSTextField(labelWithString: "output")
        [audioLabel, cameraLabel, mixLabel, outputLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            $0.textColor = .white
            $0.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        }
        cameraLabel.textColor = .systemYellow

        [mixSlider, outputSlider, meter].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
        }

        [buttonStack, audioLabel, cameraLabel, mixLabel, mixSlider, outputLabel, outputSlider, meter].forEach {
            addSubview($0)
        }

        NSLayoutConstraint.activate([
            buttonStack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            buttonStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            buttonStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            buttonStack.heightAnchor.constraint(equalToConstant: 30),

            audioLabel.topAnchor.constraint(equalTo: buttonStack.bottomAnchor, constant: 10),
            audioLabel.leadingAnchor.constraint(equalTo: buttonStack.leadingAnchor),
            audioLabel.trailingAnchor.constraint(equalTo: buttonStack.trailingAnchor),

            cameraLabel.topAnchor.constraint(equalTo: audioLabel.bottomAnchor, constant: 5),
            cameraLabel.leadingAnchor.constraint(equalTo: buttonStack.leadingAnchor),
            cameraLabel.trailingAnchor.constraint(equalTo: buttonStack.trailingAnchor),

            mixLabel.topAnchor.constraint(equalTo: cameraLabel.bottomAnchor, constant: 10),
            mixLabel.leadingAnchor.constraint(equalTo: buttonStack.leadingAnchor),
            mixLabel.widthAnchor.constraint(equalToConstant: 80),
            mixSlider.centerYAnchor.constraint(equalTo: mixLabel.centerYAnchor),
            mixSlider.leadingAnchor.constraint(equalTo: mixLabel.trailingAnchor, constant: 8),
            mixSlider.trailingAnchor.constraint(equalTo: buttonStack.trailingAnchor),

            outputLabel.topAnchor.constraint(equalTo: mixLabel.bottomAnchor, constant: 10),
            outputLabel.leadingAnchor.constraint(equalTo: buttonStack.leadingAnchor),
            outputLabel.widthAnchor.constraint(equalToConstant: 80),
            outputSlider.centerYAnchor.constraint(equalTo: outputLabel.centerYAnchor),
            outputSlider.leadingAnchor.constraint(equalTo: outputLabel.trailingAnchor, constant: 8),
            outputSlider.trailingAnchor.constraint(equalTo: buttonStack.trailingAnchor),

            meter.topAnchor.constraint(equalTo: outputLabel.bottomAnchor, constant: 12),
            meter.leadingAnchor.constraint(equalTo: buttonStack.leadingAnchor),
            meter.trailingAnchor.constraint(equalTo: buttonStack.trailingAnchor),
            meter.heightAnchor.constraint(equalToConstant: 10),
            meter.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setAudioStatus(_ status: String) {
        audioLabel.stringValue = status
    }

    func setCameraStatus(_ status: String) {
        cameraLabel.stringValue = status
        cameraLabel.textColor = status.contains("on") ? .systemGreen : .systemYellow
    }

    func setPaused(_ paused: Bool) {
        pauseButton.title = paused ? "Resume Hand" : "Pause Hand"
    }

    func setLevel(_ level: Float) {
        meter.level = level
    }

    @objc private func startAudio() {
        onStartAudio?()
    }

    @objc private func stopAudio() {
        onStopAudio?()
    }

    @objc private func enableCamera() {
        onEnableCamera?()
    }

    @objc private func togglePause() {
        onTogglePause?()
    }

    @objc private func mixChanged() {
        onManualMixChanged?(Float(mixSlider.doubleValue))
    }

    @objc private func outputChanged() {
        onOutputChanged?(Float(outputSlider.doubleValue))
    }
}

private final class RootViewController: NSViewController {
    var onPauseChanged: ((Bool) -> Void)?

    private let audio: HandVocoderAudio
    private let tracker: HandTracker
    private let previewView = CameraPreviewView()
    private let overlayView = SkeletonOverlayView()
    private let statusView = StatusOverlayView()
    private let controlPanel = ControlPanelView()
    private var meterTimer: Timer?
    private var latestSnapshot: ControlSnapshot?
    private var isPaused = false

    init(audio: HandVocoderAudio, tracker: HandTracker) {
        self.audio = audio
        self.tracker = tracker
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor
        view = root

        [previewView, overlayView, controlPanel, statusView].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }

        NSLayoutConstraint.activate([
            previewView.topAnchor.constraint(equalTo: root.topAnchor),
            previewView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            previewView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            previewView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            overlayView.topAnchor.constraint(equalTo: root.topAnchor),
            overlayView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            overlayView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            overlayView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            controlPanel.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            controlPanel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            controlPanel.widthAnchor.constraint(equalToConstant: 430),

            statusView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            statusView.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -18),
            statusView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            statusView.widthAnchor.constraint(equalToConstant: 380)
        ])
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        tracker.onFrame = { [weak self] frameImage in
            self?.previewView.frameImage = frameImage
            self?.overlayView.videoFrameSize = CGSize(width: frameImage.width, height: frameImage.height)
        }
        tracker.onHands = { [weak self] hands, snapshot in
            guard let self else { return }
            self.latestSnapshot = snapshot
            self.overlayView.hands = hands
            self.overlayView.snapshot = snapshot
            self.statusView.update(snapshot, audioRunning: self.audio.isRunning)
            self.controlPanel.setCameraStatus(self.cameraStatusText(for: snapshot))
        }

        controlPanel.onStartAudio = { [weak self] in
            self?.startAudio()
        }
        controlPanel.onStopAudio = { [weak self] in
            self?.audio.stop()
            self?.controlPanel.setAudioStatus("audio off")
            self?.refreshStatus()
        }
        controlPanel.onEnableCamera = { [weak self] in
            self?.controlPanel.setCameraStatus("camera requesting")
            self?.tracker.requestCameraAccess()
        }
        controlPanel.onTogglePause = { [weak self] in
            self?.togglePause()
        }
        controlPanel.onManualMixChanged = { [weak self] value in
            self?.tracker.setManualMix(value)
        }
        controlPanel.onOutputChanged = { [weak self] value in
            self?.tracker.setOutputGain(value)
        }

        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.controlPanel.setLevel(self.audio.peakLevel())
        }

        tracker.start()
    }

    func setPaused(_ paused: Bool) {
        isPaused = paused
        tracker.setPaused(paused)
        controlPanel.setPaused(paused)
    }

    private func togglePause() {
        let next = !isPaused
        setPaused(next)
        onPauseChanged?(next)
    }

    private func startAudio() {
        controlPanel.setAudioStatus("requesting mic")
        audio.requestMicrophoneAndStart { [weak self] ok, message in
            self?.controlPanel.setAudioStatus(ok ? "audio on" : message)
            self?.refreshStatus()
        }
    }

    private func refreshStatus() {
        if let snapshot = latestSnapshot {
            statusView.update(snapshot, audioRunning: audio.isRunning)
            controlPanel.setCameraStatus(cameraStatusText(for: snapshot))
        }
    }

    private func cameraStatusText(for snapshot: ControlSnapshot) -> String {
        switch snapshot.mode {
        case .blocked:
            return "camera blocked: click Enable Camera"
        case .starting:
            return "camera starting"
        case .waiting:
            return "camera on: show hand"
        case .active, .bypass:
            return "camera on: tracking"
        case .paused:
            return "camera paused"
        }
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    private let audio = HandVocoderAudio()
    private lazy var tracker = HandTracker(audio: audio)
    private var window: NSWindow?
    private var rootController: RootViewController?
    private var statusItem: NSStatusItem?
    private var pauseMenuItem: NSMenuItem?
    private var isPaused = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        createStatusItem()
        showWindow()
    }

    func applicationWillTerminate(_ notification: Notification) {
        tracker.stop()
        audio.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    private func createStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "Vocoder"

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Show Window", action: #selector(showWindowFromMenu), keyEquivalent: ""))
        let pause = NSMenuItem(title: "Pause Hand", action: #selector(togglePauseFromMenu), keyEquivalent: "")
        menu.addItem(pause)
        menu.addItem(NSMenuItem(title: "Stop Audio", action: #selector(stopAudioFromMenu), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }

        pauseMenuItem = pause
        item.menu = menu
        statusItem = item
    }

    private func showWindow() {
        if let window {
            window.orderFrontRegardless()
            return
        }

        let controller = RootViewController(audio: audio, tracker: tracker)
        controller.onPauseChanged = { [weak self] paused in
            self?.isPaused = paused
            self?.pauseMenuItem?.title = paused ? "Resume Hand" : "Pause Hand"
        }
        controller.setPaused(isPaused)

        let frame = NSRect(x: 220, y: 180, width: 980, height: 620)
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )

        window.title = "Mac Hand Vocoder"
        window.minSize = NSSize(width: 760, height: 500)
        window.setFrame(frame, display: true)
        window.contentViewController = controller
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()

        rootController = controller
        self.window = window
    }

    @objc private func showWindowFromMenu() {
        showWindow()
    }

    @objc private func togglePauseFromMenu() {
        isPaused.toggle()
        pauseMenuItem?.title = isPaused ? "Resume Hand" : "Pause Hand"
        rootController?.setPaused(isPaused)
        tracker.setPaused(isPaused)
    }

    @objc private func stopAudioFromMenu() {
        audio.stop()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

let application = NSApplication.shared
private let delegate = AppDelegate()
application.delegate = delegate
application.run()
