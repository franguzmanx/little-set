"""light_states.py - the light states of a set, each one ONLY a mix of its separate passes: a level and a colour temperature per pass.
Usage: brand/logo/.venv/bin/python -I blender/light_states.py <set dir> [--write] [--list]
  --write   put the recipes into <set dir>/set.json as "states" (name -> pass -> {"level", "kelvin"}) and save beauty.png (the default state)
  --list    print the recipes as a table

The plates are scene-linear and white (the lamp's is the exception: its bulb and cloth are in the plate at LAMP_BAKED kelvin). A state gives
each pass a level and a kelvin. The picture is  sum over passes of  plate x level x tint(kelvin),  tint = the light's colour for a camera
balanced at 6500 K, luminance 1, so a level means the same brightness at any colour. For the lamp, tint = tint(kelvin) / tint(LAMP_BAKED).
Colour from kelvin: Planckian locus below 4000 K (Kim et al. 2002 approximation), CIE daylight locus from 4000 K (CIE 15, D series), to linear
sRGB with the D65 matrix.

Where the kelvins come from: the direct sun's is computed from its elevation (blender/sun_colour.py: Planck 5778 K through Rayleigh, aerosol and
ozone at the Kasten-Young air mass, then McCamy's CCT; the table is in that file). The others are textbook values written from memory on
2026-11-23, not looked up again: overcast sky 6500 K (CIE D65); light from a clear blue sky without the sun 9000 to 15000 K; dusk after sunset
9000 to 12000 K; a warm white household lamp 2700 to 3000 K.
Needs OpenEXR, numpy and Pillow (the venv in brand/logo has them).
"""
import sys, os, json
import numpy as np

LUM = np.array([0.2126, 0.7152, 0.0722], np.float32)
LAMP_BAKED = 3800
_M = np.array([[3.2404542, -1.5371385, -0.4985314], [-0.9692660, 1.8760108, 0.0415560], [0.0556434, -0.2040259, 1.0572252]])

def _xy(T):
    if T < 4000:
        x = -0.2661239e9 / T**3 - 0.2343589e6 / T**2 + 0.8776956e3 / T + 0.179910
        y = (-1.1063814 * x**3 - 1.34811020 * x**2 + 2.18555832 * x - 0.20219683) if T < 2222 else (-0.9549476 * x**3 - 1.37418593 * x**2 + 2.09137015 * x - 0.16748867)
        return x, y
    x = (-4.6070e9 / T**3 + 2.9678e6 / T**2 + 0.09911e3 / T + 0.244063) if T <= 7000 else (-2.0064e9 / T**3 + 1.9018e6 / T**2 + 0.24748e3 / T + 0.237040)
    return x, -3.0 * x * x + 2.870 * x - 0.275
def _raw(T): x, y = _xy(T); return _M @ np.array([x / y, 1.0, (1 - x - y) / y])
_W = _raw(6504.0)
def kelvin(T):
    """linear sRGB colour of a light of T kelvin for a camera balanced at 6500 K, luminance 1"""
    c = np.maximum(_raw(float(T)) / _W, 0.0); return (c / float(c @ LUM)).astype(np.float32)
def tint(name, T): return kelvin(T) / kelvin(LAMP_BAKED) if name == "lamp" else kelvin(T)

# name -> pass -> (level, kelvin). A pass that is not named is off. Levels are relative to the plates of blender/room4.py as rendered.
# "camera" is not a pass: it is the white balance of the webcam in that state (kelvin). Left out = 6500 K. A webcam balances on what it sees,
# so by lamp light alone it sits near 4000 K, not at 6500 K, and the room looks warm, not orange.
# Proof 9. The sun's kelvin in a state is not chosen by hand: it is blender/sun_colour.py kelvin(elevation of that sun), the same number room4.py
# writes into set.json (sun0 38 deg 4900 K, sun1 30 deg 4750 K, sun2 19 deg 4380 K, sun3 9 deg 3610 K, sun_left 9 deg 3590 K).
# At night no daylight is left, so two daylight passes are used warm, as room light: window_left is the room's light reaching the sheer head on,
# and a little of window fills the panes behind the sheer (a dark pane showed through the cloth without it).
DAY = {"window": (0.98, 7500), "outside": (1.0, 7500), "window_left": (0.2, 7500), "key": (0.7, 6500), "ambient": (1.5, 6500), "room_warm": (0.24, 2700), "lamp": (1.0, 4000)}
STATES = {
    "day": DAY,
    "overcast": {"window": (1.2, 6500), "outside": (1.8, 6500), "window_left": (0.6, 6500), "key": (0.9, 6500), "ambient": (4.0, 6500), "lamp": (0.25, 3800)},
    "clear midday": {"sun1": (0.85, 4750), "window": (0.8, 7000), "outside": (1.3, 9000), "window_left": (0.2, 6500), "key": (0.5, 6000), "ambient": (1.8, 5500)},
    "golden hour": {"sun3": (0.95, 3610), "window": (0.5, 6500), "outside": (0.9, 4500), "window_left": (0.15, 6500), "key": (0.3, 4500), "ambient": (3.5, 3600), "room_warm": (0.15, 2700), "lamp": (0.8, 3800), "camera": (1.0, 5200)},
    "blue hour": {"window": (0.20, 7500), "outside": (0.35, 9000), "window_left": (0.1, 7500), "key": (0.1, 6500), "ambient": (2.0, 3200), "room_warm": (0.40, 2900), "lamp": (1.2, 3200), "camera": (1.0, 4400)},
    "night": {"room_warm": (0.4, 2900), "window_left": (1.2, 3000), "ambient": (1.0, 3000), "lamp": (1.3, 2800), "window": (0.22, 3000), "camera": (1.0, 3200)},
    "hard sun right": {"sun2": (0.95, 4380), "window": (0.7, 7000), "outside": (1.2, 8000), "window_left": (0.2, 7000), "key": (0.5, 6500), "ambient": (1.5, 6000), "lamp": (0.5, 3800)},
    "hard sun left": {"sun_left": (0.9, 3590), "window": (0.55, 7000), "window_left": (0.4, 7000), "outside": (1.0, 8000), "key": (0.3, 6500), "ambient": (1.5, 6000), "lamp": (0.5, 3800)},
}
def passes(state): return {n: v for n, v in state.items() if n != "camera"}
def camera(state):
    """gain per channel of the webcam's white balance in this state (1,1,1 at 6500 K); a white under light of that kelvin comes out grey, luminance kept"""
    if "camera" not in state: return np.ones(3, np.float32)
    return (1.0 / kelvin(state["camera"][1])).astype(np.float32)

