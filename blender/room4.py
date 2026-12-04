"""room4.py — the Scandinavian set: warm white wall, pale floor, a light-oak sideboard with a lit lamp, books, a leaning print, a vase, a small tree, a sheer curtain.
Usage: blender -b -P blender/room4.py -- <out-dir> [samples] [--beauty] [--bank]
--bank: also a bank of extra lights (a twin of the window on the left, a ceiling light, soft panels round the head, the laptop screen), each rendered
alone like the four lights and listed under "lights" in set.json. The app keeps them off until it is told a gain for them. NOT YET RENDERED ONCE.
Same output and same laptop-webcam camera as room2.py. Needs: python3 blender/fetch_assets.py
Scanned things (Poly Haven, CC0): tree, books and the lamp's ceramic base. See blender/ASSETS.md.
Looks to check before a full render (env): PCT=50 (size in percent), CAM_TILT=0 OVX=1 OVY=1 (the webcam picture with the lid upright), NAME=beauty-x.
Camera (env): CAM_Z (height, 1.04: one set for laptops on a desk and for stands or monitors), HEAD_Z (CAM_Z + 0.16 = 1.20), WF (camera to back wall). Light (env): WINDOW_W SPILL_W SKY SKY_CAM KEY_W AMBIENT_W SUN_K,
LAMP_E SHADE_E LAMP_SPILL LAMP_WALL, WINL_W WARM_W SUNL_W OUTSIDE, colours BULB_C SHADE_C LAMP_C KEY_C AMB_C, view white balance WB_K WB_TINT. Do not pass --beauty for a proof: it shifts the frame.
Passes (one fixture each, white in the plate except the lamp): window, outside, window_left, key, ambient, room_warm, lamp, sun_left, sun0..3, plant, and the bank.
Palette (env, for proofs): WALL_C FLOOR_T OAK_T PRINT_LOW PRINT_MID PRINT_TOP LAMPBASE_C SHADE_TINT. Light of proof 9 (env): WARM_P WARM_T WARM_SIZE (room_warm),
SUNL_D SUNL_T SUNL_BACK SUNL_PANE SUNL_SPREAD SUNL_TREE (hard sun from the left), SPILL_P SPILL_T (the window's spill). Plate width: OVX (1.55 since proof 9). ONLY=parts: the parts of window and lamp alone. BG_ONLY=1: room plates only.
"""
import bpy, bmesh, sys, math, os, random
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sun_colour
import numpy as np
from mathutils import Vector

argv = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
OUT = os.path.abspath(argv[0] if argv else "out/blender2"); SAMPLES = int(argv[1]) if len(argv) > 1 and argv[1].isdigit() else 256
ASSETS = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "vendor", "polyhaven"))
os.makedirs(OUT, exist_ok=True)
def _rgb(name, default): return tuple(float(v) for v in os.environ.get(name, default).split(","))      # three numbers from the environment

bpy.ops.wm.read_factory_settings(use_empty=True)
scene = bpy.context.scene
BG, FG, DUMMY = [], [], []

# ---------- materials
def mat(name, color, rough=0.6, metal=0.0, emit=None, strength=0.0):
    m = bpy.data.materials.new(name)
    try: m.use_nodes = True
    except Exception: pass
    b = m.node_tree.nodes.get("Principled BSDF")
    b.inputs["Base Color"].default_value = (*color, 1); b.inputs["Roughness"].default_value = rough; b.inputs["Metallic"].default_value = metal
    if emit: b.inputs["Emission Color"].default_value = (*emit, 1); b.inputs["Emission Strength"].default_value = strength
    return m

def scanned(name, folder, scale, tint=(1, 1, 1), bump=1.0, rough_mul=1.0, paint=0.0, vary=False, rot=(0, 0, 0), pale=None):
    """A scanned material, projected from three sides in metres, so no object needs UVs."""
    m = mat(name, (1, 1, 1)); t = m.node_tree; N, L = t.nodes, t.links; b = N.get("Principled BSDF")
    co = N.new("ShaderNodeTexCoord"); mp = N.new("ShaderNodeMapping"); mp.inputs["Scale"].default_value = (scale,) * 3; mp.inputs["Rotation"].default_value = rot
    L.new(co.outputs["Object"], mp.inputs["Vector"])
    if vary:                                                    # each object takes a different piece of the scan
        oi = N.new("ShaderNodeObjectInfo"); mul = N.new("ShaderNodeMath"); mul.operation = "MULTIPLY"; mul.inputs[1].default_value = 37.0
        L.new(oi.outputs["Random"], mul.inputs[0]); L.new(mul.outputs["Value"], mp.inputs["Location"])
    def img(kind, data):
        n = N.new("ShaderNodeTexImage"); n.image = bpy.data.images.load(os.path.join(ASSETS, "textures", folder, kind + ".jpg"))
        n.projection = "BOX"; n.projection_blend = 0.15
        if data: n.image.colorspace_settings.name = "Non-Color"
        L.new(mp.outputs["Vector"], n.inputs["Vector"]); return n
    d = img("diff", False); mix = N.new("ShaderNodeMix"); mix.data_type = "RGBA"; mix.blend_type = "MIX" if paint else "MULTIPLY"; mix.inputs["Factor"].default_value = paint or 1
    L.new(d.outputs["Color"], mix.inputs["A"]); mix.inputs["B"].default_value = (*tint, 1); L.new(mix.outputs["Result"], b.inputs["Base Color"])
    if pale:                                                    # (share, tone): that share of the colour becomes the scan's own light-and-dark times tone. The grain stays, the colour gets paler
        bw = N.new("ShaderNodeRGBToBW"); L.new(mix.outputs["Result"], bw.inputs["Color"])
        tn = N.new("ShaderNodeMix"); tn.data_type = "RGBA"; tn.blend_type = "MULTIPLY"; tn.inputs["Factor"].default_value = 1.0
        L.new(bw.outputs["Val"], tn.inputs["A"]); tn.inputs["B"].default_value = (*pale[1], 1)
        pm = N.new("ShaderNodeMix"); pm.data_type = "RGBA"; pm.inputs["Factor"].default_value = pale[0]
        L.new(mix.outputs["Result"], pm.inputs["A"]); L.new(tn.outputs["Result"], pm.inputs["B"]); L.new(pm.outputs["Result"], b.inputs["Base Color"])
    arm = img("arm", True); sep = N.new("ShaderNodeSeparateColor"); L.new(arm.outputs["Color"], sep.inputs["Color"])
    rm = N.new("ShaderNodeMath"); rm.operation = "MULTIPLY"; rm.inputs[1].default_value = rough_mul; rm.use_clamp = True
    L.new(sep.outputs["Green"], rm.inputs[0]); L.new(rm.outputs["Value"], b.inputs["Roughness"])
    nm = N.new("ShaderNodeNormalMap"); nm.inputs["Strength"].default_value = bump
    L.new(img("nor", True).outputs["Color"], nm.inputs["Color"]); L.new(nm.outputs["Normal"], b.inputs["Normal"])
    return m

def worn(m, rough=0.15, tone=0.0, bump=0.0, scale=3.0):
    """Nothing real is even: patches that are a little glossier or duller (hands, cleaning, age), slightly lighter or darker, and not quite flat."""
    t = m.node_tree; N, L = t.nodes, t.links; b = N.get("Principled BSDF")
    co = N.new("ShaderNodeTexCoord"); nz = N.new("ShaderNodeTexNoise"); nz.inputs["Scale"].default_value = scale; nz.inputs["Detail"].default_value = 6.0
    L.new(co.outputs["Object"], nz.inputs["Vector"]); f = nz.outputs[0]
    def around(inp, amount):                                    # value + (noise - 0.5) * amount, keeping whatever fed it before
        ma = N.new("ShaderNodeMath"); ma.operation = "MULTIPLY_ADD"; ma.inputs[1].default_value = amount; ma.inputs[2].default_value = -amount / 2
        ad = N.new("ShaderNodeMath"); ad.operation = "ADD"; ad.use_clamp = True
        L.new(f, ma.inputs[0]); L.new(ma.outputs[0], ad.inputs[0])
        if inp.is_linked: L.new(inp.links[0].from_socket, ad.inputs[1])
        else: ad.inputs[1].default_value = inp.default_value
        L.new(ad.outputs[0], inp)
    around(b.inputs["Roughness"], rough)
    if tone:
        hs = N.new("ShaderNodeHueSaturation"); ma = N.new("ShaderNodeMath"); ma.operation = "MULTIPLY_ADD"; ma.inputs[1].default_value = tone; ma.inputs[2].default_value = 1 - tone / 2
        L.new(f, ma.inputs[0]); L.new(ma.outputs[0], hs.inputs["Value"]); bc = b.inputs["Base Color"]
        if bc.is_linked: L.new(bc.links[0].from_socket, hs.inputs["Color"])
        else: hs.inputs["Color"].default_value = bc.default_value
        L.new(hs.outputs["Color"], bc)
    if bump:
        bp = N.new("ShaderNodeBump"); bp.inputs["Strength"].default_value = bump; bp.inputs["Distance"].default_value = 0.002; L.new(f, bp.inputs["Height"])
        nr = b.inputs["Normal"]
        if nr.is_linked: L.new(nr.links[0].from_socket, bp.inputs["Normal"])
        L.new(bp.outputs["Normal"], nr)
    return m

wall = scanned("wall", "painted_plaster_wall", 0.45, tint=(0.74, 0.66, 0.56), bump=0.8, paint=0.72)
slat_m = scanned("slat", "oak_veneer_01", 0.7, rough_mul=0.9, vary=True)
felt = mat("felt", (0.02, 0.02, 0.02), 0.95)   # paint: the scan keeps only its stains
floor_m = scanned("floor", "herringbone_parquet", 0.55, rough_mul=0.8)
desk_m = scanned("desk", "wood_table_001", 0.45, rough_mul=1.8)
linen = scanned("linen", "rough_linen", 2.0, tint=(0.74, 0.70, 0.62), paint=0.8)
trim = mat("trim", (0.80, 0.80, 0.78), 0.45)
mug_m = mat("mug", (0.012, 0.012, 0.014), 0.12)
pot_m = mat("pot", (0.62, 0.60, 0.56), 0.75)
soil = mat("soil", (0.035, 0.025, 0.018), 0.95)
grey = mat("mannequin", (0.5, 0.5, 0.5), 0.6)
cord = mat("cord", (0.02, 0.02, 0.02), 0.5)
oak = scanned("oak", "oak_veneer_01", 1.6, tint=(0.95, 0.88, 0.80), rough_mul=0.8)          # the frame: real grain instead of a flat brown
paper = mat("paper", (0.86, 0.85, 0.82), 0.85)
brass = mat("brass", (0.80, 0.58, 0.25), 0.3, 1.0)
lamp_base = mat("lamp_base", (0.70, 0.67, 0.62), 0.25)
shade = mat("shade", (0.92, 0.88, 0.80), 0.8, emit=(1.0, 0.70, 0.42), strength=0.0)
worn(wall, rough=0.22, tone=0.07, bump=0.25, scale=1.3)        # hand-rolled paint: uneven sheen, and the wall is not a perfect plane
worn(trim, rough=0.18, scale=6.0); worn(pot_m, rough=0.2, tone=0.10, bump=0.4, scale=14.0); worn(paper, rough=0.1, tone=0.03, scale=4.0)
worn(lamp_base, rough=0.2, scale=9.0); worn(oak, rough=0.15, scale=5.0); worn(floor_m, rough=0.2, scale=1.5); worn(felt, rough=0.08, tone=0.3, scale=20.0)
# linen lets some light through
_n = linen.node_tree; _b = _n.nodes.get("Principled BSDF"); _b.inputs["Sheen Weight"].default_value = 0.4
try: _b.inputs["Subsurface Weight"].default_value = 0.0; _b.inputs["Transmission Weight"].default_value = 0.0
except Exception: pass

