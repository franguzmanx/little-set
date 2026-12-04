"""Render RGB webcam previews only. Blender -b -P blender/proof14d.py -- OUT 24
The optional --states path supplies the same states dictionary as the installed set.
"""
import json
import math
from pathlib import Path
import runpy
import sys

import bpy
import numpy as np
from mathutils import Vector

here=Path(__file__).resolve().parent
sys.path.insert(0,str(here))
import light_states as lights

c=runpy.run_path(str(here/"proof14c.py"))
b,room,g,p=c["b"],c["room"],c["g"],c["p"]
scene=b["scene"]
nodes=bpy.data.objects
states_file=Path(sys.argv[sys.argv.index("--states")+1]) if "--states" in sys.argv else here.parent/"places/b12_it13/set.json"
states=json.loads(states_file.read_text())["states"]
front_mass=b["base_power"]
lamp=room["BULB"].data
lamp_rgb=np.array(lamp.color)
power=lamp.energy
white_window=np.array(p["GAIN"]["window"][0])

def lamp_or_panel(data,rgb,power):
    # Blender RGB light colors max out at one. Keep scene-linear energy invariant.
    peak=max(rgb)
    data.color=tuple(rgb/peak)
    data.energy=float(peak*power)

def state_preview(name,variant,left_share=9/41.5):
    s=states[name]
    wb=1/lights.kelvin(s.get("camera",{}).get("kelvin",6500))
    window=s.get("window",{})
    window_on=window.get("level",0)>0
    p["SHUT"]["window"].hide_render=window_on
    b["ns"]["bgn"].inputs["Strength"].default_value=window.get("level",0)*b["ns"]["HDRI_S"]
    p["wbn"].inputs[2].default_value=(*tuple(white_window*lights.kelvin(window.get("kelvin",6500))*wb),1)
    # The C room's front window is split between the original center/left openings.
    # An explicit side fixture remains an additional source at its own temperature.
    radiance={key:np.zeros(3) for key in p["SKY"]}
    for key in radiance:
        if key not in s:continue
        rgb=s[key]["level"]*lights.kelvin(s[key]["kelvin"])*wb
        if key=="front":
            radiance["front"]+=rgb*(1-left_share)
            radiance["front_left"]+=rgb*left_share
        else:radiance[key]+=rgb
    for key,obj in p["SKY"].items():
        obj.hide_render=not np.any(radiance[key])
        if not obj.hide_render:lamp_or_panel(obj.data,radiance[key],front_mass)
    lamp_state=s.get("lamp",{})
    room["BULB"].hide_render=not bool(lamp_state.get("level",0))
    if not room["BULB"].hide_render:
        rgb=lamp_rgb*lights.tint("lamp",lamp_state["kelvin"])*wb
        lamp_or_panel(lamp,rgb,lamp_state["level"]*power)
    b["shot"](variant+"-"+name.replace(" ","-"),0)

if __name__=="__main__" and "--d-only" not in sys.argv:
    for state in states: state_preview(state,"C")

def noise(mat,scale,detail=2):
    return c["noise_output"](mat,scale,detail)

def arithmetic(mat,op,a,z):
    t=mat.node_tree
    m=t.nodes.new("ShaderNodeMath");m.operation=op
    for inp,value in zip(m.inputs,(a,z)):
        if isinstance(value,bpy.types.NodeSocket):t.links.new(value,inp)
        else:inp.default_value=value
    return m.outputs[0]

def mask_range(mat,src,a,z,out0=0,out1=1):
    t=mat.node_tree
    m=t.nodes.new("ShaderNodeMapRange");m.interpolation_type="SMOOTHERSTEP"
    for key,value in [("From Min",a),("From Max",z),("To Min",out0),("To Max",out1)]:
        m.inputs[key].default_value=value
    t.links.new(src,m.inputs["Value"])
    return m.outputs[0]

def channels(mat,output):
    t=mat.node_tree
    co=t.nodes.new("ShaderNodeTexCoord")
    xyz=t.nodes.new("ShaderNodeSeparateXYZ")
    t.links.new(co.outputs[output],xyz.inputs[0])
    return xyz.outputs

def overlay(mat,input_name,mask,value):
    t=mat.node_tree
    inp=b["principled"](mat).inputs[input_name]
    mix=t.nodes.new("ShaderNodeMixRGB")
    if inp.is_linked:t.links.new(inp.links[0].from_socket,mix.inputs[1])
    elif input_name=="Base Color":mix.inputs[1].default_value=inp.default_value
    else:mix.inputs[1].default_value=(inp.default_value,)*3+(1,)
    mix.inputs[2].default_value=(*value,1)
    t.links.new(mask,mix.inputs[0]);t.links.new(mix.outputs[0],inp)

