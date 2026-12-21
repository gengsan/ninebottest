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

  var cbSeq = 1;
  var callbacks = Object.create(null);
  var notifyHandlers = {};   // characteristic uuid -> [listener]
  var disconnectHandlers = [];

  function call(cmd, params) {
    return new Promise(function (resolve, reject) {
      var cb = cbSeq++;
      callbacks[cb] = { resolve: resolve, reject: reject };
      var msg = Object.assign({ cmd: cmd, cb: cb }, params || {});
      try { bridge.postMessage(msg); }
      catch (e) { delete callbacks[cb]; reject(e); }
    });
  }

  // 原生回调入口
  global.__nbCallback = function (id, ok, data) {
    var c = callbacks[id];
    if (!c) return;
    delete callbacks[id];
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
      if (global.console && console.warn) console.warn('[nbBLE] ' + (ev.message || 'error'));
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
    var services = (devInfo.services || []).map(function (s) {
      var chars = (s.chars || []).map(function (c) {
        return makeCharacteristic(c.uuid, c.value);
      });
      return { uuid: s.uuid, chars: chars };
    });
    return {
      connected: true,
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
      return call('scan', { ninebotOnly: ninebotOnly }).then(function (r) {
        var devices = (r && r.devices) || [];
        if (!devices.length) throw new Error('未发现车机：请确认车辆通电且靠近手机');
        // 设备选择：注入一个原生风格的列表浮层，返回 Promise<device>
        return pickDevice(devices);
      });
    },
    getAvailability: function () { return Promise.resolve(true); },
    addEventListener: function () {},
    removeEventListener: function () {}
  };

  // 设备选择器浮层（纯 DOM，风格贴近网页，避免依赖原生 UI）
  function pickDevice(devices) {
    return new Promise(function (resolve, reject) {
      var old = document.getElementById('nbShellPicker');
      if (old) old.remove();
      var mask = document.createElement('div');
      mask.id = 'nbShellPicker';
      mask.style.cssText = 'position:fixed;inset:0;z-index:10000;background:rgba(0,0,0,.6);display:flex;align-items:center;justify-content:center;';
      var box = document.createElement('div');
      box.style.cssText = 'background:#111827;color:#e5e7eb;border-radius:14px;padding:20px;min-width:280px;max-width:88vw;font-family:inherit;';
      var title = document.createElement('div');
      title.textContent = '选择车机';
      title.style.cssText = 'font-size:15px;font-weight:600;margin-bottom:12px;';
      box.appendChild(title);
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

  // 只在原生 Web Bluetooth 缺失时注入（Shell 环境一定缺失）
  if (!global.navigator.bluetooth) {
    Object.defineProperty(global.navigator, 'bluetooth', { value: bluetooth, configurable: true });
  }

  // 暴露给调试/冒烟
  global.__nbPolyfill = { call: call, makeDevice: makeDevice, norm: norm };
})(window);
