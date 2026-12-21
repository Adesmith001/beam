# Beam build roadmap

**Goal** — Ship Beam 1.0 for Android and iOS, then build the expanded device ecosystem described in the Beam product brief.

**Foundation** — Work from the Beam repository root on `development`. It contains the pinned LocalSend source. Keep Flutter, Refena, the Dart isolate and Rust bridge, and the pinned LocalSend protocol as the foundation. Use the checkout's pinned Flutter and Rust toolchains. Paths in the chunks refer to the Beam repository root.

**Delivery** — Commit and push every completed chunk to `origin/development`. Merge to `main` in batches of five chunks and merge any remaining chunks at the end of the roadmap. Use a merge commit once the required `Beam CI` check succeeds on the batch's latest commit.

**Product boundaries** — Local-first and account-free. Access app-owned files and sources authorized through scoped storage and system pickers. Support encrypted transfers on local Wi-Fi and mobile hotspots in 1.0. Wi-Fi Aware is an expansion track. Use native sharing and permissions, and keep standard LocalSend interoperability alongside Beam's enhanced transfers.

## P0 — Beam 1.0

Each chunk has a dependency and a check that defines when it is ready. Chunks with satisfied dependencies can run independently.

### 00 — Files-first kickoff

- [x] Install the pinned Flutter SDK, set the mobile display name, and add the Files screen using LocalSend's pickers and shared selection provider. Flutter analysis and four focused widget tests passed. Device testing belongs to Chunk 01.

### 01 — Reproducible mobile builds and transfer baseline

- [ ] Record the LocalSend revision and establish a reproducible Beam checkout. Set Beam's Android application ID and iOS bundle and app-group IDs together with the share targets. Produce Android and iOS debug builds and document the local signing setup. **Depends on 00.**
- **Done when** each app installs alongside stock LocalSend, the existing Files-to-Send flow works on both phones, and stock LocalSend can send and receive with Beam on the same reachable LAN.
- **Start in** `app/android/`, `app/ios/`, `.fvmrc`, and `.github/workflows/` in the LocalSend checkout.

### 02 — Navigation, onboarding, and design system

- [ ] Build the Files, Nearby, Transfers, and Settings shell. Put visibility and incoming requests in the Nearby flow. Surface existing history through Transfers until the queue is ready. Add Beam branding, reusable glass styling, light and dark themes, accessible controls, and onboarding with a generated or editable device alias. Explain local-network access and request media and folder access in context. **Depends on 01.**
- **Done when** a fresh install opens to Files after at most three onboarding screens, users can continue without optional permissions, and incoming and share-sheet routes reach the right screens.
- **Start in** `app/lib/main.dart`, `app/lib/pages/home_page.dart`, `app/lib/config/theme.dart`, and the existing settings provider.

### 03 — File sources and app-owned storage

- [x] Define a shared model for app-owned files, Android content URIs, iOS document references, and media assets. Represent supported operations, metadata, availability, and streamed reads. Build the first real folder browser over Beam-owned storage. **Depends on 01.**
- **Done when** the same browser and send preparation handle both an app-owned path and an opaque reference from a test provider, and an unavailable item produces a recoverable state.
- **Start in** `app/lib/model/cross_file.dart`, `app/lib/util/native/`, and the selection provider. Reuse the existing outgoing `CrossFile` representation where it fits.

### 04 — Android file and media access

- [ ] Add Android Photo Picker, the required MediaStore collections, and Storage Access Framework directory access. Persist supported URI permissions, expose documents and removable storage where the provider allows it, and stream content URIs through the existing native handoff. **Depends on 03.**
- **Done when** authorized photos, videos, audio, and files can be browsed and sent, a granted folder reopens after relaunch, and denied, partial, or revoked access has a clear recovery path.
- **Start in** `MainActivity.kt` and `app/lib/util/native/channel/android_channel.dart`.

### 05 — iOS file and media access

- [ ] Integrate the system photo and document pickers, authorized PhotoKit browsing, and security-scoped folder access. Support limited Photos access, original media resources, and explicit handling for cloud-only and compound assets. Handle stale bookmarks through reauthorization. **Depends on 03.**
- **Done when** selected media and documents can be browsed and sent on a physical iPhone, authorized folders reopen where supported, and unavailable resources are visible without a silent download.
- **Start in** `app/ios/Runner/` and `app/lib/util/native/file_picker.dart`.

### 06 — File manager, search, and organization

- [ ] Build the file categories, folder breadcrumbs, list/grid/gallery views, sorting, details, previews, and open-with. Add an incremental local metadata index for search, recents, and favorites. Support rename, copy, move, delete, and create-folder where the provider allows them. **Depends on 02–05.**
- **Done when** search finds files across authorized sources, revoked entries disappear, previews and lists stay usable with large libraries, and destructive actions require confirmation.
- **Start in** `app/lib/pages/tabs/files_tab.dart` and the file-source model from Chunk 03.

### 07 — Multi-select, folders, and native share

