# MzMixKitShell — JS Bridge 契约

## 架构（v1.1.0 瘦壳：在线优先 + 本地缓存）

```
                ┌─ 在线：WKWebView 直接加载线上网页（带 sharecode cookie）─→ 与线上 100% 一致
   加载源 ──────┤
                └─ 离线：加载 Documents/web 本地缓存副本 ──────────────────→ 断网功能持续可用

   WKWebView (网页层：UI + 九号协议 + Encryption2 + 遥测 + OTA)
      │  navigator.bluetooth（由 WKUserScript 注入的 webble-polyfill.js 模拟）
      ▼
   webble-polyfill.js  ──window.webkit.messageHandlers.nbBridge.postMessage──▶  Swift NBBridge
      ◀──────────── window.__nbBLEEvent(json) ────────────────────────────────  Swift NBBridge
      ▼
   CoreBluetoothTransport (复用现有 IPA 传输层，原生接口固化在壳子里)
```

### 缓存同步（改网页即生效，不用升级 IPA）

- 壳子每 30s + 每次回前台，GET 线上 `index.html` 算 SHA256，与本地缓存版本比对。
- hash 变化 → 逐文件下载网页静态资源到 staging → 原子替换 `Documents/web`（固件目录保留）。
- 离线状态下缓存更新 → 自动 reload 呈现最新内容；在线状态界面本就是远端最新，不打断操作。
- `NWPathMonitor` 监听网络：断网切本地缓存，恢复联网切回远端并立即同步。
- **版本信号取自网页本身**，网页照常发布即可，无需维护额外 manifest/version.json。

## 设计原则

1. **网页业务代码零改动**：polyfill 由壳子用 `WKUserScript` 在文档开始处注入到线上页面，完整实现 Web Bluetooth API 子集，nbdebug.js 不用改一行。
2. **原生接口提前固化**：所有 iOS 侧能力（BLE 扫描/连接/读写/通知/广播/保活）都在壳子里实现好，网页只调标准 `navigator.bluetooth`，网页变动不涉及原生改动。
3. **协议层留在 JS**：加密、counter、帧解析、固件目录全在网页，原生只做 BLE 字节透传。
4. **异步统一用 callbackId**：JS→Native 每个命令带 `cb` 整数 id，Native 用 `__nbCallback(id, ok, data)` 回。

## JS → Native 命令（postMessage `{cmd, cb, ...}`）

| cmd | 参数 | 回调用 | 说明 |
|---|---|---|---|
| `scan` | `{ninebotOnly}` | 立即回 `{devices:[{id,name,rssi}]}`（扫描 4s 后汇总） | 对应 requestDevice 的列表 |
| `connect` | `{id}` | 连接+发现完成后回 `{services:[{uuid,chars:[{uuid,value?}]}]}` | GATT connect + discover |
| `write` | `{data:[bytes]}` | 写完成回 `{}` | writeValue |
| `disconnect` | `{}` | 回 `{}` | GATT disconnect |
| `notify` | `{on}` | 回 `{}` | startNotifications / stop |
| `getAdv` | `{}` | 回 `{name, mfg:[bytes], modelCode, snLen}` | **补齐网页读不到厂商广播的短板** |
| `log` | `{level,text}` | 无回调 | 原生日志桥接（可选） |
| `setKeepAlive` | `{on}` | 回 `{}` | 后台保活（原生 BGTask / 连接保活） |
| `sysNotify` | `{title, body, sound}` | 回 `{}`（`cb=-1` 时无需回调） | v1.1.4：投递 iOS 系统级本地通知（UNUserNotificationCenter，前台横幅 + 锁屏/后台可见，无需 APNs；首次按需请求权限） |

## Native → JS 事件（`window.__nbBLEEvent(json)`）

| type | 字段 | 说明 |
|---|---|---|
| `disconnected` | `{}` | 触发 device 的 `gattserverdisconnected` 监听 |
| `notification` | `{data:[bytes]}` | 触发 characteristic 的 `characteristicvaluechanged` |
| `state` | `{state}` | 连接状态日志 |
| `error` | `{message}` | 传输层错误 |

## UUID 映射

- Nordic UART：service `6E400001-B5A3-F393-E0A9-E50E24DCCA9E`，TX `6E400002`，RX `6E400003`
- 九号定制：service `6e400001-0000-0000-006e-696e65626f74`，TX `6e400002-...-006e...`，RX `6e400004-...-006e...`（另有 legacy `6e400003-...-006e...`）
- Device Name：service `0000180A-0000-1000-8000-00805F9B34FB`，char `00002A00-...`

全部复用 `NinebotNUSConstants.swift`，原生已实现双档位发现与 RX 候选优先级。

## 缓存同步（v1.1.0）

- 启动时 `ensureBaseline()`：Bundle/webroot → Documents/web（首次 / App 升级后强制刷新）。
- 在线优先加载远端；离线加载 `loadFileURL(Documents/web/index.html, allowingReadAccessTo: Documents/web)`——`fetch('fw/xxx')` 走本地固件，同目录允许。
- 同步：GET 远端 index.html 算 SHA256，变化则下载 8 个静态资源到 staging，`replaceItemAt` 原子替换，固件目录就地保留。
- polyfill 始终用壳子内置版（WKUserScript 注入），不被远端缓存覆盖；本地基线 index.html 的 `<script>` 标签由 polyfill 幂等守卫兜底。
- 资源与 App 版本解耦：改网页只发线上，壳子自动感知，不用重装 IPA。

## 未改动项（网页已实现，直接复用）

配对/认证/遥测/OTA（DIS+TFT）/BMS 扫描/限速读写/连续刷新/多车密钥库/配对诊断/固件目录 17 款/主题引擎/定位仪表。
