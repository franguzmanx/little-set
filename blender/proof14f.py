"""Quick 720p proofs of F. Five RGB illumination tests are also saved for local photometry."""
import math
import runpy
from pathlib import Path
import bpy

e=runpy.run_path(str(Path(__file__).with_name("proof14e.py")))
c,d,g,p,b=(e[n] for n in ("c","d","g","p","b"))
wall=p["wall"]
def blend_input(material,input_name,constant,amount):
    tree=material.node_tree
    socket=b["principled"](material).inputs[input_name]
    node=tree.nodes.new("ShaderNodeMixRGB")
    node.inputs[0].default_value=amount
    if socket.is_linked:tree.links.new(socket.links[0].from_socket,node.inputs[1])
    else:node.inputs[1].default_value=socket.default_value
    node.inputs[2].default_value=(*constant,1)
    tree.links.new(node.outputs[0],socket)

# A coat of paint fills most of the scan relief; wall irradiance is still evaluated by Cycles.
blend_input(wall,"Base Color",(.49,.48,.465),.50)
for node in wall.node_tree.nodes:
    if node.type in ("BUMP","NORMAL_MAP"):
        node.inputs["Strength"].default_value*=.48

# Oil brings down the diffuse reflectance of the timber without changing the exposure.
def dark_floor():
    for mat in c["palette"]:
        c["tint"](mat,(.32,.35,.39))
        b["satin"](mat,.56,.79,.23)

# A recessed rear stretcher behind the front feet interrupts the through-light
# close to the floor. The original front clearance, silhouette and feet remain visible.
base=bpy.data.objects["sb_bottom"]
(x0,x1),(y0,y1),(z0,z1)=b["boundaries"]([base])
timber=g["mat"]("oiled rear stretcher",(.098,.064,.040),.78)
g["box"]("rear lower rail",((x0+x1)/2,y1-.075,z0-.043),(x1-x0-.24,.055,.086),timber,c["bg"],.002)
for obj in g["PLANT"]:
    for slot in obj.material_slots:
        material=slot.material
        if material and "leaves" in material.name and not material.get("oak_F"):
            c["tint"](material,(.56,.63,.55))
            tree=material.node_tree
            for trans in [n for n in tree.nodes if n.type=="BSDF_TRANSLUCENT"]:
                inp=trans.inputs["Color"]
                old=inp.links[0].from_socket if inp.is_linked else tuple(inp.default_value)[:3]
                tree.links.new(c["combine"](material,old,(.58,.62,.54),"MULTIPLY"),inp)
            material["oak_F"]=True

# Keep the third scan and choose a calmer strip. Match the oil tone and
# orient its grain with the centre front, without repeating the centre figure.
right=e["doors"][2]
mat=right.material_slots[0].material
blend_input(mat,"Base Color",(.42,.28,.171),.30)
for corner in right.data.uv_layers["cut sheet"].data:
    u,v=corner.uv;corner.uv=(.52+.78*(u-.5),.25+.76*(v-.52))
cap=e["cap"].material_slots[0].material
brushed=c["noise_output"](cap,(5,53,7),3)
grain=d["mask_range"](cap,brushed,.25,.72,.02,.48)
d["overlay"](cap,"Roughness",grain,(.23,)*3)
c["relief"](cap,brushed,.0006,.27)

# With the same flux, a smaller front source projects a more defined tree/rail shadow.
for name,scale in (("front",.76),("front_left",.85),("front_right",.85)):
    panel=p["SKY"][name].data;panel.size*=scale;panel.size_y*=scale

# Upper diffuser rests inside the shade. The lower opening still lights the sideboard directly.
room=d["room"]
bpy.ops.mesh.primitive_circle_add(vertices=96,radius=room["SHT"]-.002,fill_type="NGON",
                                  location=(room["LX"],room["LY"],room["SZ1"]-.021))
disk=bpy.context.object;disk.name="upper fabric diffuser";disk.rotation_euler.y=math.radians(4)
m=g["mat"]("cream diffuser",(.82,.77,.67),.92);t=m.node_tree
mix=t.nodes.new("ShaderNodeMixShader");mix.inputs[0].default_value=.72
through=t.nodes.new("ShaderNodeBsdfTranslucent");through.inputs[0].default_value=(.92,.88,.80,1)
t.links.new(b["principled"](m).outputs[0],mix.inputs[1]);t.links.new(through.outputs[0],mix.inputs[2])
t.links.new(mix.outputs[0],t.nodes.get("Material Output").inputs["Surface"])
g["finish"](disk,m,c["bg"])
def render(variant):
    for name in e["states"]:d["state_preview"](name,variant,left_share=0)
    # This second framing is a measurement viewport only. It covers the calibrated
    # webcam rays at the three sampled pitches, without changing the E camera in the set.
    cam=b["cam"];cam.rotation_euler.x=math.radians(96)
    original_lens=cam.data.lens;cam.data.lens=cam.data.sensor_width/(2*math.tan(math.radians(40)))
    cam.data.dof.aperture_fstop*=cam.data.lens/original_lens
    for panel in p["SKY"].values():
        panel.data.color=(1,1,1);panel.data.energy=b["base_power"]
    lamp=room["BULB"].data;lamp.energy=d["power"];lamp.color=tuple(d["lamp_rgb"])
    for name in ("front","front_left","front_right","window","lamp"):
        p["layer"](name)
        p["go"](str(b["dst"]/("meter-"+name+".exr")),100,24)
if __name__=="__main__":
    dark_floor()
    render("F")
