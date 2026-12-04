"""Composite the rendered artwork and contact shadows onto the immutable iteration 16 plates.

Run with the render directory, preview directory, new set directory and comparison JPEG.
"""
from contextlib import closing
from pathlib import Path
import json
import shutil
import sys
from tempfile import TemporaryDirectory

import numpy as np
import OpenEXR

from proof14e_package import active, compare, validate_exr


def insert_print(source, render, dest):
    # Native camera pixels. Keep 8 px around the frame and fade the nearby bounce over 24 px.
    y, x = np.ogrid[:1872, :1984]
    edges = ((x-1028)/24, (1307-x)/24, (y-828)/24, (1182-y)/24)
    weight = np.ones((1872, 1984), dtype=np.float32)
    for edge in edges:
        weight *= edge.clip(0, 1)
    with closing(OpenEXR.InputFile(str(source))) as old, closing(OpenEXR.InputFile(str(render))) as new:
        header = old.header()
        channels = {}
        for name, channel in header["channels"].items():
            dtype = {1: np.float16, 2: np.float32}[channel.type.v]
            def read(image):
                return np.frombuffer(image.channel(name), dtype).reshape(weight.shape).astype(np.float32)
            before, after = read(old), read(new)
            channels[name] = (before + weight*(after-before)).astype(dtype).tobytes()
        with closing(OpenEXR.OutputFile(str(dest), header)) as output:
            output.writePixels(channels)


def package(render, previews, dest, sheet):
    original = Path(__file__).resolve().parents[1]/"places/b12_it16"
    if dest.exists():
        raise FileExistsError(dest)
    config = json.loads((original/"set.json").read_text())
    rig = json.loads((render/"rig.json").read_text())
    geometry = json.loads((render/"geometry.json").read_text())
    assert config["states"] == rig["states"]
    assert all(config["lights3d"][key] == value for key, value in rig["lights"].items())
    assert all(config[key] == geometry[key] for key in ("cam_z","head_z","head","hot"))
    config["proof"].update(iteration=17, script="blender/proof17.py")
    config["lights3d"]["source"] = config["lights3d"]["source"].replace("proof16", "proof17")
    with TemporaryDirectory(dir=dest.parent) as scratch:
        stage = Path(scratch)/dest.name
        stage.mkdir()
        for plate in original.glob("*.exr"):
            output = stage/plate.name
            if plate.name in {f"bg_{name}.exr" for name in active}:
                insert_print(plate, render/plate.name, output)
            else:
                shutil.copyfile(plate, output)
            validate_exr(output, original)
        shutil.copyfile(original/"material-probes.json", stage/"material-probes.json")
        (stage/"set.json").write_text(json.dumps(config, indent=1)+"\n")
        compare(stage, previews, sheet, "G")
        stage.rename(dest)


if __name__ == "__main__":
    package(*map(Path, sys.argv[1:]))
