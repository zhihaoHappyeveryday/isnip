#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"

echo "== 构建 iSnip.app =="
app=$(sh "$root/scripts/build-app.sh")

[ -d "$app" ] || { echo "缺少构建产物：$app" >&2; exit 1; }
app=$(CDPATH= cd -- "$app" && pwd)
[ -x "$app/Contents/MacOS/iSnip" ] || { echo "缺少可执行文件：$app/Contents/MacOS/iSnip" >&2; exit 1; }
[ -x "$app/Contents/Helpers/pngquant" ] || { echo "缺少内置压缩引擎：$app/Contents/Helpers/pngquant" >&2; exit 1; }
[ -x "$app/Contents/Helpers/oxipng" ] || { echo "缺少内置压缩引擎：$app/Contents/Helpers/oxipng" >&2; exit 1; }
[ -s "$app/Contents/Resources/AppIcon.icns" ] || { echo "缺少图标资源：AppIcon.icns" >&2; exit 1; }
[ ! -e "$app/Contents/Resources/dingding-mp-qr.jpg" ] || { echo "应用仍包含旧服务小程序码" >&2; exit 1; }

echo "== 校验代码签名与 Info.plist =="
codesign --verify --deep --strict --verbose=2 "$app"
bundle_id=$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")
[ "$bundle_id" = "io.zzusec.airsnip" ] || { echo "Bundle ID 不匹配：$bundle_id" >&2; exit 1; }
bundle_name=$(plutil -extract CFBundleName raw "$app/Contents/Info.plist")
[ "$bundle_name" = "iSnip" ] || { echo "CFBundleName 不匹配：$bundle_name" >&2; exit 1; }

echo "== 执行应用端到端冒烟自检 =="
ISNIP_PACKAGED_APP="$app" swift test --filter PackagedSmokeTests
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
echo "smoke-test: ok ($bundle_name v$version)"
