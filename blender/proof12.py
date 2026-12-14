"""proof12.py - proof 12: the room lit from the CAMERA side, as a person on a call is.
Usage: PCT=100 blender -b -P blender/proof12.py -- <out-dir> [samples]
Owner's review of proof 11 (2026-11-23): "the light does not go with me". A person on a call is lit from in front (a window or a screen behind
the laptop); the same light falls frontally on the wall behind them. So the main light is now daylight through three openings in the wall
BEHIND the camera (never in the picture), each its own layer; the side window in the picture is only an accent layer.
Built on blender/proof10_hdri.py (room4.py's room, one HDRI world, nothing hand-placed lit). The HDRI is the same overcast sky (tiergarten).
Layers (each white-balanced, linear, same exposure basis: world strength HDRI_S, no gain):
  front, front_left, front_right   daylight through ONE opening in the wall behind the camera (x = 0, -1.5, +1.05 m; 1.0 x 1.5 m, sill 0.85 m):
                                   a white panel at the HDRI sky's mean radiance (see the look-render note below)
  window                           the sky through the side window and its sheer (the accent)
  lamp                             the table lamp alone, world black
  ambient, key                     black (the app requires these four names)
  plant.exr                        where the tree is in the picture
Every opening that is not the layer's own is closed by a black shutter that reflects nothing: the same as that part of the sky being black.
So the layers add up exactly to the room with every opening open.
Changes against proof 11's room (see blender/ASSETS.md): the earlier tree (tree_small_02, owner's choice) with 4k textures, translucent leaves and
a little colour variation leaf to leaf; colours moved toward the target photo (warm grey wall, honey oak floor and sideboard), more contrast in the
grain; thick-and-thin yarns on the shade and the sheer; the sheer is less see-through at grazing angles (fabric threads overlap), so its folds read.
The stand-in person and the desk cast nothing on the room plates (the app adds the person's own shadow); they stay in the person pass.
Env: ONLY (layers, default all), LOOK=1 (bg plates only), P_PCT (person pass size, 50), P_SAMPLES (32), FILTER (pixel filter width, 1.2),
     HDRI, HDRI_S, HDRI_ROT as proof10_hdri.py. Prints the time of every render.
"""
import os, sys, math, time
os.environ.setdefault("OAK_T", "1.56,0.899,0.65")             # the sideboard's oak toward the target's honey colour (R/G 1.7, R/B 3.0 under white light)
HERE = os.path.dirname(os.path.abspath(__file__))
P10 = open(os.path.join(HERE, "proof10_hdri.py")).read()
NS = {"__name__": "__main__", "__file__": os.path.join(HERE, "proof10_hdri.py")}
exec(compile(P10[:P10.index('if os.environ.get("DRY") == "1":')], os.path.join(HERE, "proof10_hdri.py"), "exec"), NS)   # room, HDRI world, side portal, render settings
G = NS["G"]; import bpy, numpy as np
from mathutils import Vector
scene, OUT, SAMPLES, BG, FG, DUMMY = NS["scene"], NS["OUT"], NS["SAMPLES"], NS["BG"], NS["FG"], NS["DUMMY"]
scanned, worn, box, mat = G["scanned"], G["worn"], G["box"], G["mat"]
RW, WY0, WY1, CEIL = G["RW"], G["WY0"], G["WY1"], G["CEIL"]

# ---------- materials
def swap(old, new, objects=None):
    for o in bpy.data.objects:
        if o.type != "MESH" or (objects and o.name not in objects): continue
        for s in o.material_slots:
            if s.material and s.material.name == old: s.material = new
def painted(m, flat, f):                                         # a coat of paint: f of the colour is the paint's own, the rest the scan's
    t = m.node_tree; b = t.nodes.get("Principled BSDF"); src = b.inputs["Base Color"].links[0].from_socket
    mx = t.nodes.new("ShaderNodeMix"); mx.data_type = "RGBA"; mx.inputs["Factor"].default_value = f; mx.inputs["B"].default_value = (*flat, 1)
    t.links.new(src, mx.inputs["A"]); t.links.new(mx.outputs["Result"], b.inputs["Base Color"])
