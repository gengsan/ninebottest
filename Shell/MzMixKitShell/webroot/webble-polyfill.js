/* webble-polyfill.js — MzMixKitShell 专用
 * 完整模拟 navigator.bluetooth API 子集，底层走 JS Bridge → 原生 CoreBluetoothTransport。
 * 目标：nbdebug.js 零改动。必须在 nbdebug.js 之前加载。
 *
 * 识别环境：仅当 window.webkit?.messageHandlers?.nbBridge 存在时启用（即 Shell WebView 内），
 * 否则完全不干预（浏览器里仍走原生 Web Bluetooth）。
 */
(function (global) {
  'use strict';

  var bridge = global.webkit && global.webkit.messageHandlers && global.webkit.messageHandlers.nbBridge;
  if (!bridge) return; // 非 Shell 环境，交给浏览器原生 Web Bluetooth
  // web-b138：覆盖式注入——本文件现在随线上网页发布，是蓝牙桥接层的权威版本。
  // 壳子 v1.1.0 还会用 WKUserScript 在文档开始注入它内置的旧版 polyfill；这里显式覆盖，
  // 确保「改网页即可修 polyfill bug」成立，无需重装 IPA。
  // 覆盖发生在新文档 script 标签执行时，此时用户尚未点击扫描，无 pending 回调，重置安全。

  var cbSeq = 1;
  var callbacks = Object.create(null);
  var notifyHandlers = {};   // characteristic uuid -> [listener]
  var disconnectHandlers = [];
  // web-b143：扫描实时发现事件监听（原生 device 事件 → 选择器逐台显示）
  var deviceListeners = [];

  // v1.0.2：原生事件日志缓冲 + 可见反馈。Shell 版 nbStatus/nbLog 的目标 DOM
  // （#nbStatus/#nbLogArea）在网页 b112/b127 已删除，原生 state/adv 事件此前被
  // __nbBLEEvent 直接忽略，导致扫描/连接过程完全静默——用户看到的就是「点了没反应」。
  var scanLog = [];
  function pushScanLog(text) {
    try {
      var t = new Date().toTimeString().slice(0, 8);
      scanLog.push('[' + t + '] ' + text);
      if (scanLog.length > 60) scanLog.shift();
    } catch (e) {}
  }
  function shellToast(msg) {
    pushScanLog(msg);
    try {
      var t = document.getElementById('toast');
      if (t) {
        t.textContent = msg; t.classList.add('show');
        clearTimeout(t._timer);
        t._timer = setTimeout(function () { t.classList.remove('show'); }, 3200);
      }
    } catch (e) {}
  }

  function call(cmd, params) {
    return new Promise(function (resolve, reject) {
      var cb = cbSeq++;
      callbacks[cb] = { resolve: resolve, reject: reject };
      var msg = Object.assign({ cmd: cmd, cb: cb }, params || {});
      try { bridge.postMessage(msg); }
      catch (e) { delete callbacks[cb]; reject(e); }
    });
  }

  // v1.0.2：Promise 超时兜底——原生若未回调（cb 丢失/桥接故障），避免永久 pending。
  function withTimeout(promise, ms, message) {
    return new Promise(function (resolve, reject) {
      var done = false;
      var timer = setTimeout(function () {
        if (done) return;
        done = true;
        reject(new Error(message));
      }, ms);
      promise.then(function (v) {
        if (done) return; done = true; clearTimeout(timer); resolve(v);
      }, function (e) {
        if (done) return; done = true; clearTimeout(timer); reject(e);
      });
    });
  }

  // 原生回调入口
  global.__nbCallback = function (id, ok, data) {
    var c = callbacks[id];
    if (!c) return;
    delete callbacks[id];
    // web-b142：根因修复——壳子 NBBridge.callback 把整个 {ok, data} 包成第三参传下来
    // （window.__nbCallback(cb, true, {"ok":true,"data":{...}})）。此前 JS 侧把它直接当 data 用，
    // 于是 res.devices / res.poweredOn / res.services / data.message 全是 undefined：
    // 扫描明明扫到设备也永远显示 0 台，diag 字段全 undefined，错误文案全是 undefined。
    // 这里统一剥掉外壳；同时兼容「只传 data」的形态（只看 boolean ok + 同时有 data 键）。
    if (data && typeof data === 'object' && data.ok === ok && Object.prototype.hasOwnProperty.call(data, 'data')) {
      data = data.data;
    }
    if (ok) c.resolve(data); else c.reject(new Error((data && data.message) || 'BLE 操作失败'));
  };

  // 原生事件入口
  global.__nbBLEEvent = function (ev) {
    if (!ev || !ev.type) return;
    if (ev.type === 'disconnected') {
      disconnectHandlers.slice().forEach(function (h) { try { h({ target: ev }); } catch (e) {} });
    } else if (ev.type === 'notification') {
      var bytes = ev.data || [];
      var ab = new Uint8Array(bytes).buffer;
      var listeners = notifyHandlers['*'] || [];
      Object.keys(notifyHandlers).forEach(function (k) {
        if (k !== '*') listeners = listeners.concat(notifyHandlers[k]);
      });
      listeners.slice().forEach(function (h) {
        try { h({ target: { value: new DataView(ab) } }); } catch (e) {}
      });
    } else if (ev.type === 'error') {
      pushScanLog('BLE 错误：' + (ev.message || 'error'));
      shellToast('BLE 错误：' + (ev.message || 'error'));
      if (global.console && console.warn) console.warn('[nbBLE] ' + (ev.message || 'error'));
    } else if (ev.type === 'state') {
      // v1.0.2：蓝牙状态/扫描提示——此前直接丢弃，是「扫描无反应」的可观测性黑洞。
      var st = ev.state || '';
      pushScanLog('状态：' + st);
      if (/扫描|未就绪|初始化|未授权|权限/.test(st)) shellToast(st);
      // web-b144：原生 transport 的连接阶段过程日志（TX/通知订阅/写入失败/断开）转交 nbdebug 上传到
      // 运行记录（/logs），用于远程排查「GATT 连上但车机不应答 PRE_COMM」；扫描类提示噪音不外传。
      if (/TX|通知|写入|订阅|断开|失败|队列|丢弃|notify|disconnect/i.test(st) && !/正在(扫描|全量)/.test(st)) {
        if (typeof global.__nbNativeLog === 'function') { try { global.__nbNativeLog(st); } catch (e) {} }
      }
    } else if (ev.type === 'device') {
      // web-b143：原生扫到一台就推送一台（NBBridge.onDeviceDiscovered → emit）。
      // 网页侧选择器立即把它加进列表，不再等 4 秒/12 秒整轮汇总。
      var dv = ev.device || {};
      pushScanLog('发现设备：' + (dv.name || '(无名)') + (dv.rssi != null ? ' rssi=' + dv.rssi : ''));
      deviceListeners.slice().forEach(function (h) {
        try { h({ id: dv.id || '', name: dv.name || '', rssi: dv.rssi }); } catch (e) {}
      });
    } else if (ev.type === 'adv') {
      var d = ev.data || {};
      pushScanLog('广播：' + (d.name || '(无名)') + ' model=' + (d.modelCode == null ? '?' : d.modelCode));
    }
  };

  // ---- Web Bluetooth 对象模型 ----

  function makeCharacteristic(uuid, valueBytes) {
    var listeners = [];
    var chr = {
      uuid: uuid,
      value: valueBytes ? new DataView(new Uint8Array(valueBytes).buffer) : null,
      properties: { write: true, writeWithoutResponse: true, notify: true, read: true },
      addEventListener: function (type, handler) {
        if (type === 'characteristicvaluechanged') {
          listeners.push(handler);
          if (!notifyHandlers[uuid]) notifyHandlers[uuid] = [];
          notifyHandlers[uuid].push(handler);
        }
      },
      removeEventListener: function (type, handler) {
        if (type === 'characteristicvaluechanged') {
          var i = listeners.indexOf(handler); if (i >= 0) listeners.splice(i, 1);
          var arr = notifyHandlers[uuid] || [];
          var j = arr.indexOf(handler); if (j >= 0) arr.splice(j, 1);
        }
      },
      startNotifications: function () { return call('notify', { on: true }); },
      stopNotifications: function () { return call('notify', { on: false }); },
      writeValue: function (buffer) {
        var bytes = Array.from(new Uint8Array(buffer));
        return call('write', { data: bytes });
      },
      readValue: function () { return call('read', { uuid: uuid }).then(function (r) {
        chr.value = new DataView(new Uint8Array(r.data || []).buffer);
        return chr.value;
      }); }
    };
    return chr;
  }

  function makeService(uuid, chars) {
    var map = Object.create(null);
    (chars || []).forEach(function (c) { map[norm(c.uuid)] = c; });
    return {
      uuid: uuid,
      getCharacteristic: function (charUuid) {
        var c = map[norm(charUuid)];
        if (!c) return Promise.reject(new Error('Characteristic not found: ' + charUuid));
        return Promise.resolve(c);
      },
      getCharacteristics: function () { return Promise.resolve(chars || []); }
    };
  }

  function makeServer(devInfo) {
    // 设备名特征（0x2A00）由原生在 connect 时通过 services 里的 value 回填
    var rawServices = (devInfo.services || []);
    var services = rawServices.map(function (s) {
      var chars = (s.chars || []).map(function (c) {
        return makeCharacteristic(c.uuid, c.value);
      });
      return { uuid: s.uuid, chars: chars };
    });
    return {
      connected: true,
      // web-b144：原生 connect 回包携带的真实广播名（LocalName，PRE_COMM 初始掩码的密钥材料）
      // 与原始服务清单（含每服务已发现的特征 uuid），供页面 rebindName 与打印连接诊断。
      name: devInfo.name || '',
      services: rawServices,
      getPrimaryService: function (uuid) {
        var s = services.find(function (x) { return norm(x.uuid) === norm(uuid); });
        if (!s) return Promise.reject(new Error('Service not found: ' + uuid));
        return Promise.resolve(makeService(s.uuid, s.chars));
      },
      getPrimaryServices: function () { return Promise.resolve(services.map(function (s) {
        return makeService(s.uuid, s.chars);
      })); }
    };
  }

  function makeDevice(info) {
    var dev = {
      id: info.id,
      name: info.name || '',
      gatt: null,
      addEventListener: function (type, handler) {
        if (type === 'gattserverdisconnected') disconnectHandlers.push(handler);
      },
      removeEventListener: function (type, handler) {
        if (type === 'gattserverdisconnected') {
          var i = disconnectHandlers.indexOf(handler); if (i >= 0) disconnectHandlers.splice(i, 1);
        }
      }
    };
    dev.gatt = {
      connected: false,
      connect: function () {
        return call('connect', { id: info.id }).then(function (r) {
          dev.gatt.connected = true;
          dev.gatt._server = makeServer(r);
          return dev.gatt._server;
        });
      },
      disconnect: function () {
        dev.gatt.connected = false;
        return call('disconnect', {});
      }
    };
    // 网页读 device.gatt.connected 判断连接态——上面已维护
    return dev;
  }

  function norm(u) { return String(u || '').toLowerCase().replace(/-/g, ''); }

  // ---- navigator.bluetooth 替代 ----

  var bluetooth = {
    requestDevice: function (options) {
      options = options || {};
      var ninebotOnly = !(options.acceptAllDevices === true);
      // v1.0.2：立即给出可见反馈——原生扫描要 4 秒，此前这 4 秒完全静默。
      shellToast(ninebotOnly ? '正在扫描附近九号车机…' : '正在全量扫描附近设备…');
      return withTimeout(call('scan', { ninebotOnly: ninebotOnly }), 12000, '扫描超时：原生 12 秒未响应，请重开 App 再试').then(function (r) {
        var devices = (r && r.devices) || [];
        pushScanLog('扫描完成，发现 ' + devices.length + ' 台设备');
        // web-b138：无论是否扫到设备都弹浮层，杜绝「点了没反应」。
        // 无设备时也弹一个带诊断说明+重试的浮层，用户能明确看到扫描确实执行了。
        return pickDevice(devices, ninebotOnly);
      }).catch(function (e) {
        // web-b140：扫描失败（超时/蓝牙未就绪/未授权）必须可见——此前 reject 后页面无 #nbStatus 元素，静默消失。
        // web-b141：e 可能是字符串/无 message 的对象，安全取文案（此前会打出「扫描失败：undefined」）。
        var m = (e && e.message) ? e.message : String(e);
        if (!/取消/.test(m)) shellToast('扫描失败：' + m);
        throw (e && e.message) ? e : new Error(m);
      });
    },
    getAvailability: function () { return Promise.resolve(true); },
    addEventListener: function () {},
    removeEventListener: function () {}
  };

  // 设备选择器浮层（纯 DOM，风格贴近网页，避免依赖原生 UI）
  function pickDevice(devices, ninebotOnly) {
    return new Promise(function (resolve, reject) {
      var old = document.getElementById('nbShellPicker');
      if (old) old.remove();
      var mask = document.createElement('div');
      mask.id = 'nbShellPicker';
      mask.style.cssText = 'position:fixed;inset:0;z-index:10000;background:rgba(0,0,0,.6);display:flex;align-items:center;justify-content:center;';
      var box = document.createElement('div');
      // web-b141：加 max-height + 滚动——全量扫描设备多时旧版盒子会超出视口，顶部标题/设备行被裁掉看不见。
      box.style.cssText = 'background:#111827;color:#e5e7eb;border-radius:14px;padding:20px;min-width:280px;max-width:88vw;max-height:84vh;overflow-y:auto;-webkit-overflow-scrolling:touch;font-family:inherit;';
      var title = document.createElement('div');
      title.textContent = devices.length ? ('选择车机（' + devices.length + ' 台）') : '未发现附近车机';
      title.style.cssText = 'font-size:15px;font-weight:600;margin-bottom:12px;';
      box.appendChild(title);

      if (!devices.length) {
        // web-b138：无结果时给出可操作的诊断说明，而不是静默抛错。
        var hint = document.createElement('div');
        hint.style.cssText = 'font-size:12px;color:#9ca3af;line-height:1.7;margin:4px 0 12px;';
        hint.innerHTML = '请依次确认：<br>1. 车辆已通电（机械式二代需唤醒仪表）<br>2. 手机蓝牙已开启、App 有蓝牙权限<br>3. 车辆靠近手机（1 米内）<br>4. 若机械式二代扫不到，改用「无过滤扫描」';
        box.appendChild(hint);
        var retry = document.createElement('button');
        retry.textContent = '重新扫描';
        retry.style.cssText = 'display:block;width:100%;margin:6px 0;padding:10px 12px;border-radius:8px;border:1px solid #0ea5e9;background:#0c4a6e;color:#e0f2fe;cursor:pointer;';
        retry.onclick = function () {
          cleanup();
          bluetooth.requestDevice({ acceptAllDevices: !ninebotOnly }).then(resolve, reject);
        };
        box.appendChild(retry);
      }

      devices.forEach(function (d) {
        var btn = document.createElement('button');
        btn.textContent = (d.name || '(无名设备)') + '  ' + (d.rssi != null ? d.rssi + 'dBm' : '');
        btn.style.cssText = 'display:block;width:100%;margin:6px 0;padding:10px 12px;border-radius:8px;border:1px solid #374151;background:#1f2937;color:#e5e7eb;cursor:pointer;text-align:left;';
        btn.onclick = function () { cleanup(); resolve(makeDevice(d)); };
        box.appendChild(btn);
      });
      var cancel = document.createElement('button');
      cancel.textContent = '取消';
      cancel.style.cssText = 'display:block;width:100%;margin-top:10px;padding:8px;border-radius:8px;border:1px solid #374151;background:transparent;color:#9ca3af;cursor:pointer;';
      cancel.onclick = function () { cleanup(); reject(new Error('用户取消选择')); };
      box.appendChild(cancel);
      function cleanup() { if (mask.parentNode) mask.parentNode.removeChild(mask); }
      mask.appendChild(box);
      document.body.appendChild(mask);
    });
  }

  // web-b138：覆盖式接管。壳子 WKUserScript 可能已注入旧版 navigator.bluetooth，
  // 这里无条件覆盖为线上权威版（bridge 守卫已保证只在 Shell 环境执行）。
  Object.defineProperty(global.navigator, 'bluetooth', { value: bluetooth, configurable: true });

  // web-b140：全局可见提示通道（页面无 #toast 时的兜底）
  global.__nbToast = shellToast;

  // 暴露给调试/冒烟
  global.__nbPolyfill = {
    call: call, makeDevice: makeDevice, norm: norm,
    // web-b140：页面 nbStatus/nbVisibleStatus 用的可见提示通道（无 #nbStatus 元素时）
    toast: shellToast,
    // v1.0.2：扫描诊断——返回桥接注入状态 + 原生侧 diag + 本地事件日志
    scanDiag: function () {
      return call('diag', {}).then(function (native) {
        return {
          bridgeInjected: !!bridge,
          navigatorBluetooth: !!global.navigator.bluetooth,
          native: native,
          log: scanLog.slice()
        };
      });
    },
    // web-b143：订阅原生实时发现事件；返回取消函数
    onDevice: function (fn) {
      if (typeof fn !== 'function') return function () {};
      deviceListeners.push(fn);
      return function () {
        var i = deviceListeners.indexOf(fn);
        if (i >= 0) deviceListeners.splice(i, 1);
      };
    },
    scanLog: function () { return scanLog.slice(); }
  };
  pushScanLog('polyfill 已注入：navigator.bluetooth = ' + (!!global.navigator.bluetooth));
})(window);
