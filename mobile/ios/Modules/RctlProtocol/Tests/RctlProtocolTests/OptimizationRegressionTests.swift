import Foundation
import Testing
@testable import RctlProtocol

@Suite("RctlProtocol optimization regressions")
struct OptimizationRegressionTests {
    @Test("ControlMessage fast encode/decode matches JSONEncoder/JSONDecoder across edge cases")
    func controlMessageFastPathParity() throws {
        let cases: [ControlMessage] = [
            .touch(phase: 0, finger: 0, x: 0, y: 0),
            .touch(phase: 1, finger: 5, x: 0.125, y: 0.875),
            .touch(phase: 2, finger: 10, x: 1, y: 1),
            .touch(phase: 1, finger: 3, x: -0.0, y: 0.3333333333333333),
            .touch(phase: 1, finger: 2, x: 1e-7, y: 0.9999999999999999),
            .key(page: 0, usage: 0, down: false),
            .key(page: 7, usage: 0xe1, down: true),
            .key(page: 65_535, usage: 65_535, down: true),
            .keyTap(page: 7, usage: 40),
            .keyTap(page: 12, usage: 0x00ea),
        ]
        let referenceDecoder = JSONDecoder()
        let referenceEncoder = JSONEncoder()
        for message in cases {
            let fastEncoded = try WireJSON.encode(message)
            let refEncoded = try WireJSON.encode(message, using: referenceEncoder)
            #expect(try referenceDecoder.decode(ControlMessage.self, from: fastEncoded) == message)
            #expect(try WireJSON.decode(ControlMessage.self, from: fastEncoded) == message)
            #expect(try WireJSON.decode(ControlMessage.self, from: refEncoded) == message)
        }

        // Future fields (including nested objects and escaped strings) must decode cleanly.
        let withFuture = Data(#"{"t":"t","p":1,"i":2,"x":0.5,"y":0.25,"extra":"hello","nested":{"a":[1,true,null]}}"#.utf8)
        #expect(try WireJSON.decode(ControlMessage.self, from: withFuture) == .touch(phase: 1, finger: 2, x: 0.5, y: 0.25))

        let withScientific = Data(#"{"t":"t","p":1,"i":0,"x":1e-5,"y":5.0e-1}"#.utf8)
        #expect(try WireJSON.decode(ControlMessage.self, from: withScientific) == .touch(phase: 1, finger: 0, x: 1e-5, y: 0.5))

        // Invalid UTF-8 in decoded fields and malformed JSON must fail closed.
        var badUTF8 = Data(#"{"t":""#.utf8)
        badUTF8.append(contentsOf: [0xFF, 0xFE, 0x22, 0x7D])
        #expect(throws: (any Error).self) {
            try WireJSON.decode(ControlMessage.self, from: badUTF8)
        }
        for malformed in [
            #"{"t":"t","p":1,"i":0,"x":1..2,"y":0.5}"#,
            #"{"t":"t","p":01,"i":0,"x":0.5,"y":0.5}"#,
            #"{"t":"t","p":1,"i":0,"x":0.5,"y":0.5} trailing"#,
            #"{"t":"t","p":-1,"i":0,"x":0.5,"y":0.5}"#,
            #"{"t":"k","pg":7,"u":40,"d":3}"#,
        ] {
            #expect(throws: (any Error).self, "Expected rejection for \(malformed)") {
                try WireJSON.decode(ControlMessage.self, from: Data(malformed.utf8))
            }
        }
    }

    @Test("RemoteStateMessage fast encode/decode matches contract")
    func remoteStateFastPathParity() throws {
        for orientation in 1...4 {
            let msg = RemoteStateMessage(orientation: orientation)
            let data = try WireJSON.encode(msg)
            #expect(try JSONDecoder().decode(RemoteStateMessage.self, from: data) == msg)
            #expect(try WireJSON.decode(RemoteStateMessage.self, from: data) == msg)
        }
        let withFuture = Data(#"{"v":1,"orientation":2,"future":true,"extra":"ok"}"#.utf8)
        #expect(try WireJSON.decode(RemoteStateMessage.self, from: withFuture) == RemoteStateMessage(orientation: 2))
        #expect(throws: WireValidationError.invalidField("state.orientation")) {
            try WireJSON.encode(RemoteStateMessage(orientation: 5))
        }
        #expect(throws: WireValidationError.invalidField("state.version")) {
            try WireJSON.encode(RemoteStateMessage(version: 2, orientation: 1))
        }
    }

