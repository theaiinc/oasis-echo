import AVFoundation
import CoreAudio
import Foundation

enum SystemAudioCaptureError: LocalizedError {
    case unsupportedOS
    case coreAudio(String, OSStatus)
    case badFormat

    var errorDescription: String? {
        switch self {
        case .unsupportedOS:
            return "Capturing call audio needs macOS 14.2 or later."
        case .coreAudio(let step, let status):
            return "Couldn't capture call audio (\(step) failed, OSStatus \(status))."
        case .badFormat:
            return "Couldn't capture call audio (unsupported tap format)."
        }
    }
}

/// Captures what the Mac is playing (the other side of a Zoom / Meet /
/// Teams call) through a Core Audio process tap, macOS 14.2+.
///
/// A mono global tap excluding our own process feeds a private aggregate
/// device; its IO proc hands buffers to `onBuffer` on a private queue. The
/// buffers wrap Core Audio memory (no copy), so consume them synchronously.
///
/// Permission: the first start prompts for "System Audio Recording"
/// (NSAudioCaptureUsageDescription). If it's denied the tap still starts but
/// delivers silence — there's no public API to query that grant — so callers
/// should watch for signal rather than trust a successful start. Like the
/// other TCC grants, ad-hoc rebuilds can invalidate it (see AGENTS.md).
final class SystemAudioCapture: @unchecked Sendable {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "oasis.echo.system-audio", qos: .userInitiated)
    private(set) var format: AVAudioFormat?

    static var isSupported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        guard #available(macOS 14.2, *) else { throw SystemAudioCaptureError.unsupportedOS }
        guard ioProcID == nil else { return }
        do {
            try startTap(onBuffer: onBuffer)
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let ioProcID {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            self.ioProcID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                AudioHardwareDestroyProcessTap(tapID)
            }
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        format = nil
    }

    @available(macOS 14.2, *)
    private func startTap(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        // Exclude ourselves so Echo's own TTS never lands in the meeting.
        let own = CoreAudioProcesses.objectID(forPID: getpid())
        let desc = CATapDescription(monoGlobalTapButExcludeProcesses: own.map { [$0] } ?? [])
        desc.uuid = UUID()
        desc.name = "Oasis Echo meeting"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(desc, &tap), "create process tap")
        tapID = tap

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        try check(AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &asbd), "read tap format")
        guard let fmt = AVAudioFormat(streamDescription: &asbd) else {
            throw SystemAudioCaptureError.badFormat
        }
        format = fmt

        let outputUID = try Self.defaultOutputDeviceUID()
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Oasis Echo Meeting Tap",
            kAudioAggregateDeviceUIDKey: "ai.oasis.echo.meeting-tap.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: desc.uuid.uuidString,
            ]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &agg), "create aggregate device")
        aggregateID = agg

        var procID: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, agg, queue) { _, input, _, _, _ in
            guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, bufferListNoCopy: input, deallocator: nil),
                  buf.frameLength > 0 else { return }
            onBuffer(buf)
        }, "create IO proc")
        ioProcID = procID
        try check(AudioDeviceStart(agg, procID), "start aggregate device")
    }

    private static func defaultOutputDeviceUID() throws -> String {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        try check(
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device),
            "find output device"
        )
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        addr.mSelector = kAudioDevicePropertyDeviceUID
        try check(AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &uid), "read output device UID")
        guard let uid else { throw SystemAudioCaptureError.coreAudio("read output device UID", -1) }
        return uid.takeRetainedValue() as String
    }
}

private func check(_ status: OSStatus, _ step: String) throws {
    guard status == noErr else { throw SystemAudioCaptureError.coreAudio(step, status) }
}

/// Core Audio's per-process view (macOS 14+): which processes are using
/// audio input right now, used for meeting detection.
enum CoreAudioProcesses {
    struct InputUser: Equatable {
        let pid: pid_t
        let bundleID: String
    }

    static func objectID(forPID pid: pid_t) -> AudioObjectID? {
        guard #available(macOS 14.0, *) else { return nil }
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr,
            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object
        )
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    /// Processes other than us that currently have audio input running.
    static func inputUsers() -> [InputUser] {
        guard #available(macOS 14.0, *) else { return [] }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &objects) == noErr else { return [] }

        let ownPID = getpid()
        var users: [InputUser] = []
        for object in objects {
            var running: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            addr.mSelector = kAudioProcessPropertyIsRunningInput
            guard AudioObjectGetPropertyData(object, &addr, 0, nil, &runningSize, &running) == noErr,
                  running != 0 else { continue }

            var pid: pid_t = -1
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            addr.mSelector = kAudioProcessPropertyPID
            guard AudioObjectGetPropertyData(object, &addr, 0, nil, &pidSize, &pid) == noErr,
                  pid != ownPID else { continue }

            var bundle: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            addr.mSelector = kAudioProcessPropertyBundleID
            let bundleID: String
            if AudioObjectGetPropertyData(object, &addr, 0, nil, &bundleSize, &bundle) == noErr, let bundle {
                bundleID = bundle.takeRetainedValue() as String
            } else {
                bundleID = ""
            }
            users.append(InputUser(pid: pid, bundleID: bundleID))
        }
        return users
    }
}
