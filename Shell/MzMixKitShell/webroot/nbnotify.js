/* nbnotify.js —— web-b150 通知中心（线上网页生效；Shell v1.1.4+ 追加 iOS 系统级本地通知）
 * 覆盖 2024款 Mz MIX（0WDA）与机械师二代 MMAX2 110P（1RDA/1RDF/2PDA）等全部车型。
 * 事件源：连接/断开、认证、电量低、告警码/错误码、超速、胎压异常、固件写入结果。
 * 能力：横幅队列 + 历史面板 + 角标 + 声音(WebAudio) + 震动 + 阈值配置，全部本地存储。
 * 系统推送：若运行在 MzMixKitShell v1.1.4+（nbBridge 支持 sysNotify），
 *   除网页横幅外同步投递 iOS UNUserNotificationCenter 本地通知（锁屏/后台可见，无需 APNs）。
 * 依赖：window.NinebotDebugProtocol.focusModelFor（可选，用于车型标签）。
 */
(function (global) {
  'use strict';
  var CFG_KEY = 'mzmix.nb.notify.cfg';
  var HIST_KEY = 'mzmix.nb.notify.hist';
  var DEFAULT_CFG = {
    enabled: true,
    sound: true,
    vibrate: true,
    sysNotify: true,    // Shell v1.1.4+：同步投递 iOS 系统级本地通知（锁屏/后台可见）
    lowBatPct: 20,      // 电量低于此值提醒
    speedKmh: 25,       // 车速超过此值提醒
    tireLowBar: 1.8,    // 胎压低于此值提醒
    minIntervalMs: {    // 同类通知最小间隔，防刷屏
      lowbat: 5 * 60 * 1000,
      speed: 30 * 1000,
      warn: 30 * 1000,
      tire: 5 * 60 * 1000
    }
  };
  var TYPES = {
    conn:   { icon: '🔗', name: '连接', color: '#38bdf8' },
    auth:   { icon: '🔐', name: '认证', color: '#34d399' },
    lowbat: { icon: '🔋', name: '电量低', color: '#f87171' },
    warn:   { icon: '⚠️', name: '告警', color: '#fbbf24' },
    speed:  { icon: '⚡', name: '超速', color: '#f43f5e' },
    tire:   { icon: '🛞', name: '胎压', color: '#fbbf24' },
    ota:    { icon: '💾', name: '固件', color: '#a78bfa' },
    info:   { icon: 'ℹ️', name: '提示', color: '#94a3b8' }
  };
  var cfg = load(CFG_KEY, DEFAULT_CFG);
  // 合并默认字段，兼容旧配置
  (function fillDefaults() {
    for (var k in DEFAULT_CFG) {
      if (!(k in cfg)) cfg[k] = DEFAULT_CFG[k];
    }
    cfg.minIntervalMs = cfg.minIntervalMs || {};
    for (var t in DEFAULT_CFG.minIntervalMs) {
      if (!(t in cfg.minIntervalMs)) cfg.minIntervalMs[t] = DEFAULT_CFG.minIntervalMs[t];
    }
  })();
  var history = load(HIST_KEY, []);
  var lastSent = {};
  var unread = 0;
  var bannerHost = null;
  var panelEl = null;
  var audioCtx = null;

  function load(key, def) {
    try {
      var raw = global.localStorage && global.localStorage.getItem(key);
      return raw ? JSON.parse(raw) : JSON.parse(JSON.stringify(def));
    } catch (e) { return JSON.parse(JSON.stringify(def)); }
  }
  function save(key, val) {
    try { if (global.localStorage) global.localStorage.setItem(key, JSON.stringify(val)); } catch (e) {}
  }
  function nowTime() {
    var d = new Date();
    return d.toTimeString().slice(0, 8) + '.' + String(d.getMilliseconds()).padStart(3, '0');
  }
  function modelLabel(serial) {
    var NP = global.NinebotDebugProtocol;
    if (NP && NP.focusModelFor) {
      var f = NP.focusModelFor(serial);
      if (f) return f;
    }
    if (NP && NP.modelFind) {
      var m = NP.modelFind(serial);
      if (m) return m.display;
    }
    return serial ? ('SN ' + serial) : '';
  }
  function beep(kind) {
    if (!cfg.sound) return;
    try {
      var AC = global.AudioContext || global.webkitAudioContext;
      if (!AC) return;
      if (!audioCtx) audioCtx = new AC();
      if (audioCtx.state === 'suspended') audioCtx.resume();
      var osc = audioCtx.createOscillator(), gain = audioCtx.createGain();
      osc.type = 'sine';
      var freq = kind === 'lowbat' || kind === 'warn' || kind === 'speed' ? 880 : 660;
      osc.frequency.value = freq;
      gain.gain.setValueAtTime(0.0001, audioCtx.currentTime);
      gain.gain.exponentialRampToValueAtTime(0.12, audioCtx.currentTime + 0.02);
      gain.gain.exponentialRampToValueAtTime(0.0001, audioCtx.currentTime + 0.22);
      osc.connect(gain); gain.connect(audioCtx.destination);
      osc.start(); osc.stop(audioCtx.currentTime + 0.24);
    } catch (e) {}
  }
  function buzz(kind) {
    if (!cfg.vibrate || !global.navigator || !global.navigator.vibrate) return;
    try {
      global.navigator.vibrate(kind === 'lowbat' || kind === 'warn' || kind === 'speed' ? [120, 60, 120] : 80);
    } catch (e) {}
  }
  /** 是否运行在支持 sysNotify 的 MzMixKitShell 原生桥接环境。 */
  function hasNativeBridge() {
    try {
      return !!(global.webkit && global.webkit.messageHandlers &&
                global.webkit.messageHandlers.nbBridge &&
                global.webkit.messageHandlers.nbBridge.postMessage);
    } catch (e) { return false; }
  }
  /** 投递 iOS 系统级本地通知（Shell v1.1.4+）；非壳子环境静默跳过。 */
  function postSystem(item) {
    if (!cfg.sysNotify || !cfg.enabled || !hasNativeBridge()) return false;
    var meta = TYPES[item.type] || TYPES.info;
    var title = meta.icon + ' ' + meta.name + ' · ' + item.title;
    var body = item.text || '';
    if (item.model) body += (body ? ' · ' : '') + item.model;
    try {
      global.webkit.messageHandlers.nbBridge.postMessage({
        cmd: 'sysNotify', cb: -1,
        title: title, body: body, sound: !!cfg.sound
      });
      return true;
    } catch (e) { return false; }
  }
  function ensureHost() {
    if (bannerHost && bannerHost.parentNode) return bannerHost;
    bannerHost = global.document.getElementById('nbNotifyBanners');
    if (!bannerHost) {
      bannerHost = global.document.createElement('div');
      bannerHost.id = 'nbNotifyBanners';
      bannerHost.style.cssText = 'position:fixed;top:12px;right:12px;z-index:99990;display:flex;flex-direction:column;gap:8px;max-width:min(92vw,360px);pointer-events:none;';
      global.document.body.appendChild(bannerHost);
    }
    return bannerHost;
  }
  function updateBadge() {
    var b = global.document.getElementById('nbNotifyBadge');
    if (b) {
      b.textContent = unread > 99 ? '99+' : String(unread);
      b.style.display = unread > 0 ? '' : 'none';
    }
  }
  function showBanner(item) {
    var host = ensureHost();
    var meta = TYPES[item.type] || TYPES.info;
    var el = global.document.createElement('div');
    el.style.cssText = 'pointer-events:auto;background:#0f1c2c;border:1px solid ' + meta.color +
      ';border-left:4px solid ' + meta.color + ';border-radius:10px;padding:10px 12px;box-shadow:0 8px 28px rgba(0,0,0,.55);color:#e5e7eb;font:13px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI","Microsoft YaHei",sans-serif;';
    var head = global.document.createElement('div');
    head.style.cssText = 'font-weight:700;color:' + meta.color + ';margin-bottom:2px;';
    head.textContent = meta.icon + ' ' + meta.name + ' · ' + item.title;
    var body = global.document.createElement('div');
    body.textContent = item.text;
    var foot = global.document.createElement('div');
    foot.style.cssText = 'font-size:11px;color:#94a3b8;margin-top:4px;';
    foot.textContent = (item.model ? item.model + ' · ' : '') + item.time;
    el.appendChild(head); el.appendChild(body); el.appendChild(foot);
    host.appendChild(el);
    while (host.children.length > 3) host.removeChild(host.firstChild);
    setTimeout(function () {
      el.style.transition = 'opacity .3s,transform .3s';
      el.style.opacity = '0'; el.style.transform = 'translateX(20px)';
      setTimeout(function () { if (el.parentNode) el.parentNode.removeChild(el); }, 320);
    }, 4500);
  }
  function renderHistory() {
    var box = global.document.getElementById('nbNotifyList');
    if (!box) return;
    box.innerHTML = '';
    if (!history.length) {
      var empty = global.document.createElement('div');
      empty.style.cssText = 'color:#94a3b8;font-size:12px;padding:14px 0;text-align:center;';
      empty.textContent = '暂无通知记录';
      box.appendChild(empty);
      return;
    }
    history.forEach(function (it) {
      var meta = TYPES[it.type] || TYPES.info;
      var row = global.document.createElement('div');
      row.style.cssText = 'border-bottom:1px solid #26374a;padding:8px 2px;font:12px/1.55 -apple-system,BlinkMacSystemFont,"Segoe UI","Microsoft YaHei",sans-serif;';
      var t = global.document.createElement('div');
      t.style.cssText = 'font-weight:700;color:' + meta.color + ';';
      t.textContent = meta.icon + ' ' + meta.name + ' · ' + it.title;
      var b = global.document.createElement('div');
      b.style.cssText = 'color:#dce8f5;';
      b.textContent = it.text;
      var f = global.document.createElement('div');
      f.style.cssText = 'color:#8aa0b8;font-size:11px;';
      f.textContent = (it.model ? it.model + ' · ' : '') + it.time;
      row.appendChild(t); row.appendChild(b); row.appendChild(f);
      box.appendChild(row);
    });
  }
  function openPanel() {
    unread = 0; updateBadge();
    var old = global.document.getElementById('nbNotifyPanel');
    if (old) { old.remove(); return; }
    var mask = global.document.createElement('div');
    mask.id = 'nbNotifyPanel';
    mask.style.cssText = 'position:fixed;inset:0;z-index:99995;background:rgba(0,0,0,.68);display:flex;align-items:center;justify-content:center;padding:14px;';
    var box = global.document.createElement('div');
    box.style.cssText = 'background:#0f1c2c;color:#e5e7eb;border:1px solid #334155;border-radius:14px;padding:16px;width:100%;max-width:480px;max-height:86vh;overflow-y:auto;box-shadow:0 12px 40px rgba(0,0,0,.6);';
    var title = global.document.createElement('div');
    title.style.cssText = 'font-size:15px;font-weight:700;margin-bottom:4px;color:#f1f5f9;';
    title.textContent = '🔔 通知中心';
    var sub = global.document.createElement('div');
    sub.style.cssText = 'font-size:11px;color:#94a3b8;margin-bottom:10px;line-height:1.6;';
    sub.textContent = '适配：2024款 Mz MIX（0WDA）· 机械师二代 MMAX2 110P（1RDA/1RDF/2PDA）等全部车型' +
      (hasNativeBridge() ? ' · iOS 系统级推送已就绪（锁屏/后台可见）' : ' · 当前为网页内通知');
    var cfgBox = global.document.createElement('div');
    cfgBox.style.cssText = 'background:#0b1522;border:1px solid #26374a;border-radius:9px;padding:10px;margin-bottom:10px;font-size:12px;';
    function mkCheck(label, key) {
      var l = global.document.createElement('label');
      l.style.cssText = 'display:inline-flex;align-items:center;gap:5px;margin:3px 12px 3px 0;cursor:pointer;';
      var c = global.document.createElement('input');
      c.type = 'checkbox'; c.checked = !!cfg[key];
      c.onchange = function () { cfg[key] = c.checked; save(CFG_KEY, cfg); };
      l.appendChild(c); l.appendChild(global.document.createTextNode(label));
      cfgBox.appendChild(l);
    }
    mkCheck('启用通知', 'enabled'); mkCheck('声音', 'sound'); mkCheck('震动', 'vibrate');
    if (hasNativeBridge()) mkCheck('系统推送(锁屏/后台)', 'sysNotify');
    function mkNum(label, key, min, max) {
      var l = global.document.createElement('label');
      l.style.cssText = 'display:inline-flex;align-items:center;gap:5px;margin:6px 12px 0 0;cursor:pointer;';
      var c = global.document.createElement('input');
      c.type = 'number'; c.min = min; c.max = max; c.value = cfg[key];
      c.style.cssText = 'width:56px;padding:2px 6px;border-radius:5px;border:1px solid #334155;background:#111827;color:#e5e7eb;';
      c.onchange = function () {
        var v = Number(c.value);
        if (isFinite(v) && v >= min && v <= max) { cfg[key] = v; save(CFG_KEY, cfg); }
      };
      l.appendChild(global.document.createTextNode(label)); l.appendChild(c);
      cfgBox.appendChild(l);
    }
    mkNum('电量低阈值(%)', 'lowBatPct', 1, 90);
    mkNum('超速阈值(km/h)', 'speedKmh', 1, 120);
    mkNum('胎压低阈值(bar)', 'tireLowBar', 0.5, 4);
    var list = global.document.createElement('div');
    list.id = 'nbNotifyList';
    list.style.cssText = 'max-height:44vh;overflow-y:auto;';
    var foot = global.document.createElement('div');
    foot.style.cssText = 'display:flex;gap:8px;margin-top:10px;';
    function mkBtn(text, fn) {
      var b = global.document.createElement('button');
      b.textContent = text;
      b.style.cssText = 'flex:1;padding:9px;border-radius:8px;border:1px solid #475569;background:#1e293b;color:#e5e7eb;cursor:pointer;font-size:13px;';
      b.onclick = fn; foot.appendChild(b);
    }
    mkBtn('清空记录', function () { history = []; save(HIST_KEY, history); renderHistory(); });
    mkBtn('关闭', function () { mask.remove(); });
    box.appendChild(title); box.appendChild(sub); box.appendChild(cfgBox); box.appendChild(list); box.appendChild(foot);
    mask.appendChild(box);
    mask.onclick = function (e) { if (e.target === mask) mask.remove(); };
    global.document.body.appendChild(mask);
    renderHistory();
  }

  /** 发一条通知。opts: {type, title, text, serial, key, force} */
  function notify(type, title, text, opts) {
    opts = opts || {};
    if (!cfg.enabled) return false;
    var now = Date.now();
    var interval = cfg.minIntervalMs[type] || 0;
    var dedupKey = opts.key || (type + ':' + title);
    if (!opts.force && interval > 0 && lastSent[dedupKey] && now - lastSent[dedupKey] < interval) return false;
    lastSent[dedupKey] = now;
    var item = {
      type: type, title: title, text: text || '',
      model: modelLabel(opts.serial),
      time: nowTime(), ts: now
    };
    history.unshift(item);
    if (history.length > 60) history.length = 60;
    save(HIST_KEY, history);
    unread++; updateBadge();
    showBanner(item);
    // Shell v1.1.4+：系统通知自带声音/震动，避免与网页 WebAudio/震动双响。
    var sysSent = postSystem(item);
    if (!sysSent) { beep(type); buzz(type); }
    if (panelEl && panelEl.parentNode) renderHistory();
    return true;
  }

  function init() {
    if (!global.document) return;
    var topbar = global.document.querySelector('.topbar');
    if (!topbar || global.document.getElementById('nbNotifyBtn')) return;
    var btn = global.document.createElement('button');
    btn.id = 'nbNotifyBtn';
    btn.className = 'pill';
    btn.title = '通知中心';
    btn.style.cssText = 'position:relative;cursor:pointer;';
    btn.textContent = '🔔 通知';
    var badge = global.document.createElement('span');
    badge.id = 'nbNotifyBadge';
    badge.style.cssText = 'position:absolute;top:-6px;right:-6px;min-width:16px;height:16px;line-height:16px;padding:0 4px;border-radius:999px;background:#f43f5e;color:#fff;font-size:10px;font-weight:700;text-align:center;';
    badge.style.display = 'none';
    btn.appendChild(badge);
    btn.onclick = openPanel;
    topbar.insertBefore(btn, topbar.firstChild);
    updateBadge();
  }

  global.NbNotify = {
    notify: notify, init: init, openPanel: openPanel,
    getConfig: function () { return JSON.parse(JSON.stringify(cfg)); },
    getHistory: function () { return history.slice(); },
    getUnread: function () { return unread; },
    clearHistory: function () { history = []; unread = 0; save(HIST_KEY, history); updateBadge(); },
    hasNativeBridge: hasNativeBridge,
    TYPES: TYPES
  };
  if (typeof module !== 'undefined' && module.exports) module.exports = global.NbNotify;
  if (typeof document !== 'undefined') {
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', init);
    else init();
  }
})(typeof window !== 'undefined' ? window : globalThis);
