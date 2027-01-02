#!/bin/bash
# 构建 FnNAS.app（宿主 + FileProvider 扩展），ad-hoc 签名
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
BUILD="$ROOT/build"
APP="$BUILD/FnNAS.app"
APPEX="$APP/Contents/PlugIns/FnNASFileProvider.appex"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APPEX/Contents/MacOS"

echo "== 编译宿主 App =="
swiftc -O -swift-version 5 \
  "$ROOT/sources/Shared/FnOSClient.swift" \
  "$ROOT/sources/Shared/FNConnectResolver.swift" \
  "$ROOT/sources/Shared/SharedConfig.swift" \
  "$ROOT/sources/Shared/ProviderSettings.swift" \
  "$ROOT/sources/Shared/AccountStore.swift" \
  "$ROOT/sources/Shared/CancelIPC.swift" \
  "$ROOT/sources/Host/SettingsUI.swift" \
  "$ROOT/sources/Host/main.swift" \
  -o "$APP/Contents/MacOS/FnNAS"

echo "== 编译 FileProvider 扩展 =="
swiftc -O -swift-version 5 -parse-as-library \
  "$ROOT/sources/Shared/FnOSClient.swift" \
  "$ROOT/sources/Shared/FNConnectResolver.swift" \
  "$ROOT/sources/Shared/SharedConfig.swift" \
  "$ROOT/sources/Shared/ProviderSettings.swift" \
  "$ROOT/sources/Shared/AccountStore.swift" \
  "$ROOT/sources/Shared/CancelIPC.swift" \
  "$ROOT/sources/Extension/FnOSItem.swift" \
  "$ROOT/sources/Extension/FnOSEnumerator.swift" \
  "$ROOT/sources/Extension/FileProviderExtension.swift" \
  "$ROOT/sources/Extension/StreamSession.swift" \
  -Xlinker -e -Xlinker _NSExtensionMain -lextension \
  -o "$APPEX/Contents/MacOS/FnNASFileProvider"

cp "$ROOT/sources/Host/Info.plist" "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp -R "$ROOT/sources/Host/zh-Hans.lproj" "$APP/Contents/Resources/zh-Hans.lproj"
cp "$ROOT/sources/Extension/Info.plist" "$APPEX/Contents/Info.plist"

echo "== 图标 =="
if [ -f "$ROOT/sources/Host/AppIcon.icns" ]; then
  mkdir -p "$APP/Contents/Resources" "$APPEX/Contents/Resources"
  cp "$ROOT/sources/Host/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
  cp "$ROOT/sources/Host/AppIcon.icns" "$APPEX/Contents/Resources/AppIcon.icns"
  plutil -replace CFBundleIconFile -string AppIcon "$APP/Contents/Info.plist"
  plutil -replace CFBundleIconFile -string AppIcon "$APPEX/Contents/Info.plist"
else
  echo "（缺少 sources/Host/AppIcon.icns，跳过图标）"
fi

echo "== 签名 =="
codesign --force --sign - --timestamp=none \
  --entitlements "$ROOT/entitlements/extension.plist" \
  "$APPEX" >/dev/null 2>&1 || codesign --force --sign - --entitlements "$ROOT/entitlements/extension.plist" "$APPEX"
codesign --force --sign - --timestamp=none \
  --entitlements "$ROOT/entitlements/host.plist" \
  "$APP" >/dev/null 2>&1 || codesign --force --sign - --entitlements "$ROOT/entitlements/host.plist" "$APP"

echo "✅ 构建完成: $APP"
