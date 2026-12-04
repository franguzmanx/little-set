"""proof10_hdri.py — proof 10: the SAME room as room4.py, lit the standard way: one overcast HDRI as the world, nothing else.
Usage: PCT=50 blender -b -P blender/proof10_hdri.py -- <out-dir> [samples]
It runs blender/room4.py up to its "# ---------- render" line (room, objects, materials, camera, its lights), so the design is room4.py's,
untouched. Then every hand-placed light is switched off and the world becomes vendor/hdri/<HDRI>.hdr (Poly Haven, CC0; see blender/ASSETS.md).
The sky reaches the room only through the window opening in the right wall and its sheer curtain: the room is a closed box otherwise.
A light PORTAL sits in that opening. A portal adds no light: it only tells Cycles where the sky gets in, so 64 samples are enough.
Passes written (what the app needs; set.json is written on the Mac):
  bg/fg/person_ambient   the HDRI alone (the overcast state)
  bg/fg/person_lamp      the table lamp alone, world black (off in the overcast state)
  bg/fg/person_window, _key   black: the app requires these four names
Env: HDRI (file name in vendor/hdri, default tiergarten_2k.hdr), HDRI_S (world strength, 1), HDRI_ROT (degrees about z, 0), PORTAL=0 (no portal),
     DIFF_B (diffuse bounces, 6), ONLY=ambient,lamp,black (subset), BEAUTY_ONLY=1 (only bg_ambient, a quick look).
"""
import bpy, os, sys, math
from mathutils import Vector

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = open(os.path.join(HERE, "room4.py")).read()
CUT = SRC.index("# ---------- render")
G = {"__name__": "__main__", "__file__": os.path.join(HERE, "room4.py")}
exec(compile(SRC[:CUT], os.path.join(HERE, "room4.py"), "exec"), G)
scene, OUT, SAMPLES = G["scene"], G["OUT"], G["SAMPLES"]
RW, WY0, WY1 = G["RW"], G["WY0"], G["WY1"]

# ---------- every hand-placed light off (the lamp has its own pass)
for name in ("L_window", "window_spill", "window_spill2", "L_key", "L_amb", "L_winl", "L_warm", "L_sun"):
    G[name].hide_render = True
for o in G["SUN_LEFT"] + G["LEFT_TREE"]: o.hide_render = True
def lamp(on): G["_lamp"](on, on, on, on); G["L_lamp"].hide_render = False      # off: the bulb is still there, it just does not glow
lamp(False)

# ---------- the world: one HDRI, the same for what it lights and what the camera sees through the window
world = scene.world; WN, WL = world.node_tree.nodes, world.node_tree.links
for n in list(WN):
    if n.type != "OUTPUT_WORLD": WN.remove(n)
wout = next(n for n in WN if n.type == "OUTPUT_WORLD")
bgn = WN.new("ShaderNodeBackground"); env = WN.new("ShaderNodeTexEnvironment")
HDRI = os.environ.get("HDRI", "tiergarten_2k.hdr")
env.image = bpy.data.images.load(os.path.join(HERE, "..", "vendor", "hdri", HDRI))
co = WN.new("ShaderNodeTexCoord"); mp = WN.new("ShaderNodeMapping"); mp.inputs["Rotation"].default_value = (0, 0, math.radians(float(os.environ.get("HDRI_ROT", "0"))))
WL.new(co.outputs["Generated"], mp.inputs["Vector"]); WL.new(mp.outputs["Vector"], env.inputs["Vector"])
WL.new(env.outputs["Color"], bgn.inputs["Color"]); WL.new(bgn.outputs["Background"], wout.inputs["Surface"])
HDRI_S = float(os.environ.get("HDRI_S", "1.0"))
def sky(on): bgn.inputs["Strength"].default_value = HDRI_S if on else 0.0
print("HDRI", HDRI, "strength", HDRI_S)

# ---------- portal in the window opening (outside face of the right wall, facing into the room). Adds no light.
if os.environ.get("PORTAL", "1") != "0":
    pd = bpy.data.lights.new("window_portal", "AREA"); pd.shape = "RECTANGLE"; pd.size, pd.size_y = (WY1 - WY0), (2.3 - 0.9)
    po = bpy.data.objects.new("window_portal", pd); scene.collection.objects.link(po)
    c = Vector((RW + 0.21, (WY0 + WY1) / 2, 1.6)); po.location = c
    po.rotation_mode = "QUATERNION"; po.rotation_quaternion = (Vector((-1, 0, 0))).to_track_quat("-Z", "Y")
    try: pd.cycles.is_portal = True
    except Exception: pd.is_portal = True
    print("portal", [round(v, 3) for v in c], round(pd.size, 3), round(pd.size_y, 3))

