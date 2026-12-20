import Foundation
import Combine

/// NB Encryption2 会话（对齐 nbdebug.js NbSession + 连续刷新 b91/b114）
/// v1.3.0：独立 CoreBluetoothTransport 实例（独立 GATT 会话），与 legacy DashboardController 互不影响。
final class NBSession: NSObject, ObservableObject, BLETransportDelegate {
    /// 共享单例：主屏仪表与 NB 控制台共用同一 GATT 会话（b65，网页版单页同源）
    /// b131：deviceName 仅为占位——真实广播名在 GATT 就绪后自动绑定。
    /// 广播名是 Encryption2 初始掩码的密钥材料，写死名字会让换车型必然配对失败。
    static let shared = NBSession(deviceName: "")

    // MARK: - 对外状态（UI 绑定）
    @Published var statusText = "未连接"
    @Published var identity: NBIdentity?
    @Published var authenticated = false
    @Published var connecting = false
    @Published var contOn = false
    @Published var tireProbeOn = UserDefaults.standard.object(forKey: "mzmix.nb.tireprobe") as? String != "0"
    @Published var logs: [String] = []
    /// 遥测值快照（field → value），连续刷新实时更新
    @Published var tele: [String: Double] = [:]
    @Published var tireFront: Double?
    @Published var tireRear: Double?
    /// 单程里程（速度积分，网页版同源算法）
    @Published var tripKm: Double = 0
    /// b132：车机实时档位标签（DIS 0x01:0x09，按车型解码： Dz110P Mk2 用 C/F/x1/x2）
    @Published var gearLabel: String?
    /// b132：车辆锁车/开机态（DIS 0x01:0xB2 bit1：true=锁车/关机，false=解锁/开机）
    @Published var vehicleLocked: Bool?

    let transport = CoreBluetoothTransport()
    private(set) var enc: NBEncryption2
    var deviceName: String

    // 协议状态
    private var counter = 2
    private var highestReceived = -1
    private var rxBuf: [UInt8] = []
    private var pending: NBPending?
    private var key16: [UInt8]?
    private var lastSpeedAt: Date?
    private var rideStartAt = Date()

    // 连续刷新状态（b91/b114）
    private var contTimer: Timer?
    private var lastMap: [String: Date] = [:]
    // b88（移植 Dash v1.7.2 #136）：轮转游标防慢链路饿死（等效 mock：旧法 power=0 次，新法 power=10 次）
    // 注意：不能加「关键字段超时插队」——那会让靠前的守卫字段反过来饿死其他点位。
    private var contCursor = 0
    private var errStreak = 0
    private var contHits = 0
    private var tireMiss = 0
    private var tireCooldownUntil = Date.distantPast
    private var wasContinuousBeforeBackground = false  // b76 省电：记录后台前是否在刷新，回前台按需恢复

    init(deviceName: String) {
        self.deviceName = deviceName
        self.enc = NBEncryption2(bluetoothName: deviceName)
        super.init()
        transport.delegate = self
        transport.eventLog = { [weak self] m in self?.log(m) }
    }

    struct NBIdentity {
        let savedKey: Bool
        let authParam: [UInt8]
        let serialBytes: [UInt8]
        let serial: String
    }

    func log(_ m: String) {
        let line = "\(NBLogStamp.now()) \(m)"
        DispatchQueue.main.async {
            self.logs.append(line)
            if self.logs.count > 200 { self.logs.removeFirst(self.logs.count - 200) }
        }
    }

    // MARK: - 传输层桥接

    func transport(_ transport: CoreBluetoothTransport, didChangeState state: NinebotBLEConnectionState) {
        DispatchQueue.main.async {
            switch state {
            case .scanning: self.statusText = "扫描中"
            case .connecting: self.statusText = "连接中"
            case .discovering: self.statusText = "发现服务"
            case .ready: self.statusText = "GATT 就绪"
            case .failed:
                self.statusText = "连接失败"
                self.connecting = false  // b74：失败时清连接中标志，避免 UI 卡在"连接中"
            case .disconnected:
                if self.identity != nil { self.handleTransportDisconnected() }
                else { self.statusText = "未连接" }
            default: break
            }
        }
    }

    func transport(_ transport: CoreBluetoothTransport, didReceiveData data: Data) {
        handleNotification([UInt8](data))
    }

    func transport(_ transport: CoreBluetoothTransport, didFail error: Error) {
        log("传输层错误：\(error.localizedDescription)")
    }

    /// 车机断链回调由 transport 状态机触发；这里同步复位会话态
    func handleTransportDisconnected() {
        authenticated = false
        identity = nil
        stopContinuous()
        statusText = "车辆蓝牙已断开"
    }

    // MARK: - 帧收发

    func handleNotification(_ chunk: [UInt8]) {
        rxBuf.append(contentsOf: chunk)
        var all = rxBuf
        var off = 0
        while all.count - off >= 3 {
            if all[off] != 0x5A || all[off + 1] != 0xA5 { off += 1; continue }
            let wireLen = Int(all[off + 2]) + 13
            guard all.count - off >= wireLen else { break }
            dispatchFrame(Array(all[off..<(off + wireLen)]))
            off += wireLen
        }
        rxBuf = off < all.count ? Array(all[off...]) : []
    }

