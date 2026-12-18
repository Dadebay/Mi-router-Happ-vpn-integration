#!/bin/sh
# Builds Libbox.xcframework (sing-box VPN engine) from the official sing-box source.
# Same version and patches as android/build-libbox.sh; with_low_memory because iOS kills a
# tunnel extension that uses more than 50 MB.
set -eu
cd "$(dirname "$0")"
version=v1.13.1
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git clone --depth 1 -b "$version" https://github.com/SagerNet/sing-box "$work/sing-box"
cd "$work/sing-box"
go install github.com/sagernet/gomobile/cmd/gomobile@v0.1.12
go install github.com/sagernet/gomobile/cmd/gobind@v0.1.12
GOEXPERIMENT=nojsonv2 PATH="$(go env GOPATH)/bin:$PATH" \
gomobile bind -o Libbox.xcframework -target ios,iossimulator -iosversion 16.0 \
    -libname=box -trimpath -buildvcs=false \
    -ldflags "-X github.com/sagernet/sing-box/constant.Version=${version#v} -X internal/godebug.defaultGODEBUG=multipathtcp=0 -s -w -buildid= -checklinkname=0" \
    -tags with_gvisor,with_quic,with_utls,with_clash_api,with_dhcp,grpcnotrace,with_low_memory,badlinkname,tfogo_checklinkname0 ./experimental/libbox
rm -rf "$OLDPWD/Libbox.xcframework"
mv Libbox.xcframework "$OLDPWD/"
