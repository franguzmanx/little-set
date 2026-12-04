"""Oak Room daylight preview. blender -b -P blender/proof14_preview.py -- OUTPUT 24
Uses proof 13's room and camera. Writes only single RGB daylight views at webcam size.
"""
import json
import math
import random
import runpy
import time
from pathlib import Path

import bpy
from bpy_extras.object_utils import world_to_camera_view
from mathutils import Vector

room = runpy.run_path(str(Path(__file__).with_name("proof13.py")))
g, p, ns = room["G"], room["P"], room["NS"]
scene, bg = room["scene"], room["BG"]
assert scene.cycles.device == "GPU", "GPU required"
dst = Path(room["OUT"])
rng = random.Random(14)
cam = scene.camera
r = scene.render
r.resolution_x, r.resolution_y, r.resolution_percentage = 1280, 720, 100
cam.data.lens = cam.data.sensor_width / (2 * math.tan(math.radians(29)))
cam.data.shift_x = cam.data.shift_y = 0
scene.cycles.samples = room["SAMPLES"]
r.image_settings.file_format, r.image_settings.color_mode, r.image_settings.color_depth = "PNG", "RGB", "8"
scene.view_settings.exposure = 0
ns["show"](True, False, False)
room["body"](False)
r.film_transparent = False
room["layer"]("window")
ns["bgn"].inputs["Strength"].default_value = 4.5 * ns["HDRI_S"]
front = p["SKY"]["front"]
front.hide_render = False
base_power = front.data.energy
front.data.energy = 41.5 * base_power

def boundaries(objects):
    bpy.context.view_layer.update()
    vs = [o.matrix_world @ Vector(c) for o in objects for c in o.bound_box]
    return [[min(v[i] for v in vs), max(v[i] for v in vs)] for i in range(3)]

def shot(name, pitch):
    cam.rotation_euler.x = math.radians(90+pitch)
    bpy.context.view_layer.update()
    coords={}
    for k, pt in anchors.items():
        v=world_to_camera_view(scene,cam,Vector(pt))
        coords[k]=[round(v.x*r.resolution_x),round((1-v.y)*r.resolution_y)]
    r.filepath=str(dst / (name+".png"))
    start=time.monotonic()
    bpy.ops.render.render(write_still=True)
    stats[name]={"anchors":coords,"pitch":pitch,"seconds":round(time.monotonic()-start,2)}
    print("PREVIEW",name,stats[name]["seconds"],flush=True)

def principled(m):
    return next(n for n in m.node_tree.nodes if n.type=="BSDF_PRINCIPLED")

def satin(m, low, high, spec=.32):
    t=m.node_tree
    bs=principled(m)
    rough=bs.inputs["Roughness"]
    if rough.is_linked:
        src=rough.links[0].from_socket
        remap=t.nodes.new("ShaderNodeMapRange")
        remap.inputs["To Min"].default_value=low
        remap.inputs["To Max"].default_value=high
        t.links.new(src,remap.inputs["Value"])
        t.links.new(remap.outputs[0],rough)
    else:
        rough.default_value=(low+high)/2
    bs.inputs["Specular IOR Level"].default_value=spec
    bs.inputs["Coat Weight"].default_value=0

def pores(m, scale, depth):
    t=m.node_tree
    bs=principled(m)
    coord=t.nodes.new("ShaderNodeTexCoord")
    n=t.nodes.new("ShaderNodeTexNoise")
    n.inputs["Scale"].default_value=scale
    n.inputs["Detail"].default_value=2
    t.links.new(coord.outputs["Object"],n.inputs[0])
    bump=t.nodes.new("ShaderNodeBump")
    bump.inputs["Distance"].default_value=depth
    bump.inputs["Strength"].default_value=.30
    t.links.new(n.outputs[0],bump.inputs["Height"])
    if bs.inputs["Normal"].is_linked:
        t.links.new(bs.inputs["Normal"].links[0].from_socket,bump.inputs["Normal"])
    t.links.new(bump.outputs[0],bs.inputs["Normal"])

def materials(objects):
    return {s.material for o in objects for s in o.material_slots if s.material}

