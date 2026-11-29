# MzMixKit（原生 iOS Swift 全新实现）

面向 **2024 款九号 Mz MIX** 的原生 iOS 工具。参考 NinebotDash v1.4.1 IPA 的模块划分与算法，
按本车硬件重新落地。本轮范围：**可验证闭环**（BLE 免确认连接 + 遥测 + OCV 电量 +
主题渲染 + v1.4.1 简易导航 HUD）。投屏层（私有指令 0x71/0xF7）留待实车定标。

> **出 IPA**：本机 Windows 无法编译 Swift，走云端 macOS。完整步骤见 [`BUILD-IPA.md`](BUILD-IPA.md)
> （GitHub Actions 已内置于 `.github/workflows/build-ipa.yml`，push 即自动出未签名 IPA）。

## 应用内自更新（SideStore 源，IPA 由 CI 自动发布于 dist/）

App 内置版本检查：启动后与手动点「更新」按钮都会拉取仓库根的 [`apps.json`](apps.json)
（AltStore/SideStore 兼容源），发现新版本弹窗提示。点「立即更新」调
`sidestore://install?url=<IPA>` 交给 SideStore **下载 + 签名 + 安装**，实现一键自更新；
未装 SideStore 则降级为浏览器打开下载链接。

- **CI 自动维护源**：每次构建成功后把 IPA 复制到 `dist/`、更新 `apps.json` 的
  version/build/size/date/sha256 并推回 main；`CFBundleVersion` 用 `GITHUB_RUN_NUMBER` 打戳。
- **版本判定**：只看 `CFBundleShortVersionString` 语义版本，升版才提示（build 号不参与，避免误报）。
- **一次性配置**（iPhone 上）：
  1. 装 SideStore + LocalDevVPN + iLoader 导入配对文件（见 SideStore 文档）。
  2. 打开 `sidestore://source?url=https://raw.githubusercontent.com/gengsan/ninebottest/main/apps.json` 订阅源。
  3. 之后 App 内「立即更新」即可；SideStore 也可在源里看到 MzMixKit 并刷新签名。
- **托管**：GitHub 原生 raw 地址（按你的选择）；国内移动网络可能较慢。

## 证据等级约定

| 等级 | 含义 |
|---|---|
| A | IPA 反编译实证（符号 / 反汇编常量），v1.4.1 与 v1.4.0 比对确认 |
| B | 本车历史实车日志验证（多次长会话零断链） |
| C | 业界参考 / 合理推断，需实车确认 |
| D | 未完成定标，仅保留框架 |

## 功能与证据

| 模块 | 状态 | 证据 |
|---|---|---|
| BLE NUS 链路（服务发现/订阅/复用已连接设备） | 已实现 | B（实车 1572 行长会话） |
| 帧解析 5A A5 + CRC16 + 分包 | 已实现 | A（FrameAccumulator 12 方法未变） |
| V3 认证（0x6005/0x6006 + AES-CCM tag16 + SN 作 AAD） | 见 `BLE/V3SessionCipher.swift` | A |
| 寄存器遥测（0x26/0xB5/0xBD/0xAF/0xB1） | 已实现 | B |
| 电压探测候选（0x33、0xB1、BMS 0x1A） | 已列入，默认关闭 | A，需本车确认 |
| OCV 电量估算（**11 点** × 3 化学体系 + SOC 步进 10 + 内阻补偿） | 已实现 | A |
| RTT 自适应心跳 | 已实现 | A（HeartbeatPacer 22 方法未变） |
| CoreGraphics 主题渲染（3 套 + 拼接屏左区布局） | 已实现 | A 算法 / C 布局比例 |
| 高德骑行导航 + v1.4.1 简易导航 HUD | 已实现 | A |
| TFT 投屏（H.264/KCP/UDP 5012/5013） | 未实现 | D —— 本车是私有 0x71 + 0xF7 |

## v1.4.1 相对 v1.4.0 的实际增量（符号实证）