# ---------- shapes
def finish(o, m, group, bevel=0.0, smooth=False):
    o.data.materials.append(m)
    if bevel > 0:
        mod = o.modifiers.new("bevel", "BEVEL"); mod.width = bevel; mod.segments = 3
    if smooth:
        for p in o.data.polygons: p.use_smooth = True
    group.append(o); return o

def box(name, c, size, m, group, bevel=0.0):
    bpy.ops.mesh.primitive_cube_add(size=1, location=c); o = bpy.context.object; o.name = name
    o.scale = size; bpy.ops.object.transform_apply(scale=True)
    return finish(o, m, group, bevel)

def cyl(name, c, r, h, m, group, r2=None, verts=64):
    bpy.ops.mesh.primitive_cone_add(vertices=verts, radius1=r, radius2=r if r2 is None else r2, depth=h, location=c)
    o = bpy.context.object; o.name = name
    return finish(o, m, group, 0.004, smooth=True)

def ball(name, c, scale, m, group):
    bpy.ops.mesh.primitive_uv_sphere_add(segments=48, ring_count=24, radius=1, location=c); o = bpy.context.object; o.name = name
    o.scale = scale; bpy.ops.object.transform_apply(scale=True)
    return finish(o, m, group, smooth=True)

def low_point(meshes, frac=0.012):
    """Where a plant meets the ground: the middle of its lowest vertices (the foot of the trunk), not the middle of its crown."""
    pts = []
    for o in meshes:
        n = len(o.data.vertices); a = np.empty(n * 3, dtype=np.float32); o.data.vertices.foreach_get("co", a)
        a = a.reshape(n, 3); m = np.array(o.matrix_world, dtype=np.float32); pts.append(a @ m[:3, :3].T + m[:3, 3])
    a = np.concatenate(pts); z0, z1 = a[:, 2].min(), a[:, 2].max(); low = a[a[:, 2] < z0 + frac * (z1 - z0)]
    return float(low[:, 0].mean()), float(low[:, 1].mean())

