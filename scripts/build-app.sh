#!/bin/bash
# Compila Quitamarcas.app en la raíz del proyecto.
set -euo pipefail
cd "$(dirname "$0")/.."
BUILD=(-c release --product Quitamarcas --arch arm64 --arch x86_64)
swift build "${BUILD[@]}"
APP=Quitamarcas.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build "${BUILD[@]}" --show-bin-path)/Quitamarcas" "$APP/Contents/MacOS/"
# Sin símbolos de depuración: contienen rutas del equipo donde se compila.
strip -S -x "$APP/Contents/MacOS/Quitamarcas"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.quitamarcas</string>
<key>CFBundleName</key><string>Quitamarcas</string>
<key>CFBundleExecutable</key><string>Quitamarcas</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleDevelopmentRegion</key><string>es</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>CFBundleDocumentTypes</key><array><dict>
<key>CFBundleTypeName</key><string>PDF</string>
<key>CFBundleTypeRole</key><string>Viewer</string>
<key>LSHandlerRank</key><string>Alternate</string>
<key>LSItemContentTypes</key><array><string>com.adobe.pdf</string></array>
</dict></array>
</dict></plist>
P
codesign --force --sign - "$APP"
echo "Listo: $APP"
