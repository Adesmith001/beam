# Beam

Beam is an offline-first file manager and local file-sharing app for Android and iOS. Use the Files tab to browse files and send them to nearby devices on the same Wi-Fi network. Local transfers work without an internet connection.

## Try Beam

Open a successful [Beam CI run](https://github.com/Adesmith001/beam/actions/workflows/ci.yml) and look under **Artifacts**.

- **Android** — Download and extract `beam-android-debug`, then install the APK on an ARM64 device. Android may ask you to allow installation from the app that opens the APK.
- **iOS** — The `beam-ios-debug-unsigned` artifact is an unsigned device build. To run Beam on an iPhone, build and sign it with Xcode using the instructions below.
- **Linux** — The `beam-linux-debug` artifact contains a debug bundle. Extract it on a compatible x86-64 Linux system and run `./localsend_app` from the extracted folder. Desktop and file integration are still being verified.
- **Windows** — The `beam-windows-debug` artifact contains a debug bundle. Extract the entire archive and run `localsend_app.exe`. Installer and Windows Share integration are still being verified.

## Share a file

1. Connect both devices to the same Wi-Fi network and open Beam on both.
2. On the sending device, open **Files**, select a file, and choose the receiving device.
3. Accept the transfer on the receiving device. Open the received file from transfer history.

If a device is missing, allow local network access on iOS, check that any VPN allows local traffic, and make sure the Wi-Fi network lets devices communicate with each other. Guest networks often block device-to-device traffic.

## Build from source

Install [FVM](https://fvm.app/) and [Rust](https://rustup.rs/). Beam pins Flutter in [.fvmrc](.fvmrc) and Rust in [rust-toolchain.toml](rust-toolchain.toml).

```sh
git clone https://github.com/Adesmith001/beam.git
cd beam
fvm install
cd app
fvm flutter pub get
```

### Android

Set up the Android SDK and JDK 21. From `app/`, run `fvm flutter run` with a connected device or build a debug APK.

```sh
fvm flutter build apk --debug --target-platform android-arm64
```

The debug application ID is `com.adesmith001.beam.debug`.

### iOS

On macOS with Xcode 26 installed, run this command from `app/` to build an unsigned app for iPhone.

```sh
fvm flutter build ios --debug --no-codesign
```

To install and run Beam on an iPhone, open `ios/Runner.xcworkspace` in Xcode and select your Apple Development team under **Signing & Capabilities** for both Runner and ShareExtension. Register `com.adesmith001.beam`, `com.adesmith001.beam.ShareExtension`, and the shared app group `group.com.adesmith001.beam` on that team. The Runner provisioning profile must cover the capabilities in [Runner.entitlements](app/ios/Runner/Runner.entitlements), including multicast networking for nearby device discovery.

### macOS development

The macOS build is still under development. For a signed build, configure `BEAM_APPLE_TEAM_ID` as an Xcode build setting for both Runner and ShareExtension, and provision their Beam bundle IDs and the team-prefixed `com.adesmith001.beam.shared_group` app group. Build and test the share extension with that team; the project does not include signing credentials.

## Contributing

See the [Beam contribution guide](CONTRIBUTING.md) for the branch workflow, development checks, and how to report issues.

## License and attribution

Beam is based on [LocalSend revision `5f952040`](https://github.com/localsend/localsend/tree/5f952040f8c769db70fa915415248a3e95fdd71c) and distributed under the [Apache License 2.0](LICENSE).
