"""Render the Funke print in the iteration 16 room. ROOM_PRINT=original restores the landscape."""
import json
import os
import runpy
import sys
from pathlib import Path

import bpy

folder = Path(__file__).resolve().parent
mode = sys.argv.pop()
assert mode in ("--previews", "--set")
base = runpy.run_path(str(folder / "proof16.py"))
g = base["room"]["G"]
if os.environ.get("ROOM_PRINT", "funke") == "funke":
    # Preserve the scanned oak normal and the grain direction on each rail.
    for obj in g["root"].children:
        if obj.name.startswith(("frame rail", "frame stile")):
            paint = obj.active_material.copy()
            obj.active_material = paint
            bs = paint.node_tree.nodes.get("Principled BSDF")
            for key, value in (("Base Color", (.038, .035, .032, 1)), ("Roughness", .68)):
                socket = bs.inputs[key]
                for link in list(socket.links):
                    paint.node_tree.links.remove(link)
                socket.default_value = value
    mount = bpy.data.objects["bevel cut paper mount"]
    for material, white in zip(mount.data.materials, (.58, .61)):
        material.node_tree.nodes.get("Principled BSDF").inputs["Base Color"].default_value = (white,white,white*.985,1)
    width, height = g["fw"]-2*g["rail"], g["fh"]-2*g["rail"]
    center = g["fh"]/2 + height*10/1400
    for i, vertex in enumerate(mount.data.vertices):
        if i < 4:
            continue
        lip = .002 if i < 8 else 0
        vertex.co.x = (1 if vertex.co.x > 0 else -1)*(width*.415+lip)
        vertex.co.z = center + (1 if vertex.co.z > g["fh"]/2 else -1)*(height*605/1400+lip)
    photo = bpy.data.objects["print"]
    for vertex in photo.data.vertices:
        vertex.co.x *= (width*.83+.001)/.57
        vertex.co.z = center+(vertex.co.z-g["fh"]/2)*(height*1210/1400+.001)/.84
    material = g["mat"]("silver gelatin paper", (.8,.8,.8), .59)
    photo.active_material = material
    tree = material.node_tree
    scan = tree.nodes.new("ShaderNodeTexImage")
    scan.image = bpy.data.images.load(str(folder.parent/"vendor/art/prints/funke.png"))
    tone = tree.nodes.new("ShaderNodeMixRGB")
    tone.inputs[1].default_value = (.042,.041,.039,1)
    tone.inputs[2].default_value = (.79,.78,.76,1)
    tree.links.new(scan.outputs["Color"], tone.inputs[0])
    tree.links.new(tone.outputs[0], tree.nodes.get("Principled BSDF").inputs["Base Color"])
if mode == "--previews":
    for state in base["g"]["e"]["states"]:
        base["d"]["state_preview"](state,"G",left_share=0)
    (base["out"]/"states.json").write_text(json.dumps({"recipes":base["g"]["e"]["states"]}))
else:
    runpy.run_path(str(folder/"proof14e_set.py"))["render_set"](base["g"]["e"])
    (base["out"]/"geometry.json").write_text(json.dumps(base["geometry"]()))
