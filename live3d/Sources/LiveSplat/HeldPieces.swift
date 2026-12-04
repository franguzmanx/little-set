import CoreImage

// When a previously attached hand separates, follow connected photo changes
// even where the semantic matte has briefly lost both the hand and its object.
enum HeldPieces {
    private static let width=160, height=90
    private static let classify = CIColorKernel(source:"""
    kernel vec4 classify(__sample now, __sample old, __sample hand, __sample matte) {
        vec3 wall = old.rgb/max(old.a,0.001);
        vec3 diff = abs(sqrt(max(wall,0.0))-sqrt(max(now.rgb,0.0)));
        float change = max(diff.r,max(diff.g,diff.b));
        return vec4(change*step(0.52,old.a),hand.r,matte.r,1.0);
    }
    """)
    static func connected(_ camera:CIImage, _ empty:CIImage, _ hand:CIImage, _ matte:CIImage) -> CIImage? {
        let ext=camera.extent
        let down=CGAffineTransform(scaleX:CGFloat(width)/ext.width,y:CGFloat(height)/ext.height)
        guard let test=classify?.apply(extent:ext,arguments:[camera,empty,hand,matte]) else {return nil}
        let q=test.transformed(by:down)
        var bytes=[UInt8](repeating:0,count:width*height*4)
        ciContext.render(q,toBitmap:&bytes,rowBytes:width*4,bounds:CGRect(x:0,y:0,width:width,height:height),format:.RGBA8,colorSpace:nil)
        var guide=[UInt8](repeating:0,count:width*height)
        var dist=[Int](repeating:-1,count:width*height)
        var queue=[Int]()
        // Seed strictly from the detached hand mask (never from the whole torso matte,
        // otherwise a swiveling/leaning chair touching the shoulders gets flood-filled).
        for i in guide.indices where bytes[4*i]>40 && bytes[4*i+1]>70 {
            guide[i]=255; dist[i]=0; queue.append(i)
        }
        let maxSteps = 22
        var j=0
        while j<queue.count {
            let i=queue[j], d=dist[i], x=i%width, y=i/width
            j+=1
            guard d < maxSteps else { continue }
            for v in max(0,y-1)...min(height-1,y+1) {
                for u in max(0,x-1)...min(width-1,x+1) {
                    let k=v*width+u
                    if guide[k]==0 && bytes[4*k]>40 && bytes[4*k+2]<180 {
                        guide[k]=255; dist[k]=d+1; queue.append(k)
                    }
                }
            }
        }
        guard !queue.isEmpty else {return nil}
        return CIImage(bitmapData:Data(guide),bytesPerRow:width,size:CGSize(width:width,height:height),format:.L8,colorSpace:nil)
            .applyingFilter("CIMorphologyMaximum",parameters:["inputRadius":1])
            .transformed(by:down.inverted()).cropped(to:ext)
    }
}
