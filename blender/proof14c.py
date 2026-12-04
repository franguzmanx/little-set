"""Oak Room C. Run Blender headless with -- OUTPUT 24. One 1280 x 720 daylight still."""
import json
import math
from pathlib import Path
import random
import runpy

import bpy
from mathutils import Vector

b=runpy.run_path(str(Path(__file__).with_name("proof14_preview.py")))
room,g,p=b["room"],b["g"],b["p"]
scene,bg,top=b["scene"],b["bg"],b["top"]
rng=random.Random(1403)


def noise_output(mat, scale, detail=2):
    t=mat.node_tree
    co=t.nodes.new("ShaderNodeTexCoord")
    mp=t.nodes.new("ShaderNodeVectorMath")
    mp.operation="MULTIPLY"
    mp.inputs[1].default_value=scale
    t.links.new(co.outputs["Object"],mp.inputs[0])
    n=t.nodes.new("ShaderNodeTexNoise")
    n.inputs["Scale"].default_value=1
    n.inputs["Detail"].default_value=detail
    t.links.new(mp.outputs[0],n.inputs["Vector"])
    return n.outputs["Fac"]


def ramp(mat, source, lo, hi, a=.22, z=.78):
    n=mat.node_tree.nodes.new("ShaderNodeValToRGB")
    for e,pos,col in zip(n.color_ramp.elements,(a,z),(lo,hi)):
        e.position=pos
        e.color=(*col,1)
    mat.node_tree.links.new(source,n.inputs[0])
    return n.outputs[0]


def combine(mat, first, second, mode):
    t=mat.node_tree
    node=t.nodes.new("ShaderNodeMixRGB")
    node.blend_type=mode
    node.inputs[0].default_value=1
    for socket,value in zip(list(node.inputs)[1:],(first,second)):
        if isinstance(value,bpy.types.NodeSocket): t.links.new(value,socket)
        else: socket.default_value=(*value,1)
    return node.outputs[0]


def tint(mat, factor):
    t=mat.node_tree
    color=b["principled"](mat).inputs["Base Color"]
    base=color.links[0].from_socket if color.is_linked else tuple(color.default_value)[:3]
    t.links.new(combine(mat,base,factor,"MULTIPLY"),color)


def relief(mat, height, distance, strength):
    t=mat.node_tree
    normal=b["principled"](mat).inputs["Normal"]
    node=t.nodes.new("ShaderNodeBump")
    node.inputs["Distance"].default_value=distance
    node.inputs["Strength"].default_value=strength
    if normal.is_linked:t.links.new(normal.links[0].from_socket,node.inputs["Normal"])
    t.links.new(height,node.inputs["Height"])
    t.links.new(node.outputs[0],normal)


# Real linen has different thread bundles in the warp and weft. Wrap the scan around the
# cone and use longer, irregular yarn slubs for detail that survives webcam downsampling.
shade=room["sh"]
linen=room["linen13"]
t=linen.node_tree
uv=shade.data.uv_layers.new(name="linen wrap")
for poly in shade.data.polygons:
    values=[]
    for loop in poly.loop_indices:
        v=shade.data.vertices[shade.data.loops[loop].vertex_index].co
        values.append(((math.atan2(v.y,v.x)/(2*math.pi))%1,v.z))
    wrap=max(u for u,z in values)-min(u for u,z in values)>.5
    for loop,(u,z) in zip(poly.loop_indices,values):
        uv.data[loop].uv=((u+int(wrap and u<.5))*2*math.pi*.18/.27,z/.27)
uvnode=t.nodes.new("ShaderNodeUVMap")
uvnode.uv_map=uv.name
for n in t.nodes:
    if n.type=="TEX_IMAGE":
        n.projection="FLAT"
        t.links.new(uvnode.outputs[0],n.inputs["Vector"])
weft=noise_output(linen,(24,24,265))
warp=noise_output(linen,(270,240,19))
warp_color=ramp(linen,warp,(.81,.77,.69),(.99,.985,.97))
weft_color=ramp(linen,weft,(.74,.65,.52),(1,.98,.92))
cloth=combine(linen,warp_color,weft_color,"MULTIPLY")
bsl=b["principled"](linen)
t.links.new(cloth,bsl.inputs["Base Color"])
tl=next(n for n in t.nodes if n.type=="BSDF_TRANSLUCENT")
t.links.new(cloth,tl.inputs["Color"])
relief(linen,combine(linen,warp,weft,"MULTIPLY"),.0013,.36)
# Slightly proud overlap runs over both rolled rims. The seam shares the taper.
seam_mat=g["mat"]("linen seam",(.55,.47,.35),.92)
a=-.98
g["cable"]("shade overlap",[(room["LX"]+(r+.0007)*math.cos(a),
    room["LY"]+(r+.0007)*math.sin(a),z) for r,z in ((room["SHB"],room["SZ0"]+.002),
    ((room["SHB"]+room["SHT"])/2,(room["SZ0"]+room["SZ1"])/2),
    (room["SHT"],room["SZ1"]-.002))],.0018,seam_mat)