def grain(m, k, mean):                                          # the scan's own light and dark k times stronger, around its mean (linear)
    t = m.node_tree; d = next(n for n in t.nodes if n.type == "TEX_IMAGE" and n.image and "diff" in n.image.filepath)
    users = [l.to_socket for l in d.outputs["Color"].links]
    mx = t.nodes.new("ShaderNodeMixRGB"); mx.blend_type = "MIX"; mx.use_clamp = False; mx.inputs[0].default_value = k; mx.inputs[1].default_value = (*mean, 1)
    t.links.new(d.outputs["Color"], mx.inputs[2])
    for s in users: t.links.new(mx.outputs[0], s)
def times(m, fac):                                               # base colour (and whatever shares its source, the translucency) x fac
    t = m.node_tree; b = t.nodes.get("Principled BSDF"); src = b.inputs["Base Color"].links[0].from_socket
    users = [l.to_socket for l in src.links]
    mx = t.nodes.new("ShaderNodeMixRGB"); mx.blend_type = "MULTIPLY"; mx.inputs[0].default_value = 1.0
    t.links.new(src, mx.inputs[1]); t.links.new(fac, mx.inputs[2])
    for s in users: t.links.new(mx.outputs[0], s)
def yarn(t, scale, lo, hi, coords="Object"):                     # thick and thin yarns: noise stretched along the thread, mapped to [lo, hi]
    co = t.nodes.new("ShaderNodeTexCoord"); mp = t.nodes.new("ShaderNodeMapping"); mp.inputs["Scale"].default_value = scale
    nz = t.nodes.new("ShaderNodeTexNoise"); nz.inputs["Scale"].default_value = 1.0; nz.inputs["Detail"].default_value = 2.0; nz.inputs["Roughness"].default_value = 0.6
    mr = t.nodes.new("ShaderNodeMapRange"); mr.inputs["From Min"].default_value = 0.38; mr.inputs["From Max"].default_value = 0.62; mr.inputs["To Min"].default_value = lo; mr.inputs["To Max"].default_value = hi
    t.links.new(co.outputs[coords], mp.inputs["Vector"]); t.links.new(mp.outputs["Vector"], nz.inputs["Vector"]); t.links.new(nz.outputs["Fac"], mr.inputs["Value"])
    return mr.outputs["Result"]
# walls and ceiling: real plaster under a coat of paint
# Look render: with the room lit from the front, light bounces wall-floor-wall many times and each bounce adds the paint's and the oak floor's
# warmth: a paint of R/G 1.12, R/B 1.24 rendered 1.29, 1.60 (pink). So the paint is near neutral; the room's light makes it the target's warm grey.
wall = scanned("wall12", "plastered_wall_04", 1 / 3.2, tint=(2.065, 2.106, 2.106), bump=1.0); worn(wall, rough=0.12, scale=0.9)
painted(wall, (0.55, 0.538, 0.515), 0.6); swap("wall4", wall)
ceil = scanned("ceiling12", "plastered_wall_04", 1 / 3.2, tint=(2.816, 2.917, 2.986), bump=0.6, rot=(0, 0, 0.7))
painted(ceil, (0.75, 0.745, 0.73), 0.6); swap("trim", ceil, objects={"ceiling"})
# floor: oak laminate planks at real scale, running away from the camera; honey oak as in the target (mean 0.50 0.35 0.25: R/G 1.43, R/B 2.0);
# half the colour the scan's own, half its light-and-dark x tone; the grain 1.6 x stronger
floor = scanned("floor12", "laminate_floor_03", 1 / 2.08, tint=(1, 1, 1), bump=1.0, rot=(0, 0, math.pi / 2), pale=(0.5, (3.46, 2.73, 2.24)))
grain(floor, float(os.environ.get("FLOOR_K", "1.6")), (0.3265, 0.1687, 0.0643)); worn(floor, rough=0.15, scale=1.2); swap("floor4", floor)
# sideboard: the oak's grain 1.7 x stronger (colour: OAK_T above)
for n in ("oak_h", "oak_v"): grain(bpy.data.materials[n], float(os.environ.get("OAK_K", "1.7")), (0.3593, 0.2106, 0.0978))
# lamp shade: linen at its real scale, plus slubs (thick yarns) along the weft, a few mm high: what reads of a linen weave from 4 m
sh = next(m for m in bpy.data.materials if m.name.startswith("shade") and m.use_nodes and any(n.type == "TEX_IMAGE" for n in m.node_tree.nodes))   # room4.py has two "shade"s; the lamp uses the scanned one (proof 11 changed the unused one)
print("SHADE material", sh.name, "users", sh.users)
for n in sh.node_tree.nodes:
    if n.type == "MAPPING" and abs(n.inputs["Scale"].default_value[0] - 1.4) < 1e-3: n.inputs["Scale"].default_value = (3.7,) * 3
