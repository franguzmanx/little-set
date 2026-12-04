"""proof13.py — proof 13: OBJECTS ONLY. The room, camera, light scheme, walls, floor, sideboard, print and curtain are proof 12's (blender/proof12.py,
run here up to its render loop). Three objects change:
  tree    tree_small_02 as in proof 12, TREE_K (1.20) times bigger with its pot, saucer and soil, scaled about the foot of the pot
  lamp    the whole lamp is new: a scanned glazed ceramic vase (Poly Haven ceramic_vase_01, its own textures) as the base, a nickel neck,
          socket, harp and finial, and a linen drum shade modelled with real thickness: linen outside, a white liner inside, rolled edges
          (the visible inner rim). One small warm bulb (a point light) inside: the glow through the cloth and the pools of light on the wall
          above and the top below are what that bulb does through the shade. No hand-placed spill lights.
  plant   the bud vase and its eucalyptus sprigs are gone; a scanned succulent in a white pot (Poly Haven potted_plant_04) stands there
Usage: PCT=100 blender -b -P blender/proof13.py -- <out-dir> [samples]
Env (besides proof12.py's): CROP=1 renders only crops of the three objects (bg, layers front, window, lamp) at full size, CROP_S samples (48);
TREE_K (1.17), TREE_DX (m, + = right, 0), LAMP_DX (0.06), PLANT_ROT (215), LAMP_W (bulb power, W), SHADE_T (translucency of the linen, 0.45), LINER_T (of the liner, 0.55),
SHADE_C (linen colour, linear), PLANT_K (succulent scale, 1.15), PLANT13_ROT (degrees).
"""
import os, sys, math, time
os.environ.setdefault("PLANT_ROT", "215")                         # the tree turned 15 degrees (was 200): its crown stays clear of the view's left edge
HERE = os.path.dirname(os.path.abspath(__file__))
P12 = open(os.path.join(HERE, "proof12.py")).read()
P = {"__name__": "__main__", "__file__": os.path.join(HERE, "proof12.py")}
exec(compile(P12[:P12.rindex('if os.environ.get("DRY") == "1":')], os.path.join(HERE, "proof12.py"), "exec"), P)
NS, G = P["NS"], P["G"]; import bpy, numpy as np
from mathutils import Vector, Matrix
from bpy_extras.object_utils import world_to_camera_view
scene, OUT, SAMPLES, BG, FG = NS["scene"], NS["OUT"], NS["SAMPLES"], NS["BG"], NS["FG"]
mat, cable, finish, on = G["mat"], G["cable"], G["finish"], G["on"]
LX, LY, ST, VX, VY = G["LX"], G["LY"], G["ST"], G["VX"], G["VY"]
LX = LX + float(os.environ.get("LAMP_DX", "0.06"))                    # the new lamp 6 cm right of the old one: clear of the bigger tree
ENV = lambda k, d: float(os.environ.get(k, d))

def kill(o):
    for grp in (BG, FG, G["PLANT"]):
        while o in grp: grp.remove(o)
    bpy.data.objects.remove(o, do_unlink=True)
def centre(o): return o.matrix_world @ (sum((Vector(c) for c in o.bound_box), Vector()) / 8)

# ---------- remove room4.py's lamp (jar, brass fitting, spider, shade, rings, bulb) and its three spill lights; keep the cord
OLD = {"lamp_foot", "shade_hem", "brass", "bulb", G["shade"].name}
for o in list(bpy.data.objects):
    if o.type == "MESH" and {s.material.name for s in o.material_slots if s.material} & OLD:
        c = centre(o)
        if math.hypot(c.x - LX, c.y - LY) < 0.4 and c.z > ST - 0.01: kill(o)
for n in ("ceramic_vase_02_root",):
    if n in bpy.data.objects: bpy.data.objects.remove(bpy.data.objects[n], do_unlink=True)
for n in ("lamp_wall", "lamp_top", "lamp_edge"): G[n].hide_render = True
# ---------- remove the bud vase and its sprigs
for o in list(bpy.data.objects):
    if o.name.startswith(("round bud vase", "eucalyptus stem", "silver dollar leaf")): kill(o)