# ---------- render settings (as room4.py, plus more diffuse bounces: the sky reaches most of the room only by bouncing)
scene.view_settings.view_transform = "Standard"; scene.view_settings.look = "None"; scene.view_settings.use_white_balance = False
scene.render.engine = "CYCLES"
try:
    prefs = bpy.context.preferences.addons["cycles"].preferences
    for kind in ("OPTIX", "CUDA", "METAL"):
        try: prefs.compute_device_type = kind
        except TypeError: continue
        prefs.get_devices(); gpus = [d for d in prefs.devices if d.type == kind]
        if gpus:
            for d in prefs.devices: d.use = d.type == kind
            scene.cycles.device = "GPU"; print("render device:", kind, [d.name for d in gpus]); break
    else: print("render device: CPU")
except Exception as e: print("GPU not set:", e)
scene.cycles.samples = SAMPLES; scene.cycles.use_denoising = True; scene.cycles.max_bounces = 12
scene.cycles.diffuse_bounces = int(os.environ.get("DIFF_B", "6")); scene.cycles.transmission_bounces = 12; scene.cycles.transparent_max_bounces = 16
scene.cycles.sample_clamp_indirect = 8.0
scene.render.use_persistent_data = True
try:
    scene.cycles.denoiser = "OPENIMAGEDENOISE"; scene.cycles.denoising_input_passes = "RGB_ALBEDO_NORMAL"; scene.cycles.denoising_prefilter = "ACCURATE"
except Exception as e: print("denoiser not set:", e)
OVX, OVY = G["OVX"], G["OVY"]
scene.render.resolution_x, scene.render.resolution_y, scene.render.resolution_percentage = round(1280 * OVX), round(720 * OVY), int(os.environ.get("PCT", "50"))

BG, FG, DUMMY = G["BG"], G["FG"], G["DUMMY"]
def show(bg, fg, dummy):
    for o in BG: o.visible_camera = bg
    for o in FG: o.visible_camera = fg
    for o in DUMMY: o.visible_camera = dummy
def render(path):
    s = scene.render.image_settings; s.file_format = "OPEN_EXR"; s.color_mode = "RGBA"; s.color_depth = "16"
    scene.render.filepath = path; bpy.ops.render.render(write_still=True); print("WROTE", path, flush=True)
def three(name):
    show(True, False, False); scene.render.film_transparent = False; render(os.path.join(OUT, f"bg_{name}.exr"))
    if os.environ.get("BEAUTY_ONLY") == "1": return
    show(False, True, False); scene.render.film_transparent = True; render(os.path.join(OUT, f"fg_{name}.exr"))
    show(False, False, True); scene.render.film_transparent = True; render(os.path.join(OUT, f"person_{name}.exr"))

if os.environ.get("DRY") == "1":                                # build the scene only, render nothing (a check on the Mac)
    print("DRY lights on:", [o.name for o in scene.objects if o.type == "LIGHT" and not o.hide_render]); sys.exit(0)
ONLY = [x for x in os.environ.get("ONLY", "ambient,lamp,black").split(",") if x]
if "ambient" in ONLY: sky(True); lamp(False); three("ambient")
if "lamp" in ONLY and os.environ.get("BEAUTY_ONLY") != "1": sky(False); lamp(True); three("lamp")
if "black" in ONLY and os.environ.get("BEAUTY_ONLY") != "1":
    sky(False); lamp(False); scene.cycles.samples = 1; scene.cycles.use_denoising = False
    for n in ("window", "key"): three(n)
if "plant" in ONLY and os.environ.get("BEAUTY_ONLY") != "1":       # where the plant is in the picture (room4.py's plant.exr), for a set whose plant changed
    sky(True); lamp(False); show(False, False, False); scene.render.film_transparent = True; scene.cycles.samples = 16; scene.cycles.use_denoising = True
    for o in G["PLANT"]: o.visible_camera = True
    render(os.path.join(OUT, "plant.exr"))
print("PROOF10-END", flush=True)