f = yarn(sh.node_tree, (5.0, 5.0, 240.0), 0.84, 1.12); cm = sh.node_tree.nodes.new("ShaderNodeCombineColor")
for i in range(3): sh.node_tree.links.new(f, cm.inputs[i])
times(sh, cm.outputs[0])
worn(bpy.data.materials["ivory ceramic"], rough=0.12, tone=0.03, bump=0.08, scale=7.0)
# sheer: thick-and-thin warp and weft yarns (darker and less see-through where thick), and fabric that is less open at grazing angles:
# open = SHEER_OPEN x cos^2(view angle) x yarn. Seen from the camera at 55 to 70 degrees it is nearly closed, so the camera sees the cloth,
# its folds and yarns, not the sky through it; daylight that meets it head on still comes through.
sm = bpy.data.materials["sheer"]; t = sm.node_tree; N, L = t.nodes, t.links
warp = yarn(t, (1.0, 230.0, 5.0), 0.0, 1.0); weft = yarn(t, (5.0, 5.0, 230.0), 0.0, 1.0)
thick = N.new("ShaderNodeMath"); thick.operation = "MAXIMUM"; L.new(warp, thick.inputs[0]); L.new(weft, thick.inputs[1])
lw = N.new("ShaderNodeLayerWeight"); lw.inputs["Blend"].default_value = 0.5
cs = N.new("ShaderNodeMath"); cs.operation = "SUBTRACT"; cs.inputs[0].default_value = 1.0; L.new(lw.outputs["Facing"], cs.inputs[1])
c2 = N.new("ShaderNodeMath"); c2.operation = "POWER"; c2.inputs[1].default_value = 2.0; L.new(cs.outputs[0], c2.inputs[0])
ya = N.new("ShaderNodeMath"); ya.operation = "MULTIPLY_ADD"; ya.inputs[1].default_value = -0.8; ya.inputs[2].default_value = 1.0; L.new(thick.outputs[0], ya.inputs[0])
op = N.new("ShaderNodeMath"); op.operation = "MULTIPLY"; L.new(c2.outputs[0], op.inputs[0]); L.new(ya.outputs[0], op.inputs[1])
op2 = N.new("ShaderNodeMath"); op2.operation = "MULTIPLY"; op2.inputs[1].default_value = float(os.environ.get("SHEER_OPEN12", "0.30")); L.new(op.outputs[0], op2.inputs[0])
mix_open = next(n for n in N if n.type == "MIX_SHADER" and n.inputs[2].is_linked and n.inputs[2].links[0].from_node.type == "BSDF_TRANSPARENT")
L.new(op2.outputs[0], mix_open.inputs[0])
tl = next(n for n in N if n.type == "BSDF_TRANSLUCENT"); tc = tuple(tl.inputs["Color"].default_value)
td = N.new("ShaderNodeMath"); td.operation = "MULTIPLY_ADD"; td.inputs[1].default_value = -0.3; td.inputs[2].default_value = 1.0; L.new(thick.outputs[0], td.inputs[0])
tm = N.new("ShaderNodeMixRGB"); tm.blend_type = "MULTIPLY"; tm.inputs[0].default_value = 1.0; tm.inputs[1].default_value = tc; L.new(td.outputs[0], tm.inputs[2]); L.new(tm.outputs[0], tl.inputs["Color"])