# ---------- the tree: bigger with its pot, about the foot of the pot
TK = ENV("TREE_K", "1.17"); PX, PY = G["PLX"], G["PLY"]; DX = ENV("TREE_DX", "0")
M = Matrix.Translation((PX + DX, PY, 0)) @ Matrix.Scale(TK, 4) @ Matrix.Translation((-PX, -PY, 0))
tree_objs = [G["PLANT"][0].parent] + [o for o in bpy.data.objects if o.type == "MESH" and o.parent is None and o.name.startswith(("saucer", "glazed planter"))]
tree_objs += [o for o in bpy.data.objects if o.type == "MESH" and o.parent is None and any(s.material and s.material.name.startswith("soil4") for s in o.material_slots)]
for o in tree_objs: o.matrix_world = M @ o.matrix_world
bpy.context.view_layer.update()
print("TREE13 x%.2f, moved %.3f m:" % (TK, DX), [o.name for o in tree_objs], "top %.3f" % max((o.matrix_world @ Vector(c)).z for o in G["PLANT"] for c in o.bound_box))

# ---------- the new lamp
kill(bpy.data.objects["lamp_cable"])                                 # the cord again, from under the new base, over the back edge, down to the socket
edge, SOX, SOZ, WF = G["SX"] - G["SW"] / 2, G["SOX"], G["SOZ"], G["WF"]
CORD = cable("lamp13 cord", [(LX - 0.03, LY + 0.02, ST + 0.004), (LX - 0.12, LY + 0.01, ST + 0.004), (edge + 0.10, LY - 0.03, ST + 0.004),
                             (edge + 0.015, LY - 0.01, ST + 0.004), (edge - 0.009, LY, ST - 0.017), (edge - 0.028, LY + 0.045, ST - 0.24),
                             (edge - 0.084, WF - 0.083, SOZ - 0.058), (SOX + 0.022, WF - 0.042, SOZ - 0.075), (SOX, WF - 0.04, SOZ - 0.016)], 0.0032, G["cable_m"])
nickel = mat("nickel13", (0.56, 0.55, 0.53), 0.32, 1.0)
LB = on("ceramic_vase_01", LX, LY, ST, scale=ENV("BASE_K", "0.95"), rot=ENV("BASE_ROT", "20"))
bpy.context.view_layer.update()
BTOP = max((o.matrix_world @ Vector(c)).z for o in LB for c in o.bound_box)
pts = [(o.matrix_world @ v.co) for o in LB for v in o.data.vertices]; top = [p for p in pts if p.z > BTOP - 0.004]
RIM = max(math.hypot(p.x - LX, p.y - LY) for p in top) if top else 0.04
LAMP = list(LB)
def cylz(name, z0, z1, r, m, verts=48):
    bpy.ops.mesh.primitive_cylinder_add(vertices=verts, radius=r, depth=z1 - z0, location=(LX, LY, (z0 + z1) / 2)); o = bpy.context.object; o.name = name
    bv = o.modifiers.new("bevel", "BEVEL"); bv.width = min(0.0015, r * 0.3); bv.segments = 2
    LAMP.append(finish(o, m, BG, smooth=True)); return o
LZ = ENV("BULB_Z", "1.357")                                         # the bulb where room4.py had it (set.json lights3d "lamp" stays right)
SHB, SHT, SHH = ENV("SHADE_RB", "0.200"), ENV("SHADE_RT", "0.160"), ENV("SHADE_H", "0.26")
SZ0 = LZ - ENV("SHADE_BELOW", "0.125"); SZ1 = SZ0 + SHH
cylz("lamp13 cap", BTOP - 0.003, BTOP + 0.004, max(RIM * 0.92, 0.02), nickel)        # the metal cap on the vase's mouth
cylz("lamp13 neck", BTOP + 0.004, LZ - 0.075, 0.0055, nickel)                      # threaded pipe
cylz("lamp13 saddle", LZ - 0.080, LZ - 0.074, 0.012, nickel)
cylz("lamp13 socket", LZ - 0.074, LZ - 0.030, 0.0145, nickel)
mat_bulb = mat("bulb13", (0.92, 0.92, 0.90), 0.25)                                 # frosted glass, seen only through the shade's openings
bpy.ops.mesh.primitive_uv_sphere_add(segments=32, ring_count=16, radius=0.03, location=(LX, LY, LZ)); bo = bpy.context.object; bo.name = "lamp13 bulb"; bo.scale = (1, 1, 1.15)
LAMP.append(finish(bo, mat_bulb, BG, smooth=True)); bo.visible_shadow = False
for s in (-1, 1):                                                                   # the harp: two wires from the saddle round the bulb to the top
    LAMP.append(cable("lamp13 harp", [(LX + s * 0.012, LY, LZ - 0.077), (LX + s * 0.055, LY, LZ - 0.02), (LX + s * 0.05, LY, SZ1 - 0.05), (LX, LY, SZ1 + 0.004)], 0.0012, nickel))
