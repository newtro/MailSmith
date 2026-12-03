#!/bin/zsh
# Regenerates both app icon sets (AppIcon, AppIconDev) from Tools/make-icon.swift.
set -euo pipefail
ROOT="${0:A:h:h}"
cd "$ROOT"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
for variant in AppIcon AppIconDev; do
  flags=(); if [[ $variant == AppIconDev ]]; then flags=(--dev); fi
  swift Tools/make-icon.swift "$TMP/$variant.png" $flags
  SET="MailSmith/Assets.xcassets/$variant.appiconset"
  rm -rf "$SET"; mkdir -p "$SET"
  images=()
  for pt in 16 32 128 256 512; do
    for scale in 1 2; do
      suffix=""; if [[ $scale == 2 ]]; then suffix="@2x"; fi
      name="icon_${pt}x${pt}${suffix}.png"
      sips -z $((pt * scale)) $((pt * scale)) "$TMP/$variant.png" --out "$SET/$name" >/dev/null
      images+=("    { \"filename\": \"$name\", \"idiom\": \"mac\", \"scale\": \"${scale}x\", \"size\": \"${pt}x${pt}\" }")
    done
  done
  { print '{\n  "images": ['; print -l -- "${(j:,\n:)images}"; print '  ],\n  "info": { "author": "xcode", "version": 1 }\n}'; } > "$SET/Contents.json"
done
