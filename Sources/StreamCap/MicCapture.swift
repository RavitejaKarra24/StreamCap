import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

/// Captures the **selected** microphone (built-in, EarPods, AirPods, USB, etc.)
/// via AVCaptureSession — the same IDs shown in the UI — and always delivers
/// 48 kHz mono Float32 into the shared ring buffer.
///
/// Why not AVAudioEngine + “set default input”?
/// AVCaptureDevice.uniqueID often does **not** equal Core Audio’s device UID for
/// Bluetooth headsets, so the default-input switch silently fails and the built-in
/// mic keeps recording. AVCaptureSession opens the chosen AVCaptureDevice directly.
final class MicCapture: NSObject, @unchecked Sendable {
    private let ring: PCMRingBuffer
    private let lock = NSLock()
    private var isRunning = false

    private let session = AVCaptureSession()
    private let audioOutput = AVCaptureAudioDataOutput()
    private let sessionQueue = DispatchQueue(label: "com.streamcap.mic.session")
    private let sampleQueue = DispatchQueue(label: "com.streamcap.mic.samples")

    private var converter: AVAudioConverter?
    private var converterInFormat: AVAudioFormat?
    /// Touched only on `sampleQueue`, like the converter.
    private lazy var noiseSuppressor = NoiseSuppressor()
    /// Read and written only on `sampleQueue`.
    private var isPaused = false
    private let targetFormat: AVAudioFormat

    static let targetSampleRate: Double = 48_000

    /// Set before `start(deviceID:)` and left alone afterwards — live gain is applied
    /// at mix time in `ScreenRecorder`, so the capture callback reads a constant here.
    var gain: Float = 1.0
    /// Set before `start(deviceID:)`. Toggling it mid-recording is not supported: the
    /// suppressor has to relearn the room's noise floor, and doing that under a live
    /// mix would audibly duck the first fifth of a second.
    var reducesNoise = false
    var onLevel: (@Sendable (AudioLevelSample) -> Void)?
    private(set) var sampleRate: Double = MicCapture.targetSampleRate
    private(set) var didReceiveAudio = false
    private(set) var activeDeviceName: String = ""
    /// Restored when capture stops so we don't leave AirPods as the system default forever.
    private var previousDefaultInput: AudioDeviceID?
    private var lastLevelEmission: TimeInterval = 0

