/* ndash-themes.js — NinebotDash 主题引擎（Canvas2D Web 移植）
 * 主题清单/配色/构图取自 zyfzsi/NinebotDash v1.6.6 (GPL-3.0) GeneratedThemeRegistry.swift
 * 与原项目 Swift CoreGraphics 实现不同，这里用 Canvas2D 复刻各主题的设计语言（配色/构图/关键元素），
 * 数据由 MzMixKit NB 会话遥测驱动。20 套主题：14 官方 + 6 社区。
 * 信息层（drawInfoLayer）与原版对齐：每套主题统一显示 顶部状态栏 + 左右信息卡 + 速度趋势 + 电量/胎压胎温，
 * 覆盖车速/极速/均速/里程/续航/功率/峰值功率/回收峰值/纵向G/电压/电量/罗盘/时长/胎温等要素。
 * 版本 web-b121。
 */
(function () {
  'use strict';

  // ---------- 颜色工具 ----------
  function rgbOf(hex) {
    if (typeof hex !== 'string') return [255, 255, 255];
    if (hex.charAt(0) !== '#') {
      var m = /rgba?\((\d+)[,\s]+(\d+)[,\s]+(\d+)/.exec(hex);
      return m ? [+m[1], +m[2], +m[3]] : [255, 255, 255];
    }
    var h = hex.slice(1);
    if (h.length === 3) h = h.charAt(0) + h.charAt(0) + h.charAt(1) + h.charAt(1) + h.charAt(2) + h.charAt(2);
    return [parseInt(h.slice(0, 2), 16) || 0, parseInt(h.slice(2, 4), 16) || 0, parseInt(h.slice(4, 6), 16) || 0];
  }
  function hx(n) { n = Math.max(0, Math.min(255, Math.round(n))); return ('0' + n.toString(16)).slice(-2); }
  function rgba(hex, a) { var c = rgbOf(hex); return 'rgba(' + c[0] + ',' + c[1] + ',' + c[2] + ',' + a + ')'; }
  function mix(a, b, t) { var x = rgbOf(a), y = rgbOf(b); return '#' + hx(x[0] + (y[0] - x[0]) * t) + hx(x[1] + (y[1] - x[1]) * t) + hx(x[2] + (y[2] - x[2]) * t); }

  // ---------- 通用绘制原语 ----------
  function txt(ctx, s, x, y, font, color, align, glow) {
    ctx.font = font; ctx.textAlign = align || 'center'; ctx.fillStyle = color;
    if (glow) { ctx.shadowColor = glow; ctx.shadowBlur = 14; }
    ctx.fillText(s, x, y); if (glow) ctx.shadowBlur = 0;
  }
  function roundRect(ctx, x, y, w, h, r) {
    r = Math.min(r, w / 2, h / 2);
    ctx.beginPath(); ctx.moveTo(x + r, y); ctx.arcTo(x + w, y, x + w, y + h, r);
    ctx.arcTo(x + w, y + h, x, y + h, r); ctx.arcTo(x, y + h, x, y, r); ctx.arcTo(x, y, x + w, y, r); ctx.closePath();
  }
  // 分段环：a0 起、span 扫，segs 段，按 frac 点亮，color(i,frac) 返回色
  function arcSeg(ctx, cx, cy, r, a0, span, segs, frac, width, colorFn, gap) {
    gap = gap === undefined ? 0.02 : gap;
    ctx.lineCap = 'round'; ctx.lineWidth = width;
    var step = span / segs, lit = frac > 0 ? Math.max(1, Math.ceil(frac * segs)) : 0;
    for (var i = 0; i < segs; i++) {
      var on = i < lit, col = colorFn(i, i / segs, on);
      ctx.strokeStyle = col;
      ctx.beginPath(); ctx.arc(cx, cy, r, a0 + i * step + gap, a0 + (i + 1) * step - gap); ctx.stroke();
    }
  }
  function linear(ctx, x0, y0, x1, y1, stops) {
    var g = ctx.createLinearGradient(x0, y0, x1, y1);
    for (var i = 0; i < stops.length; i++) g.addColorStop(stops[i][0], stops[i][1]);
    return g;
  }
  function radial(ctx, cx, cy, r0, r1, stops) {
    var g = ctx.createRadialGradient(cx, cy, r0, cx, cy, r1);
    for (var i = 0; i < stops.length; i++) g.addColorStop(stops[i][0], stops[i][1]);
    return g;
  }
  function num(v, d) { return (v === null || v === undefined || !isFinite(v)) ? '--' : (d ? Number(v).toFixed(d) : String(Math.round(v))); }
  // web-b128：数值自适应缩字——总里程等大数字（如 12345.6 km）右对齐时按可用宽度逐步缩小字号，
  // 避免溢出格子/迷你卡与左侧标签叠字。返回实际用的字号。
  function fitTxt(ctx, s, x, y, maxW, weight, baseSize, family, color, align, glow) {
    var size = baseSize, spec;
    for (;;) {
      spec = weight + ' ' + size + 'px ' + family;
      ctx.font = spec;
      if (size <= 9 || ctx.measureText(s).width <= maxW) break;
      size -= 1;
    }
    txt(ctx, s, x, y, spec, color, align, glow);
    return size;
  }
  function compassLabel(deg) {
    if (deg === null || deg === undefined || !isFinite(deg)) return '--';
    var dirs = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'];
    var n = ((deg % 360) + 360) % 360;
    return dirs[Math.round(n / 45) % 8];
  }
  function fmtDur(sec) {
    if (!isFinite(sec) || sec < 0) return '--:--';
    var t = Math.floor(sec), h = Math.floor(t / 3600), m = Math.floor((t % 3600) / 60), s = t % 60;
    if (h > 0) return h + ':' + ('0' + m).slice(-2) + ':' + ('0' + s).slice(-2);
    return ('0' + m).slice(-2) + ':' + ('0' + s).slice(-2);
  }
  function fmtG(g) {
    if (g === null || g === undefined || !isFinite(g)) return '0.00 G';
    var a = Math.abs(g) < 0.03 ? '0.00' : (g > 0 ? '+' : '') + g.toFixed(2);
    return a + ' G';
  }

  // ---------- 主题注册表（20 套，源：NinebotDash v1.6.6） ----------
  var THEMES = [
    { id: 'cyber', name: '运动霓虹', en: 'Cyber Sport', tier: 'official', author: '@Fancy', tags: '霓虹·竞速', light: false, palette: ['#00e5ff', '#a855f7', '#ec4899'] },
    { id: 'track', name: '赛道遥测', en: 'Track Telemetry', tier: 'official', author: '@Fancy', tags: '赛道·横条', light: false, palette: ['#f43f5e', '#fbbf24', '#22d3ee'] },
    { id: 'daylight', name: '极简高亮', en: 'Daylight Clean', tier: 'official', author: '@Fancy', tags: '白底·强光', light: true, palette: ['#111827', '#dc2626', '#2563eb'] },
    { id: 'motosport', name: 'Moto Sport', en: 'Moto Sport', tier: 'official', author: '@Fancy', tags: '机车·TFT', light: false, palette: ['#f97316', '#ef4444', '#facc15'] },
    { id: 'hyper', name: '超维引擎', en: 'Hyperdrive', tier: 'official', author: '@Fancy', tags: '科幻·反应堆', light: false, palette: ['#00ecff', '#8a5cff', '#ff2eb0'] },
    { id: 'firefly', name: '流萤·萨姆', en: 'Firefly Sam', tier: 'official', author: '@Fancy', tags: '二次元·光翼', light: false, palette: ['#22d3ee', '#a3e635', '#f0abfc'] },
    { id: 'blade', name: '锋线竞速', en: 'Blade Sport', tier: 'official', author: '@Fancy', tags: '橙黑·折线', light: false, palette: ['#fb923c', '#f43f5e', '#fbbf24'] },
    { id: 'kinetik', name: '动能竞速', en: 'Kinetik Race', tier: 'official', author: '@Fancy', tags: '红白·功率环', light: false, palette: ['#ef4444', '#f8fafc', '#fca5a5'] },
    { id: 'cockpit', name: '超跑座舱', en: 'Virtual Cockpit', tier: 'official', author: '@Fancy', tags: '机械·红针', light: false, palette: ['#e2e8f0', '#ef4444', '#38bdf8'] },
    { id: 'navhud', name: '战机导航', en: 'Nav HUD', tier: 'official', author: '@Fancy', tags: 'HUD·导航', light: false, palette: ['#38bdf8', '#22d3ee', '#f8fafc'] },
    { id: 'warp', name: '曲速穿梭', en: 'Warp Tunnel', tier: 'official', author: '@Fancy', tags: '科幻·隧道', light: false, palette: ['#818cf8', '#22d3ee', '#f0abfc'] },
    { id: 'apex', name: '钛曜巨盘', en: 'Apex Dial', tier: 'official', author: '@Fancy', tags: '极简·大盘', light: true, palette: ['#1c1917', '#dc2626', '#6b7280'] },
    { id: 'aurorachord', name: '极光弦澜', en: 'Aurora Chord', tier: 'official', author: '@Fancy', tags: '极简·光幕', light: false, palette: ['#5eead4', '#a78bfa', '#f0abfc'] },
    { id: 'puremap', name: '全屏地图', en: 'Pure Map', tier: 'official', author: '@Fancy', tags: '导航·地图', light: true, palette: ['#1d4ed8', '#dc2626', '#334155'] },
    { id: 'windline', name: '风切线', en: 'Windline', tier: 'community', author: 'cixiangtao', tags: '赛道·弯线', light: false, palette: ['#6366f1', '#f43f5e', '#e0e7ff'] },
    { id: 'orbitalpost', name: '星轨邮局', en: 'Orbital Post', tier: 'community', author: 'cixiangtao', tags: '星河·月牙', light: false, palette: ['#60a5fa', '#f472b6', '#fde68a'] },
    { id: 'moon', name: '月球', en: 'Moon', tier: 'community', author: '@shaun071212-cell', tags: '月面·光环', light: false, palette: ['#38bdf8', '#fb923c', '#4ade80'] },
    { id: 'lightdots', name: '光点', en: 'Light Dots', tier: 'community', author: '@shaun071212-cell', tags: '点阵·脉冲', light: false, palette: ['#fbbf24', '#fde68a', '#f59e0b'] },
    { id: 'pocketarcade', name: '掌上街机', en: 'Pocket Arcade', tier: 'community', author: 'cixiangtao', tags: '街机·像素', light: false, palette: ['#fb923c', '#facc15', '#fef08a'] },
    { id: 'coinop', name: '投币乐园', en: 'Coin Op', tier: 'community', author: 'cixiangtao', tags: '街机·棋盘', light: false, palette: ['#c084fc', '#f43f5e', '#fbbf24'] }
  ];
  var byId = {};
  THEMES.forEach(function (t) { byId[t.id] = t; });

  // ============================================================
  //  统一信息层：与原版对齐，20 套主题共用，补齐所有遥测要素
  // ============================================================
  function infoCard(ctx, x, y, w, h, bg, border) {
    ctx.fillStyle = bg; roundRect(ctx, x, y, w, h, 10); ctx.fill();
    ctx.strokeStyle = border; ctx.lineWidth = 1; ctx.stroke();
  }
  function infoRows(ctx, x, y, w, rh, rows, muted) {
    for (var i = 0; i < rows.length; i++) {
      var ry = y + 15 + i * rh;
      txt(ctx, rows[i][0], x + 12, ry, '600 11px ui-sans-serif,system-ui,sans-serif', muted, 'left');
      txt(ctx, rows[i][1], x + w - 12, ry, '700 15px ui-monospace,monospace', rows[i][2], 'right');
    }
  }
  function sparkline(ctx, x, y, w, h, hist, color, labelColor) {
    if (!hist || hist.length < 2) return;
    ctx.fillStyle = 'rgba(120,140,170,0.10)'; roundRect(ctx, x, y, w, h, 8); ctx.fill();
    txt(ctx, '速度趋势', x + 10, y + 14, '600 10px ui-sans-serif,system-ui,sans-serif', labelColor, 'left');
    var max = 1, i;
    for (i = 0; i < hist.length; i++) if (hist[i] > max) max = hist[i];
    ctx.strokeStyle = color; ctx.lineWidth = 2; ctx.lineJoin = 'round'; ctx.beginPath();
    for (i = 0; i < hist.length; i++) {
      var px = x + 6 + (w - 12) * i / (hist.length - 1);
      var py = y + h - 6 - (h - 18) * hist[i] / max;
      if (i === 0) ctx.moveTo(px, py); else ctx.lineTo(px, py);
    }
    ctx.stroke();
  }

  // light：浅色主题用深色字/浅卡片；否则深色字/深卡片
  function drawInfoLayer(ctx, W, H, d, P, light) {
    var c = P[0];
    var fg = light ? '#16202e' : '#eaf4ff';
    var muted = light ? 'rgba(22,32,46,0.60)' : 'rgba(206,226,248,0.60)';
    var accentTxt = light ? '#b91c1c' : c;
    var cardBg = light ? 'rgba(255,255,255,0.70)' : 'rgba(4,10,20,0.52)';
    var border = light ? 'rgba(20,30,45,0.14)' : rgba(c, 0.22);
    var mono = 'ui-monospace,monospace';
    var neg = d.power < -20;

    // ---- 顶部状态栏：时间(带秒) | 罗盘航向 | 数据源/连接 ----
    txt(ctx, d.clockSec || d.clock || '--:--', 16, 26, '700 17px ' + mono, fg, 'left');
    var hd = d.gpsHeading;
    var htxt = (hd !== null && hd !== undefined && isFinite(hd)) ? compassLabel(hd) + ' ' + Math.round(hd) + '°' : '航向 --';
    txt(ctx, htxt, W / 2, 26, '700 15px ' + mono, accentTxt, 'center');
    var src = d.gpsActive ? 'GPS ' + num(d.gpsSpeed, 1) + ' km/h' : (d.demo ? '模拟骑行' : (d.connected ? 'BLE 实车' : '未连接'));
    txt(ctx, src, W - 16, 26, '700 14px ' + mono, muted, 'right');
    // b132：车机实时档位（DIS 0x09）/ 氮气（0x5E）/ 锁车态（0xB2）——NinebotDash v1.6.7+ 原厂只读
    var badges = [];
    if (d.gear) badges.push('档 ' + d.gear);
    if (d.nos !== null && d.nos !== undefined && isFinite(d.nos)) badges.push('NOS ' + Math.round(d.nos) + '%');
    if (d.locked === true) badges.push('已锁');
    if (badges.length) {
      ctx.font = '700 14px ' + mono;
      var srcW = ctx.measureText(src).width;
      txt(ctx, badges.join(' · '), W - 16 - srcW - 14, 26, '700 14px ' + mono,
          d.locked === true ? '#ef4444' : accentTxt, 'right');
    }
    ctx.strokeStyle = border; ctx.lineWidth = 1;
    ctx.beginPath(); ctx.moveTo(14, 36); ctx.lineTo(W - 14, 36); ctx.stroke();

    // ---- 左右信息卡（各 5 行）----
    var cardW = 176, rowH = 40, topY = 48, cardH = rowH * 5 + 10;
    infoCard(ctx, 14, topY, cardW, cardH, cardBg, border);
    infoCard(ctx, W - 14 - cardW, topY, cardW, cardH, cardBg, border);
    var leftRows = [
      ['里程', num(d.trip, 2) + ' km', fg],
      ['续航', num(d.range) + ' km', light ? '#15803d' : '#34d399'],
      ['均速', num(d.avgSpeed, 1) + ' km/h', muted],
      ['极速', num(d.maxSpeed) + ' km/h', accentTxt],
      ['时长', fmtDur(d.durationSec), muted]
    ];
    var rightRows = [
      ['功率', num(d.power) + ' W', neg ? (light ? '#15803d' : '#34d399') : fg],
      ['峰值', num(d.peakPower) + ' W', accentTxt],
      ['回收', num(d.peakRegen) + ' W', light ? '#15803d' : '#34d399'],
      ['总里程', num(d.odometer, 1) + ' km', fg],
      ['电压', num(d.voltage, 1) + ' V', muted]
    ];
    infoRows(ctx, 14, topY, cardW, rowH, leftRows, muted);
    infoRows(ctx, W - 14 - cardW, topY, cardW, rowH, rightRows, muted);

    // ---- 速度趋势（左卡下方）----
    sparkline(ctx, 14, topY + cardH + 10, cardW, 52, d.speedHistory, accentTxt, muted);

    // ---- 底部：电量条 + 胎压/胎温 ----
    var by = H - 40, bx = 16, bw = Math.min(280, W * 0.36);
    ctx.fillStyle = light ? 'rgba(20,30,45,0.14)' : 'rgba(255,255,255,0.12)';
    roundRect(ctx, bx, by, bw, 10, 5); ctx.fill();
    var pct = d.battery === null || d.battery === undefined ? 0 : d.battery;
    ctx.fillStyle = pct <= 20 ? '#ef4444' : pct <= 50 ? '#fbbf24' : (light ? '#15803d' : '#34d399');
    roundRect(ctx, bx, by, Math.max(2, bw * pct / 100), 10, 5); ctx.fill();
    txt(ctx, 'SOC ' + num(d.battery) + '%', bx, by - 6, '700 12px ' + mono, muted, 'left');
    var tp = (d.tireFront === null && d.tireRear === null)
      ? 'TPMS --  |  胎温 --/--℃'
      : '胎压 ' + num(d.tireFront, 2) + '/' + num(d.tireRear, 2) + ' bar  |  胎温 ' + num(d.tireTempF) + '/' + num(d.tireTempR) + '℃';
    txt(ctx, tp, W - 16, by - 6, '700 12px ' + mono, muted, 'right');
  }

  // ---------- b116 竖屏信息层 → b118 自适应重排：大格子纵向堆叠，每要素清晰可辨 ----------
  // 画布两档：iPhone 16 Pro Max 等大屏 440×760、小屏 420×900。全部高度按 H 比例自适应，
  // 主视觉区顶、4 行格子、底部 SOC/电量/时长/胎压按剩余空间分配，任一档都不重叠、不裁切。
  function drawInfoLayerPortrait(ctx, W, H, d, P, light) {
    var c = P[0];
    var fg = light ? '#16202e' : '#eaf4ff';
    var muted = light ? 'rgba(22,32,46,0.62)' : 'rgba(206,226,248,0.62)';
    var accentTxt = light ? '#b91c1c' : c;
    var cardBg = light ? 'rgba(255,255,255,0.9)' : 'rgba(6,14,26,0.86)';
    var border = light ? 'rgba(20,30,45,0.16)' : rgba(c, 0.26);
    var mono = 'ui-monospace,monospace';
    var neg = d.power < -20;
    var compact = H <= 800;                        // 440×760 紧凑档
    var pad = compact ? 14 : 16, gap = compact ? 8 : 10;
    var fTag = compact ? 18 : 20, fVal = compact ? 30 : 34, fTop = compact ? 26 : 30, fFoot = compact ? 18 : 20;

    // ---- 顶部状态栏：时间(带秒) | 罗盘航向 | 数据源 ----
    var topY = compact ? 28 : 34, ruleY = topY + 16;
    txt(ctx, d.clockSec || d.clock || '--:--', pad, topY, '700 ' + fTop + 'px ' + mono, fg, 'left');
    var hd = d.gpsHeading;
    var htxt = (hd !== null && hd !== undefined && isFinite(hd)) ? compassLabel(hd) + ' ' + Math.round(hd) + '°' : '航向 --';
    txt(ctx, htxt, W / 2, topY, '700 ' + (fTop - 4) + 'px ' + mono, accentTxt, 'center');
    var src = d.gpsActive ? 'GPS ' + num(d.gpsSpeed, 1) : (d.demo ? '模拟' : (d.connected ? 'BLE' : '待连'));
    txt(ctx, src, W - pad, topY, '700 ' + (fTop - 6) + 'px ' + mono, muted, 'right');
    // b132：车机实时档位（DIS 0x09）/ 氮气（0x5E）/ 锁车态（0xB2）——NinebotDash v1.6.7+ 原厂只读
    var badges = [];
    if (d.gear) badges.push('档 ' + d.gear);
    if (d.nos !== null && d.nos !== undefined && isFinite(d.nos)) badges.push('NOS ' + Math.round(d.nos) + '%');
    if (d.locked === true) badges.push('已锁');
    if (badges.length) {
      ctx.font = '700 ' + (fTop - 6) + 'px ' + mono;
      var srcW = ctx.measureText(src).width;
      txt(ctx, badges.join(' · '), W - pad - srcW - 10, topY, '700 ' + (fTop - 6) + 'px ' + mono,
          d.locked === true ? '#ef4444' : accentTxt, 'right');
    }
    ctx.strokeStyle = border; ctx.lineWidth = 1;
    ctx.beginPath(); ctx.moveTo(pad, ruleY); ctx.lineTo(W - pad, ruleY); ctx.stroke();

    // ---- 速度两侧要素卡（web-b125 新增；web-b128 修复+重排）----
    // b128 修复：原 chipTop 引用了尚未赋值的 visH（var 提升后 undefined→NaN），四张迷你卡
    // 坐标全为 NaN 从未画出——这就是网页竖屏看不到侧卡、与 IPA 不一致的根因。
    // visH 提前到本块之前计算（值与下方格子区公式完全一致）。
    // b128 重排：两张卡从垂直居中改为「贴顶+贴底」分布——左上电量/左下电压、右上功率/右下续航，
    // 覆盖主视觉区上下角落，消除居中布局留下的上下空角；速度仍居中保持主地位。
    var visH = H * (compact ? 0.59 : 0.578);
    // b129：卡片改单行布局——标签左、数值右、垂直居中（b128 的「标签上行/数值下行」
    // 被用户反馈为换行）。卡片同步压扁：chipH 40/46→34/38、chipW 92/100→96/104。
    var chipW = compact ? 96 : 104, chipH = compact ? 34 : 38, chipGap = 8;
    var chipTag = compact ? 11 : 12, chipVal = compact ? 16 : 18;
    var chipTopY = ruleY + 12;                    // 上角落：紧贴顶部状态栏分隔线
    var chipBottomY = visH - chipH - 10;          // 下角落：贴主视觉区底（gy 之上）
    function sideChip(x, y, tag, val, col) {
      ctx.fillStyle = cardBg; roundRect(ctx, x, y, chipW, chipH, 9); ctx.fill();
      ctx.strokeStyle = border; ctx.lineWidth = 1; roundRect(ctx, x, y, chipW, chipH, 9); ctx.stroke();
      var midY = y + chipH / 2;
      ctx.font = '600 ' + chipTag + 'px sans-serif';
      var tagW = ctx.measureText(tag).width;
      txt(ctx, tag, x + 10, midY + chipTag * 0.35, '600 ' + chipTag + 'px sans-serif', muted, 'left');
      // 数值可用宽 = 卡宽 - 左右内边距 - 标签宽 - 间隙；超宽自动缩字（电压 70.7 V 等）
      fitTxt(ctx, val, x + chipW - 10, midY + chipVal * 0.35, chipW - 20 - tagW - 6, '700', chipVal, mono, col, 'right');
    }
    var socColSide = (d.battery === null || d.battery === undefined) ? muted
      : (d.battery <= 20 ? '#ef4444' : d.battery <= 50 ? '#fbbf24' : (light ? '#15803d' : '#34d399'));
    sideChip(pad, chipTopY, '电量', num(d.battery) + '%', socColSide);
    sideChip(pad, chipBottomY, '电压', num(d.voltage, 1) + ' V', muted);
    sideChip(W - pad - chipW, chipTopY, '功率', num(d.power) + ' W', neg ? (light ? '#15803d' : '#34d399') : accentTxt);
    sideChip(W - pad - chipW, chipBottomY, '续航', num(d.range) + ' km', light ? '#15803d' : '#34d399');

    // ---- 2 列 × 4 行大格子（8 个核心要素）----
    // b118：高度全按 H 比例分配。主视觉 visH、格子区、底部 Footer 三段互不侵占。
    // visH 已在上方迷你卡块计算（b128 提前声明，两处必须同一公式）。
    // web-b125：格子改单行（名称+数值同行），格子更矮 → 主视觉 visH 比例 0.45/0.47 → 0.59/0.578。
    var gy = visH + (compact ? 10 : 14);            // 格子区起点，紧跟主视觉区之下
    var footerH = compact ? 92 : 120;               // 底部信息区高度
    var footerTop = H - footerH;
    var cellH = (footerTop - gy - gap * 3) / 4;     // 4 行 + 3 间隙，均分剩余
    var cellW = (W - pad * 2 - gap) / 2;
    var fValCell = compact ? 26 : 30;
    var cells = [
      ['里程', num(d.trip, 2) + ' km', fg],
      ['续航', num(d.range) + ' km', light ? '#15803d' : '#34d399'],
      ['均速', num(d.avgSpeed, 1), muted],
      ['极速', num(d.maxSpeed) + ' km/h', accentTxt],
      ['功率', num(d.power) + ' W', neg ? (light ? '#15803d' : '#34d399') : fg],
      ['峰值', num(d.peakPower) + ' W', accentTxt],
      ['回收', num(d.peakRegen) + ' W', light ? '#15803d' : '#34d399'],
      ['总里程', num(d.odometer, 1) + ' km', fg]
    ];
    for (var i = 0; i < cells.length; i++) {
      var col = i % 2, row = Math.floor(i / 2);
      var x = pad + col * (cellW + gap), y = gy + row * (cellH + gap);
      ctx.fillStyle = cardBg; roundRect(ctx, x, y, cellW, cellH, 12); ctx.fill();
      ctx.strokeStyle = border; ctx.lineWidth = 1; roundRect(ctx, x, y, cellW, cellH, 12); ctx.stroke();
      var midY = y + cellH / 2;
      txt(ctx, cells[i][0], x + 14, midY + fTag * 0.35, '700 ' + fTag + 'px sans-serif', muted, 'left');
      // web-b128：数值自适应缩字——可用宽 = 格子宽 - 左右内边距 - 标签宽 - 间隙，
      // 总里程等大数字（12345.6 km）不再溢出格子或与标签叠字。
      var tagW = (function () { ctx.font = '700 ' + fTag + 'px sans-serif'; return ctx.measureText(cells[i][0]).width; })();
      fitTxt(ctx, cells[i][1], x + cellW - 14, midY + fValCell * 0.35, cellW - 28 - tagW - 8, '800', fValCell, mono, cells[i][2], 'right');
    }

    // ---- 底部信息区：SOC 行 + 电量条 + 时长/电压行 + 胎压/胎温行 ----
    var bw = W - pad * 2;
    var pct = d.battery === null || d.battery === undefined ? 0 : d.battery;
    var socY = footerTop + (compact ? 18 : 24);    // SOC / 时长电压 文字基线
    var barY = footerTop + (compact ? 27 : 34);    // 电量条顶
    var tireY = footerTop + (compact ? 72 : 96);   // 胎压行基线（紧凑档留底 14px）
    txt(ctx, 'SOC ' + num(d.battery) + '%', pad, socY, '700 ' + fFoot + 'px ' + mono, muted, 'left');
    txt(ctx, fmtDur(d.durationSec) + '  |  ' + num(d.voltage, 1) + 'V', W - pad, socY, '700 ' + fFoot + 'px ' + mono, muted, 'right');
    ctx.fillStyle = light ? 'rgba(20,30,45,0.14)' : 'rgba(255,255,255,0.12)';
    roundRect(ctx, pad, barY, bw, 12, 6); ctx.fill();
    ctx.fillStyle = pct <= 20 ? '#ef4444' : pct <= 50 ? '#fbbf24' : (light ? '#15803d' : '#34d399');
    roundRect(ctx, pad, barY, Math.max(4, bw * pct / 100), 12, 6); ctx.fill();
    var tp = (d.tireFront === null && d.tireRear === null)
      ? 'TPMS --  |  胎温 --/--℃'
      : '胎压 ' + num(d.tireFront, 2) + '/' + num(d.tireRear, 2) + ' bar | 胎温 ' + num(d.tireTempF) + '/' + num(d.tireTempR) + '℃';
    txt(ctx, tp, W / 2, tireY, '700 ' + (compact ? 19 : 22) + 'px ' + mono, fg, 'center');
  }

  // ---------- 各主题主视觉绘制函数（仅画背景/构图/中央速度，信息要素交给上层 infoLayer） ----------
  var D = {};

  // 通用环形仪表骨架
  function drawRing(ctx, W, H, d, P, opt) {
    opt = opt || {};
    var c = P[0], c2 = P[1], c3 = P[2], bg = opt.bg || '#05070d';
    var cx = W * (opt.cx || 0.5), cy = H * 0.52, r = opt.r || 150;
    var frac = Math.max(0, Math.min(1, d.speed / 80));
    ctx.fillStyle = bg; ctx.fillRect(0, 0, W, H);
    ctx.fillStyle = radial(ctx, cx, cy, 4, r * 1.7, [[0, rgba(c, 0.10 + 0.16 * frac)], [0.6, rgba(c2, 0.05)], [1, rgba(bg, 0)]]);
    ctx.fillRect(0, 0, W, H);
    var a0 = Math.PI * 0.75, span = Math.PI * 1.5;
    arcSeg(ctx, cx, cy, r, a0, span, 56, frac, 14, function (i, f, on) {
      if (!on) return 'rgba(255,255,255,0.06)';
      return i / 56 < 0.7 ? mix(c, c2, f / 0.7) : mix(c2, c3, (f - 0.7) / 0.3);
    });
    if (opt.inner) {
      arcSeg(ctx, cx, cy, r - 26, a0, span, 24, Math.min(1, Math.abs(d.power) / 2500), 5, function (i, f, on) {
        return on ? (d.power < 0 ? '#4ade80' : c3) : 'rgba(255,255,255,0.05)';
      });
    }
    if (opt.mode) txt(ctx, d.speed < 1.5 ? 'READY' : (frac > 0.78 ? 'WARP' : 'CRUISE'), cx, cy - 66, '700 15px ui-monospace,monospace', c, 'center', c);
    txt(ctx, num(d.speed), cx, cy + 22, '800 116px ui-monospace,monospace', '#fff', 'center', c);
    txt(ctx, 'KM / H', cx, cy + 52, '700 16px sans-serif', rgba(c, 0.85));
  }

  D.cyber = function (ctx, W, H, d) { drawRing(ctx, W, H, d, byId.cyber.palette, { bg: '#080512', mode: true, inner: true }); };

  D.hyper = function (ctx, W, H, d) {
    var c = '#00ecff', c2 = '#8a5cff', c3 = '#ff2eb0';
    var cx = W * 0.5, cy = H * 0.46, r = 140, t = d.t || 0, frac = Math.max(0, Math.min(1, d.speed / 80));
    ctx.fillStyle = '#000'; ctx.fillRect(0, 0, W, H);
    ctx.fillStyle = radial(ctx, cx, cy, 6, r * 1.85, [[0, rgba(c, 0.16 + 0.24 * frac)], [0.55, 'rgba(10,5,26,0.55)'], [1, 'rgba(0,0,0,0)']]);
    ctx.fillRect(0, 0, W, H);
    ctx.save(); ctx.lineCap = 'round';
    for (var wi = 0; wi < 56; wi++) {
      var th = ((wi * 137.508) % 360) * Math.PI / 180, lane = 0.55 + 0.45 * ((wi * 37 % 97) / 97);
      var rr = r * 1.12 + ((wi * 53) % 260), drift = (t * (24 + 90 * frac) * lane + wi * 17) % 260, rad = rr + drift;
      var len = 5 + (14 + 74 * lane) * frac, ca = Math.min(0.9, (0.10 + 0.5 * frac) * lane);
      var base = wi % 3 === 0 ? c3 : (wi % 3 === 1 ? c : c2);
      ctx.strokeStyle = rgba(base, ca); ctx.lineWidth = 1.4 + lane;
      ctx.beginPath(); ctx.moveTo(cx + Math.cos(th) * rad, cy + Math.sin(th) * rad);
      ctx.lineTo(cx + Math.cos(th) * (rad + len), cy + Math.sin(th) * (rad + len)); ctx.stroke();
    }
    ctx.restore();
    var a0 = Math.PI * 0.75, span = Math.PI * 1.5;
    var neb = radial(ctx, cx, cy, 4, r * 1.48, [[0, 'rgba(10,5,26,0.96)'], [0.72, 'rgba(10,5,26,0.86)'], [1, 'rgba(10,5,26,0)']]);
    ctx.fillStyle = neb; ctx.beginPath(); ctx.arc(cx, cy, r * 1.48, 0, 6.2832); ctx.fill();
    arcSeg(ctx, cx, cy, r, a0, span, 60, frac, 17, function (i, f, on) { return on ? mix(c, c3, f) : 'rgba(255,255,255,0.07)'; });
    txt(ctx, d.speed < 1.5 ? 'STANDBY' : (frac > 0.78 ? 'WARP' : 'CRUISE'), cx, cy - 72, '800 16px ui-monospace,monospace', c, 'center', c);
    var chrome = linear(ctx, 0, cy - 50, 0, cy + 26, [[0, '#fff'], [0.6, '#d6ecff'], [1, mix(c, c3, frac)]]);
    txt(ctx, num(d.speed), cx, cy + 20, '800 112px ui-monospace,monospace', chrome, 'center', mix(c, c2, frac));
    txt(ctx, 'KM / H', cx, cy + 50, '800 16px ui-monospace,monospace', rgba(c, 0.9));
    txt(ctx, num(d.power) + ' W', cx, cy + 84, '800 28px ui-monospace,monospace', d.power < -35 ? '#28ffa8' : '#fafcff');
    txt(ctx, 'HYPERDRIVE', cx, cy - 96, 'italic 800 14px ui-monospace,monospace', c, 'center');
  };

  D.track = function (ctx, W, H, d) {
    ctx.fillStyle = '#08080c'; ctx.fillRect(0, 0, W, H);
    var frac = Math.max(0, Math.min(1, d.speed / 80)), n = 40, gap = 4, bw = (W - 48 - gap * (n - 1)) / n;
    for (var i = 0; i < n; i++) {
      var on = i < Math.ceil(frac * n), f = i / n;
      var col = !on ? 'rgba(255,255,255,0.06)' : (f > 0.85 ? '#f43f5e' : f > 0.6 ? '#fbbf24' : '#22d3ee');
      ctx.fillStyle = col; ctx.fillRect(24 + i * (bw + gap), 40, bw, f > 0.85 ? 24 : 18);
    }
    txt(ctx, num(d.speed), W / 2, H * 0.56, '800 158px ui-monospace,monospace', '#f5f5f5', 'center', rgba('#f43f5e', 0.5));
    txt(ctx, 'KM/H', W / 2, H * 0.56 + 38, '700 20px ui-monospace,monospace', '#94a3b8');
    // 中心双向功率条
    var pf = Math.min(1, Math.abs(d.power) / 2500), mid = W / 2, pw = 240;
    ctx.fillStyle = 'rgba(255,255,255,0.08)'; ctx.fillRect(mid - pw / 2, H - 92, pw, 12);
    ctx.fillStyle = d.power < 0 ? '#4ade80' : '#fbbf24';
    var startX = d.power < 0 ? mid - pw / 2 * pf : mid;
    ctx.fillRect(startX, H - 92, pw / 2 * pf, 12);
    txt(ctx, (d.power < 0 ? '回收 ' : '') + num(Math.abs(d.power)) + ' W', mid, H - 106, '700 20px ui-monospace,monospace', d.power < 0 ? '#4ade80' : '#fbbf24');
  };

  D.daylight = function (ctx, W, H, d) {
    ctx.fillStyle = '#ffffff'; ctx.fillRect(0, 0, W, H);
    txt(ctx, num(d.speed), W / 2, H * 0.54, '800 168px ui-monospace,monospace', '#0f172a');
    txt(ctx, 'km/h', W / 2, H * 0.54 + 40, '700 24px sans-serif', '#475569');
    // web-b125 修复：速度条固定坐标 H-150 按横屏(480)设计，竖屏 visH(357/405) 下与 km/h 文字重叠
    // （用户报"km/h 上有粗横线"）。竖屏隐藏条+刻度（信息层已有速度/极速），横屏保留。对齐 IPA b78。
    if (!d.portrait) {
      var frac = Math.max(0, Math.min(1, d.speed / 80));
      ctx.fillStyle = '#e2e8f0'; ctx.fillRect(210, H - 150, W - 420, 14);
      ctx.fillStyle = '#0f172a'; ctx.fillRect(210, H - 150, (W - 420) * frac, 14);
      for (var v = 0; v <= 80; v += 10) txt(ctx, String(v), 210 + (W - 420) * v / 80, H - 124, '600 12px ui-monospace,monospace', '#64748b');
    }
  };

  D.motosport = function (ctx, W, H, d) {
    ctx.fillStyle = '#090807'; ctx.fillRect(0, 0, W, H);
    var frac = Math.max(0, Math.min(1, d.speed / 80));
    ctx.save(); ctx.translate(W / 2, H * 0.5); ctx.transform(1, 0, -0.16, 1, 0, 0);
    txt(ctx, num(d.speed), 0, 24, 'italic 800 150px ui-monospace,monospace', linear(ctx, -160, 0, 160, 0, [[0, '#facc15'], [0.5, '#f97316'], [1, '#ef4444']]), 'center', rgba('#f97316', 0.6));
    ctx.restore();
    txt(ctx, 'KM/H', W / 2, H * 0.5 + 70, '700 18px ui-monospace,monospace', '#fb923c');
    for (var i = 0; i < 20; i++) {
      var on = i < Math.ceil(frac * 20), f = i / 20;
      ctx.fillStyle = !on ? 'rgba(255,255,255,0.05)' : (f > 0.8 ? '#ef4444' : f > 0.5 ? '#f97316' : '#facc15');
      var yy = H - 70 - i * 12, ww = 8 + (i / 20) * 22;
      ctx.beginPath(); ctx.moveTo(206, yy); ctx.lineTo(206 + ww, yy - 8); ctx.lineTo(206 + ww, yy); ctx.closePath(); ctx.fill();
    }
  };

  D.firefly = function (ctx, W, H, d) {
    ctx.fillStyle = '#04070e'; ctx.fillRect(0, 0, W, H);
    var t = d.t || 0, cx = W / 2, cy = H * 0.5;
    for (var w = 0; w < 5; w++) {
      ctx.strokeStyle = rgba(w % 2 ? '#a3e635' : '#22d3ee', 0.10 + 0.05 * Math.sin(t * 2 + w));
      ctx.lineWidth = 3; ctx.beginPath();
      ctx.moveTo(cx, cy + 80);
      ctx.quadraticCurveTo(cx - 110 - w * 20, cy - 40 + 12 * Math.sin(t + w), cx - 150 - w * 28, cy - 100 - w * 8);
      ctx.stroke(); ctx.beginPath();
      ctx.moveTo(cx, cy + 80);
      ctx.quadraticCurveTo(cx + 110 + w * 20, cy - 40 + 12 * Math.sin(t + w), cx + 150 + w * 28, cy - 100 - w * 8);
      ctx.stroke();
    }
    for (var p = 0; p < 40; p++) {
      var px = (p * 97 + t * 22) % W, py = (p * 53 - t * 30 + H) % H;
      ctx.fillStyle = rgba(p % 3 ? '#a3e635' : '#f0abfc', 0.25 + 0.35 * Math.abs(Math.sin(t + p)));
      ctx.beginPath(); ctx.arc(px, py, 1.5, 0, 6.2832); ctx.fill();
    }
    txt(ctx, num(d.speed), cx, cy + 18, '800 120px ui-monospace,monospace', '#eafff6', 'center', '#22d3ee');
    txt(ctx, 'KM / H', cx, cy + 48, '700 16px sans-serif', '#a3e635');
    txt(ctx, num(d.power) + ' W', cx, cy + 84, '800 26px ui-monospace,monospace', '#f0abfc');
  };

  D.blade = function (ctx, W, H, d) {
    ctx.fillStyle = '#0a0908'; ctx.fillRect(0, 0, W, H);
    var frac = Math.max(0, Math.min(1, d.speed / 80)), n = 24;
    ctx.lineWidth = 14; ctx.lineCap = 'round';
    for (var i = 0; i < n; i++) {
      ctx.strokeStyle = i < Math.ceil(frac * n) ? (i / n > 0.8 ? '#f43f5e' : '#fb923c') : 'rgba(255,255,255,0.05)';
      var x = 40 + i * (W - 80) / n, y = H - 90 - Math.sin(i / n * Math.PI) * 34;
      ctx.beginPath(); ctx.moveTo(x, y); ctx.lineTo(x + (W - 80) / n - 6, y - 12); ctx.stroke();
    }
    ctx.save(); ctx.translate(W / 2, H * 0.5); ctx.transform(1, 0, -0.14, 1, 0, 0);
    txt(ctx, num(d.speed), 0, 20, 'italic 800 138px ui-monospace,monospace', '#fff7ed', 'center', rgba('#fb923c', 0.6));
    ctx.restore();
    txt(ctx, 'KM/H', W / 2, H * 0.5 + 62, '700 18px ui-monospace,monospace', '#fb923c');
  };

  D.kinetik = function (ctx, W, H, d) {
    drawRing(ctx, W, H, d, byId.kinetik.palette, { bg: '#0b0b0d', inner: true, cx: 0.5 });
    var cx = W / 2, cy = H * 0.52;
    arcSeg(ctx, cx, cy, 96, Math.PI * 0.6, Math.PI * 0.8, 28, Math.min(1, Math.abs(d.power) / 2500), 8, function (i, f, on) { return on ? (d.power < 0 ? '#4ade80' : '#ef4444') : 'rgba(255,255,255,0.06)'; });
    txt(ctx, num(d.power), cx, cy + 4, '800 36px ui-monospace,monospace', d.power < 0 ? '#4ade80' : '#ef4444');
  };

  D.cockpit = function (ctx, W, H, d) {
    ctx.fillStyle = '#050d10'; ctx.fillRect(0, 0, W, H);
    var cx = W / 2, cy = H * 0.54, r = 150, a0 = Math.PI * 0.75, span = Math.PI * 1.5, frac = Math.max(0, Math.min(1, d.speed / 80));
    ctx.fillStyle = radial(ctx, cx, cy, 10, r * 1.3, [[0, '#0c2024'], [1, '#050d10']]);
    ctx.beginPath(); ctx.arc(cx, cy, r * 1.2, 0, 6.2832); ctx.fill();
    for (var ti = 0; ti <= 40; ti++) {
      var ta = a0 + span * ti / 40, major = ti % 5 === 0, rin = r - (major ? 32 : 24);
      ctx.strokeStyle = ti >= 34 ? '#ef4444' : (major ? '#e2e8f0' : 'rgba(226,232,240,0.4)');
      ctx.lineWidth = major ? 3 : 1.5;
      ctx.beginPath(); ctx.moveTo(cx + Math.cos(ta) * rin, cy + Math.sin(ta) * rin); ctx.lineTo(cx + Math.cos(ta) * (r - 16), cy + Math.sin(ta) * (r - 16)); ctx.stroke();
      if (major && ti <= 40) txt(ctx, String(ti * 2), cx + Math.cos(ta) * (r - 52), cy + Math.sin(ta) * (r - 52) + 5, '600 12px ui-monospace,monospace', '#94a3b8');
    }
    var na = a0 + span * frac;
    ctx.strokeStyle = '#ef4444'; ctx.lineWidth = 5; ctx.lineCap = 'round'; ctx.shadowColor = '#ef4444'; ctx.shadowBlur = 12;
    ctx.beginPath(); ctx.moveTo(cx - Math.cos(na) * 20, cy - Math.sin(na) * 20); ctx.lineTo(cx + Math.cos(na) * (r - 40), cy + Math.sin(na) * (r - 40)); ctx.stroke(); ctx.shadowBlur = 0;
    ctx.fillStyle = '#e2e8f0'; ctx.beginPath(); ctx.arc(cx, cy, 10, 0, 6.2832); ctx.fill();
    txt(ctx, num(d.speed), cx, cy + 78, '800 40px ui-monospace,monospace', '#e2e8f0');
    txt(ctx, 'KM/H', cx, cy + 104, '600 13px sans-serif', '#64748b');
  };

  D.navhud = function (ctx, W, H, d) {
    ctx.fillStyle = '#02060d'; ctx.fillRect(0, 0, W, H);
    var cx = W / 2, cy = H * 0.5;
    ctx.strokeStyle = rgba('#38bdf8', 0.35); ctx.lineWidth = 2;
    [[cx - 250, cy - 150, 60, -1], [cx + 250, cy - 150, 60, 1]].forEach(function (b) {
      ctx.beginPath(); ctx.moveTo(b[0], b[1] + b[3] * b[2]); ctx.lineTo(b[0], b[1]); ctx.lineTo(b[0] + b[3] * b[2], b[1]); ctx.stroke();
    });
    txt(ctx, num(d.speed), cx, cy + 16, '800 128px ui-monospace,monospace', '#e0f2fe', 'center', '#38bdf8');
    txt(ctx, 'KM/H', cx, cy + 48, '700 16px ui-monospace,monospace', '#38bdf8');
    txt(ctx, num(d.power) + ' W', cx, cy + 92, '800 26px ui-monospace,monospace', d.power < 0 ? '#4ade80' : '#22d3ee');
    txt(ctx, 'NAV HUD', cx, H - 62, '600 14px ui-monospace,monospace', '#38bdf8');
  };

  D.warp = function (ctx, W, H, d) {
    ctx.fillStyle = '#04081a'; ctx.fillRect(0, 0, W, H);
    var t = d.t || 0, cx = W / 2, cy = H * 0.5, frac = Math.max(0, Math.min(1, d.speed / 80));
    for (var k = 0; k < 8; k++) {
      var rr = 60 + ((k * 46 + t * (20 + 120 * frac)) % 360);
      ctx.strokeStyle = rgba(k % 2 ? '#818cf8' : '#22d3ee', 0.35 * (1 - rr / 420));
      ctx.lineWidth = 2; ctx.beginPath();
      ctx.moveTo(cx + Math.cos(Math.PI * 0.75) * rr, cy + Math.sin(Math.PI * 0.75) * rr);
      for (var s = 1; s <= 8; s++) { var a = Math.PI * 0.75 + (Math.PI * 1.5) * s / 8; ctx.lineTo(cx + Math.cos(a) * rr, cy + Math.sin(a) * rr); }
      ctx.stroke();
    }
    txt(ctx, num(d.speed), cx, cy + 18, '800 124px ui-monospace,monospace', '#eef2ff', 'center', '#818cf8');
    txt(ctx, 'KM / H', cx, cy + 48, '700 16px sans-serif', '#818cf8');
  };

  D.apex = function (ctx, W, H, d) {
    ctx.fillStyle = '#f4f4f5'; ctx.fillRect(0, 0, W, H);
    var cx = W / 2, cy = H * 0.52, r = 150, a0 = Math.PI * 0.72, span = Math.PI * 1.56, frac = Math.max(0, Math.min(1, d.speed / 80));
    arcSeg(ctx, cx, cy, r, a0, span, 50, frac, 18, function (i, f, on) { return on ? (f > 0.85 ? '#dc2626' : '#1c1917') : 'rgba(28,25,23,0.08)'; });
    txt(ctx, num(d.speed), cx, cy + 24, '800 120px ui-monospace,monospace', '#1c1917');
    txt(ctx, 'km/h', cx, cy + 54, '700 18px sans-serif', '#6b7280');
  };

  D.aurorachord = function (ctx, W, H, d) {
    ctx.fillStyle = '#03080c'; ctx.fillRect(0, 0, W, H);
    var t = d.t || 0;
    for (var layer = 0; layer < 4; layer++) {
      ctx.fillStyle = rgba(layer % 2 ? '#5eead4' : '#a78bfa', 0.05 + 0.03 * layer);
      ctx.beginPath(); ctx.moveTo(0, H);
      for (var x = 0; x <= W; x += 20) ctx.lineTo(x, H * 0.62 + Math.sin(x / 120 + t * 0.6 + layer) * (30 + layer * 16));
      ctx.lineTo(W, H); ctx.closePath(); ctx.fill();
    }
    txt(ctx, num(d.speed), W / 2, H * 0.48, '800 145px ui-monospace,monospace', '#f0fdfa', 'center', '#5eead4');
    txt(ctx, 'KM / H', W / 2, H * 0.48 + 40, '600 16px sans-serif', '#5eead4');
    txt(ctx, num(d.power) + ' W', W / 2, H * 0.48 + 82, '800 26px ui-monospace,monospace', '#f0abfc');
  };

  D.puremap = function (ctx, W, H, d) {
    ctx.fillStyle = '#eef2f0'; ctx.fillRect(0, 0, W, H);
    ctx.strokeStyle = 'rgba(71,85,105,0.10)'; ctx.lineWidth = 1;
    for (var g = 0; g < W; g += 60) { ctx.beginPath(); ctx.moveTo(g, 0); ctx.lineTo(g, H); ctx.stroke(); }
    for (var gy = 0; gy < H; gy += 60) { ctx.beginPath(); ctx.moveTo(0, gy); ctx.lineTo(W, gy); ctx.stroke(); }
    ctx.fillStyle = '#1d4ed8'; roundRect(ctx, W / 2 - 100, 48, 200, 130, 14); ctx.fill();
    txt(ctx, num(d.speed), W / 2 - 88, 150, '800 82px ui-monospace,monospace', '#fff', 'left');
    txt(ctx, 'km/h', W / 2 + 88, 150, '700 16px sans-serif', '#bfdbfe', 'right');
  };

  D.windline = function (ctx, W, H, d) {
    ctx.fillStyle = '#060912'; ctx.fillRect(0, 0, W, H);
    var t = d.t || 0;
    ctx.strokeStyle = '#6366f1'; ctx.lineWidth = 4; ctx.beginPath();
    ctx.moveTo(-20, H * 0.7); ctx.bezierCurveTo(W * 0.3, H * 0.4 + 20 * Math.sin(t), W * 0.6, H * 0.9, W + 20, H * 0.45); ctx.stroke();
    txt(ctx, num(d.speed), W / 2, H * 0.46, '800 138px ui-monospace,monospace', '#e0e7ff', 'center', '#6366f1');
    txt(ctx, 'KM/H', W / 2, H * 0.46 + 36, '700 16px ui-monospace,monospace', '#818cf8');
  };

  D.orbitalpost = function (ctx, W, H, d) {
    ctx.fillStyle = '#02040f'; ctx.fillRect(0, 0, W, H);
    var t = d.t || 0;
    for (var p = 0; p < 70; p++) {
      var px = (p * 131 + t * 12) % W, py = (p * 67 + t * 4) % H;
      ctx.fillStyle = rgba('#fde68a', 0.2 + 0.5 * Math.abs(Math.sin(t + p)));
      ctx.fillRect(px, py, 1.6, 1.6);
    }
    var cx = W / 2, cy = H * 0.5, r = 140, frac = Math.max(0, Math.min(1, d.speed / 80));
    ctx.strokeStyle = rgba('#60a5fa', 0.25); ctx.lineWidth = 12;
    ctx.beginPath(); ctx.arc(cx, cy, r, Math.PI * 0.7, Math.PI * 2.3); ctx.stroke();
    arcSeg(ctx, cx, cy, r, Math.PI * 0.7, Math.PI * 1.6, 40, frac, 12, function (i, f, on) { return on ? '#f472b6' : 'rgba(255,255,255,0.05)'; });
    txt(ctx, num(d.speed), cx, cy + 18, '800 112px ui-monospace,monospace', '#eff6ff', 'center', '#60a5fa');
    txt(ctx, 'KM / H', cx, cy + 48, '600 15px sans-serif', '#93c5fd');
    txt(ctx, num(d.power) + ' W', cx, cy + 86, '800 26px ui-monospace,monospace', '#f472b6');
  };

  D.moon = function (ctx, W, H, d) {
    ctx.fillStyle = '#03060d'; ctx.fillRect(0, 0, W, H);
    var cx = W / 2, cy = H * 0.5, r = 118, frac = Math.max(0, Math.min(1, d.speed / 80));
    var ringCol = d.power < -35 ? '#4ade80' : d.power > 200 ? '#fb923c' : '#38bdf8';
    ctx.fillStyle = radial(ctx, cx - 30, cy - 30, 10, r, [[0, '#e2e8f0'], [0.7, '#94a3b8'], [1, '#334155']]);
    ctx.beginPath(); ctx.arc(cx, cy, r * 0.8, 0, 6.2832); ctx.fill();
    ctx.fillStyle = 'rgba(71,85,105,0.35)';
    [[-30, -20, 18], [34, 12, 24], [-10, 44, 12], [50, -40, 10]].forEach(function (cr) { ctx.beginPath(); ctx.arc(cx + cr[0], cy + cr[1], cr[2], 0, 6.2832); ctx.fill(); });
    arcSeg(ctx, cx, cy, r + 14, Math.PI * 0.75, Math.PI * 1.5, 48, Math.max(0.05, frac), 8, function (i, f, on) { return on ? ringCol : 'rgba(255,255,255,0.05)'; });
    txt(ctx, num(d.speed), cx, cy + 16, '800 96px ui-monospace,monospace', '#0f172a', 'center', rgba(ringCol, 0.5));
    txt(ctx, 'KM/H', cx, cy + 44, '700 14px ui-monospace,monospace', '#1e293b');
  };

  D.lightdots = function (ctx, W, H, d) {
    ctx.fillStyle = '#000'; ctx.fillRect(0, 0, W, H);
    var t = d.t || 0, cx = W / 2, cy = H * 0.5, frac = Math.max(0, Math.min(1, d.speed / 80));
    var pulse = (t * 0.32) % 1;
    ctx.strokeStyle = rgba('#fbbf24', 0.4 * (1 - pulse)); ctx.lineWidth = 3;
    ctx.beginPath(); ctx.arc(cx, cy, 90 + pulse * 300, 0, 6.2832); ctx.stroke();
    for (var i = 0; i < 48; i++) {
      var a = i / 48 * 6.2832, on = i < Math.ceil(frac * 48);
      ctx.fillStyle = on ? '#fbbf24' : 'rgba(253,230,138,0.12)';
      ctx.beginPath(); ctx.arc(cx + Math.cos(a) * 118, cy + Math.sin(a) * 118, on ? 5 : 3, 0, 6.2832); ctx.fill();
    }
    if (d.speed < 0.5) txt(ctx, 'READY', cx, cy + 10, '800 46px ui-monospace,monospace', '#fde68a', 'center', '#fbbf24');
    else txt(ctx, num(d.speed), cx, cy + 16, '800 108px ui-monospace,monospace', '#fde68a', 'center', '#fbbf24');
    txt(ctx, 'KM/H', cx, cy + 48, '600 14px sans-serif', '#fbbf24');
  };

  D.pocketarcade = function (ctx, W, H, d) {
    ctx.fillStyle = '#160c04'; ctx.fillRect(0, 0, W, H);
    for (var x = 0; x < W; x += 24) for (var y = 0; y < H; y += 24) { ctx.fillStyle = 'rgba(251,146,60,0.03)'; ctx.fillRect(x, y, 22, 22); }
    txt(ctx, num(d.speed), W / 2, H * 0.48, '800 140px ui-monospace,monospace', '#fb923c', 'center', '#facc15');
    txt(ctx, 'KM/H', W / 2, H * 0.48 + 38, '700 18px ui-monospace,monospace', '#facc15');
  };

  D.coinop = function (ctx, W, H, d) {
    ctx.fillStyle = '#140820'; ctx.fillRect(0, 0, W, H);
    for (var x = 0; x < W; x += 40) for (var y = 0; y < H; y += 40) {
      if ((x / 40 + y / 40) % 2 === 0) { ctx.fillStyle = 'rgba(192,132,252,0.06)'; ctx.fillRect(x, y, 40, 40); }
    }
    txt(ctx, num(d.speed), W / 2, H * 0.47, '800 132px ui-monospace,monospace', '#fb7185', 'center', '#c084fc');
    txt(ctx, 'KM/H', W / 2, H * 0.47 + 36, '700 18px ui-monospace,monospace', '#e879f9');
    txt(ctx, num(d.power) + ' W', W / 2, H * 0.47 + 76, '800 24px ui-monospace,monospace', '#fbbf24');
  };

  // ---------- 主渲染入口：主视觉 + 统一信息层 ----------
  function render(ctx, W, H, themeId, d) {
    var th = byId[themeId] || byId.hyper;
    var fn = D[th.id] || D.hyper;
    d = d || {};
    var portrait = !!d.portrait;
    ctx.save();
    try {
      if (portrait) {
        // b116 竖屏：主视觉等比缩放到上半区（保持各主题构图），信息层用大格子竖屏版
        // b118：visH 按画布高度比例算——440×760→约342、420×900→约405，与 drawInfoLayerPortrait 一致
        // b119 修复：主题 fn 在 clip 内只画上半区背景，下半区从不被清除——上一帧信息层文字
        //（如配对前的 TPMS --、上一秒的时长电压）永久残留并与当前帧叠印（手机竖屏模拟骑行乱字根因）。
        // 每帧先整幅铺不透明底色再画主视觉与信息层。
        // web-b125：visH 比例上调（0.45/0.47 → 0.59/0.578）——竖屏格子单行化省出的高度给了主视觉。
        // 必须与 drawInfoLayerPortrait 的 visH 完全一致，否则主题裁剪区与格子区错位。
        var visH = H * (H <= 800 ? 0.59 : 0.578);
        ctx.fillStyle = th.light ? '#f2f4f7' : '#05070d';
        ctx.fillRect(0, 0, W, H);
        ctx.save();
        ctx.beginPath(); ctx.rect(0, 0, W, visH); ctx.clip();
        fn(ctx, W, visH, d);
        ctx.restore();
        try { drawInfoLayerPortrait(ctx, W, H, d, th.palette, th.light); } catch (_) {}
      } else {
        fn(ctx, W, H, d);
        // 信息要素层：与原版对齐，所有主题统一叠加；单独 try，信息层异常不影响主视觉
        try { drawInfoLayer(ctx, W, H, d, th.palette, th.light); } catch (_) {}
      }
    } catch (e) {
      // 任何主题异常不得黑屏：回退 hyper + 信息层
      ctx.fillStyle = '#000'; ctx.fillRect(0, 0, W, H);
      try { D.hyper(ctx, W, H, d); } catch (_) {}
      try {
        if (portrait) drawInfoLayerPortrait(ctx, W, H, d, byId.hyper.palette, false);
        else drawInfoLayer(ctx, W, H, d, byId.hyper.palette, false);
      } catch (_) {}
    }
    ctx.restore();
  }

  window.NDashThemes = { THEMES: THEMES, byId: byId, render: render };
})();
