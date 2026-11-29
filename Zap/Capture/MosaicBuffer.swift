import Foundation

/// Pixelates an RGBA8 buffer. Row 0 is the top of the image. `bytesPerRow` may include padding.
enum MosaicBuffer {
    static func pixelate(
        pixels: inout [UInt8],
        width: Int,
        height: Int,
        bytesPerRow: Int,
        rect: CaptureGeometry.PixelRect,
        block: Int
    ) {
        pixels.withUnsafeMutableBufferPointer { buffer in
            pixelate(
                pixels: buffer,
                width: width,
                height: height,
                bytesPerRow: bytesPerRow,
                rect: rect,
                block: block
            )
        }
    }

    static func pixelate(
        pixels: UnsafeMutableBufferPointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        rect: CaptureGeometry.PixelRect,
        block: Int
    ) {
        guard width > 0, height > 0, block > 0, bytesPerRow >= width * 4 else { return }
        guard pixels.count >= bytesPerRow * height else { return }
        let area = CaptureGeometry.clamped(rect, imageWidth: width, imageHeight: height)
        guard !area.isEmpty else { return }

        var y = area.y
        while y < area.y + area.height {
            let blockHeight = min(block, area.y + area.height - y)
            var x = area.x
            while x < area.x + area.width {
                let blockWidth = min(block, area.x + area.width - x)
                var red = 0, green = 0, blue = 0, alpha = 0
                for row in y..<(y + blockHeight) {
                    let rowStart = row * bytesPerRow + x * 4
                    for column in 0..<blockWidth {
                        let index = rowStart + column * 4
                        red += Int(pixels[index])
                        green += Int(pixels[index + 1])
                        blue += Int(pixels[index + 2])
                        alpha += Int(pixels[index + 3])
                    }
                }
                let count = blockWidth * blockHeight
                let average = (UInt8(red / count), UInt8(green / count), UInt8(blue / count), UInt8(alpha / count))
                for row in y..<(y + blockHeight) {
                    let rowStart = row * bytesPerRow + x * 4
                    for column in 0..<blockWidth {
                        let index = rowStart + column * 4
                        pixels[index] = average.0
                        pixels[index + 1] = average.1
                        pixels[index + 2] = average.2
                        pixels[index + 3] = average.3
                    }
                }
                x += blockWidth
            }
            y += blockHeight
        }
    }
}