    init(ring: PCMRingBuffer) {
        self.ring = ring
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            fatalError("StreamCap: could not build 48 kHz mono format")
        }
        self.targetFormat = format
        super.init()
    }

    /// Static so the UI can list inputs without constructing an `AVCaptureSession`
    /// (device refreshes happen on every hot-plug and screen-layout change).
    static func availableInputs() -> [MicChoice] {
        // Prefer Core Audio input list (includes AirPods even when not default),
        // then merge any AVCapture-only devices.
        var seen = Set<String>()
        var result: [MicChoice] = []

        for dev in coreAudioInputDevices() {
            if seen.insert(dev.id).inserted {
                result.append(dev)
            }
        }

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        for device in discovery.devices {
            if seen.insert(device.uniqueID).inserted {
                result.append(MicChoice(id: device.uniqueID, name: device.localizedName))
            }
        }
        return result
    }

    func start(deviceID: String?, restoreDefaultInputAfterStart: Bool = false) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !isRunning else { return }

        // Resolve the requested mic: AVCapture device and/or Core Audio device.
        let resolved = Self.resolveDevice(preferredID: deviceID)
        guard let resolved else {
            throw NSError(
                domain: "StreamCap.Mic",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "No microphone available."]
            )
        }

        // Prefer opening the AVCapture device directly. Also set Core Audio default
        // input so Bluetooth HFP routes correctly (AirPods often need this).
        if let coreID = resolved.coreAudioDeviceID {
            previousDefaultInput = Self.currentDefaultInputDevice()
            Self.setDefaultInputDevice(coreID)
            // Bluetooth HFP input often needs a moment after becoming default.
            Thread.sleep(forTimeInterval: resolved.isBluetooth ? 0.35 : 0.12)
        } else {
            previousDefaultInput = nil
        }

        let captureDevice: AVCaptureDevice
        if let av = resolved.avCaptureDevice {
            captureDevice = av
        } else if let def = AVCaptureDevice.default(for: .audio) {
            captureDevice = def
        } else {
            restoreDefaultInput()
            throw NSError(
                domain: "StreamCap.Mic",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Could not open microphone \(resolved.name)."]
            )
        }

        if session.isRunning {
            session.stopRunning()
        }
        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: captureDevice)
        } catch {
            session.commitConfiguration()
            restoreDefaultInput()
            throw error
        }
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            restoreDefaultInput()
            throw NSError(
                domain: "StreamCap.Mic",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Microphone input rejected: \(captureDevice.localizedName)"]
            )
        }
        session.addInput(input)

        // Let AVFoundation deliver native format; we convert ourselves.
        audioOutput.audioSettings = nil
        audioOutput.setSampleBufferDelegate(self, queue: sampleQueue)
        guard session.canAddOutput(audioOutput) else {
            session.commitConfiguration()
            session.beginConfiguration()
            session.removeInput(input)
            session.commitConfiguration()
            restoreDefaultInput()
            throw NSError(
                domain: "StreamCap.Mic",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Microphone output rejected."]
            )
        }
        session.addOutput(audioOutput)
        session.commitConfiguration()

        converter = nil
        converterInFormat = nil
        // Both the converter and the suppressor are sample-queue state; clearing the
        // noise floor here stops one room's tone from leaking into the next recording.
        sampleQueue.sync {
            isPaused = false
            noiseSuppressor?.reset()
        }
        didReceiveAudio = false
        activeDeviceName = captureDevice.localizedName
        ring.reset()
        sampleRate = Self.targetSampleRate

        session.startRunning()
        isRunning = true
        if restoreDefaultInputAfterStart {
            // The AVCaptureDeviceInput remains bound to the chosen device. Restore
            // the user's system-wide default so idle metering does not reroute
            // microphone input in other apps.
            restoreDefaultInput()
        }

        NSLog(
            "StreamCap: mic AVCapture started device='%@' id=%@ bt=%d running=%d",
            captureDevice.localizedName,
            captureDevice.uniqueID,
            resolved.isBluetooth ? 1 : 0,
            session.isRunning ? 1 : 0
        )
    }

    func setPaused(_ paused: Bool) {
        sampleQueue.sync {
            isPaused = paused
            converter?.reset()
            ring.reset()
        }
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        audioOutput.setSampleBufferDelegate(nil, queue: nil)
        if session.isRunning {
            session.stopRunning()
        }
        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        session.commitConfiguration()
        converter = nil
        converterInFormat = nil
        // Both the converter and the suppressor are sample-queue state; clearing the
        // noise floor here stops one room's tone from leaking into the next recording.
        sampleQueue.sync {
            isPaused = false
            noiseSuppressor?.reset()
        }
        isRunning = false
        didReceiveAudio = false
        activeDeviceName = ""
        ring.reset()

        restoreDefaultInput()
    }

    private func restoreDefaultInput() {
        if let previous = previousDefaultInput {
            Self.setDefaultInputDevice(previous)
            previousDefaultInput = nil
        }
    }
}

// MARK: - Sample callback