xold,y = room["PX"],room["PY"]
x=xold-.085
cabinet_edge=g["SX"]-g["SW"]/2
top=g["ST"]
anchors={"lamp":(room["LX"],room["LY"],top+.33),"plant":(g["VX"],g["VY"],top+.16),
         "tree":(xold,y,1.62),"soil":(xold,y,.39),"foot":(xold,y,.08),
         "legs":(cabinet_edge+.14,g["YF"],.10),"door":(-.43,g["YF"],.55),
         "print":(g["SX"]+.65,g["WF"]-.12,top+.60),"books":(g["BKX"],g["SY"],top+.05),
         "curtain":(g["CX"],g["CY1"]-.62,2.0),
         "wall":(.2,g["WF"],2.17),"floor":(.65,g["WF"]-.80,0)}
stats={}
if __name__ == "__main__":
    shot("control",0)

# Keep the tree's crown, rotation and height. Move the foot just clear of the case.
old_pot=[o for o in room["tree_objs"] if o.type=="MESH"]
for o in old_pot:
    room["kill"](o)
saucer_mat=g["mat"]("unglazed foot ring",(.50,.445,.35),.78)
saucer=g["lathe"]("ivory saucer",[(.129,0),(.139,.002),(.167,.005),(.196,.019),
        (.197,.022),(.193,.025),(.185,.021),(.155,.012),(.126,.010),(.04,.010)],
        (x,y,0),saucer_mat,bg)
pot=room["on"]("planter_pot_clay",x,y,.010,scale=1.47,rot=18)
pot_root=pot[0].parent
pot_root.scale.z*=1.14
bpy.context.view_layer.update()
pot_bounds=boundaries(pot)
pot_top=pot_bounds[2][1]
for m in materials(pot):
    t=m.node_tree
    bs=principled(m)
    # Limewash reuses the scan's chipped lip, pores and wear while retaining the ivory palette.
    src=bs.inputs["Base Color"].links[0].from_socket
    ramp=t.nodes.new("ShaderNodeValToRGB")
    ramp.color_ramp.elements[0].position=.045
    ramp.color_ramp.elements[0].color=(.33,.28,.207,1)
    ramp.color_ramp.elements[1].position=.42
    ramp.color_ramp.elements[1].color=(.67,.615,.506,1)
    t.links.new(src,ramp.inputs[0])
    t.links.new(ramp.outputs[0],bs.inputs["Base Color"])
    satin(m,.65,.92)

# Fit soil to the irregular inner circumference at its actual fill level.
soil_z=pot_top-.023
surface=pot[0].evaluated_get(bpy.context.evaluated_depsgraph_get())
inv=surface.matrix_world.inverted()
origin=Vector((x,y,soil_z))
radii=[]
for i in range(100):
    a=2*math.pi*i/100
    d=Vector((math.cos(a),math.sin(a),0))
    hit,point,_,_=surface.ray_cast(inv@origin,(inv.to_3x3()@d).normalized())
    assert hit, "Open pot interior at soil level"
    radii.append((surface.matrix_world@point-origin).length+.0008)
soilmat=g["mat"]("potting mix",(.064,.038,.018),.95)
g["worn"](soilmat,rough=.07,tone=.50,bump=.3,scale=180)
vs=[(x,y,soil_z+.003)]
faces=[]
for ring in range(1,8):
    for i,rad in enumerate(radii):
        a=2*math.pi*i/len(radii)
        t=ring/7
        vs.append((x+t*rad*math.cos(a),y+t*rad*math.sin(a),
                   soil_z+.003*(1-t)+rng.uniform(-.0018,.0018)*(1-t)))
        k=1+(ring-1)*100
        n=(i+1)%100
        faces.append((0,k+i,k+n) if ring==1 else (k+i-100,k+i,k+n,k+n-100))
me=bpy.data.meshes.new("soil surface")
me.from_pydata(vs,[],faces)
soil=bpy.data.objects.new("soil surface",me)
scene.collection.objects.link(soil)
g["finish"](soil,soilmat,bg,smooth=True)
chips=g["mat"]("small bark fragments",(.105,.063,.028),.91)
for i in range(34):
    a=rng.uniform(0,2*math.pi)
    rad=.14*math.sqrt(rng.random())
    o=g["box"]("mulch",(x+rad*math.cos(a),y+rad*math.sin(a),soil_z+.003),
               (rng.uniform(.006,.014),rng.uniform(.003,.006),.0025),chips,bg,.0008)
    o.rotation_euler.z=a
