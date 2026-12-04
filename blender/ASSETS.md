# Assets used by the sets

Everything here may be used commercially. Record every new asset in this file.

## Room 4, Scandinavian sideboard (`blender/room4.py`, set `places/b12`)

| Poly Haven asset | License |
| --- | --- |
| [tree_small_02](https://polyhaven.com/a/tree_small_02) | CC0 |
| [planter_pot_clay](https://polyhaven.com/a/planter_pot_clay) | CC0 |
| [decorative_book_set_01](https://polyhaven.com/a/decorative_book_set_01) | CC0 |
| [ceramic_vase_02](https://polyhaven.com/a/ceramic_vase_02) | CC0 |
| [ceramic_vase_01](https://polyhaven.com/a/ceramic_vase_01) | CC0 |
| [searsia_lucida](https://polyhaven.com/a/searsia_lucida) | CC0 |
| [painted_plaster_wall](https://polyhaven.com/a/painted_plaster_wall) | CC0 |
| [coated_pine_02](https://polyhaven.com/a/coated_pine_02) | CC0 |
| [laminate_floor_02](https://polyhaven.com/a/laminate_floor_02) | CC0 |
| [oak_veneer_01](https://polyhaven.com/a/oak_veneer_01) | CC0 |
| [rough_linen](https://polyhaven.com/a/rough_linen) | CC0 |
| [wood_table_001](https://polyhaven.com/a/wood_table_001) | CC0 |
| [konigsallee](https://polyhaven.com/a/konigsallee) | CC0 |
| [herringbone_parquet](https://polyhaven.com/a/herringbone_parquet) | CC0 |

Original artwork: vendor/art/print-04c.png. Scripted geometry includes the cabinet, oak picture frame and glazing, cup, mail, curtain, lampshade, lamp fittings and cable. The ceramic lamp base is ceramic_vase_02.

An earlier preview used [hanging_picture_frame_01](https://polyhaven.com/a/hanging_picture_frame_01) (CC0). Mesh QA detected overlapping faces, so the final uses a modeled frame.

## Proof 10, overcast HDRI light (`blender/proof10_hdri.py`, set `places/b12_it10`)

| Poly Haven asset | URL | License | File |
| --- | --- | --- | --- |
| [tiergarten](https://polyhaven.com/a/tiergarten) (Greg Zaal), 2k HDR | https://dl.polyhaven.org/file/ph-assets/HDRIs/hdr/2k/tiergarten_2k.hdr | CC0 | vendor/hdri/tiergarten_2k.hdr (md5 bbfa85dd04e2124f19e79e18bf18f1a2) |

Fetched 2026-11-23 through the public API (`https://api.polyhaven.com/files/tiergarten`) with a generic client name.

## Proof 11, Poly Haven materials and plant (`blender/proof11_materials.py`, set `places/b12_it11`)

All CC0, fetched 2026-11-23 through `https://api.polyhaven.com/files/<id>` with a generic client name, into `vendor/polyhaven/` (listed in `blender/fetch_assets.py`).

| Poly Haven asset | URL | License | Used for |
| --- | --- | --- | --- |
| [plastered_wall_04](https://polyhaven.com/a/plastered_wall_04) | https://polyhaven.com/a/plastered_wall_04 | CC0 | walls and ceiling (2k diff, nor_gl, arm; 3.2 m tile), under 60 % flat paint colour |
| [laminate_floor_03](https://polyhaven.com/a/laminate_floor_03) | https://polyhaven.com/a/laminate_floor_03 | CC0 | floor (2k diff, nor_gl, arm; 2.08 m tile, planks away from the camera), paled to the approved floor |
| [potted_plant_01](https://polyhaven.com/a/potted_plant_01) | https://polyhaven.com/a/potted_plant_01 | CC0 | the plant (2k glTF; leaves and stem only, in the room's own cream planter) |
| [oak_veneer_01](https://polyhaven.com/a/oak_veneer_01) | https://polyhaven.com/a/oak_veneer_01 | CC0 | sideboard and frame (unchanged from room4.py) |
| [rough_linen](https://polyhaven.com/a/rough_linen) | https://polyhaven.com/a/rough_linen | CC0 | sheer (unchanged) and lamp shade (now at its real 0.27 m scale) |
| [ceramic_vase_02](https://polyhaven.com/a/ceramic_vase_02) | https://polyhaven.com/a/ceramic_vase_02 | CC0 | lamp foot (unchanged) |
| [decorative_book_set_01](https://polyhaven.com/a/decorative_book_set_01) | https://polyhaven.com/a/decorative_book_set_01 | CC0 | books (unchanged) |

## Runpod recipe that works (used for iteration 3, 2026-11-22)

Pod came up with SSH in about 90 seconds. Runs 4 and 5 changed these values (SECURE cloud, `supportPublicIp`, a newer image, a volume) and no SSH port ever appeared. Do not change them without a reason.

- API: GraphQL `https://api.runpod.io/graphql`, mutation `podFindAndDeployOnDemand(input: PodFindAndDeployOnDemandInput)`.
- Input: `cloudType: "ALL"`, `gpuTypeId: "NVIDIA GeForce RTX 4090"` (fallback `"NVIDIA GeForce RTX 5080"` with `cloudType: "COMMUNITY"`), `gpuCount: 1`, `name: "render-1"`, `imageName: "runpod/pytorch:2.4.0-py3.11-cuda12.4.1-devel-ubuntu22.04"`, `containerDiskInGb: 30`, `volumeInGb: 0`, `minVcpuCount: 4`, `minMemoryInGb: 16`, `ports: "22/tcp"`, `startSsh: true`, `env: [{key: "PUBLIC_KEY", value: <public ssh key>}]`.
- Connect: query `pod(input:{podId}) { runtime { uptimeInSeconds ports { ip isIpPublic privatePort publicPort type } } }`; use the port entry with `privatePort: 22` and `isIpPublic: true`; `ssh -i <key> -p <publicPort> root@<ip>`.
- Files: `rsync -az --relative` of `blender/room4.py`, the needed `vendor/polyhaven/*` folders and the print to `/root/job/`. Blender is unpacked to `/root/blender/` on the pod.
- Render: `cd /root/job && /root/blender/blender -b -P blender/room4.py -- places/b12 <samples> --beauty`; bring the PNG back with `scp`.
- End: `podTerminate`, then check `myself { pods { id } currentSpendPerHr }` is empty and zero.

Proof 10 (2026-11-23): RTX 4090 (ALL and COMMUNITY) and RTX 5080 had no supply. An H100 80GB HBM3 came up on secure cloud at 4.39 USD/h (not the 2.69
listed). Blender 4.5.5 used OptiX there, but the first render spent about 13 minutes on "Loading render kernels" (one CPU core, GPU idle) before
6 minutes for the first pass and 7 s for each one after it. Total pod time 17 minutes, 0.95 USD. On an H100, budget for that compile.
In a setup script, do not `wait` after starting the dead-man timer in the background: `wait` then blocks for the whole timer.

Proof 11 (2026-11-23): RTX 3090 on COMMUNITY at 0.22 USD/h came up at once (4090 COMMUNITY had none). Blender 4.5.5 used CUDA there (no OptiX
device listed), with no long kernel compile: about 12 s per 64-sample half-size pass. Pod lived 14 minutes.

## Proof 12 (blender/proof12.py, 2026-11-23)

| Asset | Use | Licence |
|---|---|---|
| [tiergarten](https://polyhaven.com/a/tiergarten) 2k HDR (unchanged) | the side window's light (accent layer); its upper-half mean radiance (1.246) sets the front panels | CC0 |
| [tree_small_02](https://polyhaven.com/a/tree_small_02), now **4k** (gltf + textures, about 161 MB) | the earlier tree back (owner's choice), its own scanned bark and leaves at 4k | CC0 |
| plastered_wall_04, laminate_floor_03, oak_veneer_01, rough_linen, ceramic_vase_02, decorative_book_set_01 | as proof 11, colours retuned | CC0 |

- potted_plant_01 is no longer used.
- I downloaded 1k candidate HDRIs to /tmp for measurement only, none used: autumn_park, qwantani_dusk_2 and others.
- The front light is not an asset: it is a white area panel in each opening, at the HDRI sky's mean radiance.

**Runpod, proof 12:**
- Community cloud had no 4090 or 3090, so I used a secure-cloud 4090 at 0.89 USD/h.
- OptiX had no long compile.
- Full size (1984 x 1872) at 128 samples with denoise: 26–35 s per bg layer and about 35 s per fg layer (fg costs as much as bg).
- The person pass at 50 % and 32 samples: about 9 s.
- The whole set: 6.5 minutes.

## Proof 13 (2026-11-23): objects only (blender/proof13.py, places/b12_it13)

Light scheme, room, camera, set.json levels and states: unchanged from proof 12. Only lights3d "lamp" moves 6 cm right with the new lamp.

| Object | Source | Licence | What changed |
|---|---|---|---|
| Tree | [tree_small_02](https://polyhaven.com/a/tree_small_02) (4k), as proof 12 | CC0 | 1.17 x bigger with its pot, saucer and soil, scaled about the pot's foot; turned 15 deg (200 -> 215) so the crown stays 29 px inside the 0 deg view and clear of the shade |
| Lamp base | [ceramic_vase_01](https://polyhaven.com/a/ceramic_vase_01) (2k), its own glaze textures | CC0 | replaces the painted ceramic_vase_02 and the brass fitting; scale 0.95 (0.38 m) |
| Lamp fitting and shade | modelled in proof13.py | — | nickel cap, neck, saddle, socket, harp, finial, spider; linen drum (r 0.20 / 0.16 m, 0.26 m high) with 2.5 mm thickness (Solidify), linen outside (rough_linen, box-projected at its real 0.27 m tile, so no stretched stripes), white liner inside, rolled edges top and bottom |
| Lamp light | a point bulb, 8 W, radius 28 mm, colour LAMP_C (3800 K vs 6500 K), inside the shade | — | replaces the emissive bulb mesh and the three hand-placed spill lights: the glow, the cone on the wall and the pool on the top are the bulb through the shade |
| Lamp cord | modelled (room4.py's cable path, from under the new base) | — | follows the lamp |
| Sideboard plant | [potted_plant_04](https://polyhaven.com/a/potted_plant_04) (2k) | CC0 | replaces the modelled bud vase and eucalyptus sprigs; scale 1.3 |

Runpod (RTX 4090, Blender 4.5.5, OptiX): object crops 1 to 19 s each at 48 samples; full set at 128 samples: bg 42 to 48 s, fg 60 s, person 15 s, plant 36 s.
A first pod (RTX 5090) failed CUDA init (cuInit: Unknown error) and rendered on the CPU; it was terminated and replaced.

## Oak Room daylight preview 14

The camera view, cabinet, print, curtain, books, lamp, succulent and tree come from proof 13. The floor planter uses the geometry and surface wear of [Poly Haven’s planter_pot_clay](https://polyhaven.com/a/planter_pot_clay) (CC0), with an ivory limewash shader, recessed soil and the same saucer silhouette. The proof uses [oak_veneer_01](https://polyhaven.com/a/oak_veneer_01) (CC0) with separate veneer cuts on the existing panels.

For a lighting and material study, I opened Christophe Seux’s [Classroom archive on Blender’s download server](https://download.blender.org/demo/test/classroom.zip). In the main scene, the exterior area light, sun, corridor point light and blackboard area light have distinct positions. The teacher’s desk uses the same wood image for color through an RGB curve and relief through a Bump node. The Oak Room uses its own oak scan for both, and splits some of its existing front daylight to the left opening. No Classroom asset is included.

Photographic reference for curtain density and window reveals: Greg Zaal’s [Lythwood Room](https://polyhaven.com/a/lythwood_room) (CC0), backplates DSC08741 and DSC08749. Used for visual comparison only.

## Oak Room daylight preview 14 C

The sideboard arrangement uses [ceramic_vase_04](https://polyhaven.com/a/ceramic_vase_04) and two variants from [searsia_lucida](https://polyhaven.com/a/searsia_lucida), both CC0, downloaded as 2k glTFs. The stems enter the jug at its scanned mouth. The shade uses the existing [rough_linen](https://polyhaven.com/a/rough_linen) with cylindrical coordinates and added slub relief. The separate floorboards use individual strips of [laminate_floor_03](https://polyhaven.com/a/laminate_floor_03). The turned curtain hem, cut paper mount, cover wear, soil aggregate and cabinet reveals are generated by blender/proof14c.py.

Preview D uses the same scans as C. The variation in the wall paint, varnish and book covers is procedural. The illuminated shade uses the existing linen texture and varies transmission with yarn density.

## Oak Room E

Each of the three push-latch doors gets a different one-metre oak veneer scan from Poly Haven, read at 2k. E uses the diffuse, tangent-space normal and roughness maps from [Oak Veneer 03](https://polyhaven.com/a/oak_veneer_03), [Oak Veneer 05](https://polyhaven.com/a/oak_veneer_05) and [Silver Oak Veneer 01](https://polyhaven.com/a/silver_oak_veneer_01). All three are CC0. The top uses Oak Veneer 05. Their grain runs along the width of the doors. The lateral light sources and the lower shade binding are modelled in Blender.

The E layer set uses the same assets as the approved E preview. `proof14e_set.py` renders the five active room and stand-in passes plus the tree mask. `proof14e_package.py` checks and reuses proof 13's transparent foreground plates and black ambient/key plates, then compares all six recompositions against the approved previews.

Oak Room F reusa los escaneos CC0 de E. La nueva franja de la puerta derecha proviene de la misma chapa de E. El travesaño trasero y el disco difusor son geometría creada en la escena.

Oak Room G conserva los cuatro materiales de las tablas de E (`laminate_floor_03`, Poly Haven CC0). La puerta derecha usa otra zona del escaneo `oak_veneer_03` de la puerta izquierda, con el corte girado 180°. La jamba de la ventana, los travesaños laterales, el pie del plato y el retorno inferior de lino se modelaron para esta prueba.

## Iteration 17 framed photograph

Jaromír Funke, *Composition*, 1927–29, gelatin silver print, Cleveland Museum of Art, accession 1986.38. The museum marks the image Public Domain and provides CC0 open-access metadata. The print texture crops the museum scan to the option 1 aperture and uses Lanczos downsampling. The existing leaning frame uses charcoal paint over its oak grain, white bevel-cut mat board and the existing glazing. Set `ROOM_PRINT=original` with proof17.py to render the original assembly. [Museum record](https://www.clevelandart.org/art/1986.38)