extension MicCapture: AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        // `isPaused` is confined to this queue. `isRunning` is deliberately not read here:
        // `stop()` clears the sample-buffer delegate before touching it, and reading it
        // under `lock` would park the audio thread behind a device-switch sleep.
        guard !isPaused, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard let pcm = Self.makePCMBuffer(from: sampleBuffer) else { return }
        guard let converted = convertDraining(pcm),
              let data = converted.floatChannelData
        else { return }

        let convertedFrames = Int(converted.frameLength)
        guard convertedFrames > 0 else { return }
        let g = gain

        // Noise reduction runs before metering so the meter shows what is actually
        // being written, not a louder signal the file will never contain.
        var cleaned: [Float]?
        if reducesNoise, let noiseSuppressor {
            cleaned = noiseSuppressor.process(data[0], count: convertedFrames)
            // The suppressor withholds samples while its first frame fills; there is
            // simply nothing to write yet.
            if cleaned?.isEmpty == true { return }
        }

        let write: (UnsafePointer<Float>, Int) -> Void = { [ring] src, frames in
            self.emitLevelIfNeeded(samples: src, count: frames)
            if abs(g - 1) < 0.0001 {
                ring.write(src, count: frames)
            } else {
                var scaled = [Float](repeating: 0, count: frames)
                for i in 0..<frames {
                    let s = src[i] * g
                    scaled[i] = min(1, max(-1, s))
                }
                scaled.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress { ring.write(base, count: frames) }
                }
            }
        }

        if let cleaned {
            cleaned.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress { write(base, cleaned.count) }
            }
        } else {
            write(data[0], convertedFrames)
        }

        if !didReceiveAudio {
            didReceiveAudio = true
            NSLog(
                "StreamCap: mic first buffer device='%@' frames=%d srcRate=%.0f ch=%d",
                activeDeviceName,
                convertedFrames,
                pcm.format.sampleRate,
                pcm.format.channelCount
            )
        }
    }

    private func emitLevelIfNeeded(samples: UnsafePointer<Float>, count: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastLevelEmission >= 0.1 else { return }
        lastLevelEmission = now

        var sumOfSquares: Float = 0
        var peak: Float = 0
        for index in 0..<count {
            let amplitude = abs(samples[index])
            sumOfSquares += amplitude * amplitude
            peak = max(peak, amplitude)
        }
        let rms = sqrt(sumOfSquares / Float(max(count, 1)))
        onLevel?(AudioLevelSample(rms: rms, peak: peak))
    }
}

// MARK: - Device resolution

private struct ResolvedMic {
    var name: String
    var avCaptureDevice: AVCaptureDevice?
    var coreAudioDeviceID: AudioDeviceID?
    var isBluetooth: Bool
}

extension MicCapture {
    /// Build a mic list from Core Audio input devices (UID + name).
    fileprivate static func coreAudioInputDevices() -> [MicChoice] {
        var result: [MicChoice] = []
        for device in allCoreAudioDevices() where inputChannelCount(device) > 0 {
            let uid = deviceUID(device) ?? "ca-\(device)"
            let name = deviceName(device) ?? "Input \(device)"
            result.append(MicChoice(id: uid, name: name))
        }
        return result
    }

    fileprivate static func resolveDevice(preferredID: String?) -> ResolvedMic? {
        let avDevices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        ).devices

        // 1) Exact AVCapture uniqueID match.
        if let preferredID, let av = avDevices.first(where: { $0.uniqueID == preferredID }) {
            let ca = matchCoreAudio(toAVCapture: av)
            return ResolvedMic(
                name: av.localizedName,
                avCaptureDevice: av,
                coreAudioDeviceID: ca?.id,
                isBluetooth: ca?.isBluetooth ?? av.localizedName.localizedCaseInsensitiveContains("AirPods")
            )
        }

        // 2) Exact Core Audio UID match → find AVCapture by name (or default after switch).
        if let preferredID {
            for caID in allCoreAudioDevices() where inputChannelCount(caID) > 0 {
                guard let uid = deviceUID(caID), uid == preferredID else { continue }
                let name = deviceName(caID) ?? uid
                let av = avDevices.first(where: { $0.uniqueID == uid })
                    ?? avDevices.first(where: { namesMatch($0.localizedName, name) })
                return ResolvedMic(
                    name: name,
                    avCaptureDevice: av,
                    coreAudioDeviceID: caID,
                    isBluetooth: isBluetoothDevice(caID)
                )
            }
        }

        // 3) Fuzzy name match (UI may show Core Audio name, AVCapture slightly different).
        if let preferredID {
            // preferredID might actually be a name from an older build — try name match.
            if let av = avDevices.first(where: { namesMatch($0.localizedName, preferredID) }) {
                let ca = matchCoreAudio(toAVCapture: av)
                return ResolvedMic(
                    name: av.localizedName,
                    avCaptureDevice: av,
                    coreAudioDeviceID: ca?.id,
                    isBluetooth: ca?.isBluetooth ?? false
                )
            }
            for caID in allCoreAudioDevices() where inputChannelCount(caID) > 0 {
                let name = deviceName(caID) ?? ""
                if namesMatch(name, preferredID) {
                    let av = avDevices.first(where: { namesMatch($0.localizedName, name) })
                    return ResolvedMic(
                        name: name,
                        avCaptureDevice: av,
                        coreAudioDeviceID: caID,
                        isBluetooth: isBluetoothDevice(caID)
                    )
                }
            }
        }

