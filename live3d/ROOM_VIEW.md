# Room view transforms

A set can declare one top-level string in `set.json`.

| `view` | Transform |
|---|---|
| omitted or `"camera"` | Existing camera highlight desaturation and shoulder |
| `"pbr_neutral"` | Analytic Khronos PBR Neutral on non-negative linear Rec.709 RGB |
| e.g. `"views/studio.cube"` | The set's 3D lookup table, relative to its directory |

## From the plates to the call

1. Stage sums the linear EXR passes. Fixture levels and kelvins, baked plate colour, the recipe's camera white and exposure determine how much red, green and blue light each fixture contributes. This keeps light addition linear.
2. The room projection, lens match, defocus, and camera motion position and soften the summed image. Image formation is still scene-linear. The calibrated exposure and vignette scale it, and unoccluded light can add lens glare.
3. `RoomView.render` maps that radiance to display-linear RGB. The room gets exactly one tone curve. The same transform handles the near foreground plates and the image used to fit lens softness. The LUT path decodes the lookup result from sRGB before the common finishing stages. Transparent foreground plates retain their original premultiplied coverage.
4. Camera-matched local contrast, saturation, grain and any backlight correction operate in the existing finish. The compositor blends the room, photographed person and near foreground in a common working space. The output applies the display encoding.
5. The camera supplies a person whose exposure, white balance and highlight response are already recorded. An authored room view applies only to rendered objects. With glare enabled, the existing person kernel approximates the inverse of the *capture camera* shoulder, adds the same optical glare, and reapplies the capture shoulder. With glare disabled the person bypasses this step. Baking an authored room look into the person's pixels would grade them a second time. A set's declared look alone cannot calibrate an unknown webcam.

The optional Metal boundary renderer already accepts a finished linear room texture. Authored views use that input. Only `camera` can use the fused Metal camera-shoulder and grain recipe. This keeps a single implementation of each authored view.

## LUT contract

Bake the transform from scene-linear Rec.709 to display-encoded sRGB. Use a unit-domain 3D `.cube`, 2–128 samples per axis, red changing fastest, RGB output values in [0,1]. The input coordinate per channel is `clamp((log2(max(linear / 0.18, 2^-12)) + 12) / 22, 0, 1)`. This fixed shaper spans 22 stops around middle grey. Interpolation happens on the encoded entries, then the app decodes sRGB. This supports AgX and other looks baked to the same contract. The room loads the table once. An invalid declaration or missing LUT prevents that room from opening.

The analytic transform follows the [Khronos reference](https://github.com/KhronosGroup/ToneMapping/blob/main/PBR_Neutral/pbrNeutral.glsl).
