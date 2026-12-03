import AVFAudio
import Foundation
import Testing
@testable import ClaudeCallKit

@Suite struct WireProtocolTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try JSONEncoder().encode(value)
        #expect(try JSONDecoder().decode(T.self, from: data) == value)
    }

    @Test func sessionInfoRoundTrip() throws {
        try roundTrip([SessionInfo(id: "a", project: "proj 2", busy: true, pending: 3)])
        let json = #"[{"id":"x","project":"p","busy":false,"pending":0}]"#
        let decoded = try JSONDecoder().decode([SessionInfo].self, from: Data(json.utf8))
        #expect(decoded == [SessionInfo(id: "x", project: "p", busy: false, pending: 0)])
    }

    @Test func voipPayloadRoundTrip() throws {
        try roundTrip(VoIPPushPayload(session: "s", project: "p"))
    }

    @Test func relayMessagesRoundTrip() throws {
        try roundTrip(RelayMessage.caption(speaker: .user, text: "こんにちは"))
        try roundTrip(RelayMessage.flush)
        try roundTrip(RelayMessage.permission(requestId: "abcde", toolName: "Bash", description: "d", inputPreview: "ls"))
        try roundTrip(RelayMessage.permissionClosed(requestId: "abcde"))
    }

    @Test func relayMessageJSONShape() throws {
        let data = try JSONEncoder().encode(RelayMessage.flush)
        #expect(String(decoding: data, as: UTF8.self) == #"{"type":"flush"}"#)
    }

    @Test func watchMessageRoundTrip() throws {
        try roundTrip(WatchMessage.permissionDecision(requestId: "abcde", behavior: .allow))
        try roundTrip(WatchMessage.permissionDecision(requestId: "abcde", behavior: .deny))
    }

    @Test func unknownMessageTypeIsRejected() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(RelayMessage.self, from: Data(#"{"type":"nope"}"#.utf8))
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(WatchMessage.self, from: Data(#"{"type":"nope"}"#.utf8))
        }
    }

    @Test func requestIDValidation() {
        for ok in ["abcde", "zzzzz", "mnopq"] { #expect(PermissionRequestID.isValid(ok), "\(ok)") }
        for bad in ["", "abcd", "abcdef", "abcle", "ABCDE", "abcd1", "abcd ", "abcd\n", "あいうえお", "abcd-"] {
            #expect(!PermissionRequestID.isValid(bad), "\(bad)")
        }
    }

    @Test func pcmWireFormat() {
        let f = PCM.wireFormat
        #expect(f.sampleRate == 16_000)
        #expect(f.channelCount == 1)
        #expect(f.commonFormat == .pcmFormatInt16)
    }

    @Test func pcmBytesAreLittleEndian() throws {
        let data = Data([0x01, 0x00, 0xFF, 0x7F, 0x00, 0x80])
        let buffer = try PCM.buffer(from: data)
        #expect(buffer.frameLength == 3)
        let s = buffer.int16ChannelData![0]
        #expect([s[0], s[1], s[2]] == [1, Int16.max, Int16.min])
        #expect(try PCM.data(from: buffer) == data)
    }

    @Test func pcmRejectsOddByteCount() {
        #expect(throws: PCMError.self) { try PCM.buffer(from: Data([1, 2, 3])) }
    }

    @Test func float32At22050ConvertsTo16kInt16() throws {
        let rate = 22_050.0
        let frames = AVAudioFrameCount(rate) // 1 秒
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let p = buffer.floatChannelData![0]
        for i in 0..<Int(frames) { p[i] = 0.5 * sinf(2 * .pi * 440 * Float(i) / Float(rate)) }
        let data = try PCM.data(from: buffer)
        let samples = data.count / 2
        #expect(abs(samples - 16_000) < 200)
        let back = try PCM.buffer(from: data, format: format)
        let peak = (0..<Int(back.frameLength)).map { abs(back.floatChannelData![0][$0]) }.max() ?? 0
        #expect(peak > 0.4 && peak < 0.6)
        let rt = Double(back.frameLength) / rate
        #expect(abs(rt - 1.0) < 0.05)
    }
}
