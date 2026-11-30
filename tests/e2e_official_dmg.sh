#!/bin/bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SHOTTR_DMG_URL="https://shottr.cc/dl/Shottr-1.10.0.dmg"
BETA_PKG_URL="https://shottr.cc/dl/Shottr-1.10.0b.pkg"
TMP_ROOT="$(mktemp -d)"
MOUNT_POINT="$TMP_ROOT/mount"
BACKUP_DIR="$TMP_ROOT/backups"
LIPO="$(xcrun -f lipo)"
OTOOL="$(xcrun -f otool)"

cleanup() {
  set +e
  hdiutil detach "$MOUNT_POINT" >/dev/null 2>&1 || true
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

mkdir -p "$MOUNT_POINT" "$BACKUP_DIR"

assert_supported_app() {
  local app="$1" expected_build="$2"
  [ -d "$app" ]
  [ "$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")" = "1.10.0" ]
  [ "$(plutil -extract CFBundleVersion raw -o - "$app/Contents/Info.plist")" = "$expected_build" ]
  codesign --verify --deep --strict "$app"
  spctl --assess --type execute "$app"
  "$LIPO" -archs "$app/Contents/MacOS/Shottr" | grep -Fwq arm64
  "$LIPO" -archs "$app/Contents/MacOS/Shottr" | grep -Fwq x86_64
}

run_installer() {
  local app="$1"
  SHOTTR_ZH_BACKUP_DIR="$BACKUP_DIR" \
  SHOTTR_ZH_SKIP_TCC=1 \
  SHOTTR_ZH_SKIP_LAUNCH=1 \
  SHOTTR_ZH_SKIP_PROCESS_CONTROL=1 \
    "$REPO_ROOT/install.sh" "$app"
}

run_uninstaller() {
  local app="$1"
  SHOTTR_ZH_BACKUP_DIR="$BACKUP_DIR" \
  SHOTTR_ZH_SKIP_TCC=1 \
  SHOTTR_ZH_SKIP_LAUNCH=1 \
  SHOTTR_ZH_SKIP_PROCESS_CONTROL=1 \
    "$REPO_ROOT/uninstall.sh" "$app"
}

exercise_app() {
  local app="$1" label="$2"
  local ORIGINAL_SHA DYLIB DICT BIN MARKER BACKUP_APP ENT_DUMP FINAL_LOADS FINAL_SHA

  echo "--- 测试来源: $label ---"
  BIN="$app/Contents/MacOS/Shottr"
  ORIGINAL_SHA="$(shasum -a 256 "$BIN" | awk '{print $1}')"

  # 部署后故障注入必须完整回滚官方应用
  if SHOTTR_ZH_BACKUP_DIR="$BACKUP_DIR" \
     SHOTTR_ZH_SKIP_TCC=1 \
     SHOTTR_ZH_SKIP_LAUNCH=1 \
     SHOTTR_ZH_SKIP_PROCESS_CONTROL=1 \
     SHOTTR_ZH_TEST_FAIL_AFTER_DEPLOY=1 \
       "$REPO_ROOT/install.sh" "$app"; then
    echo "installer failpoint unexpectedly succeeded" >&2
    exit 1
  fi
  codesign --verify --deep --strict "$app"
  spctl --assess --type execute "$app"
  [ "$(shasum -a 256 "$BIN" | awk '{print $1}')" = "$ORIGINAL_SHA" ]
  [ ! -d "$app/Contents/Frameworks" ]

  run_installer "$app"

  DYLIB="$app/Contents/Frameworks/shottr_zh.dylib"
  DICT="$app/Contents/Resources/zh_dict.plist"
  [ -f "$DYLIB" ]
  [ -f "$DICT" ]
  [ "$("$OTOOL" -arch all -L "$BIN" | grep -Fc '@executable_path/../Frameworks/shottr_zh.dylib')" -eq 2 ]
  DYLIB_ARCHS="$("$LIPO" -archs "$DYLIB")"
  grep -Fwq arm64 <<<"$DYLIB_ARCHS"
  grep -Fwq x86_64 <<<"$DYLIB_ARCHS"
  DYLIB_BUILD="$(vtool -show-build "$DYLIB")"
  grep -Fq 'minos 15.0' <<<"$DYLIB_BUILD"
  codesign --verify --deep --strict "$app"

  # 关键回归门禁：重签后必须关闭库校验，否则 ad-hoc 汉化库会被 dyld 拒绝。
  ENT_DUMP="$(codesign -d --entitlements - "$app" 2>/dev/null || true)"
  grep -Fq 'com.apple.security.cs.disable-library-validation' <<<"$ENT_DUMP"
  grep -Fq 'com.apple.security.cs.allow-unsigned-executable-memory' <<<"$ENT_DUMP"

  if xattr -p com.apple.quarantine "$app" >/dev/null 2>&1; then
    echo "quarantine attribute was not cleared" >&2
    exit 1
  fi

  MARKER="$app/Contents/Resources/shottr_zh_backup_id"
  [ -f "$MARKER" ]
  BACKUP_APP="$BACKUP_DIR/$(sed -n '1p' "$MARKER")"
  codesign --verify --deep --strict "$BACKUP_APP"
  BACKUP_SIGNATURE="$(codesign -dv --verbose=4 "$BACKUP_APP" 2>&1)"
  grep -Fq 'TeamIdentifier=2Y683PRQWN' <<<"$BACKUP_SIGNATURE"
  spctl --assess --type execute "$BACKUP_APP"

  # 重复安装幂等，且复用同一份完整官方备份
  BACKUP_SHA="$(shasum -a 256 "$BACKUP_APP/Contents/MacOS/Shottr" | awk '{print $1}')"
  run_installer "$app"
  [ "$(shasum -a 256 "$BACKUP_APP/Contents/MacOS/Shottr" | awk '{print $1}')" = "$BACKUP_SHA" ]
  [ "$("$OTOOL" -arch all -L "$BIN" | grep -Fc '@executable_path/../Frameworks/shottr_zh.dylib')" -eq 2 ]

  run_uninstaller "$app"

  FINAL_LOADS="$("$OTOOL" -arch all -L "$BIN")"
  if grep -Fq shottr_zh <<<"$FINAL_LOADS"; then
    echo "injected load command survived uninstall" >&2
    exit 1
  fi
  [ ! -e "$DYLIB" ]
  [ ! -e "$DICT" ]
  [ ! -e "$MARKER" ]
  [ ! -d "$app/Contents/Frameworks" ]
  codesign --verify --deep --strict "$app"
  FINAL_SIGNATURE="$(codesign -dv --verbose=4 "$app" 2>&1)"
  grep -Fq 'TeamIdentifier=2Y683PRQWN' <<<"$FINAL_SIGNATURE"
  spctl --assess --type execute "$app"
  FINAL_SHA="$(shasum -a 256 "$BIN" | awk '{print $1}')"
  [ "$FINAL_SHA" = "$ORIGINAL_SHA" ]

  echo "--- $label 通过 ---"
}

# 公开 DMG 当前为 build 153；Beta 更新包为 build 154。
curl -fsSL "$SHOTTR_DMG_URL" -o "$TMP_ROOT/Shottr-1.10.0.dmg"
hdiutil attach -readonly -nobrowse -mountpoint "$MOUNT_POINT" "$TMP_ROOT/Shottr-1.10.0.dmg" >/dev/null
DMG_BUILD="$(plutil -extract CFBundleVersion raw -o - "$MOUNT_POINT/Shottr.app/Contents/Info.plist")"
assert_supported_app "$MOUNT_POINT/Shottr.app" "$DMG_BUILD"
ditto --rsrc --extattr "$MOUNT_POINT/Shottr.app" "$TMP_ROOT/DMG Test.app"
xattr -w com.apple.quarantine '0081;00000000;Safari;00000000-0000-0000-0000-000000000000' "$TMP_ROOT/DMG Test.app"
exercise_app "$TMP_ROOT/DMG Test.app" "公开 DMG build $DMG_BUILD"
hdiutil detach "$MOUNT_POINT" >/dev/null

# Beta 包：从更新 API 公布的 pkg 解出官方 Shottr.app。
curl -fsSL "$BETA_PKG_URL" -o "$TMP_ROOT/Shottr-beta.pkg"
pkgutil --expand-full "$TMP_ROOT/Shottr-beta.pkg" "$TMP_ROOT/pkg-expanded"
assert_supported_app "$TMP_ROOT/pkg-expanded/Payload/Shottr.app" "154"
ditto --rsrc --extattr "$TMP_ROOT/pkg-expanded/Payload/Shottr.app" "$TMP_ROOT/Beta Test.app"
xattr -w com.apple.quarantine '0081;00000000;Safari;00000000-0000-0000-0000-000000000000' "$TMP_ROOT/Beta Test.app"
exercise_app "$TMP_ROOT/Beta Test.app" "Beta 更新包 build 154"

python3 "$REPO_ROOT/tests/test_inject_macho.py" -v

echo "official builds end-to-end test passed on $(sw_vers -productVersion) / $(uname -m)"