# Low-relief roller laps on the existing plaster. Leave the middle of the room quieter.
wall=p["wall"]
c["tint"](wall,c["ramp"](wall,noise(wall,(6.4,3,1.8),3),(.853,.859,.870),(1,.998,.989),.28,.72))
c["relief"](wall,noise(wall,(122,145,106),2),.0011,.38)
# Real trim throws a narrow shadow where its top bead overhangs the wooden back.
for key in ("baseboard","baseboard_r"):
    sk=nodes[key];sk_material=sk.material_slots[0].material
    x,y,z=sk.location
    back=key=="baseboard"
    dim=sk.dimensions
    lip=(dim.x,.034,.011) if back else (.034,dim.y,.011)
    # A narrow back strip bridges the cap to the body, leaving a small physical reveal.
    bridge=(dim.x,.009,.006) if back else (.009,dim.y,.006)
    g["box"]("skirting backing",(x if back else x+.002,y+.002 if back else y,z+dim.z/2+.002),
             bridge,sk_material,c["bg"],.001)
    g["box"]("painted skirting bead",(x if back else x-.006,y-.006 if back else y,z+dim.z/2+.009),
             lip,sk_material,c["bg"],.0028)

# A partly wiped surface retains more dust at the back, while low-contact wood keeps its finish.
cap=nodes["sb_top"]
cap_mat=cap.material_slots[0].material.copy();cap.material_slots[0].material=cap_mat
co=channels(cap_mat,"Generated")
dust=arithmetic(cap_mat,"MULTIPLY",mask_range(cap_mat,co["Y"],.08,.92,.08,.36),
                mask_range(cap_mat,noise(cap_mat,(20,65,18),3),.28,.72,.15,.95))
dust=arithmetic(cap_mat,"MULTIPLY",dust,mask_range(cap_mat,co["Z"],.72,.99))
overlay(cap_mat,"Base Color",dust,(.52,.43,.33))
overlay(cap_mat,"Roughness",dust,(.88,)*3)

for i,door in enumerate(c["doors"]):
    mat=door.material_slots[0].material
    u=channels(mat,"Generated")
    # Thumb pads near push-latch height. Changes to varnish roughness do most of the work.
    def pad(axis,center,radius):
        dx=arithmetic(mat,"SUBTRACT",axis,center)
        return arithmetic(mat,"DIVIDE",dx,radius)
    x=pad(u["X"],[.81,.14,.84][i],.044)
    z=pad(u["Z"],[.86,.89,.87][i],.048)
    d=arithmetic(mat,"ADD",arithmetic(mat,"MULTIPLY",x,x),arithmetic(mat,"MULTIPLY",z,z))
    smudge=arithmetic(mat,"MULTIPLY",mask_range(mat,d,.05,1.30,.63,0),noise(mat,(60,60,105),2))
    smudge=arithmetic(mat,"MULTIPLY",smudge,mask_range(mat,u["Y"],0,.15,1,0))
    overlay(mat,"Roughness",smudge,(.23,)*3)
    overlay(mat,"Base Color",arithmetic(mat,"MULTIPLY",smudge,.16),(.20,.12,.065))
    # Small worn sections on the top arris beside the push points.
    span=mask_range(mat,arithmetic(mat,"ABSOLUTE",arithmetic(mat,"SUBTRACT",u["X"],[.81,.14,.84][i]),0),.005,.07,1,0)
    edge=mask_range(mat,u["Z"],.989,.999,0,1)
    nick=arithmetic(mat,"MULTIPLY",arithmetic(mat,"MULTIPLY",span,edge),noise(mat,(150,85,80)))
    overlay(mat,"Base Color",nick,(.68,.47,.28))

