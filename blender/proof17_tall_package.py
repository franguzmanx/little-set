"""Package the taller set 17 render (same room, camera turned to TILT, plate OVY taller) next to places/b12_it17.
Usage: python blender/proof17_tall_package.py RENDER_DIR DEST_SET
RENDER_DIR holds bg_/person_ for the five lights, plant.exr, rig.json and geometry.json from
`OVY=... CAM_TILT=... blender -b -P blender/proof17.py -- RENDER_DIR 128 --set`.
The silent passes (fg_*, *_ambient, *_key) are black in set 17; they are written black at the new size.
Values in set-camera coordinates (lights3d, dirs/depth) turn with the camera; the script checks its turn against Blender's rig.json.
"""
from pathlib import Path
import json, math, shutil, sys
import numpy as np
import OpenEXR, Imath

sys.path.insert(0, str(Path(__file__).resolve().parent))
import light_states as lights

root = Path(__file__).resolve().parents[1]
reference = root / "places/b12_it17"
active = ("front", "front_left", "front_right", "window", "lamp")
HALF = Imath.PixelType(Imath.PixelType.HALF); FLOAT = Imath.PixelType(Imath.PixelType.FLOAT)

def size(path):
    dw = OpenEXR.InputFile(str(path)).header()["dataWindow"]; return dw.max.x + 1, dw.max.y + 1

def write(path, rgba, like):
    h, w = rgba.shape[:2]
    head = OpenEXR.Header(w, h); head["compression"] = OpenEXR.InputFile(str(like)).header()["compression"]
    head["channels"] = {c: Imath.Channel(HALF) for c in "RGBA"}
    out = OpenEXR.OutputFile(str(path), head)
    out.writePixels({c: rgba[..., i].astype(np.float16).tobytes() for i, c in enumerate("RGBA")}); out.close()

def alpha(path):
    f = OpenEXR.InputFile(str(path)); w, h = size(path)
    return np.frombuffer(f.channel("A", FLOAT), np.float32).reshape(h, w)

def turn(v, delta):
    """A vector in set-camera coordinates (x right, y up, -z forward) when the camera looks delta degrees further up."""
    c, s = math.cos(math.radians(delta)), math.sin(math.radians(delta))
    x, y, z = v
    return [x, y * c + z * s, -y * s + z * c]

def package(render, dest):
    if dest.exists(): raise FileExistsError(dest)
    geo = json.loads((render / "geometry.json").read_text()); rig = json.loads((render / "rig.json").read_text())
    config = json.loads((reference / "set.json").read_text())
    tilt, old_tilt = float(geo["plate_tilt"]), float(config["tilt"])
    delta = tilt - old_tilt
    W, H = size(render / "bg_front.exr")
    ovy = H / 720; assert W == 1984
    stage = dest.parent / (".tmp-" + dest.name); shutil.rmtree(stage, ignore_errors=True); stage.mkdir()
    for name in active:
        for kind in ("bg", "person"):
            shutil.copyfile(render / f"{kind}_{name}.exr", stage / f"{kind}_{name}.exr")
    shutil.copyfile(render / "plant.exr", stage / "plant.exr")
    # Silent passes: same channels, same share of the plate size as in set 17, black RGB, the same alpha rule.
    pa = alpha(render / "person_front.exr")
    for f in reference.glob("*.exr"):
        if f.stem.startswith("fg_") or f.stem.endswith(("_ambient", "_key")):
            ow, oh = size(f); share = ow / 1984
            w, h = round(W * share), round(H * share)
            rgba = np.zeros((h, w, 4), np.float32)
            if f.stem.startswith("bg_"): rgba[..., 3] = 1
            elif f.stem.startswith("person_"):
                ys = (np.arange(h) * pa.shape[0] / h).astype(int); xs = (np.arange(w) * pa.shape[1] / w).astype(int)
                rgba[..., 3] = pa[np.ix_(ys, xs)]
            write(stage / f.name, rgba, f)
    shutil.copyfile(reference / "material-probes.json", stage / "material-probes.json")
    # set.json: plate, tilt, and everything given in set-camera coordinates
    config["over"] = [config["over"][0], round(ovy, 6)]
    config["tilt"] = tilt
    config["plate"]["size"] = [W, H]
    config["head"] = geo["head"]; config["hot"] = geo["hot"]
    l3 = config["lights3d"]
    check = {}
    for k, v in rig["lights"].items():
        if k in l3 and isinstance(l3[k], dict) and "pos" in l3[k]:
            check[k] = float(np.abs(np.array(turn(l3[k]["pos"], delta)) - np.array(v["pos"])).max())
            l3[k]["pos"] = v["pos"]
            if "aim" in v and "aim" in l3[k] and k != "window": l3[k]["aim"] = v["aim"]
    if "aim" in l3.get("window", {}): l3["window"]["aim"] = [round(a, 4) for a in turn(l3["window"]["aim"], delta)]
    old_head = l3["head"]; l3["head"] = geo["head_cam"]
    check["head"] = float(np.abs(np.array(turn(old_head, delta)) - np.array(geo["head_cam"])).max())
    l3["source"] = "blender/proof17.py at CAM_TILT %g OVY %.6f, evaluated in overscan camera coordinates" % (tilt, ovy)
    dirs = [turn([d[0], d[1], -dp], delta) for d, dp in zip(config["dirs"], config["depth"])]
    config["dirs"] = [[round(v[0], 4), round(v[1], 4)] for v in dirs]
    config["depth"] = [round(-v[2], 4) if dp != 0 else 0 for v, dp in zip(dirs, config["depth"])]
    config["proof"].update({"size": f"{W} x {H}", "script": "blender/proof17.py (CAM_TILT, OVY), packaged by blender/proof17_tall_package.py",
                            "tall_from": "places/b12_it17: same scene, camera turned %+g degrees, plate %d px taller" % (delta, H - 1872)})
    (stage / "set.json").write_text(json.dumps(config, indent=1) + "\n")
    recipe = {k: (v.get("level", 1.), v["kelvin"]) for k, v in config["states"]["overcast"].items()}
    from PIL import Image
    Image.fromarray(lights.srgb8(lights.room(str(stage), recipe))).save(stage / "beauty.png")
    assert {p.name for p in reference.iterdir() if not p.name.startswith(".")} == {p.name for p in stage.iterdir()}
    stage.rename(dest)
    print(json.dumps({"tilt": tilt, "over": config["over"], "size": [W, H], "turn_check_max_abs_m": check}, indent=1))

if __name__ == "__main__":
    package(Path(sys.argv[1]), Path(sys.argv[2]))
