"""G with a 1.16 m camera. Run with OUTPUT SAMPLES --pilot, --previews or --set."""
import json
import math
import os
import runpy
import sys
from pathlib import Path

import bpy
from bpy_extras.object_utils import world_to_camera_view
from mathutils import Vector

here = Path(__file__).resolve().parent
os.environ.update(CAM_Z="1.16", HEAD_Z="1.20")
g = runpy.run_path(str(here/"proof15.py"))["g"]
f, b, p, d, room = (g[n] for n in ("f","b","p","d","room"))
scene, cam, out = b["scene"], b["cam"], b["dst"]
assert abs(cam.location.z-1.16)<1e-5
# Reduce the two amplitudes of the plaster itself. Irradiance still comes from the room.
f["blend_input"](p["wall"], "Base Color", (.49,.48,.465), .34)
for node in p["wall"].node_tree.nodes:
    if node.type in ("BUMP","NORMAL_MAP"):
        node.inputs["Strength"].default_value *= .65
# A taller, wider luminous opening softens the shadow of the shade at the same flux.
left = p["SKY"]["front_left"]
left.data.size, left.data.size_y = 1.02, 1.55

def geometry():
    bpy.context.view_layer.update()
    inv = cam.matrix_world.inverted()
    head = g["g"]["HEAD"]
    lamp = room["BULB"].matrix_world.translation
    def xyz(v): return [round(float(x),6) for x in v]
    def uv(v):
        q = world_to_camera_view(scene,cam,v)
        return [round(.5+(q.x-.5)*g["g"]["OVX"],6),round(.5-(q.y-.5)*g["g"]["OVY"],6)]
    obj = bpy.data.objects["sb_top"]
    corners=[obj.matrix_world @ Vector(c) for c in obj.bound_box]
    return {"cam_z":round(cam.location.z,4),"head_z":round(head.z,4),"head":uv(head)+[round(.155/(2*head.y*math.tan(math.radians(29))),4)],
            "hot":uv(lamp),"head_cam":xyz(inv@head),"lamp_world":xyz(lamp),"plate_tilt":g["g"]["TILT"],
            "cabinet_top":max(p.z for p in corners),"cabinet_front":min(p.y for p in corners),"wall_depth":g["g"]["WF"]}

if "--pilot" in sys.argv:
    d["state_preview"]("overcast","G",left_share=0)
    b["shot"]("height",8.44)
elif "--previews" in sys.argv:
    for state in g["e"]["states"]:
        if state != "overcast":
            d["state_preview"](state,"G",left_share=0)
    (out/"states.json").write_text(json.dumps({"recipes":g["e"]["states"]}))
elif "--set" in sys.argv:
    runpy.run_path(str(here/"proof14e_set.py"))["render_set"](g["e"])
    (out/"geometry.json").write_text(json.dumps(geometry(),indent=2))
