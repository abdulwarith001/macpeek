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

    func testFileTransferAndDirCodecsAndSanitizers() {
        let start = StreamCodec.encodeFileStart(
            transferID: 42,
            totalSize: 1_234_567,
            dirPath: "Downloads",
            fileName: "photo.jpg"
        )
        XCTAssertEqual(start[0], StreamMessageType.fileStart.rawValue)
        let decodedStart = StreamCodec.decodeFileStart(Data(start.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedStart?.transferID, 42)
        XCTAssertEqual(decodedStart?.totalSize, 1_234_567)
        XCTAssertEqual(decodedStart?.dirPath, "Downloads")
        XCTAssertEqual(decodedStart?.fileName, "photo.jpg")

        let chunkBytes = Data([0x01, 0x02, 0x03, 0x04])
        let chunk = StreamCodec.encodeFileChunk(transferID: 42, offset: 512, chunk: chunkBytes)
        let decodedChunk = StreamCodec.decodeFileChunk(Data(chunk.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedChunk?.transferID, 42)
        XCTAssertEqual(decodedChunk?.offset, 512)
        XCTAssertEqual(decodedChunk?.chunk, chunkBytes)

        let sha = Data(repeating: 0xAB, count: 32)
        let end = StreamCodec.encodeFileEnd(transferID: 42, sha256: sha)
        let decodedEnd = StreamCodec.decodeFileEnd(Data(end.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedEnd?.transferID, 42)
        XCTAssertEqual(decodedEnd?.sha256, sha)
        XCTAssertNil(StreamCodec.decodeFileEnd(Data(repeating: 0, count: 10)))

        let result = StreamCodec.encodeFileResult(transferID: 42, ok: true, message: "Downloads/photo.jpg")
        let decodedResult = StreamCodec.decodeFileResult(Data(result.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedResult?.transferID, 42)
        XCTAssertEqual(decodedResult?.ok, true)
        XCTAssertEqual(decodedResult?.message, "Downloads/photo.jpg")

        let list = StreamCodec.encodeListDir(requestID: 7, relativePath: "Desktop/Work")
        let decodedList = StreamCodec.decodeListDir(Data(list.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedList?.requestID, 7)
        XCTAssertEqual(decodedList?.relativePath, "Desktop/Work")

        let mk = StreamCodec.encodeCreateDir(requestID: 8, parentPath: "Desktop", folderName: "Shots")
        let decodedMk = StreamCodec.decodeCreateDir(Data(mk.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedMk?.requestID, 8)
        XCTAssertEqual(decodedMk?.parentPath, "Desktop")
        XCTAssertEqual(decodedMk?.folderName, "Shots")

        let listing = StreamCodec.DirListingPayload(currentPath: "Desktop", folders: ["A", "B"], error: nil)
        let listingPkt = StreamCodec.encodeDirListing(requestID: 7, listing: listing)
        let decodedListing = StreamCodec.decodeDirListing(Data(listingPkt.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedListing?.requestID, 7)
        XCTAssertEqual(decodedListing?.listing, listing)

        // Sanitizers
        XCTAssertEqual(StreamCodec.sanitizeFileName("../../etc/passwd"), "passwd")
        XCTAssertEqual(StreamCodec.sanitizeFileName("C:\\temp\\secret.txt"), "secret.txt")
        XCTAssertEqual(StreamCodec.sanitizeFileName(".hidden"), "hidden")
        XCTAssertEqual(StreamCodec.sanitizeFileName(".."), "file")
        XCTAssertEqual(StreamCodec.sanitizeFileName("vacation photo.png"), "vacation photo.png")

        XCTAssertEqual(StreamCodec.sanitizeFolderName("My Photos"), "My Photos")
        XCTAssertNil(StreamCodec.sanitizeFolderName("../escape"))
        XCTAssertNil(StreamCodec.sanitizeFolderName(".git"))
        XCTAssertNil(StreamCodec.sanitizeFolderName("a/b"))
        XCTAssertNil(StreamCodec.sanitizeFolderName("   "))

        XCTAssertEqual(StreamCodec.normalizeRelativePath(""), "")
        XCTAssertEqual(StreamCodec.normalizeRelativePath("~"), "")
        XCTAssertEqual(StreamCodec.normalizeRelativePath("Downloads/Sub"), "Downloads/Sub")
        XCTAssertEqual(StreamCodec.normalizeRelativePath("~/Desktop"), "Desktop")
        XCTAssertNil(StreamCodec.normalizeRelativePath("/etc"))
        XCTAssertNil(StreamCodec.normalizeRelativePath("../secret"))
        XCTAssertNil(StreamCodec.normalizeRelativePath("Downloads/../../etc"))
        XCTAssertNil(StreamCodec.normalizeRelativePath(".ssh"))
        XCTAssertNil(StreamCodec.normalizeRelativePath("projects/.git"))
        XCTAssertNil(StreamCodec.normalizeRelativePath("Library/LaunchAgents"))
        XCTAssertNil(StreamCodec.normalizeRelativePath("applications/Evil.app"))
    }

    func testPullFileAndScreenshotCodecs() {
        let listWithFiles = StreamCodec.encodeListDir(requestID: 11, relativePath: "Downloads", includeFiles: true)
        let decodedList = StreamCodec.decodeListDir(Data(listWithFiles.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedList?.requestID, 11)
        XCTAssertEqual(decodedList?.relativePath, "Downloads")
        XCTAssertEqual(decodedList?.includeFiles, true)

        let listFoldersOnly = StreamCodec.encodeListDir(requestID: 12, relativePath: "Desktop", includeFiles: false)
        let decodedFoldersOnly = StreamCodec.decodeListDir(Data(listFoldersOnly.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedFoldersOnly?.includeFiles, false)

        let pullReq = StreamCodec.encodeFilePullRequest(transferID: 99, relativeFilePath: "Downloads/report.pdf")
        XCTAssertEqual(pullReq[0], StreamMessageType.filePullRequest.rawValue)
        let decodedPull = StreamCodec.decodeFilePullRequest(Data(pullReq.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedPull?.transferID, 99)
        XCTAssertEqual(decodedPull?.relativeFilePath, "Downloads/report.pdf")

        let shotReq = StreamCodec.encodeCaptureScreenshot(transferID: 100)
        XCTAssertEqual(shotReq[0], StreamMessageType.captureScreenshot.rawValue)
        XCTAssertEqual(StreamCodec.decodeCaptureScreenshot(Data(shotReq.dropFirst(StreamConstants.headerSize))), 100)

        let pStart = StreamCodec.encodeFilePullStart(transferID: 99, totalSize: 4096, fileName: "report.pdf")
        let decodedPStart = StreamCodec.decodeFilePullStart(Data(pStart.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedPStart?.transferID, 99)
        XCTAssertEqual(decodedPStart?.totalSize, 4096)
        XCTAssertEqual(decodedPStart?.fileName, "report.pdf")

        let pChunk = StreamCodec.encodeFilePullChunk(transferID: 99, offset: 0, chunk: Data([0xAA, 0xBB]))
        let decodedPChunk = StreamCodec.decodeFilePullChunk(Data(pChunk.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedPChunk?.offset, 0)
        XCTAssertEqual(decodedPChunk?.chunk, Data([0xAA, 0xBB]))

        let sha = Data(repeating: 0x11, count: 32)
        let pEnd = StreamCodec.encodeFilePullEnd(transferID: 99, sha256: sha)
        let decodedPEnd = StreamCodec.decodeFilePullEnd(Data(pEnd.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedPEnd?.sha256, sha)

        let listing = StreamCodec.DirListingPayload(
            currentPath: "Downloads",
            folders: ["Sub"],
            files: [StreamCodec.DirFileEntry(name: "report.pdf", size: 4096)],
            error: nil
        )
        let encodedListing = StreamCodec.encodeDirListing(requestID: 11, listing: listing)
        let decodedListing = StreamCodec.decodeDirListing(Data(encodedListing.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedListing?.listing, listing)

        let thumbReq = StreamCodec.encodeThumbnailRequest(requestID: 55, relativeFilePath: "Desktop/shot.png")
        XCTAssertEqual(thumbReq[0], StreamMessageType.thumbnailRequest.rawValue)
        let decodedThumbReq = StreamCodec.decodeThumbnailRequest(Data(thumbReq.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedThumbReq?.requestID, 55)
        XCTAssertEqual(decodedThumbReq?.relativeFilePath, "Desktop/shot.png")

        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let thumbOk = StreamCodec.encodeThumbnailResult(requestID: 55, jpegData: jpeg)
        let decodedThumbOk = StreamCodec.decodeThumbnailResult(Data(thumbOk.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedThumbOk?.requestID, 55)
        XCTAssertEqual(decodedThumbOk?.jpegData, jpeg)

        let thumbEmpty = StreamCodec.encodeThumbnailResult(requestID: 56, jpegData: nil)
        let decodedThumbEmpty = StreamCodec.decodeThumbnailResult(Data(thumbEmpty.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedThumbEmpty?.requestID, 56)
        XCTAssertNil(decodedThumbEmpty?.jpegData)
    }

    func testProductivityToolsCodecsAndSanitizers() {
        // Keep Awake
        let awakeReq = StreamCodec.encodeSetKeepAwake(durationMinutes: 60)
        XCTAssertEqual(awakeReq[0], StreamMessageType.setKeepAwake.rawValue)
        XCTAssertEqual(StreamCodec.decodeSetKeepAwake(Data(awakeReq.dropFirst(StreamConstants.headerSize))), 60)

        let awakeState = StreamCodec.encodeKeepAwakeState(active: true, expiresAtUnix: 1_799_000_000)
        let decodedAwake = StreamCodec.decodeKeepAwakeState(Data(awakeState.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedAwake?.active, true)
        XCTAssertEqual(decodedAwake?.expiresAtUnix, 1_799_000_000)

        // Search Files & Query Sanitizer
        XCTAssertNil(StreamCodec.sanitizeSearchQuery(""))
        XCTAssertNil(StreamCodec.sanitizeSearchQuery("a"))
        XCTAssertEqual(StreamCodec.sanitizeSearchQuery("  report\0\n.pdf  "), "report.pdf")
        XCTAssertNil(StreamCodec.sanitizeSearchQuery(String(repeating: "x", count: 121)))

        let searchReq = StreamCodec.encodeSearchFiles(requestID: 12, query: "invoice")
        let decodedSearch = StreamCodec.decodeSearchFiles(Data(searchReq.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedSearch?.requestID, 12)
        XCTAssertEqual(decodedSearch?.query, "invoice")

        let searchRes = StreamCodec.SearchResultsPayload(
            query: "invoice",
            files: [
                StreamCodec.SearchResultFile(name: "invoice.pdf", relativePath: "Documents/invoice.pdf", size: 2048, modifiedUnix: 1234)
            ],
            folders: [
                StreamCodec.SearchResultFolder(name: "Invoices", relativePath: "Documents/Invoices")
            ],
            error: nil
        )
        let encodedRes = StreamCodec.encodeSearchResults(requestID: 12, result: searchRes)
        let decodedRes = StreamCodec.decodeSearchResults(Data(encodedRes.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedRes?.requestID, 12)
        XCTAssertEqual(decodedRes?.result, searchRes)

        // App Switcher, Launch & Actions
        let listAppsReq = StreamCodec.encodeListApps(requestID: 3)
        XCTAssertEqual(StreamCodec.decodeListApps(Data(listAppsReq.dropFirst(StreamConstants.headerSize))), 3)

        let apps = [
            StreamCodec.MacAppInfo(pid: 420, name: "Xcode", bundleID: "com.apple.dt.Xcode", isActive: true, isRunning: true),
            StreamCodec.MacAppInfo(pid: 0, name: "Safari", bundleID: "com.apple.Safari", isActive: false, isRunning: false)
        ]
        let appsPacket = StreamCodec.encodeAppsList(requestID: 3, apps: apps)
        let decodedApps = StreamCodec.decodeAppsList(Data(appsPacket.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedApps?.apps, apps)

        let launchPacket = StreamCodec.encodeLaunchApp(requestID: 9, bundleID: "com.apple.Safari")
        let decodedLaunch = StreamCodec.decodeLaunchApp(Data(launchPacket.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedLaunch?.requestID, 9)
        XCTAssertEqual(decodedLaunch?.bundleID, "com.apple.Safari")

        let iconReq = StreamCodec.encodeAppIconRequest(requestID: 15, bundleID: "com.apple.Safari")
        let decodedIconReq = StreamCodec.decodeAppIconRequest(Data(iconReq.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedIconReq?.requestID, 15)
        XCTAssertEqual(decodedIconReq?.bundleID, "com.apple.Safari")

        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let iconRes = StreamCodec.encodeAppIconResult(requestID: 15, pngData: png)
        let decodedIconRes = StreamCodec.decodeAppIconResult(Data(iconRes.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedIconRes?.requestID, 15)
        XCTAssertEqual(decodedIconRes?.pngData, png)

        let appAct = StreamCodec.encodeAppAction(requestID: 4, action: .forceQuit, pid: 420)
        let decodedAct = StreamCodec.decodeAppAction(Data(appAct.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedAct?.requestID, 4)
        XCTAssertEqual(decodedAct?.action, .forceQuit)
        XCTAssertEqual(decodedAct?.pid, 420)

        let appRes = StreamCodec.encodeAppActionResult(requestID: 4, ok: true, message: "Force quit Xcode.")
        let decodedAppRes = StreamCodec.decodeAppActionResult(Data(appRes.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedAppRes?.ok, true)
        XCTAssertEqual(decodedAppRes?.message, "Force quit Xcode.")

        // System Stats
        let statsReq = StreamCodec.encodeSystemStatsRequest(requestID: 7)
        XCTAssertEqual(StreamCodec.decodeSystemStatsRequest(Data(statsReq.dropFirst(StreamConstants.headerSize))), 7)

        let stats = StreamCodec.SystemStatsPayload(
            cpuPercent: 24.5,
            memoryUsedBytes: 8_000_000_000,
            memoryTotalBytes: 16_000_000_000,
            diskFreeBytes: 120_000_000_000,
            diskTotalBytes: 512_000_000_000,
            batteryPercent: 84,
            isCharging: true,
            isPluggedIn: true,
            topProcesses: [
                StreamCodec.MacProcessInfo(pid: 420, name: "Google Chrome", memoryBytes: 2_000_000_000, cpuPercent: 10, isGUI: true, helperCount: 4)
            ]
        )
        let statsPacket = StreamCodec.encodeSystemStats(requestID: 7, stats: stats)
        let decodedStats = StreamCodec.decodeSystemStats(Data(statsPacket.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedStats?.stats, stats)

        // Terminal
        let termOpen = StreamCodec.encodeTerminalOpen(cols: 999, rows: 1)
        let decodedSize = StreamCodec.decodeTerminalSize(Data(termOpen.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedSize?.cols, 400)
        XCTAssertEqual(decodedSize?.rows, 5)

        let termClosed = StreamCodec.encodeTerminalClosed(exitCode: 137, message: "Killed")
        let decodedClosed = StreamCodec.decodeTerminalClosed(Data(termClosed.dropFirst(StreamConstants.headerSize)))
        XCTAssertEqual(decodedClosed?.exitCode, 137)
        XCTAssertEqual(decodedClosed?.message, "Killed")

        // ANSI Stripping & Cross-Packet Backspace/CR Redraws
        let ansi = "\u{001B}[32mhello\u{001B}[0m\r\n\u{001B}]0;title\u{0007}world"
        XCTAssertEqual(MacTerminalView.stripANSI(ansi), "hello\nworld")

        var liveBuf = ""
        MacTerminalView.appendTerminalOutput("user % ", to: &liveBuf)
        MacTerminalView.appendTerminalOutput("l", to: &liveBuf)
        MacTerminalView.appendTerminalOutput("\u{0008}ls\u{001B}[?2004l\r\r\n", to: &liveBuf)
        XCTAssertEqual(liveBuf, "user % ls\n")

        var promptBuf = ""
        MacTerminalView.appendTerminalOutput("user % ", to: &promptBuf)
        MacTerminalView.appendTerminalOutput("n", to: &promptBuf)
        MacTerminalView.appendTerminalOutput("\u{0008}node -v\u{001B}[?2004l\r\n", to: &promptBuf)
        XCTAssertEqual(promptBuf, "user % node -v\n")
    }
}
