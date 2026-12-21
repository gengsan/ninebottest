/* MzMixKit Web Console — 显示层（web-b121：复用 NinebotDash v1.6.6 20 套主题引擎
 * 改造：删除「工具/校准」「日志」标签页与投屏/全屏；仪表与要素卡由 NDashThemes 渲染，
 * 数据源仍是 NB 会话 cmd 0x01 遥测（同页 CustomEvent + localStorage 跨页桥接）。
 */
(function () {
  'use strict';
  var NP = window.NinebotDebugProtocol;
  var P = { hex: NP.hex, fromHex: NP.fromHex, decodeTire: NP.decodeTire };
  var DIS_BOARD = NP.CONST.DIS_BOARD_ID;
  var NT = window.NDashThemes;

  var $ = function (id) { return document.getElementById(id); };
  var nbState = 'off', connected = false, hasTeleData = false;

  // 遥测状态（字段与 nbdebug.js publishTele 对齐）
  var tele = {
    speed: 0, maxSpeed: 0, battery: null, reportedBattery: null, voltage: null, voltageAlt: null,
    power: 0, peakPower: 0, peakRegen: 0, longitudinalG: 0,
    range: null, sampleCount: 0, speedHistory: [], lastSpeedAt: 0,
    tireFront: null, tireRear: null, tireTempF: null, tireTempR: null, tireSrc: 'auto', tireUpdatedAt: 0,
    rangeCoarse: null, odometer: null, trip: null, ndashMaxSpeed: null, avgSpeed: null,
    bodyTemp: null, kers: null, errorCode: null, warnCode: null,
    statusWord: null, ctrlVoltage: null, gpsSpeed: null, gpsActive: false, gpsHeading: null,
    // b132：NinebotDash v1.6.7~v1.7.1 移植——车机真实档位 / 车辆锁车态 / 氮气 / 车机单程时长 / SN
    gear: null, gearRaw: null, vehicleLocked: null, vehiclePoweredOn: null,
    nos: null, ndashDurationSec: null, sn: null,
    rideStartAt: Date.now()
  };
  var tireMissCount = 0, tireCooldownUntil = 0, tireReadEnabled = false;

  function loadManualTire() {
    try {
      var t = JSON.parse(localStorage.getItem('mzmix.tire.manual') || 'null');
      if (t && isFinite(t.front) && isFinite(t.rear)) {
        tele.tireFront = t.front; tele.tireRear = t.rear;
        tele.tireTempF = isFinite(t.tempF) ? t.tempF : null;
        tele.tireTempR = isFinite(t.tempR) ? t.tempR : null;
        tele.tireSrc = 'manual';
      }
    } catch (e) {}
  }
  function fmtTire(v) { return (v === null || v === undefined) ? '--' : v.toFixed(2); }
  function fmtTireTemp(v) { return (v === null || v === undefined) ? '--' : Math.round(v) + '°'; }

  // ---- 轻量日志：不再有日志标签页，仅控制台留痕（NB 页签仍有独立上传器）----
  function log(msg, kind) {
    try { console.log('[MzMixKit][' + (kind || 'info') + '] ' + msg); } catch (e) {}
  }
  function toast(msg) {
    var t = $('toast'); if (!t) return;
    t.textContent = msg; t.classList.add('show');
    clearTimeout(t._timer); t._timer = setTimeout(function () { t.classList.remove('show'); }, 2600);
  }

  // ---- GPS 测速兜底 ----
  var gpsWatchId = null, gpsError = '';
  function updateGpsUI() {
    var b = $('btnGpsFallback');
    if (b) b.textContent = gpsWatchId !== null ? '✓ GPS 测速兜底已开启（点关闭）' : '启用 GPS 测速兜底';
    var s = $('gpsStatus');
    if (s) s.textContent = 'GPS：' + (gpsWatchId === null ? '未启用' :
      (tele.gpsSpeed === null ? (gpsError || '等待定位速度…') : tele.gpsSpeed.toFixed(1) + ' km/h'));
  }
  function startGpsFallback() {
    if (!navigator.geolocation || !navigator.geolocation.watchPosition) { toast('当前浏览器不支持定位 API'); return; }
    if (gpsWatchId !== null) {
      navigator.geolocation.clearWatch(gpsWatchId);
      gpsWatchId = null; tele.gpsActive = false; tele.gpsSpeed = null; gpsError = '';
      if (!connected && !demo) tele.speed = 0;
      updateGpsUI(); renderDash(); renderStats(); toast('GPS 测速兜底已关闭'); return;
    }
    gpsWatchId = navigator.geolocation.watchPosition(function (pos) {
      var v = pos.coords && pos.coords.speed;
      tele.gpsSpeed = (v === null || v === undefined || !isFinite(v)) ? null : Math.round(v * 3.6 * 10) / 10;
      var hd = pos.coords && pos.coords.heading;
      tele.gpsHeading = (hd === null || hd === undefined || !isFinite(hd)) ? null : Math.round(hd);
      tele.gpsActive = gpsWatchId !== null; gpsError = '';
      if (!connected && !demo) tele.speed = tele.gpsSpeed || 0;
      updateGpsUI(); renderDash(); renderStats();
    }, function (e) {
      gpsError = (e && e.message) ? e.message : '定位失败';
      updateGpsUI(); log('GPS 兜底定位失败：' + gpsError, 'warn');
    }, { enableHighAccuracy: true, maximumAge: 1000, timeout: 10000 });
    log('GPS 测速兜底已开启（只读取定位，不向 BLE 写帧）', 'info');
    toast('GPS 测速兜底已开启，请允许定位'); updateGpsUI();
  }

  var demo = false, demoTimer = null, uptime = 0;
  var theme = 'hyper', density = 'full';
  try { theme = localStorage.getItem('mzmix.ndash.theme') || 'hyper'; } catch (e) {}
  // web-b127：信息密度下拉已移除，固定「丰富」（忽略历史 localStorage 值）
  density = 'full';
  // b121：主题快捷切换条——白天/夜间一键（记忆各自主题）+ 最近使用 3 主题
  var dayTheme = 'daylight', nightTheme = 'hyper', recentThemes = [];
  try { dayTheme = localStorage.getItem('mzmix.ndash.dayTheme') || 'daylight'; } catch (e) {}
  try { nightTheme = localStorage.getItem('mzmix.ndash.nightTheme') || 'hyper'; } catch (e) {}
  try { recentThemes = JSON.parse(localStorage.getItem('mzmix.ndash.recent') || '[]'); } catch (e) { recentThemes = []; }
  if (!Array.isArray(recentThemes)) recentThemes = [];
  recentThemes = recentThemes.filter(function (id) { return typeof id === 'string'; });

  // 有效电压：0x33（保护板源）优先，回退 0xB1
  function effVoltage() { return tele.voltageAlt !== null ? tele.voltageAlt : tele.voltage; }
  function effVoltageTag() { return tele.voltageAlt !== null ? '0x33' : '0xB1'; }

  function setNbState(state) {
    nbState = state || 'off';
    connected = nbState === 'auth';
  }

  function onTelemetry(upd) {
    if (!upd || !upd.field) return;
    if (upd.invalid || (upd.value === null && upd.field !== 'tirePressure')) {
      log('遥测 ' + upd.field + ' 无效值已丢弃（raw=' + upd.raw + '）', 'warn');
      return;
    }
    var f = upd.field, v = upd.value;
    // b132：SN 随遥测帧带出——档位标签需按车型判定（Dz110P Mk2 用 C/F/x1/x2）
    if (upd.sn) tele.sn = upd.sn;
    if (f === 'speedKmh') {
      var now = Date.now(), dt = tele.lastSpeedAt ? (now - tele.lastSpeedAt) / 1000 : 0;
      // 纵向 G 值：Δv(m/s)/Δt/9.81，仅取合理刷新间隔
      if (dt >= 0.08 && dt <= 2) {
        var g = ((v - tele.speed) / 3.6) / dt / 9.81;
        tele.longitudinalG = Math.max(-1.2, Math.min(1.2, Math.round(g * 100) / 100));
      }
      tele.lastSpeedAt = now;
      tele.speed = v; tele.maxSpeed = Math.max(tele.maxSpeed, v);
      tele.speedHistory.push(v); if (tele.speedHistory.length > 60) tele.speedHistory.shift();
      if (uptime > 0.5) tele.trip = (tele.trip || 0) + v / 3600 * Math.min(dt || 0, 2);
      // b132：均速优先用车机单程均速（0x27），车机没回时退回本地累计行程 / 骑行时长
      if (tele.avgSpeedFromCar !== true) {
        var rideH = (Date.now() - tele.rideStartAt) / 3600000;
        if (rideH > 0.002) tele.avgSpeed = Math.round((tele.trip || 0) / rideH * 10) / 10;
      }
    } else if (f === 'batteryPercent') {
      tele.reportedBattery = v; tele.battery = v;
    } else if (f === 'voltage') tele.voltage = v;
    else if (f === 'voltageAlt') {
      tele.voltageAlt = v;
      if (tele.voltage !== null && Math.abs(v - tele.voltage) > 1)
        log('电压源对照：0x33=' + v.toFixed(1) + 'V vs 0xB1=' + tele.voltage.toFixed(1) + 'V，显示采用 0x33', 'hit');
    }
    else if (f === 'powerWatts') {
      tele.power = v;
      if (v > tele.peakPower) tele.peakPower = Math.round(v);
      if (v < tele.peakRegen) tele.peakRegen = Math.round(v);
    }
    else if (f === 'rangeKm') tele.range = v;
    else if (f === 'tirePressure') {
      if (upd.tireEmpty) {
        tireMissCount++;
        if (tireMissCount >= 3 && tireReadEnabled) {
          tireReadEnabled = false; tireCooldownUntil = Date.now() + 10 * 60 * 1000; tireMissCount = 0;
          log('0x8A 连续 3 次无有效胎压，已自动退避 10 分钟', 'warn');
        }
      } else if (upd.tire && (upd.tire.frontBar !== null || upd.tire.rearBar !== null)) {
        tireMissCount = 0;
        tele.tireFront = upd.tire.frontBar; tele.tireRear = upd.tire.rearBar;
        tele.tireTempF = upd.tire.frontTemp; tele.tireTempR = upd.tire.rearTemp;
        tele.tireSrc = 'auto'; tele.tireUpdatedAt = Date.now();
        log('胎压解码：前 ' + fmtTire(tele.tireFront) + ' / 后 ' + fmtTire(tele.tireRear) + ' bar', 'hit');
      }
    }
    else if (f === 'rangeCoarseKm') tele.rangeCoarse = v;
    else if (f === 'odometerKm' || f === 'odometer') tele.odometer = v;
    else if (f === 'tripKm') tele.trip = v;
    else if (f === 'maxSpeed') tele.ndashMaxSpeed = v;
    else if (f === 'avgSpeed') tele.avgSpeed = v;
    else if (f === 'bodyTemp') tele.bodyTemp = v;
    else if (f === 'kers') tele.kers = v;
    else if (f === 'errorCode') tele.errorCode = v;
    else if (f === 'warnCode') tele.warnCode = v;
    else if (f === 'statusWord') tele.statusWord = v;
    else if (f === 'ctrlVoltage') tele.ctrlVoltage = v;
    // ===== b132：NinebotDash v1.6.7~v1.7.1 新增点位 =====
    // 车机单程极速（0x24）——与本地会话峰值 tele.maxSpeed 分开，仪表「极速」优先用车机值
    else if (f === 'tripMaxSpeed') { tele.ndashMaxSpeed = v; tele.maxSpeedFromCar = true; }
    // 车机单程均速（0x27）——优先于本地累计均速
    else if (f === 'tripAvgSpeed') { tele.avgSpeed = v; tele.avgSpeedFromCar = true; }
    // 车机单程运行时长（0xBA，单位秒）
    else if (f === 'tripDurationSec') tele.ndashDurationSec = v;
    // 实时档位（0x09）——按车型标签解码（Dz110P Mk2 = C/F/x1/x2，其余 D/S/X1/X2）
    else if (f === 'gearRaw') {
      tele.gearRaw = v;
      var gl = NP.decodeGear(v, tele.sn || '');
      if (gl) tele.gear = gl;
    }
    // 车辆锁车/开机态（0xB2 bit1）——NinebotDash v1.7.1：开机判定首选源，
    // 仅在 0xB2 从未成功时才回退 VCU 0x09:0x03，避免 0x03 误判开机。
    else if (f === 'disStatus') {
      tele.vehicleLocked = (v & 0x0002) !== 0;
      tele.vehiclePoweredOn = !tele.vehicleLocked;
      tele.disStatusSupported = true;
    }
    // 氮气（0x5E 低字节 nos_value 0..100）
    else if (f === 'nos') tele.nos = v;
    renderDash(); renderStats();
  }

  // ---- NB 桥接：CustomEvent 同页 + storage 跨页 ----
  function onNbTele(d) {
    if (!d || !d.field) return;
    hasTeleData = true;
    if (d.field === 'tirePressure') {
      if (d.tireEmpty) onTelemetry({ field: 'tirePressure', tireEmpty: true, value: null });
      else if (d.tire) onTelemetry({ field: 'tirePressure', tire: d.tire, value: d.tire.frontBar });
      return;
    }
    onTelemetry({ field: d.field, value: d.value, raw: d.raw, board: DIS_BOARD });
  }
  function onNbState(s) { setNbState(s && s.state ? s.state : 'off'); }
  function subscribeNbBridge() {
    window.addEventListener('mzmix-nb-tele', function (e) { onNbTele(e.detail); });
    window.addEventListener('storage', function (e) {
      if (e.key === 'mzmix.nb.tele') { try { onNbTele(JSON.parse(e.newValue || 'null')); } catch (err) {} }
      else if (e.key === 'mzmix.nb.state') { try { onNbState(JSON.parse(e.newValue || 'null')); } catch (err) {} }
    });
  }
  function mirrorNbState() {
    try { onNbState(JSON.parse(localStorage.getItem('mzmix.nb.state') || 'null')); }
    catch (e) { setNbState('off'); }
  }

  // ---- 模拟骑行 ----
  // b115：仪表信息层约 20 个字段，启动时一次性种子填充全套要素，运行中联动更新，
  // 让模拟骑行的仪表所有格子都有自洽的真实感数值（不再大片 --）。
  function seedDemoTelemetry() {
    tele.battery = 88; tele.reportedBattery = 88;
    tele.voltage = 67.2; tele.voltageAlt = 66.8; tele.ctrlVoltage = 12.1;
    tele.power = 0; tele.peakPower = 0; tele.peakRegen = 0; tele.longitudinalG = 0;
    tele.range = 32; tele.rangeCoarse = 35; tele.trip = 0; tele.odometer = 1286.4;
    tele.avgSpeed = 0; tele.ndashMaxSpeed = 45; tele.kers = 2;
    tele.bodyTemp = 34; tele.errorCode = 0; tele.warnCode = 0; tele.statusWord = 0;
    tele.tireFront = 2.4; tele.tireRear = 2.35; tele.tireTempF = 28; tele.tireTempR = 29;
    tele.tireSrc = 'demo'; tele.tireUpdatedAt = Date.now();
    tele.gpsHeading = 0; tele.speedHistory = [];
    tele.rideStartAt = Date.now(); tele.lastSpeedAt = 0; tele.sampleCount = 0;
    tele.maxSpeed = 0; tele.speed = 0;
  }
  function toggleDemo() {
    demo = !demo;
    $('btnDemo').textContent = demo ? '■ 停止模拟' : '▶ 模拟骑行';
    if (demo) {
      log('模拟骑行启动（全要素模拟数据已装载）', 'info');
      seedDemoTelemetry();
      demoTimer = setInterval(function () {
        var prev = tele.speed;
        tele.speed = Math.max(0, Math.min(45, tele.speed + (Math.random() - 0.45) * 4));
        tele.maxSpeed = Math.max(tele.maxSpeed, tele.speed);
        // b117：模拟骑行也要滚动写入速度历史，否则横屏速度趋势线一直是空的
        tele.speedHistory.push(tele.speed);
        if (tele.speedHistory.length > 60) tele.speedHistory.shift();
        tele.power = Math.round(tele.speed * 12 + (Math.random() - 0.5) * 60);
        tele.peakPower = Math.max(tele.peakPower, tele.power);
        tele.peakRegen = Math.min(tele.peakRegen, tele.power);
        // 纵向 G：Δv(m/s)/Δt/9.81（Δt=0.5s），与实车 onTelemetry 同口径
        var g = ((tele.speed - prev) / 3.6) / 0.5 / 9.81;
        tele.longitudinalG = Math.max(-1.2, Math.min(1.2, Math.round(g * 100) / 100));
        // 里程/均速/续航/电量随骑行自洽缓变
        // b119 修复：所有写入必须舍入——88 - trip*0.45 这类运算会产生 87.99998031967249
        // 的浮点垃圾，要素卡宽度不够被裁切后变成"27205473"式的乱码长数字（用户截图复现实锤）
        tele.trip = Math.round(((tele.trip || 0) + tele.speed / 3600 * 0.5) * 100) / 100;
        tele.odometer = Math.round(((tele.odometer || 0) + tele.speed / 3600 * 0.5) * 100) / 100;
        var rideH = (Date.now() - tele.rideStartAt) / 3600000;
        if (rideH > 0.002) tele.avgSpeed = Math.round(tele.trip / rideH * 10) / 10;
        tele.range = Math.max(0, Math.round((32 - tele.trip * 1.1) * 10) / 10);
        tele.battery = Math.max(1, Math.round(88 - tele.trip * 0.45));
        tele.voltage = Math.round((60 + tele.battery * 0.084) * 10) / 10;
        tele.voltageAlt = Math.round((tele.voltage - 0.4) * 10) / 10;
        tele.gpsHeading = Math.round((tele.gpsHeading + 3 + Math.random() * 6) % 360);
        tele.sampleCount++;
        renderDash(); renderStats();
      }, 500);
    } else { clearInterval(demoTimer); log('模拟骑行停止', 'info'); }
  }

  // ---- 仪表渲染：委托 NDashThemes 主题引擎 ----
  // b116：手机竖屏把画布切成竖屏尺寸，CSS 宽度 100% 显示，避免 848×480 缩到 0.46 倍字糊。
  // b118：针对 iPhone 16 Pro Max(440pt)/15·14 Pro Max(430pt) 等大屏竖屏机改用 440×760 紧凑画布，
  // 让整张仪表在 Safari 可视区内一屏看全（原 420×900 缩放后约 819px 高，加顶部元素需滚动）；
  // 小屏竖屏机(<400pt)保持 420×900。信息层按 H 比例自适应，两档都不重叠。
  function renderDash() {
    var c = $('dashCanvas'); if (!c || !NT) return;
    var portrait = (window.innerWidth < 720 && window.innerHeight > window.innerWidth * 1.05);
    var bigPhone = portrait && window.innerWidth >= 400;
    var targetW = portrait ? (bigPhone ? 440 : 420) : 848;
    var targetH = portrait ? (bigPhone ? 760 : 900) : 480;
    if (c.width !== targetW || c.height !== targetH) { c.width = targetW; c.height = targetH; }
    var ctx = c.getContext('2d'), W = c.width, H = c.height;
    var hasData = tele.speed > 0 || effVoltage() !== null || tele.battery !== null;
    // b132：续航口径——「精准」= 0xAF（动态精准），「常规」= 0x25（标准预估）。
    // 两个寄存器都常读，按用户选择展示；所选口径无值时回退另一个。
    var rangeMode = localStorage.getItem('mzmix.nb.rangemode') || 'precise';
    var rangeVal = rangeMode === 'standard'
      ? (tele.rangeCoarse !== null && tele.rangeCoarse !== undefined ? tele.rangeCoarse : tele.range)
      : (tele.range !== null && tele.range !== undefined ? tele.range : tele.rangeCoarse);
    // b132：极速优先用车机单程极速（0x24），无值时用本地会话峰值；时长同理优先车机单程时长（0xBA）
    var maxSpeedShown = (tele.ndashMaxSpeed !== null && tele.ndashMaxSpeed !== undefined && tele.ndashMaxSpeed > 0)
      ? tele.ndashMaxSpeed : tele.maxSpeed;
    var durationShown = (tele.ndashDurationSec !== null && tele.ndashDurationSec !== undefined)
      ? tele.ndashDurationSec : (Date.now() - tele.rideStartAt) / 1000;
    var d = {
      portrait: portrait,
      speed: tele.speed, maxSpeed: maxSpeedShown, battery: tele.battery,
      voltage: effVoltage(), power: tele.power, range: rangeVal, trip: tele.trip,
      odometer: tele.odometer, avgSpeed: tele.avgSpeed, kers: tele.kers,
      peakPower: tele.peakPower, peakRegen: tele.peakRegen, longitudinalG: tele.longitudinalG,
      speedHistory: tele.speedHistory,
      tireFront: tele.tireFront, tireRear: tele.tireRear,
      tireTempF: tele.tireTempF, tireTempR: tele.tireTempR,
      gpsActive: tele.gpsActive, gpsSpeed: tele.gpsSpeed, gpsHeading: tele.gpsHeading,
      durationSec: durationShown,
      // b132：车机实时档位（0x09）、车辆锁车态（0xB2）、氮气（0x5E）
      gear: tele.gear, locked: tele.vehicleLocked, nos: tele.nos,
      rangeMode: rangeMode,
      connected: connected, demo: demo, density: density, hasData: hasData,
      voltageAlt: tele.voltageAlt, ctrlVoltage: tele.ctrlVoltage, bodyTemp: tele.bodyTemp,
      errorCode: tele.errorCode, warnCode: tele.warnCode,
      clock: new Date().toLocaleTimeString('zh-CN', { hour: '2-digit', minute: '2-digit', hour12: false }),
      clockSec: new Date().toLocaleTimeString('zh-CN', { hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false }),
      t: Date.now() / 1000
    };
    NT.render(ctx, W, H, theme, d);
  }

  function renderStats() {
    // web-b125：原 8 张 stat-cards 已删除（与仪表 drawInfoLayer 重复），保留下方 ndashInfo 主题说明更新
    var ni = $('ndashInfo');
    if (ni) {
      var parts = [];
      if ($('ndashFull') && $('ndashFull').checked) {
        parts.push('全要素遥测：已开启');
        if (tele.odometer !== null) parts.push('总里程 ' + tele.odometer.toFixed(1) + ' km');
        if (tele.trip !== null) parts.push('单程 ' + tele.trip.toFixed(1) + ' km');
        if (tele.avgSpeed !== null) parts.push('均速 ' + tele.avgSpeed.toFixed(1));
        if (tele.bodyTemp !== null) parts.push('车温 ' + tele.bodyTemp + '℃');
        if (tele.kers !== null) parts.push('KERS ' + tele.kers);
        if (tele.errorCode !== null || tele.warnCode !== null) parts.push('码 ' + (tele.errorCode || 0) + '/' + (tele.warnCode || 0));
      } else parts.push('全要素遥测：关闭');
      if (gpsWatchId !== null) parts.push('GPS ' + (tele.gpsSpeed === null ? '等待' : tele.gpsSpeed.toFixed(1) + ' km/h'));
      ni.textContent = 'NinebotDash 主题仪表 · ' + (NT && NT.byId[theme] ? NT.byId[theme].name : theme) + ' · ' + parts.join(' · ');
    }
  }

  // ---- 事件绑定 ----
  document.addEventListener('DOMContentLoaded', function () {
    loadManualTire();
    subscribeNbBridge();

    // web-b127：主题/密度下拉已移除——主题切换走缩略图墙与白天/夜间快捷，密度固定「丰富」
    // b121：主题快捷切换条渲染与事件
    function pushRecent(id) {
      var i = recentThemes.indexOf(id);
      if (i >= 0) recentThemes.splice(i, 1);
      recentThemes.unshift(id);
      if (recentThemes.length > 3) recentThemes.length = 3;
      try { localStorage.setItem('mzmix.ndash.recent', JSON.stringify(recentThemes)); } catch (e) {}
    }
    function renderQuick() {
      var wrap = $('tqRecent'); if (!wrap) return;
      wrap.innerHTML = '';
      var valid = recentThemes.filter(function (id) { return NT && NT.byId[id]; });
      for (var i = 0; i < valid.length; i++) {
        (function (id) {
          var t = NT.byId[id];
          var b = document.createElement('button');
          b.type = 'button';
          b.className = 'tq-chip' + (id === theme ? ' active' : '');
          b.textContent = t.name;
          b.title = (t.light ? '浅色' : '深色') + ' · ' + t.en;
          b.addEventListener('click', function () { applyTheme(id); });
          wrap.appendChild(b);
        })(valid[i]);
      }
      wrap.style.display = valid.length ? '' : 'none';
    }
    function applyTheme(id) {
      if (!NT || !NT.byId[id]) return;
      theme = id;
      try { localStorage.setItem('mzmix.ndash.theme', id); } catch (e) {}
      if (NT.byId[id].light) { dayTheme = id; try { localStorage.setItem('mzmix.ndash.dayTheme', id); } catch (e) {} }
      else { nightTheme = id; try { localStorage.setItem('mzmix.ndash.nightTheme', id); } catch (e) {} }
      pushRecent(id);
      renderDash(); renderStats(); renderQuick();
      buildThemeThumbs(); // web-b125：刷新缩略图选中态
    }
    var tqDay = $('tqDay'), tqNight = $('tqNight');
    if (tqDay) tqDay.addEventListener('click', function () { applyTheme(dayTheme); });
    if (tqNight) tqNight.addEventListener('click', function () { applyTheme(nightTheme); });
    // web-b125：主题缩略图墙——静态样例数据每主题渲染一次（120×68 ≈ 848:480 缩比），
    // 一眼对比 20 套主题观感，点图即切换。仅初始化渲染一次，不参与动画循环（不增加耗电）。
    // web-b128 修复：主题主视觉的字号/坐标是按 848×480 主画布设计的绝对像素（速度数字 116~168px），
    // 直接在 120×68 小画布上渲染会变成"速度数字占满整张缩略图"。改为先在 848×480 离屏画布
    // 按原尺寸渲染一帧，再 drawImage 等比缩小到 120×68——缩略图与主仪表观感完全一致。
    function buildThemeThumbs() {
      var wrap = $('themeThumbs'); if (!wrap || !NT) return;
      wrap.innerHTML = '';
      var sample = {
        speed: 32, maxSpeed: 45, battery: 68, voltage: 70.7, power: 620,
        range: 32, trip: 12.3, odometer: 1286.4, avgSpeed: 19.5,
        peakPower: 980, peakRegen: -240, longitudinalG: 0.12,
        speedHistory: [8, 14, 22, 30, 26, 34, 32, 28, 36, 40, 32, 24, 18, 26, 32],
        tireFront: 2.4, tireRear: 2.35, tireTempF: 31, tireTempR: 33,
        durationSec: 1420, connected: true, demo: false, density: 'standard',
        clockSec: '12:00:00', t: 0
      };
      var off = document.createElement('canvas');
      off.width = 848; off.height = 480;
      var offCtx = off.getContext('2d');
      NT.THEMES.forEach(function (t) {
        var item = document.createElement('button');
        item.type = 'button';
        item.className = 'tt-item' + (t.id === theme ? ' active' : '');
        item.title = t.name + ' · ' + t.en;
        var cv = document.createElement('canvas');
        cv.width = 120; cv.height = 68;
        try {
          NT.render(offCtx, 848, 480, t.id, sample);
          cv.getContext('2d').drawImage(off, 0, 0, 848, 480, 0, 0, 120, 68);
        } catch (e) {}
        var cap = document.createElement('span');
        cap.className = 'tt-name';
        cap.textContent = t.name;
        item.appendChild(cv); item.appendChild(cap);
        item.addEventListener('click', function () { applyTheme(t.id); });
        wrap.appendChild(item);
      });
    }
    // 初始 recent 至少含当前主题
    if (recentThemes.indexOf(theme) < 0) pushRecent(theme);
    renderQuick();
    // web-b125：主题缩略图——每个主题用静态样例数据渲染一次小画布，点缩略图即切换
    buildThemeThumbs();
    // web-b127：密度下拉已删，density 固定 'full'，无持久化读取

    // 全要素遥测 + GPS 兜底
    var ndFull = $('ndashFull');
    if (ndFull) {
      ndFull.checked = localStorage.getItem('mzmix.ndashfull') === '1';
      ndFull.addEventListener('change', function () {
        localStorage.setItem('mzmix.ndashfull', this.checked ? '1' : '0');
        log('NinebotDash 全要素遥测已' + (this.checked ? '开启' : '关闭'), 'info');
        renderStats();
      });
    }
    if ($('btnGpsFallback')) $('btnGpsFallback').addEventListener('click', startGpsFallback);
    updateGpsUI();

    // b132：续航口径切换（0xAF 动态精准 / 0x25 标准预估）——两个寄存器都常读，按选择展示
    var rMode = localStorage.getItem('mzmix.nb.rangemode') || 'precise';
    ['rangeModePrecise', 'rangeModeStandard'].forEach(function (id) {
      var el = $(id); if (!el) return;
      el.checked = (id === 'rangeModePrecise') ? (rMode === 'precise') : (rMode === 'standard');
      el.addEventListener('change', function () {
        if (!this.checked) return;
        var mode = this.value || (this.id === 'rangeModeStandard' ? 'standard' : 'precise');
        localStorage.setItem('mzmix.nb.rangemode', mode);
        log('续航口径切换为「' + (mode === 'standard' ? '常规 0x25' : '精准 0xAF') + '」', 'info');
        renderDash(); renderStats();
      });
    });

    // web-b126：模拟骑行按钮恢复（b125 误删——用户只要求去掉顶部文字提示，底部按钮保留）
    if ($('btnDemo')) $('btnDemo').addEventListener('click', toggleDemo);
    mirrorNbState(); renderDash(); renderStats();

    setInterval(function () { uptime += 1; if (document.hidden) return; if (connected || demo) renderStats(); }, 1000);
    // b116：横竖屏切换时按新方向重设画布并重绘（手机支架竖屏 ↔ 横屏）
    var onOrient = function () { renderDash(); };
    window.addEventListener('resize', onOrient);
    window.addEventListener('orientationchange', function () { setTimeout(onOrient, 150); });
    // web-b125 耗电优化：主题仪表动画限帧到 ~24fps + 页面不可见时完全暂停。
    // 原实现每帧（60fps）全量重绘 848x480 canvas，是手机耗电大头；流光/脉冲 24fps 肉眼无差。
    var lastDashFrame = 0, DASH_FRAME_MS = 42;
    function dashFrame(ts) {
      requestAnimationFrame(dashFrame);
      if (document.hidden) return;                       // 切后台/锁屏：不重绘
      if (ts - lastDashFrame < DASH_FRAME_MS) return;     // 限帧
      lastDashFrame = ts;
      if ($('view-nbdebug') && $('view-nbdebug').classList.contains('active')) renderDash();
    }
    requestAnimationFrame(dashFrame);
    // 回到前台立即补一帧，避免后台期间画面停滞
    document.addEventListener('visibilitychange', function () { if (!document.hidden) { lastDashFrame = 0; renderDash(); } });
    log('控制台就绪 web-b128：顶栏单行省略+设备卡紧凑化；竖屏侧卡 NaN 修复并改为贴顶贴底分布；格子/迷你卡数值自适应缩字（总里程大数字）；缩略图改 848×480 离屏渲染等比缩小（速度数字不再占满）。', 'info');
  });
})();