# Slender cut stems coming out of the mouth of a real stoneware jug.
for o in list(room["PLANT13"]):room["kill"](o)
cx,cy=g["VX"]+.032,g["VY"]
vase=room["on"]("ceramic_vase_04",cx,cy,top,scale=.67,rot=-36)
vase_z=b["boundaries"](vase)[2][1]
for m in b["materials"](vase):b["satin"](m,.65,.91,.27)
# Use the top ceramic vertices, since the handle shifts the bounding-box center.
rim=[o.matrix_world@v.co for o in vase for v in o.data.vertices if (o.matrix_world@v.co).z>vase_z-.004]
mouth=Vector(((min(i.x for i in rim)+max(i.x for i in rim))/2,
              (min(i.y for i in rim)+max(i.y for i in rim))/2,vase_z))
stems=[]
for variant,k,roll,angle,dx in [("g",.49,-4,5,-.004),("f",.43,-25,176,.005)]:
    stems+=g["asset"]("searsia_lucida",(mouth.x+dx,mouth.y,mouth.z-.028),bg,
        scale=k,rot=angle,tilt=(0,math.radians(roll)),foot=True,
        keep=lambda name,variant=variant:"_"+variant+"_LOD" in name)
bounds=b["boundaries"](stems)
b["stats"]["cut_stems_height_m"]=round(bounds[2][1]-top,4)

# A cut mount has a recessed opening. The old flat board sat behind a bright, unbroken border.
old=bpy.data.objects["matboard"]
room["kill"](old)
mount=g["mat"]("unbleached mount",(.58,.542,.473),.94)
bevel=g["mat"]("cut mount edge",(.63,.59,.52),.96)
verts=[]; faces=[]
for hw,hh,y in [(g["fw"]/2-g["rail"]*.70,g["fh"]/2-g["rail"]*.70,-.001),
                (.286,.421,-.001),(.284,.419,.0015)]:
    verts.extend([(x*hw,y,g["fh"]/2+z*hh) for x,z in [(-1,-1),(1,-1),(1,1),(-1,1)]])
for row in range(2):
    for i in range(4):
        k=row*4
        faces.append((k+i,k+(i+1)%4,k+(i+1)%4+4,k+i+4))
me=bpy.data.meshes.new("cut mount")
me.from_pydata(verts,[],faces)
obj=bpy.data.objects.new("bevel cut paper mount",me)
scene.collection.objects.link(obj)
obj.parent=g["root"]
g["finish"](obj,mount,bg)
me.materials.append(bevel)
for f in list(me.polygons)[4:]:f.material_index=1
glass=bpy.data.objects["picture glass"]
coating=g["mat"]("anti-reflective framing glass",(1,1,1))
t=coating.node_tree
mix=t.nodes.new("ShaderNodeMixShader")
mix.inputs[0].default_value=.012
t.links.new(t.nodes.new("ShaderNodeBsdfTransparent").outputs[0],mix.inputs[1])
reflect=t.nodes.new("ShaderNodeBsdfGlossy")
reflect.inputs["Roughness"].default_value=.10
t.links.new(reflect.outputs[0],mix.inputs[2])
t.links.new(mix.outputs[0],t.nodes.get("Material Output").inputs["Surface"])
glass.material_slots[0].material=coating