tree_root=g["PLANT"][0].parent
tree_root.location.x+=x-xold
foot_z=boundaries(g["PLANT"])[2][0]
tree_root.location.z+=soil_z-.02-foot_z
anchors.update(soil=(x,y,soil_z),foot=(x,y,.085))
tree_foot=g["low_point"](g["PLANT"])
pot_right=max((o.matrix_world@v.co).x for o in pot for v in o.data.vertices)
gap=cabinet_edge-max(pot_right,boundaries([saucer])[0][1])
assert gap>.02, "Pot clearance below 20 mm"
stats["contact"]={"pot_to_cabinet_min_x_m":round(gap,4),"soil_below_top_m":.023,
                  "trunk_below_soil_m":round(soil_z-boundaries(g["PLANT"])[2][0],4),
                  "trunk_xy_offset_m":round(math.dist(tree_foot,(x,y)),4)}

# The scanned succulent uses one shared atlas. Roughen only the ceramic mesh.
for m in materials(room["LB"]):
    satin(m,.56,.79,.26)
    pores(m,210,.0004)
for o in room["PLANT13"]:
    if not o.name.startswith("potted_plant_04_pot"):continue
    for slot in o.material_slots:
        m=slot.material.copy()
        slot.material=m
        satin(m,.65,.88,.25)
        pores(m,240,.00032)
linen=room["linen13"]
principled(linen).inputs["Sheen Weight"].default_value=.12

# Map physical sheets of veneer to the existing doors, end panels and cap.
# A long pore follows the board across its front and turns down its edge.
oak=p["G"]["oak_h"].copy()
oak.name="cut oak veneer"
nodes,link=oak.node_tree.nodes,oak.node_tree.links.new
uv=nodes.new("ShaderNodeUVMap")
uv.uv_map="cut sheet"
for node in nodes:
    if node.type=="TEX_IMAGE":
        node.projection="FLAT"
        link(uv.outputs[0],node.inputs["Vector"])
image=next(n for n in nodes if n.type=="TEX_IMAGE" and "diff" in n.image.filepath)
bs=principled(oak)
bump=nodes.new("ShaderNodeBump")
bump.inputs["Distance"].default_value=.00042
bump.inputs["Strength"].default_value=.18
link(image.outputs["Color"],bump.inputs["Height"])
if bs.inputs["Normal"].is_linked:link(bs.inputs["Normal"].links[0].from_socket,bump.inputs["Normal"])
link(bump.outputs[0],bs.inputs["Normal"])
satin(oak,.40,.73)
case=sorted([o for o in bg if o.name.startswith(("sb_top","sb_bottom","sb_door","sb_side"))],key=lambda o:o.name)
for idx,o in enumerate(case):
    o.material_slots[0].material=oak
    mesh=o.data
    sheet=mesh.uv_layers.new(name="cut sheet")
    mesh.uv_layers.active=sheet
    for polygon in mesh.polygons:
        normal=polygon.normal
        for i in polygon.loop_indices:
            v=mesh.vertices[mesh.loops[i].vertex_index].co
            if o.name.startswith("sb_side"):
                across,along=(v.y if abs(normal.x)>.5 else v.x),v.z
            elif abs(normal.z)>.5:
                across,along=v.y,v.x
            else:
                across,along=v.z,(v.x if abs(normal.y)>.5 else v.y)
            sheet.data[i].uv=(.127*idx+across/.91,.177*idx+along/1.75)
    weighted=o.modifiers.new("flat panel normals","WEIGHTED_NORMAL")
    weighted.keep_sharp=True

# A portion of the same daylight falls from camera left. The total panel power stays fixed.
front.data.energy=32.5*base_power
left=p["SKY"]["front_left"]
left.hide_render=False
left.data.energy=9*base_power
cam.data.dof.aperture_fstop=19
if __name__ == "__main__":
    shot("oak",0)
    (dst/"oak.json").write_text(json.dumps(stats,indent=2))