# ---------- the tree (tree_small_02, as in proofs 9 and 10): leaves let light through and differ a little one from another
rnd = None
for o in G["PLANT"]:
    for s in o.material_slots:
        m = s.material
        if not m or m.get("p12"): continue
        m["p12"] = 1; t = m.node_tree; b = next((n for n in t.nodes if n.type == "BSDF_PRINCIPLED"), None)
        if b is None: continue
        if "leaves" in m.name:
            out = next(n for n in t.nodes if n.type == "OUTPUT_MATERIAL")
            if b.inputs["Base Color"].is_linked:
                src = b.inputs["Base Color"].links[0].from_socket
                geo = t.nodes.new("ShaderNodeNewGeometry"); r = geo.outputs["Random Per Island"]
                def around(c, k, scale=1.0):
                    fr = t.nodes.new("ShaderNodeMath"); fr.operation = "MULTIPLY"; fr.inputs[1].default_value = scale; t.links.new(r, fr.inputs[0])
                    fx = t.nodes.new("ShaderNodeMath"); fx.operation = "FRACT"; t.links.new(fr.outputs[0], fx.inputs[0])
                    ma = t.nodes.new("ShaderNodeMath"); ma.operation = "MULTIPLY_ADD"; ma.inputs[1].default_value = k; ma.inputs[2].default_value = c - k / 2; t.links.new(fx.outputs[0], ma.inputs[0])
                    return ma.outputs[0]
                hs = t.nodes.new("ShaderNodeHueSaturation"); t.links.new(src, hs.inputs["Color"])
                t.links.new(around(0.5, 0.05), hs.inputs["Hue"]); t.links.new(around(1.0, 0.30, 3.71), hs.inputs["Saturation"]); t.links.new(around(1.0, 0.30, 7.13), hs.inputs["Value"])
                t.links.new(hs.outputs["Color"], b.inputs["Base Color"]); src = hs.outputs["Color"]
            surf = out.inputs["Surface"].links[0].from_socket
            tlb = t.nodes.new("ShaderNodeBsdfTranslucent"); mx = t.nodes.new("ShaderNodeMixShader"); mx.inputs[0].default_value = float(os.environ.get("LEAF_T", "0.3"))
            if b.inputs["Base Color"].is_linked: t.links.new(b.inputs["Base Color"].links[0].from_socket, tlb.inputs["Color"])
            if b.inputs["Normal"].is_linked: t.links.new(b.inputs["Normal"].links[0].from_socket, tlb.inputs["Normal"])
            if surf.node.type == "MIX_SHADER":                    # alpha cut-out: keep it, translucency on the leaf part only
                leaf_in = next(i for i in surf.node.inputs[1:] if i.is_linked and i.links[0].from_node == b)
                t.links.new(b.outputs[0], mx.inputs[1]); t.links.new(tlb.outputs[0], mx.inputs[2]); t.links.new(mx.outputs[0], leaf_in)
            else:
                t.links.new(b.outputs[0], mx.inputs[1]); t.links.new(tlb.outputs[0], mx.inputs[2]); t.links.new(mx.outputs[0], out.inputs["Surface"])
            print("TREE leaves:", m.name, "translucent", mx.inputs[0].default_value)
        else: print("TREE bark/branches:", m.name, [n.image.name for n in t.nodes if n.type == "TEX_IMAGE"])

# ---------- the wall behind the camera: three openings, a black shutter outside each (and outside the side window)
wb = bpy.data.objects["wall_behind_cam"]; xs = [(wb.matrix_world @ Vector(c)).x for c in wb.bound_box]; X0, X1 = min(xs), max(xs)
yb = [(wb.matrix_world @ Vector(c)).y for c in wb.bound_box]; Y = (min(yb) + max(yb)) / 2; T = max(yb) - min(yb)
if wb in BG: BG.remove(wb)
bpy.data.objects.remove(wb, do_unlink=True)
OW, Z0, Z1 = 1.0, 0.85, 2.35
OPEN = {"front": 0.0, "front_left": -1.5, "front_right": float(os.environ.get("FRONT_R_X", "1.05"))}
box("behind_low", ((X0 + X1) / 2, Y, Z0 / 2), (X1 - X0, T, Z0), wall, BG); box("behind_high", ((X0 + X1) / 2, Y, (Z1 + CEIL) / 2), (X1 - X0, T, CEIL - Z1), wall, BG)
edges = sorted((x - OW / 2, x + OW / 2) for x in OPEN.values()); xa = X0
for a, b_ in edges + [(X1, X1)]:
    if a - xa > 0.005: box("behind_mid", ((xa + a) / 2, Y, (Z0 + Z1) / 2), (a - xa, T, Z1 - Z0), wall, BG)
    xa = b_
