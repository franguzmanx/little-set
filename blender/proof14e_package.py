"""Package the isolated E renders, validate their EXRs and compare to the six approved PNGs.
Usage: python blender/proof14e_package.py RENDER_DIR PREVIEW_DIR DEST_SET DEST_SHEET
"""
from contextlib import closing
import json
import math
from pathlib import Path
import shutil
import sys
from tempfile import TemporaryDirectory

import Imath
import numpy as np
import OpenEXR
from PIL import Image, ImageDraw, ImageFont

sys.path.insert(0,str(Path(__file__).resolve().parent))
import light_states as lights

root=Path(__file__).resolve().parents[1]
active=("front","front_left","front_right","window","lamp")
states=("overcast","day","hard sun left","hard sun right","blue hour","night")
titles=("Nublado","Día","Luz izquierda","Luz derecha","Hora azul","Noche")
regions=((400,495,836,931,54,112),(328,454,845,971,482,564))

def manifest(rig,reference,variant,script,iteration):
    result=json.loads((reference/"set.json").read_text())
    result["states"]=rig["states"]
    result["lights3d"].update(rig["lights"])
    result["lights3d"]["source"]=script+", evaluated in overscan camera coordinates"
    result["states_note"]=f"Scene-linear {variant} plates. Mix fixture level and kelvin per state. Lamp colour is baked at 3800 K."
    labels={"front":"Central front fill","front_left":"Daylight from camera left","front_right":"Daylight from camera right"}
    for fx in result["fixtures"]:
        nm=fx["name"];overcast=result["states"]["overcast"]
        fx["on"]=nm in overcast
        default=overcast.get(nm,next(r[nm] for r in result["states"].values() if nm in r))
        fx.update(default)
        if nm in labels:fx["what"]=labels[nm]
    result["proof"]={"iteration":iteration,"variant":variant,"samples":128,"person_samples":32,"size":"1984 x 1872",
                     "script":script,"exposure":"scene linear","aperture_fstop":rig["fstop"]}
    return result

def validate_exr(path,reference):
    with closing(OpenEXR.InputFile(str(path))) as f, closing(OpenEXR.InputFile(str(reference/path.name))) as old:
        head=f.header();base=old.header()
        for key in ("dataWindow","displayWindow","channels"):
            if head[key]!=base[key]:raise ValueError(f"{path.name} differs in {key}")
        rgb_max=0
        for ch in "RGBA":
            values=np.frombuffer(f.channel(ch,Imath.PixelType(Imath.PixelType.FLOAT)),np.float32)
            if not np.isfinite(values).all():raise ValueError(f"Non-finite {ch} in {path.name}")
            if ch!="A":rgb_max=max(rgb_max,float(np.abs(values).max()))
            else:alpha_max=float(values.max());alpha_min=float(values.min())
        black=path.stem.endswith(("_ambient","_key")) or path.stem.startswith("fg_")
        if black and rgb_max!=0:raise ValueError(f"Nonzero RGB in {path.name}")
        if not black and rgb_max<=0:raise ValueError(f"Missing radiance in {path.name}")
        if path.stem.startswith("fg_"):
            if alpha_max!=0 or alpha_min!=0:raise ValueError(f"Unexpected foreground opacity in {path.name}")
        elif alpha_max<=0:raise ValueError(f"Empty alpha in {path.name}")

def webcam(image,tilt):
    width,height=(1280,720);focal=width/(2*math.tan(math.radians(29)))
    cs=math.cos(math.radians(-tilt));sn=math.sin(math.radians(-tilt))
    x=np.array([1.,0,-width/2]);up=np.array([0.,-1,height/2]);forward=np.array([0.,0,focal])
    z=cs*forward-sn*up
    h=np.array([image.width/2*z+focal*x,image.height/2*z-focal*(cs*up+sn*forward),z])
    return image.transform((width,height),Image.Transform.PERSPECTIVE,(h/h[2,2]).ravel()[:8],resample=Image.Resampling.BICUBIC)

def signed_gradient(im,region):
    x0,x1,x2,x3,y0,y1=region
    y=np.asarray(im.convert("L"),float)
    return y[y0:y1,x0:x1].mean()-y[y0:y1,x2:x3].mean()

