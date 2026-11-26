#!/bin/zsh
set -euo pipefail
repo=${0:A:h:h:h:h}
work=$(mktemp -d /tmp/miplay-arm64-dxmt-compiler.XXXXXX)
trap 'rm -rf "$work"' EXIT
sophon="$repo/MiPlay/Infrastructure/Sophon"
/usr/bin/clang -O2 -c "$sophon/Zstd/zstddeclib.c" -o "$work/zstd.o"
swiftc -swift-version 6 -parse-as-library \
  "$repo/Tools/Graphics/ExperimentalWine1122DXMT/verify.swift" \
  "$repo/MiPlay/Infrastructure/Graphics/DXMTReleaseArchive.swift" \
  "$repo/MiPlay/Infrastructure/Graphics/ExperimentalDXMTComponentStore.swift" \
  "$repo/MiPlay/Infrastructure/Graphics/ExperimentalD3D12ComponentStore.swift" \
  "$repo/MiPlay/Infrastructure/Graphics/ExperimentalDXMTDeployment.swift" \
  "$sophon/SophonProtocol.swift" "$work/zstd.o" \
  -o "$work/verify"
"$work/verify" "$@"
