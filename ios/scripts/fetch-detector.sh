#!/bin/bash
# Fetch the screen-element detector the fast loop numbers each screen with (ScreenElements.swift): Microsoft
# OmniParser v2's icon_detect_v3 (YOLOv9-E, MIT), as the Core ML package with 8-bit weights that
# 1of2/omniparser-v2-coreml-w8 on Hugging Face converted from it (MIT; its provenance.json names the original
# checkpoint's SHA-256, 11c6cbb7...6e3fb00c). 57 MB, so it is not in the repository: it goes to ios/Models (ignored),
# pinned to one revision and checked by SHA-256. The app copies that folder as is and compiles the model on the phone.
# Run before xcodegen; a second run only checks what is there.
set -euo pipefail
cd "$(dirname "$0")/.."
REV=683a7d334e4881dfd9db42014057fe7fa8efe798
BASE="https://huggingface.co/1of2/omniparser-v2-coreml-w8/resolve/$REV/detector"
PKG=OmniParserDetector.mlpackage
sum() { if command -v shasum >/dev/null; then shasum -a 256 "$1" | cut -c1-64; else sha256sum "$1" | cut -c1-64; fi; }
fetch() {  # remote path under detector/, local path under Models/, SHA-256
  local dest="Models/$2"
  if [ -f "$dest" ] && [ "$(sum "$dest")" = "$3" ]; then return; fi
  mkdir -p "$(dirname "$dest")"
  curl -fsSL --retry 3 -o "$dest.part" "$BASE/$1"
  if [ "$(sum "$dest.part")" != "$3" ]; then rm -f "$dest.part"; echo "fetch-detector: $1 does not match its checksum" >&2; exit 1; fi
  mv "$dest.part" "$dest"
}
fetch "$PKG/Manifest.json" "$PKG/Manifest.json" adbdfa967c9365d58f60cff008650ae8bbd81e3c2326a0ea0adeb9dcbb845d3d
fetch "$PKG/Data/com.apple.CoreML/model.mlmodel" "$PKG/Data/com.apple.CoreML/model.mlmodel" \
  728a506a7938ee52720ebd3040aaacfbf60aa40f950b160cf303ee48aff471b2
fetch "$PKG/Data/com.apple.CoreML/weights/weight.bin" "$PKG/Data/com.apple.CoreML/weights/weight.bin" \
  54bec8c753f40eac814e067932124fa5c1c7195f355cc69d0742918f3c47e146
fetch LICENSE LICENSE-OmniParser 646f8936b8ddcd14e13e578ff6857e368780b0d1a4f6066bee89211923a373e2
echo "fetch-detector: Models/$PKG ready"