- [ ] Extend the shared selection into a persistent basket with count, size, selection controls, and cross-category selection. Enumerate folders with relative paths and handle empty folders, inaccessible children, and invalid names. Route Android share intents and iOS Share Extension handoffs into the same basket, including OS-limited staging. **Depends on 02–05.**
- **Done when** users can queue items from multiple sources, resume a staged share after a cold start, and prepare a folder without losing its hierarchy or silently omitting items.
- **Start in** `app/lib/provider/selection/`, `app/lib/config/init.dart`, and `app/ios/ShareExtension/`.

### 08 — Nearby discovery and manual connection

- [ ] Integrate LocalSend multicast and direct IP into Nearby. Add the planned mDNS/Bonjour path, peer identity and stale-device handling, compatibility and visibility states, refresh, and recovery when network or permissions change. Include hotspot and network-isolation guidance. **Depends on 01–02.**
- **Done when** Android and iOS discover one another on Wi-Fi and reachable hotspot configurations, manual IP works when multicast is unavailable, and the UI offers useful recovery when devices cannot reach each other.
- **Start in** `app/lib/pages/tabs/send_tab.dart`, `app/lib/provider/network/`, and `packages/core/src/multicast/`.

### 09 — QR connection and peer verification

- [ ] Generate short-lived, single-use connection invitations. Add QR scanning with camera permission and manual fallback, peer confirmation, and verification against the presented TLS identity. **Depends on 08.**
- **Done when** scanning reaches the intended peer and tests cover expired, replayed, malformed, and mismatched invitations.
- **Start in** the Nearby surface, the device connection flow, and the existing Rust TLS identity integration.

### 10 — Incoming approval and received destinations

- [ ] Add a review flow with accept, decline, and per-file selection where supported. Preview and validate storage, choose app-owned or authorized destinations, preserve folder layout, and save applicable media to the system library with permission. Handle naming collisions, partial writes, and insufficient space. **Depends on 02–05 and 08.**
- **Done when** received files can be opened from Beam and the intended system location, and rejection, low space, or cancellation leaves no misleading completed item.
- **Start in** `app/lib/provider/network/server/controller/receive_controller.dart` and the existing platform save APIs.

### 11 — Beam transfer negotiation, manifests, and integrity

- [ ] Add Beam capability negotiation and a versioned enhanced manifest alongside standard LocalSend transfers. Carry file metadata and relative paths, stream original bytes through Rust with bounded memory, verify integrity, and validate paths and storage before finalization. Keep progress and errors flowing through the bridge. **Depends on 03–05, 07–08, and 10.**
- **Done when** a large mixed-file transfer verifies byte-for-byte, folder structure survives, failures leave recoverable state, and Beam still round-trips standard transfers with a stock peer.
- **Start in** `packages/core/src/http/`, `packages/localsend_isolates/`, and the Dart send and receive providers.

### 12 — Pause, resume, retry, and cancellation

- [ ] Add durable Beam-to-Beam checkpoints and a controlled transfer state machine. Resume from verified progress after network loss or app restart, detect changed or revoked sources, and make retry, cancellation, and cleanup safe to repeat. **Depends on 11.**
- **Done when** an interrupted transfer resumes from its verified offset and completes once. Tests cover network loss, restart, changed input, cancellation, and the standard LocalSend fallback.
- **Start in** the enhanced transport from Chunk 11, the Rust bridge, and Dart session persistence.

### 13 — Transfer queue and history

- [ ] Build the Transfers tab around queued, active, paused, completed, failed, and cancelled sends and receives. Surface progress, pause/resume/retry/cancel controls, recoverable errors, and shortcuts to open saved items. Persist transfer history across relaunches. **Depends on 02, 10, and 12.**
- **Done when** users can queue multiple transfers, recover jobs after a restart, and open a completed receive from history. Standard and enhanced peers show the controls they support.
- **Start in** `app/lib/provider/file_transfer_provider.dart`, `app/lib/pages/progress_page.dart`, and `app/lib/pages/receive_history_page.dart`.

### 14 — Cross-platform verification, beta, and release

- [ ] Add automated coverage for core protocol and storage cases, then run a physical Android/iOS test matrix covering transfers in both directions, Wi-Fi and hotspots without internet access, stock LocalSend, large files, folders, permissions, low storage, restarts, and interruptions. Check accessibility, battery, and memory on representative hardware. Prepare signed builds, store metadata, privacy disclosures, and upstream license notices. **Depends on 01–13.**
- **Done when** the release matrix passes, both signed beta builds are tested, and Android and iOS release candidates are ready for store submission.

## P1 — Expanded mobile capabilities

Develop on the stable 1.0 foundation. Each line is a separate chunk.

- [ ] **15 — Trusted and personal devices.** Pair and identify devices securely, manage visibility and revocation, and offer opt-in acceptance for selected peers. A revoked peer loses its privileges immediately.
- [ ] **16 — Duplicate detection and storage analytics.** Detect duplicates from authorized files, show useful storage breakdowns, and make the index and cached metadata manageable.
- [ ] **17 — Authorized remote browsing.** Share specific folders with a confirmed peer and request files within that grant. Test revocation and grant expiry.
- [ ] **18 — Group sharing.** Send one selection to several recipients, with independent consent, progress, and results per recipient.
- [ ] **19 — Browser receiving.** Adapt the existing LocalSend browser transfer flow for Beam, including short-lived access and an expiry and cancellation experience.
- [ ] **20 — Universal clipboard.** Share supported clipboard text, links, and images with explicit user authorization.
- [ ] **21 — Wi-Fi Aware.** Test cross-platform interoperability on supported physical devices, then add discovery and connection with LAN/hotspot fallback. Ship it on the platforms and hardware validated by that work.

