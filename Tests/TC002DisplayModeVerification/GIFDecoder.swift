// A small, strict GIF89a decoder for the tests (Foundation only). It shares no
// code with the encoder under test.
import Foundation

struct GIFError: Error, CustomStringConvertible {
    let description: String
}

struct DecodedGIF {
    struct Frame {
        /// Row-major, logical-screen sized, "#RRGGBB"; nil is transparent.
        let pixels: [String?]
        /// Graphic control delay in 1/100 s (0 without the extension).
        let delayCentiseconds: Int
    }

    let version: String
    let width: Int
    let height: Int
    /// NETSCAPE2.0 loop count (0 = forever); nil without the extension.
    let loopCount: Int?
    let frames: [Frame]

    init(_ data: Data) throws {
        var reader = GIFReader(bytes: [UInt8](data))
        let signature = String(decoding: try reader.take(6), as: UTF8.self)
        guard signature == "GIF89a" || signature == "GIF87a" else {
            throw GIFError(description: "bad signature \(signature)")
        }
        version = signature
        let width = try reader.word()
        let height = try reader.word()
        guard width > 0, height > 0 else { throw GIFError(description: "empty logical screen") }
        let packed = try reader.byte()
        _ = try reader.byte() // background colour index
        _ = try reader.byte() // aspect ratio
        let globalTable = packed & 0x80 != 0 ? try reader.colorTable(packed) : nil

        var canvas = [String?](repeating: nil, count: width * height)
        var frames: [Frame] = []
        var loopCount: Int?
        var delay = 0
        var disposal = 0
        var transparent: Int?

        while true {
            let introducer = try reader.byte()
            switch introducer {
            case 0x3B:
                guard reader.atEnd else { throw GIFError(description: "bytes after the trailer") }
                guard !frames.isEmpty else { throw GIFError(description: "no frames") }
                self.width = width
                self.height = height
                self.loopCount = loopCount
                self.frames = frames
                return
            case 0x21:
                let label = try reader.byte()
                if label == 0xF9 {
                    let block = try reader.subBlock()
                    guard block.count == 4, try reader.byte() == 0 else {
                        throw GIFError(description: "bad graphic control extension")
                    }
                    disposal = Int(block[0] >> 2 & 0x07)
                    delay = Int(block[1]) | Int(block[2]) << 8
                    transparent = block[0] & 0x01 != 0 ? Int(block[3]) : nil
                } else if label == 0xFF {
                    let name = String(decoding: try reader.subBlock(), as: UTF8.self)
                    let rest = try reader.subBlocks()
                    if name == "NETSCAPE2.0" {
                        guard rest.count >= 3, rest[0] == 1 else {
                            throw GIFError(description: "bad loop extension")
                        }
                        loopCount = Int(rest[1]) | Int(rest[2]) << 8
                    }
                } else {
                    _ = try reader.subBlocks()
                }
            case 0x2C:
                let left = try reader.word(), top = try reader.word()
                let w = try reader.word(), h = try reader.word()
                guard w > 0, h > 0, left + w <= width, top + h <= height else {
                    throw GIFError(description: "frame \(frames.count) does not fit the logical screen")
                }
                let flags = try reader.byte()
                let local = flags & 0x80 != 0 ? try reader.colorTable(flags) : nil
                guard let table = local ?? globalTable else {
                    throw GIFError(description: "frame \(frames.count) has no colour table")
                }
                let minimumCodeSize = Int(try reader.byte())
                let indices = try Self.decompress(
                    try reader.subBlocks(), minimumCodeSize: minimumCodeSize, count: w * h
                )
                let interlaced = flags & 0x40 != 0
                let rows = interlaced
                    ? [(0, 8), (4, 8), (2, 4), (1, 2)].flatMap { Array(stride(from: $0.0, to: h, by: $0.1)) }
                    : Array(0..<h)

                let previous = canvas
                for (sourceRow, row) in rows.enumerated() {
                    for column in 0..<w {
                        let index = indices[sourceRow * w + column]
                        if index == transparent { continue }
                        guard index < table.count else {
                            throw GIFError(description: "colour index \(index) is outside the table")
                        }
                        canvas[(top + row) * width + left + column] = table[index]
                    }
                }
                frames.append(Frame(pixels: canvas, delayCentiseconds: delay))
                if disposal == 2 {
                    for row in top..<(top + h) {
                        for column in left..<(left + w) { canvas[row * width + column] = nil }
                    }
                } else if disposal == 3 {
                    canvas = previous
                }
                delay = 0
                disposal = 0
                transparent = nil
            default:
                throw GIFError(description: "unknown block \(introducer)")
            }
        }
    }

    /// Variable-width LZW as used by GIF (LSB first, codes up to 12 bits).
    private static func decompress(_ data: [UInt8], minimumCodeSize: Int, count: Int) throws -> [Int] {
        guard (2...8).contains(minimumCodeSize) else {
            throw GIFError(description: "bad LZW minimum code size \(minimumCodeSize)")
        }
        let clear = 1 << minimumCodeSize
        let end = clear + 1
        let initial = (0..<clear).map { [$0] } + [[], []]
        var table = initial
        var codeSize = minimumCodeSize + 1
        var previous: [Int]?
        var output: [Int] = []
        var accumulator = 0, bits = 0, position = 0

        while true {
            while bits < codeSize {
                guard position < data.count else { throw GIFError(description: "LZW has no end code") }
                accumulator |= Int(data[position]) << bits
                bits += 8
                position += 1
            }
            let code = accumulator & ((1 << codeSize) - 1)
            accumulator >>= codeSize
            bits -= codeSize

            if code == end { break }
            if code == clear {
                table = initial
                codeSize = minimumCodeSize + 1
                previous = nil
                continue
            }
            let entry: [Int]
            if code < table.count {
                entry = table[code]
            } else if code == table.count, let previous {
                entry = previous + [previous[0]]
            } else {
                throw GIFError(description: "invalid LZW code \(code)")
            }
            output += entry
            if let previous, table.count < 4096 {
                table.append(previous + [entry[0]])
                if table.count == 1 << codeSize, codeSize < 12 { codeSize += 1 }
            }
            previous = entry
        }
        guard output.count == count else {
            throw GIFError(description: "LZW produced \(output.count) pixels, expected \(count)")
        }
        return output
    }
}

private struct GIFReader {
    let bytes: [UInt8]
    var offset = 0

    var atEnd: Bool { offset == bytes.count }

    mutating func take(_ count: Int) throws -> [UInt8] {
        guard offset + count <= bytes.count else { throw GIFError(description: "truncated GIF") }
        defer { offset += count }
        return Array(bytes[offset..<(offset + count)])
    }

    mutating func byte() throws -> UInt8 { try take(1)[0] }

    mutating func word() throws -> Int {
        let pair = try take(2)
        return Int(pair[0]) | Int(pair[1]) << 8
    }

    mutating func colorTable(_ flags: UInt8) throws -> [String] {
        let raw = try take(3 * (2 << Int(flags & 0x07)))
        return stride(from: 0, to: raw.count, by: 3).map {
            String(format: "#%02X%02X%02X", raw[$0], raw[$0 + 1], raw[$0 + 2])
        }
    }

    mutating func subBlock() throws -> [UInt8] { try take(Int(try byte())) }

    mutating func subBlocks() throws -> [UInt8] {
        var result: [UInt8] = []
        while true {
            let block = try subBlock()
            if block.isEmpty { return result }
            result += block
        }
    }
}
