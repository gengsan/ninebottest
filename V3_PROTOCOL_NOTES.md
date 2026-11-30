# NinebotDash v1.4.1 协议实证笔记

来源：对 `NinebotDash-1.4.1-build19-unsigned.ipa` 主二进制（thin arm64、unsigned、符号完整）
的 llvm-nm + capstone 反汇编。所有 v1.4.1 地址均为实测；v1.3.8 的旧地址整体前移约 `0x3800`，已失效。
原始报告：`/tmp/v3_protocol_report.md`、`/tmp/constants_report.md`（分析会话临时目录）。

## 证据等级
- **实证**：给出地址 + 指令 + 常量值。
- **推测**：基于调用上下文的合理推断，实车需 A/B 验证。

## 车机→App 加密帧真实格式（2026-11-30 实车实证，v1.1.3 采纳）

2024 Mz MIX 实车 4 个原始通知帧（无凭证、无握手状态下车机主动推送）：

| 帧 | 总长 | byte[2] | 总长-byte[2] | 末2B 大端 |
|---|---|---|---|---|
| RX#1 | 43B | 0x1E(30) | 13 | BF DD |
| RX#2 | 13B | 0x00 | 13 | 00 03 |
| RX#3 | 15B | 0x02 | 13 | 00 05 |
| 样例 | 15B | 0x02 | 13 | 00 09 |

**结论：`5A A5 [len u8] [密文 len 字节] [tag 8B] [counter 2B 大端]`，总长 = len + 13。**
- 4 帧全部满足 总长=byte[2]+13；末 2B 大端非零递增（3→5→9），符合 counter 特征。
- len=0 时为纯心跳（仅 8B tag + counter，无密文）——RX#2 正是 13B 空载荷帧。
- **推翻旧假设**：`len 2B`（offset 2-3 小端）与「offset 6 起密文 + 16B MAC」均不成立（按旧假设读出的"长度" 6400~56578 全 >512，这正是 v1.1.2 及之前「切出 0 帧」的根因）。
- tag 8B / CBC-MAC 截断待实车解密验证；counter 大端 u16 与 v1.4.1 反汇编（0x10003c4ac rev16）一致。
- App→车机方向仍是实车证据的 10B INIT 格式（`5A A5 04 00 01 5B 00 00 00 00`，len 2B LE），两方向格式不同。

## 凭证自动发现（v1.1.5 设计，2026-12-01）

目标：连上车机后自动推出凭证存 Keychain，下次直接复用。可行性边界（实证 + 协议）：

- **SN 可 100% 自动取**：实车 GATT 名 `0WDAB2416J4314` / `1RDAH2523J0042` 即 14 字节 SN
  （NinebotCrypto 文档：0x5B 应答 SN @offset16 长 14B，与本车机名格式一致）。
- **appEnc 不可从 BLE 推出（高熵情况）**：它是绑定期由云端/官方 App 生成的密钥材料，
  认证帧用它派生 key 加密，形成先有鸡还是先有蛋——嗅探无明文突破口。只有默认值 /
  弱派生值时才可能被字典命中（本实现覆盖空/0000/1234/SN 变体/广播 mfg/UUID 等 40 种）。
- **默认密钥路径**：`NinebotCrypto` 实证 default key = `MD5({2,4}常量 ‖ 反向设备标识)`；
  其中 `{2,4}` 常量与本固件 `counterPrefix` @0x1001e4f90 完全相同。仅当车机仍是出厂
  未绑定状态时命中；已绑官方 App 的车机密钥已换成派生值，此路径落空。iOS 拿不到真实
  MAC，用 GATT 名（SN ASCII）变体作标识。
- **MIC 校验 oracle**：车机无凭证也主动推加密帧（RX#2/#3 实证 `5A A5 [len] [tag8] [counter2BE]`，
  总长=len+13、counter 递增非零）。用候选 key 对同一帧试 MIC，命中即证明 key 正确，
  无需车机配合。`verifyCapturedFrame` 同时试：现有 CBC-MAC 截断8B/完整16B、以及
  标准 RFC3610 CCM-MAC（nonce 前缀前13B/后13B 两种布局）。
- **诚实失败**：MIC 全落空时日志明确写"车机已绑定官方 App 高熵密钥，BLE 无法推出，
  请导出 appEnc 或备份提取"，不伪造成功、不覆盖已有凭证。

## V3 认证（实证）

| 项 | 结论 | 地址 |
|---|---|---|
| 帧魔术 | `5A A5` | 0x100039a90/a9c |
| 命令字 | `60 06` 在帧内 **offset 5–6**（不是尾部）；`60 05` 为请求 | 0x100039aa8/ab4、build60056 @0x100043f98 |
| 0x6006 载荷 | TLV tag `0x18`，AES-128-CCM 解密，tagLength=**16**，SN 作 AAD | 0x10003a1b4(16)、0x10003a1cc(SN) |
| 应答帧最小长 | 9（6006）/ 13（加密读帧） | 0x100039a80 / 0x10003c454 |
| 加密读帧尾 | 2 字节 counter，**大端 u16**，非 0 | 0x10003c4ac/ldurh、0x10003c4b0/rev16 |
| AES | AES-128-ECB：`CCCrypt(0, AES128, 2=ECB, key16, iv=NULL, block16)` | 0x1000430f4、0x100043194..1ac |
| CCM | RFC3610：key16 / nonce 7..13 / tag 4..16 偶数 / counter block=flags‖nonce‖counter_BE | 0x100043058、0x100043804 |
| nonce13 | 常量 `{4,8}`(16B) + counter 大端 4B | makeNonce13 @0x10003fac8、常量 @0x1001e5f70 |
| CTR/CBC-MAC block | 常量 `{2,4}`(16B) + 块序号（从 1 递增） | ctrXOR @0x10003fb74、常量 @0x1001e4f90 |
| CBC-MAC 输出 | **16 字节**（非 4 字节） | cbcMAC @0x10003fdb8、0x10003ff44..0x1000400b8 |

