"""Render the active Oak Room E plates. Blender -b -P blender/proof14e_set.py -- OUT 128."""
import json
import math
import os
import runpy
from pathlib import Path

import bpy
from mathutils import Vector

def render_set(e):
    d,b,p,g=e["d"],e["b"],e["p"],e["g"]
    r,cam,scene=b["r"],b["cam"],b["scene"]
    out=b["dst"]
    width,height=round(1280*g["OVX"]),round(720*g["OVY"])
    r.resolution_x,r.resolution_y=width,height
    cam.data.lens/=g["OVX"]
    # Keep the physical aperture of the approved webcam render with the overscan lens.
    cam.data.dof.aperture_fstop/=g["OVX"]
    cam.rotation_euler.x=math.radians(90+g["TILT"])
    bpy.context.view_layer.update()

    for obj in p["SKY"].values():
        obj.data.color=(1,1,1)
        obj.data.energy=b["base_power"]
    assert not p["FG"],"This set requires real foreground renders if anything lies in front of the person"

    inv=cam.matrix_world.inverted()
    def values(v):return [round(float(x),6) for x in v]
    lights={}
    for key,obj in p["SKY"].items():
        aim=(inv.to_3x3() @ obj.matrix_world.to_quaternion().to_matrix() @ Vector((0,0,-1))).normalized()
        lights[key]={"type":"area","pos":values(inv @ obj.matrix_world.translation),"size":[obj.data.size,obj.data.size_y],
                     "aim":values(aim),"energy":obj.data.energy,"color":[1,1,1]}
    bulb=d["room"]["BULB"]
    lights["lamp"]={"type":"point","pos":values(inv @ bulb.matrix_world.translation),"radius":bulb.data.shadow_soft_size,
                    "energy":bulb.data.energy,"color":values(bulb.data.color)}
    (out/"rig.json").write_text(json.dumps({"lights":lights,"states":e["states"],"fstop":cam.data.dof.aperture_fstop},indent=2))
    show,body,go=b["ns"]["show"],p["body"],p["go"]
    # SET_PREVIEW=1: a quick look at the plate (front and lamp, half size, 16 samples) before the full set.
    if os.environ.get("SET_PREVIEW")=="1":
        show(True,False,False);body(False);r.film_transparent=False
        for name in ("front","lamp"):
            p["layer"](name);go(str(out/("preview_bg_"+name+".exr")),50,16)
        return
    for name in ("front","front_left","front_right","window","lamp"):
        p["layer"](name)
        show(True,False,False);body(False);r.film_transparent=False
        go(str(out/("bg_"+name+".exr")),100,d["room"]["SAMPLES"])
        show(False,False,True);body(True);r.film_transparent=True
        go(str(out/("person_"+name+".exr")),50,32)
        body(False)
    p["layer"]("front");show(False,False,False);r.film_transparent=True
    for obj in g["PLANT"]:obj.visible_camera=True
    go(str(out/"plant.exr"),100,16)

if __name__ == "__main__":
    render_set(runpy.run_path(str(Path(__file__).with_name("proof14e.py"))))