# Broad paint variation and much finer roller stipple operate at different world scales.
wall=p["wall"]
tint(wall,ramp(wall,noise_output(wall,(2.2,2.2,3.1),3),(.94,.94,.93),(1,1,1)))
tint(wall,ramp(wall,noise_output(wall,(49,49,57)),(.955,.952,.948),(1,1,1)))
relief(wall,noise_output(wall,(310,310,310)),.00065,.32)
# The curtain's folded return is made from the same mesh with its own second layer of fabric.
cur=g["cur"]
clothmat=cur.material_slots[0].material
slubs=noise_output(clothmat,(27,190,28))
factor=ramp(clothmat,slubs,(.82,.82,.80),(1,1,1))
tint(clothmat,factor)
trans=next(n for n in clothmat.node_tree.nodes if n.type=="BSDF_TRANSLUCENT")
inp=trans.inputs["Color"]
src=inp.links[0].from_socket if inp.is_linked else tuple(inp.default_value)[:3]
clothmat.node_tree.links.new(combine(clothmat,src,factor,"MULTIPLY"),inp)
# Evaluate the finished cloth so the return follows the folds exactly.
ev=cur.evaluated_get(bpy.context.evaluated_depsgraph_get())
mesh=ev.to_mesh()
# Clip each face at z=54 mm; the uneven hem folds back roughly 3–5 cm.
verts=[];faces=[]
for poly in mesh.polygons:
    points=[ev.matrix_world@mesh.vertices[i].co for i in poly.vertices]
    result=[]
    for v,w in zip(points,points[1:]+points[:1]):
        if v.z<=.054:result.append(v)
        if (v.z<.054)!=(w.z<.054):result.append(v.lerp(w,(.054-v.z)/(w.z-v.z)))
    if len(result)>=3:
        k=len(verts)
        verts.extend([(v.x+.0014,v.y,v.z) for v in result])
        faces.append(tuple(range(k,k+len(result))))
ev.to_mesh_clear()
me=bpy.data.meshes.new("voile hem")
me.from_pydata(verts,[],faces)
hem=bpy.data.objects.new("turned voile hem",me)
scene.collection.objects.link(hem)
g["finish"](hem,clothmat,bg,smooth=True)

# Use strips from the oak scan for individually fitted floor boards. The gaps are
# actual 1.4 mm recesses. A single beveled mesh keeps the board edges inexpensive.
floor=bpy.data.objects["floor"]
floor.data.materials[0]=g["mat"]("shadow below boards",(.115,.072,.047),.86)
floor.location.z-=.007
floor_m=p["floor"].copy()
floor_m.name="individual floorboards"
nodes,link=floor_m.node_tree.nodes,floor_m.node_tree.links.new
coord=nodes.new("ShaderNodeUVMap")
coord.uv_map="floor cut"
for n in nodes:
    if n.type=="TEX_IMAGE":
        n.projection="FLAT"
        link(coord.outputs[0],n.inputs["Vector"])
palette=[]
for i in range(4):
    m=floor_m.copy()
    b["satin"](m,.41+i*.055,.70+i*.05)
    palette.append(m)
verts=[];faces=[];uvs=[];ids=[]
for col in range(26):
    x=-3.40+col*.20
    y=-2.65-rng.uniform(0,1.65)
    while y<5.05:
        length=rng.uniform(1.16,1.85)
        k=len(verts)
        corners=[(x+.0007,y+.0007),(x+.1993,y+.0007),(x+.1993,y+length-.0007),(x+.0007,y+length-.0007)]
        for z in [-.005,0]:verts.extend([(a,c,z) for a,c in corners])
        face_indices=[(4,5,6,7),(0,1,5,4),(1,2,6,5),(2,3,7,6),(3,0,4,7)]
        tile=rng.randrange(10)
        u0=.052+tile*.091
        v0=rng.random()
        uv=[(u0,v0),(u0+.083,v0),(u0+.083,v0+length/2.08),(u0,v0+length/2.08)]
        slot=rng.randrange(4)
        for face in face_indices:
            faces.append(tuple(k+i for i in face));uvs.append([uv[i%4] for i in face]);ids.append(slot)
        y+=length
me=bpy.data.meshes.new("laid boards")
me.from_pydata(verts,[],faces)
boards=bpy.data.objects.new("laid oak boards",me);scene.collection.objects.link(boards)
for m in palette:me.materials.append(m)
layer=me.uv_layers.new(name="floor cut")
for poly,uv,idx in zip(me.polygons,uvs,ids):
    poly.material_index=idx
    for i,co in zip(poly.loop_indices,uv):layer.data[i].uv=co
mod=boards.modifiers.new("soft floor edges","BEVEL");mod.width=.00065;mod.segments=2
boards.modifiers.new("board normals","WEIGHTED_NORMAL")
bg.append(boards)

