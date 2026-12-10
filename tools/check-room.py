#!/usr/bin/env python3
"""Validate a Little Set room folder before dropping it into ~/Library/Application Support/Little Set/Rooms.

Supports both linear OpenEXR (.exr) and 10-bit HDR PQ HEIF (.heic) room plates,
matching live3d/Sources/LiveSplat/RoomCatalog.swift.

Usage:
    python3 tools/check-room.py <room-folder>
"""
from __future__ import annotations

import json
import math
import sys
from pathlib import Path

BASE_LIGHTS = ("window", "key", "lamp", "ambient")
BASE_PASSES = ("bg", "fg", "person")
PLATE_EXTS = (".exr", ".heic")
BEAUTY_NAMES = ("beauty.png", "beauty.heic", "beauty.jpg")


def _finite_number(value: object) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def _has_plate(room_dir: Path, base_or_filename: str) -> bool:
    stem = base_or_filename
    for ext in PLATE_EXTS:
        if stem.endswith(ext):
            stem = stem[: -len(ext)]
            break
    return any((room_dir / f"{stem}{ext}").is_file() for ext in PLATE_EXTS)


def validate_room(room_dir: Path) -> tuple[list[str], list[str]]:
    """Return (errors, warnings) matching RoomCatalog.swift and Stage.init."""
    errors: list[str] = []
    warnings: list[str] = []

    if not room_dir.is_dir():
        return [f"Not a directory: {room_dir}"], []

    set_json_path = room_dir / "set.json"
    if not set_json_path.is_file():
        return [f"Missing required file: {set_json_path.name}"], []

    try:
        spec = json.loads(set_json_path.read_text(encoding="utf-8"))
    except Exception as exc:
        return [f"set.json is not valid JSON: {exc}"], []

    if not isinstance(spec, dict):
        return ["set.json root must be a JSON object"], []

    # RoomGeometry validation (mirrors live3d/Sources/LiveSplat/RoomCatalog.swift)
    plate = spec.get("plate")
    if plate is not None and not isinstance(plate, dict):
        errors.append("set.json 'plate' must be an object when present")
        plate = {}
    plate = plate or {}

    angle = plate.get("view_horizontal_degrees", 58)
    if not _finite_number(angle) or not (1 <= angle < 179):
        errors.append(f"plate.view_horizontal_degrees must be in [1, 179), got {angle!r}")

    overscan = spec.get("over", [1, 1])
    if (
        not isinstance(overscan, list)
        or len(overscan) != 2
        or not all(_finite_number(v) and v >= 1 for v in overscan)
    ):
        errors.append(f"over must be a 2-number array with values >= 1, got {overscan!r}")

    tilt = spec.get("tilt", 8)
    tilt_max = spec.get("tilt_max", 90)
    if not _finite_number(tilt):
        errors.append(f"tilt must be a finite number, got {tilt!r}")
    if not _finite_number(tilt_max):
        errors.append(f"tilt_max must be a finite number, got {tilt_max!r}")

    ref_size = plate.get("reference_view_size")
    if ref_size is not None:
        if (
            not isinstance(ref_size, list)
            or not ref_size
            or not _finite_number(ref_size[-1])
            or ref_size[-1] <= 0
        ):
            errors.append(f"plate.reference_view_size must end with a positive number, got {ref_size!r}")

    drop = plate.get("display_offset_y_px", 0)
    if not _finite_number(drop):
        errors.append(f"plate.display_offset_y_px must be a finite number, got {drop!r}")

    # Mandatory 12 base passes (.exr or .heic, matching RoomCatalog.plateURL)
    for light in BASE_LIGHTS:
        for kind in BASE_PASSES:
            base = f"{kind}_{light}"
            if not _has_plate(room_dir, base):
                errors.append(f"Missing required pass: {base}.exr (or .heic)")

    # Fixtures declared in set.json (both base and extra fixtures)
    fixtures = spec.get("fixtures")
    if isinstance(fixtures, list):
        for fx in fixtures:
            if not isinstance(fx, dict):
                continue
            name = fx.get("name")
            if not isinstance(name, str) or not name:
                continue
            if "pass" in fx and fx["pass"] is not None:
                bg_name = fx["pass"]
                if not isinstance(bg_name, str) or not bg_name.strip():
                    errors.append(f"Fixture '{name}' has an invalid 'pass' field: {bg_name!r}")
                elif not _has_plate(room_dir, bg_name.strip()):
                    errors.append(f"Fixture '{name}' is missing pass: {bg_name.strip()}")
            elif name not in BASE_LIGHTS:
                bg_name = f"bg_{name}"
                if not _has_plate(room_dir, bg_name):
                    errors.append(f"Fixture '{name}' is missing pass: {bg_name}")

            if "person" in fx and fx["person"] is not None:
                person_name = fx["person"]
                if not isinstance(person_name, str) or not person_name.strip():
                    errors.append(f"Fixture '{name}' has an invalid 'person' field: {person_name!r}")
                elif not _has_plate(room_dir, person_name.strip()):
                    errors.append(f"Fixture '{name}' is missing person pass: {person_name.strip()}")

    # Extra lights declared in set.json
    lights = spec.get("lights")
    if isinstance(lights, list):
        for light in lights:
            if not isinstance(light, dict):
                continue
            name = light.get("name")
            if not isinstance(name, str) or not name:
                continue
            bg_base = light.get("pass") if isinstance(light.get("pass"), str) and light.get("pass").strip() else f"bg_{name}"
            if not _has_plate(room_dir, bg_base):
                errors.append(f"Extra light '{name}' is missing: {bg_base}.exr (or .heic)")
            person_declared = light.get("person")
            if person_declared is not None:
                if not isinstance(person_declared, str) or not person_declared.strip():
                    errors.append(f"Extra light '{name}' has an invalid 'person' field: {person_declared!r}")
                elif not _has_plate(room_dir, person_declared.strip()):
                    errors.append(f"Extra light '{name}' is missing person pass: {person_declared.strip()}")
            else:
                person_base = f"person_{name}"
                if not _has_plate(room_dir, person_base):
                    errors.append(f"Extra light '{name}' is missing: {person_base}.exr (or .heic)")

    # Suns declared in set.json
    suns = spec.get("suns")
    if isinstance(suns, list):
        for idx, _ in enumerate(suns):
            for base in (f"bg_sun{idx}", f"person_sun{idx}"):
                if not _has_plate(room_dir, base):
                    errors.append(f"Sun {idx} is missing: {base}.exr (or .heic)")

    # Optional plate-scales.json check
    scales_path = room_dir / "plate-scales.json"
    if scales_path.is_file():
        try:
            scales = json.loads(scales_path.read_text(encoding="utf-8"))
            if not isinstance(scales, dict) or not all(
                isinstance(k, str) and _finite_number(v) and v > 0 for k, v in scales.items()
            ):
                errors.append("plate-scales.json must map plate names to positive finite numbers")
        except Exception as exc:
            errors.append(f"plate-scales.json is not valid JSON: {exc}")

    # Friendly recommendations
    if not any((room_dir / name).is_file() for name in BEAUTY_NAMES):
        warnings.append("Missing beauty.png/beauty.heic/beauty.jpg (recommended for the room picker thumbnail)")
    if not isinstance(spec.get("name"), str) or not spec["name"].strip():
        warnings.append(f"set.json has no 'name' field (room will appear as '{room_dir.name}')")

    return errors, warnings


def main(argv: list[str]) -> int:
    if len(argv) != 2 or argv[1] in ("-h", "--help"):
        print("Usage: python3 tools/check-room.py <room-folder>", file=sys.stderr)
        return 2

    room_dir = Path(argv[1]).expanduser().resolve()
    errors, warnings = validate_room(room_dir)

    for w in warnings:
        print(f"warning: {w}")
    for e in errors:
        print(f"error: {e}", file=sys.stderr)

    if errors:
        print(f"\nFAILED: {room_dir.name} ({len(errors)} error(s), {len(warnings)} warning(s))", file=sys.stderr)
        return 1

    print(f"OK: {room_dir.name} is ready for Little Set ({len(warnings)} warning(s))")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
