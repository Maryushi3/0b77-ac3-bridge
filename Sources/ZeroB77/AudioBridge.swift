import CoreAudio
import Foundation
import os

/// Full-duplex bridge: 6ch in (virtual device) -> AC-3/SPDIF -> stereo pair out.
/// Mirrors the Python prototype's buffering: prefill frames before starting,
/// drop whole frames past prefill+3, count drops/underruns.
///
/// Threading: the IOProcs run directly on the HAL IO threads and never
/// allocate or block — they only touch preallocated rings under an unfair
/// lock (short memcpy-sized critical sections). Encoding happens on one pump
/// thread, which stop() joins before the encoder is torn down.
final class AudioBridge: @unchecked Sendable {
    static let sampleRate = 48000.0
    /// One AC-3 frame in IEC 61937 = 1536 stereo s16 samples.
    static let frameBytes = 1536 * 4

    /// Queued-frame slots: maxBuf is at most 8 + 3.
    private static let slotCount = 16
    /// Input ring: ~1 s of 6ch s16 (a multiple of 6 keeps channels aligned).
    private static let inRingSamples = 48000 * 6
    /// Largest HAL buffer staged in one output callback (frames).
    private static let maxIOFrames = 8192

    let inDevice: AudioDeviceID
    let outDevice: AudioDeviceID
    /// 1-based first output channel (uses it and the next).
    let firstChannel: Int
    /// 1-based first input channel (captures it and the next 5 = the 5.1 bank).
    let firstInChannel: Int
    let bitrate: Int

    var prefill: Int {
        get { lock.lock(); defer { lock.unlock() }; return _prefill }
        set {
            lock.lock()
            let n = max(1, min(8, newValue))
            // A bigger buffer only exists once it has filled: pause for that,
            // unless clock drift already queued enough.
            if n != _prefill { _rebuffer = _playing && n > _prefill && qCount < n }
            _prefill = n
            lock.unlock()
        }
    }

    // Everything below `lock` is shared with the IO threads and the pump.
    private let lock = OSAllocatedUnfairLock()
    private var _prefill: Int
    private var _running = false
    private var _playing = false
    private var _rebuffer = false  // prefill was raised: refill at the next frame boundary
    private var _drops = 0
    private var _underruns = 0
    private var _inPeak: Float = 0 // max |sample| on input since last stats read
    private var _failure: String?  // static encoder error (pump stopped)
    // Encoded IEC frames: slots[qHead ..< qHead+qCount] (mod slotCount).
    private let slots: UnsafeMutablePointer<UInt8>
    private var qHead = 0
    private var qCount = 0
    // Frame being played out, copied off the queue so drops never touch it.
    private let curFrame: UnsafeMutablePointer<UInt8>
    private var curValid = false
    private var curPos = 0
    // 6ch s16 input ring; monotonically increasing sample counters.
    private let inRing: UnsafeMutablePointer<Int16>
    private var inWrite = 0
    private var inRead = 0
    /// Output callback staging (stereo s16), IO thread only.
    private let outScratch: UnsafeMutablePointer<Int16>

    private let inSignal = DispatchSemaphore(value: 0)
    private let pumps = DispatchGroup()

    // Main thread only (start/stop/isAlive).
    private var encoder: EncoderProcess?
    private var staticEnc: StaticEncoder?
    private var staticMode = false
    private var inProcID: AudioDeviceIOProcID?
    private var outProcID: AudioDeviceIOProcID?

    // Set in start() before the IOProcs exist; read-only afterwards.
    private var inFormats: [AudioStreamBasicDescription] = []
    private var outFormats: [AudioStreamBasicDescription] = []

    struct Stats {
        let fill: Int
        let maxBuf: Int
        let drops: Int
        let underruns: Int
        let playing: Bool
        /// 0…1 input peak over the last window (stuck at 0 = silence — check mic permission).
        let inPeak: Float
    }

    var stats: Stats {
        lock.lock()
        let s = Stats(fill: qCount, maxBuf: _prefill + 3, drops: _drops,
                      underruns: _underruns, playing: _playing, inPeak: _inPeak)
        _inPeak = 0
        lock.unlock()
        return s
    }

