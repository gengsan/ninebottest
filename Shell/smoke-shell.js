/* smoke-shell.js —— MzMixKitShell 全量功能验证
 * 1. polyfill 完整模拟 navigator.bluetooth 的 7 方法 + 事件
 * 2. Swift bridge 命令覆盖 polyfill 所有调用点（契约对齐）
 * 3. 内嵌资源完整（网页 8 文件 + vendor + 17 固件 + polyfill 引用）
 * 4. 工程配置：独立 bundle id、后台保活、蓝牙权限、folder resource
 * 5. 热更新：manifest 机制、基线复制、版本比较
 * 运行：node smoke-shell.js
 */
'use strict';
const fs = require('fs');
const path = require('path');
let pass = 0, fail = 0;
function check(name, cond, extra) {
  if (cond) { pass++; console.log('PASS ' + name); }
  else { fail++; console.log('FAIL ' + name + (extra ? ' :: ' + extra : '')); }
}
const W = __dirname;
const read = f => fs.readFileSync(path.join(W, f), 'utf8');

const poly = read('MzMixKitShell/webroot/webble-polyfill.js');
const nbdebugSrc = read('MzMixKitShell/webroot/nbdebug.js');
const nbdebugRead = function () { return nbdebugSrc; };
const bridge = read('MzMixKitShell/BLE/NBBridge.swift');
const transport = read('MzMixKitShell/BLE/CoreBluetoothTransport.swift');
const hotupd = read('MzMixKitShell/Web/HotUpdater.swift');
const webview = read('MzMixKitShell/Web/WebShellView.swift');
const app = read('MzMixKitShell/App/MzMixKitShellApp.swift');
const plist = read('MzMixKitShell/Info.plist');
const project = read('project.yml');
const html = read('MzMixKitShell/webroot/index.html');
const contract = read('BRIDGE_CONTRACT.md');

