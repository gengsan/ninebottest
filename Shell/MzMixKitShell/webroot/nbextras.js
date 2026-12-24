/* nbextras.js —— web-b151 灯效与功率扩展协议族（纯帧编解码，无 DOM 依赖）
 * 移植自 EVWD1337/NinebotDebug v2.9.2（上游开源 6 个协议类，逐行对齐校验谓词）：
 *   LightingProtocol 0xF1 / DisplayCapProtocol 0xF7 / PowerPeakProtocol 0xF5
 *   PowerDiagnosticProtocol 0xF4 / PBreathProtocol 0xF0 / ThrottleLightingProtocol 0xF2/0xF3
 * 全部走 Encryption2 会话内 0x70 命令帧（5AA5 len 3E 01 70 Fx ...），
 * 应答为 0x71 帧（5AA5 len 01 3E 71 Fx ...），与 NbSession.sendRequest 通道一致。
 * 车型范围：MZMIX2024 配套 DIS v14 R4 灯效固件；其余功能按车机固件支持情况而定。
 */
(function (global) {
  'use strict';
  var C = global.NinebotDebugProtocol || {};
  var BT_ID = 0x3E, BOARD_ID = 0x01, CMD = 0x70, ACK = 0x71, MARKER = 0xA5;

  function frame(index, payload) {
    payload = payload || [];
    return [0x5A, 0xA5, payload.length & 255, BT_ID, BOARD_ID, CMD, index & 255].concat(payload);
  }
  function u8(v) { return v & 255; }
  function u16(v, o) { return (v[o] & 255) | ((v[o + 1] & 255) << 8); }
  function s16(v, o) { var x = u16(v, o); return x >= 0x8000 ? x - 0x10000 : x; }
  function u32(v, o) {
    return (v[o] & 255) | ((v[o + 1] & 255) << 8) | ((v[o + 2] & 255) << 16) | ((v[o + 3] & 255) << 24);
  }
  // 通用应答头：5AA5 <len> 01 3E 71 <index>
  function ackHeader(v, index, payloadLen) {
    return v != null && v.length === 7 + payloadLen && v[0] === 0x5A && v[1] === 0xA5
      && v[2] === payloadLen && v[3] === BOARD_ID && v[4] === BT_ID
      && v[5] === ACK && v[6] === index;
  }

  // ---------------- LightingProtocol 0xF1 ----------------
  var Lighting = {
    INDEX: 0xF1, VERSION: 4,
    PARKING: 0, RUNNING: 1,
    SOLID: 0, STROBE: 1, BREATHING: 2, ALTERNATING: 3, RAINBOW: 4,
    DEFAULT_STROBE_HZ: 4, MIN_STROBE_HZ: 1, MAX_STROBE_HZ: 10,
    MODE_NAMES: ['常亮', '爆闪', '呼吸', '双色交替', '彩虹'],
    packMode: function (mode, hz) { return mode | ((hz - 1) << 3); },
    unpackMode: function (p) { return p & 7; },
    unpackStrobeHz: function (p) { return ((p >>> 3) & 15) + 1; },
    isPackedModeValid: function (p) {
      return (p & 0x80) === 0 && this.unpackMode(p) <= 4 && this.unpackStrobeHz(p) <= 10;
    },
    defaultState: function (zone) {
      return zone === 0
        ? { zone: 0, mode: 2, red: 255, green: 105, blue: 180, secondRed: 0, secondGreen: 215, secondBlue: 255, strobeHz: 4 }
        : { zone: 1, mode: 0, red: 135, green: 206, blue: 250, secondRed: 255, secondGreen: 79, secondBlue: 216, strobeHz: 4 };
    },
    defaults: function () { return { parking: this.defaultState(0), running: this.defaultState(1) }; },
    readRequest: function () { return frame(0xF1, []); },
    resetRequest: function () { return frame(0xF1, new Array(16).fill(0)); },
    setRequest: function (settings) {
      var p = settings.parking, r = settings.running;
      return frame(0xF1, [
        4,
        this.packMode(p.mode, p.strobeHz), p.red, p.green, p.blue, p.secondRed, p.secondGreen, p.secondBlue,
        this.packMode(r.mode, r.strobeHz), r.red, r.green, r.blue, r.secondRed, r.secondGreen, r.secondBlue,
        MARKER
      ]);
    },
    isReply: function (v) {
      return v != null && v.length === 23 && v[0] === 0x5A && v[1] === 0xA5 && v[2] === 16
        && v[3] === BOARD_ID && v[4] === BT_ID && v[5] === ACK && v[6] === 0xF1
        && v[7] === 4 && this.isPackedModeValid(v[8] & 255) && this.isPackedModeValid(v[15] & 255)
        && v[22] === MARKER;
    },
    readSettings: function (v) {
      if (!this.isReply(v)) throw new Error('灯效应答格式或版本无效');
      function state(zone, off) {
        return {
          zone: zone, mode: Lighting.unpackMode(v[off] & 255), strobeHz: Lighting.unpackStrobeHz(v[off] & 255),
          red: v[off + 1] & 255, green: v[off + 2] & 255, blue: v[off + 3] & 255,
          secondRed: v[off + 4] & 255, secondGreen: v[off + 5] & 255, secondBlue: v[off + 6] & 255
        };
      }
      return { parking: state(0, 8), running: state(1, 15) };
    }
  };

  // ---------------- DisplayCapProtocol 0xF7（修复仪表 25 显示）----------------
  var DisplayCap = {
    INDEX: 0xF7, VERSION: 2, LIMIT_KMH: 25,
    readRequest: function () { return frame(0xF7, []); },
    setRequest: function (enabled) { return frame(0xF7, [2, enabled ? 1 : 0, MARKER]); },
    isReply: function (v) {
      return v != null && v.length === 10 && v[0] === 0x5A && v[1] === 0xA5 && v[2] === 3
        && v[3] === BOARD_ID && v[4] === BT_ID && v[5] === ACK && v[6] === 0xF7
        && v[7] === 2 && (v[8] & 255) <= 1 && v[9] === 25;
    },
    readEnabled: function (v) {
      if (!this.isReply(v)) throw new Error('仪表显示修复回执无效');
      return v[8] === 1;
    }
  };

  // ---------------- PowerPeakProtocol 0xF5（功率爆闪）----------------
  var PowerPeak = {
    INDEX: 0xF5, VERSION: 3,
    RAW_VALID: 1, PEAK_VALID: 2, THRESHOLD_MET: 4, SAMPLED: 8,
    defaults: function () {
      return { enabled: false, thresholdPercent: 50, mode: 1, strobeHz: 4, red: 255, green: 105, blue: 180, secondRed: 0, secondGreen: 215, secondBlue: 255 };
    },
    readRequest: function () { return frame(0xF5, []); },
    clearPeakRequest: function () { return frame(0xF5, new Array(8).fill(0)); },
    setRequest: function (s) {
      return frame(0xF5, [
        3, s.enabled ? 1 : 0, s.thresholdPercent & 255, Lighting.packMode(s.mode, s.strobeHz),
        s.red & 255, s.green & 255, s.blue & 255, s.secondRed & 255, s.secondGreen & 255, s.secondBlue & 255,
        MARKER
      ]);
    },
    isReply: function (v) {
      if (v == null || v.length !== 28 || v[0] !== 0x5A || v[1] !== 0xA5 || v[2] !== 21
        || v[3] !== BOARD_ID || v[4] !== BT_ID || v[5] !== ACK || v[6] !== 0xF5
        || v[7] !== 3 || (v[8] & 255) > 1 || (v[9] & 255) > 100
        || !Lighting.isPackedModeValid(v[10] & 255)
        || (v[17] & ~15) !== 0 || (v[22] & 255) > 100 || v[27] !== MARKER) return false;
      var flags = v[17] & 255, raw = s16(v, 18), peak = u16(v, 20), percent = v[22] & 255;
      if (((flags & 2) !== 0) !== (peak > 0) || peak > 32767) return false;
      if ((flags & 8) === 0 && (flags !== 0 || raw !== 0 || peak !== 0 || percent !== 0 || u32(v, 23) !== 0)) return false;
      if ((flags & 1) === 0 && raw !== 0) return false;
      if ((flags & 1) !== 0 && raw > peak) return false;
      var expected = (flags & 1) !== 0 && raw > 0 && peak > 0 ? Math.floor(raw * 100 / peak) : 0;
      if (percent !== expected) return false;
      var met = v[8] === 1 && (flags & 1) !== 0 && raw > 0 && peak > 0 && raw * 100 > (v[9] & 255) * peak;
      return ((flags & 4) !== 0) === met;
    },
    parseReply: function (v) {
      if (!this.isReply(v)) throw new Error('F5 功率峰值回执格式无效');
      var pm = v[10] & 255;
      return {
        settings: {
          enabled: v[8] === 1, thresholdPercent: v[9] & 255,
          mode: Lighting.unpackMode(pm), strobeHz: Lighting.unpackStrobeHz(pm),
          red: v[11] & 255, green: v[12] & 255, blue: v[13] & 255,
          secondRed: v[14] & 255, secondGreen: v[15] & 255, secondBlue: v[16] & 255
        },
        flags: v[17] & 255, raw: s16(v, 18), peak: u16(v, 20), percent: v[22] & 255, tick: u32(v, 23)
      };
    }
  };

  // ---------------- PowerDiagnosticProtocol 0xF4（只读功率诊断）----------------
  var PowerDiagnostic = {
    INDEX: 0xF4, NORMALIZED_VALID: 1, RAW_VALID: 2, DIVISOR_VALID: 4,
    readRequest: function () { return [0x5A, 0xA5, 0, 0x3E, 1, 0x70, 0xF4]; },
    isReply: function (v) {
      if (v == null || v.length !== 20 || v[0] !== 0x5A || v[1] !== 0xA5 || v[2] !== 13
        || v[3] !== BOARD_ID || v[4] !== BT_ID || v[5] !== ACK || v[6] !== 0xF4
        || v[7] !== 1 || v[19] !== MARKER) return false;
      var flags = v[8] & 255;
      if ((flags & ~7) !== 0) return false;
      return (flags & 1) === 0 || ((flags & 6) === 6 && s16(v, 13) > 0);
    },
    parseReply: function (v) {
      if (!this.isReply(v)) throw new Error('F4 功率应答格式无效');
      return { status: v[8] & 255, normalized: s16(v, 9), raw: s16(v, 11), divisor: s16(v, 13), tick: u32(v, 15) };
    }
  };

  // ---------------- PBreathProtocol 0xF0（P 档呼吸灯色）----------------
  var PBreath = {
    INDEX: 0xF0, DEFAULT_RED: 0xFF, DEFAULT_GREEN: 0x69, DEFAULT_BLUE: 0xB4,
    setRequest: function (r, g, b) { return frame(0xF0, [r & 255, g & 255, b & 255, MARKER]); },
    resetRequest: function () { return frame(0xF0, [0, 0, 0, 0]); },
    readRequest: function () { return frame(0xF0, []); },
    isReply: function (v) {
      return v != null && v.length === 11 && v[0] === 0x5A && v[1] === 0xA5 && v[2] === 4
        && v[3] === BOARD_ID && v[4] === BT_ID && v[5] === ACK && v[6] === 0xF0 && v[10] === MARKER;
    },
    readColor: function (v) {
      if (!this.isReply(v)) throw new Error('P 档呼吸灯应答格式无效');
      return [v[7] & 255, v[8] & 255, v[9] & 255];
    }
  };

  // ---------------- ThrottleLightingProtocol 0xF2/0xF3（油门爆闪）----------------
  var ThrottleLighting = {
    SETTINGS_INDEX: 0xF2, INPUTS_INDEX: 0xF3, VERSION: 1,
    MCU_HANDLE: 0, LOCAL_HANDLE_AD: 1, VCU_CAN_HANDLE_AD: 2,
    SOURCE_NAMES: ['A · mcu_handle', 'B · handle_ad_raw_val', 'C · vcu_can_handle_ad_value'],
    defaults: function () {
      return { enabled: false, thresholdPercent: 50, source: 0, red: 255, green: 105, blue: 180, releasedRaw: 0, fullThrottleRaw: 0 };
    },
    readSettingsRequest: function () { return frame(0xF2, []); },
    resetSettingsRequest: function () { return frame(0xF2, new Array(12).fill(0)); },
    setRequest: function (s) {
      return frame(0xF2, [
        1, s.enabled ? 1 : 0, s.thresholdPercent & 255, s.source & 255,
        s.red & 255, s.green & 255, s.blue & 255,
        s.releasedRaw & 255, (s.releasedRaw >>> 8) & 255,
        s.fullThrottleRaw & 255, (s.fullThrottleRaw >>> 8) & 255,
        MARKER
      ]);
    },
    readInputsRequest: function () { return frame(0xF3, []); },
    isSettingsReply: function (v) {
      return ackHeader(v, 0xF2, 12) && v[7] === 1 && (v[8] & 255) <= 1 && (v[9] & 255) <= 100
        && (v[10] & 255) <= 2 && v[18] === MARKER
        && ((v[10] & 255) !== 0 || (u16(v, 14) <= 255 && u16(v, 16) <= 255))
        && (v[8] === 0 || u16(v, 14) !== u16(v, 16));
    },
    readSettings: function (v) {
      if (!this.isSettingsReply(v)) throw new Error('F2 油门设置应答格式无效');
      return {
        enabled: v[8] !== 0, thresholdPercent: v[9] & 255, source: v[10] & 255,
        red: v[11] & 255, green: v[12] & 255, blue: v[13] & 255,
        releasedRaw: u16(v, 14), fullThrottleRaw: u16(v, 16)
      };
    },
    isInputsReply: function (v) {
      return ackHeader(v, 0xF3, 10) && v[7] === 1 && (v[8] & 255) <= 15 && v[16] === MARKER;
    },
    readInputs: function (v) {
      if (!this.isInputsReply(v)) throw new Error('F3 油门数据应答格式无效');
      return {
        validMask: v[8] & 15, mcuHandle: v[9] & 255, localHandleAd: u16(v, 10),
        vcuCanHandleAd: u16(v, 12), vcu5vAd: u16(v, 14)
      };
    }
  };

  // 应答谓词集合：供 NbSession.newPending 直接按 index 匹配
  var REPLY_PRED = {
    0xF0: function (f) { return PBreath.isReply(f); },
    0xF1: function (f) { return Lighting.isReply(f); },
    0xF2: function (f) { return ThrottleLighting.isSettingsReply(f); },
    0xF3: function (f) { return ThrottleLighting.isInputsReply(f); },
    0xF4: function (f) { return PowerDiagnostic.isReply(f); },
    0xF5: function (f) { return PowerPeak.isReply(f); },
    0xF7: function (f) { return DisplayCap.isReply(f); }
  };

  global.NbExtras = {
    frame: frame, ackHeader: ackHeader, REPLY_PRED: REPLY_PRED,
    Lighting: Lighting, DisplayCap: DisplayCap, PowerPeak: PowerPeak,
    PowerDiagnostic: PowerDiagnostic, PBreath: PBreath, ThrottleLighting: ThrottleLighting
  };
  if (typeof module !== 'undefined' && module.exports) module.exports = global.NbExtras;
})(typeof window !== 'undefined' ? window : globalThis);
