# Little Set

![Sample Studio, the included CC0 room](examples/sample-room/beauty.jpg)

A native macOS virtual camera app that puts a realistic, relightable 3D room behind you on video calls. Video processing runs 100% locally on Apple silicon: your camera feed is never uploaded to Little Set servers (it only goes to the video call app you choose).

- **Official signed Mac app + curated rooms:** [littleset.com](https://littleset.com) (free to download and preview; $29.95 once unlocks the call camera, official rooms, 1 year of updates, and direct support)
- **Source code license:** MIT ([LICENSE](LICENSE))
- **Brand, logo & official rooms:** Protected and not covered by MIT ([TRADEMARK.md](TRADEMARK.md)). Official rooms (Oak Study, Reading Room, Green Den) are not included in this repository and are not MIT-licensed.
- **Security & privacy disclosures:** [SECURITY.md](SECURITY.md)

> Building from source is self-supported. Official support and notarized Mac downloads are included with the official app at [littleset.com](https://littleset.com).

---

## Requirements

- Mac with **Apple silicon**
- **macOS 26 or later**
- **Xcode 26** / **Swift 6.1** (tested toolchain for building from source)
- **Apple Developer account** (required by macOS if you want to build and sign the virtual camera extension in `camera/` for Zoom, Meet, or Teams; not required for the standalone preview binary in `live3d/`)
- **Blender** + Python 3 (optional, only if you want to render your own rooms)

---

## 1. Just want to add your own room? (No Xcode needed)

If you already have Little Set installed:

1. Open **Little Set -> Settings -> Custom rooms -> Open Folder...**
   (or go to `~/Library/Application Support/Little Set/Rooms/`).
2. Drop your room folder inside (you can test with `examples/sample-room` from this repo).
3. Click **Reload** in Settings.

See [DOCS/CUSTOM-ROOMS.md](DOCS/CUSTOM-ROOMS.md) for the exact folder layout (`.exr` or 10-bit HDR `.heic`), compression tool, and validator (`python3 tools/check-room.py <folder>`).

---

## 2. Build and run from source (Preview app)

This repo ships a small CC0 sample room (`examples/sample-room`) so a fresh clone runs right away:

```sh
cd live3d
swift build
swift test
.build/debug/LiveSplat ../examples/sample-room
```

*(Note: optional CoreML depth models such as DepthAnythingV2 / MoGe are omitted from the repository and degrade gracefully; they are not required to build or run.)*

---

## 3. Build with the Virtual Camera Extension (Zoom, Meet, Teams)

macOS requires an Apple Developer signing team to activate a CoreMediaIO Camera Extension, and the `.app` bundle must be launched from `/Applications`.

1. Edit `camera/project.yml` and replace:
   - `YOUR_TEAM_ID` with your Apple Developer Team ID
   - `com.example.littleset` with your own bundle identifier (required if you distribute a fork; see [TRADEMARK.md](TRADEMARK.md))
2. Generate and build a distinct fork app (`Little Set OSS.app`, leaving any installed `/Applications/Little Set.app` untouched):
   ```sh
   cd camera
   ./build.sh
   ```
3. Copy the built `Little Set OSS.app` into `/Applications` (the script prints the exact command), open it from `/Applications`, and approve the Camera Extension in **System Settings -> General -> Login Items & Extensions -> Camera Extensions**.

### Source builds vs official builds

- **Source builds and forks** (including the default `com.example.littleset.app` project) **unlock the virtual camera by default**, and automatically disable Sparkle auto-updates, crash summaries, anonymous usage counts, and `littleset.com` feedback submission.
- **Official signed builds** (`com.littleset.app` or `com.littleset.preview` with bundled rooms) bundle the official curated rooms, enable Sparkle auto-updates, and unlock the call camera via a one-time purchase verified offline with an Ed25519 signature.

---

## 4. What talks to the network

Little Set processes live camera frames, the person mask and the final composite on your Mac. It sends the result to the video call app you choose. Little Set never uploads live camera frames.

**Custom Rooms** uses a remote service when you create or edit a room. It receives the prompt you submit and, if you choose a photo or edit a local room, the selected photo or the room's background image. The app screens images on your Mac before upload. The server screens them again for people before generation. You can request previews, refine them, start or cancel a build, and delete a room from your cloud library. The app checks job progress and downloads room files using signed links.

For eligible accounts, the app can automatically refresh your room balance and sync your cloud library when it opens or becomes active again. It also contacts the service when you buy more rooms. Loading a room from a local folder requires no upload. [Custom Rooms client](live3d/Sources/LiveSplat/RemoteRoomMaker.swift) · [Refresh triggers](live3d/Sources/LiveSplat/AppUI.swift)

Official signed builds also use the network for these features.

1. **Account sign-in & offline license verification** ([`live3d/Sources/Account/AccountService.swift`](live3d/Sources/Account/AccountService.swift)): The app signs you in and refreshes purchase status through `littleset.com`. Entitlement tokens are verified locally with Ed25519 so purchased Macs work offline.
2. **Anonymous usage counts (opt-out)** ([`live3d/Sources/Account/Usage.swift`](live3d/Sources/Account/Usage.swift), `/api/app-event`): Enabled by default in official signed builds and can be turned off in Settings. Uses a strict allow-list of event names (`app_opened`, `room_changed`, `call_camera_connected`, `app_error`, `app_crash`), random install ID, and never sends video, names, or file paths. Off in source builds and forks.
3. **Crash summaries & user-initiated feedback** ([`live3d/Sources/LiveSplat/Diagnostics.swift`](live3d/Sources/LiveSplat/Diagnostics.swift), `/api/app-feedback`): Feedback is sent only when you press Send in the official app, with home paths and tokens scrubbed by `UsageReporter.sanitize`. Off in source builds and forks.
4. **App updates** ([`live3d/Sources/LiveSplat/Updater.swift`](live3d/Sources/LiveSplat/Updater.swift)): Sparkle 2 checks `littleset.com/appcast.xml` in official signed builds and never installs while a call is active. Off in source builds and forks.

---

## 5. Custom rooms and Blender reference scripts

- `examples/sample-room/`: Complete, ready-to-run CC0 sample room (`set.json` + 10-bit PQ `.heic` background passes + transparent `.exr` foreground/probe passes + `beauty.jpg`).
- `tools/check-room.py`: Validates any room folder before loading (`python3 tools/check-room.py examples/sample-room`).
- `tools/compress-room-plates.swift`: Compresses OpenEXR background passes to 10-bit HDR PQ HEIF (run on a copy of your room folder).
- `blender/`: Production reference scripts used to develop Oak Study, plus `fetch_assets.py` for CC0 Poly Haven assets. See [DOCS/CUSTOM-ROOMS.md](DOCS/CUSTOM-ROOMS.md).

---

## Repository structure

- `examples/sample-room/`: Ready-to-run CC0 sample room
- `live3d/`: Native macOS Swift app, Metal/Core Image matte & relighting engine, SwiftUI UI, and account/entitlement library
- `Packages/RelightSplatter/`: Patched MIT copy of [MetalSplatter](https://github.com/scier/MetalSplatter) for relightable Gaussian splats
- `camera/`: CoreMediaIO Virtual Camera System Extension + XcodeGen spec
- `blender/`: Reference Blender scene scripts and CC0 asset fetcher
- `tools/`: Room validator (`check-room.py`) and 10-bit PQ HEIF room plate compressor (`compress-room-plates.swift`)
- `DOCS/`: Custom rooms guide (`DOCS/CUSTOM-ROOMS.md`)

---

## License & Trademark

- Source code and scripts in this repository are licensed under the **MIT License** ([LICENSE](LICENSE)).
- `examples/sample-room/` and Poly Haven assets fetched by `blender/fetch_assets.py` are **CC0** (public domain).
- The **Little Set** name, logo, app icon, website, and official rooms are **not** covered by MIT ([TRADEMARK.md](TRADEMARK.md)).
- Third-party open-source attributions (including Sparkle 2, MetalSplatter, Khronos PBR Neutral, and CC0 assets): [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- Contributing & issue guidelines: [CONTRIBUTING.md](CONTRIBUTING.md).
