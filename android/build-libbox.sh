#!/bin/sh
# Builds app/libs/libbox.aar (sing-box VPN engine) from the official sing-box source.
set -eu
cd "$(dirname "$0")"
version=v1.13.1
sdk=${ANDROID_HOME:-"$HOME/Library/Android/sdk"}
ndk=${ANDROID_NDK_HOME:-$(ls -d "$sdk"/ndk/* | sort -V | tail -1)}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git clone --depth 1 -b "$version" https://github.com/SagerNet/sing-box "$work/sing-box"
cd "$work/sing-box"
go install github.com/sagernet/gomobile/cmd/gomobile@v0.1.12
go install github.com/sagernet/gomobile/cmd/gobind@v0.1.12
# nojsonv2: Go 1.25+ ships an encoding/json/v2 that sing-box's json dependency does not match.
# No naive outbound: it needs prebuilt cronet that newer Go rejects; this app uses Hysteria2/Shadowsocks.
ANDROID_HOME="$sdk" ANDROID_NDK_HOME="$ndk" GOEXPERIMENT=nojsonv2 PATH="$(go env GOPATH)/bin:$PATH" \
gomobile bind -o "$OLDPWD/app/libs/libbox.aar" -target android/arm64,android/arm -androidapi 26 \
    -javapkg=io.nekohasekai -libname=box -trimpath -buildvcs=false \
    -ldflags "-X github.com/sagernet/sing-box/constant.Version=${version#v} -s -w -buildid= -checklinkname=0" \
    -tags with_gvisor,with_quic,with_utls,with_clash_api,badlinkname,tfogo_checklinkname0 ./experimental/libbox
