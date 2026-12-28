import Foundation

/// A minimal GIF89a writer for the small sprites sent to TC002: full frames,
/// at most four colours, looping forever.
enum TC002GIF {
    struct Frame {
        /// Row-major "#RRGGBB" colours, `width * height` of them.
        let pixels: [String]
        let milliseconds: Int
    }

    static func dataURL(width: Int, height: Int, frames: [Frame]) -> String {
        "data:image/gif;base64," + encode(width: width, height: height, frames: frames).base64EncodedString()
    }

    static func encode(width: Int, height: Int, frames: [Frame]) -> Data {
        var palette: [String] = []
        for color in frames.flatMap(\.pixels) where !palette.contains(color) {
            palette.append(color)
        }
        precondition(palette.count <= 4, "TC002 sprites use at most four colours")

        var bytes = Array("GIF89a".utf8)
        bytes += word(width) + word(height)
        bytes += [0x91, 0, 0] // global table of four colours
        for index in 0..<4 {
            let value = index < palette.count ? UInt32(palette[index].dropFirst(), radix: 16) ?? 0 : 0
            bytes += [UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
        }
        bytes += [0x21, 0xFF, 11] + Array("NETSCAPE2.0".utf8) + [3, 1, 0, 0, 0]

        for frame in frames {
            bytes += [0x21, 0xF9, 4, 0x04] + word(frame.milliseconds / 10) + [0, 0]
            bytes += [0x2C] + word(0) + word(0) + word(width) + word(height) + [0]
            let data = compress(frame.pixels.map { palette.firstIndex(of: $0) ?? 0 })
            bytes.append(2) // LZW minimum code size
            for start in stride(from: 0, to: data.count, by: 255) {
                let block = data[start..<min(start + 255, data.count)]
                bytes.append(UInt8(block.count))
                bytes += block
            }
            bytes.append(0)
        }
        bytes.append(0x3B)
        return Data(bytes)
    }

    private static func word(_ value: Int) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF)]
    }

    /// LZW without compression: a clear code before every two pixels keeps the
    /// code width at three bits, which is plenty for sprites this small.
    private static func compress(_ indices: [Int]) -> [UInt8] {
        let clear = 4
        let end = 5
        var codes: [Int] = []
        for (position, index) in indices.enumerated() {
            if position % 2 == 0 { codes.append(clear) }
            codes.append(index)
        }
        codes.append(end)

        var output: [UInt8] = []
        var accumulator = 0
        var bits = 0
        for code in codes {
            accumulator |= code << bits
            bits += 3
            while bits >= 8 {
                output.append(UInt8(accumulator & 0xFF))
                accumulator >>= 8
                bits -= 8
            }
        }
        if bits > 0 { output.append(UInt8(accumulator & 0xFF)) }
        return output
    }
}
