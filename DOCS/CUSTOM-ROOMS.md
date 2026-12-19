# Custom Rooms Guide

Little Set loads rooms from folders containing a `set.json` file and pre-rendered lighting passes. You can build your own room (in Blender or any renderer) and drop it directly into Little Set without compiling the app.

A complete, working CC0 reference room is included in `examples/sample-room/`.

---

## Make a room from a reference

In **New Room**, attach an image and optionally describe what you want to keep or change. A room photo, landscape, palette, object or design screenshot can all serve as references. Choose one preview or three from the same request.

- “Keep it like the photo, just clear the clutter” keeps the framing, room, furnishings and light as close as possible.
- “Invent a colonial-style country house with this view” uses the landscape through the windows of a new room.
- “Use only the colours” uses the palette while allowing a different layout, furnishings and materials.
- With no description, Little Set uses the image as inspiration for a room designed for video calls.

The Mac checks the reference and covers people it detects before upload. If people cover much of the image, Little Set can use an abstract palette instead and shows this on the review screen. If the Mac can't verify or safely cover the visible people, it asks for another image.

## Where to put custom rooms

Drop any valid room folder into:

```text
~/Library/Application Support/Little Set/Rooms/
```

Or inside the Little Set app:
1. Open **Settings**
2. Scroll to **Custom rooms**
3. Click **Open Folder...**, drop your room folder inside, then click **Reload**

---

## Required folder layout

A room folder (for example `my-office/`) must contain:

```text
my-office/
├── set.json
├── beauty.jpg                  # or beauty.png / beauty.heic (thumbnail shown in picker)
├── plate-scales.json           # optional: HDR scale factors for bright 10-bit PQ .heic plates
├── bg_window.exr               # or bg_window.heic
├── bg_key.exr                  # or bg_key.heic
├── bg_lamp.exr                 # or bg_lamp.heic
├── bg_ambient.exr              # or bg_ambient.heic
├── fg_window.exr               # transparent foreground overlay (lossless .exr)
├── fg_key.exr
├── fg_lamp.exr
├── fg_ambient.exr
├── person_window.exr           # person lighting probe (lossless .exr)
├── person_key.exr
├── person_lamp.exr
└── person_ambient.exr
```

- **Background passes (`bg_*`)** can be linear OpenEXR (`.exr`) or 10-bit HDR ITU-R BT.2100 PQ HEIF (`.heic`).
- **Foreground (`fg_*`)** and **person probe (`person_*`)** passes should stay lossless `.exr` (alpha and probe precision).
- **Additional lights / fixtures / states** declared in `set.json` (under `lights`, `fixtures`, or `states`) must also have matching `.exr` or `.heic` files in the same folder. Entries in `fixtures` may map to explicit `"pass"` and `"person"` filenames (for example, a `"sky"` fixture using `"pass": "bg_key.exr"` and `"person": "person_key.exr"`), or omit `"person"` for camera-only background passes that do not light the seat. Every declared `"person"` file must exist in the room folder.

### Minimal `set.json`

See [`examples/sample-room/set.json`](../examples/sample-room/set.json) for a working minimal manifest. Key fields:

```json
{
  "name": "My Studio",
  "subtitle": "Warm desk and window light",
  "over": [1.25, 1.25],
  "tilt": 8.0,
  "wall": 3.5,
  "plate": {
    "view_horizontal_degrees": 58,
    "display_offset_y_px": 0,
    "reference_view_size": [1280, 720]
  }
}
```

---

## Validate your room before loading

Run the included validator from the repo root:

```sh
python3 tools/check-room.py examples/sample-room
python3 tools/check-room.py /path/to/my-office
```

It checks `set.json` geometry, all 12 mandatory base passes (`.exr` or `.heic`), any extra/state/fixture plates, `plate-scales.json`, and preview thumbnails.

---

## Optional: Compress `.exr` background plates to 10-bit HDR `.heic`

Raw OpenEXR background passes can be 80-200 MB per room. Little Set supports 10-bit PQ HEIF (`.heic`) with automatic HDR peak scaling via `plate-scales.json`, shrinking a room to ~5-8 MB with virtually no quality loss.

Because `compress-room-plates.swift` replaces `bg_*.exr` files in place, **always run it on a copy** of your room folder:

```sh
mkdir -p /tmp/rooms-compressed
cp -R /path/to/my-office /tmp/rooms-compressed/my-office
swift tools/compress-room-plates.swift /tmp/rooms-compressed
```

---

## Reference Blender scripts (`blender/`)

The `blender/` folder contains the MIT-licensed production reference scripts (`room4.py` and the `proof10..proof17` iteration chain) used while building Oak Study, along with `blender/fetch_assets.py` for fetching CC0 Poly Haven textures and models.

Note that the `proof10..proof17` scripts are **development references**, not a one-command standalone render pipeline: several stages expect previously downloaded HDRIs/assets in `vendor/` and intermediate `places/` folders. If you are building a new custom room from scratch, start from the `examples/sample-room/` layout and validate your rendered passes with `tools/check-room.py`.