## P2 — Desktop and multi-device workflows

- [ ] **22 — Windows release.** Adapt the existing desktop shell into Beam, verify file integration and drag-and-drop, and produce an installable release.
- [ ] **23 — macOS release.** Adapt the shell, file integration, sandbox permissions, and share targets, and verify the signed release.
- [ ] **24 — Linux release.** Adapt the shell, desktop and file portals, and distribution packaging. Test discovery and storage on supported environments.
- [ ] **25 — Folder synchronization.** Add explicit folder pairing, change tracking, and conflict handling. Verify interrupted sync and renames across supported platform pairs. Depends on mobile 1.0 and the desktop release for each supported pairing.
- [ ] **26 — Scheduled local backups.** Add a local backup schedule, visible run history, and a verified restore flow. Verify recovery after an interrupted backup. Depends on the storage and change tracking used for folder sync.
- [ ] **27 — Advanced multi-device workflows and optional premium tools.** Specify and build the workflows after sync and personal-device management. Premium functionality is optional in the brief.

## Current delivery status

- Chunks 01–10 have implementation commits merged into `main` in two five-chunk batches. Their physical-device acceptance checks remain open until an Android phone and iPhone are available.
- Chunk 11 is on `development`: Beam capability negotiation, versioned manifests, path validation, TLS peer binding, checksum enforcement, and mixed-file streaming coverage. Android and iOS CI builds are pending. Physical large-file and stock-peer checks remain open.
- Chunk 12 is in progress: authenticated byte-offset resume, a durable receiver journal for paths and Android SAF documents, changed-source detection, sender session recovery, and checkpoint cleanup on cancellation are implemented. An automated TLS test now restarts both ends against the saved journal; physical restart checks remain open.
- Chunk 13 is in progress: the Transfers tab shows live sessions, receive history, bounded persistent send history, an in-app send queue with cancellation, specific send errors, and Beam pause/resume controls. Reopenable queued jobs retain their IDs and return as retryable jobs after a restart. Photo-library sources now retain their stable IDs for reopening; physical permission and pause checks remain open.
- Chunk 15 is in progress: favorite based auto-accept requires a TLS certificate-backed sender fingerprint, a per-device opt-in, and a fresh authorization check after storage and permission waits. Enabling the privilege requires a pinned HTTPS check and fingerprint confirmation. Revocation stops an active auto-accepted session; visibility and physical trust checks remain open.
- Chunk 16 is in progress: authorized indexed files have a category size summary and streamed SHA-256 duplicate detection over equal-size candidates. Revoked, unreadable, and changed files are excluded. Users can refresh or clear the in-memory index and clear recent-file history independently of favorites. Physical library checks remain open.
- Chunk 19 is in progress: browser upload access now expires after 15 minutes, with a visible stop control and server-side rejection of expired anonymous requests. Physical browser transfer and interruption checks remain open.
- Chunk 20 is in progress: explicit Files actions add clipboard text, images, or copied files to the shared send basket. Clipboard images are staged in app-owned storage so the basket survives a restart. Cross-device receive actions and physical clipboard checks remain open.
- Chunk 22 is in progress: the Windows installer, autostart value, and Send To shortcut use Beam-specific identities. A Windows debug build and bundle succeeded in CI run 50460256188. The upstream signed MSIX helper is excluded pending a Beam-owned signed helper; Windows Share integration and an installable release remain unverified.
- Chunk 23 is in progress: macOS app and share extension bundle IDs, shared container, and visible menu names use Beam identities. Signing, share handoff, sandbox access, and release verification remain open.
- Chunk 24 is in progress: the Linux application and Debian package use Beam-specific identities. A Linux debug build and bundle succeeded in CI run 50460256188; portals, discovery, and installable packaging still need verification on supported environments.
- A 1.0.0 release-readiness batch is on `arena/ee96e2b8-beam`: receive destinations (Android SAF trees with subfolder writing, iOS/macOS security-scoped bookmarks), the Transfers tab with retryable history and error summaries, Files search with folder selection and safe duplicate cleanup, `beam://connect/1` deep links on Android, iOS, macOS, Windows and Linux, Beam-branded browser pages with folder upload, a discoverable/visibility toggle, and store metadata (versions, icon, titles, installer identity) for 1.0.0. Unit tests cover send-history sanitization, deep-link routing, SAF target preparation, duplicates and the index; the Rust web-page assertions run in `cargo test`. Local sandbox checks are syntax-level only (no Flutter SDK available); real build and test results come from the pull request CI. Physical-device checks, screenshots, and stock-LocalSend interop tests remain unchecked until devices are available.