# Color and roughness change only near exposed cover edges and oak door arrises.
def wear(mat,extents,amount,color,width):
    t=mat.node_tree
    # Object coordinates have asset-specific origins. Generated coordinates always span the mesh.
    co=t.nodes.new("ShaderNodeTexCoord")
    xyz=t.nodes.new("ShaderNodeSeparateXYZ")
    t.links.new(co.outputs["Generated"],xyz.inputs[0])
    def calc(operation,a,b):
        n=t.nodes.new("ShaderNodeMath");n.operation=operation
        for sock,value in zip(n.inputs,[a,b]):
            if isinstance(value,bpy.types.NodeSocket):t.links.new(value,sock)
            else:sock.default_value=value
        return n.outputs[0]
    dist=[]
    for axis,dimension in zip(xyz.outputs,extents):
        dist.append(calc("MULTIPLY",calc("MINIMUM",axis,calc("SUBTRACT",1,axis)),dimension))
    # Second smallest distance is zero on an edge; the smallest is zero on the whole face.
    a,h,c=dist
    dist=calc("MINIMUM",calc("MAXIMUM",a,h),calc("MAXIMUM",c,calc("MINIMUM",a,h)))
    mask=calc("SUBTRACT",1,calc("DIVIDE",dist,width))
    mask=calc("MAXIMUM",0,mask)
    mask=calc("MULTIPLY",mask,calc("MULTIPLY",amount,noise_output(mat,(65,65,65))))
    bs=b["principled"](mat)
    inp=bs.inputs["Base Color"]
    src=inp.links[0].from_socket if inp.is_linked else tuple(inp.default_value)[:3]
    m=t.nodes.new("ShaderNodeMixRGB")
    t.links.new(mask,m.inputs[0])
    if isinstance(src,bpy.types.NodeSocket):t.links.new(src,m.inputs[1])
    else:m.inputs[1].default_value=(*src,1)
    m.inputs[2].default_value=(*color,1)
    t.links.new(m.outputs[0],inp)

doors=sorted([o for o in b["case"] if o.name.startswith("sb_door")], key=lambda o:o.location.x)
for i,door in enumerate(doors):
    door.scale.x*=.997
    door.location.y-=(.002,.003,.001)[i]
    mat=b["oak"].copy()
    door.material_slots[0].material=mat
    tint(mat,[(.95,.925,.91),(.99,1,.99),(.93,.945,.96)][i])
    wear(mat,door.dimensions,.54,(.52,.35,.22),.0045)
# Set the inside face back 22 mm behind the fronts so the seams contain real oblique shadow.
case=bpy.data.objects["sb_inside"]
case.location.y+=.022
for o in bg:
    if o.type!="MESH" or not o.parent or not o.parent.name.startswith("book_root"):continue
    sizes=[max(c[i] for c in o.bound_box)-min(c[i] for c in o.bound_box) for i in range(3)]
    for slot in o.material_slots:
        if not slot.material or not slot.material.use_nodes:continue
        if not any(n.type=="BSDF_PRINCIPLED" for n in slot.material.node_tree.nodes):continue
        m=slot.material.copy();slot.material=m
        wear(m,sizes,1.2,(.63,.55,.45),.006)
        b["pores"](m,85,.0003)

soil=b["soil"]
for v in soil.data.vertices:
    d=math.hypot(v.co.x-b["x"],v.co.y-b["y"])
    v.co.z+=.011*max(0,1-d/.15)*(.6+.4*math.sin(63*v.co.x))
tint(b["soilmat"],ramp(b["soilmat"],noise_output(b["soilmat"],(170,170,170)),(.55,.55,.54),(1,1,.94)))
# Uneven clusters of broken bark, pale pumice and light brown potting grit.
mats=[g["mat"]("potting grit %d"%i,c,.9) for i,c in enumerate(
    [(.23,.13,.071),(.16,.091,.045),(.28,.22,.15),(.40,.34,.23)])]
verts=[];faces=[];ids=[]
for i in range(205):
    a=rng.uniform(0,2*math.pi);d=.148*math.sqrt(rng.random())
    x=b["x"]+d*math.cos(a);y=b["y"]+d*math.sin(a)
    z=b["soil_z"]+.003+.010*(1-d/.15)*(.6+.4*math.sin(63*x))
    size=rng.uniform(.0025,.0095);angle=rng.uniform(0,2*math.pi)
    k=len(verts);idx=rng.choices(range(4),weights=[5,6,3,1])[0]
    for j in range(5):
        angle+=2*math.pi/5
        verts.append((x+size*math.cos(angle),y+size*.61*math.sin(angle),z))
    verts.append((x+.15*size,y-.2*size,z+.64*size))
    for j in range(5):faces.append((k+j,k+(j+1)%5,k+5));ids.append(idx)
me=bpy.data.meshes.new("granular potting mix");me.from_pydata(verts,[],faces)
aggregate=bpy.data.objects.new("bark and mineral aggregate",me);scene.collection.objects.link(aggregate)
for m in mats:me.materials.append(m)
for poly,i in zip(me.polygons,ids):poly.material_index=i
bg.append(aggregate)
if __name__ == "__main__":
    b["shot"]("oak-c",0)
    (b["dst"]/"oak-c.json").write_text(json.dumps(b["stats"],indent=2))