    private func dispatchFrame(_ wire: [UInt8]) {
        guard let p = pending else { log("丢弃无主响应帧 \(nbHex(Array(wire.prefix(7))))"); return }
        let plain: [UInt8]
        do {
            if p.isInitial {
                plain = try enc.decryptInitial(wire)
            } else {
                let d = try enc.decryptFrame(wire)
                guard d.valid else { log("MAC 校验失败，帧已丢弃"); return }
                guard d.counter > highestReceived else { log("重复 counter \(d.counter) 已丢弃"); return }
                highestReceived = d.counter
                counter = max(counter, d.counter + 1)
                plain = d.plain
            }
        } catch {
            log("解密失败：\(error.localizedDescription)")
            return
        }
        log("RX \(nbHex(plain)) (ctr=\((Int(wire[wire.count - 2]) << 8) | Int(wire[wire.count - 1])))")
        guard plain.count >= 7, plain.count == Int(plain[2]) + 7 else {
            log("响应长度字段不一致，已丢弃")
            return
        }
        if p.predicate(plain) { completePending(p, frame: plain) }
    }

    private func writeWire(_ wire: [UInt8]) {
        transport.send(wire)
    }

    private func nextCounter() throws -> Int {
        let v = counter
        counter += 1
        guard v <= 0xFFFF else { throw NBError.counterOutOfRange }
        return v
    }

    private func newPending(predicate: @escaping ([UInt8]) -> Bool, timeoutMs: Int, isInitial: Bool) throws -> NBPending {
        guard pending == nil else { throw NBError.notAuthenticated("上一条 BLE 请求尚未完成") }
        let p = NBPending(predicate: predicate, isInitial: isInitial, timeoutMs: timeoutMs)
        pending = p
        return p
    }

    private func completePending(_ p: NBPending, frame: [UInt8]?) {
        if pending === p { pending = nil }
        p.timer?.invalidate()
        p.continuation?.resume(returning: frame ?? [])
        p.continuation = nil
    }

    private func failPending(_ p: NBPending, message: String) {
        if pending === p { pending = nil }
        p.timer?.invalidate()
        p.continuation?.resume(throwing: NBError.notAuthenticated(message))
        p.continuation = nil
    }

    private func sendRequest(_ plain: [UInt8], _ p: NBPending) throws {
        let ctr = try nextCounter()
        log("TX \(nbHex(plain)) (ctr=\(ctr))")
        writeWire(try enc.encryptFrame(counter: ctr, plain: plain))
    }

    // MARK: - 身份/认证三段式

    /// 身份读取：明文 5A A5 00 3E 04 5B 00（initial 帧）
    /// b131：名材料双策略探测——先「广播名后16字节」（NinebotDash，实车验证于 Gen2 车型），
    /// 无应答再试「前16字节」（NinebotDebug，保持原行为）。名字 >16 字符时两者掩码不同。
    func precomm() async throws -> NBIdentity {
        var lastError: Error?
        for (idx, v) in [NBKeyVariant.suffix, .prefix].enumerated() {
            enc.setVariant(v)
            counter = 2
            highestReceived = -1
            log("PRE_COMM 名材料策略=\(v.rawValue)（广播名「\(deviceName)」）")
            do {
                return try await precommOnce(timeoutMs: idx == 0 ? 3500 : 6000)
            } catch {
                lastError = error
                log("名材料策略「\(v.rawValue)」失败：\(error.localizedDescription)，换下一策略重试")
            }
        }
        throw NBError.notAuthenticated("车辆未响应 PRE_COMM（0x5B）：两种名材料策略均无应答——\(lastError?.localizedDescription ?? "无更多信息")")
    }