        // 4) Fallback: current default.
        if let av = AVCaptureDevice.default(for: .audio) {
            let ca = matchCoreAudio(toAVCapture: av)
            return ResolvedMic(
                name: av.localizedName,
                avCaptureDevice: av,
                coreAudioDeviceID: ca?.id,
                isBluetooth: ca?.isBluetooth ?? false
            )
        }
        return nil
    }

    private static func matchCoreAudio(toAVCapture av: AVCaptureDevice) -> (id: AudioDeviceID, isBluetooth: Bool)? {
        // Exact UID
        for id in allCoreAudioDevices() where inputChannelCount(id) > 0 {
            if deviceUID(id) == av.uniqueID {
                return (id, isBluetoothDevice(id))
            }
        }
        // Name match
        for id in allCoreAudioDevices() where inputChannelCount(id) > 0 {
            if let name = deviceName(id), namesMatch(name, av.localizedName) {
                return (id, isBluetoothDevice(id))
            }
        }
        return nil
    }

    private static func namesMatch(_ a: String, _ b: String) -> Bool {
        let na = normalizeName(a)
        let nb = normalizeName(b)
        if na.isEmpty || nb.isEmpty { return false }
        return na == nb || na.contains(nb) || nb.contains(na)
    }

    private static func normalizeName(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "microphone", with: "")
            .replacingOccurrences(of: "mic", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func allCoreAudioDevices() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &ids) == noErr else {
            return []
        }
        return ids
    }

    private static func inputChannelCount(_ device: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &dataSize) == noErr, dataSize > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(dataSize), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &dataSize, raw) == noErr else {
            return 0
        }
        let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        var channels = 0
        for buf in buffers {
            channels += Int(buf.mNumberChannels)
        }
        return channels
    }

    private static func deviceUID(_ device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<CFString?>.size)
        var uid: CFString?
        let err = withUnsafeMutablePointer(to: &uid) { ptr in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, ptr)
        }
        guard err == noErr else { return nil }
        return uid as String?
    }

    private static func deviceName(_ device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<CFString?>.size)
        var name: CFString?
        let err = withUnsafeMutablePointer(to: &name) { ptr in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, ptr)
        }
        guard err == noErr else { return nil }
        return name as String?
    }

    private static func isBluetoothDevice(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else {
            return false
        }
        return transport == kAudioDeviceTransportTypeBluetooth
            || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    fileprivate static func currentDefaultInputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &device
        ) == noErr, device != 0 else { return nil }
        return device
    }

    fileprivate static func setDefaultInputDevice(_ device: AudioDeviceID) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dev = device
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let err = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            size,
            &dev
        )
        NSLog("StreamCap: setDefaultInputDevice id=%u err=%d name=%@", device, err, deviceName(device) ?? "?")
    }
}

// MARK: - PCM conversion

