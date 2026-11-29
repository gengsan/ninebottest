# MzMixKit Swift 版 · 出 IPA 操作说明

本工程是**全新纯 Swift/SwiftUI** 实现（对照 NinebotDash v1.4.1 反编译实证 + 2024 Mz MIX 硬件适配）。
本机是 Windows，无 Xcode/iOS SDK，**无法本地编译**；按既定路线走**云端 macOS 编译**。

## 一、为什么必须云端（本机实测结论）

| 能力 | 本机状态 |
|---|---|
| `swiftc -parse`（语法） | ✅ 可用，25 文件全过 |
| `swiftc -typecheck`（类型） | ❌ Windows SDK 缺 UCRT C 头（`stdlib.h`/`errno.h` 等），无法建 C 模块 |
| SwiftUI / CoreBluetooth / CommonCrypto 模块 | ❌ 本机无 iOS 版 `.swiftmodule` |
| 本机交叉链 iOS | ❌ Swift for Windows 的 ld64.lld 被裁剪成只支持 COFF |

**旁证**：本机 v3.54 那版 MzMixKit IPA 是 Objective-C + WKWebView 壳（llvm-mingw 交叉链），不是 Swift——Swift 工程从未在本机编过。

## 二、云端编译（GitHub Actions，推荐）

工程已内置 `.github/workflows/build-ipa.yml`（`macos-15` runner，xcodegen → 未签名 xcodebuild → Payload 打 ipa → artifact）。

步骤：
1. 把本目录推到 GitHub 的一个新仓库（仓库根 = 本目录，含 `project.yml` 和 `.github/`）。
   ```bash
   cd MzMixKitSwift
   git init && git add . && git commit -m "MzMixKit Swift v1.0"
   git remote add origin https://github.com/<你的账号>/mzmixkit-swift.git
   git push -u origin main
   ```
2. GitHub 网页 → Actions → 确认 "Build MzMixKit Unsigned IPA" 跑完（绿色）。
3. 点进该次 run → 页面底部 Artifacts → 下载 `MzMixKit-unsigned-ipa`（zip，内含 `.ipa`）。
4. Windows 侧用 **Sideloadly** 打开该 IPA，Apple ID 签名安装（7 天续签，流程同 v3.54）。

> 触发条件：push 到 main/master，或在 Actions 页手动 "Run workflow"。

### 实测状态（2026-11-29，已跑通）

- **仓库**：`https://github.com/gengsan/ninebottest`（私有仓库 MzMixKitSwift 无写权限，改用 public 的 ninebottest）
- **CI 结果**：✅ `completed success`（run `46268009243`），iPhoneOS18.2 SDK 编译
- **产物**：`MzMixKit-unsigned.ipa`（209KB，artifact `MzMixKit-unsigned-ipa`）
  - arm64 Mach-O，bundle id `com.gs.mzmixkit`，minOS 16.0
  - SHA256 `342591324960239c2b8b7ad5f791a4b7049b364d073a1dd68f7f58ec09bb9bd1`
- **修正记录**：首编（run `46267830297`）失败 2 处类型错误，已修：
  1. `GeoCoordMath.swift`：`GeoPoint` 内 `Self.wgs84ToGCJ02` → `GeoCoordMath.wgs84ToGCJ02`
  2. `V3SessionCipher.swift:149`：`kCCEncrypt`/`kCCAlgorithmAES128` 显式转 `CCOperation`/`CCAlgorithm`
- **推送凭据**：fine-grained PAT 需同时具备 `Contents: RW` + `Workflow: RW`（后者是修改 `.github/workflows/` 必需），否则 GitHub 拒绝。
- 下载命令（需 token）：`curl -L -H "Authorization: Bearer <TOKEN>" <artifacts/<id>/zip>`

### 装机失败修复：`CFBundleExecutable` 缺失（21:49）

- **现象**：第一版 IPA（SHA `34259132…`）用 Sideloadly 安装到 iOS 26.4.1 报
  `Installation failed: MissingBundleExecutable ... has missing or invalid CFBundleExecutable in its Info.plist`。
- **根因**：自定义 `Info.plist` 里没有 `CFBundleExecutable` 键；Xcode 用 `INFOPLIST_FILE`
  时不会自动补这个键。上一轮校验时读到 `CFBundleExecutable = None` 误判为占位符，漏检。
- **修复**：提交 `167d6b0`，在 Info.plist 显式写入 `CFBundleExecutable=MzMixKit`、
  `CFBundleName=MzMixKit`、`CFBundlePackageType=APPL`。
- **新 CI 成功**（run `46269348952`），新 IPA SHA `6f573afc…4fb`，实测 IPA 内
  `CFBundleExecutable='MzMixKit'` 且可执行文件存在（828KB）。已覆盖工作区 IPA。
