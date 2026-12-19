#!/usr/bin/env bash
set -euo pipefail

# Requires FVM, the Linux desktop build dependencies, and appimage-builder.
# Run on an x86-64 Linux host.
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work_dir="$(mktemp -d)"
trap 'rm -rf -- "$work_dir"' EXIT

cd "$repo_root/app"
fvm flutter pub get
fvm dart run build_runner build
fvm dart run slang
fvm flutter build linux --release

mkdir -p "$work_dir/AppDir" "$work_dir/support/build/appimage"
cp -a build/linux/x64/release/bundle/. "$work_dir/AppDir/"
cp "$repo_root/support/build/appimage/com.adesmith001.beam.desktop" "$work_dir/support/build/appimage/"
cp "$repo_root/support/build/appimage/AppImageBuilder_x86_64.yml" "$work_dir/AppImageBuilder.yml"
install -Dm644 assets/img/logo-512.png "$work_dir/AppDir/usr/share/icons/hicolor/512x512/apps/localsend.png"

cd "$work_dir"
APP_VERSION="$(sed -n 's/^    version: \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' AppImageBuilder.yml)"
if [[ -z "$APP_VERSION" ]]; then
  printf 'Could not extract the AppImage version\n' >&2
  exit 1
fi
export APP_VERSION
appimage-builder
image="Beam-${APP_VERSION}-linux-x86-64.AppImage"
mkdir -p "$repo_root/build/releases"
install -m 755 "$image" "$repo_root/build/releases/$image"
if [[ -f "$image.zsync" ]]; then
  install -m 644 "$image.zsync" "$repo_root/build/releases/$image.zsync"
fi
printf 'Created %s\n' "$repo_root/build/releases/$image"
