import Foundation
import XCTest
@testable import MacPeek

final class StreamProtocolTests: XCTestCase {
    func testPacketFramingHeaderAndPayload() {
        let payload = Data("123456".utf8)
        let packet = StreamCodec.encodePacket(type: .auth, payload: payload)
        XCTAssertEqual(packet.count, StreamConstants.headerSize + payload.count)
        XCTAssertEqual(packet[0], StreamMessageType.auth.rawValue)
        XCTAssertEqual(Int(StreamCodec.readUInt32BE(packet, at: 1)), payload.count)
        XCTAssertEqual(Data(packet.dropFirst(StreamConstants.headerSize)), payload)
    }

    func testVideoConfigRoundTrip() {
        let sps = Data([0x67, 0x64, 0x00, 0x29])
        let pps = Data([0x68, 0xEE, 0x3C, 0x80])
        let packet = StreamCodec.encodeVideoConfig(sps: sps, pps: pps)
        let payload = Data(packet.dropFirst(StreamConstants.headerSize))
        let decoded = StreamCodec.decodeVideoConfig(payload)
        XCTAssertEqual(decoded?.sps, sps)
        XCTAssertEqual(decoded?.pps, pps)
    }

    func testPointerAndScrollCodecs() {
        let move = StreamCodec.encodePointerMove(xNorm: 0.25, yNorm: 0.75)
        let movePayload = Data(move.dropFirst(StreamConstants.headerSize))
        XCTAssertEqual(movePayload.count, 8)
        XCTAssertEqual(StreamCodec.readFloat32BE(movePayload, at: 0), 0.25, accuracy: 0.0001)
        XCTAssertEqual(StreamCodec.readFloat32BE(movePayload, at: 4), 0.75, accuracy: 0.0001)

        let scroll = StreamCodec.encodeScrollPixel(dx: -12.5, dy: 44.0, xNorm: 0.5, yNorm: 0.5)
        let scrollPayload = Data(scroll.dropFirst(StreamConstants.headerSize))
        XCTAssertEqual(scrollPayload.count, 16)
        XCTAssertEqual(StreamCodec.readFloat32BE(scrollPayload, at: 0), -12.5, accuracy: 0.0001)
        XCTAssertEqual(StreamCodec.readFloat32BE(scrollPayload, at: 4), 44.0, accuracy: 0.0001)
    }

