# Beam store builds

The **Store builds** GitHub Actions workflow creates signed Android App Bundles and iOS IPAs on demand. Choose an unused, increasing build number and a three-part numeric store version when running it. The defaults are intended for the first 1.0 beta. Upload switches default to off. Select either or both platforms; only the selected platforms require signing credentials. An upload requires its corresponding platform to be selected.

Beam CI also builds an Android release bundle with a disposable key and an unsigned iOS release app to check release compilation without store credentials. These CI builds are not store releases. Use the Store builds workflow with the real signing credentials for internal testing.

## Account setup

Create the app in App Store Connect with bundle ID `com.adesmith001.beam` and register the Share Extension ID `com.adesmith001.beam.ShareExtension`. Enable the shared app group `group.com.adesmith001.beam` for both IDs and the capabilities required by their entitlements. Create App Store distribution provisioning profiles for both targets and a matching Apple Distribution certificate with its private key. The Apple team must have access to the app and an App Store Connect API key with upload permission.

Create the Google Play app with package ID `com.adesmith001.beam`, configure Play App Signing and retain the upload key securely. Google requires the first bundle to be uploaded through Play Console before Fastlane supply can be used. Start with internal testing. Create a Google Play Developer API service account and grant it release access to this app for subsequent automated uploads.

## GitHub Actions secrets

Set these repository secrets through GitHub Settings → Secrets and variables → Actions. Keep private keys and passwords out of source control and chat.

| Secret | Value |
|---|---|
| `BEAM_ANDROID_KEYSTORE_BASE64` | Base64-encoded upload keystore |
| `BEAM_ANDROID_STORE_PASSWORD` | Keystore password |
| `BEAM_ANDROID_KEY_PASSWORD` | Key password |
| `BEAM_ANDROID_KEY_ALIAS` | Upload key alias |
| `BEAM_IOS_CERTIFICATE_BASE64` | Base64-encoded distribution `.p12` |
| `BEAM_IOS_CERTIFICATE_PASSWORD` | `.p12` password |
| `BEAM_IOS_APP_PROFILE_BASE64` | Base64-encoded app distribution profile |
| `BEAM_IOS_SHARE_PROFILE_BASE64` | Base64-encoded extension distribution profile |
| `BEAM_APPLE_TEAM_ID` | Apple developer team ID |
| `BEAM_ASC_KEY_ID` | App Store Connect API key ID |
| `BEAM_ASC_ISSUER_ID` | API issuer ID |
| `BEAM_ASC_PRIVATE_KEY` | Contents of the API `.p8` key |
| `BEAM_PLAY_SERVICE_ACCOUNT_JSON` | Google service account JSON, for subsequent uploads |

Run the workflow on `development`. Download the `.aab` from the first run and upload it in Play Console under Testing → Internal testing. Once the first upload is complete, enable `upload_play_internal` for subsequent builds. Enable `upload_testflight` to upload the IPA to App Store Connect. Apple processes the build before testers can use it. Configure internal testers in TestFlight and Play Console. External TestFlight testing may require beta review.

The store icon (`fastlane/metadata/android/<locale>/images/icon.png`) and `title.txt` are set to the Beam brand for en-US and pt-BR. The phone screenshots are still the inherited LocalSend ones and must be replaced with real Beam screenshots taken on physical devices before submission — they are never generated.

Before public release, complete the store listings, privacy disclosures, age and content ratings, screenshots, and required policy declarations. Review Android permissions for Play policy compliance, especially installed-app visibility, package installation and broad photo access. The inherited screenshots and non-English listings require replacement or review for Beam. Verify physical-device transfers and stock LocalSend compatibility before promoting a build.
