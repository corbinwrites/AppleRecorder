import Foundation
import CoreAudio
import AVFoundation
import Darwin
import Core

public enum CaptureError: Error, Sendable, Equatable {
    case osStatus(String, Int32)
    case noFormat
    case deviceNotFound
}

@inline(__always)
private func checkOSStatus(_ what: String, _ status: OSStatus) throws {
    if status != noErr {
        throw CaptureError.osStatus(what, status)
    }
}

public final class TapSession: @unchecked Sendable {
    public let ring: RingBuffer
    public private(set) var sampleRate: Double = 48_000
    public private(set) var channels = 1
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let firstHost = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
    private let queue = DispatchQueue(label: "AppleRecorder.tap.io", qos: .userInteractive)

    public var firstHostTime: UInt64 { firstHost.pointee }

    public init(processObjectIDs: [UInt32], ringSeconds: Double = 10) throws {
        guard !processObjectIDs.isEmpty else { throw CaptureError.deviceNotFound }
        firstHost.initialize(to: 0)
        ring = RingBuffer(capacity: Int(48_000 * 2 * ringSeconds))

        let desc = CATapDescription(monoMixdownOfProcesses: processObjectIDs.map { AudioObjectID($0) })
        desc.uuid = UUID()
        desc.muteBehavior = .unmuted
        desc.isPrivate = true

        do {
            try checkOSStatus("CreateProcessTap", AudioHardwareCreateProcessTap(desc, &tapID))

            var fmt = AudioStreamBasicDescription()
            var sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            try checkOSStatus("TapFormat", AudioObjectGetPropertyData(tapID, &addr, 0, nil, &sz, &fmt))
            if fmt.mSampleRate > 0 { sampleRate = fmt.mSampleRate }
            if fmt.mChannelsPerFrame > 0 { channels = Int(fmt.mChannelsPerFrame) }

            let outUID = try Self.defaultOutputDeviceUID()
            let dict: [String: Any] = [
                kAudioAggregateDeviceNameKey: "AppleRecorder Tap",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceMainSubDeviceKey: outUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: desc.uuid.uuidString
                ]]
            ]
            try checkOSStatus("CreateAggregate", AudioHardwareCreateAggregateDevice(dict as CFDictionary, &aggID))
        } catch {
            stop()
            firstHost.deallocate()
            throw error
        }
    }

    public func start() throws {
        let block = makeTapIOBlock(ring: ring, firstHostTime: firstHost)
        try checkOSStatus("CreateIOProc", AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, queue, block))
        try checkOSStatus("DeviceStart", AudioDeviceStart(aggID, procID))
    }

    public func stop() {
        if let p = procID {
            AudioDeviceStop(aggID, p)
            AudioDeviceDestroyIOProcID(aggID, p)
            procID = nil
        }
        if aggID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggID)
            aggID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    deinit {
        stop()
        firstHost.deallocate()
    }

    private static func defaultOutputDeviceUID() throws -> String {
        var devID = AudioObjectID(kAudioObjectUnknown)
        var sz = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        try checkOSStatus("DefaultOutputDevice", AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &sz, &devID
        ))
        guard devID != kAudioObjectUnknown else { throw CaptureError.deviceNotFound }

        var uidRef: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        try checkOSStatus("DeviceUID", AudioObjectGetPropertyData(devID, &uidAddr, 0, nil, &uidSize, &uidRef))
        guard let cfUID = uidRef?.takeRetainedValue() else { throw CaptureError.deviceNotFound }
        return cfUID as String
    }
}

public final class MicSession: @unchecked Sendable {
    public let ring: RingBuffer
    public private(set) var sampleRate: Double = 48_000
    public private(set) var channels = 1
    private let engine = AVAudioEngine()
    private let firstHost = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
    private var tapInstalled = false

    public var firstHostTime: UInt64 { firstHost.pointee }

