// Unified full-duplex audio I/O using CoreAudio VoiceProcessingIO (VPIO).
// A single AudioUnit handles microphone capture + speaker playback, giving the
// system echo canceller a real reference signal so the user can talk over
// cncontrol's speech (barge-in) without cncontrol hearing itself.

import AudioToolbox
import Foundation
import Darwin

final class VoiceAudioIO {
    static let sampleRate: Double = 48000
    static let maxFrames = 4096
    private static let outputCapacity = 48000 * 20  // 20 seconds of float samples

    /// Called on the realtime audio thread with mono 48 kHz float samples.
    var onInput: ((UnsafePointer<Float>, Int) -> Void)?

    private var unit: AudioUnit?
    private var running = false
    private var scratch: UnsafeMutablePointer<Float>

    private let lock = NSLock()
    private var outputRing = [Float](repeating: 0, count: VoiceAudioIO.outputCapacity)
    private var readIndex = 0
    private var writeIndex = 0
    private var available = 0

    init() {
        scratch = UnsafeMutablePointer<Float>.allocate(capacity: VoiceAudioIO.maxFrames)
        scratch.initialize(repeating: 0, count: VoiceAudioIO.maxFrames)
    }

    deinit {
        stop()
        scratch.deallocate()
    }

    func start() throws {
        if running { return }
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_VoiceProcessingIO,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw NSError(domain: "cncontrol", code: 20,
                          userInfo: [NSLocalizedDescriptionKey: "找不到系统音频处理组件 VoiceProcessingIO"])
        }
        var instance: AudioUnit?
        var status = AudioComponentInstanceNew(component, &instance)
        guard status == noErr, let au = instance else {
            throw NSError(domain: "cncontrol", code: 21,
                          userInfo: [NSLocalizedDescriptionKey: "创建音频组件失败：\(status)"])
        }
        unit = au

        do {
            var enable: UInt32 = 1
            status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO,
                                          kAudioUnitScope_Input, 1, &enable,
                                          UInt32(MemoryLayout<UInt32>.size))
            guard status == noErr else { throw audioError("启用麦克风输入失败", status) }
            status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO,
                                          kAudioUnitScope_Output, 0, &enable,
                                          UInt32(MemoryLayout<UInt32>.size))
            guard status == noErr else { throw audioError("启用扬声器输出失败", status) }

            var format = AudioStreamBasicDescription(
                mSampleRate: VoiceAudioIO.sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 32,
                mReserved: 0)
            status = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat,
                                          kAudioUnitScope_Output, 1, &format,
                                          UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
            guard status == noErr else { throw audioError("设置麦克风音频格式失败", status) }
            status = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat,
                                          kAudioUnitScope_Input, 0, &format,
                                          UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
            guard status == noErr else { throw audioError("设置扬声器音频格式失败", status) }

            var maxSlice: UInt32 = UInt32(VoiceAudioIO.maxFrames)
            AudioUnitSetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice,
                                 kAudioUnitScope_Global, 0, &maxSlice,
                                 UInt32(MemoryLayout<UInt32>.size))

            let ref = Unmanaged.passUnretained(self).toOpaque()
            var inputCB = AURenderCallbackStruct(
                inputProc: { refCon, flags, timestamp, bus, frames, ioData in
                    let me = Unmanaged<VoiceAudioIO>.fromOpaque(refCon).takeUnretainedValue()
                    return me.handleInput(flags, timestamp, bus, frames, ioData)
                },
                inputProcRefCon: ref)
            status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_SetInputCallback,
                                          kAudioUnitScope_Global, 1, &inputCB,
                                          UInt32(MemoryLayout<AURenderCallbackStruct>.size))
            guard status == noErr else { throw audioError("设置麦克风回调失败", status) }

            var outputCB = AURenderCallbackStruct(
                inputProc: { refCon, flags, timestamp, bus, frames, ioData in
                    let me = Unmanaged<VoiceAudioIO>.fromOpaque(refCon).takeUnretainedValue()
                    return me.handleOutput(flags, timestamp, bus, frames, ioData)
                },
                inputProcRefCon: ref)
            status = AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback,
                                          kAudioUnitScope_Input, 0, &outputCB,
                                          UInt32(MemoryLayout<AURenderCallbackStruct>.size))
            guard status == noErr else { throw audioError("设置扬声器回调失败", status) }

            status = AudioUnitInitialize(au)
            guard status == noErr else { throw audioError("初始化全双工音频失败", status) }
            clearOutput()
            status = AudioOutputUnitStart(au)
            guard status == noErr else {
                AudioUnitUninitialize(au)
                throw audioError("启动全双工音频失败", status)
            }
            running = true
        } catch {
            if let u = unit {
                AudioUnitUninitialize(u)
                AudioComponentInstanceDispose(u)
            }
            unit = nil
            throw error
        }
    }

    private func audioError(_ message: String, _ status: OSStatus) -> NSError {
        NSError(domain: "cncontrol", code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "\(message)（\(status)）"])
    }

    func stop() {
        guard let au = unit else { return }
        AudioOutputUnitStop(au)
        AudioUnitUninitialize(au)
        AudioComponentInstanceDispose(au)
        unit = nil
        running = false
        clearOutput()
    }

    func enqueueOutput(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let capacity = VoiceAudioIO.outputCapacity
        lock.lock()
        for sample in samples {
            if available >= capacity { break }
            outputRing[writeIndex] = sample
            writeIndex += 1
            if writeIndex == capacity { writeIndex = 0 }
            available += 1
        }
        lock.unlock()
    }

    func clearOutput() {
        lock.lock()
        readIndex = 0
        writeIndex = 0
        available = 0
        lock.unlock()
    }

    private func handleInput(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                             _ timestamp: UnsafePointer<AudioTimeStamp>,
                             _ bus: UInt32,
                             _ frames: UInt32,
                             _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let au = unit, Int(frames) <= VoiceAudioIO.maxFrames else { return noErr }
        let abl = AudioBufferList.allocate(maximumBuffers: 1)
        abl[0] = AudioBuffer(mNumberChannels: 1,
                             mDataByteSize: frames * UInt32(MemoryLayout<Float>.size),
                             mData: UnsafeMutableRawPointer(scratch))
        let status = AudioUnitRender(au, flags, timestamp, 1, frames, abl.unsafeMutablePointer)
        if status == noErr, let callback = onInput {
            callback(scratch, Int(frames))
        }
        return status == noErr ? noErr : status
    }

    private func handleOutput(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                              _ timestamp: UnsafePointer<AudioTimeStamp>,
                              _ bus: UInt32,
                              _ frames: UInt32,
                              _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let ioData = ioData else { return noErr }
        let abl = UnsafeMutableAudioBufferListPointer(ioData)
        guard abl.count > 0, let mData = abl[0].mData else { return noErr }
        let dst = mData.assumingMemoryBound(to: Float.self)
        let count = Int(frames)
        let capacity = VoiceAudioIO.outputCapacity
        var copied = 0
        lock.lock()
        while copied < count && available > 0 {
            dst[copied] = outputRing[readIndex]
            readIndex += 1
            if readIndex == capacity { readIndex = 0 }
            available -= 1
            copied += 1
        }
        lock.unlock()
        if copied < count {
            memset(dst + copied, 0, (count - copied) * MemoryLayout<Float>.size)
        }
        return noErr
    }
}
