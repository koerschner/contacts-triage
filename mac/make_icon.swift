// Draws AppIcon.png (1024 px): a blue squircle with a white contact card and a green check. Run: swift make_icon.swift
import AppKit
let s: CGFloat = 1024
let img = NSImage(size: NSSize(width: s, height: s))
img.lockFocus()
let r = NSRect(x: 100, y: 100, width: 824, height: 824)
let sq = NSBezierPath(roundedRect: r, xRadius: 185, yRadius: 185)
NSGradient(starting: NSColor(red: 0.16, green: 0.55, blue: 0.98, alpha: 1), ending: NSColor(red: 0.05, green: 0.30, blue: 0.75, alpha: 1))!.draw(in: sq, angle: -90)
// back card, tilted, faded
NSGraphicsContext.current!.saveGraphicsState()
let t = NSAffineTransform(); t.translateX(by: 512, yBy: 512); t.rotate(byDegrees: 9); t.translateX(by: -512, yBy: -512); t.concat()
NSColor(white: 1, alpha: 0.35).setFill(); NSBezierPath(roundedRect: NSRect(x: 250, y: 300, width: 524, height: 440), xRadius: 50, yRadius: 50).fill()
NSGraphicsContext.current!.restoreGraphicsState()
// front card
NSColor.white.setFill(); NSBezierPath(roundedRect: NSRect(x: 230, y: 270, width: 524, height: 440), xRadius: 50, yRadius: 50).fill()
let ink = NSColor(red: 0.10, green: 0.36, blue: 0.80, alpha: 1); ink.setFill()
NSBezierPath(ovalIn: NSRect(x: 300, y: 470, width: 150, height: 150)).fill()
NSBezierPath(roundedRect: NSRect(x: 270, y: 330, width: 210, height: 120), xRadius: 60, yRadius: 60).fill()
NSColor(white: 0.82, alpha: 1).setFill()
for (y, w) in [(560, 200), (500, 160), (440, 180)] { NSBezierPath(roundedRect: NSRect(x: 510, y: y, width: w, height: 34), xRadius: 17, yRadius: 17).fill() }
// check badge
NSColor(red: 0.20, green: 0.78, blue: 0.35, alpha: 1).setFill(); NSBezierPath(ovalIn: NSRect(x: 610, y: 190, width: 220, height: 220)).fill()
let ck = NSBezierPath(); ck.move(to: NSPoint(x: 662, y: 300)); ck.line(to: NSPoint(x: 705, y: 255)); ck.line(to: NSPoint(x: 780, y: 345))
ck.lineWidth = 30; ck.lineCapStyle = .round; ck.lineJoinStyle = .round; NSColor.white.setStroke(); ck.stroke()
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "AppIcon.png"))
