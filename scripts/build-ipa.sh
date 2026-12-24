#!/bin/bash
# build-ipa.sh — build 仓储工作台 WorkHub (single app target) unsigned and
# package it as an unsigned IPA.
#
# Usage: bash scripts/build-ipa.sh  (run from the repo root)
# Output: build/WorkHub-unsigned.ipa
set -euo pipefail

cd "$(dirname "$0")/.."

echo "=== Build unit tests (compile check; no simulator on this runner) ==="
mkdir -p build
if ! xcodebuild build-for-testing -project WorkHub.xcodeproj \
  -scheme WorkHub \
  -configuration Debug \
  -sdk iphoneos \
  -derivedDataPath build/dd-test \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  > build/test-build.log 2>&1; then
  echo "❌ 测试编译失败，错误如下："
  grep -B3 -A8 -E "error:" build/test-build.log | head -150
  exit 1
fi
tail -5 build/test-build.log

echo "=== Build (unsigned app bundle, Release) ==="
xcodebuild -project WorkHub.xcodeproj \
  -scheme WorkHub \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath build/dd \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

echo "=== Package Payload ==="
APP_PATH="build/dd/Build/Products/Release-iphoneos/WorkHub.app"
if [ ! -d "$APP_PATH" ]; then
  echo "❌ 找不到 $APP_PATH"
  exit 1
fi
mkdir -p build/Payload
rm -rf build/Payload/WorkHub.app
cp -R "$APP_PATH" build/Payload/
# 相机权限说明：原生扫码要用，缺了扫码会被系统拒绝。
/usr/bin/plutil -remove NSCameraUsageDescription build/Payload/WorkHub.app/Info.plist 2>/dev/null || true
/usr/bin/plutil -insert NSCameraUsageDescription -string '扫描车架号和条码，用于仓储查询、入库、出库和车架号识别。' build/Payload/WorkHub.app/Info.plist

# 定位/相册权限说明（车架号扫码水印与预调表保存二维码要用）
/usr/bin/plutil -remove NSLocationWhenInUseUsageDescription build/Payload/WorkHub.app/Info.plist 2>/dev/null || true
/usr/bin/plutil -insert NSLocationWhenInUseUsageDescription -string '需要访问位置，用于拍照图片水印显示地址，并把 GPS 定位写入照片信息（EXIF）' build/Payload/WorkHub.app/Info.plist
/usr/bin/plutil -remove NSPhotoLibraryUsageDescription build/Payload/WorkHub.app/Info.plist 2>/dev/null || true
/usr/bin/plutil -insert NSPhotoLibraryUsageDescription -string '需要相册权限来选择二维码图片' build/Payload/WorkHub.app/Info.plist
/usr/bin/plutil -remove NSPhotoLibraryAddUsageDescription build/Payload/WorkHub.app/Info.plist 2>/dev/null || true
/usr/bin/plutil -insert NSPhotoLibraryAddUsageDescription -string '保存扫码水印照片和微信登录二维码到相册。' build/Payload/WorkHub.app/Info.plist
/usr/bin/plutil -remove LSApplicationQueriesSchemes build/Payload/WorkHub.app/Info.plist 2>/dev/null || true
/usr/bin/plutil -insert LSApplicationQueriesSchemes -xml '<array><string>mqq</string><string>mqqapi</string></array>' build/Payload/WorkHub.app/Info.plist
# 声明支持简体中文，系统弹窗才显示中文；zh-Hans.lproj 也在源码里，双保险。
/usr/bin/plutil -remove CFBundleLocalizations build/Payload/WorkHub.app/Info.plist 2>/dev/null || true
/usr/bin/plutil -insert CFBundleLocalizations -xml '<array><string>zh-Hans</string><string>en</string></array>' build/Payload/WorkHub.app/Info.plist
cd build
rm -f WorkHub-unsigned.ipa
zip -qr WorkHub-unsigned.ipa Payload
ls -lh WorkHub-unsigned.ipa
echo "✅ build/WorkHub-unsigned.ipa"
