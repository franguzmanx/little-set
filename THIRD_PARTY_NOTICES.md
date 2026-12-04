# Third-Party Notices

Little Set includes or depends on the following third-party open-source software and public-domain assets.

## Sparkle 2 (MIT License)

Source: https://github.com/sparkle-project/Sparkle  
Used for native macOS app updates in signed official builds. Licensed under the MIT License (Copyright © Sparkle Project contributors).

## MetalSplatter and RelightSplatter (MIT License)

Source: https://github.com/scier/MetalSplatter  
`Packages/RelightSplatter` contains a modified copy of MetalSplatter for relightable Gaussian splats.

```text
MIT License

Copyright (c) 2026 Sean Cier

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## spz-swift (MIT License)

Source: https://github.com/scier/spz-swift  
Transitive dependency of MetalSplatter, licensed under the MIT License.

## Khronos PBR Neutral Tone Mapper (Apache License 2.0)

Source: https://github.com/KhronosGroup/ToneMapping/blob/main/PBR_Neutral/pbrNeutral.glsl  
Adapted in `live3d/Sources/LiveSplat/RoomView.swift` and `live3d/Sources/LiveSplat/MetalEdgeShader.swift` (with shadow preservation and premultiplied-alpha handling). Licensed under the Apache License, Version 2.0 (Copyright © The Khronos Group Inc.).

## swift-argument-parser (Apache License 2.0)

Source: https://github.com/apple/swift-argument-parser  
Transitive dependency of MetalSplatter, licensed under the Apache License, Version 2.0.

## Room Assets (CC0 / Public Domain)

- 3D models, PBR textures, and HDRIs fetched by `blender/fetch_assets.py` are from [Poly Haven](https://polyhaven.com/) and released under **CC0** (public domain).
- Oak Study framed photograph reference: Jaromír Funke, *Composition* (1927–29), Cleveland Museum of Art accession 1986.38, marked Public Domain / CC0 open access.
