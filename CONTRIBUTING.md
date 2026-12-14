# Contributing to Beam

Use the [source build instructions](README.md#build-from-source) to set up the Flutter and Rust toolchains. Beam's mobile app is in [`app/`](app/), with the transfer protocol in [`packages/core/`](packages/core/) and the Flutter integration in [`packages/localsend_isolates/`](packages/localsend_isolates/).

## Development workflow

Push each completed Beam chunk to `development`. Merge batches of five chunks into `main` through a pull request. Use a merge commit after **Beam CI** passes on the batch's latest commit.

Run the Flutter checks from `app/`.

```sh
fvm flutter analyze
fvm flutter test
```

Format changed Dart source with `fvm dart format`. For changes to the Rust protocol, run the core checks from the repository root.

```sh
cargo clippy -p localsend --features full
cargo test -p localsend --features full
```

For mobile transfer changes, test both directions between Android and iOS on the same Wi-Fi network. Verify the received file matches the original and opens from transfer history.

## Translations

Edit the relevant locale files in [`app/assets/i18n/`](app/assets/i18n/). Keys prefixed with `@` provide context for translators. Run `fvm dart run slang` from `app/` to regenerate translations.

## Report an issue

Open an issue on the [Beam issue tracker](https://github.com/Adesmith001/beam/issues). For bugs, include the Beam build, device and OS versions, steps to reproduce, and what happened.
