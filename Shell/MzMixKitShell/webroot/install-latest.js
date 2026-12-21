/* MzMixKit 一键装最新版（web-b127）
 * 逻辑与 iOS 端 UpdateInstaller 完全对齐：
 *  1) 从多个源依次 fetch apps.json，取 apps[0].versions[0] 最新版元信息；
 *  2) downloadURL 必须无查询串（侧载 scheme 会整串百分号编码，带 ? 会解析失败）；
 *  3) scheme 编码规则复刻 Swift 的 addingPercentEncoding(.alphanumerics)：只保留 A-Za-z0-9；
 *  4) 候选 sidestore://install?url= / altstore://install?url= / nsk-sign://web?url=，
 *     浏览器无法探测 canOpenURL，改为列出全部让用户点，或优先 sidestore。
 * 全局暴露 window.MzInstall，供控制台按钮与独立页共用。
 */
(function () {
  'use strict';

  var SOURCES = [
    'https://ghfast.top/https://raw.githubusercontent.com/gengsan/ninebottest/main/apps.json',
    'https://cdn.jsdelivr.net/gh/gengsan/ninebottest@main/apps.json',
    'https://raw.githubusercontent.com/gengsan/ninebottest/main/apps.json'
  ];
  var CACHE_KEY = 'mzmix.install.cache';
  var CACHE_TTL = 10 * 60 * 1000;

  // 复刻 Swift addingPercentEncoding(withAllowedCharacters: .alphanumerics)
  function alphaEncode(s) {
    return String(s).replace(/[^A-Za-z0-9]/g, function (c) {
      var h = c.charCodeAt(0).toString(16).toUpperCase();
      return '%' + (h.length === 1 ? '0' + h : h);
    });
  }

  function latestFrom(doc) {
    var app = doc && doc.apps && doc.apps[0];
    var v = app && app.versions && app.versions[0];
    if (!v || !v.downloadURL) return null;
    return {
      version: v.version || '',
      build: v.build || 0,
      date: v.date || '',
      size: v.size || 0,
      sha256: v.sha256 || '',
      notes: v.localizedDescription || '',
      downloadURL: v.downloadURL
    };
  }

  function readCache() {
    try {
      var c = JSON.parse(localStorage.getItem(CACHE_KEY) || 'null');
      if (c && c.info && Date.now() - c.t < CACHE_TTL) return c.info;
    } catch (e) {}
    return null;
  }
  function writeCache(info) {
    try { localStorage.setItem(CACHE_KEY, JSON.stringify({ t: Date.now(), info: info })); } catch (e) {}
  }

  function fetchJson(url, timeoutMs) {
    return new Promise(function (resolve, reject) {
      var done = false;
      var timer = setTimeout(function () { if (!done) { done = true; reject(new Error('timeout')); } }, timeoutMs || 8000);
      fetch(url, { cache: 'no-store' })
        .then(function (r) { if (!r.ok) throw new Error('HTTP ' + r.status); return r.json(); })
        .then(function (j) { if (!done) { done = true; clearTimeout(timer); resolve(j); } })
        .catch(function (e) { if (!done) { done = true; clearTimeout(timer); reject(e); } });
    });
  }

  function getLatest(force) {
    if (!force) {
      var cached = readCache();
      if (cached) return Promise.resolve(cached);
    }
    var i = 0;
    function next() {
      if (i >= SOURCES.length) return Promise.reject(new Error('所有更新源均不可达'));
      var src = SOURCES[i++];
      return fetchJson(src).then(function (doc) {
        var info = latestFrom(doc);
        if (!info) throw new Error('更新源格式无效');
        writeCache(info);
        return info;
      }).catch(function () { return next(); });
    }
    return next();
  }

  function schemes(info) {
    var enc = alphaEncode(info.downloadURL);
    return [
      { name: 'SideStore', url: 'sidestore://install?url=' + enc },
      { name: 'AltStore', url: 'altstore://install?url=' + enc },
      { name: '全能签', url: 'nsk-sign://web?url=' + enc }
    ];
  }

  // 打开指定安装器 scheme（由用户点选具体项）。
  function open(schemeUrl) {
    try { window.location.href = schemeUrl; return true; } catch (e) { return false; }
  }

  // 在控制台里弹出「装最新版」选择卡（不依赖独立页）。
  function openDialog() {
    var box = document.getElementById('mzInstallDialog');
    if (!box) {
      box = document.createElement('div');
      box.id = 'mzInstallDialog';
      box.style.cssText = 'position:fixed;inset:0;z-index:9999;background:#000a;display:flex;align-items:center;justify-content:center;padding:20px';
      box.innerHTML = '<div style="background:#121b26;border:1px solid #26374a;border-radius:16px;padding:20px;max-width:420px;width:100%;color:#e8eef7;font-size:14px;line-height:1.6">'
        + '<div style="font-size:16px;font-weight:600;margin-bottom:6px">安装 MzMixKit 最新版</div>'
        + '<div id="mzInsBody"><span>正在查询最新版本…</span></div>'
        + '<div id="mzInsBtns" style="display:none;margin-top:14px"></div>'
        + '<button id="mzInsClose" style="margin-top:16px;width:100%;padding:10px;border-radius:10px;border:1px solid #26374a;background:transparent;color:#94a3b8">关闭</button>'
        + '</div>';
      document.body.appendChild(box);
      box.addEventListener('click', function (e) { if (e.target === box) box.remove(); });
      document.getElementById('mzInsClose').onclick = function () { box.remove(); };
    }
    box.style.display = 'flex';
    var body = document.getElementById('mzInsBody');
    var btns = document.getElementById('mzInsBtns');
    body.innerHTML = '正在查询最新版本…';
    btns.style.display = 'none';
    getLatest(false).then(function (info) {
      body.innerHTML = '最新版本 <b style="color:#22d3ee">v' + info.version + ' · b' + info.build + '</b>'
        + '<div style="font-size:12px;opacity:.7;margin-top:4px">' + (info.date ? info.date.slice(0, 10) : '')
        + (info.size ? ' · ' + (info.size / 1048576).toFixed(2) + ' MB' : '') + '</div>'
        + '<div style="font-size:12px;opacity:.6;margin-top:8px">点下面按钮拉起手机上的侧载工具，自动下载并签名安装。</div>';
      var sc = schemes(info);
      btns.innerHTML = ''
        + '<a href="' + sc[0].url + '" style="display:block;text-align:center;padding:12px;margin:8px 0;border-radius:10px;text-decoration:none;border:1px solid #22d3ee;background:#0891b2;color:#fff;font-weight:600">用 SideStore 安装（推荐）</a>'
        + '<a href="' + sc[1].url + '" style="display:block;text-align:center;padding:12px;margin:8px 0;border-radius:10px;text-decoration:none;border:1px solid #22d3ee;background:transparent;color:#22d3ee">用 AltStore 安装</a>'
        + '<a href="' + sc[2].url + '" style="display:block;text-align:center;padding:12px;margin:8px 0;border-radius:10px;text-decoration:none;border:1px solid #22d3ee;background:transparent;color:#22d3ee">用全能签安装</a>';
      btns.style.display = '';
    }).catch(function () {
      body.innerHTML = '<span style="color:#f87171">无法获取最新版本信息，请稍后重试。</span>';
    });
  }

  // 自动给控制台顶栏的 #btnInstallLatest 绑定（若存在）。
  function bind() {
    var b = document.getElementById('btnInstallLatest');
    if (b) b.addEventListener('click', openDialog);
  }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', bind);
  else bind();

  window.MzInstall = {
    alphaEncode: alphaEncode,
    getLatest: getLatest,
    schemes: schemes,
    open: open,
    openDialog: openDialog,
    SOURCES: SOURCES
  };
})();