extension MicCapture {
    fileprivate static func makePCMBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)
        else { return nil }

        var asbd = asbdPtr.pointee
        guard let avFormat = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0,
              let pcm = AVAudioPCMBuffer(pcmFormat: avFormat, frameCapacity: AVAudioFrameCount(frames))
        else { return nil }
        pcm.frameLength = AVAudioFrameCount(frames)

        var sizeNeeded = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &sizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard sizeNeeded > 0 else { return nil }

        let raw = UnsafeMutableRawPointer.allocate(byteCount: sizeNeeded, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: abl,
            bufferListSize: sizeNeeded,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let srcBuffers = UnsafeMutableAudioBufferListPointer(abl)
        let dstBuffers = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        let count = min(srcBuffers.count, dstBuffers.count)
        for i in 0..<count {
            guard let src = srcBuffers[i].mData, let dst = dstBuffers[i].mData else { continue }
            let bytes = min(Int(srcBuffers[i].mDataByteSize), Int(dstBuffers[i].mDataByteSize))
            memcpy(dst, src, bytes)
            dstBuffers[i].mDataByteSize = UInt32(bytes)
        }
        return pcm
    }

    fileprivate func convertDraining(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if input.format.sampleRate == Self.targetSampleRate,
           input.format.channelCount == 1,
           input.format.commonFormat == .pcmFormatFloat32,
           let ch = input.floatChannelData
        {
            guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: input.frameLength) else { return nil }
            out.frameLength = input.frameLength
            out.floatChannelData![0].update(from: ch[0], count: Int(input.frameLength))
            return out
        }

        if converter == nil || converterInFormat != input.format {
            // Prefer converting through an intermediate float format when needed.
            let source: AVAudioFormat = input.format
            guard let c = AVAudioConverter(from: source, to: targetFormat) else {
                return linearResampleMono(input)
            }
            // Voice capture does not benefit from the most CPU-intensive resampler mode.
            c.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            converter = c
            converterInFormat = input.format
            NSLog(
                "StreamCap: mic converter %.0fHz/%dch → 48k mono",
                input.format.sampleRate,
                input.format.channelCount
            )
        }
        guard let converter else { return nil }

        // AirPods often run at 16–24 kHz — capacity must cover upsample.
        let ratio = Self.targetSampleRate / max(input.format.sampleRate, 1)
        let estimate = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 256
        var collected = [Float]()
        collected.reserveCapacity(Int(estimate))
        var provided = false
        var error: NSError?

        while true {
            guard let chunk = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(estimate, 1024)) else { break }
            let status = converter.convert(to: chunk, error: &error) { _, st in
                if provided {
                    st.pointee = .noDataNow
                    return nil
                }
                provided = true
                st.pointee = .haveData
                return input
            }
            if let error {
                NSLog("StreamCap: mic convert error \(error.localizedDescription)")
                return collected.isEmpty ? linearResampleMono(input) : bufferFrom(collected)
            }
            if chunk.frameLength > 0, let d = chunk.floatChannelData {
                collected.append(contentsOf: UnsafeBufferPointer(start: d[0], count: Int(chunk.frameLength)))
            }
            if status != .haveData { break }
        }
        return collected.isEmpty ? linearResampleMono(input) : bufferFrom(collected)
    }

    private func bufferFrom(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return nil
        }
        out.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                out.floatChannelData![0].update(from: base, count: samples.count)
            }
        }
        return out
    }

    private func linearResampleMono(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let srcFrames = Int(input.frameLength)
        guard srcFrames > 0 else { return nil }
        var mono = [Float](repeating: 0, count: srcFrames)
        let ch = Int(input.format.channelCount)

        if let f = input.floatChannelData {
            if ch <= 1 {
                mono.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: f[0], count: srcFrames) }
            } else {
                let scale = 1 / Float(ch)
                for i in 0..<srcFrames {
                    var s: Float = 0
                    for c in 0..<ch { s += f[c][i] }
                    mono[i] = s * scale
                }
            }
        } else if let i16 = input.int16ChannelData {
            let scale = 1 / Float(Int16.max) / Float(max(ch, 1))
            for i in 0..<srcFrames {
                var s: Float = 0
                for c in 0..<max(ch, 1) { s += Float(i16[c][i]) }
                mono[i] = s * scale
            }
        } else {
            return nil
        }

        let inRate = input.format.sampleRate
        let outRate = Self.targetSampleRate
        let outFrames = max(Int(round(Double(srcFrames) * outRate / inRate)), 1)
        var out = [Float](repeating: 0, count: outFrames)
        if abs(inRate - outRate) < 0.5 {
            for i in 0..<min(srcFrames, outFrames) { out[i] = mono[i] }
        } else {
            let step = inRate / outRate
            var pos = 0.0
            for i in 0..<outFrames {
                let idx = Int(pos)
                let frac = Float(pos - Double(idx))
                let a = mono[min(idx, srcFrames - 1)]
                let b = mono[min(idx + 1, srcFrames - 1)]
                out[i] = a + (b - a) * frac
                pos += step
            }
        }
        return bufferFrom(out)
    }
}