black = bpy.data.materials.new("black_shutter"); black.use_nodes = True; bt = black.node_tree; bt.nodes.clear()
em = bt.nodes.new("ShaderNodeEmission"); em.inputs["Strength"].default_value = 0.0; bo = bt.nodes.new("ShaderNodeOutputMaterial"); bt.links.new(em.outputs[0], bo.inputs["Surface"])
SHUT = {}
for nm, x in OPEN.items():
    SHUT[nm] = box("shutter_" + nm, (x, Y - T / 2 - 0.06, (Z0 + Z1) / 2), (OW + 0.12, 0.02, Z1 - Z0 + 0.12), black, BG)
    pd = bpy.data.lights.new("portal_" + nm, "AREA"); pd.shape = "RECTANGLE"; pd.size, pd.size_y = OW, Z1 - Z0
    po = bpy.data.objects.new("portal_" + nm, pd); scene.collection.objects.link(po); po.location = (x, Y - T / 2 - 0.02, (Z0 + Z1) / 2)
    po.rotation_mode = "QUATERNION"; po.rotation_quaternion = Vector((0, 1, 0)).to_track_quat("-Z", "Y")
    try: pd.cycles.is_portal = True
    except Exception: pd.is_portal = True
SKY = {}                                                         # filled below, once the sky's radiance is known
SHUT["window"] = box("shutter_window", (RW + 0.27, (WY0 + WY1) / 2, 1.6), (0.02, WY1 - WY0 + 0.12, 1.55), black, BG)
desk = bpy.data.objects["desk"]
print("OPENINGS", {k: (round(v - OW / 2, 2), round(v + OW / 2, 2)) for k, v in OPEN.items()}, "z", Z0, Z1, "wall y", round(Y, 3), "x", round(X0, 2), round(X1, 2))

# ---------- white balance per layer: the colour of the daylight that comes in through that layer's opening (irradiance on the opening,
# from the HDRI as it is turned), divided out at the same luminance. A grey card lit by any one layer reads neutral.
env, bgn, WN, WL = NS["env"], NS["bgn"], NS["WN"], NS["WL"]
wbn = WN.new("ShaderNodeMixRGB"); wbn.blend_type = "MULTIPLY"; wbn.inputs[0].default_value = 1.0
WL.new(env.outputs["Color"], wbn.inputs[1]); WL.new(wbn.outputs[0], bgn.inputs["Color"])
im = env.image; Wd, Hd = im.size; px = np.empty(Wd * Hd * 4, np.float32); im.pixels.foreach_get(px); px = px.reshape(Hd, Wd, 4)[..., :3]
el = ((np.arange(Hd) + 0.5) / Hd - 0.5) * math.pi; ph = (0.5 - (np.arange(Wd) + 0.5) / Wd) * 2 * math.pi - math.radians(float(os.environ.get("HDRI_ROT", "0")))
ce, se = np.cos(el)[:, None], np.sin(el)[:, None]; dx, dy = ce * np.cos(ph)[None, :], ce * np.sin(ph)[None, :]
def wb_gain(w):
    w = np.clip(w, 0, None) * ce; c = (px * w[..., None]).sum((0, 1)) / w.sum(); y = c @ [0.2126, 0.7152, 0.0722]
    return tuple(float(v) for v in (y / c)), c