    func testPairRequestAndApprovedCodecs() {
        let reqPacket = StreamCodec.encodePairRequest(pin: "482910", deviceName: "iPhone 12 Pro")
        let reqPayload = Data(reqPacket.dropFirst(StreamConstants.headerSize))
        let decodedReq = StreamCodec.decodePairRequest(reqPayload)
        XCTAssertEqual(decodedReq?.pin, "482910")
        XCTAssertEqual(decodedReq?.deviceName, "iPhone 12 Pro")
        XCTAssertNil(decodedReq?.clientID)

        let reqWithID = StreamCodec.encodePairRequest(
            pin: "482910",
            deviceName: "iPhone 12 Pro",
            clientID: "client-uuid-abc"
        )
        let decodedWithID = StreamCodec.decodePairRequest(Data(reqWithID.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedWithID?.pin, "482910")
        XCTAssertEqual(decodedWithID?.deviceName, "iPhone 12 Pro")
        XCTAssertEqual(decodedWithID?.clientID, "client-uuid-abc")

        let key = StreamTLS.generateDeviceKey()
        XCTAssertEqual(key.count, StreamConstants.deviceKeyLength)
        let credential = PairedCredential(deviceID: "device-uuid-123", key: key)
        let approvedPacket = StreamCodec.encodePairApproved(credential)
        let approvedPayload = Data(approvedPacket.dropFirst(StreamConstants.headerSize))
        let decodedCred = StreamCodec.decodePairApproved(approvedPayload)
        XCTAssertEqual(decodedCred, credential)
    }

    func testStreamInfoIncludesProtocolVersion() {
        let packet = StreamCodec.encodeStreamInfo(width: 1920, height: 1200, hostName: "Studio Mac")
        let payload = Data(packet.dropFirst(StreamConstants.headerSize))
        let decoded = StreamCodec.decodeStreamInfo(payload)
        XCTAssertEqual(decoded?.protocolVersion, StreamConstants.protocolVersion)
        XCTAssertEqual(decoded?.width, 1920)
        XCTAssertEqual(decoded?.height, 1200)
        XCTAssertEqual(decoded?.hostName, "Studio Mac")
    }

    func testKeysymMapping() {
        XCTAssertEqual(MacKeysym.forCharacter("a"), 0x61)
        XCTAssertEqual(MacKeysym.forCharacter("\n"), MacKeysym.returnKey)
        XCTAssertEqual(MacKeysym.forCharacter("\t"), MacKeysym.tab)
        XCTAssertEqual(MacKeysym.forCharacter("€"), 0x0100_20AC)
    }

    func testHostWakeInfoRoundTripAndMACValidation() {
        let packet = StreamCodec.encodeHostWakeInfo(macAddresses: [
            "00:11:22:33:44:55",
            "00-11-22-33-44-55",
            "66:77:88:99:aa:bb",
            "00:00:00:00:00:00",
            "FF:FF:FF:FF:FF:FF",
            "not-a-mac"
        ])
        XCTAssertEqual(packet[0], StreamMessageType.hostWakeInfo.rawValue)
        let payload = Data(packet.dropFirst(StreamConstants.headerSize))
        XCTAssertEqual(
            StreamCodec.decodeHostWakeInfo(payload),
            ["00:11:22:33:44:55", "66:77:88:99:AA:BB"]
        )

        let snakeCasePayload = Data(#"{"mac_addresses":["aa:bb:cc:dd:ee:ff"]}"#.utf8)
        XCTAssertEqual(StreamCodec.decodeHostWakeInfo(snakeCasePayload), ["AA:BB:CC:DD:EE:FF"])
    }

    func testWakeOnLANMagicPacketFormat() {
        let packet = WakeOnLANService.buildMagicPacket(macAddress: "00:11:22:33:44:55")
        XCTAssertEqual(packet?.count, 102)
        XCTAssertEqual(packet?.prefix(6), Data(repeating: 0xFF, count: 6))
        let expectedMAC = Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        for i in 0..<16 {
            let start = 6 + i * 6
            XCTAssertEqual(packet?[start..<(start + 6)], expectedMAC)
        }
        XCTAssertNil(WakeOnLANService.buildMagicPacket(macAddress: "00:00:00:00:00:00"))
        XCTAssertNil(WakeOnLANService.buildMagicPacket(macAddress: "invalid"))
    }

    func testPairingQRPayloadRoundTripAndValidation() {
        let token = StreamTLS.generatePairingToken()
        XCTAssertEqual(token.count, 22)

        let payload = PairingQRPayload(
            name: "Abdulwahab's MacBook",
            serviceName: "Abdulwahab's MacBook",
            hosts: ["192.168.18.3", "100.64.0.12"],
            port: StreamConstants.defaultPort,
            token: token
        )
        let url = payload.toURL()
        XCTAssertNotNil(url)
        let parsed = url.flatMap { PairingQRPayload.parse(from: $0.absoluteString) }
        XCTAssertEqual(parsed, payload)

        // Reject unrelated URLs, wrong version, missing/short token, invalid port
        XCTAssertNil(PairingQRPayload.parse(from: "https://macpeek.enigmare.xyz"))
        XCTAssertNil(PairingQRPayload.parse(from: "macpeek://pair?v=2&n=Mac&p=5910&t=\(token)"))
        XCTAssertNil(PairingQRPayload.parse(from: "macpeek://pair?v=1&n=Mac&p=5910&t=short"))
        XCTAssertNil(PairingQRPayload.parse(from: "macpeek://pair?v=1&n=Mac&p=0&t=\(token)"))
        XCTAssertNil(PairingQRPayload.parse(from: "macpeek://other?v=1&n=Mac&p=5910&t=\(token)"))
    }

    func testUnlockAndLockStateCodecs() {
        let secret = Data("P@ssw0rd! #€".utf8)
        let unlockPacket = StreamCodec.encodeUnlockMac(passwordData: secret)
        XCTAssertEqual(unlockPacket[0], StreamMessageType.unlockMac.rawValue)
        let unlockPayload = Data(unlockPacket.dropFirst(StreamConstants.headerSize))
        XCTAssertEqual(StreamCodec.decodeUnlockMac(unlockPayload), secret)
        XCTAssertNil(StreamCodec.decodeUnlockMac(Data()))
        XCTAssertNil(StreamCodec.decodeUnlockMac(Data(repeating: 0x41, count: 1025)))

        let lockedPacket = StreamCodec.encodeLockState(locked: true)
        XCTAssertEqual(StreamCodec.decodeLockState(Data(lockedPacket.dropFirst(StreamConstants.headerSize))), true)
        let unlockedPacket = StreamCodec.encodeLockState(locked: false)
        XCTAssertEqual(StreamCodec.decodeLockState(Data(unlockedPacket.dropFirst(StreamConstants.headerSize))), false)
        XCTAssertNil(StreamCodec.decodeLockState(Data()))

        let okResult = StreamCodec.encodeUnlockResult(ok: true, message: "Mac unlocked.")
        let decodedOk = StreamCodec.decodeUnlockResult(Data(okResult.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedOk?.ok, true)
        XCTAssertEqual(decodedOk?.message, "Mac unlocked.")

        let failResult = StreamCodec.encodeUnlockResult(ok: false, message: "Mac is already unlocked.")
        let decodedFail = StreamCodec.decodeUnlockResult(Data(failResult.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedFail?.ok, false)
        XCTAssertEqual(decodedFail?.message, "Mac is already unlocked.")
    }

    func testDeviceAuthAndModelName() {
        let plain = StreamCodec.encodeDeviceAuth(deviceID: "dev-1")
        let decodedPlain = StreamCodec.decodeDeviceAuth(Data(plain.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedPlain.deviceID, "dev-1")
        XCTAssertNil(decodedPlain.deviceName)

        let named = StreamCodec.encodeDeviceAuth(deviceID: "dev-2", deviceName: "iPhone 12 Pro")
        let decodedNamed = StreamCodec.decodeDeviceAuth(Data(named.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedNamed.deviceID, "dev-2")
        XCTAssertEqual(decodedNamed.deviceName, "iPhone 12 Pro")

        XCTAssertEqual(DeviceModelName.friendlyName(for: "iPhone13,3"), "iPhone 12 Pro")
        XCTAssertEqual(DeviceModelName.friendlyName(for: "iPhone18,1"), "iPhone 17 Pro")
        XCTAssertEqual(DeviceModelName.friendlyName(for: "iPhone99,1"), "iPhone")
    }

    func testAudioControlAndFrameCodecs() {
        let ctrl = StreamCodec.encodeSetAudioEnabled(enabled: true, muteMacSpeakers: true)
        XCTAssertEqual(ctrl[0], StreamMessageType.setAudioEnabled.rawValue)
        let decodedCtrl = StreamCodec.decodeSetAudioEnabled(Data(ctrl.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedCtrl?.enabled, true)
        XCTAssertEqual(decodedCtrl?.muteMacSpeakers, true)
        XCTAssertNil(StreamCodec.decodeSetAudioEnabled(Data([1])))

        let pcm = Data([0x00, 0x00, 0xFF, 0x7F, 0x01, 0x80, 0x00, 0x00]) // 2 stereo Int16 frames
        let frame = StreamCodec.encodeAudioFrame(sampleRate: 48000, channels: 2, pcmData: pcm)
        XCTAssertEqual(frame[0], StreamMessageType.audioFrame.rawValue)
        let decodedFrame = StreamCodec.decodeAudioFrame(Data(frame.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedFrame?.codec, 0)
        XCTAssertEqual(decodedFrame?.channels, 2)
        XCTAssertEqual(decodedFrame?.sampleRate, 48000)
        XCTAssertEqual(decodedFrame?.pcmData, pcm)

        // Reject misaligned PCM bytes
        let badFrame = StreamCodec.encodeAudioFrame(sampleRate: 48000, channels: 2, pcmData: Data([0x01, 0x02]))
        XCTAssertNil(StreamCodec.decodeAudioFrame(Data(badFrame.dropFirst(StreamConstants.headerSize))))
    }
}
