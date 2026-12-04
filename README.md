# Little Set

![Little Set: a realistic, relightable 3D room behind you on macOS video calls](DOCS/cover.jpg)

A native macOS virtual camera app that puts a realistic, relightable 3D room behind you on video calls. Everything runs locally on Apple silicon - your video never leaves your Mac.

- **Official signed Mac app + rooms:** [littleset.com](https://littleset.com) ($29.95 once, try free, 1 year of updates)
- **Source code license:** MIT ([LICENSE](LICENSE))
- **Name, logo & branding:** Protected - not covered by MIT ([TRADEMARK.md](TRADEMARK.md))

> Building from source is self-supported. Official support and notarized Mac downloads are included with the official app at [littleset.com](https://littleset.com).

---

## Requirements

- Mac with **Apple silicon**
- **macOS 26 or later**
- **Xcode** (to build from source)
- **Blender** + Python 3 (optional, only if you want to render rooms yourself)
- **Apple Developer account** (optional, only required by macOS to sign the virtual camera extension for Zoom/Meet/Teams)

---

## 1. Just want to add your own room? (No Xcode needed)

If you already have Little Set installed:

1. Open **Little Set → Settings → Custom rooms → Open Folder…**
   (or go to `~/Library/Application Support/Little Set/Rooms/`).
2. Drop your room folder inside.
3. Click **Reload** in Settings.

See [DOCS/CUSTOM-ROOMS.md](DOCS/CUSTOM-ROOMS.md) for the exact folder layout (`.exr` or 10-bit HDR `.heic`), Blender workflow, compression tool, and validator (`python3 tools/check-room.py <folder>`).

---

## 2. Build and run from source (Preview app)

```sh
cd live3d
swift build
swift test
```

To launch with a rendered room folder:

```sh
.build/debug/LiveSplat /path/to/your-room
```

*(Note: Sparkle auto-updates, crash diagnostics, and anonymous usage counts are automatically off in development/source builds.)*

---

## 3. Build with the Virtual Camera Extension (Zoom, Meet, Teams)

macOS requires a real Apple Developer signing team to activate a CoreMediaIO Camera Extension, and the app must run from `/Applications`.

1. Edit `camera/project.yml` and replace:
  - `YOUR_TEAM_ID` with your Apple Developer Team ID
  - `com.example.littleset` with your own bundle identifier (required if you distribute a fork; see [TRADEMARK.md](TRADEMARK.md))
2. Install [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
3. Run:

```sh
./camera/build.sh
```

---

## 4. Render Oak Study (or build your own room) in Blender

Download the free CC0 Poly Haven models, textures, and HDRIs:

```sh
python3 blender/fetch_assets.py
```

Then follow [DOCS/CUSTOM-ROOMS.md](DOCS/CUSTOM-ROOMS.md) to render, optionally compress to 10-bit PQ HEIC, and validate a room folder.

---

## License & Trademark

- Code in this repository is licensed under the **MIT License** ([LICENSE](LICENSE)).
- Third-party notices are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- The **Little Set** name, logo, app icon, and `littleset.com` are **not** licensed under MIT. If you distribute a fork or modified build, use your own name, icon, and bundle ID and state that it is unofficial. See [TRADEMARK.md](TRADEMARK.md).