GAIN = {"window": wb_gain(dx)}                                   # light coming in along -x (through the right wall)
GAIN["front (HDRI horizon, not used)"] = wb_gain(-dy)
# Look render, proof 12: through a 1 m opening the room sees mostly the HDRI's horizon behind the camera, autumn trees: the front light came in
# 6 x dimmer than the sky and orange (wall R/B 2.9). So each opening is filled with what a window onto open overcast sky is: a uniform white
# panel at the sky's mean radiance (upper half of the HDRI, as the window layer's light). The black shutter behind it stays closed.
up = el[:, None] > 0; wq = np.broadcast_to(ce, up.shape) * up; L_SKY = float(((px @ [0.2126, 0.7152, 0.0722]) * wq).sum() / (wq.sum() * Wd)) * NS["HDRI_S"]
for nm, x in OPEN.items():
    ld = bpy.data.lights.new("sky_" + nm, "AREA"); ld.shape = "RECTANGLE"; ld.size, ld.size_y = OW, Z1 - Z0; ld.color = (1, 1, 1)
    ld.energy = L_SKY * math.pi * OW * (Z1 - Z0)                 # Cycles: radiance of an area light = power / (pi x area)
    lo = bpy.data.objects.new("sky_" + nm, ld); scene.collection.objects.link(lo); lo.location = (x, Y - T / 2 - 0.005, (Z0 + Z1) / 2)
    lo.rotation_mode = "QUATERNION"; lo.rotation_quaternion = Vector((0, 1, 0)).to_track_quat("-Z", "Y"); lo.visible_camera = False; lo.hide_render = True
    SKY[nm] = lo
print("SKY radiance %.3f, panel power %.2f W each" % (L_SKY, L_SKY * math.pi * OW * (Z1 - Z0)))
for k, (g, c) in GAIN.items(): print("WB", k, "light colour", np.round(c / (c @ [0.2126, 0.7152, 0.0722]), 3), "gain", np.round(g, 3))

# ---------- render
scene.cycles.filter_width = float(os.environ.get("FILTER", "1.2"))
FULL = int(os.environ.get("PCT", "100")); P_PCT = int(os.environ.get("P_PCT", "50")); P_S = int(os.environ.get("P_SAMPLES", "32"))
def body(on):                                                    # the stand-in and the desk: in the person pass only
    for o in DUMMY: o.visible_shadow = o.visible_diffuse = o.visible_glossy = o.visible_transmission = on
    desk.hide_render = not on
def layer(nm):
    SHUT["window"].hide_render = (nm == "window")                 # the openings behind the camera stay shut: their light is the panel
    for k, o in SKY.items(): o.hide_render = (k != nm)
    NS["sky"](nm == "window"); NS["lamp"](nm == "lamp")
    if nm == "window": wbn.inputs[2].default_value = (*GAIN["window"][0], 1)
def go(path, pct, samples, denoise=True):
    scene.render.resolution_percentage = pct; scene.cycles.samples = samples; scene.cycles.use_denoising = denoise
    t0 = time.time(); NS["render"](path); print("TIME %s %.1f s (%d %%, %d samples)" % (os.path.basename(path), time.time() - t0, pct, samples), flush=True)
def three(nm, black=False):
    layer(nm)
    pct, s, dn = (25, 1, False) if black else (FULL, SAMPLES, True)
    NS["show"](True, False, False); body(False); scene.render.film_transparent = False; go(os.path.join(OUT, f"bg_{nm}.exr"), pct, s, dn)
    if os.environ.get("LOOK") == "1": return
    NS["show"](False, True, False); scene.render.film_transparent = True; go(os.path.join(OUT, f"fg_{nm}.exr"), pct, s, dn)
    NS["show"](False, False, True); body(True); go(os.path.join(OUT, f"person_{nm}.exr"), 25 if black else P_PCT, 1 if black else P_S, dn); body(False)
if os.environ.get("DRY") == "1":
    print("DRY lights on:", [o.name for o in scene.objects if o.type == "LIGHT" and not o.hide_render]); sys.exit(0)
ONLY = [x for x in os.environ.get("ONLY", "front,window,lamp,front_left,front_right,black,plant").split(",") if x]
for nm in ONLY:
    if nm in OPEN or nm in ("window", "lamp"): three(nm)
    elif nm == "black":
        for b_ in ("ambient", "key"): three(b_, black=True)
    elif nm == "plant" and os.environ.get("LOOK") != "1":            # where the tree is in the picture
        layer("front"); NS["show"](False, False, False); body(False); scene.render.film_transparent = True
        for o in G["PLANT"]: o.visible_camera = True
        go(os.path.join(OUT, "plant.exr"), FULL, 16)
        for o in G["PLANT"]: o.visible_camera = False
print("PROOF12-END", flush=True)