bpy.ops.mesh.primitive_uv_sphere_add(segments=24, ring_count=12, radius=0.011, location=(LX, LY, SZ1 + 0.016)); fo = bpy.context.object; fo.name = "lamp13 finial"; fo.scale = (1, 1, 1.2)
LAMP.append(finish(fo, nickel, BG, smooth=True))
cylz("lamp13 washer", SZ1 - 0.001, SZ1 + 0.005, 0.010, nickel)

def linen_mat(name, colour, t, liner=False):
    """Linen at its real scale (rough_linen tile 0.27 m), projected from the object's axes, so the weave is never stretched into stripes."""
    m = bpy.data.materials.new(name); m.use_nodes = True; T = m.node_tree; N, L = T.nodes, T.links
    b = N.get("Principled BSDF"); out = N.get("Material Output")
    b.inputs["Roughness"].default_value = 0.9; b.inputs["Sheen Weight"].default_value = 0.35 if not liner else 0.0
    if liner:
        b.inputs["Base Color"].default_value = (*colour, 1); src = b.inputs["Base Color"]; col = None
    else:
        co = N.new("ShaderNodeTexCoord"); mp = N.new("ShaderNodeMapping"); mp.inputs["Scale"].default_value = (1 / 0.27,) * 3
        L.new(co.outputs["Object"], mp.inputs["Vector"])
        def img(f, data):
            t_ = N.new("ShaderNodeTexImage"); t_.image = bpy.data.images.load(os.path.join(G["ASSETS"], "textures", "rough_linen", f), check_existing=True)
            t_.projection = "BOX"; t_.projection_blend = 0.3
            if data: t_.image.colorspace_settings.name = "Non-Color"
            L.new(mp.outputs["Vector"], t_.inputs["Vector"]); return t_
        d = img("diff.jpg", False); nm = img("nor.jpg", True)
        bw = N.new("ShaderNodeRGBToBW"); L.new(d.outputs["Color"], bw.inputs["Color"])
        k = N.new("ShaderNodeMath"); k.operation = "MULTIPLY_ADD"; k.inputs[1].default_value = 2.2; k.inputs[2].default_value = -0.1   # the scan's light/dark, around 1
        L.new(bw.outputs["Val"], k.inputs[0])
        cm = N.new("ShaderNodeMixRGB"); cm.blend_type = "MULTIPLY"; cm.inputs[0].default_value = 1.0; cm.inputs[1].default_value = (*colour, 1)
        L.new(k.outputs[0], cm.inputs[2]); L.new(cm.outputs[0], b.inputs["Base Color"]); col = cm.outputs[0]
        nmap = N.new("ShaderNodeNormalMap"); nmap.inputs["Strength"].default_value = 0.6; L.new(nm.outputs["Color"], nmap.inputs["Color"]); L.new(nmap.outputs["Normal"], b.inputs["Normal"])
    tl = N.new("ShaderNodeBsdfTranslucent")
    if col is not None: L.new(col, tl.inputs["Color"])
    else: tl.inputs["Color"].default_value = (*colour, 1)
    mx = N.new("ShaderNodeMixShader"); mx.inputs[0].default_value = t
    L.new(b.outputs[0], mx.inputs[1]); L.new(tl.outputs[0], mx.inputs[2]); L.new(mx.outputs[0], out.inputs["Surface"]); return m
