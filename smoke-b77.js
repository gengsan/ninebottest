/* smoke-b77.js — IPA b77 nbMix 颜色单位修复冒烟测试 */
const fs = require('fs');
const path = require('path');
let pass = 0, fail = 0;
function ok(name, cond, extra) {
  if (cond) { pass++; console.log('  PASS ' + name + (extra !== undefined ? ' [' + extra + ']' : '')); }
  else { fail++; console.log('  FAIL ' + name + (extra !== undefined ? ' [' + extra + ']' : '')); }
}
const ROOT = __dirname;
const SW = path.join(ROOT, 'MzMixKit');
const themes = fs.readFileSync(path.join(SW, 'Render', 'NBDashThemes.swift'), 'utf8');
const plist = fs.readFileSync(path.join(SW, 'Info.plist'), 'utf8');
const apps = JSON.parse(fs.readFileSync(path.join(ROOT, 'apps.json'), 'utf8'));

console.log('== 1. nbMix 单位修复 ==');
ok('hx 乘回 255: Int((n * 255).rounded())', /Int\(\(n \* 255\)\.rounded\(\)\)/.test(themes));
const hxBody = (themes.match(/func hx\([^)]*\) -> String \{[\s\S]*?\}/) || [''])[0];
ok('hx 函数体内无旧错误写法 Int(n.rounded())', !/Int\(n\.rounded\(\)\)/.test(hxBody), hxBody.replace(/\s+/g,' ').slice(0,80));
ok('含 b77 修复注释', /b77 修复/.test(themes));
ok('nbRGBOf 归一化为 0~1 (/255)', /\/ 255/.test(themes));
ok('nbMix 三处调用仍在', (themes.match(/nbMix\(/g) || []).length >= 4, (themes.match(/nbMix\(/g) || []).length);

console.log('== 2. 颜色算法数值验证（模拟 Swift nbMix 修复后） ==');
// 模拟 Swift：nbRGBOf 返回 0~1，hx 乘回 255
function rgb01(s){s=s.replace('#','');return [0,2,4].map(i=>parseInt(s.slice(i,i+2),16)/255);}
function hx(n){return Math.max(0,Math.min(255,Math.round(n*255))).toString(16).padStart(2,'0');}
function mix(a,b,t){const x=rgb01(a),y=rgb01(b);return '#'+hx(x[0]+(y[0]-x[0])*t)+hx(x[1]+(y[1]-x[1])*t)+hx(x[2]+(y[2]-x[2])*t);}
const c='#00ecff',c2='#8a5cff',c3='#ff2eb0';
const speed0=mix('#ffffff',mix(c,c3,0),0.45);
ok('hyper 速度色 frac=0 非黑', speed0 !== '#010101' && parseInt(speed0.slice(1,3),16) > 0x40, speed0);
ok('hyper 速度色 frac=0 亮青通道 G>0x80', parseInt(speed0.slice(3,5),16) > 0x80, speed0);
ok('hyper 速度色 frac=0.8 偏亮粉 R>0x80', parseInt(mix('#ffffff',mix(c,c3,0.8),0.45).slice(1,3),16) > 0x80, mix('#ffffff',mix(c,c3,0.8),0.45));
ok('cyber 环渐变非黑', mix(c,c2,0.5) !== '#000101', mix(c,c2,0.5));

console.log('== 3. 版本 b77 / v1.4.12 ==');
ok('Info.plist 1.4.12', /1\.4\.12/.test(plist));
ok('apps.json build 77', apps.apps[0].versions[0].build === 77, apps.apps[0].versions[0].build);
ok('apps.json version 1.4.12', apps.apps[0].versions[0].version === '1.4.12');

console.log('\n结果: ' + pass + ' PASS, ' + fail + ' FAIL');
process.exit(fail ? 1 : 0);
