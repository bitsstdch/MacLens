// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreGraphics

func rgba(_ hex: UInt32, _ alpha: Double = 1) -> CGColor {
    CGColor(srgbRed: Double(hex >> 16)/255, green:Double((hex >> 8) & 255)/255,blue:Double(hex & 255)/255,alpha:alpha)
}
func makeIcon(_ n: Int, _ name: String) throws {
    let space = CGColorSpace(name:CGColorSpace.sRGB)!
    let c = CGContext(data:nil,width:n,height:n,bitsPerComponent:8,bytesPerRow:n*4,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.scaleBy(x:CGFloat(n)/1024,y:CGFloat(n)/1024)
    let bg = CGPath(roundedRect:CGRect(x:98,y:98,width:828,height:828),cornerWidth:192,cornerHeight:192,transform:nil)
    c.saveGState()
    c.setShadow(offset:CGSize(width:0,height:-12),blur:22,color:rgba(0x041A44,0.32))
    c.addPath(bg); c.setFillColor(rgba(0x095CBC)); c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(bg); c.clip()
    let grad = CGGradient(colorsSpace:space,colors:[rgba(0x47BEF8),rgba(0x1463DA),rgba(0x092C73)] as CFArray,locations:[0,0.48,1])!
    c.drawLinearGradient(grad,start:CGPoint(x:170,y:920),end:CGPoint(x:840,y:105),options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
    c.restoreGState()
    c.addPath(bg); c.setStrokeColor(rgba(0xffffff,0.36)); c.setLineWidth(6); c.strokePath()
    c.setLineCap(.round); c.setLineJoin(.round)
    c.saveGState()
    c.translateBy(x:512,y:512)
    for _ in 0..<4 {
        for s in [-108,0,108] {
            let x = CGFloat(s)
            c.move(to:CGPoint(x:x,y:209)); c.addLine(to:CGPoint(x:x,y:293))
        }
        c.rotate(by:.pi/2)
    }
    c.setStrokeColor(rgba(0xDAF6FF)); c.setLineWidth(31); c.strokePath()
    let chip = CGPath(roundedRect:CGRect(x:-216,y:-216,width:432,height:432),cornerWidth:79,cornerHeight:79,transform:nil)
    c.addPath(chip); c.setFillColor(rgba(0x092F76,0.78)); c.fillPath()
    c.addPath(chip); c.setStrokeColor(rgba(0xF2FCFF)); c.setLineWidth(35); c.strokePath()
    c.move(to:CGPoint(x:-149,y:-4)); c.addLine(to:CGPoint(x:-90,y:-4)); c.addLine(to:CGPoint(x:-50,y:85))
    c.addLine(to:CGPoint(x:15,y:-97)); c.addLine(to:CGPoint(x:70,y:40)); c.addLine(to:CGPoint(x:98,y:-4)); c.addLine(to:CGPoint(x:149,y:-4))
    c.setLineWidth(34); c.setStrokeColor(rgba(0x65FFE1)); c.strokePath()
    c.restoreGState()
    let png = NSBitmapImageRep(cgImage:c.makeImage()!).representation(using:.png,properties:[:])!
    try png.write(to:URL(fileURLWithPath:"build/MacLens.iconset/" + name))
}
for n in [16,32,128,256,512] {
    try makeIcon(n,"icon_\(n)x\(n).png")
    try makeIcon(n*2,"icon_\(n)x\(n)@2x.png")
}
