"""fetch_assets.py - download the CC0 assets the realistic set uses, from Poly Haven.
Usage: python3 blender/fetch_assets.py [dest]     (default dest: vendor/polyhaven)
Models come as glTF (plain data, no scripts). Everything is CC0: free for commercial use, no credit needed."""
import json, os, sys, urllib.request
from concurrent.futures import ThreadPoolExecutor

DEST = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "vendor/polyhaven")
UA = {"User-Agent": "asset-fetch/1.0"}
MODELS = {  # id: texture size
    "modern_wooden_cabinet": "2k", "modern_arm_chair_01": "2k", "steel_frame_shelves_03": "2k", "side_table_01": "1k",
    "potted_plant_01": "2k", "potted_plant_02": "2k", "potted_plant_04": "2k", "pachira_aquatica_01": "2k",
    "ceramic_vase_01": "2k", "ceramic_vase_02": "2k", "ceramic_vase_04": "1k", "brass_vase_01": "1k",
    "book_encyclopedia_set_01": "1k", "binder_notebook": "1k",
    "hanging_picture_frame_01": "2k", "hanging_picture_frame_02": "1k", "standing_picture_frame_01": "1k",
    "food_apple_01": "1k", "modern_ceiling_lamp_01": "1k", "tree_small_02": "4k",
    "planter_pot_clay": "2k", "searsia_lucida": "1k", "ceramic_vase_03": "1k",
}
TEXTURES = ["herringbone_parquet", "painted_plaster_wall", "wood_table_001", "rough_linen", "oak_veneer_01", "oak_veneer_03", "oak_veneer_05", "silver_oak_veneer_01", "laminate_floor_02", "coated_pine_02", "laminate_floor_03", "plastered_wall_04"]
HDRIS = {"konigsallee": "2k"}
BLENDS = {"decorative_book_set_01": "1k"}   # models Poly Haven gives only as .blend (appended by the room script)

# Sources: https://polyhaven.com/a/<slug> for each entry above. License: CC0.
def get(url):
    return urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=120).read()

def save(url, path):
    if os.path.exists(path) and os.path.getsize(path) > 0: return
    os.makedirs(os.path.dirname(path), exist_ok=True)
    data = get(url)
    with open(path, "wb") as f: f.write(data)

jobs = []
for mid, res in MODELS.items():
    g = json.loads(get(f"https://api.polyhaven.com/files/{mid}"))["gltf"][res]["gltf"]
    d = os.path.join(DEST, "models", mid)
    jobs.append((g["url"], os.path.join(d, mid + ".gltf")))
    for rel, inc in g["include"].items(): jobs.append((inc["url"], os.path.join(d, rel)))
for mid, res in BLENDS.items():
    g = json.loads(get(f"https://api.polyhaven.com/files/{mid}"))["blend"][res]["blend"]
    d = os.path.join(DEST, "blend", mid)
    jobs.append((g["url"], os.path.join(d, mid + ".blend")))
    for rel, inc in g["include"].items(): jobs.append((inc["url"], os.path.join(d, rel)))
for tid in TEXTURES:
    j = json.loads(get(f"https://api.polyhaven.com/files/{tid}"))
    for key, short in (("Diffuse", "diff"), ("nor_gl", "nor"), ("arm", "arm")):
        if key in j: jobs.append((j[key]["2k"]["jpg"]["url"], os.path.join(DEST, "textures", tid, short + ".jpg")))
for hid, res in HDRIS.items():
    j = json.loads(get(f"https://api.polyhaven.com/files/{hid}"))
    jobs.append((j["hdri"][res]["hdr"]["url"], os.path.join(DEST, "hdris", hid + ".hdr")))

with ThreadPoolExecutor(8) as ex: list(ex.map(lambda a: save(*a), jobs))
print(f"OK {len(jobs)} files in {DEST}")
