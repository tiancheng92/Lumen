#!/bin/bash
# The modified GPL service is built separately and communicates over stdin/stdout.
set -euo pipefail
root=$(cd "$(dirname "$0")" && pwd)
build=${1:?Missing build cache}
cache="$build/steam"
version=10.0.405
case "$(uname -m)" in
    arm64) arch=arm64
        digest=4930fde3d05c805ea811953d18fdad639dc5b06d865a24a5cbfa19552ec136b5cd30795d73c9cac5df4ec7e3f8c9236df154d2edb3ee3adbee0156f674cf4543 ;;
    x86_64) arch=x64
        digest=7bfabbb3225bf94932bbc22e2bd736b4198c4411845de25e0f20c890acc018d3748932e243110a378d328e4fef46869e484d74078b180fbf596f5ded22db77e5 ;;
    *) exit 1 ;;
esac
export DOTNET_ROOT="$cache/sdk-$version-$arch" DOTNET_CLI_HOME="$cache/home" TMPDIR="$cache/tmp/"
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_GENERATE_ASPNET_CERTIFICATE=false DOTNET_ADD_GLOBAL_TOOLS_TO_PATH=0
export DOTNET_CLI_WORKLOAD_UPDATE_NOTIFY_DISABLE=true DOTNET_NOLOGO=true DOTNET_EnableDiagnostics=0
export NUGET_PACKAGES="$cache/packages" NUGET_HTTP_CACHE_PATH="$cache/nuget-http" NUGET_SCRATCH="$cache/nuget-tmp"
export HOME="$DOTNET_CLI_HOME" PATH="$DOTNET_ROOT:$PATH"
mkdir -p "$TMPDIR" "$HOME"
cd "$cache"
work=$(mktemp -d "$cache/steam.XXXXXXXX")
trap 'rm -rf "$work"' EXIT

fetch() {
    if [[ ! -f "$1" ]] || ! echo "$2  $1" | shasum -a "$3" --status -c -; then
        curl -fsSL --proto '=https' --retry 2 --connect-timeout 20 --max-time 600 "$4" -o "$work/download"
        echo "$2  $work/download" | shasum -a "$3" -c -
        mv "$work/download" "$1"
    fi
}

if [[ ! -x "$DOTNET_ROOT/dotnet" ]]; then
    sdk="dotnet-sdk-$version-osx-$arch.tar.gz"
    fetch "$sdk" "$digest" 512 "https://builds.dotnet.microsoft.com/dotnet/Sdk/$version/$sdk"
    mkdir "$work/sdk"
    tar -xzf "$sdk" -C "$work/sdk"
    mv "$work/sdk" "$DOTNET_ROOT"
fi
[[ "$("$DOTNET_ROOT/dotnet" --version)" == "$version" ]]
cp -R "$root/SteamService" "$work/"
cd "$work/SteamService"
cp "$root/SteamRoutes.cs" .
if [[ ${2:-} == test ]]; then
    cp "$root/SteamRoutesTests.cs" Program.cs
    dotnet run --disable-build-servers -p:RestoreLockedMode=true -p:RestoreSources=https://api.nuget.org/v3/index.json
    exit 0
fi

# Keep the upstream lock and reflection metadata used by SteamKit's protobuf messages.
args=(--disable-build-servers -p:SelfContained=true -p:PublishSingleFile=true -p:EnableSingleFileAnalyzer=false
      -p:EnableCompressionInSingleFile=true -p:DebugType=None -p:MirageDirectWorkshopAssembly=)
dotnet restore --source https://api.nuget.org/v3/index.json --locked-mode "${args[@]}"
dotnet publish --no-restore -c Release -r "osx-$arch" "${args[@]}" -o "$work/out"
cp "$work/out/MirageSteamService" "$build/LumenSteam"
cp "$DOTNET_ROOT/LICENSE.txt" Licenses/dotnet-LICENSE.txt
cp "$DOTNET_ROOT/ThirdPartyNotices.txt" Licenses/dotnet-ThirdPartyNotices.txt
cp "$root"/{LICENSE,build.sh,LumenSteam.entitlements,SteamRoutes.cs,SteamRoutesTests.cs} "$work/"
cd "$work"
tar -czf "$build/LumenSteam-source.tar.gz" LICENSE build.sh LumenSteam.entitlements SteamRoutes*.cs \
    SteamService/{*.cs,*.csproj,packages.lock.json,Licenses}