- 新增 7 个 / 删除 4 个 NinebotDash 自有符号（2322 → 2325），**全部在导航渲染层**。
- `DashboardController.navSimpleModeEnabled`（@Published + didSet 即时刷新）
- `CyclingNavigationEngine.update(..., simpleMode: Bool)`（简易模式跳过底图）
- `NavigationHUDState.simpleMode` + 新 init 签名
- `aeroLargeTurnDist` 取代 `aeroShortMeters`（字号放大）
- `drawAeroSimpleNavViewport`（纯黑画布 + 超大箭头 + 巨幅距离 + 剩余公里）
- **BLE 核心 13 个类型的方法数逐个相等**，无任何协议改动。

## 反编译实证修正（相对早期 v1.3.8 认知）

详见 `V3_PROTOCOL_NOTES.md`。几处已按 v1.4.1 实证改正：
- `60 06` 是帧内 offset 5–6 的**命令字**，非尾部；读帧尾 2B 是大端 counter。
- CBC-MAC / CCM tag 为 **16 字节**；nonce 前缀常量 `{4,8}`、counter block `{2,4}`。
- OCV 是 **11 点表、SOC 步进 10**（非 7 点/16-33-50-66-83）。
- TimingConfig：registerCooldown=15、maxMACErrors=2、reconnectBase=2.0（+2 个 tft 新字段）。
- **SET_PWD / 5D 01 在 IPA 中无实证**，当前按实车已知流程保留，需抓包校准。
- SHA1 密钥拼接顺序未逐指令确认，提供了 `deriveAESKeyAlternative` 供 A/B。

## 编译（在 Mac 上）

需要 Xcode 15+ 与 XcodeGen。

```bash
cd MzMixKitSwift
xcodegen generate
open MzMixKit.xcodeproj
```

在 Xcode 中：
1. 选择你的开发团队签名（TARGETS → Signing & Capabilities）。
2. 目标设备选你的 iPhone，Cmd+R 安装；或用 Sideloadly / AltStore 侧载导出的 IPA。
3. 首次启动在设置页填入：
   - 车机 GATT 名（默认 `0WDAB2416J4314`）
   - 从九号 App 导出的 `appEnc` 原文与车辆 SN（存 Keychain，不写日志）
   - 高德 **Web服务** 类型 key（IP 白名单留空）
4. 回到首页点「连接仪表」；近场且官方 App 已彻底划掉后台时，免确认解锁链应自动完成。

> 当前开发环境为 Windows，无法在此编译 iOS 工程。源码按 Xcode 15 / Swift 5.9 编写，
> 需在 Mac 上做最终编译验证。

## 实车验证清单

1. 连接：确认 `AUTH → 5D 01` 三段式零按键通过，记录握手耗时。
2. 遥测：跑 3 分钟，确认 0x26 车速跟随车机屏、0xB5 电量同步、0xBD 功率、0xAF 续航。
3. 电压：打开探测候选，确认 0xB1 是否跟随骑行/充电变化；0x33 与 BMS 0x1A 是否有回包。
4. 电量：对比软件 OCV 估算与车机屏电量百分比，记录偏差。
5. 导航：规划一条 3km 骑行路线，分别关/开简易模式，确认左区渲染与原厂右区无冲突。
6. 拼接屏比例：用实车截图校准 `MzMixLayout.writableRatio`（默认 0.62）与上下避让。

## 目录结构

```
MzMixKit/
  App/        App 入口
  BLE/        NUS 传输、帧解析、分包、心跳、凭证、V3 加解密与会话
  Telemetry/  寄存器规格、车型 Profile、遥测快照
  Battery/    电压→SOC 估算
  Render/     DashCanvas / 主题 / Mz MIX 布局 / v1.4.1 简易导航视口
  Navigation/ 高德客户端、几何、导航引擎、HUD 模型
  UI/         SwiftUI 界面与控制器
```

<!-- build-trigger 20261129221314 -->