    private func precommOnce(timeoutMs: Int) async throws -> NBIdentity {
        let p = try newPending(predicate: { f in f.count >= 30 && f[3] == 0x04 && f[5] == 0x5B },
                               timeoutMs: timeoutMs, isInitial: true)
        let plain: [UInt8] = [0x5A, 0xA5, 0x00, 0x3E, 0x04, 0x5B, 0x00]
        log("TX \(nbHex(plain)) (initial)")
        writeWire(try enc.encryptInitial(plain))
        let f = try await awaitPending(p)
        let savedKey = f[6] != 0
        let authParam = Array(f[7..<23])
        // b131：SN 长度自适应（机械式二代修复）。0x5B 回包 payload = savedKey(1) + authParam(16) + SN(N)，
        // 故 N = payloadLen - 17。原实现写死 [23,37) 与 14 字符正则，遇到非 14 字节 SN 的车机直接失败。
        let payloadLen = Int(f[2] & 0xFF)
        let snLen = payloadLen - 17
        guard snLen >= 6, snLen <= 24, f.count >= 23 + snLen else {
            throw NBError.notAuthenticated("车辆身份帧长度异常，无法确定 SN 长度：payload=\(payloadLen)")
        }
        var serialBytes = Array(f[23..<(23 + snLen)])
        // 部分固件在 SN 后附带应答字节 → 修剪尾部非字母数字字节
        while let last = serialBytes.last,
              !(last >= 0x30 && last <= 0x39), !(last >= 0x41 && last <= 0x5A) {
            serialBytes.removeLast()
        }
        let serial = String(bytes: serialBytes, encoding: .ascii)?
            .replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespaces).uppercased() ?? ""
        guard serial.range(of: "^[A-Z0-9]{6,24}$", options: .regularExpression) != nil else {
            throw NBError.notAuthenticated("车辆未返回有效的序列号：\(serial)")
        }
        let id = NBIdentity(savedKey: savedKey, authParam: authParam, serialBytes: serialBytes, serial: serial)
        log("车辆身份 SN=\(serial)（\(serialBytes.count) 字节）savedKey=\(savedKey) authParam=\(nbHex(authParam))")
        DispatchQueue.main.async { self.identity = id }
        return id
    }

    /// b131：按真实广播名重建加密上下文。
    /// 广播名是 PRE_COMM 初始掩码的密钥材料——沿用写死的车机名会让掩码必错（换车型必失败）。
    func rebindDevice(name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, n != deviceName else { return }
        log("广播名更新：\(deviceName) → \(n)，重建加密上下文")
        deviceName = n
        enc = NBEncryption2(bluetoothName: n)
        counter = 2
        highestReceived = -1
    }

    /// 认证：5D 00 + S/N，等待 5D 应答 status=1
    func authenticate() async throws {
        guard let id = identity else { throw NBError.notAuthenticated("尚未读取车辆身份") }
        let p = try newPending(predicate: { f in f.count >= 7 && f[3] == 0x04 && f[5] == 0x5D },
                               timeoutMs: 6000, isInitial: false)
        let frame = [0x5A, 0xA5, UInt8(id.serialBytes.count), 0x3E, 0x04, 0x5D, 0x00] + id.serialBytes
        try sendRequest(frame, p)
        let f = try await awaitPending(p)
        guard f[6] == 1 else {
            throw NBError.notAuthenticated("车辆拒绝认证 status=\(f[6])——本机密钥很可能已被九号 App 配对覆盖，请按车机按键临时配对")
        }
        authenticated = true
        log("AUTHENTICATION: OK")
    }

    /// 密钥登录（已有 BLE 密钥 16B）
    func login(key16: [UInt8]) async throws {
        guard let id = identity else { throw NBError.notAuthenticated("尚未读取车辆身份") }
        guard id.savedKey else { throw NBError.notAuthenticated("车辆没有已保存的 BLE 密码，请先临时配对") }
        self.key16 = key16
        try enc.establish(password16: key16, auth16: id.authParam)
        counter = 2
        highestReceived = -1
        try await authenticate()
        NBKeyStore.upsert(sn: id.serial, deviceName: deviceName, keyHex: nbHex(key16)) // b84：入库密钥库（绑定该车 SN）
    }

    /// 临时配对（需车机按键确认）：3×5D 广播 → 5C secret → 等 5C 确认 → 重认证
    func pair(progress: @escaping (String) -> Void = { _ in }) async throws -> [UInt8] {
        guard let id = identity else { throw NBError.notAuthenticated("尚未读取车辆身份") }
        let secret = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let key16 = Array(secret.prefix(16))
        try enc.establish(password16: key16, auth16: id.authParam)
        counter = 2
        highestReceived = -1
        let frame = [0x5A, 0xA5, UInt8(id.serialBytes.count), 0x3E, 0x04, 0x5D, 0x00] + id.serialBytes
        for i in 0..<3 {
            let ctr = try nextCounter()
            writeWire(try enc.encryptFrame(counter: ctr, plain: frame))
            progress("已发送 AUTH 广播 \(i + 1)/3")
            try await Task.sleep(nanoseconds: 510_000_000)
        }
        try enc.establishPairing(auth16: id.authParam)
        highestReceived = -1
        // b131：对齐 NinebotDash 配对时序——车机需先进入配对就绪态才接受 0x5C。
        // 原实现只发一次 0x5C 然后干等 60 秒，车机当时未就绪就必然超时失败。
        // 现在循环重发 0x5C（secret 全程不变，计数器递增），直到车机回 status=1。
        var reply: [UInt8]? = nil
        var lastErr = ""
        let deadline = Date().addingTimeInterval(60)
        while reply == nil, Date() < deadline {
            let p = try newPending(predicate: { f in f.count >= 7 && f[3] == 0x04 && f[5] == 0x5C },
                                   timeoutMs: 3000, isInitial: false)
            do {
                try sendRequest([0x5A, 0xA5, 0x20, 0x3E, 0x04, 0x5C, 0x00] + secret, p)
                progress("配对请求已发送，请按车辆按键确认…")
                let r = try await awaitPending(p)
                if r[6] == 1 {
                    reply = r
                } else {
                    lastErr = "车辆拒绝临时配对 status=\(r[6])"
                    log("车机尚未确认（status=\(r[6])），1.2 秒后重发 0x5C")
                }
            } catch {
                lastErr = error.localizedDescription
                log("0x5C 无应答（\(lastErr)），1.2 秒后重发")
            }
            if reply == nil { try await Task.sleep(nanoseconds: 1_200_000_000) }
        }
        guard reply != nil else {
            throw NBError.notAuthenticated("配对超时：60 秒内车机未确认配对（未按按键，或车机未进入配对状态）：\(lastErr)")
        }
        try enc.establish(password16: key16, auth16: id.authParam)
        try await authenticate()
        self.key16 = key16
        NBKeyStore.upsert(sn: id.serial, deviceName: deviceName, keyHex: nbHex(key16)) // b84：入库密钥库（绑定该车 SN）
        return key16
    }

    private func awaitPending(_ p: NBPending) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { cont in
            p.continuation = cont
            p.timer = Timer.scheduledTimer(withTimeInterval: Double(p.timeoutMs) / 1000, repeats: false) { [weak self] _ in
                self?.failPending(p, message: "车辆响应超时（\(p.timeoutMs)ms）")
            }
        }
    }

    // MARK: - 连接编排

    /// GATT 连接 → 订阅 → 身份读取。配对/登录由 UI 依 identity.savedKey 分流调用。
    func connectAndIdentify() async {
        connecting = true
        statusText = "扫描中"
        transport.connect(name: nil)
        // GATT 就绪后由 onTransportReady 继续身份读取
    }

    /// b74：冷启动自动恢复——对齐网页端 session.onAuth 自恢复。
    /// 仅在 App 启动（ContentView .task）调用一次：密钥库非空时，等蓝牙就绪 →
    /// 直连记住的车机（失败则按 GATT 名扫描）→ 读身份 → 按 SN/GATT 名匹配密钥 → 登录 → 开启连续刷新。
    /// 让用户打开 App、车机通电后主界面仪表即有数据，无需先进控制台手动连一遍。
    /// b84：密钥库改多车机——连接后按身份 SN（优先）/GATT 名匹配这台车的密钥，多台车共存互不干扰。
    func autoReconnectIfPossible() async {
        guard !authenticated, !connecting, !NBKeyStore.entries().isEmpty else { return }
        // CBCentralManager 冷启动异步就绪，重连前必须等 poweredOn
        for _ in 0..<40 {
            if transport.isPoweredOn { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        guard transport.isPoweredOn else {
            log("冷启动自动恢复：蓝牙未就绪，跳过")
            return
        }
        connecting = true
        statusText = "自动重连中"
        log("冷启动自动恢复：检测到密钥库有 \(NBKeyStore.entries().count) 台车机密钥，尝试连接车机")
        if transport.lastDeviceIdentifier == nil || !transport.reconnectToRemembered() {
            // b131：不按写死的车机名过滤——扫描九号族设备（已知前缀或厂商广播可识别），
            // 连上后按真实广播名重建加密上下文。
            log("冷启动自动恢复：记住的设备不可用，按九号族特征扫描")
            transport.connect(name: nil)
        }
        await tryIdentifyWhenReady()
        guard transport.isReady, let id = identity, id.savedKey else {
            connecting = false
            log("冷启动自动恢复：未就绪或车机无已存密钥，跳过（可手动连接）")
            return
        }
        // b84：按蓝牙信号匹配这台车的密钥（SN 优先、GATT 名兜底）；都未命中回退最近使用的一条
        let entry = NBKeyStore.find(sn: id.serial, deviceName: deviceName)
        let keyHex = entry?.keyHex ?? NBKeyStore.loadHex(matching: nil, name: nil)
        guard let key = keyHex.flatMap(nbHexDecode), key.count == 16 else {
            connecting = false
            log("冷启动自动恢复：密钥库无 \(id.serial) 的可用密钥")
            return
        }
        do {
            try await login(key16: key)
            startContinuous()
            log("冷启动自动恢复成功：密钥库匹配 \(entry != nil ? "SN \(id.serial)" : "最近使用密钥")，已认证并开启连续刷新")
        } catch {
            log("冷启动自动恢复失败：\(error.localizedDescription)")
            connecting = false
        }
    }

    /// transport ready 后由 UI/委托触发身份读取（延迟等待特征就绪）
    func tryIdentifyWhenReady() async {
        for _ in 0..<40 {
            if transport.isReady { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        guard transport.isReady else { statusText = "GATT 通道未就绪"; return }
        // b131：连接就绪后按真实广播名重建加密上下文——PRE_COMM 初始掩码的密钥材料就是广播名，
        // 用写死的车机名会让掩码必错（换车型必失败）。
        if let advName = transport.advertisedName, !advName.isEmpty {
            rebindDevice(name: advName)
        }
        // 打印厂商广播信息：协议版本 / 型号码 / SN 长度 / 通电状态——判断老协议车机的关键依据
        if let info = transport.advertisedInfo {
            log("厂商广播：协议版本 v\(info.protocolVersion)"
                + (info.modelCodeText.map { " · 型号 \($0)" } ?? "")
                + (info.snLength.map { " · 广播SN \($0) 字节" } ?? "")
                + (info.powerConnected ? " · 已通电" : "")
                + (info.supportsLocalHandshake ? "" : " · 警告：未声明支持 0x5B/0x5C/0x5D 握手"))
        }
        log("通知已启用，开始 Encryption2 身份读取")
        do {
            _ = try await precomm()
            statusText = identity?.savedKey == true ? "已保存密钥·可登录" : "无保存密钥·需临时配对"
        } catch {
            statusText = "身份读取失败：\(error.localizedDescription)"
            log("身份读取失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 寄存器读写

    func readRegister(board: UInt8, reg: UInt8, length: Int = 2, timeoutMs: Int = 4000) async throws -> [UInt8] {
        guard authenticated else { throw NBError.notAuthenticated("车辆尚未完成 Encryption2 认证，请先配对或登录") }
        let p = try newPending(predicate: { f in f.count >= 7 && f[5] == 0x04 }, timeoutMs: timeoutMs, isInitial: false)
        let plain = NBProtocol.buildBoardPlainFrame(board: board, command: 0x01, index: reg, data: [UInt8(length)])
        log("NB-READ TX：\(nbHex(plain))（板0x\(String(format: "%02X", board)) 寄0x\(String(format: "%02X", reg)) len=\(length)）")
        try sendRequest(plain, p)
        let f = try await awaitPending(p)
        log("NB-READ ACK：\(nbHex(f))（寄0x\(String(format: "%02X", f[6]))）")
        return f
    }

    /// 写寄存器（默认 cmd 0x02 等 0x05 ACK；silent=cmd 0x03 无应答，用回读验证）
    func writeRegister(board: UInt8, reg: UInt8, dataBytes: [UInt8], timeoutMs: Int = 4000, silent: Bool = false) async throws -> [UInt8]? {
        guard authenticated else { throw NBError.notAuthenticated("车辆尚未完成 Encryption2 认证，请先配对或登录") }
        let cmd: UInt8 = silent ? 0x03 : 0x02
        let payload = [UInt8(dataBytes.count)] + dataBytes
        let plain = NBProtocol.buildBoardPlainFrame(board: board, command: cmd, index: reg, data: payload)
        log("NB-WRITE TX：\(nbHex(plain))（寄0x\(String(format: "%02X", reg)) \(silent ? "无应答" : "等 ACK")）")
        if silent {
            let ctr = try nextCounter()
            writeWire(try enc.encryptFrame(counter: ctr, plain: plain))
            return nil
        }
        let p = try newPending(predicate: { f in f.count >= 8 && f[5] == 0x05 }, timeoutMs: timeoutMs, isInitial: false)
        try sendRequest(plain, p)
        let f = try await awaitPending(p)
        log("NB-WRITE ACK（0x05）bResult=0x\(String(format: "%02X", f[7]))\(f[7] == 0x01 ? "（成功）" : "（失败码）")")
        return f
    }

    /// 限速快捷开关（nbdebug.js b93：写 DIS 0x93 两字节小端；0=不限速）
    func setSpeedLock(kmh: Int) async throws {
        let v = min(max(kmh, 0), 0xFFFF)
        _ = try await writeRegister(board: NBConstants.disBoardId, reg: 0x93,
                                    dataBytes: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)], timeoutMs: 4000)
        log("限速锁已写入 \(v == 0 ? "0（不限速）" : "\(v) km/h")")
    }

    // MARK: - IAP / OTA 底层（v1.4.6，对齐 nbdebug.js sendIapAndWait / runDisOta / runTftOta）

    /// 读当前限速状态（0x93 用户锁 + 0x48 额定上限合读）
    func readSpeedState() async throws -> (lock: Int, rated: Double) {
        let f93 = try await readRegister(board: NBConstants.disBoardId, reg: 0x93, length: 2)
        let f48 = try await readRegister(board: NBConstants.disBoardId, reg: 0x48, length: 2)
        let lock = f93.count >= 9 ? NBIAP.readIntLE(Array(f93[7...]), 0) : -1
        let raw48 = f48.count >= 9 ? NBIAP.readU16LE(Array(f48[7...]), 0) : 0
        return (lock, Double(raw48) * 0.1)
    }

    /// BFG 计量模块容量档位写入——板 0x10，无内层 [len] 前缀（对齐 writeBfgProfile）
    func writeBfgProfile(_ profile: Int, timeoutMs: Int = 4000) async throws -> [UInt8] {
        guard authenticated else { throw NBError.notAuthenticated("车辆尚未完成 Encryption2 认证") }
        let plain = NBProtocol.buildBoardPlainFrame(board: 0x10, command: 0x02, index: 0x00,
                                                    data: [UInt8(profile & 0xFF)])
        log("BFG-WRITE TX：\(nbHex(plain))（板0x10 寄0x00 profile=0x\(String(format: "%02X", profile & 0xFF))）")
        let p = try newPending(predicate: { f in f.count >= 8 && f[5] == 0x05 && f[4] == 0x10 },
                               timeoutMs: timeoutMs, isInitial: false)
        try sendRequest(plain, p)
        let f = try await awaitPending(p)
        log("BFG-WRITE ACK bResult=0x\(String(format: "%02X", f[7]))")
        return f
    }

    /// IAP 帧发送并等待应答（对齐 sendIapAndWait）
    private func sendIapAndWait(board: UInt8, cmd: UInt8, index: UInt8, data: [UInt8],
                                timeoutMs: Int, stage: String, minAckIndex: Int = -1) async throws -> [UInt8] {
        let p = try newPending(predicate: { f in
            guard f.count >= 7, f[3] == board, f[4] == NBIAP.protocol2BtId, NBIAP.isIapAckCommand(f[5]) else { return false }
            if minAckIndex < 0 || (f[6] & 0xFF) != 0 { return true }
            guard f.count >= 11 else { return true }
            return NBIAP.readIntLE(f, 7) >= minAckIndex
        }, timeoutMs: timeoutMs, isInitial: false)
        let plain = NBProtocol.buildBoardPlainFrame(board: board, command: cmd, index: index, data: data)
        try sendRequest(plain, p)
        do {
            return try await awaitPending(p)
        } catch {
            throw NBError.notAuthenticated("\(stage) 失败：\(error.localizedDescription)")
        }
    }

    /// IAP 帧发送不等应答（对齐 sendIapNoWait）
    private func sendIapNoWait(board: UInt8, cmd: UInt8, index: UInt8, data: [UInt8]) throws {
        let plain = NBProtocol.buildBoardPlainFrame(board: board, command: cmd, index: index, data: data)
        let ctr = try nextCounter()
        writeWire(try enc.encryptFrame(counter: ctr, plain: plain))
    }

    private func requireIapSuccess(_ r: [UInt8], _ stage: String) throws {
        guard r.count >= 7 else { throw NBError.notAuthenticated("\(stage) 应答过短") }
        guard r[6] == 0 else { throw NBError.notAuthenticated("\(stage) 被设备拒绝 status=\(r[6])") }
    }

    /// DIS 固件 OTA 写入（对齐 runDisOta）
    func runDisOta(_ fw: [UInt8], onStage: @escaping (String) -> Void,
                   onProgress: @escaping (Int, Int, Int) -> Void) async throws {
        let crc = NBIAP.crc(fw)
        let packetCount = (fw.count + 127) / 128
        onStage("DIS OTA：IAP BEGIN，size=\(fw.count)，packets=\(packetCount)")
        let begin = try await sendIapAndWait(board: NBIAP.disBoard, cmd: NBIAP.cmdBegin, index: 0,
            data: [UInt8(fw.count & 0xFF), UInt8((fw.count >> 8) & 0xFF),
                   UInt8((fw.count >> 16) & 0xFF), UInt8((fw.count >> 24) & 0xFF)],
            timeoutMs: 3000, stage: "DIS IAP BEGIN", minAckIndex: -1)
        try requireIapSuccess(begin, "DIS IAP BEGIN")

        var retry = 0
        var i = 0
        while i < packetCount {
            let off = i * 128
            let len = min(128, fw.count - off)
            var chunk = Array(fw[off..<(off + len)])
            while chunk.count < 128 { chunk.append(0) }
            let resp = try await sendIapAndWait(board: NBIAP.disBoard, cmd: NBIAP.cmdWrite,
                index: UInt8(i & 0xFF), data: chunk, timeoutMs: 5000, stage: "DIS IAP WRITE \(i)", minAckIndex: -1)
            let status = resp[6] & 0xFF
            if status == 5 && retry < 3 {
                retry += 1
                onStage("DIS 请求重传第 \(i + 1) 包，重试 \(retry)/3")
                continue
            }
            if status != 0 { throw NBError.notAuthenticated("DIS IAP WRITE 失败 status=\(status) packet=\(i)") }
            retry = 0
            let pct = min(99, (i + 1) * 100 / packetCount)
            onProgress(pct, i + 1, packetCount)
            i += 1
        }

        onStage("DIS 分包完成，发送 IAP CRC 0x\(String(format: "%08X", crc))")
        let cb: [UInt8] = [UInt8(crc & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 24) & 0xFF)]
        try requireIapSuccess(try await sendIapAndWait(board: NBIAP.disBoard, cmd: NBIAP.cmdCrc, index: 0,
            data: cb, timeoutMs: 5000, stage: "DIS IAP CRC", minAckIndex: -1), "DIS IAP CRC")
        onStage("DIS IAP CRC 成功，发送 IAP RESET")
        try sendIapNoWait(board: NBIAP.disBoard, cmd: NBIAP.cmdReset, index: 0, data: [])
        try await Task.sleep(nanoseconds: 1_500_000_000)
        onProgress(100, packetCount, packetCount)
        onStage("DIS OTA 完成；若蓝牙断开，等待仪表重启")
    }

    /// TFT 固件 OTA 写入（对齐 runTftOta，含 MD5 / 断点续传 / responsePackCount）
    func runTftOta(_ fw: [UInt8], onStage: @escaping (String) -> Void,
                   onProgress: @escaping (Int, Int, Int) -> Void) async throws {
        let md5 = NBIAP.md5(fw)
        let crc = NBIAP.crc(fw)
        var beginPayload: [UInt8] = [UInt8(fw.count & 0xFF), UInt8((fw.count >> 8) & 0xFF),
                                     UInt8((fw.count >> 16) & 0xFF), UInt8((fw.count >> 24) & 0xFF)]
        beginPayload.append(contentsOf: md5)
        onStage("TFT OTA：trans_mode=5，IAP BEGIN，size=\(fw.count)")
        let br = try await sendIapAndWait(board: NBIAP.tftBoard, cmd: NBIAP.cmdBegin, index: 0,
            data: beginPayload, timeoutMs: 5000, stage: "TFT IAP BEGIN", minAckIndex: -1)
        try requireIapSuccess(br, "TFT IAP BEGIN")

        let bd = Array(br.dropFirst(7))
        let newProtocol = bd.count >= 3
        let responsePacketCount = newProtocol ? NBIAP.readU16LE(bd, 1) : 0
        var resumeIndex = 0
        if newProtocol && bd.count >= 7 && (bd[6] & 0x80) == 0 { resumeIndex = NBIAP.readIntLE(bd, 3) }
        let packetCount = (fw.count + 127) / 128
        var idx = resumeIndex > 0 ? resumeIndex + 1 : 0
        guard idx >= 0 && idx <= packetCount else {
            throw NBError.notAuthenticated("TFT 断点索引非法：\(resumeIndex)/\(packetCount)")
        }
        onStage("TFT IAP BEGIN 成功；responsePackCount=\(responsePacketCount)，resumeIndex=\(resumeIndex)，共 \(packetCount) 包")

        var retry = 0
        var lastPct = -1
        while idx < packetCount {
            let off = idx * 128
            let len = min(128, fw.count - off)
            let chunk = Array(fw[off..<(off + len)])
            let needResponse = !newProtocol || responsePacketCount == 0 || ((idx + 1) % responsePacketCount == 0) || idx == packetCount - 1
            let indexField: UInt8 = !newProtocol ? UInt8(idx & 0xFF) : (responsePacketCount > 0 ? UInt8(idx % responsePacketCount) : 0)
            var ackStatus = 0
            var ackIndex = idx
            if needResponse {
                let minAck = newProtocol && responsePacketCount > 0 ? max(0, idx - responsePacketCount + 1) : idx
                let rr = try await sendIapAndWait(board: NBIAP.tftBoard, cmd: NBIAP.cmdWrite,
                    index: indexField, data: chunk, timeoutMs: 5000, stage: "TFT IAP WRITE \(idx)", minAckIndex: minAck)
                ackStatus = Int(rr[6] & 0xFF)
                let rd = Array(rr.dropFirst(7))
                if rd.count >= 4 { ackIndex = NBIAP.readIntLE(rd, 0) }
            } else {
                try sendIapNoWait(board: NBIAP.tftBoard, cmd: NBIAP.cmdWrite, index: indexField, data: chunk)
            }
            if ackStatus == 5 && retry < 3 {
                retry += 1
                idx = (ackIndex >= 0 && ackIndex < packetCount) ? ackIndex + 1 : idx + 1
                onStage("TFT 请求重传；已重试 \(retry)/3，从包 \(idx) 继续")
                continue
            }
            if ackStatus != 0 { throw NBError.notAuthenticated("TFT IAP WRITE 失败 status=\(ackStatus) packet=\(idx)") }
            retry = 0
            idx += 1
            let pct = min(99, idx * 100 / packetCount)
            if pct != lastPct || idx == packetCount { onProgress(pct, idx, packetCount); lastPct = pct }
            if idx < packetCount { try await Task.sleep(nanoseconds: 10_000_000) }
        }

        onStage("TFT 分包完成，发送 IAP CRC 0x\(String(format: "%08X", crc))")
        let cb: [UInt8] = [UInt8(crc & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 24) & 0xFF)]
        try requireIapSuccess(try await sendIapAndWait(board: NBIAP.tftBoard, cmd: NBIAP.cmdCrc, index: 0,
            data: cb, timeoutMs: 5000, stage: "TFT IAP CRC", minAckIndex: -1), "TFT IAP CRC")
        onStage("TFT IAP CRC 成功，发送 IAP RESET")
        try sendIapNoWait(board: NBIAP.tftBoard, cmd: NBIAP.cmdReset, index: 0, data: [])
        try await Task.sleep(nanoseconds: 1_500_000_000)
        onProgress(100, packetCount, packetCount)
        onStage("TFT OTA 完成；若蓝牙断开，等待仪表重启")
    }

    // MARK: - 连续刷新（b91/b114 分层轮询）

    func startContinuous() {
        guard authenticated, !contOn else { return }
        contOn = true
        lastMap = [:]
        contCursor = 0
        errStreak = 0
        contHits = 0
        tireMiss = 0
        tireCooldownUntil = .distantPast
        log("连续刷新已开启：快层约 2.5Hz（车速/功率/电压），中层 2s（电量/续航/限速），慢层 30s\(tireProbeOn ? "，胎压 2s（无 TPMS 自动退避）" : "")")
        // b76 省电：调度粒度 50ms→100ms（周期表决定实际采样频率，放宽调度减少 CPU 唤醒一半）
        contTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.contTick()
        }
    }

    func stopContinuous() {
        guard contOn else { return }
        contOn = false
        contTimer?.invalidate()
        contTimer = nil
        wasContinuousBeforeBackground = false
        log("连续刷新已停止（本轮共更新 \(contHits) 次）")
    }

    /// b76 省电：App 进后台——若正在刷新则记下意图并暂停 BLE 轮询（不清会话/不丢密钥）。
    func pauseForBackground() {
        wasContinuousBeforeBackground = contOn
        if contOn {
            contTimer?.invalidate()
            contTimer = nil
            log("App 进后台，连续刷新已暂停（回前台自动恢复）")
        }
    }

    /// b76 省电：App 回前台——仅恢复「进后台前正在刷新」的状态，不擅自启动用户手动停掉的刷新。
    func resumeFromBackground() {
        if wasContinuousBeforeBackground && authenticated && !contOn {
            contOn = true
            contTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                self?.contTick()
            }
            log("App 回前台，连续刷新已恢复")
        }
        wasContinuousBeforeBackground = false
    }

    private func publish(_ field: String, _ value: Double?) {
        DispatchQueue.main.async {
            self.tele[field] = value
            if field == "speedKmh" { self.integrateTrip(speedKmh: value) }
            // b132：档位原始值 → 标签（Dz110P Mk2 按 SN 前缀 N4DI 用 C/F/x1/x2）
            if field == "gearRaw", let v = value {
                let serial = self.identity?.serial
                let label = NBProtocol.decodeGear(raw: Int(v.rounded()), serial: serial)
                if label != self.gearLabel {
                    self.gearLabel = label
                    self.log("车机档位：\(label ?? "--")（原始值 \(Int(v.rounded()))）")
                }
            }
            // b132：车辆锁车态（0xB2 bit1）——NinebotDash v1.7.1 首选开机判定源
            if field == "disStatus", let v = value {
                let locked = (Int(v.rounded()) & 0x0002) != 0
                if locked != self.vehicleLocked {
                    self.vehicleLocked = locked
                    self.log("车辆状态：\(locked ? "已锁车/关机" : "已解锁/开机")（0xB2=0x\(String(Int(v.rounded()), radix: 16))）")
                }
            }
        }
    }

    /// 单程积分（对齐网页版 onTelemetry speedKmh 分支：Δt 上限 2s 防停等跳变）
    private func integrateTrip(speedKmh: Double?) {
        guard let v = speedKmh else { return }
        let now = Date()
        if let last = lastSpeedAt {
            let dt = now.timeIntervalSince(last)
            if dt >= 0.08 && dt <= 2 { tripKm += v / 3600 * dt }
        }
        lastSpeedAt = now
    }

    private func contTick() {
        guard contOn, authenticated, pending == nil else { return }
        let now = Date()
        let specs = NBProtocol.telemetrySpecs
        var pick: NBProtocol.TelemetrySpec?
        // b88 #136：轮转游标——从上次选中位置之后开始扫，而非恒定 index 0。
        // 慢链路上若恒从 index 0 扫，前置字段持续到期会饿死后面的功率/电量。
        for i in 0..<specs.count {
            let idx = (contCursor + i) % specs.count
            let s = specs[idx]
            let key = "\(s.board):\(s.register)"
            if now.timeIntervalSince(lastMap[key] ?? .distantPast) * 1000 >= Double(s.periodMs) {
                pick = s
                contCursor = (idx + 1) % specs.count
                break
            }
        }
        let tireKey = "\(NBConstants.tireBoardId):0x8A"
        if pick == nil, tireProbeOn, now >= tireCooldownUntil,
           now.timeIntervalSince(lastMap[tireKey] ?? .distantPast) * 1000 >= Double(NBContPeriods.tirePeriodMs) {
            pick = nil // 占位：胎压走专用分支
            readTireIfNeeded(now: now, key: tireKey)
            return
        }
        guard let spec = pick else { return }
        lastMap["\(spec.board):\(spec.register)"] = now
        Task { [weak self] in
            guard let self else { return }
            do {
                let f = try await self.readRegister(board: spec.board, reg: spec.register, length: spec.length, timeoutMs: 3000)
                self.errStreak = 0
                self.contHits += 1
                if let d = NBProtocol.decodeNbTelemetry(spec: spec, frame: f) {
                    self.publish(spec.field, d.value)
                }
            } catch {
                self.errStreak += 1
                if self.errStreak > 8 {
                    self.log("连续刷新连续 \(self.errStreak) 次失败，自动停止：\(error.localizedDescription)")
                    self.stopContinuous()
                }
            }
        }
    }

    private func readTireIfNeeded(now: Date, key: String) {
        lastMap[key] = now
        Task { [weak self] in
            guard let self else { return }
            do {
                let f = try await self.readRegister(board: NBConstants.tireBoardId, reg: 0x8A, length: 10, timeoutMs: 3000)
                let t = NBProtocol.decodeTire(Array(f[7...]))
                if let t, t.frontBar != nil || t.rearBar != nil {
                    self.tireMiss = 0
                    DispatchQueue.main.async {
                        self.tireFront = t.frontBar
                        self.tireRear = t.rearBar
                    }
                } else {
                    self.tireMissBackoff()
                }
            } catch {
                self.tireMissBackoff()
            }
        }
    }

    private func tireMissBackoff() {
        tireMiss += 1
        if tireMiss >= NBContPeriods.tireMissLimit {
            tireMiss = 0
            tireCooldownUntil = Date().addingTimeInterval(Double(NBContPeriods.tireCooldownMs) / 1000)
            log("胎压 0x8A 连续 \(NBContPeriods.tireMissLimit) 次无有效值（车型可能无 TPMS），暂停胎压读取 10 分钟")
        }
    }

    // MARK: - 设备发现（手选列表）

    func startDeviceScan(ninebotOnly: Bool = false) { transport.startDeviceScan(ninebotOnly: ninebotOnly) }
    func stopDeviceScan() { transport.stopDeviceScan() }
    var onDeviceDiscovered: ((DiscoveredDevice) -> Void)? {
        get { transport.onDeviceDiscovered }
        set { transport.onDeviceDiscovered = newValue }
    }
    func connectSelected(id: UUID) { transport.connect(identifier: id) }
}

/// 单请求锁 pending 封装
final class NBPending {
    let predicate: ([UInt8]) -> Bool
    let isInitial: Bool
    let timeoutMs: Int
    var continuation: CheckedContinuation<[UInt8], Error>?
    var timer: Timer?
    init(predicate: @escaping ([UInt8]) -> Bool, isInitial: Bool, timeoutMs: Int) {
        self.predicate = predicate
        self.isInitial = isInitial
        self.timeoutMs = timeoutMs
    }
}

enum NBLogStamp {
    static func now() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f.string(from: Date())
    }
}
