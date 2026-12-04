"""G, with E's original floorboards. Only 720p previews and lighting diagnostics."""
import json
import math
import runpy
from pathlib import Path

import bmesh
import bpy
from mathutils import Vector

f = runpy.run_path(str(Path(__file__).with_name("proof14f.py")))
e, c, d, g, p, b = (f[k] for k in ("e", "c", "d", "g", "p", "b"))
scene = b["scene"]
assert list(c["boards"].data.materials) == c["palette"]

# Close the rail's rear and end returns. Light can still cross under the feet.
base = bpy.data.objects["sb_bottom"]
(x0,x1), (y0,y1), (z0,_) = b["boundaries"]([base])
rail = bpy.data.objects["rear lower rail"]
rear = y1 - .075
mat = rail.material_slots[0].material
for x in [x0+.13, x1-.13]:
    g["box"]("inset end stretcher", (x, rear-.09, z0-.043),
             (.022,.18,.086), mat, c["bg"], .002)

# A voile hem just grazes the boards on the lower folds. Deform the return with it.
for cloth in (g["cur"], c["hem"]):
    for vert in cloth.data.vertices:
        pt = vert.co
        if pt.z < .11:
            weight = max(0, 1-pt.z/.11)
            pt.z = max(.0005, pt.z-.016*weight)
            pt.x -= .012*weight*(.55+.45*math.sin((pt.y-g["CY0"])*27))
    cloth.data.update()

# A shallow, set-back shoe on the saucer closes its underside at floor level.
saucer = b["saucer"]
g["lathe"]("saucer bearing foot", [(.125,.0001),(.131,.0004),(.134,.0028),(.132,.0038)],
           tuple(saucer.location), saucer.material_slots[0].material, c["bg"])
# Lift the finished skirting face 3 mm above the oak at its profiled lower edge.
for name in ("baseboard", "baseboard_r"):
    obj = bpy.data.objects[name]
    bottom = min(v.co.z for v in obj.data.vertices)
    for v in obj.data.vertices:
        if v.co.z < bottom+.0002:
            v.co.z += .003
    obj.data.update()

# Side window high in the left wall. Use its actual quaternion to aim the opening.
left = p["SKY"]["front_left"]
left.location = (-2.83,2.65,2.60)
left.rotation_quaternion = (Vector((-.58,4.36,.88))-left.location).to_track_quat("-Z","Y")
left.data.size, left.data.size_y = .53, .99
# The nearer jamb of this west-facing opening blocks oblique rays across the room.
# Its inner corner is outside both the approved view and the measured webcam rays.
g["box"]("left window deep return", (-2.38,2.23,1.72), (.12,1.14,3.44),
         p["wall"], c["bg"], .004)
# Use less central sky fill for oblique sunlight; measure the linear sum with this same recipe.
left_state = e["states"]["hard sun left"]
left_state["front"]["level"] = .85
left_state["window"]["level"] = 3.0
left_state["front_left"]["level"] = 13.6

# Cut the third front from a different length of the left door's oak scan.
# Wrap UVs across the scan boundary so the central figure does not repeat.
e["scans"][2] = e["scans"][0]
mean, _, gain = e["calibration"][0]
e["calibration"][2] = (mean, (.445,.293,.175), gain)
right = e["doors"][2]
e["cut_oak"](right,2)
for loop in right.data.uv_layers["cut sheet"].data:
    u, v = loop.uv
    loop.uv = (1.53-u, 1.42-v)

# The back of a folded linen hem returns into the shade. Its overlap softens
# and slightly tilts the lower light edge towards one side of the wall.
room = d["room"]
lining = g["lathe"]("linen lower return",[(room["SHB"]-.005,0),(room["SHB"]-.017,.010),
          (room["SHB"]-.022,.023)],(room["LX"],room["LY"],room["SZ0"]+.003),
          f["m"],c["bg"])
# The lamp must remain open. Remove lathe's base cap.
mesh = bmesh.new()
mesh.from_mesh(lining.data)
for face in list(mesh.faces):
    if len(face.verts)>8:
        mesh.faces.remove(face)
for vert in mesh.verts:
    angle = math.atan2(vert.co.y, vert.co.x)
    if vert.co.z>.005:
        vert.co.z += .007*(1+math.sin(angle+.7))
        vert.co.x *= 1-.027*(1+math.sin(angle-.4))
mesh.to_mesh(lining.data)
mesh.free()
room["BULB"].data.shadow_soft_size = .059

if __name__ == "__main__":
    f["render"]("G")
    (b["dst"]/"g-states.json").write_text(json.dumps(e["states"],indent=2))
