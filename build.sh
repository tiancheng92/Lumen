#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
build="$HOME/Library/Caches/Lumen/build"
export CARGO_TARGET_DIR="$build/cargo"
export MACOSX_DEPLOYMENT_TARGET=14.0
export CGO_ENABLED=1
export CGO_CFLAGS="${CGO_CFLAGS:--O2 -g} -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
cargo build --manifest-path core/Cargo.toml --release --locked --lib --bin LumenOCR
[[ -x "$CARGO_TARGET_DIR/release/LumenOCR" ]] || { echo "Missing LumenOCR executable" >&2; exit 1; }
cp "$CARGO_TARGET_DIR/release/LumenOCR" "$build/LumenOCR"
(cd onepassword && go build -mod=readonly -trimpath -ldflags='-s -w' -o "$build/Lumen1Password" .)
bash scripts/paddleocr.sh "$build"
swiftflags=(-swift-version 6 -target "$(uname -m)-apple-macosx$MACOSX_DEPLOYMENT_TARGET" -import-objc-header macos/Lumen.h
    -L "$CARGO_TARGET_DIR/release" -llumen -framework CoreServices)
if [[ ${1:-} == test ]]; then
    cargo test --manifest-path core/Cargo.toml --locked
    (cd onepassword && go test -mod=readonly ./...)
    xcrun swiftc "${swiftflags[@]}" macos/{Applications,ApplicationEvents,ApplicationToggle,AppSwitcher,SwitchPanel,SwitchTabs,SwitchMenu,AppShortcuts,ApplicationSettings,Settings,ModifierTap,FullDiskAccess,Store,Search,ProcessOutput,ProcessInspector,ProcessFlow,ProcessView,OnePassword,PasswordSDK,PasswordFill,PasswordFlow,PasswordView,BrewServices,BrewFlow,BrewView,Calculator,DeveloperTool,DeveloperView,CodeLanguage,CodePreview,FilePreview,ExchangeRates,Shortcut,WindowManager,WindowAccess,WindowSettings,ActionMenu,Launcher,PanelView,ClipboardView,ClipboardPanel,LumenStyle,LumenMark,Clip,ClipDocuments,ClipMarkup,ClipRecognition,ClipboardHistory,ModelClient,ModelViews,Translation,Uninstall,UninstallTarget,UninstallPanel,UninstallView,Widgets,WidgetViews,CodexWidget,AgendaWidget,WeatherWidget,NowPlayingSession,NowPlayingWidget}.swift macos/Capture*.swift tests/*.swift -o "$build/tests"
    "$build/tests"
    exit
fi
bash scripts/media.sh "$build"
xcrun swiftc "${swiftflags[@]}" -Osize -whole-module-optimization -Xlinker -dead_strip macos/*.swift -o "$build/Lumen"
xcrun strip -x "$build/Lumen"
xcrun swiftc -swift-version 6 macos/LumenMark.swift scripts/Icon.swift -o "$build/Icon"
"$build/Icon" "$build/Lumen.iconset"
iconutil -c icns "$build/Lumen.iconset" -o "$build/Lumen.icns"
xcrun swift -swift-version 6 scripts/Install.swift "$build"
codesign --verify --strict --verbose=2 /Applications/Lumen.app
open /Applications/Lumen.app
