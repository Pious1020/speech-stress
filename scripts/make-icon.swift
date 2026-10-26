import AppKit
let folder = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
for (name,size) in [("icon_16x16",16),("icon_16x16@2x",32),("icon_32x32",32),("icon_32x32@2x",64),("icon_128x128",128),("icon_128x128@2x",256),("icon_256x256",256),("icon_256x256@2x",512),("icon_512x512",512),("icon_512x512@2x",1024)] {
    let image = NSImage(size:NSSize(width:size,height:size))
    image.lockFocus()
    let scale = Double(size)/1024
    let frame = NSRect(x:65*scale,y:65*scale,width:894*scale,height:894*scale)
    let shape = NSBezierPath(roundedRect:frame,xRadius:205*scale,yRadius:205*scale)
    NSGradient(colors:[NSColor(calibratedRed:0.04,green:0.37,blue:0.41,alpha:1),NSColor(calibratedRed:0.03,green:0.17,blue:0.25,alpha:1)])!.draw(in:shape,angle:70)
    let wave = NSBezierPath(); wave.lineWidth = 33*scale; wave.lineCapStyle = .round; wave.lineJoinStyle = .round
    let heights = [25.0,85,160,245,180,95,40]
    for (i,height) in heights.enumerated() {
        let x = (260+Double(i)*84)*scale
        wave.move(to:NSPoint(x:x,y:(512-height)*scale)); wave.line(to:NSPoint(x:x,y:(512+height)*scale))
    }
    NSColor(calibratedRed:0.5,green:0.94,blue:0.86,alpha:1).setStroke(); wave.stroke()
    image.unlockFocus()
    let bitmap = NSBitmapImageRep(data:image.tiffRepresentation!)!
    try bitmap.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(name+".png"))
}
