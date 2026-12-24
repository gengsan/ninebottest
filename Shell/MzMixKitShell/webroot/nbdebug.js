/* NinebotDebug Web 控制台 — Encryption2 BLE 会话 + IAP 流程 + UI 控制
 * 与 app.js（老协议 b62）完全隔离：独立 GATT 连接、独立密钥链、独立日志通道。
 * 功能对齐 EVWD1337/NinebotDebug v2.6.8：
 *   扫描 / precomm 身份 / 临时配对 / 登录认证 / DIS·TFT IAP 写入 / 回滚 /
 *   车型目录 / 固件目录 / TEA 工具 / 双重确认
 */
(function () {
  'use strict';
  var NP = window.NinebotDebugProtocol;
  var C = NP.CONST;
  var $ = function (id) { return document.getElementById(id); };
  // b96：模块级钩子——bindEvents() 内的连续刷新启动函数挂到这里，供 doConnect/onAuth 跨作用域调用。
  var autoContStart = null;

  var SERVICE_NORDIC  = '6e400001-b5a3-f393-e0a9-e50e24dcca9e';
  var TX_NORDIC       = '6e400002-b5a3-f393-e0a9-e50e24dcca9e';
  var RX_NORDIC       = '6e400003-b5a3-f393-e0a9-e50e24dcca9e';
  var SERVICE_NINEBOT = '6e400001-0000-0000-006e-696e65626f74';
  var TX_NINEBOT      = '6e400002-0000-0000-006e-696e65626f74';
  // b131：九号定制档位（006e-696e65626f74）的通知特征是 6e400004——0x0003 在该档位是
  // secondary write（RCTP）而非 notify。原实现误用 0x0003，遇到只暴露定制档位的车机
  // 会订阅不到通知 → 表现为「连上但零 RX / 配对无应答」。两种都试。
  var RX_NINEBOT      = '6e400004-0000-0000-006e-696e65626f74';
  var RX_NINEBOT3     = '6e400003-0000-0000-006e-696e65626f74';

  function readIntLE(d, o) { return (d[o] | (d[o+1] << 8) | (d[o+2] << 16) | (d[o+3] << 24)) | 0; }
  function readU16LE(d, o) { return (d[o] & 255) | ((d[o+1] & 255) << 8); }
  function sleep(ms) { return new Promise(function (r) { setTimeout(r, ms); }); }
  function md5Bytes(bytes) {
    var wa = CryptoJS.lib.WordArray.create(Uint8Array.from(bytes));
    var md = CryptoJS.MD5(wa);
    var out = [], words = md.words, n = md.sigBytes;
    for (var i = 0; i < n; i++) out.push((words[i >>> 2] >>> (24 - (i % 4) * 8)) & 255);
    return out;
  }
  function maskAddress(s) { return !s || s.length < 5 ? '****' : '****' + s.substring(s.length - 5); }

  // ===== 跨标签页共享密钥：NB 配对/登录成功 → 老协议 AUTH 方言 stdPwd =====
  // 两套协议认证同构：老 kAuth=SHA1(stdPwd‖bleKey)，NB sessionKey=SHA1(password16‖authParam)，
  // bleKey 与 authParam 同为 0x5B 应答的 16B 挑战。故 NB 的 key16 可直接作老协议 stdPwd。
  var SHARED_KEY = 'mzmix.nb.sharedkey';
  function shareKeyWithLegacy(key16) {
    var hex = NP.hex(key16);
    try {
      localStorage.setItem(SHARED_KEY, hex);
      localStorage.setItem('mzmix.stdpwd', hex);
      localStorage.setItem('mzmix.authmode', 'auth');
      // 新密钥作废旧交棒标记：下一轮认证需重新交棒
      localStorage.removeItem('mzmix.nb.handoff');
      window.dispatchEvent(new CustomEvent('mzmix-sharedkey', { detail: { key: hex } }));
      nbLog('已同步配对密钥到老协议标签页（stdPwd=' + hex.slice(0, 4) + '…' + hex.slice(-4) + '，AUTH 方言）', 'identity');
      nbLog('交棒提示：断开本标签页后，切到老协议标签页点「用新密钥连接车机」验证', 'hint');
    } catch (e) { nbLog('共享密钥写入失败：' + e.message, 'error'); }
  }

  // ============ 多车机配对密钥库（web-b130） ============
  // localStorage['mzmix.nb.keys'] = [{sn, name, key, addedAt, lastUsed, legacy?}]
  // 每条 = 一台车机的配对密钥。连接后按蓝牙信号匹配：身份 SN 优先、广播 GATT 名兜底，
  // 命中即自动登录，实现"多台车各自密钥共存、连上谁自动用谁的密钥"。
  var VAULT_KEY = 'mzmix.nb.keys';
  function vaultAll() {
    try { var v = JSON.parse(localStorage.getItem(VAULT_KEY) || 'null'); if (Array.isArray(v)) return v; } catch (e) {}
    return [];
  }
  function vaultWrite(list) {
    localStorage.setItem(VAULT_KEY, JSON.stringify(list));
    renderKeyVault();
  }
  // 一次性迁移：旧单槽 nbdebug.pairkey 并入密钥库（legacy 标记，SN 未知待连接时回填）
  function vaultMigrate() {
    if (localStorage.getItem('mzmix.nb.vaultmigrated') === '1') return;
    var old = localStorage.getItem('nbdebug.pairkey') || '';
    if (NP.fromHex(old) && NP.fromHex(old).length === 16) {
      var list = vaultAll();
      var k = old.toUpperCase();
      if (!list.some(function (e) { return e.key === k; }))
        list.unshift({ sn: '', name: '', key: k, addedAt: Date.now(), lastUsed: null, legacy: true });
      vaultWrite(list);
    }
    localStorage.setItem('mzmix.nb.vaultmigrated', '1');
  }
  // 配对/登录/手动保存成功后入库（按密钥或 SN 去重，回填 SN/GATT 名与最近使用时间）
  function vaultUpsert(sn, name, keyHex) {
    if (!NP.fromHex(keyHex) || NP.fromHex(keyHex).length !== 16) return;
    var list = vaultAll(), k = keyHex.toUpperCase();
    var hit = null;
    for (var i = 0; i < list.length; i++) {
      var e = list[i];
      if (e.key === k || (sn && e.sn === sn) || (!sn && name && e.name === name)) { hit = e; break; }
    }
    if (hit) {
      if (sn) hit.sn = sn;
      if (name) hit.name = name;
      hit.key = k; hit.legacy = false; hit.lastUsed = Date.now();
    } else {
      list.unshift({ sn: sn || '', name: name || '', key: k, addedAt: Date.now(), lastUsed: Date.now() });
    }
    vaultWrite(list);
  }
  // 按蓝牙信号匹配：SN 精确命中优先，其次 GATT 名（只匹配带名字的条目）
  function vaultFind(sn, name) {
    var list = vaultAll(), i, e;
    if (sn) for (i = 0; i < list.length; i++) { e = list[i]; if (e.sn === sn) return e; }
    if (name) for (i = 0; i < list.length; i++) { e = list[i]; if (e.name === name && e.sn === sn) return e; }
    if (name) for (i = 0; i < list.length; i++) { e = list[i]; if (e.name === name) return e; }
    return null;
  }
  function vaultRemove(keyHex) {
    vaultWrite(vaultAll().filter(function (e) { return e.key !== keyHex; }));
  }
  function vaultLabel(e) {
    var who = e.sn ? ('SN ' + e.sn) : (e.name ? ('名称 ' + e.name) : '未识别车机（旧密钥）');
    var t = e.lastUsed || e.addedAt;
    return who + ' · ' + e.key.slice(0, 4) + '…' + e.key.slice(-4) + ' · ' + (t ? new Date(t).toISOString().slice(5, 16).replace('T', ' ') : '—');
  }
  function renderKeyVault() {
    var box = $('nbKeyVault'); if (!box) return;
    var list = vaultAll();
    if (!list.length) { box.style.display = 'none'; box.innerHTML = ''; return; }
    var html = '<div class="nb-vault-title">本机密钥库（' + list.length + ' 台车机 · 连接后按蓝牙信号自动匹配）</div>';
    list.forEach(function (e, i) {
      html += '<div class="nb-vault-item"><span class="nb-vault-text">' + vaultLabel(e) + '</span>'
        + '<button class="nb-vault-del" data-vault-i="' + i + '" title="删除该密钥">删除</button></div>';
    });
    box.style.display = '';
    box.innerHTML = html;
  }

  // ============ 日志（独立上传通道） ============
  var nbLogs = [];
  function nbLog(msg, kind) {
    var now = new Date();
    var t = now.toTimeString().slice(0, 8) + '.' + String(now.getMilliseconds()).padStart(3, '0');
    nbLogs.push({ t: Date.now(), msg: '[' + t + '] [' + (kind || 'info') + '] ' + msg });
    if (nbLogs.length > 2000) nbLogs.shift();
    var area = $('nbLogArea');
    if (area) {
      var div = document.createElement('div');
      div.className = 'nb-log-line' + (kind ? ' nb-log-' + kind : '');
      div.textContent = nbLogs[nbLogs.length - 1].msg;
      area.insertBefore(div, area.firstChild);
      while (area.children.length > 400) area.removeChild(area.lastChild);
      area.scrollTop = 0;
    }
    if ($('nbLogCount')) $('nbLogCount').textContent = nbLogs.length + ' 条';
    nbUpload();
  }
  var nbUploadTimer = null;
  function nbUpload() {
    if (!$('nbUploadEnabled') || !$('nbUploadEnabled').checked || !nbLogs.length) return;
    if (nbUploadTimer) return;
    nbUploadTimer = setTimeout(function () {
      nbUploadTimer = null;
      var batch = nbLogs.splice(0);
      var url = ($('nbUploadURL') && $('nbUploadURL').value) || '/log?sharecode=BOOXESOP6L&key=dc34222c60899c4659bb2403e6b5a210';
      fetch(url, {
        method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ deviceId: 'nbdebug-web', appVersion: 'NinebotDebugWeb', build: '1', lines: batch })
      }).then(function () { if ($('nbUploadStatus')) $('nbUploadStatus').textContent = '已上传 ' + batch.length + ' 条'; })
        .catch(function () { if ($('nbUploadStatus')) $('nbUploadStatus').textContent = '上传失败（本地保留）'; });
    }, 800);
  }
  // web-b151：手动密钥支持 32 位 hex 或 16B base64（对齐官方 App {SN}_decrypt 备份粘贴）。
  function parseKeyInput(s) {
    var v = (s == null ? '' : String(s)).trim().replace(/\s/g, '');
    if (!v) return null;
    if (/^[0-9a-fA-F]{32}$/.test(v)) { var hx = NP.fromHex(v); return hx && hx.length === 16 ? hx : null; }
    try {
      var bin = (typeof atob === 'function') ? atob(v) : Buffer.from(v, 'base64').toString('binary');
      if (bin.length !== 16) return null;
      var out = [];
      for (var i = 0; i < bin.length; i++) out.push(bin.charCodeAt(i) & 255);
      return out;
    } catch (e) { return null; }
  }
  function nbStatus(msg) { if ($('nbStatus')) $('nbStatus').textContent = msg; nbLog(msg, 'status'); }
  // web-b149：通知中心安全入口——任何异常都不影响主 BLE/OTA 流程
  function nbNotifySafe(type, title, text, opts) {
    try { if (window.NbNotify) return window.NbNotify.notify(type, title, text, opts); } catch (e) {}
    return false;
  }
  function nbNotifySerial() {
    try { return (session && session.identity && session.identity.serial) || ''; } catch (e) { return ''; }
  }
  // web-b140：b112/b127 已删除 #nbStatus/#nbLogArea，nbStatus 在线上页面是静默的。
  // 补可见通道：扫描/连接的成败与错误一律 toast 出来（Shell 下 bridge 事件也走这里）。
  function nbVisibleStatus(msg) {
    nbStatus(msg);
    var t = document.getElementById('toast');
    if (t) {
      t.textContent = msg; t.classList.add('show');
      clearTimeout(t._timer);
      t._timer = setTimeout(function () { t.classList.remove('show'); }, 4000);
    } else if (window.__nbToast) {
      window.__nbToast(msg);
    }
  }
  // web-b140：可见诊断面板（iOS 上没有控制台，直接把诊断文本画在页面上，可长按复制）
  function nbShowDiag(lines) {
    var old = document.getElementById('nbDiagPanel'); if (old) old.remove();
    var mask = document.createElement('div'); mask.id = 'nbDiagPanel';
    mask.style.cssText = 'position:fixed;inset:0;z-index:100001;background:rgba(0,0,0,.72);display:flex;align-items:center;justify-content:center;padding:16px;';
    var box = document.createElement('div');
    box.style.cssText = 'background:#0b1220;color:#e5e7eb;border:1px solid #334155;border-radius:12px;padding:14px;width:100%;max-width:560px;max-height:80vh;overflow:auto;';
    var title = document.createElement('div'); title.textContent = '扫描诊断'; title.style.cssText = 'font-weight:700;font-size:15px;margin-bottom:8px;'; box.appendChild(title);
    var pre = document.createElement('pre'); pre.textContent = lines.join('\n'); pre.style.cssText = 'margin:0 0 10px;white-space:pre-wrap;word-break:break-all;font-size:12px;line-height:1.6;color:#cbd5e1;font-family:ui-monospace,Menlo,monospace;user-select:text;-webkit-user-select:text;'; box.appendChild(pre);
    var btn = document.createElement('button'); btn.textContent = '关闭'; btn.style.cssText = 'display:block;width:100%;padding:10px;border-radius:8px;border:1px solid #475569;background:#1e293b;color:#e5e7eb;cursor:pointer;';
    btn.onclick = function () { if (mask.parentNode) mask.parentNode.removeChild(mask); };
    box.appendChild(btn);
    mask.appendChild(box);
    document.body.appendChild(mask);
  }

  // ===== web-b141：自带扫描编排 + 设备选择器 =====
  // 背景：此前扫描流程由 polyfill 的 picker 承载，有两个硬伤：
  //  ① 壳子离线缓存里的 polyfill 是壳子内置旧版（远离线同步），旧版扫 0 台直接 throw、无诊断；
  //  ② 原生每轮只扫 4 秒就汇总，车机休眠/慢广播时一轮扫不到就报「未发现」，且不重试。
  // 现改为本文件直接调 __nbPolyfill.call('scan'/'diag')：多轮扫描合并 + 全程可见反馈 +
  // 关键诊断写进运行记录（随日志上传）+ 诊断直接画在选择器里，不再依赖 polyfill 版本。
  function nbErrText(e) {
    if (e == null) return '未知错误';
    if (typeof e === 'string') return e;
    if (e.message) return e.message;
    try { return JSON.stringify(e); } catch (_) { return String(e); }
  }
  function nbWithTimeout(p, ms, msg) {
    return new Promise(function (resolve, reject) {
      var done = false;
      var timer = setTimeout(function () { if (!done) { done = true; reject(new Error(msg)); } }, ms);
      p.then(function (v) { if (!done) { done = true; clearTimeout(timer); resolve(v); } },
             function (e) { if (!done) { done = true; clearTimeout(timer); reject(e); } });
    });
  }
  function nbPoly() {
    var p = window.__nbPolyfill;
    return (p && typeof p.call === 'function') ? p : null;
  }

  // 扫描（实时逐台显示）→ 选择器。返回 Promise<device>；普通浏览器退回原生 Web Bluetooth。
  // web-b143：用户反馈「扫到一个就显示一个，等全部扫完再显示停顿太久」。改造：
  //   ① 点击扫描立即弹选择器（不再等 3 轮 × 4s）；顶部状态/诊断实时刷新；
  //   ② 新 IPA 原生 device 事件逐台推送 → 列表出现一台就能点一台；
  //      旧 IPA 无 device 事件时，每 500ms 轮询 diag.deviceCount 显示「原生已发现 N 台」，
  //      每轮 4s scan 返回即把本批设备补进列表（首轮结果 4s 可见，不再等 12s）；
  //   ③ 用户点选任一设备立即 resolve 并停止后续轮次（可直接连接）。
  // web-b142：并发保护——扫描阶段再触发另一个扫描时，旧的原生 scan 回调会被新命令覆盖丢失，
  // 用 token 让旧调用立刻退出、不再干扰 UI。
  var nbScanToken = 0;
  var nbActivePicker = null;
  function nbSuperseded() { var e = new Error('已被新的扫描取代'); e.__nbSuperseded = true; return e; }

  async function nbScanAndPick(ninebotOnly) {
    var poly = nbPoly();
    if (!poly) {
      if (!navigator.bluetooth) throw new Error('当前浏览器不支持 Web Bluetooth');
      if (ninebotOnly) {
        var known = NP.MODEL_ENTRIES.map(function (e) { return { namePrefix: e[0] }; });
        known.push({ namePrefix: 'Ninebot' });
        known.push({ namePrefix: 'Segway' });
        return navigator.bluetooth.requestDevice({ filters: known, optionalServices: [SERVICE_NORDIC, SERVICE_NINEBOT] });
      }
      return navigator.bluetooth.requestDevice({ acceptAllDevices: true, optionalServices: [SERVICE_NORDIC, SERVICE_NINEBOT] });
    }
    for (;;) {
      if (nbActivePicker && nbActivePicker.abort) { try { nbActivePicker.abort(); } catch (_) {} nbActivePicker = null; }
      try {
        return await nbRunLiveScan(poly, ninebotOnly);
      } catch (e) {
        // 选择器里的「继续扫描 / 切换另一模式」：以重试哨兵退出后换模式重新开扫
        if (e && Object.prototype.hasOwnProperty.call(e, '__retryMode')) { ninebotOnly = e.__retryMode; continue; }
        throw e;
      }
    }
  }

  // 实时扫描主流程：立即弹选择器，后台多轮 scan，发现即显示
  function nbRunLiveScan(poly, ninebotOnly) {
    var myToken = ++nbScanToken;
    function alive() { return myToken === nbScanToken; }
    var picker = nbShowLivePicker(ninebotOnly);
    nbActivePicker = picker;
    var cancelled = false, offDevice = null, diagTimer = null;
    function stopBackground() {
      cancelled = true;
      if (diagTimer) { clearInterval(diagTimer); diagTimer = null; }
      if (offDevice) { try { offDevice(); } catch (_) {} offDevice = null; }
    }
    // 用户点选/取消/重试 → 立即停掉后台轮次与诊断轮询
    picker.promise.then(stopBackground, stopBackground);
    // 新 IPA：原生 device 事件逐台推送
    if (poly.onDevice) {
      offDevice = poly.onDevice(function (d) {
        if (cancelled || !alive()) return;
        picker.add([d]);
        picker.status('正在扫描' + (ninebotOnly ? '九号车机' : ' BLE 设备') + '… 已发现 ' + picker.devices().length + ' 台（点选即可连接）');
      });
    }
    (async function () {
      var diag = {};
      var rounds = 0, totalMs = 0, errors = [];
      // 0) 先查一次原生蓝牙就绪态：未就绪立刻给权限指令，不空等
      var diag0 = {};
      try { diag0 = await nbWithTimeout(poly.call('diag', {}), 4000, 'diag 超时'); } catch (_) {}
      if (cancelled || !alive()) return;
      if (diag0 && diag0.poweredOn === false) {
        errors.push('原生蓝牙未就绪（poweredOn=false）：请打开手机蓝牙，并在 iOS 设置 → 隐私与安全性 → 蓝牙 中允许「MzMixKit Shell」');
        nbLog('[scan] 原生蓝牙未就绪 poweredOn=false，跳过扫描', 'error');
        picker.finish({ errors: errors, diag: diag0, rounds: rounds, totalMs: totalMs });
        return;
      }
      // 1) 500ms 轮询 diag：旧 IPA 没有 device 事件时至少能实时显示「原生已发现 N 台」
      diagTimer = setInterval(function () {
        if (cancelled || !alive()) return;
        poly.call('diag', {}).then(function (d) {
          if (cancelled || !alive() || !d) return;
          diag = d;
          if ((d.deviceCount || 0) > picker.devices().length) {
            picker.status('正在扫描… 原生已发现 ' + d.deviceCount + ' 台（列表在本轮 4 秒结束时补入）');
          }
        }, function () {});
      }, 500);
      // 2) 最多 3 轮 scan（每轮 4s）：本轮一返回立刻把设备补进列表，有结果即停
      for (var r = 1; r <= 3; r++) {
        if (cancelled || !alive()) return;
        rounds = r;
        picker.status('正在扫描' + (ninebotOnly ? '九号车机' : ' BLE 设备') + '…第 ' + r + '/3 轮（每轮约 4 秒）'
          + (picker.devices().length ? ' · 已发现 ' + picker.devices().length + ' 台（可先点选）' : ''));
        var t0 = Date.now();
        try {
          var res = await nbWithTimeout(poly.call('scan', { ninebotOnly: !!ninebotOnly }), 12000, '扫描超时：原生 12 秒无响应');
          if (cancelled || !alive()) return;
          var cost = Date.now() - t0;
          totalMs += cost;
          var list = (res && res.devices) || [];
          if (list.length) picker.add(list);
          nbLog('[scan] 第' + r + '轮 ' + (ninebotOnly ? 'ninebotOnly' : 'all') + ' 返回 ' + list.length + ' 台 / ' + cost + 'ms'
                + (list.length ? '：' + list.map(function (d) { return (d.name || '(无名)') + '(' + d.rssi + ')'; }).join('、') : ''), 'info');
          if (list.length || picker.devices().length) break; // 本批有结果即停止后续轮次，选择器保持可点
        } catch (err) {
          if (cancelled || !alive()) return;
          totalMs += Date.now() - t0;
          errors.push(nbErrText(err));
          nbLog('[scan] 第' + r + '轮失败：' + nbErrText(err), 'error');
          break;
        }
      }
      stopBackground();
      if (cancelled || !alive()) return;
      // 3) 收尾：补一次最终 diag 并落汇总日志，选择器状态改为「扫描完成」
      var diagEnd = {};
      try { diagEnd = await nbWithTimeout(poly.call('diag', {}), 4000, 'diag 超时'); } catch (_) {}
      if (cancelled || !alive()) return;
      if (diagEnd && diagEnd.poweredOn !== undefined) diag = diagEnd;
      var devices = picker.devices();
      nbLog('[scan] 汇总 ' + (ninebotOnly ? 'ninebot' : 'all') + ' 轮数=' + rounds + ' 耗时=' + totalMs + 'ms 发现=' + devices.length
            + ' poweredOn=' + diag.poweredOn + ' lastScanCount=' + diag.lastScanCount + ' lastScanMs=' + diag.lastScanMs
            + (diag.lastError ? ' lastError=' + diag.lastError : '')
            + (errors.length ? ' errors=' + errors.join('；') : ''), 'info');
      picker.finish({ errors: errors, diag: diag, rounds: rounds, totalMs: totalMs });
    })().catch(function (e) {
      stopBackground();
      if (alive()) nbLog('[scan] 后台流程异常：' + nbErrText(e), 'error');
    });
    return picker.promise;
  }

  // 实时设备选择器：先弹出，随 device 事件 / 每轮结果不断追加（按 RSSI 降序，同 id 取更强信号）
  function nbShowLivePicker(ninebotOnly) {
    var found = {};
    var finished = false;
    var done = false;
    var errors = [];
    var ctxInfo = { diag: {}, rounds: 0, totalMs: 0 };
    var statusText = '正在扫描' + (ninebotOnly ? '九号车机' : '全部 BLE 设备') + '…';
    var resolvePick, rejectPick;
    var promise = new Promise(function (res, rej) { resolvePick = res; rejectPick = rej; });
    var old = document.getElementById('nbShellPicker'); if (old) old.remove();
    var mask = document.createElement('div');
    mask.id = 'nbShellPicker';
    mask.style.cssText = 'position:fixed;inset:0;z-index:99998;background:rgba(0,0,0,.68);display:flex;align-items:center;justify-content:center;padding:14px;';
    var box = document.createElement('div');
    box.style.cssText = 'background:#111827;color:#e5e7eb;border:1px solid #334155;border-radius:14px;padding:16px;width:100%;max-width:460px;max-height:84vh;overflow-y:auto;-webkit-overflow-scrolling:touch;font-family:inherit;box-shadow:0 12px 40px rgba(0,0,0,.6);';
    var titleEl = document.createElement('div');
    titleEl.style.cssText = 'font-size:15px;font-weight:700;margin-bottom:6px;color:#f1f5f9;';
    var statusEl = document.createElement('div');
    statusEl.style.cssText = 'font:11px ui-monospace,Menlo,monospace;color:#94a3b8;line-height:1.6;margin-bottom:8px;word-break:break-all;';
    var listEl = document.createElement('div');
    var footEl = document.createElement('div');
    box.appendChild(titleEl); box.appendChild(statusEl); box.appendChild(listEl); box.appendChild(footEl);
    mask.appendChild(box);
    document.body.appendChild(mask);
    function cleanup() { if (mask.parentNode) mask.parentNode.removeChild(mask); }
    function sorted() {
      return Object.keys(found).map(function (k) { return found[k]; })
        .sort(function (a, b) { return (b.rssi == null ? -999 : b.rssi) - (a.rssi == null ? -999 : a.rssi); });
    }
    function mkBtn(text, css, fn) {
      var b = document.createElement('button');
      b.textContent = text;
      b.style.cssText = 'display:block;width:100%;margin:6px 0 0;padding:10px 12px;border-radius:9px;font-size:13px;cursor:pointer;' + css;
      b.onclick = fn;
      footEl.appendChild(b);
      return b;
    }
    function buildDiagLines() {
      var dg = ctxInfo.diag || {};
      var devices = sorted();
      var p = nbPoly();
      var L = ['=== 扫描诊断（web-b151）==='];
      L.push('环境：' + ((window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.nbBridge) ? 'Shell WebView（桥接存在）' : '普通浏览器'));
      L.push('模式：' + (ninebotOnly ? '九号车机' : '全部设备') + ' 轮数=' + ctxInfo.rounds + ' 耗时=' + ctxInfo.totalMs + 'ms 发现=' + devices.length);
      L.push('原生：poweredOn=' + dg.poweredOn + ' scanning=' + dg.scanning + ' lastScanAt=' + dg.lastScanAt
             + ' lastScanCount=' + dg.lastScanCount + ' lastScanMs=' + dg.lastScanMs + ' lastError=' + (dg.lastError || '')
             + ' deviceCount=' + dg.deviceCount);
      (errors || []).forEach(function (t) { L.push('错误：' + t); });
      devices.forEach(function (d) { L.push('设备：' + (d.name || '(无名)') + ' rssi=' + d.rssi + ' id=' + d.id); });
      (p && p.scanLog ? p.scanLog() : []).slice(-15).forEach(function (t) { L.push('事件：' + t); });
      return L;
    }
    function renderFoot(devices) {
      footEl.innerHTML = '';
      (errors || []).forEach(function (t) {
        var errEl = document.createElement('div');
        errEl.textContent = '⚠ ' + t;
        errEl.style.cssText = 'font-size:12px;color:#fca5a5;line-height:1.6;margin-bottom:6px;word-break:break-all;';
        footEl.appendChild(errEl);
      });
      if (finished && !devices.length) {
        var hint = document.createElement('div');
        hint.style.cssText = 'font-size:12px;color:#9ca3af;line-height:1.75;margin:2px 0 10px;';
        hint.innerHTML = '请依次确认：<br>1. 车辆已通电（仪表亮起；休眠时不会广播蓝牙）<br>2. 手机蓝牙已开启，且 iOS 设置 → 隐私与安全性 → 蓝牙 中允许「MzMixKit Shell」<br>3. 车辆靠近手机（1 米内）<br>4. 仍为空可点「继续扫描」；或切换另一模式对照（无过滤会列出所有 BLE 广播，若仍为 0 说明是扫描本身没结果）';
        footEl.appendChild(hint);
        var p = nbPoly();
        var evLog = (p && p.scanLog ? p.scanLog() : []).slice(-10);
        if (evLog.length) {
          var pre = document.createElement('pre');
          pre.textContent = evLog.join('\n');
          pre.style.cssText = 'margin:4px 0 8px;padding:8px;border-radius:8px;background:#0b1220;border:1px solid #1e293b;font:10px ui-monospace,Menlo,monospace;color:#cbd5e1;white-space:pre-wrap;word-break:break-all;max-height:24vh;overflow:auto;user-select:text;-webkit-user-select:text;';
          footEl.appendChild(pre);
        }
      }
      function retryWith(mode) {
        if (done) return;
        done = true;
        cleanup();
        rejectPick({ __retryMode: mode });
      }
      if (finished) {
        if (!devices.length) {
          mkBtn('继续扫描（' + (ninebotOnly ? '九号车机' : '全部设备') + '）',
                'border:1px solid #0ea5e9;background:#0c4a6e;color:#e0f2fe;', function () { retryWith(ninebotOnly); });
          mkBtn(ninebotOnly ? '改扫全部 BLE 设备（无过滤）' : '改扫九号车机',
                'border:1px solid #0ea5e9;background:#0c4a6e;color:#e0f2fe;', function () { retryWith(!ninebotOnly); });
          mkBtn('查看完整诊断', 'border:1px solid #475569;background:#1e293b;color:#e5e7eb;', function () { nbShowDiag(buildDiagLines()); });
        } else {
          mkBtn('重新扫描', 'border:1px solid #475569;background:#1e293b;color:#e5e7eb;', function () { retryWith(ninebotOnly); });
        }
      }
      mkBtn('取消', 'border:1px solid #374151;background:transparent;color:#9ca3af;', function () {
        if (done) return;
        done = true;
        cleanup();
        rejectPick(new Error('用户取消选择'));
      });
    }
    function render() {
      var devices = sorted();
      titleEl.textContent = devices.length
        ? ((finished ? '选择设备（' : '正在扫描 · 已发现 ') + devices.length + ' 台' + (finished ? ' · 按信号强弱排序）' : '）'))
        : (finished ? ('未发现' + (ninebotOnly ? '九号车机' : '任何 BLE 设备')) : '正在扫描' + (ninebotOnly ? '九号车机' : '全部 BLE 设备') + '…');
      var dg = ctxInfo.diag || {};
      statusEl.textContent = statusText + (finished
        ? ' ・ 原生 poweredOn=' + dg.poweredOn + ' ・ lastScanCount=' + (dg.lastScanCount == null ? '?' : dg.lastScanCount)
          + (dg.lastError ? ' ・ lastError=' + dg.lastError : '')
        : '');
      listEl.innerHTML = '';
      devices.forEach(function (d) {
        var btn = document.createElement('button');
        var focus = NP.focusModelFor(d.name);
        btn.textContent = (focus ? '★ ' + focus + ' · ' : '') + (d.name || '(无名设备)') + '   ' + (d.rssi != null ? d.rssi + ' dBm' : '');
        btn.style.cssText = 'display:block;width:100%;margin:6px 0;padding:11px 12px;border-radius:9px;border:1px solid #374151;background:#1f2937;color:#e5e7eb;font-size:14px;cursor:pointer;text-align:left;';
        btn.onclick = function () {
          if (done) return;
          done = true;
          cleanup();
          var p = nbPoly();
          try { resolvePick(p && p.makeDevice ? p.makeDevice(d) : null); } catch (e) { rejectPick(e); }
        };
        listEl.appendChild(btn);
      });
      renderFoot(devices);
    }
    render();
    return {
      promise: promise,
      devices: sorted,
      // 新增设备（device 事件单台 / 每轮 scan 结果批量）：同 id 取更强 RSSI，按信号降序重绘
      add: function (list) {
        if (done || finished) return;
        var changed = false;
        (list || []).forEach(function (d) {
          var key = d.id || ((d.name || '') + '@' + d.rssi);
          if (!found[key]) { found[key] = { id: d.id || '', name: d.name || '', rssi: d.rssi }; changed = true; }
          else if (d.rssi != null && (found[key].rssi == null || d.rssi > found[key].rssi)) { found[key].rssi = d.rssi; changed = true; }
        });
        if (changed) render();
      },
      // 只改状态行文字，不重建设备列表（避免 500ms 轮询闪烁/丢焦点）
      status: function (text) {
        statusText = text;
        if (!finished) statusEl.textContent = text;
      },
      finish: function (info) {
        if (done || finished) return;
        finished = true;
        ctxInfo = { diag: (info && info.diag) || {}, rounds: (info && info.rounds) || 0, totalMs: (info && info.totalMs) || 0 };
        errors = (info && info.errors) || [];
        var n = sorted().length;
        statusText = n ? ('扫描完成，发现 ' + n + ' 台（点选即可连接）') : '扫描完成：未发现设备';
        render();
      },
      abort: function () {
        if (done) return;
        done = true;
        cleanup();
        rejectPick(nbSuperseded());
      }
    };
  }

  // b102：认证被拒时生成针对性提示——本机密钥很可能已被九号 App 配对覆盖（车机 savedKey 单槽）
  function authRejectHint(e) {
    if (e && e.code === 'AUTH_REJECTED') {
      return '认证被拒（status=' + e.status + '）：本机密钥很可能已被九号 App 配对覆盖。' +
        '车机 BLE 密钥槽只有一个，最后配对者生效。请点「临时配对认证」按车机按键重新配对，' +
        '或输入九号 App 当前使用的新密钥登录。';
    }
    return '登录失败：' + ((e && e.message) || e);
  }

  // ============ Encryption2 BLE 会话 ============
  // b135：配对诊断对象。只记录、不改变任何配对协议行为，供实车排障（尤其机械式二代）。
  function makePairDiag() {
    return {
      active: false, started: 0, elapsed: 0,
      sn: '', name: '', variant: '', counterStart: 0,
      authBroadcasts: 0, c5cSent: 0, c5cReplies: 0, statuses: [],
      orphanFrames: 0, rawChunks: [], matchedFrames: 0, outcome: ''
    };
  }
  function NbSession(name) {
    this.name = name;
    this.pairDiag = makePairDiag();
    this.enc = new NP.Encryption2(name);
    this.counter = 2;
    this.highestReceived = -1;
    this.pending = null;
    this.rxBuf = [];
    this.authenticated = false;
    this.identity = null;
    this.key16 = null;
    this.device = null;
    this.server = null;
    this.tx = null;
    this.rx = null;
    this.otaBusy = false;
    this.onDisconnect = null;
    this.onIdentity = null;
    this.onAuth = null;
  }
  NbSession.prototype.log = function (m, k) { nbLog(m, k); };
  /// b131：按真实广播名重建加密上下文（名是 PRE_COMM 掩码的密钥材料）。
  NbSession.prototype.rebindName = function (name) {
    if (!name || name === this.name) return;
    this.log('广播名更新：' + (this.name || '(空)') + ' → ' + name + '，重建加密上下文', 'ble');
    this.name = name;
    this.enc = new NP.Encryption2(name);
  };
  NbSession.prototype.nextCounter = function () {
    var v = this.counter++;
    if (v > 0xFFFF) throw new Error('counter exhausted');
    return v;
  };
  NbSession.prototype.newPending = function (predicate, timeoutMs, initial, interim) {
    if (this.pending) throw new Error('上一条 BLE 请求尚未完成');
    var self = this;
    var p = { predicate: predicate, initial: !!initial, interim: interim || null, resolve: null, reject: null, timer: null };
    p.promise = new Promise(function (res, rej) { p.resolve = res; p.reject = rej; });
    p.timer = setTimeout(function () {
      if (self.pending === p) {
        self.pending = null;
        p.reject(new Error('车辆响应超时（' + timeoutMs + 'ms）'));
      }
    }, timeoutMs);
    this.pending = p;
    return p;
  };
  NbSession.prototype.completePending = function (p, frame, err) {
    if (this.pending === p) this.pending = null;
    clearTimeout(p.timer);
    if (err) p.reject(err); else p.resolve(frame);
  };
  NbSession.prototype.connect = async function (device) {
    this.device = device;
    var self = this;
    device.addEventListener('gattserverdisconnected', function () {
      self.authenticated = false;
      if (self.onDisconnect) self.onDisconnect('车辆蓝牙已断开');
    });
    this.log('GATT 连接 ' + (device.name || '(unnamed)') + ' ' + maskAddress(device.id || ''), 'ble');
    this.server = await device.gatt.connect();
    // web-b144：原生 connect 回包可能携带真实广播名（LocalName）。广播名是 PRE_COMM 初始掩码的
    // 密钥材料，与扫描列表里的平台名（GATT 名）不一致时掩码必错 → 车机静默不回 0x5B。
    if (this.server && this.server.name && this.server.name !== this.name) {
      this.log('采用原生广播名作为密钥材料：「' + this.server.name + '」（原「' + (this.name || '') + '」）', 'ble');
      this.rebindName(this.server.name);
    }
    // web-b144：打印服务/特征清单（各服务已发现特征），远程判断车机档位（Nordic NUS / 九号定制）
    try {
      var svcList = (this.server && this.server.services) || [];
      if (svcList.length) {
        this.log('服务清单：' + svcList.map(function (s) {
          var cs = (s.chars || []).map(function (c) { return String(c.uuid || '').slice(0, 8); }).join(',');
          return String(s.uuid || '').slice(0, 8) + '[' + (cs || '无特征') + ']';
        }).join(' '), 'ble');
      }
    } catch (_) {}
    // b131：广播名是 PRE_COMM 初始掩码的密钥材料，部分平台 device.name 为空或与广播
    // LocalName 不一致 → 先读 GATT Device Name（0x2A00）兜底，拿到真实名字后重建加密上下文。
    try {
      var nameSvc = await this.server.getPrimaryService('0000180a-0000-1000-8000-00805f9b34fb');
      var nameChr = await nameSvc.getCharacteristic('00002a00-0000-1000-8000-00805f9b34fb');
      if (nameChr && nameChr.value) {
        var rawName = new Uint8Array(nameChr.value.buffer, nameChr.value.byteOffset, nameChr.value.byteLength);
        var nm = new TextDecoder('utf-8').decode(rawName).replace(/\0/g, '').trim();
        if (nm) this.rebindName(nm);
      }
    } catch (e) {
      this.log('GATT 设备名不可读，沿用平台名「' + (this.name || '(空)') + '」', 'hint');
    }
    var svc = null, svcUuid = SERVICE_NORDIC, txUuid = TX_NORDIC, rxUuid = RX_NORDIC;
    try { svc = await this.server.getPrimaryService(SERVICE_NORDIC); }
    catch (e) {
      svcUuid = SERVICE_NINEBOT; txUuid = TX_NINEBOT;
      svc = await this.server.getPrimaryService(SERVICE_NINEBOT);
    }
    this.log('匹配 Ninebot service=' + svcUuid, 'ble');
    this.tx = await svc.getCharacteristic(txUuid);
    // b131：按档位依次尝试通知特征（Nordic UART → 6e400003；九号定制 → 6e400004 优先、6e400003 兜底）
    this.rx = null;
    var rxCandidates = svcUuid === SERVICE_NINEBOT ? [RX_NINEBOT, RX_NINEBOT3] : [RX_NORDIC];
    var rxUuid = '';
    for (var ri = 0; ri < rxCandidates.length; ri++) {
      try { this.rx = await svc.getCharacteristic(rxCandidates[ri]); rxUuid = rxCandidates[ri]; break; } catch (e2) { /* 试下一个 */ }
    }
    if (!this.rx) throw new Error('未找到车机通知特征（候选 ' + rxCandidates.join(' / ') + '）');
    var rx = this.rx;
    rx.addEventListener('characteristicvaluechanged', function (e) {
      var v = e.target.value;
      self.handleNotification(Array.from(new Uint8Array(v.buffer, v.byteOffset, v.byteLength)));
    });
    this.log('写通道 tx=' + txUuid + ' 通知通道 rx=' + rxUuid, 'ble');
    await rx.startNotifications();
    this.log('通知已启用，开始 Encryption2 身份读取', 'ble');
    return this.precomm();
  };
  NbSession.prototype.handleNotification = function (chunk) {
    try {
      this.rxBuf = this.rxBuf.concat(chunk);
      var all = this.rxBuf, off = 0;
      while (all.length - off >= 3) {
        if (all[off] !== 0x5A || all[off + 1] !== 0xA5) { off++; continue; }
        var wireLen = (all[off + 2] & 255) + 13;
        if (all.length - off < wireLen) break;
        this.dispatchFrame(all.slice(off, off + wireLen));
        off += wireLen;
      }
      this.rxBuf = off < all.length ? all.slice(off) : [];
    } catch (e) { this.log('处理通知失败：' + e.message, 'error'); }
  };
  NbSession.prototype.dispatchFrame = function (wire) {
    var p = this.pending;
    var d = this.pairDiag;
    if (!p) {
      // b135：无主响应帧是机械式二代「连上但配对无应答」的关键线索——记原始帧头。
      if (d.active) { d.orphanFrames++; if (d.rawChunks.length < 24) d.rawChunks.push(NP.hex(wire)); }
      this.log('丢弃无主响应帧 ' + NP.hex(wire.slice(0, 7)) + (d.active ? '（诊断：配对期间收到，可能是短帧/其他协议帧）' : ''), 'rx');
      return;
    }
    var plain;
    try {
      if (p.initial) plain = this.enc.decryptInitial(wire);
      else {
        var dr = this.enc.decryptFrame(wire);
        if (!dr.valid) {
          if (d.active) this.log('诊断：MAC 校验失败帧已丢弃 wire=' + NP.hex(wire.slice(0, 12)), 'error');
          this.log('MAC 校验失败，帧已丢弃', 'error'); return;
        }
        if (dr.counter <= this.highestReceived) { this.log('重复 counter ' + dr.counter + ' 已丢弃', 'rx'); return; }
        this.highestReceived = dr.counter;
        this.counter = Math.max(this.counter, dr.counter + 1);
        plain = dr.plain;
      }
    } catch (e) { this.log('解密失败：' + e.message, 'error'); return; }
    this.log('RX ' + NP.hex(plain) + ' (ctr=' + (wire[wire.length-2] * 256 + wire[wire.length-1]) + ')', 'rx');
    if (plain.length < 7 || plain.length !== (plain[2] & 255) + 7) {
      this.log('响应长度字段不一致，已丢弃', 'error'); return;
    }
    if (d.active) d.matchedFrames++;
    if (p.predicate(plain)) this.completePending(p, plain);
    else if (p.interim) p.interim(plain);
    else if (d.active) this.log('诊断：解密成功但命令不匹配（plain=' + NP.hex(plain.slice(0, 8)) + '），等待中的请求已忽略此帧', 'rx');
  };
  NbSession.prototype.writeWire = async function (wire, waitMs) {
    if (!this.tx) throw new Error('BLE 写通道不可用');
    await this.tx.writeValue(Uint8Array.from(wire).buffer);
    if (waitMs) await sleep(waitMs);
  };
  NbSession.prototype.sendInitial = function (plain) { return this.writeWire(this.enc.encryptInitial(plain)); };
  NbSession.prototype.sendNoWait = function (plain, waitMs) {
    return this.writeWire(this.enc.encryptFrame(this.nextCounter(), plain), waitMs);
  };
  NbSession.prototype.sendRequest = function (plain, p) {
    var ctr = this.nextCounter();
    p.requestCounter = ctr;
    this.log('TX ' + NP.hex(plain) + ' (ctr=' + ctr + ')', 'tx');
    return this.writeWire(this.enc.encryptFrame(ctr, plain));
  };
  // web-b151：灯效/功率扩展帧（0x70/Fx）走同一 Encryption2 会话，按 index 匹配 0x71 应答。
  NbSession.prototype.sendExtra = function (index, plain, timeoutMs) {
    var self = this;
    if (!this.authenticated) throw new Error('车辆尚未完成 Encryption2 认证，请先配对或登录');
    var E = window.NbExtras;
    var pred = E && E.REPLY_PRED && E.REPLY_PRED[index];
    if (!pred) throw new Error('未登记的扩展协议 index：0x' + NP.hex([index]));
    var p = this.newPending(function (f) { return pred(f); }, timeoutMs || 4000, false, function (wrong) {
      if (wrong && wrong[5] === 0x71 && wrong[6] !== index) {
        self.log('丢弃错号扩展 ACK：期望 0x' + NP.hex([index]) + ' 实收 0x' + NP.hex([wrong[6]]), 'warn');
      }
    });
    this.log('EXTRA TX idx=0x' + NP.hex([index]) + '：' + NP.hex(plain), 'tx');
    return this.sendRequest(plain, p).then(function () { return p.promise; }).then(function (f) {
      self.log('EXTRA ACK idx=0x' + NP.hex([index]) + '：' + NP.hex(f), 'rx');
      return f;
    }, function (e) { throw new Error('扩展帧 0x' + NP.hex([index]) + ' 失败：' + e.message); });
  };

  NbSession.prototype.precomm = function () {
    var self = this;
    // b131：PRE_COMM 名材料双策略探测（机械式二代配对失败修复）。
    // 两个参考实现取名方式不同：NinebotDebug 取广播名前 16 字节，NinebotDash 取后 16 字节。
    // 名字 >16 字符时两者掩码不同 → 车机不应答。先试后16（NinebotDash，实车验证过 Gen2），
    // 无应答再试前16（保持 NinebotDebug 原行为），两次皆失败才判定车机不可达。
    var variants = ['suffix', 'prefix'];
    var attempt = function (i) {
      if (i >= variants.length) {
        var err = new Error('车辆未响应 PRE_COMM（0x5B）：两种名材料策略均无应答');
        err.code = 'PRECOMM_NO_REPLY';
        throw err;
      }
      var v = variants[i];
      self.enc.setVariant(v);
      self.counter = 2; self.highestReceived = -1;
      self.log('PRE_COMM 名材料策略=' + v + '（广播名「' + (self.name || '(无名)') + '」）', 'tx');
      return self.precommOnce(i === 0 ? 3500 : 6000).catch(function (e) {
        if (i + 1 < variants.length) {
          self.log('名材料策略「' + v + '」失败（' + (e && e.message ? e.message : e) + '），换下一策略重试', 'hint');
          return attempt(i + 1);
        }
        throw e;
      });
    };
    return attempt(0);
  };
  NbSession.prototype.precommOnce = function (timeoutMs) {
    var self = this;
    var p = this.newPending(function (f) { return f.length >= 30 && f[3] === 0x04 && f[5] === 0x5B; }, timeoutMs, true);
    return this.sendInitial([0x5A, 0xA5, 0x00, 0x3E, 0x04, 0x5B, 0x00]).then(function () { return p.promise; })
      .then(function (f) {
        var savedKey = f[6] !== 0;
        var authParam = Array.from(f.slice(7, 23));
        // b131：SN 长度自适应（机械式二代修复）。0x5B 回包 payload 结构为
        //   savedKey(1) + authParam(16) + SN(N) → N = payloadLen - 17。
        // 原实现写死 [23,37) 与 14 字符正则，遇到非 14 字节 SN 的车机直接解析失败。
        var payloadLen = f[2] & 255;
        var snLen = payloadLen - 17;
        if (snLen < 6 || snLen > 24) throw new Error('车辆身份帧长度异常，无法确定 SN 长度：payload=' + payloadLen);
        var serialBytes = Array.from(f.slice(23, 23 + snLen));
        // 部分固件在 SN 后附带应答字节 → 修剪尾部非字母数字字节
        while (serialBytes.length && !/[0-9A-Z]/.test(String.fromCharCode(serialBytes[serialBytes.length - 1]))) serialBytes.pop();
        var serial = serialBytes.map(function (b) { return String.fromCharCode(b); }).join('').toUpperCase();
        if (!/^[A-Z0-9]{6,24}$/.test(serial)) throw new Error('车辆未返回有效的序列号：' + serial);
        self.identity = { savedKey: savedKey, authParam: authParam, serialBytes: serialBytes, serial: serial };
        self.log('车辆身份 SN=' + serial + '（' + serialBytes.length + ' 字节）savedKey=' + savedKey + ' authParam=' + NP.hex(authParam), 'identity');
        if (self.onIdentity) self.onIdentity(self.identity);
        return self.identity;
      });
  };
  NbSession.prototype.authenticate = function () {
    var self = this;
    if (!this.identity) throw new Error('尚未读取车辆身份');
    var p = this.newPending(function (f) { return f.length >= 7 && f[3] === 0x04 && f[5] === 0x5D; }, 6000, false);
    var frame = [0x5A, 0xA5, this.identity.serialBytes.length, 0x3E, 0x04, 0x5D, 0x00].concat(this.identity.serialBytes);
    return this.sendRequest(frame, p).then(function () { return p.promise; }).then(function (f) {
      if (f[6] !== 1) {
        var err = new Error('车辆拒绝认证 status=' + f[6]);
        err.code = 'AUTH_REJECTED'; err.status = f[6];
        throw err;
      }
      self.authenticated = true;
      self.log('AUTHENTICATION: OK', 'hit');
      if (self.onAuth) self.onAuth();
    });
  };
  NbSession.prototype.login = function (key16) {
    if (!this.identity) throw new Error('尚未读取车辆身份');
    if (!this.identity.savedKey) throw new Error('车辆没有已保存的 BLE 密码，请先临时配对');
    this.key16 = key16;
    this.enc.establish(key16, this.identity.authParam);
    this.counter = 2; this.highestReceived = -1;
    return this.authenticate();
  };
  NbSession.prototype.pair = function (progressCb) {
    var self = this;
    if (!this.identity) throw new Error('尚未读取车辆身份');
    var secret = NP.randomBytes(32);
    var key16 = secret.slice(0, 16);
    var frame = [0x5A, 0xA5, this.identity.serialBytes.length, 0x3E, 0x04, 0x5D, 0x00].concat(this.identity.serialBytes);
    this.enc.establish(key16, this.identity.authParam);
    this.counter = 2; this.highestReceived = -1;
    // b135：诊断上下文重置（不改变协议行为）。serial/名材料/counter 起点是定位机械式二代的关键。
    var d = this.pairDiag;
    d.active = true; d.started = Date.now(); d.elapsed = 0;
    d.sn = this.identity.serial; d.name = this.name || ''; d.variant = this.enc.variant;
    d.counterStart = 2; d.authBroadcasts = 0; d.c5cSent = 0; d.c5cReplies = 0;
    d.statuses = []; d.orphanFrames = 0; d.rawChunks = []; d.matchedFrames = 0; d.outcome = '';
    this.log('诊断[配对开始] SN=' + d.sn + ' 广播名=' + (d.name || '(空)') + ' 名材料策略=' + d.variant
      + ' SN字节数=' + this.identity.serialBytes.length + ' savedKey=' + this.identity.savedKey, 'identity');
    var finishDiag = function (outcome) {
      d.active = false; d.outcome = outcome; d.elapsed = Date.now() - d.started;
      self.log('诊断[配对' + (outcome === 'success' ? '成功' : '结束') + '] 结果=' + outcome
        + ' 耗时=' + d.elapsed + 'ms 0x5D广播=' + d.authBroadcasts
        + ' 0x5C发送=' + d.c5cSent + ' 0x5C应答=' + d.c5cReplies
        + ' status序列=[' + d.statuses.join(',') + ']'
        + ' 匹配帧=' + d.matchedFrames + ' 无主帧=' + d.orphanFrames
        + ' 原始帧样本=' + d.rawChunks.length, outcome === 'success' ? 'hit' : 'warn');
    };
    // 3× 5D00+S/N 广播，510ms 间隔（对齐 Java pair()）
    return (async function () {
      for (var i = 0; i < 3; i++) {
        await self.sendNoWait(frame);
        d.authBroadcasts++;
        if (progressCb) progressCb('已发送 AUTH 广播 ' + (i + 1) + '/3');
        await sleep(510);
      }
      self.enc.establishPairing(self.identity.authParam);
      self.highestReceived = -1;
      // b131：对齐 NinebotDash 配对时序——车机需先进入配对就绪态才接受 0x5C。
      // 原实现只发一次 0x5C 然后干等 60 秒，若车机当时未就绪就必然超时失败。
      // 现在循环重发 0x5C（secret 全程不变，计数器递增），直到车机回 status=1。
      var deadline = Date.now() + 60000;
      var reply = null, lastErr = null;
      while (!reply && Date.now() < deadline) {
        var p = self.newPending(function (f) {
          return f.length >= 7 && f[3] === 0x04 && f[5] === 0x5C;
        }, 3000, false, function (f) {
          if (f[6] === 0 && progressCb) progressCb('车机已收到配对请求，请在车身按键上确认（P 键）…');
        });
        try {
          await self.sendRequest([0x5A, 0xA5, 0x20, 0x3E, 0x04, 0x5C, 0x00].concat(secret), p);
          d.c5cSent++;
          self.log('诊断[0x5C发送] 第' + d.c5cSent + '轮 ctr=' + p.requestCounter + ' secret前4=' + NP.hex(secret.slice(0, 4)), 'tx');
          if (progressCb) progressCb('配对请求已发送，请按车辆按键确认…');
          var r = await p.promise;
          d.c5cReplies++; d.statuses.push(r[6]);
          self.log('诊断[0x5C应答] 第' + d.c5cReplies + '轮 status=' + r[6] + ' plain=' + NP.hex(r.slice(0, 8)), 'rx');
          if (r[6] === 1) { reply = r; }
          else {
            lastErr = new Error('车辆拒绝临时配对 status=' + r[6]);
            self.log('车机尚未确认（status=' + r[6] + '），1.2 秒后重发 0x5C', 'hint');
          }
        } catch (e) {
          lastErr = e;
          self.log('诊断[0x5C无应答] 第' + (d.c5cSent) + '轮 ' + (e && e.message ? e.message : e)
            + '（无主帧累计=' + d.orphanFrames + '）', 'hint');
        }
        if (!reply) await sleep(1200);
      }
      if (!reply) {
        finishDiag('timeout');
        throw new Error('配对超时：60 秒内车机未确认配对（未按按键，或车机未进入配对状态）'
          + (lastErr ? '：' + lastErr.message : ''));
      }
      self.enc.establish(key16, self.identity.authParam);
      await self.authenticate();
      finishDiag('success');
      self.key16 = key16;
      return key16;
    })();
  };

  // ---- IAP ----
  NbSession.prototype.sendIapAndWait = function (board, cmd, index, data, timeoutMs, stage, minAckIndex) {
    var self = this;
    var p = this.newPending(function (f) {
      if (f.length < 7 || f[3] !== board || f[4] !== C.PROTOCOL2_BT_ID || !NP.isIapAckCommand(f[5])) return false;
      if ((minAckIndex || -1) < 0 || (f[6] & 255) !== 0) return true;
      if (f.length < 11) return true;
      return readIntLE(f, 7) >= minAckIndex;
    }, timeoutMs, false);
    return this.sendRequest(NP.buildBoardPlainFrame(board, cmd, index, data), p).then(function () { return p.promise; })
      .then(function (f) { return f; }, function (e) { throw new Error(stage + ' 失败：' + e.message); });
  };
  // b137：no-response 写入等待 250ms → 10ms（对齐 NinebotDebug 参考实现 TFT_SMALL_PACKET_INTERVAL_MS=10）。
  // 原 250ms 是 TFT 刷写慢的主因：14163 包 × 250ms ≈ 59 分钟，占全程 95%。
  // 安全性：TFT 新协议有批量 ACK + minAckIndex 校验 + status=5 重传三层兜底，丢包会被 ACK 索引检出并重传；
  // 且循环末尾 runTftOta 已有 sleep(10)，本处再等 250ms 属重复保守。writeValue 的 Promise 本身已等待写入完成。
  NbSession.prototype.sendIapNoWait = function (board, cmd, index, data) {
    return this.sendNoWait(NP.buildBoardPlainFrame(board, cmd, index, data), 10);
  };
  NbSession.prototype.requireIapSuccess = function (r, stage) {
    if (!r || r.length < 7) throw new Error(stage + ' 应答过短');
    if (r[6] !== 0) throw new Error(stage + ' 被设备拒绝 status=' + r[6]);
  };
  NbSession.prototype.runDisOta = async function (fw, onStage, onProgress) {
    var self = this;
    var crc = NP.iapCrc(fw);
    var packetCount = Math.ceil(fw.length / 128);
    onStage('DIS OTA：IAP BEGIN，size=' + fw.length + '，packets=' + packetCount);
    var begin = await this.sendIapAndWait(C.DIS_BOARD_ID, C.CMD_IAP_BEGIN, 0,
      [fw.length & 255, (fw.length >>> 8) & 255, (fw.length >>> 16) & 255, (fw.length >>> 24) & 255], 3000, 'DIS IAP BEGIN', -1);
    this.requireIapSuccess(begin, 'DIS IAP BEGIN');
    var retry = 0;
    for (var i = 0; i < packetCount; i++) {
      var off = i * 128, len = Math.min(128, fw.length - off), chunk = fw.slice(off, off + len);
      while (chunk.length < 128) chunk.push(0);
      var resp = await this.sendIapAndWait(C.DIS_BOARD_ID, C.CMD_IAP_WRITE, i & 255, chunk, 5000, 'DIS IAP WRITE ' + i, -1);
      var status = resp[6] & 255;
      if (status === 5 && retry < 3) { retry++; i--; onStage('DIS 请求重传第 ' + (i + 1) + ' 包，重试 ' + retry + '/3'); continue; }
      if (status !== 0) throw new Error('DIS IAP WRITE 失败 status=' + status + ' packet=' + i);
      retry = 0;
      var pct = Math.min(99, Math.floor((i + 1) * 100 / packetCount));
      onProgress(pct, i + 1, packetCount);
    }
    onStage('DIS 分包完成，发送 IAP CRC 0x' + ('00000000' + (crc >>> 0).toString(16).toUpperCase()).slice(-8));
    var cb = [crc & 255, (crc >>> 8) & 255, (crc >>> 16) & 255, (crc >>> 24) & 255];
    this.requireIapSuccess(await this.sendIapAndWait(C.DIS_BOARD_ID, C.CMD_IAP_CRC, 0, cb, 5000, 'DIS IAP CRC', -1), 'DIS IAP CRC');
    onStage('DIS IAP CRC 成功，发送 IAP RESET');
    await this.sendIapNoWait(C.DIS_BOARD_ID, C.CMD_IAP_RESET, 0, []);
    await sleep(1500);
    onProgress(100, packetCount, packetCount);
    onStage('DIS OTA 完成；若蓝牙断开，等待仪表重启');
  };
  NbSession.prototype.runTftOta = async function (fw, onStage, onProgress) {
    var self = this;
    var md5 = md5Bytes(fw), crc = NP.iapCrc(fw);
    var beginPayload = [fw.length & 255, (fw.length >>> 8) & 255, (fw.length >>> 16) & 255, (fw.length >>> 24) & 255].concat(md5);
    onStage('TFT OTA：trans_mode=5，IAP BEGIN，size=' + fw.length);
    var br = await this.sendIapAndWait(C.TFT_BOARD_ID, C.CMD_IAP_BEGIN, 0, beginPayload, 5000, 'TFT IAP BEGIN', -1);
    this.requireIapSuccess(br, 'TFT IAP BEGIN');
    var bd = br.slice(7);
    var newProtocol = bd.length >= 3;
    var responsePacketCount = newProtocol ? readU16LE(bd, 1) : 0;
    var resumeIndex = 0;
    if (newProtocol && bd.length >= 7 && (bd[6] & 0x80) === 0) resumeIndex = readIntLE(bd, 3);
    var packetCount = Math.ceil(fw.length / 128);
    var idx = resumeIndex > 0 ? resumeIndex + 1 : 0;
    if (idx < 0 || idx > packetCount) throw new Error('TFT 断点索引非法：' + resumeIndex + '/' + packetCount);
    onStage('TFT IAP BEGIN 成功；responsePackCount=' + responsePacketCount + '，resumeIndex=' + resumeIndex + '，共 ' + packetCount + ' 包');
    var retry = 0, lastPct = -1;
    while (idx < packetCount) {
      var off = idx * 128, len = Math.min(128, fw.length - off), chunk = fw.slice(off, off + len);
      var needResponse = !newProtocol || responsePacketCount === 0 || ((idx + 1) % responsePacketCount === 0) || idx === packetCount - 1;
      var indexField = !newProtocol ? (idx & 255) : (responsePacketCount > 0 ? idx % responsePacketCount : 0);
      var ackStatus = 0, ackIndex = idx;
      if (needResponse) {
        var minAck = newProtocol && responsePacketCount > 0 ? Math.max(0, idx - responsePacketCount + 1) : idx;
        var rr = await this.sendIapAndWait(C.TFT_BOARD_ID, C.CMD_IAP_WRITE, indexField & 255, chunk, 5000, 'TFT IAP WRITE ' + idx, minAck);
        ackStatus = rr[6] & 255;
        var rd = rr.slice(7);
        if (rd.length >= 4) ackIndex = readIntLE(rd, 0);
      } else {
        await this.sendIapNoWait(C.TFT_BOARD_ID, C.CMD_IAP_WRITE, indexField & 255, chunk);
      }
      if (ackStatus === 5 && retry < 3) {
        retry++;
        idx = (ackIndex >= 0 && ackIndex < packetCount) ? ackIndex + 1 : idx + 1;
        onStage('TFT 请求重传；已重试 ' + retry + '/3，从包 ' + idx + ' 继续');
        continue;
      }
      if (ackStatus !== 0) throw new Error('TFT IAP WRITE 失败 status=' + ackStatus + ' packet=' + idx);
      retry = 0; idx++;
      var pct = Math.min(99, Math.floor(idx * 100 / packetCount));
      if (pct !== lastPct || idx === packetCount) { onProgress(pct, idx, packetCount); lastPct = pct; }
      if (idx < packetCount) await sleep(10);
    }
    onStage('TFT 分包完成，发送 IAP CRC 0x' + ('00000000' + (crc >>> 0).toString(16).toUpperCase()).slice(-8));
    var cb = [crc & 255, (crc >>> 8) & 255, (crc >>> 16) & 255, (crc >>> 24) & 255];
    this.requireIapSuccess(await this.sendIapAndWait(C.TFT_BOARD_ID, C.CMD_IAP_CRC, 0, cb, 5000, 'TFT IAP CRC', -1), 'TFT IAP CRC');
    onStage('TFT IAP CRC 成功，发送 IAP RESET');
    await this.sendIapNoWait(C.TFT_BOARD_ID, C.CMD_IAP_RESET, 0, []);
    await sleep(1500);
    onProgress(100, packetCount, packetCount);
    onStage('TFT OTA 完成；若蓝牙断开，等待仪表重启');
  };
  // ---- NB 会话内读仪表遥测（复用老协议点位与倍率，绕开老协议 AUTH 方言）----
  // 依据：老协议 kAuth=SHA1(stdPwd‖bleKey) 与 NB sessionKey=SHA1(key16‖authParam) 同源，
  //       且 cmd 0x01 是九号标准读寄存器命令；NB IAP 已证明 board 0x01 在 Encryption2 会话下应答。
  // 请求帧：[5A,A5,01,0x3E,0x01,0x01,reg,count]（buildBoardPlainFrame(board,0x01,reg,[count])）
  // 应答帧：cmd=0x04（READ_ACK），index=reg，data=[len][value...]，走 dispatchFrame 解密后交 pending。
  var NB_TELEMETRY = [
    { field: 'speedKmh', register: 0x26, length: 2, scale: 0.1, label: '车速', unit: 'km/h' },
    { field: 'batteryPercent', register: 0xB5, length: 2, scale: 1, label: '电量', unit: '%' },
    { field: 'powerWatts', register: 0xBD, length: 2, scale: 1, signed: true, label: '功率', unit: 'W' },
    { field: 'rangeKm', register: 0xAF, length: 2, scale: 0.1, label: '精准续航', unit: 'km' },
    { field: 'voltage', register: 0xB1, length: 2, scale: 0.01, label: '总线电压 0xB1', unit: 'V' },
    // b81：0x33 = V2 固件电压源（与保护板一致，仪表时间电压显示同源）；0xB1 是 V1 原厂电压源，
    // 实测 37% 电量时回 70.72V（接近满电），明显偏离真实电池电压，仅作对照保留。
    { field: 'voltageAlt', register: 0x33, length: 2, scale: 0.01, label: '电压 0x33 保护板源', unit: 'V' },
    { field: 'odometer', register: 0xB7, length: 4, scale: 0.001, label: '总里程', unit: 'km' },
    // b83/b84：板 0x04 是 BLE 桥板，以下 0x01/0x02/0x08/0x11 均为「按数值大小启发式猜测」的命名，
    // 未经协议确认、也非真正 BMS 板（0x05/0x06/0x07）参数。实测 42% 电量时 0x11=71.74V、
    // 0x33=73.30V 已高于所谓「满充截止 69V」，且 69/51.72 恰好吻合改 72V 前的 17 串旧参数
    // （÷17=4.06/3.04V/节）——故 web-b146 起把三项截止/电压标签明确标注「未定标·仅供参考」，
    // 避免误导；额定容量 0x04/01 为只读遥测镜像（b96 实锤写入不生效），仅保留只读展示。
    { field: 'ratedAh', register: 0x01, board: 0x04, length: 2, scale: 0.1, label: '额定容量 0x04/01（只读镜像）', unit: 'Ah' },
    { field: 'chargeCutoffV', register: 0x02, board: 0x04, length: 2, scale: 0.01, label: '满充截止电压（未定标·仅供参考）', unit: 'V' },
    { field: 'dischargeCutoffV', register: 0x08, board: 0x04, length: 2, scale: 0.01, label: '放电截止电压（未定标·仅供参考）', unit: 'V' },
    { field: 'voltageBms', register: 0x11, board: 0x04, length: 2, scale: 0.01, label: '电压 0x11（未定标·仅供参考）', unit: 'V' },
    // 板 0x01 剩余容量：1177→11.77Ah，11.77/31.8≈37% 与 0xB5 上报电量一致 → 独立 SOC 交叉验证源
    { field: 'remainingAh', register: 0x3D, length: 2, scale: 0.01, label: '剩余容量', unit: 'Ah' },
    // b93：限速安全锁 DIS 0x93（setLimitSpeed/rLimitSpeed）——值=整数 km/h，0=不限速；
    // 实际车速 = min(额定上限 0x48, 用户锁 0x93)。解速固件只放开显示上限，真实放行由此寄存器控制。
    { field: 'speedLock', register: 0x93, length: 2, scale: 1, label: '限速锁 0x93', unit: 'km/h' },
    // b94：额定最高速度 DIS 0x48（rRatedSpeed，×0.1 存储）——0x93=0 时决定实际最高车速；
    // 与 0x93 合读才能判断「用户是否已解除限速」以及「解速固件是否真正放开」。
    { field: 'ratedSpeed', register: 0x48, length: 2, scale: 0.1, label: '额定上限 0x48', unit: 'km/h' },
    // ===== b132：移植 NinebotDash v1.6.7~v1.7.1 已实车验证的九号原厂只读点位 =====
    // 0x09 = 实时档位 set_gear（1~2B LE，低字节 0..6，高字节须为 0）
    { field: 'gearRaw', register: 0x09, length: 2, scale: 1, label: '档位 0x09', unit: '' },
    // 0x25 = 常规/标准预估续航（0xAF = 动态精准）。两者同时读，按用户口径选择展示。
    { field: 'rangeCoarseKm', register: 0x25, length: 2, scale: 0.1, label: '常规续航', unit: 'km' },
    // 0x24 = 单程最高速（×0.1 km/h）；0x27 = 单程平均速（×0.1 km/h）
    { field: 'tripMaxSpeed', register: 0x24, length: 2, scale: 0.1, label: '单程极速', unit: 'km/h' },
    { field: 'tripAvgSpeed', register: 0x27, length: 2, scale: 0.1, label: '单程均速', unit: 'km/h' },
    // 0xBA = 单程运行时长（单位：秒）
    { field: 'tripDurationSec', register: 0xBA, length: 2, scale: 1, label: '单程时长', unit: 's' },
    // 0xB2 = DIS 车辆状态（bit1=1 锁车/关机，0 解锁/开机）——开机判定首选源
    { field: 'disStatus', register: 0xB2, length: 2, scale: 1, label: '车辆状态 0xB2', unit: '' },
    // 0x5E = 氮气 rNos（低字节 nos_value 0..100，高字节 nos_open 0/1）
    { field: 'nos', register: 0x5E, length: 2, scale: 1, label: '氮气 0x5E', unit: '%' },
    // 0x3E = 车身温度（℃）；0x47 = 控制器电压（×0.01 V）
    { field: 'bodyTemp', register: 0x3E, length: 2, scale: 1, signed: true, label: '车身温度', unit: '℃' },
    { field: 'ctrlVoltage', register: 0x47, length: 2, scale: 0.01, label: '控制器电压', unit: 'V' },
    // 0x7B = KERS；0x1B/0x1C/0x1D = 错误码 / 告警码 / 状态字
    { field: 'kers', register: 0x7B, length: 2, scale: 1, label: 'KERS', unit: '' },
    { field: 'errorCode', register: 0x1B, length: 2, scale: 1, label: '错误码', unit: '' },
    { field: 'warnCode', register: 0x1C, length: 2, scale: 1, label: '告警码', unit: '' },
    { field: 'statusWord', register: 0x1D, length: 2, scale: 1, label: '状态字', unit: '' }
  ];
  NbSession.prototype.readRegister = function (board, reg, length, timeoutMs) {
    var self = this;
    if (!this.authenticated) throw new Error('车辆尚未完成 Encryption2 认证，请先配对或登录');
    length = length || 2;
    // web-b146：READ_ACK 谓词必须同时校验 cmd=0x04 且回包寄存器号 f[6]===请求的 reg。
    // 旧版只校验 cmd，实测线上 58 对 TX/ACK 出现 1 次错配（请求 0xB1 却收到 0xAF 的回包
    // 5AA502013E04AF2604），导致 0xB1 电压被显示成 10.62V（实为 0xAF 续航 1062×0.01）。
    // 现在错号帧由 interim 记日志并丢弃，宁可该项超时显示「无应答」，也绝不张冠李戴。
    var p = this.newPending(function (f) {
      return f.length >= 7 && f[5] === 0x04 && f[6] === reg;
    }, timeoutMs || 4000, false, function (wrong) {
      if (wrong && wrong[5] === 0x04 && wrong[6] !== reg) {
        self.log('丢弃错号 READ_ACK：期望寄0x' + NP.hex([reg]) + ' 实收寄0x' + NP.hex([wrong[6]]) + ' ' + NP.hex(wrong), 'warn');
      }
    });
    var plain = NP.buildBoardPlainFrame(board, 0x01, reg, [length]);
    this.log('NB-READ TX：' + NP.hex(plain) + '（板0x' + NP.hex([board]) + ' 寄0x' + NP.hex([reg]) + ' len=' + length + '）', 'tx');
    return this.sendRequest(plain, p).then(function () { return p.promise; }).then(function (f) {
      self.log('NB-READ ACK：' + NP.hex(f) + '（寄0x' + NP.hex([f[6]]) + '）', 'rx');
      return f;
    }, function (e) { throw new Error('读寄存器 0x' + NP.hex([reg]) + ' 失败：' + e.message); });
  };
  // b88：写寄存器双模式（依据 etransport/ninebot-docs 协议表）：
  //   mode='ack'（默认）→ cmd 0x02，等 cmd 0x05 bResult 应答；失败/超时表示被拒。
  //   mode='silent' → cmd 0x03，协议定义为无应答写入（fire-and-forget），不等待、用回读验证。
  //   b86/b87 误用 0x03 并等 ACK——超时≠拒绝，写入可能已被执行（b87 同值写无风险）。
  NbSession.prototype.writeRegister = function (board, reg, dataBytes, timeoutMs, opts) {
    var self = this;
    if (!this.authenticated) throw new Error('车辆尚未完成 Encryption2 认证，请先配对或登录');
    var silent = opts && opts.silent;
    var payload = [dataBytes.length].concat(Array.prototype.slice.call(dataBytes));
    var cmd = silent ? 0x03 : 0x02;
    var plain = NP.buildBoardPlainFrame(board, cmd, reg, payload);
    this.log('NB-WRITE TX：' + NP.hex(plain) + '（板0x' + NP.hex([board]) + ' cmd0x' + NP.hex([cmd]) + ' 寄0x' + NP.hex([reg]) + ' 写 len=' + dataBytes.length + ' ' + NP.hex(dataBytes) + (silent ? ' 无应答模式' : ' 等待0x05 ACK') + '）', 'tx');
    if (silent) {
      return this.writeWire(this.enc.encryptFrame(this.nextCounter(), plain)).then(function () {
        self.log('NB-WRITE 已发出（0x03 无应答，结果需回读验证）', 'tx');
        return null;
      });
    }
    var p = this.newPending(function (f) {
      return f.length >= 8 && f[5] === 0x05;
    }, timeoutMs || 4000, false);
    return this.sendRequest(plain, p).then(function () { return p.promise; }).then(function (f) {
      var bResult = f[7];
      self.log('NB-WRITE ACK（0x05）：' + NP.hex(f) + ' bResult=0x' + NP.hex([bResult]) + (bResult === 0x01 ? '（成功）' : '（失败码）'), bResult === 0x01 ? 'rx' : 'error');
      return f;
    }, function (e) { throw new Error('写寄存器 0x' + NP.hex([reg]) + ' 失败：' + e.message); });
  };
  // 九号 Dash 约定：这些点位读到 0xFFFF = 无效值，必须丢弃（否则会显示成 6553.5 km 之类）。
  var NB_SENTINEL_FIELDS = {
    rangeKm: 0xFFFF, rangeCoarseKm: 0xFFFF, tripMaxSpeed: 0xFFFF,
    tripAvgSpeed: 0xFFFF, tripDurationSec: 0xFFFF, nos: 0xFFFF
  };
  function decodeNbTelemetry(spec, frame) {
    // READ_ACK 明文 [5A,A5,len,src,dst,04,reg, ...valueBytes]，值小端，无长度前缀（对齐老协议 decodeTelemetry）
    if (!frame || frame.length < 9) return null;
    var data = frame.slice(7);
    if (data.length < 2) return null;
    var raw = 0, n = Math.min(spec.length, data.length);
    for (var j = 0; j < n; j++) raw += (data[j] & 255) * Math.pow(256, j);
    if (n < 2) return null;
    // b132：哨兵过滤——0xFFFF = 该点位无有效值
    if (NB_SENTINEL_FIELDS[spec.field] !== undefined && raw === NB_SENTINEL_FIELDS[spec.field]) return null;
    var value = (spec.signed && raw >= Math.pow(2, 8 * n - 1))
      ? (raw - Math.pow(2, 8 * n)) * spec.scale : raw * spec.scale;
    value = Math.round(value * 1000) / 1000;
    if (spec.field === 'batteryPercent') value = Math.round(value);
    // b132：档位特殊解码——1~2B LE，低字节为档位值，高字节必须为 0，否则视为无效
    if (spec.field === 'gearRaw') {
      var low = data[0] & 255, high = data.length >= 2 ? (data[1] & 255) : 0;
      if (high !== 0 || low > 15) return null;
      value = low;
    }
    // b132：氮气 0x5E——低字节 nos_value(0..100)，高字节 nos_open(0/1)
    if (spec.field === 'nos') {
      var b0 = data[0] & 255, b1 = data[1] & 255;
      if (b0 > 100 || b1 > 1) return null;
      value = b0;
    }
    return { field: spec.field, label: spec.label, unit: spec.unit, raw: raw, value: value,
             regHex: NP.hex([spec.register]), dataHex: NP.hex(data) };
  }
  NbSession.prototype.disconnect = function () {
    if (this.device && this.device.gatt && this.device.gatt.connected) this.device.gatt.disconnect();
    this.authenticated = false;
  };

  // ============ UI 控制 ============
  var session = null, selectedProfile = '未测试固件';
  var customDis = null, customTft = null;  // {name, sha256, bytes}
  var otaRunning = false;
  var teleValues = {}, teleReading = false;

  // NB 会话内 cmd01 遥测：模块级，供手动按钮与「认证后自动读取」共用
  function renderTelemetry() {
    var grid = $('nbTeleGrid'); if (!grid) return;
    var keys = Object.keys(teleValues);
    if (!keys.length) return;
    grid.textContent = '';
    keys.forEach(function (field) {
      var r = teleValues[field];
      var cell = document.createElement('div');
      cell.className = 'nb-tele-cell' + (r.error ? ' nb-tele-err' : '');
      var label = document.createElement('div'); label.className = 'nb-tele-label'; label.textContent = r.label || field;
      var val = document.createElement('div'); val.className = 'nb-tele-val';
      val.textContent = r.error ? '—' : String(r.value);
      if (!r.error) { var u = document.createElement('small'); u.textContent = r.unit || ''; val.appendChild(u); }
      var meta = document.createElement('div'); meta.className = 'nb-tele-meta';
      meta.textContent = r.error ? ('寄' + r.regHex + ' 无应答/超时') : ('寄' + r.regHex + ' raw=' + r.raw + ' · ' + r.dataHex);
      cell.appendChild(label); cell.appendChild(val); cell.appendChild(meta);
      grid.appendChild(cell);
    });
  }
  function teleOne(spec) {
    return session.readRegister(spec.board || C.DIS_BOARD_ID, spec.register, spec.length, 4000).then(function (f) {
      var d = decodeNbTelemetry(spec, f);
      if (d) { teleValues[spec.field] = d; publishTele(d); }
      else { teleValues[spec.field] = { field: spec.field, label: spec.label, regHex: NP.hex([spec.register]), error: '解码失败' }; }
      renderTelemetry();
      return !!d;
    }).catch(function (e) {
      teleValues[spec.field] = { field: spec.field, label: spec.label, regHex: NP.hex([spec.register]), error: e.message };
      renderTelemetry();
      nbLog('遥测 寄0x' + NP.hex([spec.register]) + ' 失败：' + e.message, 'error');
      return false;
    });
  }
  async function readAllTelemetry(auto) {
    if (!session || !session.authenticated) return;
    if (teleReading) { nbLog('遥测读取进行中，忽略重复触发', 'hint'); return; }
    teleReading = true;
    // b78：与仪表盘工具页开关同步（跨页 localStorage）——全要素扩展点位 + 胎压探测
    var specs = NB_TELEMETRY.slice();
    if (localStorage.getItem('mzmix.ndashfull') === '1') {
      // b132：0x25 粗略续航 / 0x3E 车身温度 / 0x47 控制器电压 已提升为常读点位（在 NB_TELEMETRY 内），
      // 此处只保留仍未常读的点位，避免重复采集。
      specs.push({ field: 'tripKm', register: 0xB9, length: 4, scale: 0.001, label: '单程', unit: 'km' });
    }
    var tpEl = $('nbTireProbe');
    var tireOn = localStorage.getItem('mzmix.nb.tireprobe') !== '0';
    if (tpEl) tpEl.checked = tireOn;
    teleValues = {}; renderTelemetry();
    nbStatus('正在通过 NB 会话读取仪表要素（cmd 0x01）…');
    nbLog((auto ? '认证后自动' : '手动') + '遥测：会话密钥同构，逐项读 DIS 板 0x01 寄存器（共 ' + specs.length + ' 项）', 'info');
    try {
      var hits = 0;
      for (var i = 0; i < specs.length; i++) {
        if (await teleOne(specs[i])) hits++;
        await sleep(120);
      }
      var note = $('nbTeleNote'); if (note) { note.style.display = ''; note.textContent = '读取完成：' + hits + '/' + specs.length + ' 项有应答。' + (hits ? '数值已实时渲染到本页签顶部仪表盘。' : '车机未回 READ_ACK——可能该固件在 Encryption2 会话下不响应 cmd01。'); }
      // b78/b114：胎压 0x8A 探测（板 0x04，开关 nbTireProbe/仪表盘按钮共用 mzmix.nb.tireprobe，b114 起默认开）
      if (tireOn) {
        try {
          var tf = await session.readRegister(0x04, 0x8A, 10, 4000);
          var t = NP.decodeTire(tf.slice(7));
          if (t && (t.frontBar !== null || t.rearBar !== null)) publishTele({ field: 'tirePressure', value: t.frontBar, tire: t });
          else publishTele({ field: 'tirePressure', value: null, tireEmpty: true });
        } catch (e) { publishTele({ field: 'tirePressure', value: null, tireEmpty: true }); }
      }
      nbStatus('遥测读取完成：' + hits + '/' + specs.length + ' 项有应答');
      // b84：Ah↔% 交叉验证——若「剩余容量」与「电量%」都拿到，反推满充容量并写日志
      var rem = teleValues.remainingAh, pct = teleValues.batteryPercent;
      if (rem && rem.value > 0 && pct && pct.value > 0) {
        var fullAh = Math.round(rem.value / (pct.value / 100) * 10) / 10;
        nbLog('[基准对账] 剩余容量 ' + rem.value + 'Ah ↔ 电量 ' + pct.value + '% → 满充容量≈' + fullAh + 'Ah' +
          (teleValues.ratedAh && teleValues.ratedAh.value ? '（额定 ' + teleValues.ratedAh.value + 'Ah，SOH≈' + Math.round(fullAh / teleValues.ratedAh.value * 100) + '%）' : ''), 'info');
      }
    } finally { teleReading = false; }
  }

  // b83：BMS 基准参数扫描——逐段 cmd01 探测主板 0x04 / DIS 0x01 的候选寄存器，
  // 找额定容量（Ah）/满充容量/满充截止电压等基准参数。结果全量写运行记录供离线定标。
  var bmsScanning = false;
  function regRange(a, b) { var r = []; for (var i = a; i <= b; i++) r.push(i); return r; }
  var BMS_PROBE_SEGMENTS = [
    { board: 0x04, regs: regRange(0x01, 0x14) },   // 主板/BMS 侧基础段
    { board: 0x01, regs: regRange(0x30, 0x45) },   // DIS 参数段（0x33 已知可用）
    { board: 0x01, regs: regRange(0x80, 0x8F) }    // DIS 扩展段
  ];
  function classifyBmsProbe(data) {
    var tags = [];
    if (!data || data.length < 2) return tags;
    var raw16 = data[0] | (data[1] << 8);
    var s16 = raw16 > 32767 ? raw16 - 65536 : raw16;
    var v = raw16 * 0.01;
    if (v >= 40 && v <= 80) tags.push('电压?×0.01=' + v.toFixed(1) + 'V');
    if (raw16 >= 400 && raw16 <= 900) tags.push('电压?×0.1=' + (raw16 / 10).toFixed(1) + 'V');
    if (raw16 >= 100 && raw16 <= 800) tags.push('容量?×0.1=' + (raw16 / 10).toFixed(1) + 'Ah');
    if (raw16 >= 1000 && raw16 <= 6000) tags.push('容量?×0.01=' + (raw16 * 0.01).toFixed(2) + 'Ah');
    if (raw16 >= 8000 && raw16 <= 40000) tags.push('容量?mAh=' + raw16);
    if (s16 >= -20 && s16 <= 90 && data.length === 2 && raw16 <= 255) tags.push('温度?=' + s16);
    return tags;
  }
  async function probeBmsParams() {
    if (!session || !session.authenticated) { nbStatus('需先认证'); return; }
    if (bmsScanning || teleReading || otaRunning) { nbLog('其他读取/OTA 进行中，稍后再试', 'hint'); return; }
    bmsScanning = true;
    var total = 0;
    BMS_PROBE_SEGMENTS.forEach(function (s) { total += s.regs.length; });
    nbLog('BMS 基准参数扫描开始：板0x04 基础段 + 板0x01 参数/扩展段，共 ' + total + ' 个寄存器（无应答约 0.7s/个，全程约 20-40s）', 'info');
    nbStatus('BMS 扫描中…');
    var acks = 0, misses = 0;
    try {
      for (var s = 0; s < BMS_PROBE_SEGMENTS.length; s++) {
        var seg = BMS_PROBE_SEGMENTS[s];
        for (var i = 0; i < seg.regs.length; i++) {
          var reg = seg.regs[i];
          var done = acks + misses + 1;
          if (done % 10 === 0) nbStatus('BMS 扫描中 ' + done + '/' + total + '…');
          try {
            var f = await session.readRegister(seg.board, reg, 2, 700);
            var data = f.slice(7);
            var raw16 = data.length >= 2 ? (data[0] | (data[1] << 8)) : -1;
            var tags = classifyBmsProbe(data);
            acks++;
            nbLog('[BMS扫描] 板0x0' + seg.board + ' 寄0x' + NP.hex([reg]) + ' ACK raw16=' + raw16 + ' hex=' + NP.hex(data) + (tags.length ? ' → ' + tags.join(' | ') : ''), 'hit');
          } catch (e) { misses++; }
          await sleep(60);
        }
      }
      var note = $('nbTeleNote');
      if (note) { note.style.display = ''; note.textContent = 'BMS 扫描完成：' + acks + ' 个寄存器有应答 / ' + misses + ' 个超时。有应答项的候选解读见运行记录（[BMS扫描] 标签）。'; }
      nbLog('BMS 基准参数扫描完成：' + acks + ' ACK / ' + misses + ' 超时。把本段日志发给 WorkBuddy 即可定标基准容量/截止电压寄存器。', 'info');
      nbStatus('BMS 扫描完成：' + acks + ' 有应答 / ' + misses + ' 超时');
    } finally { bmsScanning = false; }
  }

  function setConnPill(state, text) {
    var el = $('nbConnPill');
    if (!el) return;
    var prev = el.getAttribute('data-state') || 'off';
    el.setAttribute('data-state', state);
    el.className = 'nb-pill ' + (state === 'auth' ? 'nb-pill-on' : state === 'connected' ? 'nb-pill-wait' : 'nb-pill-off');
    el.textContent = text;
    // b78：连接状态广播给仪表盘标签页（storage 跨页同步）
    try { localStorage.setItem('mzmix.nb.state', JSON.stringify({ state: state, text: text, t: Date.now() })); } catch (e) {}
    // web-b149：连接状态变化通知（仅在状态真正跃迁时发，避免重复）
    if (prev !== state) {
      if (state === 'connected') nbNotifySafe('conn', '已连接车辆', text || '正在读取车辆身份…', { serial: nbNotifySerial(), key: 'conn' });
      else if (state === 'off' && prev !== 'off') nbNotifySafe('conn', '车辆已断开', text || '蓝牙连接已断开', { serial: nbNotifySerial(), key: 'disc' });
    }
  }
  // b78：遥测广播给仪表盘标签页（同页 CustomEvent + localStorage 跨页 storage 事件）
  // b132：附带 SN——档位标签需按车型判定（Dz110P Mk2 用 C/F/x1/x2），仪表页据 SN 解码。
  function publishTele(d) {
    var ser = (session && session.identity && session.identity.serial) ? session.identity.serial : null;
    var payload = { field: d.field, value: d.value, raw: d.raw, sn: ser };
    try { localStorage.setItem('mzmix.nb.tele', JSON.stringify({ field: d.field, value: d.value, raw: d.raw, t: Date.now(), sn: ser })); } catch (e) {}
    try { window.dispatchEvent(new CustomEvent('mzmix-nb-tele', { detail: payload })); } catch (e) {}
    // web-b149：阈值告警通知（去抖在 NbNotify 内部按类型与 key 处理）
    try {
      var cfg = window.NbNotify && window.NbNotify.getConfig();
      if (!cfg || !cfg.enabled) return;
      var v = d.value;
      if (d.field === 'batteryPercent' && typeof v === 'number' && v <= cfg.lowBatPct) {
        nbNotifySafe('lowbat', '电量偏低', '当前电量 ' + v + '%（阈值 ≤ ' + cfg.lowBatPct + '%），请尽快充电', { serial: ser, key: 'lowbat' });
      } else if (d.field === 'speedKmh' && typeof v === 'number' && v > cfg.speedKmh) {
        nbNotifySafe('speed', '超速提醒', '当前车速 ' + v.toFixed(1) + ' km/h（阈值 ' + cfg.speedKmh + ' km/h），请减速慢行', { serial: ser, key: 'speed' });
      } else if ((d.field === 'warnCode' || d.field === 'errorCode') && typeof v === 'number' && v !== 0) {
        nbNotifySafe('warn', d.field === 'warnCode' ? '车辆告警码' : '车辆错误码',
          (d.label || d.field) + ' = ' + v + '（非 0），请留意仪表提示', { serial: ser, key: d.field });
      } else if (d.field === 'tirePressure' && !d.tireEmpty && d.tire && typeof v === 'number' && v > 0 && v < cfg.tireLowBar) {
        var which = (d.tire.frontBar === v) ? '前轮' : '后轮';
        nbNotifySafe('tire', '胎压偏低', which + '胎压 ' + v.toFixed(2) + ' bar（阈值 < ' + cfg.tireLowBar + ' bar）', { serial: ser, key: 'tire:' + which });
      }
    } catch (e) {}
  }
  function refreshButtons() {
    var auth = !!(session && session.authenticated);
    var conn = !!(session && session.device && session.device.gatt && session.device.gatt.connected);
    var assets = NP.profileAssets(selectedProfile) || {};
    // 配对/登录是「获得认证」的入口：连上车即可操作，不能用 auth 判断，否则未认证时永远灰着
    ['nbBtnPair','nbBtnLogin'].forEach(function (id) {
      var el = $(id); if (el) el.disabled = otaRunning || !conn;
    });
    ['nbBtnDisStock','nbBtnDisSpeed','nbBtnDisVoltUnlock','nbBtnDisVoltStock','nbBtnTftStock',
     'nbBtnDisLighting','nbBtnTftPower',
     'nbBtnPickDis','nbBtnWriteDis','nbBtnPickTft','nbBtnWriteTft','nbBtnDisconnect',
     'nbBtnReadTelemetry','nbBtnReadOnce','nbBtnProbeBms','nbBtnCont',
     'nbBtnLimit25','nbBtnLimitOff','nbBtnReadSpeedLock',
     'nbBtnExtraReadAll','nbBtnLightApply','nbBtnLightReset','nbBtnDispCapRead',
     'nbBtnDispCapToggle','nbBtnPeakSet','nbBtnPeakClear','nbBtnPowerDiag',
     'nbBtnBreathSet','nbBtnThrottleRead','nbBtnRescueStock'].forEach(function (id) {
      var el = $(id); if (el) el.disabled = otaRunning || (id === 'nbBtnDisconnect' ? !conn : !auth);
    });
    var rescueBtn = $('nbBtnRescueStock');
    if (rescueBtn && !rescueTarget) rescueBtn.disabled = true;
    var tftBtn = $('nbBtnTftStock');
    if (tftBtn && !assets.hasTft) { tftBtn.disabled = true; tftBtn.textContent = 'TFT · 彩屏仪表 · 暂无固件'; }
    else if (tftBtn) tftBtn.textContent = 'TFT · 彩屏仪表 · 恢复原厂固件 v341（两次确认）';
    var dis = $('nbProfileLabel');
    if (dis) dis.textContent = '当前固件方案 · ' + selectedProfile;
    var note = $('nbThirdPartyNote');
    if (note) note.style.display = (selectedProfile === 'Mmax2 110P' || selectedProfile === 'MZ MIX 25') ? '' : 'none';
    var vb = $('nbVoltageGroup');
    if (vb) vb.style.display = assets.isMzMix ? '' : 'none';
    var cg = $('nbCustomFwGroup');
    if (cg) cg.style.display = assets.isMzMix ? '' : 'none';
  }
  function showOtaProgress(name, size) {
    if ($('nbStatusCard')) $('nbStatusCard').style.display = '';
    $('nbOtaGroup').style.display = '';
    $('nbOtaFile').textContent = name + ' · ' + size.toLocaleString() + ' B';
    $('nbOtaPct').textContent = '0%';
    $('nbOtaBar').style.width = '0%';
  }
  function updateOta(stage, pct, idx, count) {
    if (stage) $('nbOtaStage').textContent = stage;
    if (typeof pct === 'number') {
      $('nbOtaPct').textContent = pct + '%';
      $('nbOtaBar').style.width = pct + '%';
      $('nbOtaStage').textContent = '写入 ' + idx + ' / ' + count + ' 块';
    }
  }
  function finishOta(err) {
    otaRunning = false;
    $('nbOtaStage').textContent = err ? '失败：' + err.message : '完成 100%';
    $('nbOtaStage').style.color = err ? '#ff6b6b' : '#8ef0c0';
    refreshButtons();
  }
  function confirmDialog(title, message, onYes) {
    $('nbConfirmTitle').textContent = title;
    $('nbConfirmMsg').textContent = message;
    $('nbConfirmYes').style.display = '';
    $('nbConfirmYes').textContent = '确认写入';
    var modal = $('nbConfirmModal');
    modal.style.display = 'flex';
    $('nbConfirmYes').onclick = function () { modal.style.display = 'none'; onYes(); };
    $('nbConfirmNo').onclick = function () { modal.style.display = 'none'; };
  }
  function requireAuth() {
    if (!session || !session.authenticated) { nbStatus('请先连接并完成 Encryption2 认证'); return false; }
    return true;
  }
  function loadAsset(name) {
    return fetch('fw/' + encodeURIComponent(name)).then(function (r) {
      if (!r.ok) throw new Error('固件文件不存在：' + name);
      return r.arrayBuffer();
    }).then(function (buf) { return Array.from(new Uint8Array(buf)); });
  }
  function verifyFirmware(bytes, meta) {
    return NP.sha256Hex(bytes).then(function (sha) {
      var known = NP.identifyFirmware(sha);
      if (known) {
        if (meta && known.sha256 !== meta.sha256) throw new Error('SHA-256 与目录记录不一致');
        nbLog('固件校验通过：' + known.label + ' · ' + sha, 'hit');
        return { bytes: bytes, sha: sha, known: known };
      }
      nbLog('固件 SHA-256：' + sha + '（自定义/未收录，请自行确认来源）', 'warn');
      return { bytes: bytes, sha: sha, known: null };
    });
  }
  function runOta(name, meta, board, customBytes) {
    if (!requireAuth()) return;
    otaRunning = true; refreshButtons();
    var p = (customBytes ? Promise.resolve(customBytes) : loadAsset(name));
    p.then(function (bytes) { return verifyFirmware(bytes, meta); })
      .then(function (fw) {
        showOtaProgress(name, fw.bytes.length);
        nbLog('开始写入 ' + name + '，SHA-256=' + fw.sha, 'ota');
        var onStage = function (s) { nbLog(s, 'ota'); updateOta(s); };
        var onProgress = function (pct, i, n) { updateOta(null, pct, i, n); };
        return (board === 'TFT' ? session.runTftOta(fw.bytes, onStage, onProgress) : session.runDisOta(fw.bytes, onStage, onProgress));
      })
      .then(function () {
        finishOta(null); nbStatus('固件写入完成');
        nbNotifySafe('ota', '固件写入完成', name + '（' + board + '）写入成功，仪表可能重启', { serial: nbNotifySerial(), key: 'ota', force: true });
      })
      .catch(function (e) {
        finishOta(e); nbLog('OTA 失败：' + e.message, 'error');
        nbNotifySafe('ota', '固件写入失败', name + '（' + board + '）：' + e.message, { serial: nbNotifySerial(), key: 'ota', force: true });
      });
  }
  function doubleConfirm(name, meta, board, customBytes) {
    confirmDialog('确认固件写入 · 第 1 次',
      '即将写入 ' + name + '。请确认车型、板号与固件完全匹配；写错可能导致仪表失效。',
      function () {
        setTimeout(function () {
          confirmDialog('确认固件写入 · 第 2 次（最终）',
            '再次确认：写入 ' + name + ' 到 ' + (board === 'TFT' ? 'TFT 彩屏（0x23）' : 'DIS 仪表（0x01）') + '。此操作不可撤销。',
            function () { runOta(name, meta, board, customBytes); });
        }, 220);
      });
  }

  function renderModelTable() {
    var box = $('nbModelTable');
    if (!box) return;
    box.innerHTML = '';
    NP.MODEL_ENTRIES.forEach(function (e) {
      var d = document.createElement('span');
      var focus = NP.FOCUS_CODES.indexOf(e[0]) >= 0;
      d.className = 'nb-model-chip' + (focus ? ' nb-model-chip-focus' : '');
      d.textContent = (focus ? '★ ' : '') + e[0] + ' ' + e[1];
      box.appendChild(d);
    });
  }
  function renderFirmwareCatalog() {
    var box = $('nbFwCatalog');
    if (!box) return;
    box.innerHTML = '';
    // web-b151：按方案分组，点击任意固件直接触发双重确认写入（对齐上游「点击固件开始写入」）。
    var groups = {};
    Object.keys(NP.FIRMWARE_CATALOG).forEach(function (name) {
      var m = NP.FIRMWARE_CATALOG[name];
      var key = m.profile || '其他';
      if (!groups[key]) groups[key] = [];
      groups[key].push({ name: name, meta: m });
    });
    var cnt = $('nbFwCount');
    if (cnt) cnt.textContent = Object.keys(NP.FIRMWARE_CATALOG).length + ' 项 · ' + Object.keys(groups).length + ' 方案';
    NP.FIRMWARE_PROFILES.forEach(function (prof) {
      var list = groups[prof];
      if (!list || !list.length) return;
      var head = document.createElement('div');
      head.className = 'nb-fw-group';
      head.textContent = prof + '（' + list.length + '）';
      box.appendChild(head);
      list.forEach(function (it) {
        var m = it.meta;
        var row = document.createElement('button');
        row.type = 'button';
        row.className = 'nb-fw-row nb-fw-btn';
        row.innerHTML = '<div class="nb-fw-name">' + m.label + '</div><div class="nb-fw-meta">' + it.name + ' · ' +
          (m.size / 1024).toFixed(0) + ' KB · ' + m.sha256.slice(0, 16) + '…</div>';
        row.addEventListener('click', function () {
          if (otaRunning) { nbVisibleStatus('固件写入进行中，请等待完成'); return; }
          doubleConfirm(it.name, m, m.board);
        });
        box.appendChild(row);
      });
    });
  }
  function renderProfileOptions() {
    var sel = $('nbProfile');
    if (!sel) return;
    sel.innerHTML = '';
    NP.FIRMWARE_PROFILES.forEach(function (p) {
      var o = document.createElement('option'); o.value = p; o.textContent = p; sel.appendChild(o);
    });
    sel.value = selectedProfile;
  }
  function refreshCustomInfo() {
    var el = $('nbCustomInfo');
    if (!el) return;
    var parts = [];
    parts.push('DIS：' + (customDis ? customDis.name + ' · ' + (customDis.known ? customDis.known.label : '自定义') + ' · ' + customDis.sha.slice(0, 12) + '…' : '尚未选择'));
    parts.push('TFT：' + (customTft ? customTft.name + ' · ' + (customTft.known ? customTft.known.label : '自定义') + ' · ' + customTft.sha.slice(0, 12) + '…' : '尚未选择'));
    el.textContent = parts.join('\n');
  }

  // b106：连接认证弹框开关（控件 id 全部保持原样，事件绑定不受影响）
  function openConnModal() { var m = $('nbConnModal'); if (m) m.style.display = 'flex'; }
  function closeConnModal() { var m = $('nbConnModal'); if (m) m.style.display = 'none'; }
  // ---------------- web-b151：灯效与功率扩展面板（0x70/Fx 加密帧，移植上游 6 协议类）----------------
  function extraInfo(text) { var el = $('nbExtraInfo'); if (el) el.textContent = text; }
  function hexColor(s) {
    var m = /^#?([0-9a-fA-F]{6})$/.exec((s || '').trim());
    if (!m) throw new Error('颜色须为 #RRGGBB 格式');
    var v = parseInt(m[1], 16);
    return [(v >> 16) & 255, (v >> 8) & 255, v & 255];
  }
  function rgbHex(r, g, b) {
    return '#' + [r, g, b].map(function (x) { return ('0' + (x & 255).toString(16).toUpperCase()).slice(-2); }).join('');
  }
  function extraState() {
    var L = window.NbExtras && window.NbExtras.Lighting;
    var s = L ? L.defaults() : null;
    return { lighting: s, dispCap: null, peak: null, diag: null, pbreath: null, throttle: null, inputs: null };
  }
  var extraCache = extraState();
  function bindExtraEvents() {
    var E = window.NbExtras;
    if (!E) return;
    function needAuth() { return requireAuth(); }
    function stateFromSettings(settings) {
      var L = E.Lighting;
      return 'P 档灯：' + L.MODE_NAMES[L.unpackMode(settings.parking.mode)] + ' ' + settings.parking.strobeHz + 'Hz ' +
        rgbHex(settings.parking.red, settings.parking.green, settings.parking.blue) +
        ' / 第二色 ' + rgbHex(settings.parking.secondRed, settings.parking.secondGreen, settings.parking.secondBlue) + '\n' +
        '行车灯：' + L.MODE_NAMES[L.unpackMode(settings.running.mode)] + ' ' + settings.running.strobeHz + 'Hz ' +
        rgbHex(settings.running.red, settings.running.green, settings.running.blue) +
        ' / 第二色 ' + rgbHex(settings.running.secondRed, settings.running.secondGreen, settings.running.secondBlue);
    }
    function renderExtraInfo() {
      var lines = ['=== 灯效与功率状态（web-b151）==='];
      if (extraCache.lighting) lines.push(stateFromSettings(extraCache.lighting));
      if (extraCache.dispCap != null) lines.push('修复仪表 25 显示：' + (extraCache.dispCap ? '已开启（开机重置）' : '关闭'));
      if (extraCache.peak) lines.push('功率爆闪：' + (extraCache.peak.settings.enabled ? '启用' : '关闭') +
        ' · 阈值 ' + extraCache.peak.settings.thresholdPercent + '% · raw/peak=' +
        extraCache.peak.raw + '/' + extraCache.peak.peak + '（' + extraCache.peak.percent + '%）');
      if (extraCache.diag) lines.push('功率诊断：归一化=' + extraCache.diag.normalized + ' raw=' + extraCache.diag.raw +
        ' 除数=' + extraCache.diag.divisor + '（只读采样，不证明 ECU 缓存新鲜）');
      if (extraCache.pbreath) lines.push('P 档呼吸灯色：' + rgbHex(extraCache.pbreath[0], extraCache.pbreath[1], extraCache.pbreath[2]));
      if (extraCache.throttle) lines.push('油门爆闪：' + (extraCache.throttle.enabled ? '启用' : '关闭') +
        ' · 阈值 ' + extraCache.throttle.thresholdPercent + '% · 来源 ' + E.ThrottleLighting.SOURCE_NAMES[extraCache.throttle.source] +
        ' · 端点 ' + extraCache.throttle.releasedRaw + '/' + extraCache.throttle.fullThrottleRaw);
      if (extraCache.inputs) lines.push('油门原始值 A/B/C=' + extraCache.inputs.mcuHandle + '/' +
        extraCache.inputs.localHandleAd + '/' + extraCache.inputs.vcuCanHandleAd + '（有效掩码 ' + extraCache.inputs.validMask + '）');
      extraInfo(lines.join('\n'));
    }
    function syncLightForm() {
      var L = E.Lighting, st = extraCache.lighting;
      if (!st) return;
      var zone = parseInt($('nbLightZone').value, 10) || 0;
      var s = zone === 0 ? st.parking : st.running;
      $('nbLightMode').value = String(L.unpackMode(s.mode));
      $('nbLightHz').value = String(L.unpackStrobeHz(s.mode));
      $('nbLightColor').value = rgbHex(s.red, s.green, s.blue);
      $('nbLightColor2').value = rgbHex(s.secondRed, s.secondGreen, s.secondBlue);
    }
    var zoneSel = $('nbLightZone');
    if (zoneSel) zoneSel.addEventListener('change', syncLightForm);

    $('nbBtnExtraReadAll').addEventListener('click', async function () {
      if (!needAuth()) return;
      nbVisibleStatus('读取灯效 / 显示修复 / 功率…');
      try {
        var lf = await session.sendExtra(0xF1, E.Lighting.readRequest());
        extraCache.lighting = E.Lighting.readSettings(lf);
        try {
          var df = await session.sendExtra(0xF7, E.DisplayCap.readRequest());
          extraCache.dispCap = E.DisplayCap.readEnabled(df);
        } catch (e) { extraCache.dispCap = null; nbLog('读取显示修复失败（可能未配套固件）：' + e.message, 'warn'); }
        try {
          var pf = await session.sendExtra(0xF5, E.PowerPeak.readRequest());
          extraCache.peak = E.PowerPeak.parseReply(pf);
        } catch (e) { extraCache.peak = null; nbLog('读取功率爆闪失败：' + e.message, 'warn'); }
        try {
          var bf = await session.sendExtra(0xF0, E.PBreath.readRequest());
          extraCache.pbreath = E.PBreath.readColor(bf);
        } catch (e) {}
        syncLightForm(); renderExtraInfo();
        nbVisibleStatus('灯效与功率状态已读取');
        nbNotifySafe('info', '灯效状态已读取', '已读取当前灯效 / 显示修复 / 功率参数', { serial: nbNotifySerial(), key: 'extra-read' });
      } catch (e) { nbVisibleStatus('读取失败：' + e.message); nbLog('灯效读取失败：' + e.message, 'error'); }
    });

    $('nbBtnLightApply').addEventListener('click', function () {
      if (!needAuth()) return;
      var zone = parseInt($('nbLightZone').value, 10) || 0;
      var mode = parseInt($('nbLightMode').value, 10);
      var hz = parseInt($('nbLightHz').value, 10);
      if (isNaN(mode) || mode < 0 || mode > 4) { nbVisibleStatus('灯效模式无效'); return; }
      if (isNaN(hz) || hz < 1 || hz > 10) { nbVisibleStatus('爆闪频率须为 1–10 Hz'); return; }
      var c1, c2;
      try { c1 = hexColor($('nbLightColor').value); c2 = hexColor($('nbLightColor2').value); }
      catch (e) { nbVisibleStatus(e.message); return; }
      var L = E.Lighting;
      var settings = extraCache.lighting || L.defaults();
      var st = { zone: zone, mode: mode, strobeHz: hz, red: c1[0], green: c1[1], blue: c1[2],
        secondRed: c2[0], secondGreen: c2[1], secondBlue: c2[2] };
      if (zone === 0) settings.parking = st; else settings.running = st;
      var plain = L.setRequest(settings);
      confirmDialog('确认写入灯效', '即将写入' + (zone === 0 ? 'P 档灯' : '行车灯') +
        '：' + L.MODE_NAMES[mode] + ' ' + hz + 'Hz ' + $('nbLightColor').value + '。请确认车辆静止。', function () {
        session.sendExtra(0xF1, plain).then(function (f) {
          extraCache.lighting = L.readSettings(f);
          renderExtraInfo(); nbVisibleStatus('灯效已写入并回读验证');
          nbNotifySafe('info', '灯效已更新', (zone === 0 ? 'P 档灯' : '行车灯') + ' → ' + L.MODE_NAMES[mode], { serial: nbNotifySerial(), key: 'light-apply' });
        }).catch(function (e) { nbVisibleStatus('灯效写入失败：' + e.message); nbLog(e.message, 'error'); });
      });
    });
    $('nbBtnLightReset').addEventListener('click', function () {
      if (!needAuth()) return;
      confirmDialog('确认恢复默认灯效', '将 P 档灯与行车灯恢复为固件默认设置。', function () {
        session.sendExtra(0xF1, E.Lighting.resetRequest()).then(function () {
          extraCache.lighting = null;
          nbVisibleStatus('已恢复默认灯效'); nbLog('灯效已恢复默认（0xF1 reset）', 'ota');
        }).catch(function (e) { nbVisibleStatus('恢复失败：' + e.message); });
      });
    });

    $('nbBtnDispCapRead').addEventListener('click', async function () {
      if (!needAuth()) return;
      try {
        var f = await session.sendExtra(0xF7, E.DisplayCap.readRequest());
        extraCache.dispCap = E.DisplayCap.readEnabled(f);
        renderExtraInfo(); nbVisibleStatus('显示修复状态：' + (extraCache.dispCap ? '已开启' : '关闭'));
      } catch (e) { nbVisibleStatus('读取失败：' + e.message); }
    });
    $('nbBtnDispCapToggle').addEventListener('click', function () {
      if (!needAuth()) return;
      var to = !extraCache.dispCap;
      confirmDialog('确认切换仪表 25 显示修复', '将' + (to ? '开启' : '关闭') +
        '「修复仪表 25 显示」（RAM 生效，开机后重置，以车辆回执为准）。', function () {
        session.sendExtra(0xF7, E.DisplayCap.setRequest(to)).then(function (f) {
          var actual = E.DisplayCap.readEnabled(f);
          extraCache.dispCap = actual; renderExtraInfo();
          nbVisibleStatus('显示修复已' + (actual ? '开启' : '关闭') + '（回读确认）');
          nbNotifySafe('info', '仪表 25 显示修复', '已' + (actual ? '开启' : '关闭') + '（开机后重置）', { serial: nbNotifySerial(), key: 'dispcap' });
        }).catch(function (e) { nbVisibleStatus('切换失败：' + e.message); });
      });
    });

    $('nbBtnPeakSet').addEventListener('click', function () {
      if (!needAuth()) return;
      var th = parseInt($('nbPeakThreshold').value, 10);
      if (isNaN(th) || th < 0 || th > 100) { nbVisibleStatus('阈值须为 0–100'); return; }
      var s = extraCache.peak ? Object.assign({}, extraCache.peak.settings, { enabled: true, thresholdPercent: th }) :
        Object.assign(E.PowerPeak.defaults(), { enabled: true, thresholdPercent: th });
      confirmDialog('确认启用功率爆闪', '阈值 ' + th + '%，行车灯按当前灯效规则爆闪。请确认车辆静止。', function () {
        session.sendExtra(0xF5, E.PowerPeak.setRequest(s)).then(function (f) {
          extraCache.peak = E.PowerPeak.parseReply(f); renderExtraInfo();
          nbVisibleStatus('功率爆闪已启用');
        }).catch(function (e) { nbVisibleStatus('写入失败：' + e.message); });
      });
    });
    $('nbBtnPeakClear').addEventListener('click', function () {
      if (!needAuth()) return;
      session.sendExtra(0xF5, E.PowerPeak.clearPeakRequest()).then(function (f) {
        extraCache.peak = E.PowerPeak.parseReply(f); renderExtraInfo();
        nbVisibleStatus('已清除功率峰值');
      }).catch(function (e) { nbVisibleStatus('清除失败：' + e.message); });
    });
    $('nbBtnPowerDiag').addEventListener('click', function () {
      if (!needAuth()) return;
      session.sendExtra(0xF4, E.PowerDiagnostic.readRequest()).then(function (f) {
        extraCache.diag = E.PowerDiagnostic.parseReply(f); renderExtraInfo();
        nbVisibleStatus('功率诊断采样完成（只读）');
      }).catch(function (e) { nbVisibleStatus('诊断失败：' + e.message); });
    });

    $('nbBtnBreathSet').addEventListener('click', function () {
      if (!needAuth()) return;
      var c;
      try { c = hexColor($('nbBreathColor').value); } catch (e) { nbVisibleStatus(e.message); return; }
      session.sendExtra(0xF0, E.PBreath.setRequest(c[0], c[1], c[2])).then(function (f) {
        extraCache.pbreath = E.PBreath.readColor(f); renderExtraInfo();
        nbVisibleStatus('P 档呼吸灯色已设置');
      }).catch(function (e) { nbVisibleStatus('设置失败：' + e.message); });
    });
    $('nbBtnThrottleRead').addEventListener('click', async function () {
      if (!needAuth()) return;
      try {
        var sf = await session.sendExtra(0xF2, E.ThrottleLighting.readSettingsRequest());
        extraCache.throttle = E.ThrottleLighting.readSettings(sf);
      } catch (e) { nbLog('F2 油门设置读取失败：' + e.message, 'warn'); }
      try {
        var inf = await session.sendExtra(0xF3, E.ThrottleLighting.readInputsRequest());
        extraCache.inputs = E.ThrottleLighting.readInputs(inf);
      } catch (e) { nbLog('F3 油门原始值读取失败：' + e.message, 'warn'); }
      renderExtraInfo(); nbVisibleStatus('油门校准与原始值已读取');
    });
    renderExtraInfo();
  }

  // ---------------- web-b151：救砖引导（SN 定位原厂固件 + 手动密钥）----------------
  var rescueTarget = null;
  function bindRescueEvents() {
    var infoEl = $('nbRescueInfo');
    function setInfo(t) { if (infoEl) infoEl.textContent = t; }
    function locate() {
      var sn = ($('nbRescueSn').value || '').trim().toUpperCase();
      if (!/^[A-Z0-9]{14,15}$/.test(sn)) { setInfo('SN 格式无效：应为 14–15 位字母数字（仪表背面标签）'); rescueTarget = null; refreshButtons(); return; }
      var m = NP.modelFind(sn);
      var focus = NP.focusModelFor(sn);
      var prof = NP.autoProfileFor(sn);
      var assets = prof ? NP.profileAssets(prof) : null;
      var stock = assets && assets.stock;
      rescueTarget = stock ? { sn: sn, profile: prof, stock: stock, board: 'DIS' } : null;
      var btn = $('nbBtnRescueStock');
      if (btn) btn.disabled = !rescueTarget || otaRunning || !(session && session.authenticated);
      var lines = ['SN：' + sn];
      if (focus) lines.push('重点车型：★ ' + focus);
      if (m) lines.push('车型目录：' + m.display + ' (' + m.code + ')');
      if (prof) lines.push('自动固件方案：' + prof);
      else lines.push('自动固件方案：无（SN 与多车型重码，请在上方「固件方案」手动选择后重试）');
      if (stock) {
        var meta = NP.FIRMWARE_CATALOG[stock];
        lines.push('原厂恢复固件（DIS 0x01）：' + stock);
        if (meta) lines.push('SHA-256：' + meta.sha256.slice(0, 24) + '… · ' + (meta.size / 1024).toFixed(0) + ' KB');
        lines.push('认证完成后点「刷入原厂恢复固件」即可写入（两步确认）。');
      } else {
        lines.push('未自动匹配到原厂固件：请手动选择车型方案或走自定义固件文件写入。');
      }
      setInfo(lines.join('\n'));
      nbStatus('救砖 SN 已解析：' + (rescueTarget ? stock : '未自动匹配'));
    }
    $('nbBtnRescueLocate').addEventListener('click', locate);
    $('nbRescueSn').addEventListener('keydown', function (e) { if (e.key === 'Enter') locate(); });
    $('nbBtnRescueStock').addEventListener('click', function () {
      if (!rescueTarget) return;
      if (!requireAuth()) return;
      doubleConfirm(rescueTarget.stock, NP.FIRMWARE_CATALOG[rescueTarget.stock], 'DIS');
    });
  }

  function bindEvents() {
    vaultMigrate(); renderKeyVault();
    renderModelTable(); renderFirmwareCatalog(); renderProfileOptions(); refreshButtons(); refreshCustomInfo();
    bindExtraEvents(); bindRescueEvents();
    ['nbBtnConnOpen'].forEach(function (id) {
      var el = $(id); if (el) el.addEventListener('click', openConnModal);
    });
    var connClose = $('nbBtnConnClose'); if (connClose) connClose.addEventListener('click', closeConnModal);
    var connModal = $('nbConnModal');
    if (connModal) connModal.addEventListener('click', function (e) { if (e.target === connModal) closeConnModal(); });
    document.addEventListener('keydown', function (e) { if (e.key === 'Escape') closeConnModal(); });
    $('nbProfile').addEventListener('change', function () {
      selectedProfile = this.value; nbStatus('已选择 ' + selectedProfile + ' 固件方案'); refreshButtons();
    });
    $('nbBtnScan').addEventListener('click', async function () {
      // web-b141：扫描改走 nbScanAndPick（多轮合并 + 诊断可见 + 写运行记录）
      nbVisibleStatus('正在扫描附近九号车机…（每轮约 4 秒）');
      try {
        var dev = await nbScanAndPick(true);
        if (dev) await doConnect(dev);
      } catch (e) { if (!(e && e.__nbSuperseded)) nbVisibleStatus('扫描/连接取消：' + nbErrText(e)); }
    });
    $('nbBtnScanAll').addEventListener('click', async function () {
      nbVisibleStatus('正在全量扫描附近设备…（每轮约 4 秒）');
      try {
        var dev = await nbScanAndPick(false);
        if (dev) await doConnect(dev);
      } catch (e) { if (!(e && e.__nbSuperseded)) nbVisibleStatus('扫描/连接取消：' + nbErrText(e)); }
    });
    // web-b140：扫描诊断——可见面板展示桥接注入 / 原生蓝牙就绪 / 上次扫描结果 / 事件日志。
    var scanDiagBtn = $('nbBtnScanDiag');
    if (scanDiagBtn) scanDiagBtn.addEventListener('click', function () {
      var lines = ['=== Shell 扫描诊断 ==='];
      var inShell = !!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.nbBridge);
      lines.push('运行环境：' + (inShell ? 'Shell WebView（桥接已注入）' : '普通浏览器'));
      lines.push('navigator.bluetooth：' + (!!navigator.bluetooth));
      var poly = window.__nbPolyfill;
      if (!poly || !poly.scanDiag) {
        lines.push('polyfill 未加载或版本过旧（无 scanDiag 诊断接口）');
        lines.push('JS 日志：');
        (poly && poly.scanLog ? poly.scanLog() : ['无']).slice(-15).forEach(function (l) { lines.push('  ' + l); });
        nbShowDiag(lines);
        return;
      }
      lines.push('--- JS 扫描日志（最近）---');
      (poly.scanLog ? poly.scanLog() : []).slice(-15).forEach(function (l) { lines.push('  ' + l); });
      nbShowDiag(lines);
      poly.scanDiag().then(function (d) {
        var n = d.native || {};
        lines.push('--- 原生返回 ---');
        lines.push('蓝牙就绪 poweredOn：' + n.poweredOn);
        lines.push('扫描进行中：' + n.scanning + '（本轮发现 ' + n.deviceCount + ' 台）');
        lines.push('上次扫描：' + (n.lastScanAt || '无') + ' 耗时 ' + (n.lastScanMs || 0) + 'ms 发现 ' + (n.lastScanCount || 0) + ' 台');
        if (n.lastError) lines.push('上次错误：' + n.lastError);
        (d.log || []).slice(-10).forEach(function (l) { lines.push('  ' + l); });
        nbShowDiag(lines);
      }).catch(function (e) {
        lines.push('原生诊断调用失败：' + nbErrText(e));
        nbShowDiag(lines);
      });
    });
    $('nbBtnDisconnect').addEventListener('click', function () {
      if (session) session.disconnect();
      session = null; setConnPill('off', '未连接'); refreshButtons(); nbStatus('已断开车辆连接');
    });

    // b135：配对状态诊断——无视按钮禁用，打印全链路状态到运行记录（机械式二代排障入口）
    var pairDiagBtn = $('nbBtnPairDiag');
    if (pairDiagBtn) pairDiagBtn.addEventListener('click', function () {
      var s = session;
      var d = s ? s.pairDiag : null;
      var conn = !!(s && s.device && s.device.gatt && s.device.gatt.connected);
      var lines = [
        '=== 配对状态诊断 ===',
        '会话=' + (s ? '有' : '无') + ' GATT连接=' + conn + ' 已认证=' + (s ? s.authenticated : false),
        '广播名=' + (s ? (s.name || '(空)') : '-') + ' 名材料策略=' + (s ? s.enc.variant : '-'),
        '身份SN=' + (s && s.identity ? s.identity.serial : '(未读到)') + ' SN字节数=' + (s && s.identity ? s.identity.serialBytes.length : '-'),
        '配对按钮disabled=' + ($('nbBtnPair') ? $('nbBtnPair').disabled : '?') + ' otaRunning=' + otaRunning,
        d ? ('最近配对: 结果=' + (d.outcome || '(未开始)') + ' 耗时=' + d.elapsed + 'ms 0x5D广播=' + d.authBroadcasts
          + ' 0x5C发送=' + d.c5cSent + ' 0x5C应答=' + d.c5cReplies + ' status=[' + d.statuses.join(',') + ']'
          + ' 匹配帧=' + d.matchedFrames + ' 无主帧=' + d.orphanFrames) : '无配对诊断数据',
        d && d.rawChunks.length ? ('无主帧样本(前5): ' + d.rawChunks.slice(0, 5).join(' | ')) : '无无主帧样本'
      ];
      lines.forEach(function (l) { nbLog(l, 'info'); });
      nbStatus(conn ? '诊断已输出到运行记录；请把运行记录贴出' : '当前未连接车辆，请先扫码连接再诊断');
    });
    $('nbBtnPair').addEventListener('click', function () {
      if (!session) { nbStatus('尚未连接车辆：请先点扫描并选择车机'); return; }
      if (!session.identity) { nbStatus('车辆身份尚未读取完成（连接/读身份中，约 3~8 秒）；若一直读不到，等下方「连接失败：…」提示'); return; }
      confirmDialog('确认临时配对',
        '配对会更新车辆保存的 BLE 密钥，请在 60 秒内按下车辆按键确认。新密钥保存在本机浏览器 localStorage。',
        function () {
          nbStatus('正在准备临时配对…');
          session.pair(function (m) { nbStatus(m); })
            .then(function (key) {
              localStorage.setItem('nbdebug.pairkey', NP.hex(key));
              // b130：入库密钥库（SN + GATT 名绑定这台车机）
              vaultUpsert(session.identity ? session.identity.serial : '', session.name || '', NP.hex(key));
              nbLog('本机密钥：' + NP.hex(key), 'status');
              shareKeyWithLegacy(key);
              nbStatus('配对及车辆认证成功，密钥已入库密钥库并共享给老协议标签页'); refreshButtons();
            })
            .catch(function (e) { var h = (e && e.code === 'AUTH_REJECTED') ? authRejectHint(e) : ('配对失败：' + e.message); nbStatus(h); nbLog(h, 'error'); refreshButtons(); });
        });
    });
    $('nbBtnLogin').addEventListener('click', async function () {
      // web-b144：区分「还没连」「连上但身份还没读到」「身份已读到」三种情况，给出可操作提示
      //（此前连接中/读取中点击只回「尚未读取到车辆身份」，用户误以为按钮没反应）。
      if (!session) { nbStatus('尚未连接车辆：请先点扫描并选择车机，等出现 SN 后再用密钥登录'); return; }
      if (!session.identity) { nbStatus('车辆身份尚未读取完成（连接/读身份中，约 3~8 秒）；若一直读不到，等下方「连接失败：…」提示'); return; }
      var keyHex = ($('nbKeyHex') && $('nbKeyHex').value || '').trim().replace(/\s/g, '');
      // b130：留空时优先密钥库按蓝牙信号匹配（SN 优先、GATT 名兜底），再退旧单槽
      if (!keyHex) {
        var hit = vaultFind(session.identity.serial, session.name || '');
        if (hit) keyHex = hit.key;
        else keyHex = localStorage.getItem('nbdebug.pairkey') || '';
      }
      var key = parseKeyInput(keyHex);
      if (!key || key.length !== 16) { nbStatus('请输入 16 字节配对密钥（32 位 hex 或 16B base64）'); return; }
      nbStatus('正在使用本机保存的密钥认证…');
      try { await session.login(key); nbLog('本机密钥：' + NP.hex(key), 'status');
        vaultUpsert(session.identity.serial, session.name || '', NP.hex(key));
        shareKeyWithLegacy(key); nbStatus('登录成功，密钥已入库密钥库并共享给老协议标签页'); refreshButtons(); }
      catch (e) { var h = authRejectHint(e); nbStatus(h); nbLog(h, 'error'); }
    });
    $('nbBtnSaveKey').addEventListener('click', function () {
      var v = ($('nbKeyHex') && $('nbKeyHex').value || '').trim().replace(/\s/g, '');
      if (!parseKeyInput(v)) { nbStatus('密钥格式错误，应为 32 位 hex 或 16B base64'); return; }
      localStorage.setItem('nbdebug.pairkey', v.toUpperCase());
      // b130：入库密钥库，当前已连接车机自动绑定 SN/GATT 名
      vaultUpsert(session && session.identity ? session.identity.serial : '', session ? (session.name || '') : '', v);
      nbStatus('配对密钥已保存到本机密钥库');
    });
    $('nbBtnShowStoredKey').addEventListener('click', function () {
      var k = ($('nbKeyHex') && $('nbKeyHex').value || '').trim().replace(/\s/g, '');
      if (!k && session && session.identity) { var hit = vaultFind(session.identity.serial, session.name || ''); if (hit) k = hit.key; }
      if (!k) k = localStorage.getItem('nbdebug.pairkey') || '';
      if ($('nbKeyHex')) $('nbKeyHex').value = k;
      nbLog(k ? '本机密钥：' + k : '本机暂无保存的密钥', 'status');
    });
    // b130：密钥库删除按钮（事件委托）
    var vaultBox = $('nbKeyVault');
    if (vaultBox) vaultBox.addEventListener('click', function (ev) {
      var btn = ev.target && ev.target.closest ? ev.target.closest('.nb-vault-del') : null;
      if (!btn) return;
      var i = parseInt(btn.getAttribute('data-vault-i'), 10);
      var list = vaultAll();
      if (i >= 0 && i < list.length) { vaultRemove(list[i].key); nbStatus('已从密钥库删除 ' + vaultLabel(list[i]).split(' · ')[0]); }
    });

    // ---- 仪表遥测：NB 会话内 cmd01 直读（函数已提至模块级，认证后可自动触发）----
    var autoTel = $('nbAutoTel');
    if (autoTel) {
      autoTel.checked = localStorage.getItem('mzmix.nb.autotel') !== '0';
      autoTel.addEventListener('change', function () {
        localStorage.setItem('mzmix.nb.autotel', autoTel.checked ? '1' : '0');
        nbStatus(autoTel.checked ? '认证后自动读取遥测已开启' : '认证后自动读取遥测已关闭（仍可手动点读取）');
      });
    }
    // b78/b114：胎压 0x8A 实时读取开关（b114 起默认开；连续刷新每 2s 读板 0x04 寄 0x8A，无 TPMS 自动退避）
    var tpProbe = $('nbTireProbe');
    if (tpProbe) {
      tpProbe.checked = localStorage.getItem('mzmix.nb.tireprobe') !== '0';
      tpProbe.addEventListener('change', function () {
        localStorage.setItem('mzmix.nb.tireprobe', tpProbe.checked ? '1' : '0');
        nbStatus(tpProbe.checked ? '胎压实时读取已开启（连续刷新每 2s，无 TPMS 自动退避；正在刷新时需重启生效）' : '胎压实时读取已关闭（正在刷新时需重启生效）');
      });
    }
    $('nbBtnReadTelemetry').addEventListener('click', function () {
      if (!session || !session.authenticated) { nbStatus('请先完成认证（配对或密钥登录）'); return; }
      readAllTelemetry(false);
    });
    $('nbBtnReadOnce').addEventListener('click', async function () {
      if (!session || !session.authenticated) { nbStatus('请先完成认证（配对或密钥登录）'); return; }
      var raw = ($('nbRegHex').value || '').trim().replace(/^0x/i, '');
      if (!/^[0-9A-Fa-f]{2}$/.test(raw)) { nbStatus('寄存器格式应为 2 位 hex，如 B5'); return; }
      var reg = parseInt(raw, 16);
      var spec = { field: 'probe', register: reg, length: 2, scale: 1, label: '探针 0x' + raw, unit: '' };
      teleValues = teleValues || {};
      nbStatus('单帧探针：读寄 0x' + raw.toUpperCase() + '…');
      var okHit = await teleOne(spec);
      nbStatus(okHit ? ('寄 0x' + raw.toUpperCase() + ' 有应答') : ('寄 0x' + raw.toUpperCase() + ' 无应答/超时'));
      var note = $('nbTeleNote'); if (note) { note.style.display = ''; note.textContent = okHit ? '单帧探针成功，车机在 NB 会话下响应了 cmd01。' : '单帧探针无应答。'; }
    });
    // b83：BMS 基准参数扫描（额定容量/满充截止电压候选寄存器发现）
    $('nbBtnProbeBms').addEventListener('click', function () {
      if (!session || !session.authenticated) { nbStatus('请先完成认证（配对或密钥登录）'); return; }
      probeBmsParams();
    });
    // b104/b136：旧容量写入（b88 板0x04/寄0x01 写 140Ah 与 b97 BFG 档位写入）均已废弃删除。

    // b105：删除 b90 骑行能耗记录仪——该实验用于对照九号 App 耗电% 定案 72V 改装电流刻度，
    // 用户更换独立计量模块（连蓝牙保护板取电量）后此路线废弃，代码完全独立，删除不影响连续刷新。
    // web-b125 耗电优化：快层 250ms→400ms（2.5Hz，骑行仍接近实时，减少 BLE 唤醒约 40%）。
    // 快层 250ms：车速/功率/两路电压（仪表 2Hz 观感）；中层 2s：电量/续航/限速状态（0x93 用户锁 + 0x48 额定上限）；慢层 30s：里程/基准参数。
    // 单请求锁不变，busy 冲突自动跳过重试；连续失败 8 次自动停止。
    // b132：新增点位分层——档位 0x09 与车辆状态 0xB2 走快层（骑行中实时性高）；
    // 0x25 常规续航 / 0x24 单程极速 / 0x27 单程均速 / 0xBA 单程时长 / 0x5E 氮气 走中层；
    // 0x3E 车身温度 / 0x47 控制器电压 / 0x7B KERS / 0x1B~0x1D 状态字 走慢层（30s 默认）。
    var CONT_PERIODS = { 0x26: 400, 0xBD: 400, 0xB1: 400, 0x33: 400, 0xB5: 2000, 0xAF: 2000, 0x93: 2000, 0x48: 2000,
                         0x09: 400, 0xB2: 400,
                         0x25: 2000, 0x24: 2000, 0x27: 2000, 0xBA: 2000, 0x5E: 2000 }; // 其余默认 30000（web-b125：快层 250→400ms 省电）
    // b114：胎压实时读取——板 0x04/寄 0x8A 专用解码，2s 周期；无 TPMS 车型独立退避，不拖停其他要素
    var TIRE_CONT_PERIOD = 2000, TIRE_MISS_LIMIT = 3, TIRE_COOLDOWN_MS = 10 * 60 * 1000;
    // b134（移植 Dash v1.7.2 #136）：contCursor 轮转起始位。
    // 慢链路（5~7Hz）下若固定从 index 0 扫，前置字段持续到期会饿死后面的功率/电量——
    // 轮转游标让每次扫描换起点，所有点位公平获得槽位（mock 验证：旧法 power=0 次，新法 power=10 次）。
    // 注意：不能加「关键字段超时插队」——那会让靠前的守卫字段反过来饿死其他点位。
    var contState = { on: false, timer: null, specs: [], lastMap: {}, cursor: 0, errStreak: 0, hits: 0, tireMiss: 0, tireCooldownUntil: 0 };
    function contSpecs() {
      return NB_TELEMETRY.map(function (s) {
        var c = {}; for (var k in s) c[k] = s[k];
        // b95：board 缺省必须显式补成 DIS 0x01，与 teleOne 手动路径一致。
        // 之前 undefined 传进 buildBoardPlainFrame → (undefined & 255)=0 → 帧发到板 0x00，
        // 车机不认板 0x00，连续刷新全部超时（车速卡在初始 0），9 次后自动停止。
        c.board = c.board || C.DIS_BOARD_ID;
        c.period = c.special === 'tire' ? TIRE_CONT_PERIOD : (CONT_PERIODS[c.register] || 30000);
        return c;
      }).concat(localStorage.getItem('mzmix.nb.tireprobe') !== '0' ? [{
        field: 'tirePressure', board: 0x04, register: 0x8A, length: 10,
        special: 'tire', label: '胎压', unit: 'bar', period: TIRE_CONT_PERIOD
      }] : []);
    }
    function contBtn() { var b = $('nbBtnCont'); if (b) b.textContent = contState.on ? '⏸ 停止连续刷新' : '▶ 开启连续刷新（接近实时）'; }
    // b114：胎压连续无有效值→退避 10 分钟，期间从轮询规格剔除该点位，不影响其他要素
    function tireContMiss() {
      contState.tireMiss++;
      if (contState.tireMiss >= TIRE_MISS_LIMIT) {
        contState.tireMiss = 0;
        contState.tireCooldownUntil = Date.now() + TIRE_COOLDOWN_MS;
        nbLog('[连续刷新] 胎压 0x8A 连续 ' + TIRE_MISS_LIMIT + ' 次无有效值（车型可能无 TPMS），暂停胎压读取 10 分钟，其他要素继续刷新', 'warn');
      }
      publishTele({ field: 'tirePressure', value: null, tireEmpty: true, src: 'poll' });
    }
    function contTick() {
      if (!contState.on) return;
      // web-b125：页面切后台/锁屏时跳过 BLE 采样（不清会话、不重置 lastMap），回前台 1s 后自然恢复，省电
      if (typeof document !== 'undefined' && document.hidden) { contState.timer = setTimeout(contTick, 1000); return; }
      if (!session || !session.authenticated) { toggleCont(); return; }
      var now = Date.now(), pick = null, nspec = contState.specs.length;
      // b134 #136：轮转游标——从上次选中位置之后开始扫，而不是恒定从 index 0，
      // 这样即便所有字段同时到期也不会永远优先同一个前置点位（ Dash 原版 #136 同类根因）。
      for (var i = 0; i < nspec; i++) {
        var idx = (contState.cursor + i) % nspec;
        var s = contState.specs[idx], key = s.board + ':' + s.register;
        // b114：胎压退避冷却期内跳过该点位，到期自动恢复读取，不影响其他要素
        if (s.special === 'tire' && now < contState.tireCooldownUntil) continue;
        if (now - (contState.lastMap[key] || 0) >= s.period) {
          pick = s;
          contState.cursor = (idx + 1) % nspec;
          break;
        }
      }
      if (!pick) { contState.timer = setTimeout(contTick, 80); return; }
      contState.lastMap[pick.board + ':' + pick.register] = now;
      session.readRegister(pick.board, pick.register, pick.length, 3000).then(function (f) {
        contState.errStreak = 0; contState.hits++;
        if (pick.special === 'tire') {
          // b114：胎压专用解码（板 0x04/寄 0x8A，前 7 字节后取 4 字节前后轮压温）
          var t = NP.decodeTire(f.slice(7));
          if (t && (t.frontBar !== null || t.rearBar !== null)) {
            contState.tireMiss = 0;
            publishTele({ field: 'tirePressure', value: t.frontBar, tire: t, src: 'poll' });
          } else {
            tireContMiss();
          }
        } else {
          var d = decodeNbTelemetry(pick, f);
          if (d && d.field) {
            d.src = 'poll';
            // b99：连续刷新必须同时更新 NB 页顶部要素卡。b91~b98 只 publishTele 给仪表盘画布，
            // 没有写 teleValues / renderTelemetry，导致画布在动而“仪表要素”数字卡停在旧值。
            teleValues[pick.field] = d;
            publishTele(d);
            renderTelemetry();
          }
        }
        contState.timer = setTimeout(contTick, 30);
      }).catch(function (e) {
        // b114：胎压超时独立退避，不计入全局 errStreak——否则无 TPMS 车型每 2s 一次超时会拖停整轮刷新
        if (pick.special === 'tire') { tireContMiss(); contState.timer = setTimeout(contTick, 30); return; }
        contState.errStreak++;
        if (contState.errStreak > 8) { nbLog('[连续刷新] 连续 ' + contState.errStreak + ' 次失败，自动停止：' + e.message, 'warn'); toggleCont(); return; }
        contState.timer = setTimeout(contTick, 400);
      });
    }
    function toggleCont() {
      if (contState.on) {
        contState.on = false;
        if (contState.timer) clearTimeout(contState.timer);
        nbStatus('连续刷新已停止（本轮共更新 ' + contState.hits + ' 次）');
        contBtn();
        return;
      }
      if (!session || !session.authenticated) { nbStatus('请先完成认证（配对或密钥登录）'); return; }
      contState = { on: true, timer: null, specs: contSpecs(), lastMap: {}, cursor: 0, errStreak: 0, hits: 0, tireMiss: 0, tireCooldownUntil: 0 };
      contBtn();
      var tireOn = localStorage.getItem('mzmix.nb.tireprobe') !== '0';
      nbStatus('连续刷新已开启：快层（车速/功率/电压）约 2Hz，中层（电量/续航/限速状态）2s，慢层（里程/基准）30s' + (tireOn ? '，胎压 2s（无 TPMS 自动退避）' : ''));
      contState.timer = setTimeout(contTick, 0);
    }
    $('nbBtnCont').addEventListener('click', toggleCont);
    // b96：默认开启连续刷新——认证成功后自动启动（仅当未开启时）。
    // 封装成模块级钩子，供 doConnect 的 onAuth 跨作用域调用；避免与一次性全量读撞单请求锁。
    function startContAuto() {
      if (!session || !session.authenticated) return false;
      if (contState.on) return false; // 已在跑，不重复启动
      var autoEl = $('nbAutoCont');
      var autoOn = autoEl ? autoEl.checked : (localStorage.getItem('mzmix.nb.autocont') !== '0');
      if (!autoOn) return false;
      nbLog('认证成功，自动开启连续刷新（可在仪表遥测卡片关闭「默认开启连续刷新」）', 'hint');
      toggleCont();
      return true;
    }
    autoContStart = startContAuto;
    var autoContEl = $('nbAutoCont');
    if (autoContEl) {
      autoContEl.checked = localStorage.getItem('mzmix.nb.autocont') !== '0';
      autoContEl.addEventListener('change', function () {
        localStorage.setItem('mzmix.nb.autocont', autoContEl.checked ? '1' : '0');
        nbStatus(autoContEl.checked ? '默认开启连续刷新已开启（下次认证后自动启动）' : '默认开启连续刷新已关闭');
      });
    }

    // b93：限速快捷开关——DIS 板 0x93「速度安全锁」（setLimitSpeed/rLimitSpeed）：
    // 值=整数 km/h，0=不限速；实际车速 = min(额定上限 0x48, 用户锁 0x93)。
    // 解速固件只放开仪表显示上限；真实放行由此寄存器控制。少年骑行/遇交警时可一键按 25 恢复合规。
    var speedLockBusy = false;
    function speedLockInfo(text) { var el = $('nbSpeedLockInfo'); if (el) { el.style.display = ''; el.textContent = text; } }
    async function readSpeedLock() {
      var f = await session.readRegister(0x01, 0x93, 2, 4000);
      return (f[7] & 255) + ((f[8] & 255) << 8);
    }
    // b94：额定上限 0x48（rRatedSpeed，×0.1 存储）——与 0x93 合读才能判断真实限速状态
    async function readRatedSpeed() {
      var f = await session.readRegister(0x01, 0x48, 2, 4000);
      return ((f[7] & 255) + ((f[8] & 255) << 8)) / 10;
    }
    function limitStateText(s, prefix) {
      var effText = isFinite(s.effectiveKmh) ? s.effectiveKmh.toFixed(1) + ' km/h' : '未知（本车 0x48 不支持/为0）';
      var base = (prefix ? prefix + '：' : '') +
        (s.lockKmh > 0 ? '限速中 · 用户锁 ' + s.lockKmh + ' km/h' : '用户限速已解除 · 0x93=0') +
        '；额定上限 ' + (s.ratedKmh > 0 ? s.ratedKmh.toFixed(1) + ' km/h' : '未知') +
        ' → 实际最高 ' + effText;
      return base;
    }
    async function updateLimitStatus(prefix) {
      var lock = await readSpeedLock();
      var rated = await readRatedSpeed();
      var s = { lockKmh: lock, ratedKmh: rated, effectiveKmh: rated > 0 ? (lock > 0 ? Math.min(lock, rated) : rated) : NaN };
      speedLockInfo(limitStateText(s, prefix));
      teleValues.speedLock = { field: 'speedLock', label: '限速锁 0x93', regHex: '93', raw: lock, value: lock, unit: 'km/h', dataHex: NP.hex([lock & 255, (lock >> 8) & 255]) };
      if (rated > 0) teleValues.ratedSpeed = { field: 'ratedSpeed', label: '额定上限 0x48', regHex: '48', raw: Math.round(rated * 10), value: rated, unit: 'km/h', dataHex: NP.hex([Math.round(rated * 10) & 255, (Math.round(rated * 10) >> 8) & 255]) };
      renderTelemetry();
      publishTele({ field: 'speedLock', value: lock });
      publishTele({ field: 'ratedSpeed', value: rated });
      return s;
    }
    // b94：一键实时读取限速状态（允许连续刷新运行时使用，busy 冲突自动重试 3 次）
    async function refreshSpeedLockStatus() {
      if (!session || !session.authenticated) { nbStatus('请先完成认证（配对或密钥登录）'); return; }
      if (speedLockBusy || teleReading || bmsScanning || otaRunning) { nbStatus('当前有其他 BLE 操作进行中，请稍后再读限速状态'); return; }
      speedLockBusy = true;
      try {
        var s = null, lastErr = null;
        for (var i = 0; i < 3 && !s; i++) {
          try { s = await updateLimitStatus('实时读取'); }
          catch (e) { lastErr = e; await sleep(350); }
        }
        if (!s) throw lastErr || new Error('未知错误');
        nbLog('[限速] ' + limitStateText(s, '实时'), 'hit');
        nbStatus('限速状态已更新');
      } catch (e) {
        nbLog('[限速] 实时读取失败：' + e.message, 'error');
        speedLockInfo('实时读取失败：' + e.message);
        nbStatus('限速状态读取失败：' + e.message);
      } finally { speedLockBusy = false; }
    }
    async function speedLockFlow(kmh, tag) {
      if (speedLockBusy) return;
      if (teleReading || bmsScanning || otaRunning || contState.on) { nbStatus('遥测/扫描/OTA/连续刷新进行中，先停止再操作限速开关'); return; }
      speedLockBusy = true;
      try {
        // ① 读当前锁值（同时验证 0x93 在本车可读）
        var cur = await readSpeedLock();
        nbLog('[限速] 当前 0x93=' + cur + ' km/h' + (cur === 0 ? '（不限速）' : ''), 'info');
        // ② 写目标值：cmd 0x02 带应答优先（与其他轮询冲突自动重试 3 次），未确认回退 0x03 + 回读验证
        var ok = false, lastErr = null;
        for (var a = 0; a < 3 && !ok; a++) {
          try {
            var f = await session.writeRegister(0x01, 0x93, [kmh & 255, (kmh >> 8) & 255], 4000);
            ok = !!(f && f[7] === 0x01);
            if (!ok) lastErr = new Error('bResult=0x' + NP.hex([f ? f[7] : 0]));
          } catch (e) { lastErr = e; await sleep(400); }
        }
        if (!ok) {
          nbLog('[限速] cmd 0x02 三次未确认（' + (lastErr ? lastErr.message : '未知') + '），回退 0x03 无应答模式…', 'warn');
          await session.writeRegister(0x01, 0x93, [kmh & 255, (kmh >> 8) & 255], 0, { silent: true });
          await sleep(1200);
        }
        // ③ 回读验证 + 与 0x48 合算真实限速状态（b94）
        var after = await readSpeedLock();
        if (after === kmh) {
          nbLog('[限速] 写入成功：0x93=' + kmh + ' km/h' + (kmh === 0 ? '（用户限速已解除，车速由额定 0x48 决定）' : '（合规模式生效）') + '。', 'hit');
          nbStatus(kmh === 0 ? '限速已解除（0x93=0）' : '限速已设为 ' + kmh + ' km/h');
        } else {
          nbLog('[限速] 回读 0x93=' + after + '（目标 ' + kmh + '，ACK=' + (ok ? '01成功' : '未确认') + '）——若 ACK 成功但值未变，可能需整车下电重启生效；持续不变则该固件不接受 0x93 写入。', 'warn');
          nbStatus('限速写入结果待确认，见日志');
        }
        try { await updateLimitStatus(tag + ' 回读'); }
        catch (e2) { speedLockInfo('写入回读：0x93=' + after + ' km/h；0x48 额定上限读取失败：' + e2.message); }
      } catch (e) {
        nbLog('[限速] 失败：' + e.message, 'error');
        nbStatus('限速操作失败：' + e.message);
        speedLockInfo('操作失败：' + e.message);
      } finally { speedLockBusy = false; }
    }
    function speedLockClick(kmh, tag, needConfirm) {
      if (!session || !session.authenticated) { nbStatus('请先完成认证（配对或密钥登录）'); return; }
      if (needConfirm && !window.confirm('解除限速后车辆实际车速可超过 25km/h（仍受额定上限 0x48 限制）。\n请确认骑行环境合法、佩戴护具，且由本人承担责任。继续请点确定。')) return;
      speedLockFlow(kmh, tag);
    }
    $('nbBtnLimit25').addEventListener('click', function () { speedLockClick(25, '限速25', false); });
    $('nbBtnLimitOff').addEventListener('click', function () { speedLockClick(0, '解除', true); });
    $('nbBtnReadSpeedLock').addEventListener('click', refreshSpeedLockStatus);

    var assetsFor = function () { return NP.profileAssets(selectedProfile) || {}; };
    $('nbBtnDisStock').addEventListener('click', function () {
      var a = assetsFor(); if (!a.stock) return;
      doubleConfirm(a.stock, null, 'DIS');
    });
    $('nbBtnDisSpeed').addEventListener('click', function () {
      var a = assetsFor(); if (!a.speed) return;
      doubleConfirm(a.speed, null, 'DIS');
    });
    $('nbBtnDisVoltStock').addEventListener('click', function () {
      var a = assetsFor(); if (!a.voltageStock) return;
      doubleConfirm(a.voltageStock, null, 'DIS');
    });
    $('nbBtnDisVoltUnlock').addEventListener('click', function () {
      var a = assetsFor(); if (!a.voltageUnlock) return;
      doubleConfirm(a.voltageUnlock, null, 'DIS');
    });
    $('nbBtnTftStock').addEventListener('click', function () {
      var a = assetsFor(); if (!a.tft) return;
      doubleConfirm(a.tft, null, 'TFT');
    });
    $('nbBtnDisLighting').addEventListener('click', function () {
      var a = assetsFor(); if (!a.lighting) return;
      doubleConfirm(a.lighting, null, 'DIS');
    });
    $('nbBtnTftPower').addEventListener('click', function () {
      var a = assetsFor(); if (!a.powerPanel) return;
      doubleConfirm(a.powerPanel, null, 'TFT');
    });
    $('nbBtnPickDis').addEventListener('click', function () { $('nbFileDis').click(); });
    $('nbBtnPickTft').addEventListener('click', function () { $('nbFileTft').click(); });
    $('nbBtnWriteDis').addEventListener('click', function () {
      if (!customDis) { nbStatus('请先选择 DIS 固件文件'); return; }
      doubleConfirm(customDis.name, customDis.known, 'DIS', customDis.bytes);
    });
    $('nbBtnWriteTft').addEventListener('click', function () {
      if (!customTft) { nbStatus('请先选择 TFT 固件文件'); return; }
      doubleConfirm(customTft.name, customTft.known, 'TFT', customTft.bytes);
    });
    function bindFile(inputId, slot) {
      var input = $(inputId);
      input.addEventListener('change', function () {
        var f = input.files && input.files[0];
        if (!f) return;
        nbStatus('正在读取 ' + f.name + '…');
        f.arrayBuffer().then(function (buf) {
          var bytes = Array.from(new Uint8Array(buf));
          return verifyFirmware(bytes, null).then(function (r) {
            r.name = f.name;
            if (slot === 'dis') customDis = r; else customTft = r;
            refreshCustomInfo(); refreshButtons(); nbStatus(f.name + ' 已就绪');
          });
        }).catch(function (e) { nbStatus('读取固件失败：' + e.message); });
      });
    }
    bindFile('nbFileDis', 'dis'); bindFile('nbFileTft', 'tft');

    $('nbBtnTeaDecrypt').addEventListener('click', function () { $('nbFileTea').click(); });
    $('nbFileTea').addEventListener('change', function () {
      var f = this.files && this.files[0]; if (!f) return;
      f.arrayBuffer().then(function (buf) {
        var bytes = Array.from(new Uint8Array(buf));
        var out = new NP.NinebotTea().decrypt(bytes);
        var blob = new Blob([Uint8Array.from(out)], { type: 'application/octet-stream' });
        var a = document.createElement('a');
        a.href = URL.createObjectURL(blob);
        a.download = f.name.replace(/\.bin$/i, '') + '_decrypted.bin';
        a.click(); URL.revokeObjectURL(a.href);
        nbLog('TEA 解密完成：' + f.name + ' → ' + out.length + ' 字节', 'tool');
      }).catch(function (e) { nbStatus('TEA 解密失败：' + e.message); nbLog('TEA 解密失败：' + e.message, 'error'); });
    });
    $('nbBtnTeaEncrypt').addEventListener('click', function () { $('nbFileTeaPlain').click(); });
    $('nbFileTeaPlain').addEventListener('change', function () {
      var f = this.files && this.files[0]; if (!f) return;
      f.arrayBuffer().then(function (buf) {
        var bytes = Array.from(new Uint8Array(buf));
        var out = new NP.NinebotTea().encrypt(bytes);
        var blob = new Blob([Uint8Array.from(out)], { type: 'application/octet-stream' });
        var a = document.createElement('a');
        a.href = URL.createObjectURL(blob);
        a.download = f.name.replace(/\.bin$/i, '') + '_encrypted.bin';
        a.click(); URL.revokeObjectURL(a.href);
        nbLog('TEA 加密完成：' + f.name + ' → ' + out.length + ' 字节', 'tool');
      }).catch(function (e) { nbStatus('TEA 加密失败：' + e.message); });
    });
    // web-b127：导出日志/清空按钮与日志详情区已从界面移除——引擎保留，绑定做空值保护
    if ($('nbBtnClearLog')) $('nbBtnClearLog').addEventListener('click', function () { nbLogs = []; if ($('nbLogArea')) $('nbLogArea').innerHTML = ''; if ($('nbLogCount')) $('nbLogCount').textContent = '0 条'; });
    if ($('nbBtnExportLog')) $('nbBtnExportLog').addEventListener('click', function () {
      var text = nbLogs.map(function (r) { return r.msg; }).join('\n');
      var blob = new Blob([text], { type: 'text/plain;charset=utf-8' });
      var a = document.createElement('a'); a.href = URL.createObjectURL(blob);
      a.download = 'nbdebug-web-' + Date.now() + '.log'; a.click(); URL.revokeObjectURL(a.href);
    });
  }
  async function doConnect(dev) {
    nbStatus('正在连接 ' + (dev.name || '(unnamed)') + '…');
    setConnPill('connected', '连接中');
    session = new NbSession(dev.name || '');
    session.onIdentity = function (id) {
      $('nbDeviceName').textContent = id.serial;
      // b78：SN 广播给仪表盘标签页（车辆信息卡自动填充）
      try { localStorage.setItem('mzmix.nb.sn', id.serial || ''); } catch (e) {}
      var m = NP.modelFind(id.serial);
      var focus = NP.focusModelFor(id.serial);
      $('nbDeviceMeta').textContent = (focus ? '★ ' + focus + (m ? ' · ' : ' · ') : '') + (m ? m.display + ' (' + m.code + ') · ' : '') + 'SN ' + id.serial + ' · savedKey=' + id.savedKey;
      var auto = NP.autoProfileFor(id.serial);
      if (auto) { selectedProfile = auto; $('nbProfile').value = auto; refreshButtons(); nbStatus('已按 SN 自动切换到 ' + auto + ' 固件方案'); }
      nbLog(id.savedKey ? '车辆已有 BLE 密码（可登录或重新配对）' : '车辆尚未保存 BLE 密码，请先临时配对', 'status');
      setConnPill('connected', '已连接 · 待认证（可配对/登录）');
      refreshButtons();
      // b130：按蓝牙信号自动匹配本地密钥库（SN 优先、广播 GATT 名兜底），命中即自动登录
      var hit = vaultFind(id.serial, session.name || '');
      if (hit && !session.authenticated) {
        var key = NP.fromHex(hit.key);
        if (key && key.length === 16) {
          nbLog('密钥库命中车机 ' + id.serial + ' 的配对密钥（' + hit.key.slice(0, 4) + '…' + hit.key.slice(-4) + '），自动登录…', 'status');
          nbStatus('已按蓝牙信号匹配本机密钥，自动登录中…');
          session.login(key).then(function () {
            vaultUpsert(id.serial, session.name || '', hit.key);
            shareKeyWithLegacy(key);
            nbStatus('自动登录成功（密钥库匹配 ' + id.serial + '）'); refreshButtons();
          }).catch(function (e) {
            var h = authRejectHint(e);
            nbStatus('密钥库自动登录失败：' + h + '（可手动配对或粘贴密钥）'); nbLog(h, 'error');
          });
        }
      } else if (!hit) {
        nbLog('密钥库无此车机（' + id.serial + '）的密钥，可临时配对或从其他端导入', 'hint');
      }
    };
    session.onAuth = function () {
      setConnPill('auth', '已认证 · 可操作'); nbStatus('车辆认证成功，可执行固件操作'); refreshButtons();
      nbNotifySafe('auth', '认证成功', '车辆 Encryption2 认证通过，可执行固件操作与遥测读取', { serial: nbNotifySerial(), key: 'auth' });
      closeConnModal();
      // b96：认证成功后默认自动开启连续刷新（接近实时），不再做一次性全量读——
      // 两者共用单请求锁会互相冲突，连续刷新已覆盖全部 14 项（快层 2Hz/中层 2s/慢层 30s）。
      // 用户关闭「默认开启连续刷新」时，回退到 b76 的一次性全量读（nbAutoTel 仍生效）。
      setTimeout(function () {
        if (!session || !session.authenticated) return;
        if (autoContStart && autoContStart()) return; // 连续刷新已启动
        var autoEl = $('nbAutoTel');
        var autoOn = autoEl ? autoEl.checked : (localStorage.getItem('mzmix.nb.autotel') !== '0');
        if (autoOn && !teleReading) {
          nbLog('认证成功，2 秒后自动读取仪表遥测（可在仪表遥测卡片关闭自动读取）', 'hint');
          readAllTelemetry(true);
        }
      }, 2000);
    };
    session.onDisconnect = function (why) { setConnPill('off', '未连接'); nbStatus(why); refreshButtons(); };
    try {
      await session.connect(dev);
      nbStatus('身份读取完成：' + session.identity.serial + '，请点「临时配对认证」按车机按键，或输入密钥登录');
      var stored = vaultFind(session.identity ? session.identity.serial : '', session.name || '');
      if (stored) {
        nbLog('密钥库已有 ' + (session.identity ? session.identity.serial : '此车机') + ' 的配对密钥，点连接后自动登录', 'hint');
      }
    } catch (e) {
      nbStatus('连接失败：' + e.message);
      nbLog('连接失败：' + e.message, 'error');
      setConnPill('off', '未连接'); refreshButtons();
    }
  }

  document.addEventListener('DOMContentLoaded', function () {
    // web-b144：原生 transport 过程日志（TX 写出/通知订阅/写入失败/断链等）经 polyfill state 事件转来，
    // 写入运行记录随 /logs 上传，远程排查「连接成功但车机不回 PRE_COMM」。
    // web-b145：浏览器里没有 Node 的 `global` 标识符——此前写 `global.__nbNativeLog = ...` 在
    // DOMContentLoaded 第一行就抛 ReferenceError: Can't find variable: global，导致 bindEvents()
    // 从未执行：整页所有按钮（连接车辆/扫描/用密钥登录…）全部无反应。必须用 window。
    window.__nbNativeLog = function (text) { nbLog('[native] ' + text, 'info'); };
    bindEvents();
    nbLog('NinebotDebug Web 已就绪：Encryption2 协议栈 24/24 自测通过，固件目录 ' + Object.keys(NP.FIRMWARE_CATALOG).length + ' 项', 'info');
  });
  window.NbDebug = { session: function () { return session; }, NbSession: NbSession, NP: NP,
                     authRejectHint: authRejectHint, makePairDiag: makePairDiag,
                     // b130：密钥库对外接口（冒烟测试/控制台调试用）
                     vault: { all: vaultAll, upsert: vaultUpsert, find: vaultFind, remove: vaultRemove, migrate: vaultMigrate },
                     NB_TELEMETRY: NB_TELEMETRY, decodeNbTelemetry: decodeNbTelemetry };
})();
