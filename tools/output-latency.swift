// Run with swift tools/output-latency.swift. Reads only the default output.
import CoreAudio
import Foundation

struct QueryError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                 _ initial: T, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> T {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutableBytes(of: &value) {
        AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0.baseAddress!)
    }
    guard status == noErr, size == MemoryLayout<T>.size else {
        throw QueryError("Core Audio property \(selector), status \(status)")
    }
    return value
}

func outputStreams(_ device: AudioDeviceID) throws -> [AudioStreamID] {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                             mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
    var size: UInt32 = 0
    let stride = UInt32(MemoryLayout<AudioStreamID>.stride)
    guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
          size > 0, size % stride == 0 else { throw QueryError("出力ストリームがありません") }
    var streams = [AudioStreamID](repeating: 0, count: Int(size / stride))
    let status = streams.withUnsafeMutableBytes {
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0.baseAddress!)
    }
    guard status == noErr else { throw QueryError("出力ストリームの取得に失敗しました (\(status))") }
    return Array(streams.prefix(Int(size / stride)))
}

func report() throws {
    let id = try property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID(0))
    guard id != kAudioObjectUnknown else { throw QueryError("既定の出力を取得できません") }
    let name = try property(id, kAudioObjectPropertyName, Optional<Unmanaged<CFString>>.none)
    let label = name?.takeRetainedValue() as String? ?? "出力 \(id)"
    let rate = try property(id, kAudioDevicePropertyNominalSampleRate, 0.0)
    guard rate > 0 else { throw QueryError("サンプルレートが不明です") }
    func duration(_ frames: UInt32) -> String {
        String(format: "%u frames (%.2f ms)", frames, Double(frames) * 1000 / rate)
    }
    print("\(label) @ \(rate) Hz")
    let output = kAudioObjectPropertyScopeOutput
    let device = try property(id, kAudioDevicePropertyLatency, UInt32(0), scope: output)
    for stream in try outputStreams(id) {
        let delay = try property(stream, kAudioStreamPropertyLatency, UInt32(0))
        print("出力経路の申告値 (機器 \(device) + ストリーム \(delay)) = \(duration(device + delay))")
    }
    if let buffer = try? property(id, kAudioDevicePropertyBufferFrameSize, UInt32(0)) {
        print("現在の I/O バッファ 1 回分 = \(duration(buffer))")
    }
    if let safety = try? property(id, kAudioDevicePropertySafetyOffset, UInt32(0), scope: output) {
        print("安全オフセット = \(duration(safety))")
    }
    print("これらは Core Audio の設定・申告値です。打鍵から発音までの実測値ではありません。")
}

do { try report() } catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