- **教训**：用自定义 Info.plist 时必须显式写 `CFBundleExecutable`/`CFBundlePackageType`；
  校验 IPA 不能只看 bundle id，必须确认 `CFBundleExecutable` 有值且对应二进制存在。

### 应用内自更新（SideStore 源）已跑通（22:20）

- **机制**：App 读 GitHub raw 的 `apps.json`（AltSource 格式）检查版本 → 发现新版弹窗 →
  「立即更新」调 `sidestore://install?url=<IPA>` 交给 SideStore 下载+签名+安装；未装则降级浏览器下载。
- **实证链路**（run `46272048872` success）：
  - CI 出包后自动把 IPA 提交到 `dist/MzMixKit-unsigned.ipa`，并更新 `apps.json` 的 build/size/date/sha256。
  - main 最新提交 `e7440fd`（CI 自动 commit，`[skip ci]` + paths-ignore 双保险不触发循环）。
  - raw 下载链接实测 HTTP 200、`application/octet-stream`、257485 字节，SHA256 与 apps.json 一致。
  - Info.plist：CFBundleShortVersionString=1.0.0、CFBundleVersion=12（CI 用 GITHUB_RUN_NUMBER 打戳）。
- **版本判定**：只看语义版本（1.0.0），升 version 才提示；build 号不参与，避免误报。
- **CI 踩坑**（本轮修复）：
  1. `git add dist/*.ipa` 被 `.gitignore` 拒绝 → 改 `git add -f`。
  2. `paths-ignore` 含 `**.md`，纯 README/空 commit 不触发 workflow → 必须改 `.swift`/`.yml` 触发。
  3. GitHub API（contents / git database）创建的 commit **不触发 Actions** → 更新代码必须走真 git push。
- **用户一次性配置**：装 SideStore + LocalDevVPN + 配对文件，订阅
  `sidestore://source?url=https://raw.githubusercontent.com/gengsan/ninebottest/main/apps.json`。

## 三、Mac 本地编译（可选）

```bash
bash build-ipa.sh
```
前置：`brew install xcodegen`，已装 Xcode 15+。产物 `build/MzMixKit-unsigned.ipa`。

## 四、本轮静态审查已修的问题

| # | 问题 | 处理 |
|---|---|---|
| 1 | `V3SessionCipher` 原为 struct，`encryptRead` 修改 counter；`guard let cipher` 局部副本会丢递增且 let 常量不能调 mutating | 改为 `final class`（对齐 IPA 的 `V3SessionCipherC`），counter 在握手/轮询间持续递增 |
| 2 | 脚本 CRLF / 权限 | `build-ipa.sh` 强制 LF + 0755 |

其余 25 文件的括号配对、方法签名、枚举 case（含 `.handshaking`）、类型引用均已交叉核对一致。
`@MainActor` 与 SwiftUI Binding setter / `UIView.draw` 的并发标注在 Swift 5.9 模式下是 warning，不阻断编译；
若云端开启 strict concurrency 报错，再逐点加 `@MainActor` 或 `Task { @MainActor in ... }`。

## 五、首次实车验证清单（装好后）

按优先级：
1. **V3 握手能否通过**（最高优先）——失败时按 `V3_PROTOCOL_NOTES.md` 的 A/B 清单：
   先切 `V3KeyDerivation.deriveAESKeyAlternative`（SHA1 拼接顺序），再核对 0x6005 帧布局。
2. 寄存器遥测：0x26 车速 / 0xB5 电量 / 0xBD 功率 / 0xB1 电压 / 0xAF 续航是否有回包。
3. OCV 电量：11 点表 + SOC 步进 10，需按本车 20S 大单体校准 `seriesCount` / `nominalVoltage`。
4. v1.4.1 简易导航 HUD：设置页开关切换是否即时刷新画布（纯黑大箭头 + 巨幅距离）。
5. 投屏：**本轮未实现**（Mz MIX 拼接屏私有指令 0x71/0xF7 未定标，与 IPA 的 UDP+H.264 是两套协议）。

## 六、证据边界（如实记录）

- 已实证：v1.4.1 相对 v1.4.0 无 BLE 协议改动（符号 2322→2325，增量全在导航渲染）。
- 已实证：AES-128-CCM tag=16 / SN 作 AAD / nonce 前缀 {4,8} / counter 大端 u16 / OCV 11 点步进 10 / TimingConfig 三处修正值。
- 未实证（按实车已知流程保留，标注待校准）：SET_PWD + 5D 01 三段式逐字节布局、SHA1 拼接顺序、0x6005 帧逐字节布局、Mz MIX 拼接屏左区可写比例（默认 0.62）。
