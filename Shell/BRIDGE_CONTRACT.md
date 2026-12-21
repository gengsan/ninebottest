# MzMixKitShell — JS Bridge 契约

## 架构

```
WKWebView (网页层：UI + 九号协议 + Encryption2 + 遥测 + OTA)
   │  navigator.bluetooth（由 webble-polyfill.js 模拟）
   ▼
webble-polyfill.js  ──window.webkit.messageHandlers.nbBridge.postMessage──▶  Swift NBBridge
   ◀──────────── window.__nbBLEEvent(json) ────────────────────────────────  Swift NBBridge
   ▼
CoreBluetoothTransport (复用现有 IPA 传输层)
```

## 设计原则

1. **网页业务代码零改动**：polyfill 完整实现 Web Bluetooth API 子集，nbdebug.js 不用改一行。
2. **协议层留在 JS**：加密、counter、帧解析、固件目录全在网页，原生只做 BLE 字节透传。
3. **异步统一用 callbackId**：JS→Native 每个命令带 `cb` 整数 id，Native 用 `__nbCallback(id, ok, data)` 回。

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

## 热更新

- 启动时读 `Documents/web/`（沙盒），不存在则从 Bundle 的 `webroot/` 复制过去（首次启动）。
- 随后异步 GET `HOTUPDATE_URL/manifest.json`（版本 JSON），若 `version > 本地 version`，下载 zip 覆盖 `Documents/web/`。
- WKWebView 以 `loadFileURL(Documents/web/index.html, allowingReadAccessTo: Documents/web)` 加载——`fetch('fw/xxx')` 走本地文件，同目录允许。
- 资源版本与主 App 版本解耦：改网页只发 manifest + zip，不用重装 IPA。

## 未改动项（网页已实现，直接复用）

配对/认证/遥测/OTA（DIS+TFT）/BMS 扫描/限速读写/连续刷新/多车密钥库/配对诊断/固件目录 17 款/主题引擎/定位仪表。
