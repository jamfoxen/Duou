#!/usr/bin/env bash
# Builds Duou's apps against your server, and publishes them for the installer.
#   ./build.sh pc        the PC app (Linux): build/linux/x64/release/bundle/duou
#   ./build.sh apk       the phone app: build/app/outputs/flutter-apk/app-release.apk
#   ./build.sh release   both, then copies them to the server, where
#                        curl -fsSL <server>/install.sh | bash   installs or updates them
# DUOU_API: the server the apps talk to (default https://duou.appajames.com).
# DUOU_RELEASE_TO: where release copies them, an scp target for the server's server/downloads folder,
#   like user@host:Duou/server/downloads
set -euo pipefail
cd "$(dirname "$0")"
api=${DUOU_API:-https://duou.appajames.com}
# ccache in PATH makes Flutter's native build hooks call ccache as the compiler, which fails.
export PATH="$HOME/development/flutter/bin:$(tr ':' '\n' <<<"$PATH" | grep -v ccache | paste -sd:)"

# The build's id, which the version file and the apps' Update button compare: the commit, marked when built from uncommitted changes.
build="$(git rev-parse --short HEAD)$(git diff --quiet HEAD -- . || echo -dirty)"
pc() { flutter build linux --release -t lib/desktop.dart --dart-define=DUOU_API="$api" --dart-define=DUOU_BUILD="$build"; }
apk() { flutter build apk --release --dart-define=DUOU_API="$api" --dart-define=DUOU_BUILD="$build"; }

case ${1:-} in
  pc) pc ;;
  apk) apk ;;
  release)
    : "${DUOU_RELEASE_TO:?set DUOU_RELEASE_TO to the downloads folder on the server, like user@host:Duou/server/downloads}"
    pc && apk
    out=$(mktemp -d); trap 'rm -rf "$out"' EXIT
    tar -czf "$out/duou-linux-x64.tar.gz" -C build/linux/x64/release/bundle .
    cp build/app/outputs/flutter-apk/app-release.apk "$out/duou.apk"
    echo "$build $(date +%F)" > "$out/version"
    ssh "${DUOU_RELEASE_TO%%:*}" "mkdir -p '${DUOU_RELEASE_TO#*:}'"
    scp -q "$out/duou-linux-x64.tar.gz" "$out/duou.apk" "$out/version" "$DUOU_RELEASE_TO/"
    echo "Released $(cat "$out/version"). Install or update with: curl -fsSL $api/install.sh | bash"
    ;;
  *) sed -n '2,9p' "$0"; exit 1 ;;
esac