    var isAlive: Bool {
        lock.lock(); let r = _running, failed = _failure != nil; lock.unlock()
        guard r, !failed else { return false }
        if staticMode { return staticEnc != nil }
        guard let e = encoder else { return false }
        return e.isAlive
    }

    var lastEncoderError: String {
        lock.lock(); let f = _failure; lock.unlock()
        return f ?? encoder?.stderrLast ?? ""
    }

    /// Engine choice: static in-process encode by default (no pipes, no
    /// child); ZB77_SUBPROCESS=1 forces the ffmpeg-child path.
    static var forceSubprocess: Bool {
        ProcessInfo.processInfo.environment["ZB77_SUBPROCESS"] != nil
    }

    init(inDevice: AudioDeviceID, outDevice: AudioDeviceID,
         firstChannel: Int, firstInChannel: Int, bitrate: Int, prefill: Int) {
        self.inDevice = inDevice
        self.outDevice = outDevice
        self.firstChannel = max(1, firstChannel)
        self.firstInChannel = max(1, firstInChannel)
        self.bitrate = bitrate
        self._prefill = max(1, min(8, prefill))
        slots = .allocate(capacity: Self.slotCount * Self.frameBytes)
        curFrame = .allocate(capacity: Self.frameBytes)
        inRing = .allocate(capacity: Self.inRingSamples)
        outScratch = .allocate(capacity: Self.maxIOFrames * 2)
    }

    deinit {
        slots.deallocate()
        curFrame.deallocate()
        inRing.deallocate()
        outScratch.deallocate()
    }

    // MARK: - control