**nonce 前缀常量**（实证）：
- nonce13：`04 00 00 00 00 00 00 00 08 00 00 00 00 00 00 00`
- counter block：`02 00 00 00 00 00 00 00 04 00 00 00 00 00 00 00`

## 密钥派生（部分实证）

- 使用 `CryptoKit.Insecure.SHA1`（witness @0x10000f0cc、update @0x100422f8）。
- cfc @0x10003ec68：50B 拼接缓冲 @0x10003ee24、`prefix(16)` @0x10003eed8、
  SHA1 更新链 4 次 @0x10003eefc/0x10003f080/0x10003f094、32B 输出缓冲 @0x10003f06c。
- 第一段疑似 `SN.prefix(16)`、第二段 16B 零填充。
- **推测（未定论）**：拼接顺序 `SN.prefix(16) ‖ 16B零 ‖ SN.prefix(16) ‖ appEncKey`。
  `0x1001e1750` 桩符号因 `__DATA_CONST,__got` 无法逐指令确认是 append 还是 SHA1.update。
  → 实车握手失败时，切换 `V3KeyDerivation.deriveAESKeyAlternative` 做 A/B。

## 无实证的部分（不要照抄）

- **SET_PWD / 5D 01**：V3 路径未找到；唯一 `#0x5d` @0x10003be84 是 diagnostic 字符串里的 ASCII `']'`。
- **0x6005 帧逐字节布局**：因 Swift `Data.append` 内联未还原，需结合 `MockV3VehicleResponder.buildMock6006` 与抓包。
- **checksum 算法**：`V3Auth.checksum` @0x100043e6c 未逐指令分析（疑累加和/异或）。
- **MIC key 与 aesKey 是否同一把**：未见独立 MIC key，`aesKey` getter @0x10003ec08 待核对。

## 寄存器与常量（实证）

### defaultTwoWheeler（init @0x100015f60，池 @0x1001e4f40）
全 board=1 / len=2 / enabled=1，共 11 个寄存器：
`0x26 0xBD 0xB5 0x33 0xAF 0x25 0x24 0x27 0xB9 0xBA 0xB2`

scooterGT3（init @0x10001649c，池 @0x1001e4f70）：
`0x26 0xBD 0xB5 0xB9 0xBA 0xB2 0x16`(len 3)

### voltageProbeCandidates（getter @0x100016ac4）
- (board 1, 0x33, len 2) scale 0.01 "主控"
- (board 1, 0xB1, len 2) scale 0.01
- (board 7/6/5, 0x1A, len 2) scale 0.1 "BMS1/2/3"
- scale 常量实证：0x1001e4fa8=0.01、0x1001e4fc8=0.1

### OCV 断点表（11 点，重大修正）
| 体系 | 池地址 | 11 点电压 |
|---|---|---|
| chem0（三元锂） | 0x100259690 | 3.20/3.48/3.58/3.63/3.67/3.72/3.78/3.86/3.95/4.06/4.20 |
| chem1（磷酸铁锂） | 0x100259710 | 2.85/3.12/3.20/3.23/3.25/3.27/3.29/3.31/3.33/3.36/3.50 |
| chem2（铅酸） | 0x100259790 | 10.5/11.4/11.75/11.98/12.16/12.32/12.48/12.64/12.80/12.98/13.2 |

**SOC 锚点 = index × 10**（0,10,...,100），非 16/33/50/66/83。
插值 `soc = base + 10*(V-Vlow)/(Vhigh-Vlow)`，下限钳 0.0001 @0x10004bd10。
platform = 标称电压整数 48/60/72。chemistry 枚举 0/1/2。

### TimingConfig.standard（init @0x1000215a8，实例 @0x1002658e0）
```
authTimeout=5.0        requestTimeout=0.45     pollInterval=0.04
registerCooldown=15.0  maxRegisterCooldown=300 maxConsecutiveTimeouts=4
maxConsecutiveMACErrors=2  reconnectBase=2.0   reconnectMax=15.0
tftCommandTimeout=1.5  tftRetryDelay=1.5       tftMaxStartAttempts=3
```
对比旧值修正：registerCooldown 2→15、maxMACErrors 15→2、reconnectBase 1.5→2.0。

### HeartbeatPacer 默认（@0x100006a70）
```
minSend=0.85  backlogRtt=850  cleanRtt=736
drainTrigger=3  maxSkip=2(clamp3)  drainCooldown=12
钳位：minSend≥0.2 / cooldown≥2.0
```

### BatterySettingsConfig.default（init @0x100046fb0，实例 @0x100265968）
`scanInterval=20.0`、`capacityAh=32.0`，其余 false/0/nil。
nominalVoltage / internalResistance 不在该结构，属 VoltageBatteryEstimator @0x10004eb0c。

### NinebotRegisterSpec
board UInt8 / register UInt8 / length UInt8（读取字节数，默认 2）/ enabled Bool（是否轮询）。