SHC = tuple(float(v) for v in os.environ.get("SHADE_C13", "0.80,0.74,0.62").split(","))
linen13 = linen_mat("linen13", SHC, ENV("SHADE_T", "0.22")); liner13 = linen_mat("liner13", (0.86, 0.85, 0.82), ENV("LINER_T", "0.55"), liner=True)
import bmesh
bm = bmesh.new(); seg = 160
r0 = [bm.verts.new((SHB * math.cos(2 * math.pi * i / seg), SHB * math.sin(2 * math.pi * i / seg), 0)) for i in range(seg)]
r1 = [bm.verts.new((SHT * math.cos(2 * math.pi * i / seg), SHT * math.sin(2 * math.pi * i / seg), SHH)) for i in range(seg)]
for i in range(seg): bm.faces.new((r0[i], r0[(i + 1) % seg], r1[(i + 1) % seg], r1[i]))
bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
me = bpy.data.meshes.new("lamp13 shade"); bm.to_mesh(me); bm.free()
sh = bpy.data.objects.new("lamp13 shade", me); scene.collection.objects.link(sh); sh.location = (LX, LY, SZ0)
sh.data.materials.append(linen13); sh.data.materials.append(liner13)
so = sh.modifiers.new("thickness", "SOLIDIFY"); so.thickness = 0.0025; so.offset = -1; so.material_offset = 1; so.material_offset_rim = 0; so.use_even_offset = True
for p in sh.data.polygons: p.use_smooth = True
BG.append(sh); LAMP.append(sh)
bpy.context.view_layer.update()
_n = sh.data.polygons[0].normal; print("SHADE normal of face 0 (outward?)", tuple(round(v, 2) for v in _n), "radial", round(math.cos(2 * math.pi * 0.5 / seg), 2))
for z, r in ((SZ0, SHB), (SZ1, SHT)):                                               # rolled edges over the wire rings: the rim you see
    bpy.ops.mesh.primitive_torus_add(major_radius=r - 0.0012, minor_radius=0.0032, major_segments=160, minor_segments=10, location=(LX, LY, z))
    t_ = bpy.context.object; t_.name = "lamp13 rim"; LAMP.append(finish(t_, linen13, BG, smooth=True))
for i in range(3):                                                                  # the spider: three arms from the washer to the top ring
    a = 2 * math.pi * i / 3 + 0.5; p0 = Vector((LX, LY, SZ1 + 0.001)); p1 = Vector((LX + (SHT - 0.003) * math.cos(a), LY + (SHT - 0.003) * math.sin(a), SZ1)); d = p1 - p0
    bpy.ops.mesh.primitive_cylinder_add(vertices=8, radius=0.0013, depth=d.length, location=(p0 + p1) / 2); o = bpy.context.object; o.name = "lamp13 spider"
    o.rotation_mode = "QUATERNION"; o.rotation_quaternion = d.to_track_quat("Z", "Y"); LAMP.append(finish(o, nickel, BG, smooth=True))
ld = bpy.data.lights.new("bulb13", "POINT"); ld.shadow_soft_size = 0.028; ld.color = G["LAMP_C"]; ld.energy = ENV("LAMP_W", "8")
BULB = bpy.data.objects.new("bulb13", ld); scene.collection.objects.link(BULB); BULB.location = (LX, LY, LZ); BULB.visible_camera = False; BULB.hide_render = True
def lamp13(on_): BULB.hide_render = not on_
NS["lamp"] = lamp13
print("LAMP13 base top %.3f rim r %.3f, shade %.3f..%.3f (r %.3f / %.3f), bulb z %.3f, %.1f W colour %s" % (BTOP, RIM, SZ0, SZ1, SHB, SHT, LZ, ld.energy, tuple(round(c, 3) for c in ld.color)))

# ---------- the sideboard plant: a scanned succulent in a white pot where the bud vase stood
PLANT13 = on("potted_plant_04", VX, VY, ST, scale=ENV("PLANT_K", "1.30"), rot=ENV("PLANT13_ROT", "30"))

# ---------- crops: where each object is in the plate
def region(objs, pad=0.03, up=0.0):
    bpy.context.view_layer.update(); cs = []
    for o in objs:
        for c in o.bound_box: cs.append(world_to_camera_view(scene, scene.camera, o.matrix_world @ Vector(c)))
    x0, x1 = max(0, min(c.x for c in cs) - pad), min(1, max(c.x for c in cs) + pad); y0, y1 = max(0, min(c.y for c in cs) - pad), min(1, max(c.y for c in cs) + pad + up)
    return x0, x1, y0, y1
REG = {"tree": region(G["PLANT"] + tree_objs[1:]), "lamp": region(LAMP, 0.03, 0.06), "plant": region(PLANT13, 0.04)}
W_, H_ = scene.render.resolution_x, scene.render.resolution_y
for k, (x0, x1, y0, y1) in REG.items():
    print("REGION %s px x %d..%d, y(top) %d..%d of %d x %d" % (k, round(x0 * W_), round(x1 * W_), round((1 - y1) * H_), round((1 - y0) * H_), W_, H_))