def read(path, alpha=False):
    import OpenEXR, Imath
    float_channel = Imath.PixelType(Imath.PixelType.FLOAT)
    f = OpenEXR.InputFile(path); dw = f.header()["dataWindow"]; w, h = dw.max.x - dw.min.x + 1, dw.max.y - dw.min.y + 1
    ch = "RGBA" if alpha and "A" in f.header()["channels"] else "RGB"
    return np.stack([np.frombuffer(f.channel(c, float_channel), np.float32).reshape(h, w) for c in ch], -1)

_cache = {}
def plate(path, alpha=False):
    k = (path, alpha)
    if k not in _cache: _cache[k] = read(path, alpha)
    return _cache[k]

def room(d, state):
    """the room alone in this state: linear RGB, the size of the plates"""
    return sum(plate(f"{d}/bg_{n}.exr") * (lv * tint(n, k)) for n, (lv, k) in passes(state).items()) * camera(state)

def person(d, state, pd=None):
    """the stand-in's plates in this state (premultiplied RGB, alpha). pd = another folder with person plates (another head position)."""
    pd = pd or d; a = None; rgb = 0
    for n, (lv, k) in passes(state).items():
        p = f"{pd}/person_{n}.exr"
        if not os.path.exists(p): continue                     # "outside" lights nothing
        x = plate(p, alpha=True); rgb = rgb + x[..., :3] * (lv * tint(n, k)); a = x[..., 3:4] if a is None else a
    if a is None: a = plate(f"{pd}/person_window.exr", alpha=True)[..., 3:4]; rgb = np.zeros(a.shape[:2] + (3,), np.float32)
    return rgb * camera(state), a

def srgb8(x):
    x = np.clip(x, 0, 1); return (np.where(x < 0.0031308, 12.92 * x, 1.055 * x ** (1 / 2.4) - 0.055) * 255 + 0.5).astype(np.uint8)

def main():
    d = sys.argv[1]
    if "--list" in sys.argv:
        for s, r in STATES.items(): print(f"{s:16s}", "  ".join((f"{n} {lv:g} @ {k} K" if n != "camera" else f"camera balanced at {k} K") for n, (lv, k) in r.items()))
    if "--write" in sys.argv:
        from PIL import Image
        sj = os.path.join(d, "set.json"); st = json.load(open(sj))
        st["states"] = {s: dict({n: {"level": lv, "kelvin": k} for n, (lv, k) in passes(r).items()}, **({"camera": {"kelvin": r["camera"][1]}} if "camera" in r else {})) for s, r in STATES.items()}
        st["states_note"] = "picture = sum of bg_<pass>.exr x level x tint(kelvin); tint = colour of that kelvin for a 6500 K camera, luminance 1 (blender/light_states.py); the lamp's plate is at %d K, its tint is tint(kelvin) / tint(%d); 'camera' in a state is the webcam's white balance: multiply the sum by 1 / tint(camera kelvin), 6500 K when left out" % (LAMP_BAKED, LAMP_BAKED)
        for f in st.get("fixtures", []):
            if f["name"] in DAY: f["level"], f["kelvin"] = DAY[f["name"]]
        json.dump(st, open(sj, "w"))
        Image.fromarray(srgb8(room(d, DAY))).save(os.path.join(d, "beauty.png")); print("states written to", sj, "and beauty.png (state day)")

if __name__ == "__main__": main()
