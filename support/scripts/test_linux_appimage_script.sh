#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/repo/support/scripts" "$fixture/repo/support/build/appimage" "$fixture/repo/app/assets/img" "$fixture/bin"
cp "$repo_root/support/scripts/compile_linux_appimage.sh" "$fixture/repo/support/scripts/"
cp "$repo_root/support/build/appimage/"{AppImageBuilder_x86_64.yml,com.adesmith001.beam.desktop} "$fixture/repo/support/build/appimage/"
cp "$repo_root/app/assets/img/logo-512.png" "$fixture/repo/app/assets/img/"

cat > "$fixture/bin/fvm" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$*" == 'flutter build linux --release' ]]; then
  mkdir -p build/linux/x64/release/bundle
  printf 'fake executable' > build/linux/x64/release/bundle/localsend_app
fi
EOF
cat > "$fixture/bin/appimage-builder" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
test -f AppDir/localsend_app
test -f AppDir/usr/share/icons/hicolor/512x512/apps/localsend.png
test -f support/build/appimage/com.adesmith001.beam.desktop
test -f AppImageBuilder.yml
printf 'fake image' > "Beam-${APP_VERSION}-linux-x86-64.AppImage"
printf 'fake zsync' > "Beam-${APP_VERSION}-linux-x86-64.AppImage.zsync"
EOF
chmod +x "$fixture/bin/fvm" "$fixture/bin/appimage-builder"
PATH="$fixture/bin:$PATH" bash "$fixture/repo/support/scripts/compile_linux_appimage.sh"
version="$(sed -n 's/^    version: \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' "$fixture/repo/support/build/appimage/AppImageBuilder_x86_64.yml")"
test -n "$version"
test -f "$fixture/repo/build/releases/Beam-${version}-linux-x86-64.AppImage"
test -f "$fixture/repo/build/releases/Beam-${version}-linux-x86-64.AppImage.zsync"
printf 'AppImage script smoke test passed\n'