    func start() throws {
        if !Self.forceSubprocess, let se = try? StaticEncoder(bitrate: bitrate) {
            staticEnc = se
            staticMode = true
        } else {
            if !Self.forceSubprocess {
                NSLog("0B77: static encoder unavailable, falling back to ffmpeg child")
            }
            let enc = EncoderProcess(bitrate: bitrate)
            try enc.start()
            encoder = enc
            staticMode = false
        }
        lock.lock()
        _running = true
        _playing = false; _rebuffer = false; _drops = 0; _underruns = 0; _inPeak = 0; _failure = nil
        qHead = 0; qCount = 0; curValid = false; curPos = 0
        inWrite = 0; inRead = 0
        lock.unlock()

        inFormats = Self.streamFormats(of: inDevice, scope: kAudioDevicePropertyScopeInput)
        outFormats = Self.streamFormats(of: outDevice, scope: kAudioDevicePropertyScopeOutput)

        // Warn when devices aren't at 48 kHz (user fixes in Audio MIDI Setup, same as before).
        let inRate = DeviceManager.nominalSampleRate(inDevice)
        let outRate = DeviceManager.nominalSampleRate(outDevice)
        if inRate != 0, abs(inRate - Self.sampleRate) > 1 {
            NSLog("0B77: input device at %.0f Hz, want 48000 (set in Audio MIDI Setup)", inRate)
        }
        if outRate != 0, abs(outRate - Self.sampleRate) > 1 {
            NSLog("0B77: output device at %.0f Hz, want 48000 (set in Audio MIDI Setup)", outRate)
        }
        for f in outFormats where !Self.isFloat(f) && f.mBitsPerChannel != 16 {
            NSLog("0B77: output stream %u-bit int; bit-exact SPDIF wants float or s16 — check Audio MIDI Setup",
                  f.mBitsPerChannel)
        }

        // Pump thread (static path encodes inline; subprocess path pipes,
        // plus an unjoined reader that ends at ffmpeg EOF).
        let group = pumps
        if let se = staticEnc {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.staticPumpLoop(se)
                group.leave()
            }
        } else if let enc = encoder {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.writerLoop(enc)
                group.leave()
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.readerLoop(enc) }
        }

        // nil queue: blocks run directly on the HAL IO thread (real-time).
        // NOTE: outIOProcID comes first in this API.
        var inID: AudioDeviceIOProcID?
        var status = AudioDeviceCreateIOProcIDWithBlock(&inID, inDevice, nil) { [weak self] _, inData, _, _, _ in
            self?.handleInput(inData)
        }
        guard status == noErr, let inID else {
            stop()
            throw NSError(domain: "0B77", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Could not attach to input device (OSStatus \(status))"])
        }
        inProcID = inID

        var outID: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&outID, outDevice, nil) { [weak self] _, _, _, outData, _ in
            self?.handleOutput(outData)
        }
        guard status == noErr, let outID else {
            stop()
            throw NSError(domain: "0B77", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Could not attach to output device (OSStatus \(status))"])
        }
        outProcID = outID

        status = AudioDeviceStart(inDevice, inProcID)
        guard status == noErr else {
            stop()
            throw NSError(domain: "0B77", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "Could not start input device (OSStatus \(status))"])
        }
        status = AudioDeviceStart(outDevice, outProcID)
        if status != noErr {
            stop()
            throw NSError(domain: "0B77", code: 5,
                          userInfo: [NSLocalizedDescriptionKey: "Could not start output device (OSStatus \(status)). Is the sample rate 48 kHz?"])
        }
    }

    func stop() {
        lock.lock(); _running = false; lock.unlock()
        inSignal.signal()
        if let inProcID {
            AudioDeviceStop(inDevice, inProcID)
            AudioDeviceDestroyIOProcID(inDevice, inProcID)
            self.inProcID = nil
        }
        if let outProcID {
            AudioDeviceStop(outDevice, outProcID)
            AudioDeviceDestroyIOProcID(outDevice, outProcID)
            self.outProcID = nil
        }
        // Join the pump before tearing the encoder down. On a timeout leak
        // the encoder rather than close it under a running encode.
        let joined = pumps.wait(timeout: .now() + 2) == .success
        if !joined { NSLog("0B77: pump thread did not stop in time") }
        encoder?.stop()
        encoder = nil
        if joined { staticEnc?.close() }
        staticEnc = nil
    }

    // MARK: - pump threads (mirror _writer / _reader in ac3bridge.py)

    private func isRunning() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return _running
    }

    /// Copies up to `max` queued input samples (whole 6ch frames) into `dst`.
    /// `exact` = all-or-nothing. Returns the sample count taken.
    private func takeInput(_ dst: UnsafeMutablePointer<Int16>, max: Int, exact: Bool) -> Int {
        lock.lock(); let avail = inWrite - inRead; let r = inRead; lock.unlock()
        if exact, avail < max { return 0 }
        let n = Swift.min(avail, max)
        for k in 0..<n { dst[k] = inRing[(r + k) % Self.inRingSamples] }
        lock.lock(); inRead += n; lock.unlock()
        return n
    }

    private func pushFrame(_ frame: Data) {
        guard frame.count == Self.frameBytes else { return }
        frame.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            lock.lock()
            while qCount >= _prefill + 3 {
                qHead = (qHead + 1) % Self.slotCount
                qCount -= 1
                _drops += 1
            }
            let slot = (qHead + qCount) % Self.slotCount
            memcpy(slots + slot * Self.frameBytes, src.baseAddress!, Self.frameBytes)
            qCount += 1
            lock.unlock()
        }
    }

    private func writerLoop(_ enc: EncoderProcess) {
        let chunk = 48000 * 6 / 10
        var data = Data(count: chunk * 2)
        while isRunning() {
            _ = inSignal.wait(timeout: .now() + 0.2)
            let n = data.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
                takeInput(p.bindMemory(to: Int16.self).baseAddress!, max: chunk, exact: false)
            }
            guard n > 0 else { continue }
            do { try enc.stdinHandle.write(contentsOf: data.prefix(n * 2)) } catch { break }
        }
    }

    /// Static path: slice input into 1536-frame units, encode inline, queue
    /// complete IEC frames. No pipes, no reader thread.
    private func staticPumpLoop(_ se: StaticEncoder) {
        let unitSamples = StaticEncoder.pcmBytes / 2
        var unit = Data(count: StaticEncoder.pcmBytes)
        while isRunning() {
            _ = inSignal.wait(timeout: .now() + 0.2)
            while isRunning() {
                let n = unit.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
                    takeInput(p.bindMemory(to: Int16.self).baseAddress!, max: unitSamples, exact: true)
                }
                guard n == unitSamples else { break }
                do {
                    if let frame = try se.encode(unit) { pushFrame(frame) }
                } catch {
                    NSLog("0B77: static encode failed: %@", error.localizedDescription as NSString)
                    lock.lock(); _failure = error.localizedDescription; lock.unlock()
                    return
                }
            }
        }
    }

    private func readerLoop(_ enc: EncoderProcess) {
        while isRunning() {
            // readData autoreleases its buffer and this block runs for the
            // whole stream, so drain per frame (~190 KB/s otherwise).
            let full = autoreleasepool {
                let data = enc.stdoutHandle.readData(ofLength: Self.frameBytes)
                guard data.count == Self.frameBytes else { return false }  // ffmpeg exited
                pushFrame(data)
                return true
            }
            if !full { break }
        }
    }

    // MARK: - IOProcs (HAL IO thread: no allocation, no blocking)

    private func handleInput(_ inData: UnsafePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
        let off = firstInChannel - 1
        // Frame count: smallest buffer among the 6 captured channels.
        var frames = Int.max
        for ch in 0..<6 {
            if let loc = locate(off + ch, abl, inFormats), loc.frames < frames { frames = loc.frames }
        }
        guard frames != Int.max, frames > 0 else { return }

        let n = frames * 6
        lock.lock(); let w = inWrite; let space = Self.inRingSamples - (inWrite - inRead); lock.unlock()
        guard n <= space else { return }  // pump stalled: drop this block

        var peak: Float = 0
        for ch in 0..<6 {
            let loc = locate(off + ch, abl, inFormats)
            for i in 0..<frames {
                var v: Int16 = 0
                if let loc, let d = abl[loc.buf].mData {
                    v = Self.sampleAsS16(from: d, index: i * loc.stride + loc.sub,
                                         bytesPerSample: loc.bytesPerSample, isFloat: loc.isFloat)
                }
                let a = abs(Float(v)) / 32768.0
                if a > peak { peak = a }
                inRing[(w + i * 6 + ch) % Self.inRingSamples] = v
            }
        }
        lock.lock()
        inWrite += n
        if peak > _inPeak { _inPeak = peak }
        lock.unlock()
        inSignal.signal()
    }

    private func handleOutput(_ outData: UnsafeMutablePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(outData)
        // Shared device: only our pair carries data, every other channel silent.
        for b in abl {
            if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) }
        }
        let col = firstChannel - 1
        guard let left = locate(col, abl, outFormats) else { return }  // layout changed: silence
        let right = locate(col + 1, abl, outFormats)
        let frames = min(left.frames, Self.maxIOFrames)
        guard frames > 0 else { return }

        // Pull `frames` stereo s16 samples from the frame queue (zero-fill on underrun).
        let need = frames * 4
        let dst = UnsafeMutableRawPointer(outScratch)
        var got = 0
        lock.lock()
        if !_playing, qCount >= _prefill { _playing = true; _rebuffer = false }
        while _playing, got < need {
            if !curValid || curPos >= Self.frameBytes {
                if _rebuffer {
                    _rebuffer = false; _playing = false; curValid = false
                    break
                }
                if qCount > 0 {
                    memcpy(curFrame, slots + qHead * Self.frameBytes, Self.frameBytes)
                    qHead = (qHead + 1) % Self.slotCount
                    qCount -= 1
                    curValid = true; curPos = 0
                } else {
                    _playing = false; curValid = false; _underruns += 1
                    break
                }
            }
            let n = min(need - got, Self.frameBytes - curPos)
            memcpy(dst + got, curFrame + curPos, n)
            got += n; curPos += n
        }
        lock.unlock()
        if got < need { memset(dst + got, 0, need - got) }

        writeSide(0, to: left, abl, frames: frames)
        if let right { writeSide(1, to: right, abl, frames: frames) }
    }

    /// Staged stereo side (0 = L, 1 = R) -> its device channel.
    private func writeSide(_ side: Int, to loc: ChannelLoc,
                           _ abl: UnsafeMutableAudioBufferListPointer, frames: Int) {
        guard let d = abl[loc.buf].mData else { return }
        for i in 0..<min(frames, loc.frames) {
            let v = Int16(littleEndian: outScratch[i * 2 + side])
            Self.writeS16AsDeviceSample(v, to: d, index: i * loc.stride + loc.sub,
                                        bytesPerSample: loc.bytesPerSample, isFloat: loc.isFloat)
        }
    }

    // MARK: - format helpers

    /// Where a 0-based device channel lives in this callback's buffers. Uses
    /// each buffer's own channel count, so one interleaved stream, mono
    /// non-interleaved buffers and multi-stream devices all map correctly.
    private struct ChannelLoc {
        let buf: Int, sub: Int, stride: Int, frames: Int
        let bytesPerSample: Int, isFloat: Bool
    }

    private func locate(_ channel: Int, _ abl: UnsafeMutableAudioBufferListPointer,
                        _ formats: [AudioStreamBasicDescription]) -> ChannelLoc? {
        var base = 0
        for b in 0..<abl.count {
            let fmt = b < formats.count ? formats[b] : (formats.last ?? Self.fallbackFormat)
            var n = Int(abl[b].mNumberChannels)
            if n == 0 { n = max(1, Int(fmt.mChannelsPerFrame)) }
            if channel < base + n {
                let bps = max(1, Int(fmt.mBitsPerChannel) / 8)
                return ChannelLoc(buf: b, sub: channel - base, stride: n,
                                  frames: Int(abl[b].mDataByteSize) / (bps * n),
                                  bytesPerSample: bps, isFloat: Self.isFloat(fmt))
            }
            base += n
        }
        return nil
    }

    /// Sane default: 48 kHz float32 interleaved stereo.
    private static let fallbackFormat = AudioStreamBasicDescription(
        mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked,
        mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
        mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)

    private static func isFloat(_ f: AudioStreamBasicDescription) -> Bool {
        f.mFormatFlags & kLinearPCMFormatFlagIsFloat != 0
            || (f.mBitsPerChannel == 32 && f.mFormatFlags & kLinearPCMFormatFlagIsSignedInteger == 0)
    }

    /// IOProc buffer formats, one per stream (= one per AudioBuffer).
    private static func streamFormats(of device: AudioDeviceID,
                                      scope: AudioObjectPropertyScope) -> [AudioStreamBasicDescription] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams, mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        var formats: [AudioStreamBasicDescription] = []
        if AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 {
            var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
            if AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &streams) == noErr {
                for s in streams {
                    var faddr = AudioObjectPropertyAddress(
                        mSelector: kAudioStreamPropertyVirtualFormat,
                        mScope: kAudioObjectPropertyScopeGlobal,
                        mElement: kAudioObjectPropertyElementMain)
                    var fmt = AudioStreamBasicDescription()
                    var fsize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                    if AudioObjectGetPropertyData(s, &faddr, 0, nil, &fsize, &fmt) == noErr {
                        formats.append(fmt)
                    } else {
                        formats.append(fallbackFormat)
                    }
                }
            }
        }
        return formats.isEmpty ? [fallbackFormat] : formats
    }

    private static func sampleAsS16(from base: UnsafeMutableRawPointer, index: Int,
                                    bytesPerSample: Int, isFloat: Bool) -> Int16 {
        let p = base.advanced(by: index * bytesPerSample)
        if isFloat, bytesPerSample == 4 {
            // Same 1/32768 scale the encoder divides by, rounded: float
            // carrying s16 content round-trips exactly.
            let f = p.load(as: Float.self)
            guard !f.isNaN else { return 0 }
            // Clamp as float: Int() traps on infinity and huge values.
            return Int16(max(-32768, min(32767, (f * 32768).rounded())))
        } else if bytesPerSample == 2 {
            return Int16(littleEndian: p.load(as: Int16.self))
        } else if bytesPerSample == 4 {
            return Int16((Int32(littleEndian: p.load(as: Int32.self))) >> 16)
        }
        return 0
    }

    private static func writeS16AsDeviceSample(_ v: Int16, to base: UnsafeMutableRawPointer,
                                               index: Int, bytesPerSample: Int, isFloat: Bool) {
        let p = base.advanced(by: index * bytesPerSample)
        if isFloat, bytesPerSample == 4 {
            p.storeBytes(of: Float(v) / 32768.0, as: Float.self)
        } else if bytesPerSample == 2 {
            p.storeBytes(of: v.littleEndian, as: Int16.self)
        } else if bytesPerSample == 4 {
            p.storeBytes(of: (Int32(v) << 16).littleEndian, as: Int32.self)
        }
    }
}
