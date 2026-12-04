"""E webcam proofs: Blender -b -P blender/proof14e.py -- OUT 24 [--states recipes.json]."""
import json
import runpy
from pathlib import Path
import bpy
from mathutils import Matrix, Vector

d=runpy.run_path(str(Path(__file__).with_name("proof14d.py")))
c,b,g,p=d["c"],d["b"],d["g"],d["p"]
nodes=bpy.data.objects
assets=Path(g["ASSETS"])/"textures"
scans=["oak_veneer_03","oak_veneer_05","silver_oak_veneer_01"]
# Linear RGB means of the 2k scans. Retain the figure around three related oil finishes.
calibration=[
    ((.760,.599,.455),(.455,.304,.184),1.65),
    ((.395,.256,.165),(.418,.276,.162),1.95),
    ((.719,.519,.344),(.476,.327,.199),1.60),
]

def cut_oak(obj,index,cap=False):
    mat=bpy.data.materials.new(obj.name+" oiled veneer")
    mat.use_nodes=True
    obj.material_slots[0].material=mat
    t=mat.node_tree
    bs=b["principled"](mat)
    # These three one-metre scans run horizontally in the source image.
    uv=obj.data.uv_layers["cut sheet"]
    for face in obj.data.polygons:
        n=face.normal
        for loop in face.loop_indices:
            v=obj.data.vertices[obj.data.loops[loop].vertex_index].co
            along=v.x if abs(n.x)<.7 else v.y
            across=v.y if abs(n.z)>.7 else v.z
            uv.data[loop].uv=(.5+along*(.86 if cap else 1),(.45,.58,.52)[index]+across)
    uvnode=t.nodes.new("ShaderNodeUVMap")
    uvnode.uv_map=uv.name
    def image(name):
        im=t.nodes.new("ShaderNodeTexImage")
        im.image=bpy.data.images.load(str(assets/scans[index]/(name+".jpg")),check_existing=True)
        if name!="diff":im.image.colorspace_settings.name="Non-Color"
        t.links.new(uvnode.outputs[0],im.inputs["Vector"])
        return im.outputs["Color"]
    mean,target,gain=calibration[index]
    grey=t.nodes.new("ShaderNodeRGBToBW");t.links.new(image("diff"),grey.inputs[0])
    # Vary the finish using the actual grain. Keep a dark pore brown under pale oil.
    luminance=sum(k*v for k,v in zip((.2126,.7152,.0722),mean))
    light=d["arithmetic"](mat,"DIVIDE",grey.outputs[0],luminance)
    delta=d["arithmetic"](mat,"SUBTRACT",light,1)
    factor=d["arithmetic"](mat,"ADD",1,d["arithmetic"](mat,"MULTIPLY",gain,delta))
    wood=t.nodes.new("ShaderNodeVectorMath");wood.operation="SCALE"
    wood.inputs[0].default_value=target;t.links.new(factor,wood.inputs["Scale"])
    t.links.new(wood.outputs["Vector"],bs.inputs["Base Color"])
    channels=t.nodes.new("ShaderNodeSeparateColor");t.links.new(image("arm"),channels.inputs[0])
    rough=d["mask_range"](mat,channels.outputs["Green"],.28,.86,.27 if cap else .37,.63 if cap else .74)
    t.links.new(rough,bs.inputs["Roughness"])
    normal=t.nodes.new("ShaderNodeNormalMap")
    normal.uv_map=uv.name;normal.inputs["Strength"].default_value=.52
    t.links.new(image("nor"),normal.inputs["Color"]);t.links.new(normal.outputs[0],bs.inputs["Normal"])
    bs.inputs["Coat Weight"].default_value=.14 if cap else .075
    t.links.new(rough,bs.inputs["Coat Roughness"])
    c["wear"](mat,obj.dimensions,.65,(.60,.435,.27),.005)
    if cap:
        worn=d["mask_range"](mat,d["noise"](mat,(4,24,8),3),.28,.72,.04,.45)
        d["overlay"](mat,"Roughness",worn,(.75,)*3)
    else:
        # The latch is pushed just below the top edge. A palm polishes the finish.
        u=d["channels"](mat,"Generated")
        cx=(.83,.15,.85)[index]
        mul=d["arithmetic"]; remap=d["mask_range"]
        dx=mul(mat,"DIVIDE",mul(mat,"SUBTRACT",u["X"],cx),.065)
        dz=mul(mat,"DIVIDE",mul(mat,"SUBTRACT",u["Z"],.94),.085)
        dist=mul(mat,"ADD",mul(mat,"MULTIPLY",dx,dx),mul(mat,"MULTIPLY",dz,dz))
        thumb=mul(mat,"MULTIPLY",remap(mat,dist,.15,1.6,.68,0),d["noise"](mat,(55,40,92)))
        d["overlay"](mat,"Roughness",thumb,(.20,)*3)

def centre_origin(obj):
    center=sum((Vector(pt) for pt in obj.bound_box),Vector())/8
    world=obj.matrix_world.copy()
    obj.data.transform(Matrix.Translation(-center))
    obj.matrix_world=world @ Matrix.Translation(center)
    bpy.context.view_layer.update()

