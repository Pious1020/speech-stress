#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
swift build -c release
app="$PWD/dist/Speech & Stress.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/SpeechStress "$app/Contents/MacOS/SpeechStress"
cp scripts/Info.plist "$app/Contents/Info.plist"
swift scripts/make-icon.swift "$PWD/dist/AppIcon.iconset"
iconutil -c icns "$PWD/dist/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
if [[ -d .build/release/SpeechStress.dSYM ]]; then
  cp -R .build/release/SpeechStress.dSYM dist/
fi
printf 'APPL????' > "$app/Contents/PkgInfo"
codesign --force --sign - --identifier local.speechstress.mac "$app"
codesign --verify --deep --strict "$app"
printf 'Built: %s\nLaunch: open "%s"\n' "$app" "$app"