for k, objs in (("tree", G["PLANT"]), ("lamp", LAMP)):
    ps = [world_to_camera_view(scene, scene.camera, o.matrix_world @ Vector(c)) for o in objs for c in o.bound_box]
    print("EXTENT %s x %.3f..%.3f (plate fraction)" % (k, min(p.x for p in ps), max(p.x for p in ps)))

def vx(objs):                                                       # every vertex in plate pixels (x right, y down)
    dg = bpy.context.evaluated_depsgraph_get(); Wp, Hp = scene.render.resolution_x, scene.render.resolution_y
    Pm = np.array(scene.camera.calc_matrix_camera(dg, x=Wp, y=Hp) @ scene.camera.matrix_world.inverted()); out = []
    for o in objs:
        n = len(o.data.vertices); a = np.empty(n * 3, np.float32); o.data.vertices.foreach_get("co", a); a = a.reshape(n, 3)
        h = np.c_[a, np.ones(n)] @ (Pm @ np.array(o.matrix_world)).T; out.append(np.c_[(h[:, 0] / h[:, 3] + 1) / 2 * Wp, (1 - h[:, 1] / h[:, 3]) / 2 * Hp])
    return np.concatenate(out)
tv, sv = vx([o for o in G["PLANT"] if o.type == "MESH"]), vx([sh])
y0s, y1s = sv[:, 1].min(), sv[:, 1].max(); band = tv[(tv[:, 1] > y0s - 20) & (tv[:, 1] < y1s + 20)]
VIEW0 = (scene.render.resolution_x - round(1280 * scene.render.resolution_x / 1984)) / 2
print("CLEAR tree left %.0f px (webcam view starts at %.0f: margin %.0f px); tree right at the shade's height %.0f px, shade left %.0f px: gap %.0f px"
      % (tv[:, 0].min(), VIEW0, tv[:, 0].min() - VIEW0, band[:, 0].max() if len(band) else -1, sv[:, 0].min(), sv[:, 0].min() - (band[:, 0].max() if len(band) else 0)))
layer, go, body, three = P["layer"], P["go"], P["body"], P["three"]
if __name__ == "__main__":
    if os.environ.get("DRY") == "1":
        print("DRY lights on:", [o.name for o in scene.objects if o.type == "LIGHT" and not o.hide_render]); sys.exit(0)
    if os.environ.get("CROP") == "1":
        CS = int(os.environ.get("CROP_S", "48")); scene.render.use_border = True; scene.render.use_crop_to_border = True
        NS["show"](True, False, False); body(False); scene.render.film_transparent = False
        for nm in os.environ.get("CROP_LAYERS", "front,window,lamp").split(","):
            layer(nm)
            for k, (x0, x1, y0, y1) in REG.items():
                if nm == "lamp" and k != "lamp": continue
                r = scene.render; r.border_min_x, r.border_max_x, r.border_min_y, r.border_max_y = x0, x1, y0, y1
                go(os.path.join(OUT, f"crop_{k}_{nm}.exr"), 100, CS)
        scene.render.use_border = False
        import json; json.dump({k: [round(x0 * W_), round((1 - y1) * H_), round(x1 * W_), round((1 - y0) * H_)] for k, (x0, x1, y0, y1) in REG.items()}, open(os.path.join(OUT, "crops.json"), "w"))
        print("PROOF13-END", flush=True); sys.exit(0)
    ONLY = [x for x in os.environ.get("ONLY", "front,window,lamp,front_left,front_right,black,plant").split(",") if x]
    for nm in ONLY:
        if nm in P["OPEN"] or nm in ("window", "lamp"): three(nm)
        elif nm == "black":
            for b_ in ("ambient", "key"): three(b_, black=True)
        elif nm == "plant" and os.environ.get("LOOK") != "1":
            layer("front"); NS["show"](False, False, False); body(False); scene.render.film_transparent = True
            for o in G["PLANT"]: o.visible_camera = True
            go(os.path.join(OUT, "plant.exr"), P["FULL"], 16)
            for o in G["PLANT"]: o.visible_camera = False
    print("PROOF13-END", flush=True)
