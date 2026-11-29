#!/usr/bin/env bash
# 在 Mac 上本地产出未签名 IPA（Sideloadly 自签用）。
# 用法： bash build-ipa.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

echo "==> 环境检查"
command -v xcodebuild >/dev/null || { echo "缺少 Xcode/xcodebuild"; exit 1; }
if command -v xcodegen >/dev/null 2>&1; then
  echo "xcodegen: $(xcodegen --version)"
else
  echo "缺少 xcodegen，安装：brew install xcodegen"; exit 1
fi
xcodebuild -version | head -3

echo "==> 生成工程"
xcodegen generate --spec project.yml

echo "==> 编译（未签名）"
xcodebuild -project MzMixKit.xcodeproj \
  -scheme MzMixKit \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" PROVISIONING_PROFILE_SPECIFIER="" \
  build

echo "==> 打包 IPA"
APP="$(find build/DerivedData/Build/Products/Release-iphoneos -maxdepth 1 -name '*.app' -type d | head -1)"
test -n "$APP" || { echo "未找到 .app 产物"; exit 1; }
rm -rf build/ipa/Payload
mkdir -p build/ipa/Payload
cp -R "$APP" build/ipa/Payload/
(cd build/ipa && zip -qry ../MzMixKit-unsigned.ipa Payload)

echo "==> 完成"
shasum -a 256 build/MzMixKit-unsigned.ipa
ls -lh build/MzMixKit-unsigned.ipa
echo "下一步：用 Sideloadly 打开 build/MzMixKit-unsigned.ipa，Apple ID 签名安装。"