console.log('--- 1. polyfill API 完整性 ---');
check('requestDevice 实现', /requestDevice:\s*function/.test(poly));
check('navigator.bluetooth 注入', /navigator, 'bluetooth'/.test(poly) && /configurable:\s*true/.test(poly));
check('gatt.connect 实现', /connect:\s*function/.test(poly) && /call\('connect'/.test(poly));
check('gatt.disconnect 实现', /disconnect:\s*function/.test(poly) && /call\('disconnect'/.test(poly));
check('getPrimaryService 实现', /getPrimaryService:\s*function/.test(poly));
check('getCharacteristic 实现', /getCharacteristic:\s*function/.test(poly));
check('startNotifications/stopNotifications', /startNotifications:\s*function/.test(poly) && /stopNotifications:\s*function/.test(poly));
check('writeValue 实现', /writeValue:\s*function/.test(poly) && /call\('write'/.test(poly));
check('readValue 实现', /readValue:\s*function/.test(poly) && /call\('read'/.test(poly));
check('gattserverdisconnected 事件', /gattserverdisconnected/.test(poly));
check('characteristicvaluechanged 事件', /characteristicvaluechanged/.test(poly));
check('__nbCallback 原生回调入口', /global\.__nbCallback\s*=/.test(poly));
check('__nbBLEEvent 原生事件入口', /global\.__nbBLEEvent\s*=/.test(poly));
check('非 Shell 环境不干预', /if \(!bridge\) return/.test(poly));
check('getPrimaryService 找不到时 reject', /Service not found/.test(poly));
check('getCharacteristic 找不到时 reject', /Characteristic not found/.test(poly));
check('设备选择浮层', /pickDevice/.test(poly) && /nbShellPicker/.test(poly));
check('name 特征 DataView 回填', /new DataView/.test(poly) && /valueBytes/.test(poly));

console.log('--- 2. Swift bridge 契约对齐 ---');
const jsCmds = [...poly.matchAll(/call\('([a-zA-Z]+)'/g)].map(m => m[1]);
const uniqueCmds = [...new Set(jsCmds)].sort();
console.log('  JS 调用命令:', uniqueCmds.join(', '));
for (const cmd of uniqueCmds) {
  check('Swift 处理 cmd: ' + cmd, bridge.includes('case "' + cmd + '"'));
}
check('scan 汇总设备列表', /"devices": list/.test(bridge));
check('connect 回传 services', /"services": discoveredServices/.test(bridge));
check('notification 事件推送', /"type": "notification"/.test(bridge));
check('disconnected 事件推送', /"type": "disconnected"/.test(bridge));
check('厂商广播补齐 getAdv', /case "getAdv"/.test(bridge) && /"modelCode"/.test(bridge));
check('UInt16 转 Int 防 JSON 失败', /modelCode\.map \{ Int/.test(bridge));
check('0x2A00 设备名回填', /00002A00-0000-1000-8000-00805F9B34FB/.test(bridge) && /advertisedName/.test(bridge));
check('连接超时兜底', /连接超时/.test(bridge));
check('BLETransportDelegate 适配', /extension NBBridge: BLETransportDelegate/.test(bridge));
check('transport 复用 CoreBluetoothTransport', /CoreBluetoothTransport\(\)/.test(bridge));
check('transport 暴露 currentPeripheral', /var currentPeripheral: CBPeripheral\?/.test(transport));

console.log('--- 3. 内嵌资源完整性 ---');
const webroot = path.join(W, 'MzMixKitShell/webroot');
const requiredJs = ['app.js', 'nbdebug.js', 'nbprotocol.js', 'ndash-themes.js', 'install-latest.js', 'webble-polyfill.js'];
for (const f of requiredJs) check('webroot 含 ' + f, fs.existsSync(path.join(webroot, f)));
check('webroot 含 style.css', fs.existsSync(path.join(webroot, 'style.css')));
check('webroot 含 vendor/crypto-js.min.js', fs.existsSync(path.join(webroot, 'vendor/crypto-js.min.js')));
const fwCount = fs.readdirSync(path.join(webroot, 'fw')).filter(f => f.endsWith('.bin')).length;
check('48 款固件内嵌', fwCount === 48, '实际 ' + fwCount);
check('index.html 引入 polyfill', /webble-polyfill\.js/.test(html));
check('polyfill 为线上版脚本标签（b151）', /<script src="webble-polyfill\.js\?v=web-b151">/.test(html));
check('polyfill 在 nbdebug 之前', html.indexOf('<script src="webble-polyfill') < html.indexOf('<script src="nbdebug.js'));
check('破解版固件 v19.4 在内', fs.existsSync(path.join(webroot, 'fw/TFT_Z019CYX25E8C8297_v341_practical_v19_4_blueEncrypt.bin')));
check('DIS R4 固件在内', fs.existsSync(path.join(webroot, 'fw/DIS_v601_v4_Lighting_BLE_v14_Settings_TFT_R4_blueEncrypt.bin')));

console.log('--- 4. 工程配置 ---');
check('独立 bundle id', /com\.gs\.mzmixkitshell/.test(plist) && /PRODUCT_BUNDLE_IDENTIFIER: com\.gs\.mzmixkitshell/.test(project));
check('桌面图标源存在', fs.existsSync(path.join(W, 'MzMixKitShell/Assets.xcassets/AppIcon.appiconset/icon-1024.png')));
check('AppIcon 资源配置存在', /ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon/.test(project) && fs.existsSync(path.join(W, 'MzMixKitShell/Assets.xcassets/AppIcon.appiconset/Contents.json')));
check('蓝牙后台保活', /bluetooth-central/.test(plist));
check('蓝牙权限说明', /NSBluetoothAlwaysUsageDescription/.test(plist));
check('webroot 作为 folder resource', /path: MzMixKitShell\/webroot/.test(project) && /type: folder/.test(project));
check('SwiftUI App 入口', /@main/.test(app) && /WebShellView/.test(app));
check('WKWebView 容器', /WKWebView/.test(webview) && /nbBridge/.test(webview));
check('bridge 在加载前创建', /before|加载页面前/.test(webview) && /NBBridge\(webView/.test(webview));
check('file URL 加载 index', /loadFileURL/.test(webview) && /allowingReadAccessTo/.test(webview));
check('allowFileAccessFromFileURLs', /allowFileAccessFromFileURLs/.test(webview));

console.log('--- 5. 缓存同步机制（v1.1.0 在线优先 + 本地缓存）---');
check('远端入口带 sharecode', /remoteBase/.test(hotupd) && /shareCode = "BOOXESOP6L"/.test(hotupd));
check('基线复制到 Documents', /copyItem\(at: bundled, to: docsWeb\)/.test(hotupd));
check('Documents/web 运行时目录', /appendingPathComponent\("web"/.test(hotupd));
check('内容 hash 版本信号', /SHA256\.hash/.test(hotupd) && /remoteHash/.test(hotupd) && /remoteHash != self\.localVersion/.test(hotupd));
check('逐文件下载更新（无 zip）', /syncFiles/.test(hotupd) && /DispatchGroup/.test(hotupd));
check('无 Process/unzip 调用（iOS 不可用）', !/Process\(\)/.test(hotupd) && !/\/usr\/bin\/unzip/.test(hotupd) && !/p\.run\(\)/.test(hotupd));
check('失败整体放弃保旧缓存', /if failed \{ NSLog\("\[HotUpdater\] sync aborted/.test(hotupd));
check('目录穿越防护', /replacingOccurrences\(of: "\.\."/.test(hotupd));
check('整体替换', /replaceItemAt/.test(hotupd));
check('固件目录随同步保留', /appendingPathComponent\("fw"\)/.test(hotupd) && /copyItem\(at: fwSrc/.test(hotupd));
check('同步循环定时器', /startSyncLoop/.test(hotupd) && /pollInterval/.test(hotupd));
check('同步检查在加载后', /syncFromRemoteIfNeeded/.test(webview));
check('版本文件隔离', /versionFile/.test(hotupd));
check('缓存更新回调', /onCacheUpdated/.test(hotupd) && /onCacheUpdated/.test(webview));

console.log('--- 6. 全量功能声明 ---');
for (const f of ['配对', '遥测', 'OTA', 'BMS', '限速', '连续刷新', '密钥库', '17 款', '主题引擎']) {
  check('契约含 ' + f, contract.includes(f));
}
check('契约声明网页零改动', /零改动/.test(contract));
check('契约声明协议留 JS', /协议层留在 JS/.test(contract));

console.log('--- 7. v1.0.2 扫描无反应修复 ---');
const bridgeSrc = read('MzMixKitShell/BLE/NBBridge.swift');
const transportSrc = read('MzMixKitShell/BLE/CoreBluetoothTransport.swift');
// 原生层
check('cb 兼容 NSNumber/Double', /as\? NSNumber \{ cb = n\.intValue \}/.test(bridgeSrc) && /as\? Double \{ cb = Int\(d\) \}/.test(bridgeSrc));
check('新增 diag 命令', /case "diag"/.test(bridgeSrc));
check('扫描未就绪排队不静默吞', /pendingScan = \(cb, ninebotOnly\)/.test(bridgeSrc) && /flushPendingScanIfNeeded/.test(bridgeSrc));
check('未就绪 8 秒兜底报错', /8\.0, repeats: false/.test(bridgeSrc) && /蓝牙未就绪/.test(bridgeSrc));
check('扫描开始有状态事件', /正在扫描附近九号车机/.test(bridgeSrc) && /正在全量扫描/.test(bridgeSrc));
check('扫描完成有可见日志', /扫描完成，发现/.test(poly));
check('记录扫描耗时与设备数', /lastScanMs = Int/.test(bridgeSrc) && /lastScanCount = list\.count/.test(bridgeSrc));
check('poweredOn 回调补做扫描', /onPoweredOn\?\(\)/.test(transportSrc) && /onPoweredOn = \{ \[weak self\]/.test(bridgeSrc));
// polyfill 层
check('__nbBLEEvent 处理 state 事件', /ev\.type === 'state'/.test(poly));
check('__nbBLEEvent 处理 adv 事件', /ev\.type === 'adv'/.test(poly));
check('扫描日志缓冲 + toast', /function pushScanLog/.test(poly) && /function shellToast/.test(poly));
check('requestDevice 立即反馈', /shellToast\(ninebotOnly/.test(poly));
check('Promise 超时兜底', /function withTimeout/.test(poly) && /withTimeout\(call\('scan'/.test(poly));
check('空结果明确提示', /未发现附近车机/.test(poly) && /未发现' \+ \(ninebotOnly \? '九号车机' : '任何 BLE 设备'\)/.test(nbdebugRead()));
check('scanDiag 诊断接口', /scanDiag: function/.test(poly) && /bridgeInjected/.test(poly));
// 网页层
check('扫描按钮可见反馈', /function nbVisibleStatus/.test(nbdebugRead()));
check('扫描诊断按钮绑定', /\$\('nbBtnScanDiag'\)/.test(nbdebugRead()));
check('诊断按钮在 HTML', /id="nbBtnScanDiag"/.test(html));
check('webroot 基线为线上 b151 版', /web-b151/.test(html) && /\?v=web-b151/.test(html));
// 热更新基线
check('bundle 基线版本常量', /bundleWebVersion = "1\.1\.0"/.test(hotupd));
check('独立 bundle 标记文件', /bundleMarkFile/.test(hotupd) && /appliedBundleVersion/.test(hotupd));
check('App 升级强制刷新基线', /appliedBundleVersion != Self\.bundleWebVersion/.test(hotupd));
check('热更新保留标记文件', /"\.bundle_version"/.test(hotupd));

console.log('--- 8. v1.1.0 瘦壳架构（远程网页 + 原生注入）---');
// 在线优先 + 离线兜底
check('LoadMode 双模式', /enum LoadMode/.test(hotupd) && /case online/.test(hotupd) && /case offline/.test(hotupd));
check('在线加载远端 URL', /indexURL\(for/.test(hotupd) && /let url = updater\.indexURL\(for: mode\)/.test(webview) && /remoteBase/.test(hotupd));
check('离线加载本地缓存', /loadFileURL/.test(webview) && /isFileURL/.test(webview));
check('网络监听 NWPathMonitor', /NWPathMonitor/.test(hotupd) && /pathUpdateHandler/.test(hotupd));
check('网络恢复切在线', /network restored/.test(hotupd) && /onShouldReload\?\(\.online\)/.test(hotupd));
check('断网切离线缓存', /network lost/.test(hotupd) && /onShouldReload\?\(\.offline\)/.test(hotupd));
check('远端加载失败回退缓存', /didFailProvisionalNavigation/.test(webview) && /fallback to offline/.test(webview));
check('前台触发同步', /willEnterForeground/.test(webview) && /syncFromRemoteIfNeeded/.test(webview));
// polyfill 注入
check('polyfill 用 WKUserScript 注入', /WKUserScript/.test(webview) && /atDocumentStart/.test(webview));
check('polyfill 从 bundle 读取', /forResource: "webble-polyfill"/.test(webview));
check('polyfill 覆盖式注入（压过壳内旧版）', /Object\.defineProperty\(global\.navigator, 'bluetooth'/.test(poly) && !/global\.__nbPolyfill\) return/.test(poly));
check('bridge 在 polyfill 前注册', /contentController\.add\(context\.coordinator, name: "nbBridge"\)/.test(webview) && /addUserScript/.test(webview));

console.log('--- 9. v1.1.2 启动黑屏修复 ---');
const apiPush = read('api-push.js');
check('首屏等待网络首次判定', /waitForInitialPath/.test(hotupd) && /waitForInitialPath/.test(webview));
check('首次判定只解析一次', /initialPathResolved/.test(hotupd) && /initialPathWaiters/.test(hotupd));
check('首屏只加载一次（防二次 reload）', /didStartLoad/.test(webview) && /self\.didLoad = true/.test(webview) && /waitForInitialPath\(timeout: 0\.6\)/.test(webview));
check('在线首屏基线后台准备', /prepareBaselineAsync/.test(hotupd) && /baselineQueue/.test(hotupd) && /prepareBaselineAsync\(\)/.test(webview));
check('离线加载前确保基线就绪', /ensureBaselineReady/.test(hotupd) && /ensureBaselineReady\(\)/.test(webview));
check('启动遮罩 LaunchOverlay', /struct LaunchOverlay/.test(app) && /正在加载控制台网页/.test(app) && /if !pageReady/.test(app));
check('didFinish 收起遮罩', /onReady\(\)/.test(webview) && /pageReady = true/.test(app) && /withAnimation/.test(app));
check('遮罩 15 秒兜底', /deadline: \.now\(\) \+ 15/.test(app));
check('启动画面底色 #0B0F19', /UILaunchScreen/.test(plist) && /<key>UIColorName<\/key>\s*<string>LaunchBackground<\/string>/.test(plist) && /LaunchBackground\.colorset/.test(apiPush));
check('assets 根 Contents + 颜色集入推送清单', /Assets\.xcassets\/Contents\.json/.test(apiPush));
check('版本 1.1.5 / build 9', /<string>1\.1\.5<\/string>/.test(plist) && /"version": "1\.1\.5"/.test(read('shell-apps.json')) && /"build": 9/.test(read('shell-apps.json')));

console.log('--- 10. v1.1.3 连接诊断 + 名称材料修复（用密钥连接无反应）---');
check('transport 有 NUS 时禁用定制档', /let hasNUS = services\.contains/.test(transport) && /else if !hasNUS && service\.uuid == NinebotNUSConstants\.ninebotServiceUUID/.test(transport));
check('connect 回包带真实广播名', /\"name\": transport\.advertisedName \?\? \"\"/.test(bridge));
check('连接时开 15s tx 诊断', /transport\.txDiagnostics = true/.test(bridge) && /deadline: \.now\(\) \+ 15/.test(bridge));
check('transport 提供按 id 取广播名', /func advName\(for identifier: UUID\)/.test(transport));
check('polyfill 转交原生过程日志', /__nbNativeLog/.test(poly) && /TX\|通知\|写入\|订阅\|断开\|失败/.test(poly));
check('polyfill makeServer 带 name/services', /name: devInfo\.name \|\| ''/.test(poly) && /services: rawServices/.test(poly));
check('网页 connect 按广播名重建上下文', /this\.rebindName\(this\.server\.name\)/.test(nbdebugRead()));
check('网页打印服务/通道诊断', /服务清单：/.test(nbdebugRead()) && /写通道 tx=/.test(nbdebugRead()));
check('登录按钮分级提示', /尚未连接车辆：请先点扫描并选择车机/.test(nbdebugRead()) && /车辆身份尚未读取完成（连接\/读身份中/.test(nbdebugRead()));

console.log('--- 11. v1.1.4 iOS 系统级本地通知（web-b150）---');
const nbNotif = read('MzMixKitShell/App/NBNotification.swift');
check('NBNotification.swift 入推送清单', /App\/NBNotification\.swift/.test(apiPush));
check('NBNotification 遵循 UNUserNotificationCenterDelegate', /UNUserNotificationCenterDelegate/.test(nbNotif));
check('按需请求通知权限', /requestAuthorization\(options: \[\.alert, \.sound, \.badge\]\)/.test(nbNotif));
check('本地通知内容 + 立即触发', /UNMutableNotificationContent/.test(nbNotif) && /UNTimeIntervalNotificationTrigger/.test(nbNotif));
check('前台横幅展示', /willPresent/.test(nbNotif) && /\.banner, \.sound, \.list/.test(nbNotif));
check('App 启动安装 delegate', /NBNotification\.shared\.install\(\)/.test(app));
check('NBBridge 处理 sysNotify', /case "sysNotify":/.test(bridge) && /NBNotification\.shared\.post/.test(bridge));
check('sysNotify 不占用 BLE notify', /case "notify":/.test(bridge) && /case "sysNotify":/.test(bridge));
check('HotUpdater.syncFiles 含 nbnotify.js', /"nbnotify\.js"/.test(hotupd));
check('HotUpdater.syncFiles 含 nbextras.js', /"nbextras\.js"/.test(hotupd));
check('契约文档记录 sysNotify', /\| `sysNotify`/.test(contract));
check('CI 校验 sysNotify 与系统通知', /grep -q "sysNotify"/.test(read('.github/workflows/build-shell.yml')) && /UNUserNotificationCenterDelegate/.test(read('.github/workflows/build-shell.yml')));
check('网页基线含 nbnotify.js', /nbnotify\.js\?v=web-b151/.test(html) && fs.existsSync('MzMixKitShell/webroot/nbnotify.js'));

console.log('--- 12. v1.1.5 客户端准入闸（链接仅允许 Shell 打开）---');
check('Shell 定义 clientToken/clientUA', /clientToken = "[0-9a-f]{32}"/.test(hotupd) && /clientUA = "MzMixKitShell\/1\.1\.5"/.test(hotupd));
check('Shell 统一附加 X-MzShell-Token', /func applyClientAuth/.test(hotupd) && /setValue\(clientToken, forHTTPHeaderField: "X-MzShell-Token"\)/.test(hotupd));
check('主文档请求带凭证头', /HotUpdater\.applyClientAuth\(&req\)/.test(webview) && /webView\.load\(req\)/.test(webview));
const authCalls = (hotupd.match(/Self\.applyClientAuth\(&req\)/g) || []).length;
check('热更新 index + 逐文件下载都带凭证头', authCalls >= 2, '实际 ' + authCalls);
check('WKWebView UA 追加客户端标识', /applicationNameForUserAgent = HotUpdater\.clientUA/.test(webview));
check('CI 断言凭证头与 UA 标识', /X-MzShell-Token.*HotUpdater\.swift/.test(read('.github/workflows/build-shell.yml')) && /applicationNameForUserAgent/.test(read('.github/workflows/build-shell.yml')));
check('网页基线含 nbextras.js', fs.existsSync('MzMixKitShell/webroot/nbextras.js'));
const gatePath = path.join(W, '../MzMixKitWeb/server.js');
if (fs.existsSync(gatePath)) {
  const srv = fs.readFileSync(gatePath, 'utf8');
  const srvToken = (srv.match(/SHELL_TOKEN = '([0-9a-f]{32})'/) || [])[1];
  const swiftToken = (hotupd.match(/clientToken = "([0-9a-f]{32})"/) || [])[1];
  check('服务端/Shell 密钥一致', !!srvToken && srvToken === swiftToken);
  check('服务端校验 token/cookie/UA/key', /x-mzshell-token/.test(srv) && /mzk_client/.test(srv) && /SHELL_UA_TAG = 'MzMixKitShell\/'/.test(srv) && /cookies\[CLIENT_COOKIE\]/.test(srv) && /searchParams\.get\('key'\) === ACCESS_KEY/.test(srv));
  check('服务端拦截页 + 严格模式开关', /gateBlockedPage/.test(srv) && /仅限 MzMixKit 客户端内使用/.test(srv) && /GATE_ENFORCE/.test(srv) && /MZK_GATE/.test(srv));
  check('服务端 token 通过后下发 HttpOnly cookie', /Set-Cookie/.test(srv) && /HttpOnly/.test(srv) && /CLIENT_COOKIE_VALUE/.test(srv));
} else {
  console.log('SKIP 服务端联动检查（本目录无 ../MzMixKitWeb/server.js）');
}

console.log('\n=== ' + pass + '/' + (pass + fail) + ' PASS ===');
process.exit(fail ? 1 : 0);