def compare(folder,previews,sheet_path,variant):
    config=json.loads((folder/"set.json").read_text())
    expected=json.loads((previews/"states.json").read_text())["recipes"]
    assert config["states"]==expected
    assert {f["name"] for f in config["fixtures"]}==set(active)
    assert set(config["states"])==set(states)
    sheet=Image.new("RGB",(1490,2180),"#f7f5ef");draw=ImageDraw.Draw(sheet)
    font_dir=Path("/System/Library/Fonts/Supplemental")
    def label(x,y,text,size=20,bold=False):
        font=ImageFont.truetype(str(font_dir/("Arial Bold.ttf" if bold else "Arial.ttf")),size)
        draw.text((x,y),text,font=font,fill="#292722")
    label(22,18,f"Oak Room {variant} · verificación del set",34,True)
    label(22,72,"Preview de referencia",23,True);label(522,72,"Recomposición de las capas",23,True)
    label(1022,72,"Diferencia RGB absoluta ×4",23,True)
    metrics={}
    for i,(name,title) in enumerate(zip(states,titles)):
        recipe={k:(v.get("level",1.),v["kelvin"]) for k,v in config["states"][name].items()}
        linear=lights.room(str(folder),recipe)
        if name=="overcast":Image.fromarray(lights.srgb8(linear)).save(folder/"beauty.png")
        target=Image.open(previews/(variant+"-"+name.replace(" ","-")+".png")).convert("RGB")
        channels=[np.asarray(webcam(Image.fromarray(linear[:,:,i]),config["tilt"])) for i in range(3)]
        crop=Image.fromarray(lights.srgb8(np.stack(channels,axis=-1)));assert crop.size==target.size
        diff=np.abs(np.asarray(target,dtype=np.int16)-np.asarray(crop,dtype=np.int16))
        mean=float(diff.mean());p95=float(np.percentile(diff,95))
        grad=[[round(signed_gradient(im,reg),2) for im in (target,crop)] for reg in regions]
        metrics[name]={"rgb_mae":round(mean,3),"p95":p95,"wall":grad[0],"cabinet":grad[1]}
        if name.startswith("hard sun"):
            for direct,rebuilt in grad:
                if direct*rebuilt<=0 or abs(direct-rebuilt)>8:raise ValueError(f"Directional mismatch: {name} {grad}")
        if mean>4 or p95>12:raise ValueError(f"Webcam RGB mismatch: {name} MAE {mean:.2f}, P95 {p95:.0f}")
        y=128+328*i
        label(22,y,title,22,True)
        for x,im in zip((22,522,1022),(target,crop,Image.fromarray(np.minimum(255,diff*4).astype(np.uint8)))):
            sheet.paste(im.resize((448,252),Image.Resampling.LANCZOS),(x,y+34))
        label(22,y+290,f"Error RGB medio {mean:.2f} / 255    ·    Percentil 95 {p95:.0f} / 255",17)
    label(22,2111,"1280 × 720, cámara a 0°. Misma exposición y balance de blancos. Los errores se miden antes de reducir las imágenes.",18)
    sheet.save(sheet_path,quality=95,subsampling=0)
    return metrics

def build(render,previews,dest,sheet,reference,variant,script,iteration,configure=None):
    if dest.exists():raise FileExistsError(dest)
    with TemporaryDirectory(prefix=".oak-set-",dir=dest.parent) as tmp:
        stage=Path(tmp)/dest.name;stage.mkdir()
        for file in reference.glob("*.exr"):
            silent=file.stem.startswith("fg_") or file.stem.endswith(("_ambient","_key"))
            source=file if silent else render/file.name
            shutil.copyfile(source,stage/file.name)
            validate_exr(stage/file.name,reference)
        rig=json.loads((render/"rig.json").read_text())
        config=manifest(rig,reference,variant,script,iteration)
        if configure is not None:
            configure(config,render)
        (stage/"set.json").write_text(json.dumps(config,indent=1)+"\n")
        proof=Path(tmp)/"proof.jpg"
        metrics=compare(stage,previews,proof,variant)
        assert {p.name for p in reference.iterdir() if not p.name.startswith(".")}=={p.name for p in stage.iterdir()}
        sheet.parent.mkdir(exist_ok=True,parents=True)
        stage.rename(dest);proof.replace(sheet)
        print(json.dumps(metrics,indent=2))

if __name__=="__main__":build(*map(Path,sys.argv[1:5]),root/"places/b12_it13","E","blender/proof14e_set.py",14)
