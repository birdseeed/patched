// Licensed under GPL-3.0-only. See LICENSE.
// The brand icon fills its whole canvas. macOS app icons don't: the rounded square is 824 pixels wide,
// centred on a clear 1024 pixel canvas. Without that margin the icon looks bigger than its neighbours.
//   app-icon.swift render <brand.png> <canvas.png>   draw the brand icon at the macOS size
//   app-icon.swift check <icon.png>                  refuse a 1024 pixel icon without the margin
import CoreGraphics
import Foundation
import ImageIO

let canvas = 1024
let body = 824
let margin = (canvas - body) / 2

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func load(_ path: String) -> CGImage {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { fail("Cannot read icon: \(path)") }
    guard image.width == canvas, image.height == canvas else {
        fail("Icon is \(image.width) x \(image.height), expected \(canvas) x \(canvas): \(path)")
    }
    return image
}

func draw(_ image: CGImage, in rect: CGRect) -> CGContext {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: canvas, height: canvas, bitsPerComponent: 8, bytesPerRow: canvas * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        fail("Cannot create the icon canvas")
    }
    context.interpolationQuality = .high
    context.draw(image, in: rect)
    return context
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch (arguments.first, arguments.count) {
case ("render", 3):
    let context = draw(load(arguments[1]), in: CGRect(x: margin, y: margin, width: body, height: body))
    guard let output = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: arguments[2]) as CFURL,
                                                            "public.png" as CFString, 1, nil) else {
        fail("Cannot write icon: \(arguments[2])")
    }
    CGImageDestinationAddImage(destination, output, nil)
    guard CGImageDestinationFinalize(destination) else { fail("Cannot write icon: \(arguments[2])") }
case ("check", 2):
    let context = draw(load(arguments[1]), in: CGRect(x: 0, y: 0, width: canvas, height: canvas))
    guard let data = context.data else { fail("Cannot read icon pixels") }
    let pixels = data.assumingMemoryBound(to: UInt8.self)
    var (left, top, right, bottom) = (canvas, canvas, -1, -1)
    for y in 0..<canvas {
        for x in 0..<canvas where pixels[y * context.bytesPerRow + x * 4 + 3] > 127 {
            left = min(left, x); right = max(right, x)
            top = min(top, y); bottom = max(bottom, y)
        }
    }
    let far = canvas - 1
    // One pixel either way allows for smoothing at the edge.
    guard [left, top, far - right, far - bottom].allSatisfy({ abs($0 - margin) <= 1 }) else {
        fail("App icon margins are \(left), \(top), \(far - right), \(far - bottom) pixels, expected \(margin) on every side")
    }
    print("App icon has the standard macOS margin.")
default:
    fail("usage: app-icon.swift render <brand.png> <canvas.png> | check <icon.png>")
}
