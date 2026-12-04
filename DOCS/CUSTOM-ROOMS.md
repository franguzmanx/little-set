# Creating & Installing Custom Rooms

Little Set loads rooms at runtime as plain folders - no code changes or recompiling required.

## Where to put your room

Drop your room folder into:

```text
~/Library/Application Support/Little Set/Rooms/<your-room-id>/
```

Or click **Little Set → Settings → Custom rooms → Open Folder…**, paste your folder in, and click **Reload**.

- The folder name becomes the room ID (e.g. `my_office`).
- A folder ending in `_tall` (e.g. `my_office_tall`) is treated as a taller-overscan version of `my_office` and automatically takes priority when valid.

---

## Required files in a room folder

Every room folder uses the same multi-pass HDR format that Little Set's built-in rooms use. Each plate may be **`.exr`** (linear OpenEXR) or **`.heic`** (10-bit ITU-R BT.2100 PQ HEIF compressed with `tools/compress-room-plates.swift`):

```text
my_office/
├── set.json                    # Room name, camera angle, overscan, light fixtures & states
├── beauty.png                  # Optional, recommended: beauty.png, beauty.heic, or beauty.jpg (thumbnail)
├── bg_window.exr (or .heic)    # Background plate lit by window
├── fg_window.exr (or .heic)    # Foreground layer (can be transparent/black if nothing is in front of you)
├── person_window.exr (or .heic)# Light cast on a neutral stand-in at the seat
├── bg_key.exr (or .heic)
├── fg_key.exr (or .heic)
├── person_key.exr (or .heic)
├── bg_lamp.exr (or .heic)
├── fg_lamp.exr (or .heic)
├── person_lamp.exr (or .heic)
├── bg_ambient.exr (or .heic)
├── fg_ambient.exr (or .heic)
├── person_ambient.exr (or .heic)
└── (optional extra files)      # e.g. bg_front.exr/.heic, person_front.exr, plant.exr, plate-scales.json
```

> **Note:** Even if your room uses custom `fixtures` in `set.json` (like `front`, `front_left`, `front_right`) and doesn't need foreground objects or `key`/`ambient` lights, keep silent/black plates for the 12 base passes (`bg_`, `fg_`, `person_` × `window`, `key`, `lamp`, `ambient`) so `RoomCatalog` accepts the folder. See `blender/proof17_tall_package.py` for how the built-in packager writes those silent passes automatically.

---

## Minimal `set.json`

```json
{
  "name": "My Studio",
  "subtitle": "Warm wood and window light",
  "over": [1.55, 2.6],
  "tilt": 6.0,
  "plate": {
    "view_horizontal_degrees": 58.0,
    "reference_view_size": [1280, 720],
    "display_offset_y_px": 112.0
  }
}
```

- `name` and `subtitle`: Shown in the room picker. If omitted, the folder name is used.
- `over`: Overscan multiplier `[width, height]` relative to 1280×720 (`[1, 1]` = static plate; `height > 1.01` enables live screen-tilt movement).
- `tilt` / `tilt_max`: Camera pitch (degrees) the plate was rendered at, and optional upper tilt cap.
- `plate.view_horizontal_degrees`: Horizontal field of view of the rendered plate (default `58`).
- `fixtures` & `states` (optional): Per-light recipes (`day`, `overcast`, `golden hour`, `blue hour`, `night`, etc.). While Little Set is running, saving `set.json` reloads the lighting recipes live.

---

## Optional: Shrink room size ~12× with 10-bit PQ HEIC

After rendering `.exr` passes, you can compress background plates and `beauty.png` in place (preserving full HDR range via `plate-scales.json` while keeping `fg_*.exr` and `person_*.exr` lossless):

```sh
swift tools/compress-room-plates.swift ~/Library/Application\ Support/Little\ Set/Rooms
```

---

## Validate your room before opening Little Set

Run the included checker from the repo root:

```sh
python3 tools/check-room.py ~/Library/Application\ Support/Little\ Set/Rooms/my_office
```

It checks `set.json`, camera geometry bounds, all 12 base passes (`.exr` or `.heic`), any extra fixture/light/sun passes named in `set.json`, and whether a beauty thumbnail (`beauty.png`, `beauty.heic`, or `beauty.jpg`) is present.

---

## How Little Set builds rooms in Blender

The `blender/` folder contains the CC0 Blender workflow used to create Oak Study:

1. Fetch CC0 Poly Haven assets:
   ```sh
   python3 blender/fetch_assets.py
   ```
2. Render a room set in headless Blender:
   ```sh
   blender -b -P blender/proof17.py -- out/my_render 128 --set
   ```
3. Package the rendered passes into a room folder (see `blender/proof17_package.py` and `blender/proof17_tall_package.py`).
4. Validate with `python3 tools/check-room.py <folder>` and copy into `~/Library/Application Support/Little Set/Rooms/`.

### Tips for rooms that look real on a webcam
- Keep everything visible within ~0.5 m of the back wall, with the back wall 3 m+ behind the camera.
- Leave a calm, low-contrast wall area behind the presenter's head and shoulders (put furniture, lamps, plants, and art to the sides).
- Render light passes neutral white and let `set.json` color-temperature states tint them live (only practical lamps bake their warm bulb).
- Use CC0 assets (like Poly Haven) if you plan to share your room publicly.