def asset(mid, loc, group, rot=0.0, scale=1.0, keep=None, tilt=(0, 0), foot=False):
    """Import a scanned model and stand it at loc (centre of its footprint, on its base). keep = name filter. foot = stand it on its lowest point."""
    before = set(bpy.data.objects)
    bpy.ops.import_scene.gltf(filepath=os.path.join(ASSETS, "models", mid, mid + ".gltf"))
    new = [o for o in bpy.data.objects if o not in before]
    meshes = [o for o in new if o.type == "MESH" and (keep is None or keep(o.name))]
    for o in meshes:
        w = o.matrix_world.copy(); o.parent = None; o.matrix_world = w
    for o in new:
        if o not in meshes: bpy.data.objects.remove(o, do_unlink=True)
    pts = [o.matrix_world @ Vector(c) for o in meshes for c in o.bound_box]
    lo = Vector([min(p[i] for p in pts) for i in range(3)]); hi = Vector([max(p[i] for p in pts) for i in range(3)])
    root = bpy.data.objects.new(mid + "_root", None); scene.collection.objects.link(root)
    root.location = ((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, lo.z)
    if foot: root.location.x, root.location.y = low_point(meshes)
    bpy.context.view_layer.update()
    for o in meshes:
        w = o.matrix_world.copy(); o.parent = root; o.matrix_parent_inverse = root.matrix_world.inverted(); o.matrix_world = w
        group.append(o)
    root.location = loc; root.rotation_euler = (tilt[0], tilt[1], math.radians(rot)); root.scale = (scale,) * 3
    return meshes

# ---------- materials of this room
# Iteration 8, palette back to the approved photo (web/public/photos/ba-after-2.webp). Only base colours changed; grain, bump and shapes are as before.
# Wall: neutral warm white. It was (0.58, 0.50, 0.46): R/G 1.22 under white light, which read pink. Oak and floor: the scan's grain with a paler
# colour (pale=). The oak was R/G 1.8 to 1.9 and R/B 5 to 6 under white light (orange); the target is about 1.5 and 2.2.
wall = scanned("wall4", "painted_plaster_wall", 0.8, tint=_rgb("WALL_C", "0.570,0.582,0.585"), bump=0.9, paint=0.80)
worn(wall, rough=0.2, tone=0.05, bump=0.2, scale=1.3)
floor_m = scanned("floor4", "coated_pine_02", 0.68, tint=(0.57, 0.53, 0.43), rough_mul=0.82, paint=0.40, pale=(0.7, _rgb("FLOOR_T", "1.363,1.255,1.180")))   # pale planks
worn(floor_m, rough=0.2, scale=1.5)
_oak = (0.6, _rgb("OAK_T", "1.080,0.849,0.785"))
oak_h = scanned("oak_h", "oak_veneer_01", 1.35, tint=(0.94, 0.60, 0.09), rough_mul=0.85, paint=0.16, vary=True, rot=(0, math.pi / 2, 0), pale=_oak)   # pale oak, grain along the length
oak_v = scanned("oak_v", "oak_veneer_01", 1.4, tint=(0.94, 0.60, 0.09), rough_mul=0.85, paint=0.16, vary=True, pale=_oak)
worn(oak_h, rough=0.12, scale=4.0); worn(oak_v, rough=0.12, scale=4.0)
worn(oak_h, rough=0.10, scale=24.0)                             # hands: small duller and glossier patches on the top and the doors
dark = mat("inside", (0.03, 0.025, 0.02), 0.9)
ceramic = mat("ceramic", (0.74, 0.70, 0.62), 0.55); worn(ceramic, rough=0.25, tone=0.10, bump=0.5, scale=22.0)     # unglazed, slightly speckled
vase_m = mat("vase", (0.86, 0.75, 0.57), 0.35); worn(vase_m, rough=0.2, tone=0.04, scale=9.0)
# Proof 9 (colour only): the lamp's foot has its own paint, the pale stone of the approved photo (R/G 1.09, R/B 1.11 there). It shared the bud vase's
# (0.86, 0.75, 0.57), which read orange under the lamp (R/B 1.66). The bud vase keeps its colour.
lampbase_m = mat("lamp_foot", _rgb("LAMPBASE_C", "0.66,0.72,0.78"), 0.35); worn(lampbase_m, rough=0.2, tone=0.04, scale=9.0)
# lamp shade: woven linen that lets about half the light through, with the weave showing when it is lit from inside
# Proof 9 (colour only): the cloth is cream linen, painted over the scan (paint=0.85, as the sheer). Before, the scan's own colour, a grey-blue
# linen, was multiplied by (0.90, 0.55, 0.20): with the lamp off the shade read olive (sRGB 100 92 70). The weave still comes from the scan's bump.
shade = scanned("shade", "rough_linen", 1.4, tint=_rgb("SHADE_TINT", "0.82,0.72,0.48"), paint=float(os.environ.get("SHADE_PAINT", "0.85")), bump=1.25)
_t = shade.node_tree; _b = _t.nodes.get("Principled BSDF"); _o = next(n for n in _t.nodes if n.type == "OUTPUT_MATERIAL")
_tl = _t.nodes.new("ShaderNodeBsdfTranslucent"); _t.links.new(_b.inputs["Base Color"].links[0].from_socket, _tl.inputs["Color"]); _t.links.new(_b.inputs["Normal"].links[0].from_socket, _tl.inputs["Normal"])
_mx = _t.nodes.new("ShaderNodeMixShader"); _mx.inputs[0].default_value = float(os.environ.get("SHADE_T", "0.36"))
_t.links.new(_b.outputs[0], _mx.inputs[1]); _t.links.new(_tl.outputs[0], _mx.inputs[2]); _t.links.new(_mx.outputs[0], _o.inputs["Surface"])
# The linen diffuser glows most around the bulb's equator.
coords = _t.nodes.new("ShaderNodeTexCoord")
axis = _t.nodes.new("ShaderNodeSeparateXYZ")
_t.links.new(coords.outputs["Generated"], axis.inputs[0])
falloff = _t.nodes.new("ShaderNodeValToRGB")
falloff.color_ramp.elements[0].color = (0.07,)*3 + (1,)
falloff.color_ramp.elements[1].color = (0.07,)*3 + (1,)
falloff.color_ramp.elements.new(0.50).color = (1,1,1,1)
_t.links.new(axis.outputs["Z"], falloff.inputs["Fac"])
strength = _t.nodes.new("ShaderNodeMath")
strength.operation = "MULTIPLY"
strength.inputs[1].default_value = 4.2
_t.links.new(falloff.outputs[0], strength.inputs[0])
_t.links.new(strength.outputs[0], _b.inputs["Emission Strength"])
# iteration 7: the cloth glows in the bulb's colour. Before it was (1.0, 0.245, 0.13), a pink-red that tinted the whole lamp plate.
_b.inputs["Emission Color"].default_value = (*[float(v) for v in os.environ.get("SHADE_C", "0.876,0.632,0.563").split(",")], 1)
# Crossing threads modulate transmitted brightness.
weave = _t.nodes.new("ShaderNodeTexNoise")
weave.inputs["Scale"].default_value = 76
weave.inputs["Detail"].default_value = 1.5
_t.links.new(coords.outputs["UV"], weave.inputs["Vector"])
threads = _t.nodes.new("ShaderNodeMath")
threads.operation = "MULTIPLY"
_t.links.new(weave.outputs["Fac"], threads.inputs[0])
_t.links.new(strength.outputs[0], threads.inputs[1])
_t.links.new(threads.outputs[0], _b.inputs["Emission Strength"])
shade_hem = mat("shade_hem", (0.80, 0.76, 0.68), 0.8)
bulb_m = mat("bulb", (0.9, 0.9, 0.88), 0.4, emit=(1.0, 0.72, 0.42), strength=0.0)
soil4 = mat("soil4", (0.045, 0.032, 0.022), 0.95); worn(soil4, rough=0.05, tone=0.5, bump=1.0, scale=60.0)
leaf_m = mat("twig_leaf", (0.20, 0.27, 0.21), 0.6); twig_m = mat("twig", (0.16, 0.13, 0.09), 0.7)
cover = [mat("cover_a", (0.13, 0.22, 0.17), 0.65), mat("cover_b", (0.70, 0.63, 0.50), 0.6), mat("cover_c", (0.52, 0.22, 0.12), 0.7), mat("cover_d", (0.17, 0.25, 0.34), 0.6)]
pages_m = mat("pages", (0.84, 0.80, 0.71), 0.9)                 # the cut edge of a paper block: fine lines along it
_t = pages_m.node_tree; _w = _t.nodes.new("ShaderNodeTexWave"); _w.wave_type = "BANDS"; _w.bands_direction = "Z"; _w.inputs["Scale"].default_value = 150.0; _w.inputs["Distortion"].default_value = 0.8
_co = _t.nodes.new("ShaderNodeTexCoord"); _t.links.new(_co.outputs["Object"], _w.inputs["Vector"]); _bp = _t.nodes.new("ShaderNodeBump"); _bp.inputs["Strength"].default_value = 0.6; _bp.inputs["Distance"].default_value = 0.0008
_t.links.new(_w.outputs[0], _bp.inputs["Height"]); _t.links.new(_bp.outputs["Normal"], _t.nodes.get("Principled BSDF").inputs["Normal"])
plate = mat("plate", (0.84, 0.84, 0.81), 0.35); worn(plate, rough=0.15, scale=30.0)
cable_m = mat("cable", (0.70, 0.68, 0.63), 0.5)
dry = mat("dry_leaf", (0.27, 0.22, 0.09), 0.7)
scuff = mat("scuff", (0.16, 0.14, 0.12), 0.8)                   # a faint rub mark where furniture touched the wall
_t = scuff.node_tree; _co = _t.nodes.new("ShaderNodeTexCoord"); _mp = _t.nodes.new("ShaderNodeMapping"); _mp.inputs["Scale"].default_value = (2, 2, 2); _mp.inputs["Location"].default_value = (-1, -1, 0)
_g = _t.nodes.new("ShaderNodeTexGradient"); _g.gradient_type = "SPHERICAL"; _nz = _t.nodes.new("ShaderNodeTexNoise"); _nz.inputs["Scale"].default_value = 9.0; _nz.inputs["Detail"].default_value = 8.0
_m = _t.nodes.new("ShaderNodeMath"); _m.operation = "MULTIPLY"; _m2 = _t.nodes.new("ShaderNodeMath"); _m2.operation = "MULTIPLY"; _m2.inputs[1].default_value = 0.22; _m2.use_clamp = True
_t.links.new(_co.outputs["UV"], _mp.inputs["Vector"]); _t.links.new(_mp.outputs["Vector"], _g.inputs["Vector"]); _t.links.new(_co.outputs["Object"], _nz.inputs["Vector"])
_t.links.new(_g.outputs[0], _m.inputs[0]); _t.links.new(_nz.outputs[0], _m.inputs[1]); _t.links.new(_m.outputs[0], _m2.inputs[0]); _t.links.new(_m2.outputs[0], _t.nodes.get("Principled BSDF").inputs["Alpha"])
for _c in cover: worn(_c, rough=0.15, tone=0.05, scale=12.0)
_sh = float(os.environ.get("SHEER", "0.90"))                   # how white the sheer is. Iteration 6: 0.37, a grey band at the edge of the wide plate. Now it is in the picture: white linen with daylight through it, as in the reference photo
sheer = scanned("sheer", "rough_linen", 6.0, tint=(_sh, _sh * 0.97, _sh * 0.93), paint=0.85)
_t = sheer.node_tree; _b = _t.nodes.get("Principled BSDF"); _o = next(n for n in _t.nodes if n.type == "OUTPUT_MATERIAL")
_tl = _t.nodes.new("ShaderNodeBsdfTranslucent"); _tl.inputs["Color"].default_value = (_sh, _sh * 0.98, _sh * 0.92, 1); _tp = _t.nodes.new("ShaderNodeBsdfTransparent")
_m1 = _t.nodes.new("ShaderNodeMixShader"); _m1.inputs[0].default_value = float(os.environ.get("SHEER_T", "0.7")); _m2 = _t.nodes.new("ShaderNodeMixShader"); _m2.inputs[0].default_value = float(os.environ.get("SHEER_OPEN", "0.22"))
_t.links.new(_b.outputs[0], _m1.inputs[1]); _t.links.new(_tl.outputs[0], _m1.inputs[2]); _t.links.new(_m1.outputs[0], _m2.inputs[1]); _t.links.new(_tp.outputs[0], _m2.inputs[2]); _t.links.new(_m2.outputs[0], _o.inputs["Surface"])

def turn(o, rot):
    """Rotate a box about its own centre (box() leaves the origin at the world origin)."""
    bpy.context.view_layer.objects.active = o; o.select_set(True); bpy.ops.object.origin_set(type="ORIGIN_GEOMETRY"); o.rotation_euler = rot; return o

def lathe(name, profile, loc, m, group, seg=72, k=1.0):
    """Turn a profile [(radius, height), ...] around the vertical axis: jars, vases, pots."""
    bm = bmesh.new(); rings = []
    for r, z in ((r * k, z * k) for r, z in profile):
        rings.append([bm.verts.new((r * math.cos(2 * math.pi * i / seg), r * math.sin(2 * math.pi * i / seg), z)) for i in range(seg)])
    for a_, b_ in zip(rings, rings[1:]):
        for i in range(seg): bm.faces.new((a_[i], a_[(i + 1) % seg], b_[(i + 1) % seg], b_[i]))
    bm.faces.new(list(reversed(rings[0])))
    me = bpy.data.meshes.new(name); bm.to_mesh(me); bm.free()
    o = bpy.data.objects.new(name, me); scene.collection.objects.link(o); o.location = loc
    sub = o.modifiers.new("subdiv", "SUBSURF"); sub.levels = 1; sub.render_levels = 2
    return finish(o, m, group, smooth=True)

# ---------- room. The camera is a laptop webcam: on the lid, CAM_Z high (1.04 m since iteration 7; 0.96 m before), tilted up, 0.85 m from the face.
# It looks up 14 degrees and sees 17 degrees above and below that, so at the back wall its picture starts 0.75 m above the floor:
# the floor and the legs of the furniture are only in the picture when the lid stands more upright. The wall is 3.98 m away so that the
# sideboard is whole in the wider render and the ceiling (3.45 m) stays a thin strip at the top.
# The person hides the middle: at the wall their shoulders cover about 0.95 m each side up to 1.3 m. So the things stand left and right.
# The window is in the right wall; the daylight comes from the right.
# Iteration 7: the room is the approved one of iteration 6. Only the camera and the person stand further from the back wall: 4.50 m instead of
# 3.30 (WF is the distance from the camera to the back wall; the room grew by that much towards the camera, nothing on the back wall moved).
# 4.50 comes from the approved reference photo (web/public/photos/ba-after-2.webp) measured against the person, who is the same size in both
# pictures when they have the same height: there the sideboard is 1.035 picture heights wide and the lamp shade 0.19. That is 58 % of the
# width of the 16:9 webcam picture. (An earlier proof matched 73 % of the WIDTH of the 3:2 photo, at 3.75 m: next to the person it read 24 % too big.)
WF = float(os.environ.get("WF", "4.50"))
# Iteration 7: the right wall with its window and curtain came in from x = 2.00 to 1.65. At 2.00 it was outside the webcam's picture: the only
# light source in view was the lamp, and the room read as night. At 1.65 the sheer curtain is the right edge of the picture, as in the reference photo.
RW = float(os.environ.get("RW", "1.65"))
CEIL = 3.45
WY0, WY1 = WF - 2.10, WF - 0.17            # the window, along the right wall (it stays where it was from the back wall)
_xm, _xs = (RW - 3.2) / 2, RW + 3.2      # middle and width of the room, left wall at x = -3.2
_ym, _ys = (WF + 0.9 - 2.1) / 2, WF + 3.0      # middle and length of the room, from 2.1 m behind the camera
box("floor", (_xm, _ym, -0.05), (_xs + 0.4, _ys, 0.1), floor_m, BG)
box("ceiling", (_xm, _ym, CEIL + 0.05), (_xs + 0.4, _ys, 0.1), trim, BG)
box("wall_left", (-3.25, _ym, CEIL / 2), (0.1, _ys, CEIL), wall, BG)
box("wall_behind_cam", (_xm, -2.05, CEIL / 2), (_xs + 0.4, 0.1, CEIL), wall, BG)
box("back", (_xm, WF + 0.15, CEIL / 2), (_xs + 0.4, 0.3, CEIL), wall, BG)
box("right_a", (RW + 0.1, (WY0 - 2.1) / 2, CEIL / 2), (0.2, WY0 + 2.1, CEIL), wall, BG)
box("right_b", (RW + 0.1, (WY1 + WF + 0.3) / 2, CEIL / 2), (0.2, WF + 0.3 - WY1, CEIL), wall, BG)
box("right_sill", (RW + 0.1, (WY0 + WY1) / 2, 0.45), (0.2, WY1 - WY0, 0.9), wall, BG)
box("right_top", (RW + 0.1, (WY0 + WY1) / 2, (2.3 + CEIL) / 2), (0.2, WY1 - WY0, CEIL - 2.3), wall, BG)
for y in (WY0 + 0.02, (WY0 + WY1) / 2, WY1 - 0.02): box("win_v", (RW + 0.12, y, 1.6), (0.05, 0.05, 1.4), trim, BG, 0.004)
for z in (0.92, 1.6, 2.28): box("win_h", (RW + 0.12, (WY0 + WY1) / 2, z), (0.05, WY1 - WY0, 0.05), trim, BG, 0.004)
box("win_board", (RW - 0.02, (WY0 + WY1) / 2, 0.89), (0.10, WY1 - WY0 + 0.06, 0.03), trim, BG, 0.004)
box("baseboard", (_xm, WF - 0.007, 0.045), (_xs, 0.014, 0.09), trim, BG, 0.003)
box("baseboard_r", (RW - 0.007, (WF - 2.0) / 2, 0.045), (0.014, WF + 2.0, 0.09), trim, BG, 0.003)

# light-oak sideboard, built from panels like the real thing: an overhanging top, a body set in under it, dark inside, three doors with
# shadow gaps, four tapered legs that splay out. No scanned sideboard fits: Poly Haven's modern_wooden_cabinet is dark walnut with slats.
SX, SW, SD, ST, LEG, PT = 0.0, 2.62, 0.42, float(os.environ.get("ST", "0.82")), 0.15, 0.022
SY = WF - 0.025 - SD / 2; YF = SY - SD / 2
BW, BDP = SW - 0.006, SD - 0.006; BY = SY + 0.003; BF = BY - BDP / 2          # the body: 18 mm in from each end, 22 mm back from the front edge
box("sb_top", (SX, SY, ST - PT / 2), (SW, SD, PT), oak_h, BG, 0.004)
box("sb_bottom", (SX, BY, LEG + PT / 2), (BW, BDP, PT), oak_h, BG, 0.002)
for sx in (-1, 1): box("sb_side", (SX + sx * (BW / 2 - PT / 2), BY, (ST + LEG) / 2), (PT, BDP, ST - LEG - 2 * PT), oak_v, BG, 0.002)
box("sb_inside", (SX, BY + 0.02, (ST + LEG) / 2), (BW - 2 * PT, BDP - 0.05, ST - LEG - 2 * PT), dark, BG)
_ow, _oh, _gap = BW - 2 * PT, ST - LEG - 2 * PT, 0.004
_dw = (_ow - 4 * _gap) / 3
for i in range(3):
    box("sb_door", (SX - _ow / 2 + _gap + _dw / 2 + i * (_dw + _gap) + (0.0008 if i == 1 else 0), BF + 0.0095 + (0.0012 if i == 2 else 0), (ST + LEG) / 2 - (0.0008 if i == 0 else 0)), (_dw, 0.019, _oh - 2 * _gap), oak_h, BG, 0.002)   # no door hangs perfectly
for sx in (-1, 1):
    for sy in (-1, 1):
        bpy.ops.mesh.primitive_cone_add(vertices=32, radius1=0.017, radius2=0.030, depth=LEG + 0.006, location=(SX + sx * (BW / 2 - 0.15), BY + sy * (BDP / 2 - 0.06 + 0.006), LEG / 2), rotation=(sy * math.radians(1.5), -sx * math.radians(2), 0))
        finish(bpy.context.object, oak_v, BG, smooth=True)

def on(mid, x, y, z, group=None, **kw):
    """A scanned thing standing on a surface at height z. Prints where its base ended up, to check that nothing floats or sinks."""
    ms = asset(mid, (x, y, z), BG if group is None else group, **kw); bpy.context.view_layer.update()
    lo = min((o.matrix_world @ Vector(c)).z for o in ms for c in o.bound_box); hi = max((o.matrix_world @ Vector(c)).z for o in ms for c in o.bound_box)
    print("CONTACT %-28s base %.4f on %.4f  gap %+.4f  top %.3f" % (mid, lo, z, lo - z, hi)); return ms

# table lamp at the left end: a scanned stoneware jar as the foot, a brass fitting, a bulb, and a linen shade that lets light through.
# This is the "lamp" light. The shade casts a shadow, so the wall gets the two soft cones a real lamp makes, not a bare-bulb blob.
LX, LY = SX - SW / 2 + 0.30, SY - 0.02
JAR_K = 1.12
for base_mesh in on("ceramic_vase_02", LX, LY, ST, scale=JAR_K, rot=40):
    for slot in base_mesh.material_slots:
        slot.material = lampbase_m
JZ = ST + 0.31 * JAR_K                                              # the jar's rim
cyl("lamp_cap", (LX, LY, JZ - 0.004), 0.052 * JAR_K, 0.012, brass, BG)
cyl("lamp_neck", (LX, LY, JZ + 0.045), 0.009, 0.09, brass, BG)
cyl("lamp_socket", (LX, LY, JZ + 0.10), 0.017, 0.045, brass, BG)
SHB, SHT, SHH = 0.255, 0.182, 0.30                                 # shade: bottom radius, top radius, height
SZ = JZ + 0.04 + SHH / 2                                            # it hangs down over the neck, like a real one
bm = bmesh.new(); _seg = 128
_r0 = [bm.verts.new((SHB * math.cos(2 * math.pi * i / _seg), SHB * math.sin(2 * math.pi * i / _seg), -SHH / 2)) for i in range(_seg)]
_r1 = [bm.verts.new((SHT * math.cos(2 * math.pi * i / _seg), SHT * math.sin(2 * math.pi * i / _seg), SHH / 2)) for i in range(_seg)]
_uv = bm.loops.layers.uv.new("uv")
for i in range(_seg):
    f = bm.faces.new((_r0[i], _r0[(i + 1) % _seg], _r1[(i + 1) % _seg], _r1[i]))
    for lp, (u, v) in zip(f.loops, ((i / _seg, 0), ((i + 1) / _seg, 0), ((i + 1) / _seg, 1), (i / _seg, 1))): lp[_uv].uv = (u, v)
me = bpy.data.meshes.new("lamp_shade"); bm.to_mesh(me); bm.free()
lamp_shade = bpy.data.objects.new("lamp_shade", me); scene.collection.objects.link(lamp_shade); lamp_shade.location = (LX, LY, SZ)
finish(lamp_shade, shade, BG, smooth=True)
for _z, _r in ((SZ - SHH / 2, SHB), (SZ + SHH / 2, SHT)):           # the wire rings that hold the cloth, and the rolled hem over them
    bpy.ops.mesh.primitive_torus_add(major_radius=_r, minor_radius=0.0028, major_segments=96, minor_segments=8, location=(LX, LY, _z)); finish(bpy.context.object, shade_hem, BG, smooth=True)
for _i in range(3):                                                 # the spider: three thin arms from the socket to the top ring
    _an = 2 * math.pi * _i / 3 + 0.4; _p0 = Vector((LX, LY, JZ + 0.12)); _p1 = Vector((LX + SHT * math.cos(_an), LY + SHT * math.sin(_an), SZ + SHH / 2)); _d = _p1 - _p0
    bpy.ops.mesh.primitive_cylinder_add(vertices=8, radius=0.0015, depth=_d.length, location=(_p0 + _p1) / 2); _o = bpy.context.object
    _o.rotation_mode = "QUATERNION"; _o.rotation_quaternion = _d.to_track_quat("Z", "Y"); finish(_o, brass, BG, smooth=True)
LZ = SZ                                                     # the bulb, inside the shade
bpy.ops.mesh.primitive_uv_sphere_add(segments=32, ring_count=16, radius=0.03, location=(LX, LY, LZ)); lamp_bulb = bpy.context.object; lamp_bulb.scale = (1, 1, 1.25)
finish(lamp_bulb, bulb_m, BG, smooth=True)

# three real books lying flat (Poly Haven decorative_book_set_01), the largest at the bottom, none squared up
def book_stack(x, y, z, picks, turns):
    path = os.path.join(ASSETS, "blend", "decorative_book_set_01", "decorative_book_set_01.blend")
    with bpy.data.libraries.load(path, link=False) as (src, dst): dst.objects = [n for n in src.objects]
    objs = {o.name: o for o in dst.objects if o is not None and o.type == "MESH"}
    print("BOOKS", sorted((n, [round(v, 3) for v in o.dimensions]) for n, o in objs.items())[:80])
    names = sorted(objs)
    for o in dst.objects:
        if o is not None and o.name not in [names[i % len(names)] if isinstance(i, int) else i for i in picks]: bpy.data.objects.remove(o, do_unlink=True)
    for pick, rz in zip(picks, turns):
        o = objs[names[pick % len(names)] if isinstance(pick, int) else pick]; scene.collection.objects.link(o); o.parent = None
        o.location = (0, 0, 0); o.rotation_mode = "XYZ"; o.rotation_euler = (0, 0, 0); bpy.context.view_layer.update()
        d = o.dimensions; thin = min(range(3), key=lambda i: d[i])       # the axis through the covers
        o.rotation_euler = (0, math.radians(90), 0) if thin == 0 else (math.radians(90), 0, 0) if thin == 1 else (0, 0, 0)
        bpy.context.view_layer.update()
        e = bpy.data.objects.new("book_root", None); scene.collection.objects.link(e)
        pts = [o.matrix_world @ Vector(c) for c in o.bound_box]; lo = Vector([min(p[i] for p in pts) for i in range(3)]); hi = Vector([max(p[i] for p in pts) for i in range(3)])
        e.location = ((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, lo.z); bpy.context.view_layer.update()
        w = o.matrix_world.copy(); o.parent = e; o.matrix_parent_inverse = e.matrix_world.inverted(); o.matrix_world = w
        e.scale = (1.25,) * 3; e.location = (x, y, z); e.rotation_euler = (0, 0, math.radians(rz)); bpy.context.view_layer.update(); BG.append(o)
        print("CONTACT book %-22s base %.4f on %.4f  size %s" % (o.name, min((o.matrix_world @ Vector(c)).z for c in o.bound_box), z, [round(v, 3) for v in (hi - lo)]))
        z += (hi.z - lo.z) * 1.25
    return z
BKX = SX - 0.48
book_stack(BKX, SY - 0.03, ST, [x if not x.isdigit() else int(x) for x in os.environ.get("BOOKS", "catalogue_hardcover_01_cover03,book_hardcover_01_cover51,book_hardcover_01_cover87").split(",")], (83.0, 7.0, -9.0))

book_stack(SX - 0.12, SY + 0.025, ST, ["book_hardcover_01_cover08"], (75,))

# Recessed print and glazing inside an oak frame, all leaning as one assembly.
PX = SX + 0.66
root = bpy.data.objects.new("leaning print", None)
scene.collection.objects.link(root)
root.scale = (1.18,) * 3
root.location = (PX, WF - 0.149, ST + 0.002)
root.rotation_euler = (math.radians(-7), 0, math.radians(0.8))
fw, fh, rail = 0.66, 0.94, 0.019
def framed(name, center, size, material, radius):
    obj = box(name, center, size, material, BG, radius)
    obj.parent = root
    return obj
for x in (-1, 1):
    framed("frame stile", (x*(fw-rail)/2,0,fh/2), (rail,0.035,fh), oak_v, 0.001)
for z in (rail/2,fh-rail/2):
    framed("frame rail", (0,0,z), (fw-2*rail,0.035,rail), oak_h, 0.001)
matboard = mat("cotton mat", (0.77,0.72,0.63),0.94)
framed("matboard",(0,0.007,fh/2),(fw-2*rail,0.003,fh-2*rail),matboard,0.0003)
def sheet(name, width, height, y, material):
    mesh=bpy.data.meshes.new(name)
    mesh.from_pydata([(x*width/2,y,fh/2+z*height/2) for x,z in
                      [(-1,-1),(1,-1),(1,1),(-1,1)]],[],[(0,1,2,3)])
    uv=mesh.uv_layers.new()
    for loop,coord in zip(uv.data,[(0,0),(1,0),(1,1),(0,1)]): loop.uv=coord
    obj=bpy.data.objects.new(name,mesh)
    scene.collection.objects.link(obj)
    obj.parent=root
    finish(obj,material,BG)
paint=mat("pigment on paper",(0.7,0.6,0.5),0.92)
# Cut-paper landscape in three earth tones.
nodes, links = paint.node_tree.nodes, paint.node_tree.links
uv = nodes.new("ShaderNodeTexCoord")
noise = nodes.new("ShaderNodeTexNoise")
noise.inputs["Scale"].default_value = 2.3
links.new(uv.outputs["UV"], noise.inputs["Vector"])
ramp = nodes.new("ShaderNodeValToRGB")
ramp.color_ramp.interpolation = "CONSTANT"
# Iteration 8: the three colours of the approved photo (grey-green, sand, pale stone). Before: (0.20,0.19,0.13), (0.39,0.29,0.19), (0.69,0.57,0.39), darker and browner.
for index, (threshold, color) in enumerate([(0, (*_rgb("PRINT_LOW", "0.141,0.162,0.155"), 1)), (0.42, (*_rgb("PRINT_MID", "0.281,0.251,0.227"), 1)), (0.57, (*_rgb("PRINT_TOP", "0.392,0.388,0.358"), 1))]):
    stop = ramp.color_ramp.elements[index] if index < 2 else ramp.color_ramp.elements.new(threshold)
    stop.position, stop.color = threshold, color
vertical = nodes.new("ShaderNodeSeparateXYZ")
links.new(uv.outputs["UV"], vertical.inputs[0])
bands = nodes.new("ShaderNodeMath")
bands.operation = "MULTIPLY_ADD"
links.new(noise.outputs["Fac"], bands.inputs[0])
bands.inputs[1].default_value = 0.35
links.new(vertical.outputs["Y"], bands.inputs[2])
links.new(bands.outputs[0], ramp.inputs["Fac"])
links.new(ramp.outputs["Color"], nodes.get("Principled BSDF").inputs["Base Color"])
sheet("print",0.57,0.84,0.004,paint)
glass=mat("glazing",(1,1,1),0.075)
glass.node_tree.nodes.get("Principled BSDF").inputs["Transmission Weight"].default_value=1
glass.node_tree.nodes.get("Principled BSDF").inputs["IOR"].default_value=1.14
sheet("picture glass",fw-2*rail,fh-2*rail,-0.009,glass)
# Iteration 8 (light, not design): the pane lets the light through to the print. Cycles treats glass as a shadow caster for direct light, so the
# print got about 27 % of the light the wall next to it got and read dark and brown whatever its colours. A real pane passes about 92 %.
if os.environ.get("GLASS_SHADOW", "0") == "0": bpy.data.objects["picture glass"].visible_shadow = False

VX, VY = SX + SW / 2 - 0.19, SY - 0.075
lathe("round bud vase", [(0.060,0),(0.087,0.01),(0.116,0.093),
      (0.105,0.155),(0.042,0.198),(0.039,0.217),(0.034,0.218),
      (0.033,0.204)], (VX,VY,ST), vase_m, BG)

# what a lived-in room has: the lamp's cable over the back edge and down to a socket, a switch on the wall
def cable(name, pts, r, m):
    cu = bpy.data.curves.new(name, "CURVE"); cu.dimensions = "3D"; cu.bevel_depth = r; cu.bevel_resolution = 3
    sp = cu.splines.new("BEZIER"); sp.bezier_points.add(len(pts) - 1)
    for bp, p in zip(sp.bezier_points, pts): bp.co = p; bp.handle_left_type = bp.handle_right_type = "AUTO"
    o = bpy.data.objects.new(name, cu); scene.collection.objects.link(o); o.data.materials.append(m); BG.append(o); return o
# Opposite pairs of juvenile eucalyptus leaves on arching stems.
sage = mat("eucalyptus leaf", (0.156,0.23,0.146), 0.64)
stem = mat("eucalyptus stem", (0.205,0.19,0.11), 0.76)
for dx, dy, height in [(-0.18,0.02,0.30),(0.11,0.03,0.36),(0.19,-0.015,0.23)]:
    def position(t):
        return Vector((VX + dx*t**1.45, VY+dy*t, ST+0.185+height*t))
    cable("eucalyptus stem", [position(t/4) for t in range(5)], 0.002, stem)
    for level in range(1,7):
        t = level/7
        for side in (-1,1):
            angle = level*1.86 + (math.pi if side < 0 else 0)
            radius = 0.032 - 0.012*t
            leaf = ball("silver dollar leaf", position(t) + Vector((math.cos(angle)*radius, math.sin(angle)*radius, 0.009)), (radius, radius*0.73, 0.0014), sage, BG)
            turn(leaf, (0.65*side, -0.38, angle))
SOX, SOZ = SX - SW / 2 - 0.17, 0.35
# The cord exits the base, crosses the exposed left edge and drops to the outlet.
edge = SX - SW/2
cable("lamp_cable", [(LX-0.04, LY, ST+0.004), (LX-0.16, LY-0.026, ST+0.004),
                     (edge+0.015, LY-0.01, ST+0.004), (edge-0.009, LY, ST-0.017),
                     (edge-0.028, LY+0.045, ST-0.24), (edge-0.084, WF-0.083, SOZ-0.058),
                     (SOX+0.022, WF-0.042, SOZ-0.075), (SOX, WF-0.04, SOZ-0.016)], 0.0032, cable_m)
box("socket", (SOX, WF - 0.004, SOZ), (0.082, 0.008, 0.082), plate, BG, 0.002); box("plug", (SOX, WF - 0.024, SOZ), (0.036, 0.034, 0.036), plate, BG, 0.004)
box("switch", (1.28, WF - 0.004, 1.12), (0.082, 0.008, 0.082), plate, BG, 0.002)
turn(box("switch_rocker", (1.28, WF - 0.0095, 1.12), (0.040, 0.005, 0.056), plate, BG, 0.0015), (math.radians(4), 0, 0))

# Two facing pages meet at the spine, resting on the console.
for side in (-1, 1):
    page = box("open notebook", (0.12 + side*0.071, SY - 0.065, ST + 0.009),
               (0.142, 0.185, 0.009), paper, BG, 0.002)
    turn(page, (0, side * math.radians(4), 0))
jx, jy = 0.42, SY - 0.12
jar = lathe("pressed glass candle", [(0.05,0),(0.058,0.004),(0.06,0.132),(0.056,0.135),(0.053,0.13),(0.052,0.009)], (jx,jy,ST),glass,BG,seg=144)
for vert in jar.data.vertices:
    angle = math.atan2(vert.co.y,vert.co.x)
    scale = 1 + 0.032 * math.cos(angle * 36)
    vert.co.x *= scale
    vert.co.y *= scale
cyl("wax", (jx,jy,ST+0.05),0.051,0.09,mat("wax",(0.84,0.76,0.60),0.62),BG)
cyl("wick", (jx,jy,ST+0.10),0.0017,0.012,cable_m,BG)

# sheer linen curtain, drawn back to the far end of the window: it hangs straight from a ceiling track along the right wall, down to the
# floor, gathered in pleats that are tight at the top and open a little lower down. From the camera it is the band at the right edge.
CX, CY0, CY1, CZT = RW - 0.11, WF - float(os.environ.get("CURT_LEN", "2.30")), WF - 0.03, CEIL - 0.022     # iteration 6: 1.34 m, drawn back; now it hangs in front of the whole window, as in the reference photo
bm = bmesh.new(); _ny, _nf = 220, 11; _rows = []; random.seed(11)
_wd = [1 + 0.35 * math.sin(k * 2.1 + 0.7) for k in range(_nf)]; _tot = sum(_wd)       # pleats of uneven width
_ph = []
for i in range(_ny + 1):
    t = i / _ny * _tot; k = 0
    while k < _nf - 1 and t > _wd[k]: t -= _wd[k]; k += 1
    _ph.append(2 * math.pi * (k + t / _wd[k]))
_zs = [CZT, CZT - 0.06, CZT - 0.30, 2.2, 1.6, 1.0, 0.45, 0.006]
for zi, z in enumerate(_zs):
    dep = (0.012, 0.020, 0.030, 0.036, 0.040, 0.043, 0.046, 0.048)[zi]               # pinched at the heading, fuller towards the hem
    _rows.append([bm.verts.new((CX + dep * math.sin(_ph[i] + 0.23 * zi * math.sin(i * 0.041)) * (1 + 0.25 * math.sin(i * 0.031 + zi * 0.4)) + 0.004 * math.sin(i * 0.011 + zi * 0.9),
                                CY0 + (CY1 - CY0) * i / _ny, z + (0.012 + 0.014 * math.sin(i * 0.08) if zi == len(_zs) - 1 else 0))) for i in range(_ny + 1)])
for ra, rb in zip(_rows, _rows[1:]):
    for i in range(_ny): bm.faces.new((ra[i], ra[i + 1], rb[i + 1], rb[i]))
me = bpy.data.meshes.new("curtain"); bm.to_mesh(me); bm.free()
cur = bpy.data.objects.new("curtain", me); scene.collection.objects.link(cur)
_s = cur.modifiers.new("subdiv", "SUBSURF"); _s.levels = 1; _s.render_levels = 2
finish(cur, sheer, BG, smooth=True)
box("rail", (CX, (WY0 - 0.25 + CY1) / 2, CEIL - 0.011), (0.022, CY1 - WY0 + 0.25, 0.022), trim, BG, 0.002)

# the small tree at the left (Poly Haven tree_small_02), planted in a glazed ceramic pot: the foot of its trunk stands in the middle of the
# pot, just under the soil. (Before, the model was centred by its crown, and the trunk came down outside the pot.)
PLX, PLY = float(os.environ.get("PLX", "-1.48")), WF - 0.48
POT_K = float(os.environ.get("POT_K", "1.50")); POT_H = 0.222 * POT_K; SOIL_Z = POT_H - 0.035
cream = mat("ivory ceramic", (0.74, 0.67, 0.51), 0.22)
lathe("saucer", [(0.12,0), (0.18,0.003), (0.19,0.026), (0.184,0.03), (0.17,0.014)], (PLX, PLY, 0), cream, BG)
lathe("glazed planter", [(0.12,0), (0.127,0.006), (0.177,POT_H-0.025), (0.178,POT_H), (0.168,POT_H), (0.157,POT_H-0.05)], (PLX, PLY, 0.014), cream, BG)
PLANT_ID = "tree_small_02"
PLANT = asset(PLANT_ID, (PLX, PLY, SOIL_Z - 0.03), BG, rot=float(os.environ.get("PLANT_ROT", "200")), foot=True)
bpy.context.view_layer.update()
_top = max((o.matrix_world @ Vector(c)).z for o in PLANT for c in o.bound_box)
PLANT[0].parent.scale = (float(os.environ.get("PLANT_H", "1.50")) / (_top - (SOIL_Z - 0.03)),) * 3
bpy.context.view_layer.update(); _fx, _fy = low_point(PLANT)
print("CONTACT tree foot at (%.3f, %.3f), pot centre (%.3f, %.3f), off by %.3f m; foot z %.3f, soil z %.3f" % (_fx, _fy, PLX, PLY, math.hypot(_fx - PLX, _fy - PLY), min((o.matrix_world @ Vector(c)).z for o in PLANT for c in o.bound_box), SOIL_Z))
bpy.ops.mesh.primitive_circle_add(vertices=48, radius=float(os.environ.get("SOIL_R", "0.108")) * POT_K, fill_type="NGON", location=(PLX, PLY, SOIL_Z)); finish(bpy.context.object, soil4, BG)

# ---------- the desk the laptop stands on. It is below the frame; it only bounces light
# Iteration 7: the picture is taller and looks lower (OVY=2.6 CAM_TILT=6), so the desk's far edge would be in it. The camera never sees it.
box("desk", (0.0, 0.25, 0.72), (1.6, 0.8, 0.03), desk_m, [], 0.004).visible_camera = False
# Something in front of the person, only when asked for (FGPLANT=potted_plant_04): a small plant on the desk whose leaves reach into the corner
# of the picture, out of focus, with the person's arm behind them. Off by default: Francisco did not like it (2026-11-19).
if os.environ.get("FGPLANT"):
    FGX, FGY, FGH = float(os.environ.get("FGX", "0.28")), float(os.environ.get("FGY", "0.60")), float(os.environ.get("FGH", "0.36"))
    _fp = asset(os.environ["FGPLANT"], (FGX, FGY, 0.735), FG, rot=40)
    bpy.context.view_layer.update()
    _top = max((o.matrix_world @ Vector(c)).z for o in _fp for c in o.bound_box)
    _fp[0].parent.scale = (FGH / (_top - 0.735),) * 3

# ---------- the person stand-in (shadow caster, light receiver)
# CAM_Z: how high the webcam is. 0.96 = a laptop on a desk; 1.12 = a laptop on a stand, or a webcam on a monitor. HEAD_Z: the middle of the head,
# by default 16 cm above the camera (1.20 over 1.04; it was 1.17 over 0.96 until iteration 6). Only the camera and the stand-in move with these; the room does not.
# 1.04 is the one height the set is rendered for; the app turns the set a little for lower and higher webcams.
CAM_Z = float(os.environ.get("CAM_Z", "1.04")); HEAD_Z = float(os.environ.get("HEAD_Z", "%.3f" % (CAM_Z + 0.16)))
HEAD = Vector((0, float(os.environ.get("HEAD_Y", "0.85")), HEAD_Z))
ball("head", HEAD, (0.078, 0.095, 0.115), grey, DUMMY)
cyl("neck", (0, HEAD.y + 0.01, HEAD_Z - 0.14), 0.055, 0.12, grey, DUMMY)
ball("torso", (0, HEAD.y + 0.04, HEAD_Z - 0.41), (0.24, 0.13, 0.30), grey, DUMMY)

# ---------- camera = the webcam (58 degrees wide), focused on the person
cam_d = bpy.data.cameras.new("cam"); cam = bpy.data.objects.new("cam", cam_d); scene.collection.objects.link(cam); scene.camera = cam
# Rendered wider than the webcam (OVX, OVY times the picture) so the app can turn this camera to the real one:
# a camera that only rotates sees the same picture, re-projected. TILT is the angle the centre of the render looks up.
# Proof 9: 1.55 wide (was 1.25). The app pans up to 156 px, rolls +-2 degrees and shakes +-12 px; at 1.25 a pan of 156 px left nothing at the
# ends of the pitch range. At 1.55 (1984 x 1872) 64 px of 1280 stay free on each side after that pan at every pitch from -10 to +20, roll +-2.
OVX, OVY, TILT = float(os.environ.get("OVX", "1.55")), float(os.environ.get("OVY", "2.6")), float(os.environ.get("CAM_TILT", "6"))
# Iteration 7: 2.6 high and centred 6 degrees up (before: 1.9 and 14), so the app can show camera angles from about -13 to +25 degrees and the
# floor is in the picture. The top edge is where it was (45 degrees up); the bottom edge went from 17 to 33 degrees down.
cam_d.shift_y = -0.13 if "--beauty" in argv else 0.0
cam_d.sensor_fit = "HORIZONTAL"      # iteration 7: the plate is taller than wide now; on "AUTO" Blender would give the 58 degrees x OVX to the height
cam_d.sensor_width = 36; cam_d.lens = 18 / (math.tan(math.radians(29)) * OVX)
cam.location = (0, 0, CAM_Z); cam.rotation_euler = (math.radians(90 + TILT), 0, 0)
cam_d.dof.use_dof = True; cam_d.dof.focus_distance = 0.85; cam_d.dof.aperture_fstop = float(os.environ.get("FSTOP", "22"))     # a webcam keeps the room nearly sharp; with the wall 3.98 m away f/11 still blurred it

# ---------- lights, each one rendered alone
def area(name, loc, target, size, color, watts):
    d = bpy.data.lights.new(name, "AREA"); d.shape = "RECTANGLE"; d.size, d.size_y = size; d.color = color; d.energy = watts
    o = bpy.data.objects.new(name, d); scene.collection.objects.link(o); o.location = loc
    o.rotation_mode = "QUATERNION"; o.rotation_quaternion = (Vector(target) - Vector(loc)).to_track_quat("-Z", "Y"); return o
# Iteration 7: every light of the "window" pass and every sun is WHITE (1, 1, 1). The app tints the daylight itself, from the colour temperature it
# measures in the real room; a colour baked here would be tinted twice. Before: window (0.85, 0.92, 1.0), its spill (1, 0.90, 0.72), the sky in the
# colours of its photograph, the suns from (1, 0.95, 0.88) to (1, 0.72, 0.45) at 18:30.
WIN_C = _rgb("WIN_C", "1,1,1")
L_window = area("window", (RW + 0.6, (WY0 + WY1) / 2, 1.7), (0, 0.85, 1.17), (WY1 - WY0, 1.4), WIN_C, float(os.environ.get("WINDOW_W", "0.38")))       # the sky through the side window (aimed at where the head was in iteration 6, whatever CAM_Z is)
sd = bpy.data.lights.new("sun", "SUN"); sd.energy = float(os.environ.get("SUN", "2.4")); sd.color = (1.0, 0.92, 0.81); sd.angle = math.radians(float(os.environ.get("SUN_ANGLE", "0.53")))   # iteration 6: 8 degrees, which blurred the window bars and any leaf shadow away     # softer and less orange: it has to sit with the daylight on the face
L_sun = bpy.data.objects.new("sun", sd); scene.collection.objects.link(L_sun)
L_sun.rotation_mode = "QUATERNION"; L_sun.rotation_quaternion = Vector((-0.80, 0.50, -0.33)).to_track_quat("-Z", "Y")   # low sun raking across the back wall
# Window light grazing the tree and console projects their shadows onto the back wall.
# Iteration 8: aimed at the middle of the back wall (SPILL_T: x, z), not at the tree (x -1.48, z 0.90): the reference photo is brightest right of the print.
_spt = _rgb("SPILL_T", "0.6,1.25,0")
_spp = _rgb("SPILL_P", "%.3f,%.3f,1.5" % (RW - 0.16, WF - 2.72))
window_spill = area("window spill", _spp, (_spt[0], WF, _spt[1]), (0.60, 0.74), WIN_C, float(os.environ.get("SPILL_W", "58.5")))
window_spill.data.spread = math.radians(float(os.environ.get("SPILL_SPREAD", "180")))
window_spill.visible_glossy = False
window_spill.visible_transmission = False
# Proof 9: a second, narrow part of the same spill, from the top of the window, onto the wall between the print and the curtain (the reference
# photo is brightest there; the low spill alone left that wall 17 % too dark). Same pass ("window"), same part ("window.spill").
_sp2 = _rgb("SPILL2_T", "0.9,1.7,0")
window_spill2 = area("window spill high", _rgb("SPILL2_P", "%.3f,%.3f,2.6" % (RW - 0.16, WF - 2.72)), (_sp2[0], WF, _sp2[1]), (0.60, 0.74), WIN_C, float(os.environ.get("SPILL2_W", "7.3")))
window_spill2.data.spread = math.radians(90); window_spill2.visible_glossy = False; window_spill2.visible_transmission = False
L_window.data.specular_factor = 0.25                               # keeps the desk from mirroring the window as a white slab
# Iteration 7: 48 W fell far harder on the person than on the room (stand-in 0.298 against 0.143 from the window); the app exposes for the face,
# so the room came out at half brightness. KEY_W sets it. Same direction as before, 1.2 m from the head instead of 2.0 (the right wall is nearer).
L_key = area("key", (0.9, 0.16, HEAD_Z + 0.35), HEAD, (1.2, 1.2), _rgb("KEY_C", "1,1,1"), float(os.environ.get("KEY_W", "5")))        # same side as the window: daylight filling the room
L_amb = area("ambient", (-0.4, 0.9 + (WF - 3.3) / 2, CEIL - 0.1), (-0.4, 1.1 + (WF - 3.3) / 2, 0), (4.0, 4.6 + WF - 3.3), _rgb("AMB_C", "1,1,1"), float(os.environ.get("AMBIENT_W", "11.5")))                 # the room's own soft light
# Iteration 8: key and ambient are white too (they were (1, 0.86, 0.69) and (1, 0.97, 0.93)). Every pass but the lamp is white in the plate; the app
# gives each pass its colour (set.json "fixtures" and "states"). Two fixtures the camera never sees, each its own pass:
# window_left: soft daylight from camera-left. A long panel just inside the left wall (that wall has no opening). No patches: it is 3.6 m wide.
# room_warm: the room's own warm light, from in front of the person and to the right, high up (a ceiling fitting behind the laptop). About 3000 K in the mix.
L_winl = area("window_left", (-3.14, 2.1, 1.7), (0.0, 2.8, 1.4), (3.6, 1.5), (1, 1, 1), float(os.environ.get("WINL_W", "36")))
# Proof 9: room_warm comes from the left, between the person and the back wall, high up (it was in front of the person, to the right: (1.15, -1.2, 2.5)
# aimed at (-0.4, 3.0, 1.0)). From the front it turned the person tan in daylight and reached the wall evenly. From here it warms the wall between the
# lamp and the print, as in the approved photo, gives the person only a rim, and at night it meets the sheer on the right wall head on.
_wsz = float(os.environ.get("WARM_SIZE", "1.6"))
L_warm = area("room_warm", _rgb("WARM_P", "-2.3,2.4,2.9"), _rgb("WARM_T", "-0.35,%.3f,1.3" % WF), (_wsz, _wsz), (1, 1, 1), float(os.environ.get("WARM_W", "16")))
L_warm.data.spread = math.radians(float(os.environ.get("WARM_SPREAD", "60")))
# sun_left: hard sun from camera-left, as through a window in the left wall that is never in the picture. Proof 9: that window is now a plausible
# one: the size and height of the window on the right (1.0 m wide, sill 0.9 m, top 2.3 m, 2 x 2 panes, 5 cm bars), in the left wall 1.0 to 2.0 m
# from the back wall, with the sun 9 degrees up. The light rakes the back wall: the upper panes land between 1.2 and 1.9 m over the tree and the
# lamp, the lower ones on the sideboard's top and front. A tree outside that window (never seen, shadow only, and only in this pass) breaks the panes
# up like the tree outside the right-hand window does. Before: four panes 0.34 x 0.44 m coming down at 20 degrees from 2.6 m up, bare.
_sld = Vector(_rgb("SUNL_D", "0.822,0.548,-0.156")).normalized(); _slt = Vector(_rgb("SUNL_T", "-0.90,%.3f,1.16" % WF)); _slo = _slt - _sld * float(os.environ.get("SUNL_BACK", "2.4"))
_slu = Vector((_sld.y, -_sld.x, 0)).normalized(); _slv = _slu.cross(_sld); SUN_LEFT = []; _pw, _ph = [float(v) for v in os.environ.get("SUNL_PANE", "0.39,0.63").split(",")]
for _a in (-1, 1):
    for _b in (-1, 1):
        _p = _slo + _slu * (_a * (_pw / 2 + 0.025)) + _slv * (_b * (_ph / 2 + 0.025)); _o = area("sun_left", _p, _p + _sld, (_pw, _ph), (1, 1, 1), float(os.environ.get("SUNL_W", "1.4")))
        _o.data.spread = math.radians(float(os.environ.get("SUNL_SPREAD", "2.0"))); SUN_LEFT.append(_o)
SUNL_TREE_AT = _rgb("SUNL_TREE", "0.45,0.0,2.3")                 # the shadow tree: metres along the beam from the panes, metres sideways, its height
for _o in [L_winl, L_warm] + SUN_LEFT: _o.visible_camera = False; _o.visible_glossy = False; _o.visible_transmission = False
# Soft light escaping the open rims.
# The lamp is a real warm bulb (2700 K). Iteration 6 had 1850 K and spill lights of almost pure red (1, 0.035, 0.0001): summed in the app they
# read as a red LED, not a lamp. The spill lights carry the bulb's own colour now, and less power (LAMP_SPILL scales all three).
# Measured in the iteration 7 proof (mean of bg_lamp, R:G:B): 2700 K with the old pink shade glow 1 : 0.32 : 0.09; shade glow in the bulb's
# colour 1 : 0.40 : 0.11; the same at 3200 K 1 : 0.44 : 0.14 (chosen). The bulb's temperature matters little: the linen and the wall tint it.
# Iteration 8: the lamp's colours are those of 3800 K against a 6500 K camera (they were 3200 K): with daylight in the room the reference photo
# shows the wall above the shade at R/G 1.30, R/B 1.57, and 3200 K gave 1.40 and 1.81. The bulb is stronger, the cloth's own glow weaker, the spill
# on the wall above stronger: the shade is darker than before (luminance 0.46, was 0.64) and the wall above it brighter (0.61, was 0.49).
# Proof 9 (solved against the reference patches with the part plates): bulb 14.8 (was 70), the cloth's own glow 0 (was 1.36; the bulb lights the
# cloth), wall spill 3.39 (was 2.5); spill colour 0.876, 0.60, 0.36 (was 0.876, 0.543, 0.287: the wall above the shade was too orange).
# Window: panel 0.38 W (was 1.9), spill 58.5 W (was 68) from 1.5 m up aimed at (0.6, 1.25) on the back wall, sky 1.98 (was 1.74).
LAMP_K = float(os.environ.get("LAMP_K", "3800")); LAMP_C = _rgb("LAMP_C", "0.876,0.60,0.36"); _sp = float(os.environ.get("LAMP_SPILL", "0.156"))
lamp_wall = area("upper rim spill", (LX, LY, SZ + SHH / 2), (LX, WF, SZ + 0.33), (0.23, 0.16), LAMP_C, 2.2 * _sp * float(os.environ.get("LAMP_WALL", "3.39")))
lamp_top = area("lower rim spill", (LX - 0.11, YF - 0.08, SZ - SHH / 2), (LX - 0.25, YF, ST - 0.02), (0.27, 0.22), LAMP_C, 12 * _sp)
lamp_top.data.spread = math.radians(75)
top_receivers = bpy.data.collections.new("Lower rim light receivers")
top_receivers.objects.link(bpy.data.objects["sb_top"])
# The beam also grazes the plaster immediately behind the left edge of the top.
top_receivers.objects.link(bpy.data.objects["back"])
lamp_top.light_linking.receiver_collection = top_receivers
# A small fraction of the light wraps around the projecting lip.
lamp_edge = area("rim bounce", (LX - 0.12, YF - 0.14, ST + 0.18),
                 (LX - 0.25, YF, ST - 0.025), (0.21, 0.10), LAMP_C, 0.2 * _sp)
lamp_edge.data.spread = math.radians(75)
L_lamp = lamp_bulb
if os.environ.get("BULB_C"):                                        # the bulb's colour as numbers (what the proofs were tuned with)
    bulb_m.node_tree.nodes.get("Principled BSDF").inputs["Emission Color"].default_value = (*_rgb("BULB_C", ""), 1)
else:
    blackbody = bulb_m.node_tree.nodes.new("ShaderNodeBlackbody")
    blackbody.inputs["Temperature"].default_value = LAMP_K
    bulb_m.node_tree.links.new(blackbody.outputs[0], bulb_m.node_tree.nodes.get("Principled BSDF").inputs["Emission Color"])
gb = bulb_m.node_tree.nodes.get("Principled BSDF")                  # the mesh emits through the woven shade

world = bpy.data.worlds.new("world"); scene.world = world
try: world.use_nodes = True
except Exception: pass
WN, WL = world.node_tree.nodes, world.node_tree.links; wbg = WN.get("Background")
env = WN.new("ShaderNodeTexEnvironment"); env.image = bpy.data.images.load(os.path.join(ASSETS, "hdris", "konigsallee.hdr"))
wco = WN.new("ShaderNodeTexCoord"); wmp = WN.new("ShaderNodeMapping"); wmp.inputs["Rotation"].default_value = (0, 0, math.radians(float(os.environ.get("SKY_ROT", "0"))))
WL.new(wco.outputs["Generated"], wmp.inputs["Vector"]); WL.new(wmp.outputs["Vector"], env.inputs["Vector"])
if os.environ.get("SKY_BW", "1") != "0":                             # the sky lights the room without a colour of its own (see the window light)
    _bw = WN.new("ShaderNodeRGBToBW"); WL.new(env.outputs["Color"], _bw.inputs["Color"]); WL.new(_bw.outputs["Val"], wbg.inputs["Color"])
else: WL.new(env.outputs["Color"], wbg.inputs["Color"])
# Iteration 8: the outside is two things. What it LIGHTS (wval, part of the "window" pass) and what the camera SEES of it through the panes and the
# open weave of the sheer (wout, the "outside" pass). So the app can show the window bright by day, deep blue at dusk and near black at night
# while the cloth stays lit from inside. Before, both were one value and the camera saw the sky 1.6x brighter than it lit the room.
wval = WN.new("ShaderNodeValue"); wout = WN.new("ShaderNodeValue"); wout.outputs["Value"].default_value = 0.0; lp = WN.new("ShaderNodeLightPath")
_nc = WN.new("ShaderNodeMath"); _nc.operation = "MULTIPLY_ADD"; _nc.inputs[1].default_value = -1.0; _nc.inputs[2].default_value = 1.0       # 1 - camera ray
_m1 = WN.new("ShaderNodeMath"); _m1.operation = "MULTIPLY"; _m2 = WN.new("ShaderNodeMath"); _m2.operation = "MULTIPLY"; _ad = WN.new("ShaderNodeMath"); _ad.operation = "ADD"
WL.new(lp.outputs["Is Camera Ray"], _nc.inputs[0]); WL.new(_nc.outputs["Value"], _m1.inputs[0]); WL.new(wval.outputs["Value"], _m1.inputs[1])
WL.new(lp.outputs["Is Camera Ray"], _m2.inputs[0]); WL.new(wout.outputs["Value"], _m2.inputs[1])
WL.new(_m1.outputs["Value"], _ad.inputs[0]); WL.new(_m2.outputs["Value"], _ad.inputs[1]); WL.new(_ad.outputs["Value"], wbg.inputs["Strength"])

# The sun is its own light, rendered once per time of day, so the app can follow the real clock by mixing them.
# hour, direction the light travels (it comes in through the right-hand window), colour, strength
# Iteration 7: the curtain hangs in front of the whole window, so every sun falls on it first. At the old strengths (1.5, 1.5, 0.8, 1.0 x 8) the 9:00 and
# 12:30 suns alone burnt 10 to 19 % of the curtain to white. Now 0.8, 0.8, 0.8, 1.0 x SUN_K 4: with the window light the curtain keeps its folds.
SUNS = [(9.0, (-0.75, 0.25, -0.62), (1.0, 1.0, 1.0), 0.8), (12.5, (-0.78, 0.38, -0.50), (1.0, 1.0, 1.0), 0.8),
        (16.0, (-0.80, 0.50, -0.33), (1.0, 1.0, 1.0), 0.8), (18.5, (-0.80, 0.58, -0.16), (1.0, 1.0, 1.0), 1.0)]
# No sun reaches the tree in the room: it stands left of where the light from the right-hand window lands, and its shadow would fall further left,
# out of the picture. The leaf shadows in the patches of sun come from a tree outside the window (OUT_TREE, below).
SUN_K = float(os.environ.get("SUN_K", "12"))        # iteration 6: the sun passes came out far weaker than the window's light (mean 0.005 against 0.15)
SUNS = [(h, d, c, e * SUN_K) for h, d, c, e in SUNS]
# A tree outside the window, between the sun and the open part of the window: the sun reaches the room through its leaves. The camera cannot
# see it. Its shadow is switched with the room tree's (bg_sunN with, bg_sunNn without), so the app sways these leaf shadows too.
OUT_TREE = []
if os.environ.get("OUT_TREE", "1") != "0":
    _oh = float(os.environ.get("OUT_TREE_H", "3.4")); _ox, _oy = RW + float(os.environ.get("OUT_TREE_X", "1.5")), WY0 - float(os.environ.get("OUT_TREE_Y", "0.7"))
    OUT_TREE = asset(PLANT_ID, (_ox, _oy, 0.0), [], rot=75, foot=True); bpy.context.view_layer.update()
    _t = max((o.matrix_world @ Vector(c)).z for o in OUT_TREE for c in o.bound_box); OUT_TREE[0].parent.scale = (_oh / _t,) * 3
    for o in OUT_TREE: o.visible_camera = False
LEFT_TREE = []
if os.environ.get("LEFT_TREE", "1") != "0":
    _c = _slo + _sld * SUNL_TREE_AT[0] + _slu * SUNL_TREE_AT[1]
    LEFT_TREE = asset(PLANT_ID, (_c.x, _c.y, 0.0), [], rot=140, foot=True); bpy.context.view_layer.update()
    _t = max((o.matrix_world @ Vector(c)).z for o in LEFT_TREE for c in o.bound_box); LEFT_TREE[0].parent.scale = (SUNL_TREE_AT[2] / _t,) * 3
    for o in LEFT_TREE: o.visible_camera = False; o.visible_glossy = False; o.visible_transmission = False; o.visible_diffuse = False; o.hide_render = True
def sun(i):
    L_sun.hide_render = i is None
    if i is not None:
        _, d, c, e = SUNS[i]; sd.color = c; sd.energy = e; L_sun.rotation_quaternion = Vector(d).normalized().to_track_quat("-Z", "Y")
# The bank (--bank): more lights, so the app can build the light of the real room out of them. Each is off in every other pass (the beauty and the
# four lights come out as without --bank) and is rendered alone. All are soft panels aimed at the head. None shows in the picture or in a
# reflection: the camera must see what they light, not the panel. Names are the plate names and the names in set.json.
BANK = {}
if "--bank" in argv:
    def bank(name, loc, size, color, watts, target=HEAD):
        o = area(name, loc, target, size, color, watts); o.hide_render = True; o.visible_camera = False; o.visible_glossy = False; o.visible_transmission = False
        BANK[name] = o; return o
    _white = (1.0, 1.0, 1.0); _fill = float(os.environ.get("BANK_W", "40"))
    # (iteration 8: the bank's "window_l" is gone; the fixture "window_left" above took its place)
    # a ceiling lamp over the person, a little in front of them so the face gets it and not only the hair
    bank("ceiling", (HEAD.x, HEAD.y - 0.25, CEIL - 0.12), (0.9, 0.9), (1.0, 0.93, 0.82), 60, target=(HEAD.x, HEAD.y - 0.25, 0))
    # six big soft panels about 1.3 m from the head: left, right, upper left, upper right, front (over the laptop), and behind and above (a rim on hair and shoulders)
    for _n, _d in (("fill_l", (-1.3, -0.15, 0.10)), ("fill_r", (1.3, -0.15, 0.10)), ("fill_ul", (-0.9, -0.30, 0.90)), ("fill_ur", (0.9, -0.30, 0.90)),
                   ("fill_front", (0.0, -1.0, 0.30)), ("fill_rim", (-0.7, 1.1, 0.80))):
        bank(_n, HEAD + Vector(_d), (1.0, 1.0), _white, _fill)
    # the laptop screen: small, cool, from just under the camera
    bank("screen", (0, 0.03, 0.84), (0.30, 0.20), (0.80, 0.88, 1.0), 6)
SKY, OUTSIDE = float(os.environ.get("SKY", "1.98")), float(os.environ.get("OUTSIDE", "1.79"))
def _window(a, s, k):                                         # the panel in the window, its spill on the tree, the sky's light
    L_window.hide_render = not a; window_spill.hide_render = not s; window_spill2.hide_render = not s; wval.outputs["Value"].default_value = SKY if k else 0.0
def _lamp(b, sh, w, lo):                                      # the bulb, the glow of the cloth, the spill on the wall above, the spills on the top below
    strength.inputs[1].default_value = float(os.environ.get("SHADE_E", "0.0")) if sh else 0.0
    L_lamp.hide_render = not (b or sh); gb.inputs["Emission Strength"].default_value = float(os.environ.get("LAMP_E", "14.8")) if b else 0.0
    lamp_wall.hide_render = not w; lamp_top.hide_render = not lo; lamp_edge.hide_render = not lo
def _hide(objs): return lambda on: [setattr(o, "hide_render", not on) for o in objs]
# One pass per fixture. The order is the order of set.json "fixtures".
LIGHTS = {
    "window": lambda on: _window(on, on, on),
    "outside": lambda on: setattr(wout.outputs["Value"], "default_value", OUTSIDE if on else 0.0),
    "window_left": _hide([L_winl]),
    "key": _hide([L_key]),
    "ambient": _hide([L_amb]),
    "room_warm": _hide([L_warm]),
    "lamp": lambda on: _lamp(on, on, on, on),
    "sun_left": _hide(SUN_LEFT + LEFT_TREE),                 # its shadow tree is in the scene only in this pass
}
OFF_BY_DEFAULT = {"sun_left"}                                 # not in the picture "all lights on"
ROOM_ONLY = {"outside"}                                       # lights nothing: no plate of the things in front or of the person
# Parts of the two passes that are made of several lights (ONLY=parts): one room plate each, bg_part_<name>.exr, to solve their balance by scaling plates.
PARTS = {"window.area": lambda on: _window(on, False, False), "window.spill": lambda on: _window(False, on, False), "window.sky": lambda on: _window(False, False, on),
         "lamp.bulb": lambda on: _lamp(on, False, False, False), "lamp.shade": lambda on: _lamp(False, on, False, False),
         "lamp.wall": lambda on: _lamp(False, False, on, False), "lamp.low": lambda on: _lamp(False, False, False, on)}
BG_ONLY = os.environ.get("BG_ONLY") == "1"                    # proofs of the light balance: room plates only

# ---------- render
scene.view_settings.view_transform = "Standard"
scene.view_settings.look = "None"
# Iteration 8: no view white balance by default (it was 5665 K, tint 5.6, to pull the pink wall back). The paint is neutral now, so the plates
# need no gains baked in afterwards (set.json "wb_baked" is [1, 1, 1]).
scene.view_settings.use_white_balance = os.environ.get("WB_K", "0") != "0"
scene.view_settings.white_balance_temperature = float(os.environ.get("WB_K", "0")) or 6500
scene.view_settings.white_balance_tint = float(os.environ.get("WB_TINT", "5.6"))
scene.render.engine = "CYCLES"
try:
    # the first GPU backend this machine has: OptiX or CUDA on a cloud pod, Metal on the Mac
    prefs = bpy.context.preferences.addons["cycles"].preferences
    for kind in ("OPTIX", "CUDA", "METAL"):
        try: prefs.compute_device_type = kind
        except TypeError: continue
        prefs.get_devices()
        gpus = [d for d in prefs.devices if d.type == kind]
        if gpus:
            for d in prefs.devices: d.use = d.type == kind
            scene.cycles.device = "GPU"; print("render device:", kind, [d.name for d in gpus]); break
    else: print("render device: CPU")
except Exception as e: print("GPU not set:", e)
scene.cycles.samples = SAMPLES; scene.cycles.use_denoising = True; scene.cycles.max_bounces = 8
scene.cycles.sample_clamp_indirect = 8.0
if os.environ.get("PERSIST") == "1": scene.render.use_persistent_data = True      # proofs: keep the scene on the GPU between the passes
try:      # OpenImageDenoise guided by colour and normals keeps the plaster and the wood grain; the OptiX denoiser smears them
    scene.cycles.denoiser = "OPENIMAGEDENOISE"; scene.cycles.denoising_input_passes = "RGB_ALBEDO_NORMAL"; scene.cycles.denoising_prefilter = "ACCURATE"
except Exception as e: print("denoiser not set:", e)
scene.render.resolution_x, scene.render.resolution_y, scene.render.resolution_percentage = round(1280 * OVX), round(720 * OVY), int(os.environ.get("PCT", "100"))

def show(bg, fg, dummy):
    for o in BG: o.visible_camera = bg
    for o in FG: o.visible_camera = fg
    for o in DUMMY: o.visible_camera = dummy
def only(name):
    for k, f in LIGHTS.items(): f(k not in OFF_BY_DEFAULT if name is None else k == name)
def render(path, exr=True):
    s = scene.render.image_settings
    s.file_format = "OPEN_EXR" if exr else "PNG"; s.color_mode = "RGBA"; s.color_depth = "16"
    scene.render.filepath = path; bpy.ops.render.render(write_still=True); print("WROTE", path)

only(None); sun(None); show(True, "--beauty" not in argv, False); scene.render.film_transparent = False      # iteration 8: no sun in the default picture
ONLY = [x for x in os.environ.get("ONLY", "").split(",") if x]       # re-render some passes into an existing set: light names, "suns", "plant", "persons" (the stand-in alone, every light and sun), "beauty"
if not ONLY or "beauty" in ONLY: render(os.path.join(OUT, os.environ.get("NAME", "beauty") + ".png"), exr=False)
sun(None)
if "--beauty" not in argv and (not ONLY or "suns" in ONLY or "persons" in ONLY):
    for k in LIGHTS: LIGHTS[k](False)
    for i in range(len(SUNS)):
        sun(i)
        if "persons" not in ONLY: show(True, False, False); scene.render.film_transparent = False; render(os.path.join(OUT, f"bg_sun{i}.exr"))
        if BG_ONLY: continue
        show(False, False, True); scene.render.film_transparent = True; render(os.path.join(OUT, f"person_sun{i}.exr"))
        if "persons" in ONLY: continue
        # the same sun with the plant casting no shadow: with / without = the leaf shadows alone, which the app moves with the leaves
        for o in PLANT + OUT_TREE: o.visible_shadow = False
        show(True, False, False); scene.render.film_transparent = False; render(os.path.join(OUT, f"bg_sun{i}n.exr"))
        for o in PLANT + OUT_TREE: o.visible_shadow = True
    sun(None)
if "--beauty" not in argv and (not ONLY or "plant" in ONLY):
    # where the plant is in the picture, so the app can move its leaves a little
    only(None); show(False, False, False); scene.render.film_transparent = True; scene.cycles.samples = 16
    for o in PLANT: o.visible_camera = True
    render(os.path.join(OUT, "plant.exr")); scene.cycles.samples = SAMPLES
if "--beauty" not in argv:
    for name in ([k for k in LIGHTS if k in ONLY or "fg" in ONLY or "persons" in ONLY] if ONLY else LIGHTS):
        only(name)
        if "persons" in ONLY:                             # only the stand-in, for every light (another head height over the same room plates)
            show(False, False, True); scene.render.film_transparent = True; render(os.path.join(OUT, f"person_{name}.exr")); continue
        if ONLY and name not in ONLY:                     # "fg": only the things in front, for every light
            show(False, True, False); scene.render.film_transparent = True; render(os.path.join(OUT, f"fg_{name}.exr")); continue
        show(True, False, False); scene.render.film_transparent = False; render(os.path.join(OUT, f"bg_{name}.exr"))
        if name == "sun_left" and not BG_ONLY:                # as the suns: the same without the tree's shadow
            for o in PLANT + LEFT_TREE: o.visible_shadow = False
            render(os.path.join(OUT, "bg_sun_leftn.exr"))
            for o in PLANT + LEFT_TREE: o.visible_shadow = True
        if BG_ONLY or name in ROOM_ONLY: continue
        show(False, True, False); scene.render.film_transparent = True; render(os.path.join(OUT, f"fg_{name}.exr"))
        show(False, False, True); scene.render.film_transparent = True; render(os.path.join(OUT, f"person_{name}.exr"))
if "parts" in ONLY and "--beauty" not in argv:
    for k in LIGHTS: LIGHTS[k](False)
    sun(None); show(True, False, False); scene.render.film_transparent = False
    for name, f in PARTS.items():
        f(True); render(os.path.join(OUT, f"bg_part_{name}.exr")); LIGHTS[name.split(".")[0]](False)
if BANK and "--beauty" not in argv and (not ONLY or "bank" in ONLY or any(k in ONLY for k in BANK)):      # ONLY=bank, or ONLY=fill_l,screen
    for k in LIGHTS: LIGHTS[k](False)                         # the four lights and the sky off
    sun(None)
    for name, o in BANK.items():
        if ONLY and "bank" not in ONLY and name not in ONLY: continue
        o.hide_render = False
        show(True, False, False); scene.render.film_transparent = False; render(os.path.join(OUT, f"bg_{name}.exr"))
        show(False, True, False); scene.render.film_transparent = True; render(os.path.join(OUT, f"fg_{name}.exr"))
        show(False, False, True); scene.render.film_transparent = True; render(os.path.join(OUT, f"person_{name}.exr"))
        o.hide_render = True
# set.json tells the app how to use this set: the lamp's place in the frame (0-1, y from the top), the person's
# size (1 = the set camera is the webcam), and where each light comes from as seen by the camera (x right, y up)
import json
from bpy_extras.object_utils import world_to_camera_view
_h = world_to_camera_view(scene, cam, Vector((LX, LY, LZ)))
_inv = cam.matrix_world.inverted().to_3x3()
def _dir(p): v = _inv @ (Vector(p) - HEAD).normalized(); return [round(v.x, 3), round(v.y, 3)]
_hc = world_to_camera_view(scene, cam, HEAD)
def _dep(p): v = _inv @ (Vector(p) - HEAD).normalized(); return round(-v.z, 3)        # + behind the person, - in front
def _base(v): return [round(0.5 + (v.x - 0.5) * OVX, 3), round(0.5 - (v.y - 0.5) * OVY, 3)]      # in the webcam picture, y from the top
# The extra lights, for the app ("lights"): where each comes from as the four above (dir, depth), and its place in the camera's own space in metres
# (x right, y up, z towards the viewer), its size and colour. role "fill" and base 0: off until the app is given a gain for it.
_to_cam = cam.matrix_world.inverted()
_lights = [{"name": n, "role": "fill", "base": 0.0, "dir": _dir(o.location), "depth": _dep(o.location), "pos": [round(c, 4) for c in _to_cam @ o.location],
            "type": "area", "size": [round(o.data.size, 3), round(o.data.size_y, 3)], "color": [round(c, 3) for c in o.data.color], "energy": o.data.energy} for n, o in BANK.items()]
if not BANK:                                                  # a run without --bank into a set that has the bank's plates keeps its list
    try: _lights = json.load(open(os.path.join(OUT, "set.json"))).get("lights", [])
    except Exception: pass
_set = {"over": [OVX, OVY], "tilt": TILT, "hot": _base(_h), "size": 1.0, "head": _base(_hc) + [ round(0.155 / (2 * HEAD.y * math.tan(math.radians(29))), 4)],
           "depth": [_dep(L_window.location), _dep(L_key.location), _dep(L_lamp.location), 0],
           "suns": [{"hour": h, "dir": [round(v.x, 3), round(v.y, 3)], "depth": round(-v.z, 3)} for h, d, c, e in SUNS for v in [_inv @ (-Vector(d)).normalized()]],
           "dirs": [_dir(L_window.location), _dir(L_key.location), _dir(L_lamp.location), [0, 0]],
           "wall": round(WF - cam.location.y, 3),                # metres from the camera to the back wall
           "cam_z": CAM_Z, "head_z": HEAD_Z}                     # metres above the floor: the webcam, the middle of the head
if _lights: _set["lights"] = _lights
# The fixtures, for the app's lights panel: one per pass, in the order of LIGHTS, then the suns. "level" is the default mix; "kelvin" the colour the
# default mix gives the pass (the plate is white, except the lamp's: its bulb and cloth are in the plate at 3200 K). Levels come from the proof.
def _l3(o):
    d = o.data; return {"type": "area", "pos": [round(c, 4) for c in _to_cam @ o.location], "color": [round(c, 3) for c in d.color], "energy": round(d.energy, 3),
                        "aim": [round(c, 4) for c in _inv @ (o.matrix_world.to_quaternion() @ Vector((0, 0, -1)))], "size": [round(d.size, 3), round(d.size_y, 3)]}
FIXTURES = [("window", 1.0, 6500, True, "daylight through the window on the right: the sky in the opening, its spill on the tree, the sky's light"),
            ("outside", 1.0, 6500, True, "what the camera sees of the outside through the panes and the weave of the sheer; it lights nothing"),
            ("window_left", 1.0, 6500, True, "soft daylight from camera-left; no window in the picture"),
            ("key", 0.7, 6500, True, "daylight filling the room from the window side, in front of the person"),
            ("ambient", 1.0, 6500, True, "the room's own soft light, from the ceiling"),
            ("room_warm", 1.0, 3000, True, "warm room light from the left, high up between the person and the back wall"),
            ("lamp", 0.9, 3800, True, "the table lamp: bulb, cloth, its spills on the wall and the top"),
            ("sun_left", 1.0, sun_colour.kelvin(sun_colour.elevation(_sld)), False, "hard sun from camera-left, 9 degrees up, through a 2 x 2 pane window and a tree outside it: it rakes the back wall over the tree and the lamp; bg_sun_leftn.exr is the same without the leaf shadows")]
_set["fixtures"] = [{"name": n, "pass": f"bg_{n}.exr", "person": None if n in ROOM_ONLY else f"person_{n}.exr", "level": lv, "kelvin": k, "on": on,
                     "plate": "3800 K in the plate" if n == "lamp" else "white", "what": w} for n, lv, k, on, w in FIXTURES]
_set["fixtures"] += [{"name": f"sun{i}", "pass": f"bg_sun{i}.exr", "person": f"person_sun{i}.exr", "level": 1.0, "kelvin": sun_colour.kelvin(sun_colour.elevation(d)), "elevation": round(sun_colour.elevation(d), 1), "on": False, "plate": "white",
                      "what": "hard sun through the window on the right at %g h; bg_sun%dn.exr is the same without the leaf shadows" % (h, i)} for i, (h, d, c, e) in enumerate(SUNS)]
for _f in _set["fixtures"]:
    if _f["name"] == "sun_left": _f["elevation"] = round(sun_colour.elevation(_sld), 1)
_set["sun_kelvin"] = {"formula": "blender/sun_colour.py: Planck 5778 K x exp(-(Rayleigh + aerosol + ozone) x air mass(elevation)), then McCamy CCT", "table": [list(t) for t in sun_colour.TABLE]}
_set["plate"] = {"size": [round(1280 * OVX), round(720 * OVY)], "pan_margin_px": round(1280 * (OVX - 1) / 2), "note": "proof 9: 1.55 wide. A pan of 156 px (set.json pan 1 at the old 1.25 width) is now pan %.3f" % (156.0 / (1280 * (OVX - 1) / 2 - 4))}
_set["lights3d"] = {"space": "set camera, metres: x right, y up, z towards the viewer (the camera looks along -z)", "source": "blender/room4.py",
                    "head": [round(c, 4) for c in _to_cam @ HEAD], "window": _l3(L_window), "window_spill": _l3(window_spill), "window_spill_high": _l3(window_spill2), "key": _l3(L_key), "ambient": _l3(L_amb),
                    "window_left": _l3(L_winl), "room_warm": _l3(L_warm), "sun_left": [_l3(o) for o in SUN_LEFT],
                    "lamp": {"type": "point", "pos": [round(c, 4) for c in _to_cam @ Vector((LX, LY, LZ))], "radius": 0.03, "note": "emissive bulb mesh inside the shade (3800 K against a 6500 K camera); its colour on the person comes from person_lamp.exr"}}
_set["wb_baked"] = [1, 1, 1]
try:                                                          # keys added by hand or by other tools (lights3d, tilt_max...) stay
    for _k, _v in json.load(open(os.path.join(OUT, "set.json"))).items(): _set.setdefault(_k, _v)
except Exception: pass
json.dump(_set, open(os.path.join(OUT, "set.json"), "w"))
if ("--beauty" not in argv and not BG_ONLY) or os.environ.get("SAVE"): bpy.ops.wm.save_as_mainfile(filepath=os.path.join(OUT, "room.blend"))

