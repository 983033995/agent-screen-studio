import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum AppIconGenerator {
    struct IconSpec: Sendable {
        let filename: String
        let pixelSize: Int
    }

    static let specs: [IconSpec] = [
        IconSpec(filename: "icon_16x16.png", pixelSize: 16),
        IconSpec(filename: "icon_16x16@2x.png", pixelSize: 32),
        IconSpec(filename: "icon_32x32.png", pixelSize: 32),
        IconSpec(filename: "icon_32x32@2x.png", pixelSize: 64),
        IconSpec(filename: "icon_128x128.png", pixelSize: 128),
        IconSpec(filename: "icon_128x128@2x.png", pixelSize: 256),
        IconSpec(filename: "icon_256x256.png", pixelSize: 256),
        IconSpec(filename: "icon_256x256@2x.png", pixelSize: 512),
        IconSpec(filename: "icon_512x512.png", pixelSize: 512),
        IconSpec(filename: "icon_512x512@2x.png", pixelSize: 1024),
    ]

    static var artworkURL: URL? {
        // .app ships a regular resource; the command-line SwiftPM build uses its module bundle.
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        return bundle.url(forResource: "StudioIcon", withExtension: "png")
    }

    static func generateIconset(at dirURL: URL) throws {
        guard let url = artworkURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        for spec in specs {
            let output = dirURL.appendingPathComponent(spec.filename)
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: spec.pixelSize
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        }
    }
}
