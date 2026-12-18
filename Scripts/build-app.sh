#!/bin/sh
set -eu

PROJECT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
APP=${1:-"$HOME/Applications/HappRouter.app"}
FONTS=${HAPP_ROUTER_FONTS:-"$HOME/Developer/apps/projects/food_delivery/food_delivery/assets/fonts"}

cd "$PROJECT"
swift build -c release
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Fonts" "$APP/Contents/Resources/RouterScripts"
cp .build/release/HappRouter "$APP/Contents/MacOS/HappRouter"
cp Scripts/routerctl.py "$APP/Contents/Resources/routerctl.py"
cp Scripts/crypt5-keys.json "$APP/Contents/Resources/crypt5-keys.json"
for name in mode.sh expiry-check.sh probe-nodes.lua usage-sample.lua dns-relay.lua node-helper.lua switch-node.sh diagnostic-backup.sh router-event.sh happ-ss.init happ-ss.nft happ-sing.init happ-sing-failover.sh happ-sing-delayed-start.sh happ-wan-hotplug.sh probe-latency.sh lan-conflict.sh; do
  cp "Scripts/$name" "$APP/Contents/Resources/RouterScripts/$name"
done
rm -f "$APP/Contents/Resources/Fonts/QurovaDEMO-Medium.otf"
for name in Gilroy-Regular.ttf Gilroy-Medium.ttf Gilroy-SemiBold.ttf Gilroy-Bold.ttf Gilroy-Extrabold.ttf; do
  if [ -f "$FONTS/$name" ]; then
    cp "$FONTS/$name" "$APP/Contents/Resources/Fonts/$name"
  fi
done
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDisplayName</key><string>HappRouter</string>
<key>CFBundleExecutable</key><string>HappRouter</string>
<key>CFBundleIdentifier</key><string>local.dadebay.HappRouter</string>
<key>CFBundleName</key><string>HappRouter</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.5</string>
<key>CFBundleVersion</key><string>6</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --deep --sign - "$APP"
echo "Built $APP"
