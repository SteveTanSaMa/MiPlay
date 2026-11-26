#!/usr/bin/env bash
set -euo pipefail

project_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
revision=6c709ca72d3d7c46ab42ebecc1a26e7d69595a37  # Adobe Source Han Sans 2.005R
upstream="https://raw.githubusercontent.com/adobe-fonts/source-han-sans/$revision"
font=SourceHanSansCN-Regular.otf
output="$project_dir/RuntimeAssets/wine-fonts"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/miplay-wine-fonts.XXXXXX")"
trap 'rm -rf -- "$work_dir"' EXIT

cd "$work_dir"
curl --fail --location --retry 2 "$upstream/SubsetOTF/CN/$font" -o "$font"
curl --fail --location --retry 2 "$upstream/LICENSE.txt" -o LICENSE.txt
shasum -a 256 -c - <<'SHA256'
e2bc8a2e7f37474b774fff8db758681ece40bb6947a90d571bce9dd60671a8e4  SourceHanSansCN-Regular.otf
fcac737e761ec63dbfbdce11030a1780161920d80315edba9c8beff1c2bac5a2  LICENSE.txt
SHA256

mkdir -p "$output"
install -m 644 LICENSE.txt "$output/LICENSE.txt"
install -m 644 "$font" "$output/$font"
