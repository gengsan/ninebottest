import Foundation

/// NB Encryption2 参考向量自测（v1.3.0）
/// 向量来源：MzMixKitWeb/_nbvectors.js（nbprotocol.js 实跑输出，车机名 0WDAB2416J4314）
/// CI 与本地 swiftc 均可编译；运行 nbSelfTest() 全 PASS 说明密码学移植与 JS 参考逐字节一致。
enum NBSelfTest {
    static var allPassed = false

    @discardableResult
    static func run() -> Bool {
        var pass = 0, fail = 0
        func ok(_ name: String, _ cond: Bool) {
            if cond { pass += 1 } else { fail += 1 }
            print("[NB-TEST] \(cond ? "PASS" : "FAIL") \(name)")
        }

        let enc = NBEncryption2(bluetoothName: "0WDAB2416J4314")
        ok("initialMask", nbHex(enc.initialMask) == "9FEB0987670F5DFE9FDB5BF23E0D6C14")
        ok("fallbackPassword", nbHex(enc.fallbackPassword) == "3057444142323431364A343331340000")

        let authParam: [UInt8] = (0..<16).map { UInt8(0x11 + $0) }
        let secret: [UInt8] = (0..<32).map { UInt8(0xA0 + $0) }
        let key16 = Array(secret.prefix(16))

        let pre: [UInt8] = [0x5A, 0xA5, 0x00, 0x3E, 0x04, 0x5B, 0x00]
        do {
            ok("initialWire", try nbHex(enc.encryptInitial(pre)) == "5AA500A1EF5287000062FF0000")
        } catch { ok("initialWire", false) }

        let sn: [UInt8] = Array("0WDAB2416J4314".utf8)
        let authFrame = [0x5A, 0xA5, 0x0E, 0x3E, 0x04, 0x5D, 0x00] + sn
        do {
            try enc.establishPairing(auth16: authParam)
            ok("pairBroadcastWire", try nbHex(enc.encryptFrame(counter: 2, plain: authFrame))
                == "5AA50E2975690CFE568A6796F30322E4753D13A3E5A80232F30002")
        } catch { ok("pairBroadcastWire", false) }

        let readFrame = NBProtocol.buildBoardPlainFrame(board: 0x01, command: 0x01, index: 0x26, data: [2])
        ok("readPlain", nbHex(readFrame) == "5AA5013E01012602")
        do {
            try enc.establish(password16: key16, auth16: authParam)
            ok("readWireC3", try nbHex(enc.encryptFrame(counter: 3, plain: readFrame))
                == "5AA501B81A300FF83C7BE0550003")
            let d = try enc.decryptFrame(try enc.encryptFrame(counter: 7, plain: readFrame))
            ok("roundtrip", d.valid && nbHex(d.plain) == nbHex(readFrame))
            ok("macPlainC4", try nbHex(enc.mac(counter: 4, plain: readFrame)) == "7B0F4440")
        } catch { ok("keychain-crypto", false) }

        // 胎压解码冒烟（对齐 nbprotocol.js decodeTire 语义）
        let tire = NBProtocol.decodeTire([0x74, 0x77, 0x3D, 0x3C])
        ok("decodeTire", tire?.frontBar == 2.38 && tire?.rearBar == 2.32)

        // 帧构造冒烟
        ok("buildFrame", nbHex(NBProtocol.buildBoardPlainFrame(board: 0x04, command: 0x01, index: 0x8A, data: [10]))
            == "5AA5053E04018A0A")

        allPassed = fail == 0
        print("[NB-TEST] 结果: \(pass) PASS, \(fail) FAIL")
        return fail == 0
    }
}