    public init(deviceID: AudioDeviceID? = nil, ringSeconds: Double = 10) throws {
        firstHost.initialize(to: 0)

        let inputNode = engine.inputNode
        if var devID = deviceID, let unit = inputNode.audioUnit {
            let status = AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                ring = RingBuffer(capacity: 1)
                firstHost.deallocate()
                throw CaptureError.osStatus("MicSelectDevice", status)
            }
        }

        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            ring = RingBuffer(capacity: 1)
            firstHost.deallocate()
            throw CaptureError.noFormat
        }

        sampleRate = inputFormat.sampleRate
        channels = Int(inputFormat.channelCount)
        ring = RingBuffer(capacity: Int(sampleRate * Double(channels) * ringSeconds))

        let ringRef = ring
        let firstHostPtr = firstHost
        let channelCount = channels
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, when in
            if firstHostPtr.pointee == 0 {
                firstHostPtr.pointee = when.hostTime
            }
            guard let channelData = buffer.floatChannelData else { return }
            let frames = Int(buffer.frameLength)
            if channelCount == 1 {
                _ = ringRef.write(from: channelData[0], count: frames)
            } else {
                // Downmix multi-channel hardware input to mono or interleave
                var mono = [Float](repeating: 0, count: frames)
                let scale = 1.0 / Float(channelCount)
                for c in 0..<channelCount {
                    let src = channelData[c]
                    for i in 0..<frames {
                        mono[i] += src[i] * scale
                    }
                }
                mono.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress {
                        _ = ringRef.write(from: base, count: frames)
                    }
                }
            }
        }
        if channelCount > 1 {
            channels = 1
        }
        tapInstalled = true
    }

    public func start() throws {
        try engine.start()
    }

    public func stop() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning {
            engine.stop()
        }
    }

    deinit {
        stop()
        firstHost.deallocate()
    }
}

public struct AudioInputDevice: Sendable, Equatable, Identifiable {
    public var id: UInt32
    public var name: String

    public init(id: UInt32, name: String) {
        self.id = id
        self.name = name
    }
}

public enum AudioInputDeviceEnumerator {
    public static func list() -> [AudioInputDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size
        ) == noErr, size > 0 else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var deviceIDs = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceIDs
        ) == noErr else {
            return []
        }

        return deviceIDs.compactMap { devID in
            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(devID, &streamAddr, 0, nil, &streamSize) == noErr,
                  streamSize > 0 else {
                return nil
            }
            let rawPtr = UnsafeMutableRawPointer.allocate(
                byteCount: Int(streamSize),
                alignment: MemoryLayout<AudioBufferList>.alignment
            )
            defer { rawPtr.deallocate() }
            let listPtr = rawPtr.assumingMemoryBound(to: AudioBufferList.self)
            guard AudioObjectGetPropertyData(devID, &streamAddr, 0, nil, &streamSize, listPtr) == noErr else {
                return nil
            }
            let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
            let inputChannels = buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
            guard inputChannels > 0 else { return nil }

            var nameRef: Unmanaged<CFString>?
            var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var nameAddr = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let name: String
            if AudioObjectGetPropertyData(devID, &nameAddr, 0, nil, &nameSize, &nameRef) == noErr,
               let cfName = nameRef?.takeRetainedValue() {
                name = cfName as String
            } else {
                name = "Input \(devID)"
            }
            return AudioInputDevice(id: devID, name: name)
        }
    }
}

public enum AudioProcessEnumerator {
    public static func list() -> [AudioProcessInfo] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size
        ) == noErr, size > 0 else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var objectIDs = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &objectIDs
        ) == noErr else {
            return []
        }

        return objectIDs.compactMap { objID in
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(objID, &pidAddr, 0, nil, &pidSize, &pid) == noErr else {
                return nil
            }

            var bundleID: String?
            var bundleRef: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var bundleAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectGetPropertyData(objID, &bundleAddr, 0, nil, &bundleSize, &bundleRef) == noErr,
               let cfBundle = bundleRef?.takeRetainedValue() {
                bundleID = cfBundle as String
            }

            var running: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            var runningAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectGetPropertyData(objID, &runningAddr, 0, nil, &runningSize, &running)

            var pathBuffer = [UInt8](repeating: 0, count: 4096)
            let pathLen = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            let execPath = pathLen > 0 ? String(decoding: pathBuffer.prefix(Int(pathLen)), as: UTF8.self) : nil

            return AudioProcessInfo(
                objectID: objID,
                pid: pid,
                bundleID: bundleID,
                executablePath: execPath,
                isRunningOutput: running != 0
            )
        }
    }
}
