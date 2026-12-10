"""Tests for tools/check-room.py."""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parent / "check-room.py"
SPEC = importlib.util.spec_from_file_location("check_room", SCRIPT)
assert SPEC and SPEC.loader
check_room = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(check_room)


def make_valid_room(
    root: Path,
    name: str = "my_studio",
    spec: dict | None = None,
    with_beauty: str | None = "beauty.png",
    bg_ext: str = "exr",
) -> Path:
    folder = root / name
    folder.mkdir(parents=True)
    payload = spec if spec is not None else {
        "name": "My Studio",
        "subtitle": "Warm wood",
        "over": [1.55, 2.6],
        "tilt": 6.0,
        "plate": {"view_horizontal_degrees": 58.0, "reference_view_size": [1280, 720], "display_offset_y_px": 112.0},
    }
    (folder / "set.json").write_text(json.dumps(payload), encoding="utf-8")
    for light in ("window", "key", "lamp", "ambient"):
        (folder / f"bg_{light}.{bg_ext}").write_bytes(b"")
        (folder / f"fg_{light}.exr").write_bytes(b"")
        (folder / f"person_{light}.exr").write_bytes(b"")
    if with_beauty:
        (folder / with_beauty).write_bytes(b"")
    return folder


class CheckRoomTests(unittest.TestCase):
    def test_valid_exr_room_passes_cleanly(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            room = make_valid_room(Path(tmp))
            errors, warnings = check_room.validate_room(room)
            self.assertEqual(errors, [])
            self.assertEqual(warnings, [])

    def test_valid_heic_compressed_room_passes_cleanly(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            room = make_valid_room(Path(tmp), name="heic_room", with_beauty="beauty.heic", bg_ext="heic")
            (room / "plate-scales.json").write_text(json.dumps({"bg_window": 2.0}), encoding="utf-8")
            errors, warnings = check_room.validate_room(room)
            self.assertEqual(errors, [])
            self.assertEqual(warnings, [])

    def test_missing_pass_is_reported(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            room = make_valid_room(Path(tmp))
            (room / "bg_lamp.exr").unlink()
            errors, _ = check_room.validate_room(room)
            self.assertIn("Missing required pass: bg_lamp.exr (or .heic)", errors)

    def test_missing_fixture_pass_is_reported(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            room = make_valid_room(
                Path(tmp),
                spec={
                    "name": "Fixture Room",
                    "plate": {"view_horizontal_degrees": 58.0},
                    "fixtures": [{"name": "front", "pass": "bg_front.exr", "person": "person_front.exr"}],
                },
            )
            errors, _ = check_room.validate_room(room)
            self.assertIn("Fixture 'front' is missing pass: bg_front.exr", errors)
            self.assertIn("Fixture 'front' is missing person pass: person_front.exr", errors)

    def test_windowed_sky_fixture_pointing_to_person_key_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            room = make_valid_room(
                Path(tmp),
                name="windowed_sky_room",
                spec={
                    "name": "Windowed Room",
                    "plate": {"view_horizontal_degrees": 70.0},
                    "fixtures": [
                        {"name": "window", "pass": "bg_window.exr", "person": "person_window.exr"},
                        {"name": "lamp", "pass": "bg_lamp.exr", "person": "person_lamp.exr"},
                        {"name": "sky", "pass": "bg_key.exr", "person": "person_key.exr"},
                    ],
                },
            )
            errors, warnings = check_room.validate_room(room)
            self.assertEqual(errors, [])
            self.assertEqual(warnings, [])
            self.assertEqual(check_room.main(["check-room.py", str(room)]), 0)

    def test_missing_declared_person_file_fails_cli(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            room = make_valid_room(
                Path(tmp),
                name="missing_sky_person",
                spec={
                    "name": "Broken Sky Room",
                    "plate": {"view_horizontal_degrees": 70.0},
                    "fixtures": [
                        {"name": "window", "pass": "bg_window.exr", "person": "person_window.exr"},
                        {"name": "sky", "pass": "bg_key.exr", "person": "person_sky.exr"},
                    ],
                },
            )
            errors, _ = check_room.validate_room(room)
            self.assertIn("Fixture 'sky' is missing person pass: person_sky.exr", errors)
            self.assertEqual(check_room.main(["check-room.py", str(room)]), 1)

    def test_base_fixture_with_missing_explicit_person_file_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            room = make_valid_room(
                Path(tmp),
                name="missing_base_person_override",
                spec={
                    "name": "Broken Base Fixture",
                    "plate": {"view_horizontal_degrees": 58.0},
                    "fixtures": [
                        {"name": "window", "pass": "bg_window.exr", "person": "person_window_custom.exr"},
                    ],
                },
            )
            errors, _ = check_room.validate_room(room)
            self.assertIn("Fixture 'window' is missing person pass: person_window_custom.exr", errors)
            self.assertEqual(check_room.main(["check-room.py", str(room)]), 1)

    def test_missing_required_base_person_pass_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            room = make_valid_room(Path(tmp), name="missing_base_person")
            (room / "person_lamp.exr").unlink()
            errors, _ = check_room.validate_room(room)
            self.assertIn("Missing required pass: person_lamp.exr (or .heic)", errors)
            self.assertEqual(check_room.main(["check-room.py", str(room)]), 1)

    def test_camera_only_fixture_without_person_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            room = make_valid_room(
                Path(tmp),
                name="camera_only_ext",
                spec={
                    "name": "Reading Room Style",
                    "plate": {"view_horizontal_degrees": 58.0},
                    "fixtures": [
                        {"name": "window", "pass": "bg_window.exr", "person": "person_window.exr"},
                        {"name": "ext", "pass": "bg_ext.exr"},
                    ],
                },
            )
            (room / "bg_ext.exr").write_bytes(b"")
            errors, warnings = check_room.validate_room(room)
            self.assertEqual(errors, [])
            self.assertEqual(warnings, [])

    def test_invalid_geometry_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            room = make_valid_room(
                Path(tmp),
                spec={"over": [0.5, 1.0], "plate": {"view_horizontal_degrees": 200}},
                with_beauty=None,
            )
            errors, warnings = check_room.validate_room(room)
            self.assertEqual(len(errors), 2)
            self.assertEqual(len(warnings), 2)


if __name__ == "__main__":
    unittest.main()