    @Test("SignalingMessage fast encode/decode preserves escapes, CRLF, and unicode")
    func signalingFastPathParity() throws {
        let messages: [SignalingMessage] = [
            .offer(sdp: "v=0\r\no=- 123 2 IN IP4 127.0.0.1\r\na=fmtp:96 \"quoted\"\\slash\t\u{0007}\r\n"),
            .answer(sdp: "v=0\r\ns=rctl-answer\r\n"),
            .candidate(candidate: "candidate:1 1 udp 2122260223 192.168.1.2 50000 typ host", mid: "0"),
            .candidate(candidate: "candidate:unicode-\u{00e9}", mid: ""),
            .ready([WireICEServer(urls: ["stun:stun.example:3478"], username: "u", credential: "c")]),
        ]
        let decoder = JSONDecoder()
        for msg in messages {
            let encoded = try WireJSON.encode(msg)
            #expect(try decoder.decode(SignalingMessage.self, from: encoded) == msg)
            #expect(try WireJSON.decode(SignalingMessage.self, from: encoded) == msg)
        }
        // Reject invalid UTF-8 inside candidate fast path
        var badUTF8 = Data(#"{"kind":"candidate","payload":{"candidate":"abc"#.utf8)
        badUTF8.append(contentsOf: [0xFF, 0x22, 0x2C])
        badUTF8.append(Data(#""mid":"0"}}"#.utf8))
        #expect(throws: (any Error).self) {
            try WireJSON.decode(SignalingMessage.self, from: badUTF8)
        }
    }

    @Test("Fast decoders match JSONDecoder on duplicate known keys and overflowing unknown numbers")
    func duplicateKeyAndOverflowParity() throws {
        let refDecoder = JSONDecoder()

        let controlDupes = [
            #"{"t":"t","p":1,"p":2,"i":0,"x":0.5,"y":0.5}"#,
            #"{"t":"t","p":1,"i":0,"i":3,"x":0.5,"y":0.5}"#,
            #"{"t":"t","p":1,"i":0,"x":0.25,"x":0.75,"y":0.5}"#,
            #"{"t":"t","p":1,"i":0,"x":0.5,"y":0.25,"y":0.75}"#,
            #"{"t":"k","pg":7,"pg":12,"u":40,"d":1}"#,
            #"{"t":"k","pg":7,"u":40,"u":41,"d":1}"#,
            #"{"t":"k","pg":7,"u":40,"d":1,"d":0}"#,
            #"{"t":"t","p":1,"i":0,"x":0.5,"y":0.5,"t":"k"}"#,
        ]
        // Inject an escaped unknown key to force the slow JSONDecoder path and assert
        // paired equivalence against the plain input (without escaped key).
        func withForcedFallback(_ json: String) -> String {
            precondition(json.hasSuffix("}"))
            return String(json.dropLast()) + #","z":"\u0041"}"#
        }

        for json in controlDupes {
            let data = Data(json.utf8)
            let fallbackData = Data(withForcedFallback(json).utf8)
            let expected = try WireJSON.decode(ControlMessage.self, from: data, using: refDecoder)
            let actual = try WireJSON.decode(ControlMessage.self, from: data)
            let forcedFallback = try WireJSON.decode(ControlMessage.self, from: fallbackData)
            #expect(actual == expected, "Mismatch for duplicate ControlMessage keys: \(json)")
            #expect(actual == forcedFallback, "Fast vs forced-fallback mismatch for ControlMessage: \(json)")
        }

        let stateDupes = [
            #"{"v":1,"orientation":1,"orientation":3}"#,
            #"{"v":1,"v":2,"orientation":2}"#,
        ]
        for json in stateDupes {
            let data = Data(json.utf8)
            let fallbackData = Data(withForcedFallback(json).utf8)
            let expected = try WireJSON.decode(RemoteStateMessage.self, from: data, using: refDecoder)
            let actual = try WireJSON.decode(RemoteStateMessage.self, from: data)
            let forcedFallback = try WireJSON.decode(RemoteStateMessage.self, from: fallbackData)
            #expect(actual == expected, "Mismatch for duplicate RemoteStateMessage keys: \(json)")
            #expect(actual == forcedFallback, "Fast vs forced-fallback mismatch for RemoteStateMessage: \(json)")
        }

        let signalingDupes = [
            #"{"kind":"offer","payload":{"sdp":"v=0"},"kind":"answer"}"#,
            #"{"kind":"offer","payload":{"sdp":"v=0","sdp":"v=1"}}"#,
            #"{"kind":"candidate","payload":{"candidate":"a","candidate":"b","mid":"0"}}"#,
            #"{"kind":"candidate","payload":{"candidate":"a","mid":"0","mid":"1"}}"#,
            #"{"kind":"offer","payload":{"sdp":"v=0"},"payload":{"sdp":"v=1"}}"#,
        ]
        for json in signalingDupes {
            let data = Data(json.utf8)
            let fallbackData = Data(withForcedFallback(json).utf8)
            let expected = try WireJSON.decode(SignalingMessage.self, from: data, using: refDecoder)
            let actual = try WireJSON.decode(SignalingMessage.self, from: data)
            let forcedFallback = try WireJSON.decode(SignalingMessage.self, from: fallbackData)
            #expect(actual == expected, "Mismatch for duplicate SignalingMessage keys: \(json)")
            #expect(actual == forcedFallback, "Fast vs forced-fallback mismatch for SignalingMessage: \(json)")
        }

        // Intentional canonicalization: normalized unit coordinate -0.0 encodes as canonical "0"
        // (not "-0"), and decodes back to an equal touch message.
        let negZeroTouch = ControlMessage.touch(phase: 1, finger: 0, x: -0.0, y: 0.5)
        let negZeroEncoded = try WireJSON.encode(negZeroTouch)
        let negZeroText = try #require(String(data: negZeroEncoded, encoding: .utf8))
        #expect(negZeroText == #"{"t":"t","p":1,"i":0,"x":0,"y":0.5}"#)
        #expect(try WireJSON.decode(ControlMessage.self, from: negZeroEncoded) == negZeroTouch)

        // Unknown field with overflowing scientific notation must match JSONDecoder behavior exactly.
        let unknownOverflow = Data(#"{"t":"t","p":1,"i":0,"x":0.5,"y":0.5,"overflow":1e999999}"#.utf8)
        let refResult = Result { try WireJSON.decode(ControlMessage.self, from: unknownOverflow, using: refDecoder) }
        let fastResult = Result { try WireJSON.decode(ControlMessage.self, from: unknownOverflow) }
        switch (refResult, fastResult) {
        case let (.success(a), .success(b)):
            #expect(a == b)
        case (.failure, .failure):
            break
        default:
            Issue.record("Fast path diverged from JSONDecoder on overflowing unknown number")
        }
    }

    @Test("HIDKeyboard lookup table matches full ASCII contract and Unicode edge cases")
    func hidKeyboardExhaustiveParity() throws {
        let expectedPunctuation: [UInt8: HIDKeyStroke] = [
            0x20: HIDKeyStroke(usage: 0x2c),
            0x0a: HIDKeyStroke(usage: 0x28),
            0x0d: HIDKeyStroke(usage: 0x28),
            0x09: HIDKeyStroke(usage: 0x2b),
            0x2d: HIDKeyStroke(usage: 0x2d),
            0x5f: HIDKeyStroke(usage: 0x2d, requiresShift: true),
            0x3d: HIDKeyStroke(usage: 0x2e),
            0x2b: HIDKeyStroke(usage: 0x2e, requiresShift: true),
            0x5b: HIDKeyStroke(usage: 0x2f),
            0x7b: HIDKeyStroke(usage: 0x2f, requiresShift: true),
            0x5d: HIDKeyStroke(usage: 0x30),
            0x7d: HIDKeyStroke(usage: 0x30, requiresShift: true),
            0x5c: HIDKeyStroke(usage: 0x31),
            0x7c: HIDKeyStroke(usage: 0x31, requiresShift: true),
            0x3b: HIDKeyStroke(usage: 0x33),
            0x3a: HIDKeyStroke(usage: 0x33, requiresShift: true),
            0x27: HIDKeyStroke(usage: 0x34),
            0x22: HIDKeyStroke(usage: 0x34, requiresShift: true),
            0x60: HIDKeyStroke(usage: 0x35),
            0x7e: HIDKeyStroke(usage: 0x35, requiresShift: true),
            0x2c: HIDKeyStroke(usage: 0x36),
            0x3c: HIDKeyStroke(usage: 0x36, requiresShift: true),
            0x2e: HIDKeyStroke(usage: 0x37),
            0x3e: HIDKeyStroke(usage: 0x37, requiresShift: true),
            0x2f: HIDKeyStroke(usage: 0x38),
            0x3f: HIDKeyStroke(usage: 0x38, requiresShift: true),
            0x21: HIDKeyStroke(usage: 0x1e, requiresShift: true),
            0x40: HIDKeyStroke(usage: 0x1f, requiresShift: true),
            0x23: HIDKeyStroke(usage: 0x20, requiresShift: true),
            0x24: HIDKeyStroke(usage: 0x21, requiresShift: true),
            0x25: HIDKeyStroke(usage: 0x22, requiresShift: true),
            0x5e: HIDKeyStroke(usage: 0x23, requiresShift: true),
            0x26: HIDKeyStroke(usage: 0x24, requiresShift: true),
            0x2a: HIDKeyStroke(usage: 0x25, requiresShift: true),
            0x28: HIDKeyStroke(usage: 0x26, requiresShift: true),
            0x29: HIDKeyStroke(usage: 0x27, requiresShift: true),
        ]

        for byte: UInt8 in 0...127 {
            let ch = Character(UnicodeScalar(byte))
            let expected: HIDKeyStroke?
            switch byte {
            case 0x61...0x7a: expected = HIDKeyStroke(usage: 0x04 + Int(byte - 0x61))
            case 0x41...0x5a: expected = HIDKeyStroke(usage: 0x04 + Int(byte - 0x41), requiresShift: true)
            case 0x31...0x39: expected = HIDKeyStroke(usage: 0x1e + Int(byte - 0x31))
            case 0x30: expected = HIDKeyStroke(usage: 0x27)
            default: expected = expectedPunctuation[byte]
            }
            #expect(HIDKeyboard.stroke(for: ch) == expected, "Mismatch for ASCII \(byte)")
            if let expected {
                #expect(try HIDKeyboard.strokes(for: String(ch)) == [expected])
            } else {
                #expect(throws: HIDKeyboardMappingError.unsupportedCharacter(ch)) {
                    try HIDKeyboard.strokes(for: String(ch))
                }
            }
        }

        // CRLF is a single 2-scalar Character in Swift and must fail as unsupportedCharacter("\r\n").
        #expect(throws: HIDKeyboardMappingError.unsupportedCharacter("\r\n")) {
            try HIDKeyboard.strokes(for: "ab\r\ncd")
        }
        // Combining grapheme cluster must fail as unsupportedCharacter.
        let accented: Character = "e\u{0301}"
        #expect(throws: HIDKeyboardMappingError.unsupportedCharacter(accented)) {
            try HIDKeyboard.strokes(for: "a\(accented)b")
        }
        // Multi-byte string whose utf8.count > maximumCharacters but text.count <= maximumCharacters
        // must throw unsupportedCharacter, NOT tooLong!
        #expect(throws: HIDKeyboardMappingError.unsupportedCharacter("Ж")) {
            try HIDKeyboard.strokes(for: "ЖЖ", maximumCharacters: 2)
        }
        // Negative maximumCharacters throws tooLong even for empty string.
        #expect(throws: HIDKeyboardMappingError.tooLong(maximumCharacters: -1)) {
            try HIDKeyboard.strokes(for: "", maximumCharacters: -1)
        }
    }

    @Test("WireJSON shared coders and lookup tables are thread-safe under concurrency")
    func concurrentWireCoding() async throws {
        let capData = Data("""
        {"product":"rctl","component":"daemon","daemon":{"version":"0.4.0"},"browser":{"version":"0.4.0"},"protocol":{"major":1,"minor":6},"features":["screen.webrtc"]}
        """.utf8)
        let fileData = Data(#"{"op":"put","path":"/tmp/a.bin","size":1024}"#.utf8)
        try await withThrowingTaskGroup(of: Int.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    var count = 0
                    for i in 0..<200 {
                        let touch = ControlMessage.touch(phase: i % 3, finger: worker, x: Double(i) / 200.0, y: 0.5)
                        let enc = try WireJSON.encode(touch)
                        let dec = try WireJSON.decode(ControlMessage.self, from: enc)
                        #expect(dec == touch)

                        let stateEnc = try WireJSON.encode(RemoteStateMessage(orientation: (i % 4) + 1))
                        let stateDec = try WireJSON.decode(RemoteStateMessage.self, from: stateEnc)
                        #expect(stateDec.orientation == (i % 4) + 1)

                        let cand = SignalingMessage.candidate(candidate: "candidate:\(worker)-\(i)", mid: "0")
                        let candEnc = try WireJSON.encode(cand)
                        #expect(try WireJSON.decode(SignalingMessage.self, from: candEnc) == cand)

                        if i % 10 == 0 {
                            let cap = try WireJSON.decode(Capabilities.self, from: capData)
                            #expect(cap.component == "daemon")
                            let file = try WireJSON.decode(FileControlMessage.self, from: fileData)
                            let fileEnc = try WireJSON.encode(file)
                            #expect(try WireJSON.decode(FileControlMessage.self, from: fileEnc) == file)
                        }
                        count += 1
                    }
                    return count
                }
            }
            var total = 0
            for try await n in group { total += n }
            #expect(total == 1600)
        }
    }
}