# Light punctuated scuffs at the corners that see handling, not along the entire spine.
for book in c["bg"]:
    if book.type!="MESH" or not book.parent or not book.parent.name.startswith("book_root"):continue
    for slot in book.material_slots:
        mat=slot.material
        if not mat or not mat.use_nodes or not any(n.type=="BSDF_PRINCIPLED" for n in mat.node_tree.nodes):continue
        u=channels(mat,"Generated")
        span=np.ptp(np.array(book.bound_box),axis=0)
        ends=[]
        for socket,width in zip(u,span):
            edge=arithmetic(mat,"MINIMUM",socket,arithmetic(mat,"SUBTRACT",1,socket))
            ends.append(arithmetic(mat,"MULTIPLY",edge,width))
        # Local Y and Z span the book cover. X is cover thickness.
        corner=arithmetic(mat,"ADD",ends[1],ends[2])
        corner=mask_range(mat,corner,.003,.025,.96,0)
        edge=mask_range(mat,ends[0],.0005,.0045,1,.45)
        mask=arithmetic(mat,"MULTIPLY",corner,edge)
        broken=mask_range(mat,noise(mat,(145,170,90),2),.28,.67,.28,1)
        mask=arithmetic(mat,"MULTIPLY",mask,broken)
        overlay(mat,"Base Color",mask,(.71,.60,.43))
        overlay(mat,"Roughness",mask,(.93,)*3)

# The top hardback has a bent front corner and a folded paper marker.
book=next(o for o in c["bg"] if o.name.startswith("book_hardcover_01_cover87") and o.parent)
coordinates=book.parent.matrix_world.inverted() @ book.matrix_world
local_from_parent=coordinates.inverted_safe()
positions=[coordinates @ v.co for v in book.data.vertices]
xmin,ymin,zmin=np.min(np.asarray(positions),axis=0)
xmax,ymax,zmax=np.max(np.asarray(positions),axis=0)
for vertex,pos in zip(book.data.vertices,positions):
    width=max(0,1-(xmax-pos.x)/.034)
    depth=max(0,1-(pos.y-ymin)/.044)
    slab=max(0,(pos.z-zmax+.010)/.010)
    pos.z+=.0048*width*depth*slab
    vertex.co=local_from_parent @ pos
paper=g["mat"]("faded paper marker",(.52,.32,.17),.92)
xc=xmin+(xmax-xmin)*.39
rows=[(ymin+.015,zmin+.017,0),(ymin-.002,zmin+.016,0),(ymin-.013,zmin+.011,.002),
      (ymin-.019,zmin-.006,.003),(ymin-.018,zmin-.014,.004)]
verts=[]
for y,z,shift in rows:
    for side in (-1,1):
        local=Vector((xc+side*.010+shift,y,z+(.002 if side>0 else 0)))
        verts.append(tuple(book.parent.matrix_world @ local))
mesh=bpy.data.meshes.new("paper marker");mesh.from_pydata(verts,[],[(i,i+1,i+3,i+2) for i in range(0,8,2)]);mesh.update()
marker=bpy.data.objects.new("folded paper marker",mesh);scene.collection.objects.link(marker)
g["finish"](marker,paper,c["bg"],smooth=True)

# A folded hem remains sewn straight overall, with small local changes of thickness and tension.
old=nodes["shade overlap"]
material=old.data.materials[0]
room["kill"](old)
lo,hi=room["SZ0"],room["SZ1"]
coords=[]
for i in range(10):
    t=i/9
    a=-.98+.025*math.sin(6*t+.3)+.008*math.sin(14*t)
    radius=room["SHB"]*(1-t)+room["SHT"]*t+.0008
    coords.append((room["LX"]+radius*math.cos(a),room["LY"]+radius*math.sin(a),lo+.002+(hi-lo-.004)*t))
seam=g["cable"]("folded linen overlap",coords,.00135,material)
for i,point in enumerate(seam.data.splines[0].bezier_points):
    point.radius=.72+.23*math.sin(i*.85+.31)
# Vary transmitted light with fiber density as well as surface color. The bulb stays inside.
linen=room["linen13"]; t=linen.node_tree
mix=next(n for n in t.nodes if n.type=="MIX_SHADER")
t.links.new(mask_range(linen,c["weft"],.27,.74,.16,.24),mix.inputs[0])
liner=room["liner13"]
inner_mix=next(n for n in liner.node_tree.nodes if n.type=="MIX_SHADER")
inner_mix.inputs[0].default_value=.49
lamp.shadow_soft_size=.036
aggregate=c["aggregate"]
for i,mat in enumerate(aggregate.data.materials):
    color=b["principled"](mat).inputs["Base Color"].default_value
    for ch in range(3):color[ch]*=(.76,.79,.63,.56)[i]
vs=aggregate.data.vertices
for start in range(0,len(vs),6):
    poly=list(vs[start:start+6])
    center=sum((v.co.copy() for v in poly[:5]),poly[0].co.copy()*0)/5
    for v in poly:v.co=center+(v.co-center)*.81
if __name__=="__main__":
    for state in states: state_preview(state,"D")
    (b["dst"]/"states.json").write_text(json.dumps(b["stats"],indent=2))