doors=c["doors"]
for obj in doors+[nodes["sb_top"]]:centre_origin(obj)
doors.sort(key=lambda obj:obj.location.x)
gaps=(.0055,.007)
left=g["SX"]-(sum(obj.dimensions.x for obj in doors)+sum(gaps))/2
for i,door in enumerate(doors):
    cut_oak(door,i)
    bevel=next(m for m in door.modifiers if m.type=="BEVEL")
    bevel.width=(.0035,.0045,.004)[i];bevel.segments=4;bevel.harden_normals=True
    width=door.dimensions.x
    door.location.x=left+width/2
    door.location.y-=(.001,.003,0)[i]
    door.rotation_euler.z+=(.0007,-.001,.0004)[i]
    left+=width+(gaps[i] if i<2 else 0)
bpy.context.view_layer.update()
limits=[b["boundaries"]([o])[0] for o in doors]
measured_gaps=[round(1000*(right[0]-left[1]),2) for left,right in zip(limits,limits[1:])]
assert all(4<gap<8 for gap in measured_gaps),measured_gaps
cap=nodes["sb_top"];cut_oak(cap,1,True)
next(m for m in cap.modifiers if m.type=="BEVEL").width=.0055
# Recess the carcass behind the doors. It remains visible obliquely in the reveals.
nodes["sb_inside"].location.y+=.012
wall=p["wall"]
paint=next((n for n in wall.node_tree.nodes if n.type=="MIX" and n.data_type=="RGBA"
            and abs(n.inputs["Factor"].default_value-.6)<1e-4),None)
if paint:paint.inputs["Factor"].default_value=.52
c["relief"](wall,c["noise_output"](wall,(80,65,100),3),.0018,.40)
# The original boxes have their transforms baked into mesh coordinates. Place
# the cap and backing at the actual upper edge, measured in room coordinates.
for obj in list(c["bg"]):
    if obj.name.startswith(("skirting backing","painted skirting bead")):d["room"]["kill"](obj)
backing=g["mat"]("recessed trim primer",(.28,.26,.23),.86)
for name in ("baseboard","baseboard_r"):
    skirt=nodes[name];bounds=b["boundaries"]([skirt])
    x,y=[sum(interval)/2 for interval in bounds[:2]];z=bounds[2][1]
    sx,sy,_=skirt.dimensions;back=name=="baseboard"
    g["box"]("skirting backing",(x if back else x+.003,y+.003 if back else y,z+.0025),
             (sx,.008,.005) if back else (.008,sy,.005),backing,c["bg"],.0008)
    g["box"]("painted skirting bead",(x if back else x-.004,y-.004 if back else y,z+.009),
             (sx,.029,.008) if back else (.029,sy,.008),skirt.material_slots[0].material,c["bg"],.0022)

glass=c["coating"].node_tree
next(n for n in glass.nodes if n.type=="MIX_SHADER").inputs[0].default_value=.0055
c["reflect"].inputs["Roughness"].default_value=.16

# Fixed off-camera rectangular sources. Their position and shape stay fixed across states.
for key,position,aim,dims in [
    ("front_left",(-2.55,1.50,2.35),(-.85,4.38,.94),(.86,1.35)),
    ("front_right",(1.52,1.83,2.23),(.85,4.38,1.0),(.72,1.30)),
]:
    obj=p["SKY"][key];obj.location=position
    obj.data.size,obj.data.size_y=dims
    obj.rotation_euler=(Vector(aim)-obj.location).to_track_quat("-Z","Y").to_euler()

states=d["states"]
def recipe(**fixtures):
    return {name:{"level":level,"kelvin":kelvin} for name,(level,kelvin) in fixtures.items()}
states["overcast"]=recipe(front=(32,6600),window=(3.4,7100))
states["day"]=recipe(front=(22,5700),front_left=(9,5250),window=(4.2,6800))
states["hard sun left"]=recipe(front_left=(16.8,5900),front=(6.3,6500),window=(1.7,7000))
states["hard sun right"]=recipe(front_right=(18,5650),front=(8,6700),window=(1.4,6900))
# Offset the frosted bulb towards the room within the socket clearance. A wider emitter
# softens the two openings, and the doubled linen hem carries less transmitted light.
bulb=d["room"]["BULB"]
for obj in (bulb,nodes["lamp13 bulb"]):
    obj.location.x+=.009;obj.location.y-=.012;obj.location.z+=.012
bulb.data.shadow_soft_size=.046
states["night"]["lamp"]["level"]=.76
states["blue hour"]["lamp"]["level"]=.76
rim=min((o for o in d["room"]["LAMP"] if o.name.startswith("lamp13 rim")),key=lambda o:o.location.z)
hem=g["mat"]("lower folded binding",(.43,.34,.23),.88)
rim.material_slots[0].material=hem
if __name__=="__main__":
    for name in states:
        d["state_preview"](name,"E",left_share=0)
    out=b["dst"]
    stats=b["stats"];stats["recipes"]=states;stats["door_gaps_mm"]=measured_gaps
    (out/"states.json").write_text(json.dumps(stats,indent=2))
