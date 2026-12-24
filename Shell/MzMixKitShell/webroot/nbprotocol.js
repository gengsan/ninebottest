/* NinebotDebug Encryption2 协议栈 — 浏览器移植版
 * 来源：EVWD1337/NinebotDebug v2.6.8（MIT）
 *   NinebotEncryption2.java / NinebotTea.java / VehicleBleClient.java / VehicleModelCatalog.java
 * 本模块与 protocol.js（老协议 b62）完全隔离：独立 GATT 会话、独立帧格式、独立密钥链。
 * 可同时在浏览器与 Node 下运行（用于参考向量自测）。
 */
(function (global) {
  'use strict';
  var CryptoJS = global.CryptoJS || (typeof require === 'function' ? require('./vendor/crypto-js.min.js') : null);

  var APK_CONSTANT = [0x97,0xCF,0xB8,0x02,0x84,0x41,0x43,0xDE,0x56,0x00,0x2B,0x3B,0x34,0x78,0x0A,0x5D];
  var TEA_DEFAULT_KEY = [0xFE,0x80,0x1C,0xB2,0xD1,0xEF,0x41,0xA6,0xA4,0x17,0x31,0xF5,0xA0,0x68,0x24,0xF0];

  function hex(bytes) { return Array.from(bytes, function (b) { return ('0' + (b & 255).toString(16).toUpperCase()).slice(-2); }).join(''); }
  function fromHex(s) {
    if (!s || s.length % 2) return null;
    var out = [];
    for (var i = 0; i < s.length; i += 2) {
      var v = parseInt(s.slice(i, i + 2), 16);
      if (isNaN(v)) return null;
      out.push(v & 255);
    }
    return out;
  }
  function ascii(str) {
    var out = [];
    var s = str == null ? '' : String(str);
    for (var i = 0; i < s.length; i++) {
      var c = s.charCodeAt(i);
      out.push(c <= 0x7F ? c : 0x3F); // '?' for non-ASCII, same as Java ascii()
    }
    return out;
  }
  function pad16(src) {
    var out = src.slice(0, 16);
    while (out.length < 16) out.push(0);
    return out;
  }
  function toWA(bytes) { return CryptoJS.lib.WordArray.create(Uint8Array.from(bytes)); }
  function fromWA(wa) {
    var out = [], words = wa.words, n = wa.sigBytes;
    for (var i = 0; i < n; i++) out.push((words[i >>> 2] >>> (24 - (i % 4) * 8)) & 255);
    return out;
  }
  function sha1(data) { return fromWA(CryptoJS.SHA1(toWA(data))); }
  function aesBlock(key, block) {
    return fromWA(CryptoJS.AES.encrypt(toWA(pad16(block)), toWA(pad16(key)), {
      mode: CryptoJS.mode.ECB, padding: CryptoJS.pad.NoPadding
    }).ciphertext);
  }
  function xor(a, b, n) {
    var out = new Array(n);
    for (var i = 0; i < n; i++) out[i] = (a[i] || 0) ^ (b[i] || 0);
    return out;
  }
  function concat() {
    var out = [];
    for (var i = 0; i < arguments.length; i++) {
      var a = arguments[i];
      for (var j = 0; j < a.length; j++) out.push(a[j]);
    }
    return out;
  }
  function randomBytes(n) {
    var out = new Uint8Array(n);
    if (global.crypto && global.crypto.getRandomValues) global.crypto.getRandomValues(out);
    else for (var i = 0; i < n; i++) out[i] = Math.floor(Math.random() * 256);
    return Array.from(out);
  }

  // ---------------- Encryption2 ----------------
  function Encryption2(bluetoothName) {
    var a = ascii(bluetoothName);
    this.nameBytes = a;
    this.first16 = new Array(16).fill(0);
    for (var i = 0; i < Math.min(16, a.length); i++) this.first16[i] = a[i];
    this.fallbackPassword = a.length > 16 ? a.slice(a.length - 16, a.length) : this.first16.slice();
    // b131：名材料策略。PRE_COMM 初始掩码的密钥来源是「广播名」，但两个参考实现取法不同：
    //   'suffix' = 名字后 16 字节（NinebotDash / zyfzsi 方案，实机验证于 Gen2 车型如 MMAX90）
    //   'prefix' = 名字前 16 字节（NinebotDebug / EVWD1337 方案，即本项目原行为）
    // 名字 ≤16 字符时两者等价（都等于整名右补 0），故对 Mz MIX 无任何行为变化。
    // 名字更长时两者不同 → 掩码不同 → 车机不应答 PRE_COMM，这正是机械式二代配对失败的主因之一。
    this.variant = 'suffix';
    this.applyVariant();
    this.sessionKey = null;
    this.authParameter = null;
  }
  Encryption2.prototype.applyVariant = function () {
    var mat = this.variant === 'prefix' ? this.first16 : this.fallbackPassword;
    var key = sha1(concat(mat, APK_CONSTANT)).slice(0, 16);
    this.initialMask = aesBlock(key, APK_CONSTANT);
    this.keyMaterial = mat.slice();
  };
  Encryption2.prototype.setVariant = function (v) {
    if (!v || this.variant === v) return;
    this.variant = v;
    this.applyVariant();
  };
  Encryption2.prototype.establish = function (password16, auth16) {
    if (!password16 || password16.length !== 16) throw new Error('password must be 16 bytes');
    if (!auth16 || auth16.length !== 16) throw new Error('auth must be 16 bytes');
    this.sessionKey = sha1(concat(password16, auth16)).slice(0, 16);
    this.authParameter = auth16.slice();
  };
  Encryption2.prototype.establishPairing = function (auth16) { this.establish(this.fallbackPassword, auth16); };
  Encryption2.prototype.requireSession = function () {
    if (!this.sessionKey || !this.authParameter) throw new Error('Encryption2 session not established');
  };
  // 初始帧：明文 5A A5 len ... → wire = head + XOR(body, initialMask) + [00 00 ~sum_lo ~sum_hi 00 00]
  Encryption2.prototype.encryptInitial = function (plain) {
    if (plain.length < 3 || plain[0] !== 0x5A || plain[1] !== 0xA5) throw new Error('invalid plain frame');
    var body = plain.slice(3), encrypted = new Array(body.length), sum = 0;
    for (var i = 0; i < body.length; i++) {
      var v = body[i] & 255;
      encrypted[i] = v ^ this.initialMask[i & 15];
      sum = (sum + v) & 0xFFFF;
    }
    var comp = (~sum) & 0xFFFF;
    return concat(plain.slice(0, 3), encrypted, [0, 0, comp & 255, (comp >>> 8) & 255, 0, 0]);
  };
  Encryption2.prototype.decryptInitial = function (wire) {
    if (wire.length < 9) throw new Error('initial frame too short');
    var plain = wire.slice(0, wire.length - 6);
    for (var i = 3; i < plain.length; i++) plain[i] ^= this.initialMask[(i - 3) & 15];
    return plain;
  };
  Encryption2.prototype.nonce = function (counter) {
    var n = new Array(13).fill(0);
    n[2] = (counter >>> 8) & 255; n[3] = counter & 255;
    for (var i = 0; i < 8; i++) n[4 + i] = this.authParameter[i];
    return n;
  };
  Encryption2.prototype.counterXor = function (counter, body) {
    this.requireSession();
    var nonce = this.nonce(counter), out = new Array(body.length), blockIndex = 1;
    for (var offset = 0; offset < body.length; offset += 16, blockIndex++) {
      var block = new Array(16).fill(0);
      block[0] = 1;
      for (var i = 0; i < 13; i++) block[1 + i] = nonce[i];
      block[15] = blockIndex & 255;
      var mask = aesBlock(this.sessionKey, block);
      var n = Math.min(16, body.length - offset);
      for (var j = 0; j < n; j++) out[offset + j] = body[offset + j] ^ mask[j];
    }
    return out;
  };
  Encryption2.prototype.mac = function (counter, plain) {
    this.requireSession();
    var nonce = this.nonce(counter), block = new Array(16).fill(0);
    block[0] = 0x59;
    for (var i = 0; i < 13; i++) block[1 + i] = nonce[i];
    block[15] = (plain.length - 3) & 255;
    var state = aesBlock(this.sessionKey, block);
    var header = plain.slice(0, 3);
    state = aesBlock(this.sessionKey, xor(state, pad16(header), 16));
    for (var offset = 3; offset < plain.length; offset += 16) {
      var len = Math.min(16, plain.length - offset), bodyBlock = new Array(16).fill(0);
      for (var j = 0; j < len; j++) bodyBlock[j] = plain[offset + j];
      state = aesBlock(this.sessionKey, xor(state, bodyBlock, 16));
    }
    block[0] = 1; block[15] = 0;
    var mask = aesBlock(this.sessionKey, block), tag = new Array(4);
    for (var k = 0; k < 4; k++) tag[k] = state[k] ^ mask[k];
    return tag;
  };
  Encryption2.prototype.encryptFrame = function (counter, plain) {
    this.requireSession();
    if (plain.length < 3 || plain[0] !== 0x5A || plain[1] !== 0xA5) throw new Error('invalid plain frame');
    if (counter < 1 || counter > 0xFFFF) throw new Error('counter out of range');
    var body = this.counterXor(counter, plain.slice(3));
    var tag = this.mac(counter, plain);
    return concat(plain.slice(0, 3), body, tag, [(counter >>> 8) & 255, counter & 255]);
  };
  Encryption2.prototype.decryptFrame = function (wire) {
    this.requireSession();
    if (wire.length < 9) throw new Error('frame too short');
    var counter = ((wire[wire.length - 2] & 255) << 8) | (wire[wire.length - 1] & 255);
    var body = this.counterXor(counter, wire.slice(3, wire.length - 6));
    var plain = concat(wire.slice(0, 3), body);
    var expected = this.mac(counter, plain), valid = true;
    for (var i = 0; i < 4; i++) if (expected[i] !== wire[wire.length - 6 + i]) valid = false;
    return { counter: counter, valid: valid, plain: plain };
  };

  // ---------------- NinebotTea（OTA 容器加密/解密工具） ----------------
  function readIntLE(data, offset) {
    return (data[offset] | (data[offset + 1] << 8) | (data[offset + 2] << 16) | (data[offset + 3] << 24)) | 0;
  }
  function writeIntLE(data, offset, value) {
    data[offset] = value & 255;
    data[offset + 1] = (value >>> 8) & 255;
    data[offset + 2] = (value >>> 16) & 255;
    data[offset + 3] = (value >>> 24) & 255;
  }
  function teaChecksum(data, length) {
    var sum = 0;
    for (var off = 0; off < length; off += 4) sum = (sum + readIntLE(data, off)) | 0;
    var folded = (((sum >>> 16) & 0xFFFF) | ((sum & 0xFFFF) << 16)) | 0;
    return ~folded;
  }
  function teaInitialKey() {
    var key = new Array(4);
    for (var i = 0; i < 4; i++) key[i] = readIntLE(TEA_DEFAULT_KEY, i * 4);
    return key;
  }
  function teaUpdateKey(key) {
    var out = new Array(4);
    for (var i = 0; i < 4; i++) {
      var value = key[i], updated = 0;
      for (var b = 0; b < 4; b++) {
        var src = (value >>> (b * 8)) & 255;
        var t = (src + i * 4 + b) & 255;
        updated |= t << (b * 8);
      }
      out[i] = updated | 0;
    }
    return out;
  }
  function NinebotTea() {}
  NinebotTea.prototype.encrypt = function (input) {
    var aligned = (input.length + 3) & ~3;
    if ((aligned & 7) === 0) aligned += 4;
    var padded = input.slice();
    while (padded.length < aligned) padded.push(0);
    var data = padded.slice();
    var chk = teaChecksum(data, data.length);
    var tail = new Array(4); writeIntLE(tail, 0, chk);
    data = concat(data, tail);
    var out = new Array(data.length), key = teaInitialKey(), previous = new Array(8).fill(0), processed = 0;
    var DELTA = 0x9E3779B9;
    for (var offset = 0; offset < data.length; offset += 8) {
      if (processed === 1024) { key = teaUpdateKey(key); processed = 0; }
      var y = (readIntLE(data, offset) ^ readIntLE(previous, 0)) | 0;
      var z = (readIntLE(data, offset + 4) ^ readIntLE(previous, 4)) | 0;
      var sum = 0;
      for (var r = 0; r < 32; r++) {
        sum = (sum + DELTA) | 0;
        y = (y + ((((z << 4) + key[0]) ^ (z + sum)) ^ ((z >>> 5) + key[1]))) | 0;
        z = (z + ((((y << 4) + key[2]) ^ (y + sum)) ^ ((y >>> 5) + key[3]))) | 0;
      }
      writeIntLE(out, offset, y); writeIntLE(out, offset + 4, z);
      for (var p = 0; p < 8; p++) previous[p] = out[offset + p];
      processed += 8;
    }
    return out;
  };
  NinebotTea.prototype.decrypt = function (input) {
    if (input.length === 0 || input.length % 8 !== 0) throw new Error('encrypted firmware size must be multiple of 8');
    var plain = new Array(input.length), key = teaInitialKey(), previous = new Array(8).fill(0), processed = 0;
    var DELTA = 0x9E3779B9;
    for (var offset = 0; offset < input.length; offset += 8) {
      if (processed === 1024) { key = teaUpdateKey(key); processed = 0; }
      var y = readIntLE(input, offset), z = readIntLE(input, offset + 4);
      var sum = (DELTA * 32) | 0;
      for (var r = 0; r < 32; r++) {
        z = (z - ((((y << 4) + key[2]) ^ (y + sum)) ^ ((y >>> 5) + key[3]))) | 0;
        y = (y - ((((z << 4) + key[0]) ^ (z + sum)) ^ ((z >>> 5) + key[1]))) | 0;
        sum = (sum - DELTA) | 0;
      }
      writeIntLE(plain, offset, (y ^ readIntLE(previous, 0)) | 0);
      writeIntLE(plain, offset + 4, (z ^ readIntLE(previous, 4)) | 0);
      for (var p = 0; p < 8; p++) previous[p] = input[offset + p];
      processed += 8;
    }
    var expected = readIntLE(plain, plain.length - 4);
    var actual = teaChecksum(plain, plain.length - 4);
    if (expected !== actual) throw new Error('Ninebot TEA checksum mismatch');
    return plain.slice(0, plain.length - 4);
  };

  // ---------------- 车型目录（来自 VehicleModelCatalog.java） ----------------
  var MODEL_ENTRIES = [
    ['2PDE','MzMIX 2025'], ['2PDA','MzMAX 2025'], ['0WDA','MzMIX 2024'],
    ['2PDD','Mz110'], ['2VDA','MMAX110 Mk2'], ['2PDA','MMAX2 110P'],
    ['1RDA','MMAX2 110P'], ['1RDF','MMAX2 110P EVA'], ['N4DE','Dz110P'],
    ['N4DI','Dz110P Mk2'], ['1PDB','Kz110'], ['0KDK','F2z110 MAX'],
    ['0MDA','Cz90'], ['26DA','Fz1 60'], ['36DC','FZ330'], ['36DB','Fz3 110'],
    ['3QDB','Fz5 110'], ['4LDA','Mz3 30'], ['4LDB','Mz3 30闪骑'], ['2HDC','N3 70c']
  ];
  function normalizeSN(v) { return (v == null ? '' : String(v)).trim().toUpperCase(); }
  function modelFind(serial) {
    var s = normalizeSN(serial);
    if (s.length < 4) return null;
    var code = s.substring(0, 4), names = [];
    for (var i = 0; i < MODEL_ENTRIES.length; i++) {
      if (MODEL_ENTRIES[i][0] === code && names.indexOf(MODEL_ENTRIES[i][1]) < 0) names.push(MODEL_ENTRIES[i][1]);
    }
    if (!names.length) return null;
    return { code: code, names: names, display: names.join(' / ') };
  }
  function isKnownSerial(s) {
    s = normalizeSN(s);
    return /^[A-Z0-9]{15}$/.test(s) && !!modelFind(s.substring(0, 4));
  }
  function isVehicleCandidate(name) {
    if (!name) return false;
    if (name.indexOf('NBNavi') === 0) return false;
    return isKnownSerial(name) || /^0W[A-Z0-9]{12}$/.test(name);
  }
  function autoProfileFor(serial) {
    var code = normalizeSN(serial).substring(0, 4);
    if (code === '0WDA') return '未测试固件';
    if (code === '4LDA' || code === '4LDB') return 'MZ3 30';
    if (code === '36DC') return 'FZ330';
    if (code === '36DB') return 'Fz3 110';
    if (code === '2PDE' || code === '2PDD') return 'MZ MIX 25';
    if (code === '1RDA' || code === '1RDF') return 'Mmax2 110P';
    if (code === '2VDA') return 'MMax110 MK2';
    if (code === '0KDK') return 'F2z 110 Max';
    if (code === '0MDA') return 'Cz90';
    if (code === 'N9DP' || /^N9D[A-Z0-9]{10}$/.test(normalizeSN(serial))) return 'F90 / F90M / Fz110 / 老款 FZMix';
    // 2PDA 与 MzMAX 2025 / MMAX2 110P 重码，按上游 selectFirmwareForVehicle 约定不自动选方案以免误刷。
    return null;
  }

  // b148：主推适配车型中文标签（2024款 Mz MIX + 机械师二代 MMAX2 110P）。
  // 仅用于扫描列表 / 车型目录 / 设备卡的识别展示，不改变 autoProfileFor 的自动固件方案决策。
  // 2PDA 与 MzMAX 2025 重码，按上游 selectFirmwareForVehicle 约定标注两者、不自动选方案以免误刷。
  var FOCUS_CODES = ['0WDA', '1RDA', '1RDF', '2PDA'];
  function focusModelFor(serial) {
    var s = normalizeSN(serial);
    if (s.length < 4) return null;
    var code = s.substring(0, 4);
    if (code === '0WDA') return '2024款 Mz MIX';
    if (code === '1RDA' || code === '1RDF') return '机械师二代 MMAX2 110P';
    if (code === '2PDA') return '机械师二代 MMAX2 110P / MzMAX 2025（重码）';
    return null;
  }

  // ---------------- 固件目录（文件名/SHA256/大小/方案） ----------------
  var FIRMWARE_PROFILES = ["MZMIX2024","MZMAX2025","MZ3 30","FZ330","Fz3 110","Mmax2 110P","MMax110 MK2","MZ MIX 25","F2z 110","F2z 110 Max","Cz90","NZMIX","F90 / F90M / Fz110 / 老款 FZMix","VZ MIX","MZ1 30","未测试固件"];
  var FIRMWARE_CATALOG = {
    'CZ90_DIS_v1323_speed.bin': { sha256:'657e0498c52c3b9372eb41b84afc8543b04ec82545c63aaaa23d6df0c9bae927', size:438024, label:'Cz90 · DIS 显示解锁 v1323（第三方）', board:'DIS', profile:'Cz90' },
    'CZ90_DIS_v1323_stock.bin': { sha256:'9d214c1871fc2f4217e8e72eb7333d0ec6d1dfb6f70e89661e22c0fe2106c88d', size:438024, label:'Cz90 · DIS 原厂 v1323', board:'DIS', profile:'Cz90' },
    'DIS_WMDLB25FKA0960_v601_blueEncrypt.bin': { sha256:'7b1fe3e991e46bd17ae0f5bfd817efcaa00b94a4c895b58752c1e3742321e6f5', size:385024, label:'DIS 原厂 v601', board:'DIS', profile:'MZMIX2024' },
    'DIS_WMDLB25FKA0960_v601_display_full_v4_time_voltage_v1_blueEncrypt.bin': { sha256:'aa3f4c55aab061a9b5f76fc685369572c4e5a19d352325501c93997c66763260', size:385024, label:'DIS 显示解锁 + 时间电压 V1 (0xB1)', board:'DIS', profile:'MZMIX2024' },
    'DIS_WMDLB25FKA0960_v601_display_full_v4_time_voltage_v2_index33_blueEncrypt.bin': { sha256:'eefcb3c7a4a13f295e041a79b0ff09ac0cc434e37a0f8db7102446c5ae1c74dc', size:385024, label:'DIS 显示解锁 + 时间电压 V2 (0x33)', board:'DIS', profile:'未测试固件' },
    'DIS_WMDLB25FKA0960_v601_speed.bin': { sha256:'896707acff852ba2c8902ad6c9b424690130e72b3b2f5094ea0f0b3939b99973', size:385024, label:'DIS 速度解锁固件', board:'DIS', profile:'MZMIX2024' },
    'DIS_WMDLB25FKA0960_v601_time_voltage_v1_blueEncrypt.bin': { sha256:'406b2d3bc67ca73159d2308975d3db827d80671427859fbf133c3147034d803a', size:385024, label:'DIS 原厂 + 时间电压 V1 (0xB1)', board:'DIS', profile:'MZMIX2024' },
    'DIS_WMDLB25FKA0960_v601_time_voltage_v2_index33_blueEncrypt.bin': { sha256:'9374be930b5c176270a3c2e0001a9fbfe8b1ac5095c890a1db170822beaf23e5', size:385024, label:'DIS 原厂 + 时间电压 V2 (0x33)', board:'DIS', profile:'未测试固件' },
    'DIS_v601_v4_Lighting_BLE_v10_Rainbow_Strobe_blueEncrypt.bin': { sha256:'8518e04999eacaa852b7494fbae94b948fd790732d08d906cc55e93daf0dbeca', size:392968, label:'DIS 灯效 v10（彩虹爆闪）', board:'DIS', profile:'MZMIX2024' },
    'DIS_v601_v4_Lighting_BLE_v14_Settings_TFT_R4_blueEncrypt.bin': { sha256:'77c36de59ecd2dcea6e660bf70fddbd4611982922536879fa5ba96feeff4fd5c', size:392968, label:'DIS 灯效 v14 R4 + 设置（配套 v19.4 面板 · 支持车辆设置菜单）', board:'DIS', profile:'MZMIX2024' },
    'DIS_v601_v4_Lighting_BLE_v14_Settings_blueEncrypt.bin': { sha256:'17aa57aea3f6c1460d5287d249ea969ec3fc9bc8e2cbdb861e5659959077669a', size:392968, label:'DIS 灯效 v14 + 设置（旧版 · 不支持车辆设置菜单）', board:'DIS', profile:'MZMIX2024' },
    'DIS_v601_v4_Lighting_BLE_v7_blueEncrypt.bin': { sha256:'86c6906a5bc358d158902eb5a68ec6f907bdede15a8ec4c1679dd892b9a1691f', size:392968, label:'DIS 灯效 v7（基础灯效）', board:'DIS', profile:'MZMIX2024' },
    'DIS_v601_v4_Lighting_BLE_v8_Alternating_blueEncrypt.bin': { sha256:'ccf928b2641a2a0330bafdad909f0f5f8396ee6350fe00b8e1d8574ecbc5c5d7', size:392968, label:'DIS 灯效 v8（双色交替）', board:'DIS', profile:'MZMIX2024' },
    'DIS_v601_v4_Lighting_BLE_v9_Rainbow_blueEncrypt.bin': { sha256:'d568492960b319e03029b80f1828e8133211421801ec52fa6665608f190d8796', size:392968, label:'DIS 灯效 v9（彩虹）', board:'DIS', profile:'MZMIX2024' },
    'F2Z_110MAX_DIS_2401_lighting_base.bin': { sha256:'eee3fe2abb4b8f6d9bfd48ee614c2651f0749c97040eb074fe95f327917fedaa', size:430156, label:'F2z 110 Max · DIS 2401 灯效生成底包（春知寒）', board:'DIS', profile:'F2z 110 Max' },
    'F2Z_110MAX_DIS_2401_speed.bin': { sha256:'30f8b20f906e0fbe3b8988970099cb7aa4873ebe4c53358f57671ee8e0fb37e0', size:423320, label:'F2z 110 Max · DIS 2401 显示解锁', board:'DIS', profile:'F2z 110 Max' },
    'F2Z_110MAX_DIS_2401_stock.bin': { sha256:'d75f06bab03a5d5c774066b00f5dfb3878c66dee5dfe8e1d795459dbad4740f2', size:423320, label:'F2z 110 Max · DIS 2401 原厂', board:'DIS', profile:'F2z 110 Max' },
    'F2Z_110MAX_TFT_v342.bin': { sha256:'65973f1858607d63f0a0f2e98580fcb1f835e1afc5280c5bcfcae788775acfc1', size:1791552, label:'F2z 110 Max · TFT 彩屏 v342', board:'TFT', profile:'F2z 110 Max' },
    'F2Z_DIS_v865_25.bin': { sha256:'8ada27246f41818f41cc9333c0eff4798119b578fa7abb0e6c61165f21861672', size:412840, label:'F2z 110 · DIS v865 显示解锁 25（实车验证）', board:'DIS', profile:'F2z 110' },
    'F2Z_DIS_v865_rescue.bin': { sha256:'3737f0a709b95820035c4f44ec458784eaab8545e5068dded0aa653a5baf72c9', size:412840, label:'F2z 110 · DIS v865 跨刷救砖（RAW MZMIXVC1）', board:'DIS', profile:'F2z 110' },
    'F2Z_DIS_v865_stock.bin': { sha256:'67550fb0783ce6d202b0437d656d4a0c5049b34d567785166303061c66bea9d4', size:412840, label:'F2z 110 · DIS v865 原厂', board:'DIS', profile:'F2z 110' },
    'F90M_DIS_v2_5_11_speed.bin': { sha256:'a55c25797249abb41282b1095c1d096d46562d8d8e8e663c3e4d99c56ea9a12c', size:103688, label:'F90M · DIS v2.5.11 显示解锁', board:'DIS', profile:'F90 / F90M / Fz110 / 老款 FZMix' },
    'F90M_DIS_v2_5_11_stock.bin': { sha256:'f81b55eac73154d1d172dd04fd499adad5d2af99d95bb5639476117db5721e17', size:103688, label:'F90M · DIS v2.5.11 原厂', board:'DIS', profile:'F90 / F90M / Fz110 / 老款 FZMix' },
    'FZ330_DIS_61358_speed_v4.bin': { sha256:'911364703f9833233b3b25f21ce02428cae53942d85f029fe1f1bcb85bf0f7f0', size:404728, label:'FZ330 · DIS 61358 显示解锁 v4', board:'DIS', profile:'FZ330' },
    'FZ330_DIS_61358_stock.bin': { sha256:'87b9c481a582a1d8f7ee98728470778fda569b98ef75d44415e075ffdbc2d86d', size:404728, label:'FZ330 · DIS 61358 原厂', board:'DIS', profile:'FZ330' },
    'FZ3_110_DIS_v14_1_11_speed.bin': { sha256:'50e9ca9994b63bfc79838fe1b64b61970be5cf5f5dddf9264849f0616ccc720e', size:412776, label:'Fz3 110 · DIS v14.1.11 显示解锁（实车验证）', board:'DIS', profile:'Fz3 110' },
    'FZ3_110_DIS_v14_1_11_stock.bin': { sha256:'6517df9504977b51fd071415f57978ce337fef766abdae7f0cdf4d25277c25d4', size:412776, label:'Fz3 110 · DIS v14.1.11 原厂', board:'DIS', profile:'Fz3 110' },
    'MMAX110_MK2_stock.bin': { sha256:'ebfda3f868fcdd394e24c63cf28a8d69da78b1d9cd8ca5d5e1b7e5a50c9cbb86', size:434656, label:'MMAX110 Mk2 · DIS 原厂', board:'DIS', profile:'MMax110 MK2' },
    'MMAX2_110P_speed.bin': { sha256:'0e463517e5e06d547525681e459807b21bc81496dd5c38d7d322e5e330a82641', size:431312, label:'Mmax2 110P v6.4.1 解速（第三方）', board:'DIS', profile:'Mmax2 110P' },
    'MMAX2_110P_stock.bin': { sha256:'412b037f2ddc043316cfb90625535be7cca685c630ff4b65d0d29f38c536d28c', size:431312, label:'Mmax2 110P v6.4.1 原厂', board:'DIS', profile:'Mmax2 110P' },
    'MZ1_30_DIS_v2_0_4_speed_kw.bin': { sha256:'af40988b50df9ca53ca9f7d3587661e673ca4394d25ab6a44b678f5dbd1028d5', size:367104, label:'MZ1 30 · DIS v2.0.4 解锁（含功率）', board:'DIS', profile:'MZ1 30' },
    'MZ1_30_DIS_v2_0_4_stock.bin': { sha256:'01f9ae9a0d97ad2ec249cd91a7e3d6f72966a82d85221165a961a26fa35de80b', size:367104, label:'MZ1 30 · DIS v2.0.4 原厂', board:'DIS', profile:'MZ1 30' },
    'MZ3_30_TFT_v607_egg.bin': { sha256:'7f2810f16761186f21523a213d3c5a3bdf3430c1408f0dd57ff5a4ada0223d93', size:3891272, label:'MZ3 30 · TFT v607 彩蛋主题', board:'TFT', profile:'MZ3 30' },
    'MZ3_30_TFT_v607_stock.bin': { sha256:'3b5a729d2f7977b278bd0588fa9f93934cd593255ccc00df68ff369f127c4034', size:4019008, label:'MZ3 30 / MZMAX2025 / FZ330 / Fz3 110 · TFT v607 原厂（共用）', board:'TFT', profile:'MZ3 30' },
    'MZ3_30_original.bin': { sha256:'05ce8df3d7e987291254e627da1e5dcac31f27fdbb03bb125ce5d23c099cd1ac', size:418104, label:'MZ3 30 v2.37.8412 原厂', board:'DIS', profile:'MZ3 30' },
    'MZ3_30_speed.bin': { sha256:'120cae28f60ea52fcf0f595800867916f84127822aebfc741eb09438649a6d24', size:418104, label:'MZ3 30 v2.37.8412 解速（第三方）', board:'DIS', profile:'MZ3 30' },
    'MZ3_30_speed_toggle.bin': { sha256:'2525ee29e400560ed312f5c793b0e392b3385cfd13959441069f72be44a22919', size:418160, label:'MZ3 30 · 速度切换版', board:'DIS', profile:'MZ3 30' },
    'MZMAX2025_DIS_candidate.bin': { sha256:'1193810dc6e84fab9ebcdbff7bb91c771389c7f80ccad8a0d03e89953274480b', size:412736, label:'MZMAX2025 · DIS 候选固件（未验证 · 非完整解速）', board:'DIS', profile:'MZMAX2025' },
    'MZMIX25_speed.bin': { sha256:'c0023c8fbddc0ad9cc258203511becc8228633adf437f8a322c0b1369bc519bc', size:412736, label:'MZ MIX 25 v3.1.5 解速（第三方）', board:'DIS', profile:'MZ MIX 25' },
    'MZMIX25_stock.bin': { sha256:'10c06f9fb2fafeeefa9d6b5b5f2a23a571afa5b0392d961de9343c7299b835fe', size:412736, label:'MZ MIX 25 / MZMAX2025 · DIS v3.1.5 原厂', board:'DIS', profile:'MZ MIX 25' },
    'NZMIX_DIS_ThirdParty_PurpleStrobe.bin': { sha256:'6066979f355701cf663248c2269c828cb62013d2e1369154fe588c48b19c8747', size:102408, label:'NZMIX · DIS 第三方紫色爆闪', board:'DIS', profile:'NZMIX' },
    'NZMIX_DIS_v314_displayv4.bin': { sha256:'d074a84e0ce663bb2f620964222ac7c4d69b177df6d53a136374b70f42503d67', size:102408, label:'NZMIX · DIS v1.3.14 显示解锁 v4', board:'DIS', profile:'NZMIX' },
    'NZMIX_DIS_v314_stock.bin': { sha256:'3ac421aebd2fadc6026a8daa559b51108f7b76c91d9940c55c7da5866c98d380', size:102408, label:'NZMIX · DIS v1.3.14 原厂', board:'DIS', profile:'NZMIX' },
    'TFT_Z019CYX25E8C8297_v341_blueEncrypt.bin': { sha256:'6610f143cc2c11b0ede7815db923e775f0751aea42653995b7eb063c02583bfa', size:1791280, label:'TFT 彩屏 v341 原厂', board:'TFT', profile:'MZMIX2024' },
    'TFT_Z019CYX25E8C8297_v341_power_panel_v17_blueEncrypt.bin': { sha256:'5d0d1864988425474c3e712601915f7e7b07e0c43cdfce8267c58a31862a8310', size:1796400, label:'TFT 电压/电流/功率面板 v17（旧版 · 未实车验证）', board:'TFT', profile:'MZMIX2024' },
    'TFT_Z019CYX25E8C8297_v341_practical_v19_4_blueEncrypt.bin': { sha256:'3fe2124b494fe8e9a001c9b6fc512995f04c1e97057f73c4704e0db46cd1bed0', size:1812784, label:'TFT 实用菜单 v19.4（配套 v14 R4 灯效 · 实车通讯未验证）', board:'TFT', profile:'MZMIX2024' },
    'VZMIX_DIS_v3_2_7_speed.bin': { sha256:'99d1da481d9b840d6dc93832f6f8b0e861500fe8c97161cdbf709e387fe23e62', size:99888, label:'VZ MIX · DIS v3.2.7 显示解锁', board:'DIS', profile:'VZ MIX' },
    'VZMIX_DIS_v3_2_7_stock.bin': { sha256:'c6fec3c61b19a26b4b8e0c13e858a9d1d9ef21780ac816309944a8869b08734c', size:99888, label:'VZ MIX · DIS v3.2.7 原厂', board:'DIS', profile:'VZ MIX' },
  };
  function sha256Hex(bytes) {
    var u8 = Uint8Array.from(bytes);
    if (global.crypto && global.crypto.subtle && global.crypto.subtle.digest) {
      return global.crypto.subtle.digest('SHA-256', u8).then(function (buf) {
        return hex(Array.from(new Uint8Array(buf))).toLowerCase();
      });
    }
    return Promise.resolve(fromWA(CryptoJS.SHA256(toWA(bytes))).map(function (b) { return ('0' + b.toString(16)).slice(-2); }).join(''));
  }
  function identifyFirmware(sha) {
    if (!sha) return null;
    sha = sha.toLowerCase();
    for (var name in FIRMWARE_CATALOG) {
      if (FIRMWARE_CATALOG[name].sha256 === sha) return Object.assign({ name: name }, FIRMWARE_CATALOG[name]);
    }
    return null;
  }
  function profileAssets(profile) {
    if (profile === 'MZMIX2024' || profile === '未测试固件') {
      var v2 = profile === '未测试固件';
      return {
        stock: v2 ? 'DIS_WMDLB25FKA0960_v601_time_voltage_v2_index33_blueEncrypt.bin' : 'DIS_WMDLB25FKA0960_v601_blueEncrypt.bin',
        speed: 'DIS_WMDLB25FKA0960_v601_speed.bin',
        voltageStock: v2 ? 'DIS_WMDLB25FKA0960_v601_time_voltage_v2_index33_blueEncrypt.bin' : 'DIS_WMDLB25FKA0960_v601_time_voltage_v1_blueEncrypt.bin',
        voltageUnlock: v2 ? 'DIS_WMDLB25FKA0960_v601_display_full_v4_time_voltage_v2_index33_blueEncrypt.bin' : 'DIS_WMDLB25FKA0960_v601_display_full_v4_time_voltage_v1_blueEncrypt.bin',
        tft: 'TFT_Z019CYX25E8C8297_v341_blueEncrypt.bin',
        lighting: 'DIS_v601_v4_Lighting_BLE_v14_Settings_TFT_R4_blueEncrypt.bin',
        powerPanel: 'TFT_Z019CYX25E8C8297_v341_practical_v19_4_blueEncrypt.bin',
        hasTft: true, isMzMix: true
      };
    }
    if (profile === 'MZ3 30') return { stock:'MZ3_30_original.bin', speed:'MZ3_30_speed.bin', hasTft:false, isMzMix:false };
    if (profile === 'Mmax2 110P') return { stock:'MMAX2_110P_stock.bin', speed:'MMAX2_110P_speed.bin', hasTft:false, isMzMix:false };
    if (profile === 'MZ MIX 25') return { stock:'MZMIX25_stock.bin', speed:'MZMIX25_speed.bin', hasTft:false, isMzMix:false };
    // web-b151：其余方案按 FIRMWARE_CATALOG.profile 动态聚合 stock/speed/tft，覆盖上游全 16 方案。
    var pool = Object.keys(FIRMWARE_CATALOG).filter(function (n) { return FIRMWARE_CATALOG[n].profile === profile; });
    if (!pool.length) return null;
    function pick(re, exclude) {
      for (var i = 0; i < pool.length; i++) {
        if (re.test(pool[i]) && (!exclude || !exclude.test(pool[i]))) return pool[i];
      }
      return null;
    }
    var stock = pick(/(stock|original|_v601_blueEncrypt)/i, /(speed|unlock|display|egg|toggle|candidate|lighting|rescue|base|25\.bin)/i) || pool[0];
    var speed = pick(/(speed|unlock|_25\.bin)/i);
    var tft = pick(/TFT_/i);
    return { stock: stock, speed: speed, stockTft: tft, hasTft: !!tft, isMzMix: false, dynamic: true };
  }

  // ---------------- IAP 帧构造（Encryption2 会话内） ----------------
  var PROTOCOL2_BT_ID = 0x3E, DIS_BOARD_ID = 0x01, TFT_BOARD_ID = 0x23;
  var CMD_IAP_BEGIN = 7, CMD_IAP_WRITE = 8, CMD_IAP_CRC = 9, CMD_IAP_RESET = 10, CMD_WRITE_NR = 3;
  function buildBoardPlainFrame(boardId, command, index, data) {
    if (data.length > 255) throw new Error('IAP 单包数据超过 255 字节');
    return concat([0x5A, 0xA5, data.length, PROTOCOL2_BT_ID, boardId & 255, command & 255, index & 255], data);
  }
  function iapCrc(data) {
    var sum = 0;
    for (var i = 0; i < data.length; i++) sum += data[i] & 255;
    return ~sum;
  }
  function isIapAckCommand(c) { return c >= CMD_IAP_BEGIN && c <= 11; }
  function parsePlainFrame(plain) {
    if (plain.length < 7 || plain[0] !== 0x5A || plain[1] !== 0xA5) return null;
    var len = plain[2];
    if (plain.length !== len + 7) return null;
    return { len: len, source: plain[3], target: plain[4], command: plain[5], index: plain[6], status: plain[6], data: plain.slice(7) };
  }

  // ---- 通用工具（从老协议栈迁移；NB 独立运行不依赖 protocol.js）----
  // 九号原厂胎压：压力 8bit×0.02bar（0=无传感器），温度 8bit−40℃；低字节后轮/高字节前轮
  function decodeTire(data) {
    if (!data || data.length < 4) return null;
    var best = null;
    for (var off = 0; off + 3 < data.length; off++) {
      var rp = data[off], fp = data[off + 1], rt = data[off + 2], ft = data[off + 3];
      var fb = fp * 0.02, rb = rp * 0.02, fv = ft - 40, rv = rt - 40;
      var okF = fp === 0 || (fb >= 1.2 && fb <= 3.6);
      var okR = rp === 0 || (rb >= 1.2 && rb <= 3.6);
      var okT = (fp === 0 || (fv >= -10 && fv <= 90)) && (rp === 0 || (rv >= -10 && rv <= 90));
      if (!okF || !okR || !okT) continue;
      var score = (fp && rp ? 3 : 0) + (fp === rp ? 1 : 0) + (fv >= 0 && fv <= 60 ? 1 : 0) + (rv >= 0 && rv <= 60 ? 1 : 0);
      if (!best || score > best.score) best = { score: score, frontBar: fp ? Math.round(fb * 100) / 100 : null,
        rearBar: rp ? Math.round(rb * 100) / 100 : null, frontTemp: fp ? fv : null, rearTemp: rp ? rv : null,
        off: off, raw: [fp, rp, ft, rt] };
    }
    return best;
  }
  var OCV_TABLES = {
    liion: [3.20, 3.48, 3.58, 3.63, 3.67, 3.72, 3.78, 3.86, 3.95, 4.06, 4.20],
    lifepo4: [2.85, 3.12, 3.20, 3.23, 3.25, 3.27, 3.29, 3.31, 3.33, 3.36, 3.50],
    leadacid: [10.5, 11.4, 11.75, 11.98, 12.16, 12.32, 12.48, 12.64, 12.80, 12.98, 13.2]
  };
  function lookupOCV(perCell, chemistry) {
    var t = OCV_TABLES[chemistry] || OCV_TABLES.liion;
    if (perCell <= t[0]) return 0;
    if (perCell >= t[t.length - 1]) return 100;
    for (var i = 0; i < t.length - 1; i++) {
      if (perCell >= t[i] && perCell <= t[i + 1]) return i * 10 + 10 * (perCell - t[i]) / Math.max(t[i + 1] - t[i], 0.0001);
    }
    return 0;
  }
  function estimateSOC(voltage, powerWatts, config) {
    var nominal = config.nominalVoltage > 0 ? config.nominalVoltage : (voltage > 66 ? 72 : voltage > 54 ? 60 : 48);
    var r = 0.030 * (20.0 / Math.max(1, config.capacityAh));
    if (config.chemistry === 'lifepo4') r *= 0.7;
    else if (config.chemistry === 'leadacid') r *= 1.6;
    var current = Math.abs(powerWatts) < config.lowLoadThresholdWatts ? 0 : Math.abs(powerWatts) / Math.max(voltage, 1);
    var compensated = voltage + current * r;
    var perCell = (config.chemistry === 'leadacid') ? compensated / Math.max(1, Math.floor(nominal / 12)) : compensated / Math.max(1, config.seriesCount);
    var exact = lookupOCV(perCell, config.chemistry);
    return { percent: Math.round(exact), exact: exact, compensated: compensated, perCell: perCell, nominal: nominal };
  }

  // ---------------- 档位解码（DIS 0x01:0x09 set_gear）----------------
  // 来源：zyfzsi/NinebotDash v1.6.7+（实车验证于 Mz330 + DIS 固件）。
  // 寄存器返回 1~2 字节小端（0x0000..0x000F），低字节为档位值，高字节必须为 0。
  // Dz110P Mk2（SN 前缀 N4DI）沿用自有显示标签：2=C 3=F 5=x1 6=x2。
  var GEAR_LABEL_BASE = { 0: 'A', 1: 'E', 2: 'D', 3: 'S', 4: '4', 5: 'X1', 6: 'X2' };
  var GEAR_LABEL_DZ110PMK2 = { 0: 'A', 1: 'E', 2: 'C', 3: 'F', 4: '4', 5: 'x1', 6: 'x2' };
  /// Dz110P Mk2 判定：SN 前四位 N4DI。
  function usesDz110PMk2GearLabels(serial) {
    var s = normalizeSN(serial);
    return s.indexOf('N4DI') === 0;
  }
  /// 档位原始值 → 紧凑标签；越界返回 null。
  function decodeGear(raw, serial) {
    if (raw === null || raw === undefined || !isFinite(raw)) return null;
    var v = Math.trunc(raw);
    if (v < 0 || v > 15) return null;
    var table = usesDz110PMk2GearLabels(serial) ? GEAR_LABEL_DZ110PMK2 : GEAR_LABEL_BASE;
    return table[v] || ('G' + v);
  }

  global.NinebotDebugProtocol = {
    Encryption2: Encryption2, NinebotTea: NinebotTea,
    hex: hex, fromHex: fromHex, ascii: ascii, sha1: sha1, aesBlock: aesBlock, randomBytes: randomBytes,
    decodeTire: decodeTire, OCV_TABLES: OCV_TABLES, lookupOCV: lookupOCV, estimateSOC: estimateSOC,
    decodeGear: decodeGear, usesDz110PMk2GearLabels: usesDz110PMk2GearLabels,
    MODEL_ENTRIES: MODEL_ENTRIES, modelFind: modelFind, isKnownSerial: isKnownSerial,
    isVehicleCandidate: isVehicleCandidate, autoProfileFor: autoProfileFor,
    FOCUS_CODES: FOCUS_CODES, focusModelFor: focusModelFor,
    FIRMWARE_PROFILES: FIRMWARE_PROFILES, FIRMWARE_CATALOG: FIRMWARE_CATALOG,
    sha256Hex: sha256Hex, identifyFirmware: identifyFirmware, profileAssets: profileAssets,
    buildBoardPlainFrame: buildBoardPlainFrame, iapCrc: iapCrc, isIapAckCommand: isIapAckCommand,
    parsePlainFrame: parsePlainFrame,
    CONST: { APK_CONSTANT:APK_CONSTANT, TEA_DEFAULT_KEY:TEA_DEFAULT_KEY,
      PROTOCOL2_BT_ID:PROTOCOL2_BT_ID, DIS_BOARD_ID:DIS_BOARD_ID, TFT_BOARD_ID:TFT_BOARD_ID,
      CMD_IAP_BEGIN:CMD_IAP_BEGIN, CMD_IAP_WRITE:CMD_IAP_WRITE, CMD_IAP_CRC:CMD_IAP_CRC, CMD_IAP_RESET:CMD_IAP_RESET, CMD_WRITE_NR:CMD_WRITE_NR }
  };
  if (typeof module !== 'undefined' && module.exports) module.exports = global.NinebotDebugProtocol;
})(typeof window !== 'undefined' ? window : globalThis);
