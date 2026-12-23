import Foundation
import zlib

enum Filters {
    static func inflate(_ input: [UInt8]) -> [UInt8]? {
        guard !input.isEmpty else { return [] }
        return run(input, windowBits: 15) ?? (input.count > 2 ? run(Array(input[2...]), windowBits: -15) : nil)
    }

    private static func run(_ input: [UInt8], windowBits: Int32) -> [UInt8]? {
        var z = z_stream()
        guard inflateInit2_(&z, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&z) }
        var out: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 65536)
        var src = input
        var status = Z_OK
        src.withUnsafeMutableBufferPointer { s in
            z.next_in = s.baseAddress
            z.avail_in = uInt(s.count)
            while status == Z_OK {
                let n: Int = chunk.withUnsafeMutableBufferPointer { c in
                    z.next_out = c.baseAddress
                    z.avail_out = uInt(c.count)
                    status = zlib.inflate(&z, Z_NO_FLUSH)
                    return c.count - Int(z.avail_out)
                }
                out.append(contentsOf: chunk[0..<n])
                if n == 0 { break }
            }
        }
        // Truncated streams are common: keep what could be read.
        return status == Z_STREAM_END || !out.isEmpty ? out : nil
    }

    static func deflate(_ input: [UInt8]) -> [UInt8] {
        var size = compressBound(uLong(input.count))
        var out = [UInt8](repeating: 0, count: Int(size))
        guard compress2(&out, &size, input, uLong(input.count), 9) == Z_OK else { return [] }
        return Array(out[0..<Int(size)])
    }

    static func predictor(_ data: [UInt8], _ parms: [String: PDFObj]) -> [UInt8]? {
        let pred = parms["Predictor"]?.intValue ?? 1
        guard pred > 1 else { return data }
        let colors = parms["Colors"]?.intValue ?? 1
        let bits = parms["BitsPerComponent"]?.intValue ?? 8
        let columns = parms["Columns"]?.intValue ?? 1
        guard (1...64).contains(colors), (1...32).contains(bits), columns > 0, columns < 1 << 26 else { return nil }
        let bpp = max(1, colors * bits / 8)
        let row = (colors * bits * columns + 7) / 8
        if pred == 2 {
            guard bits == 8 else { return nil }
            var out = data
            var r = 0
            while r < out.count {
                let e = min(r + row, out.count)
                var i = r + bpp
                while i < e { out[i] = out[i] &+ out[i - bpp]; i += 1 }
                r += row
            }
            return out
        }
        var out: [UInt8] = []
        out.reserveCapacity(data.count)
        var prev = [UInt8](repeating: 0, count: row)
        var pos = 0
        while pos < data.count {
            let type = data[pos]
            pos += 1
            var cur = [UInt8](repeating: 0, count: row)
            let n = min(row, data.count - pos)
            for i in 0..<n {
                let a = i >= bpp ? Int(cur[i - bpp]) : 0
                let up = Int(prev[i])
                let c = i >= bpp ? Int(prev[i - bpp]) : 0
                let add: Int
                switch type {
                case 1: add = a
                case 2: add = up
                case 3: add = (a + up) / 2
                case 4:
                    let q = a + up - c
                    let pa = abs(q - a), pb = abs(q - up), pc = abs(q - c)
                    add = pa <= pb && pa <= pc ? a : (pb <= pc ? up : c)
                default: add = 0
                }
                cur[i] = data[pos + i] &+ UInt8(truncatingIfNeeded: add)
            }
            pos += row
            out += cur[0..<n]
            prev = cur
        }
        return out
    }

    static func lzw(_ data: [UInt8], early: Int) -> [UInt8] {
        var out: [UInt8] = []
        var table: [[UInt8]] = []
        func reset() { table = (0..<256).map { [UInt8($0)] } + [[], []] }
        reset()
        var width = 9, acc = 0, nbits = 0
        var prev: [UInt8]?
        for byte in data {
            acc = (acc << 8 | Int(byte)) & 0xFFFFFFF
            nbits += 8
            guard nbits >= width else { continue }
            let code = (acc >> (nbits - width)) & ((1 << width) - 1)
            nbits -= width
            if code == 257 { break }
            if code == 256 { reset(); width = 9; prev = nil; continue }
            let entry: [UInt8]
            if code < table.count { entry = table[code] }
            else if let q = prev { entry = q + [q[0]] }
            else { break }
            out += entry
            if let q = prev, table.count < 4096 { table.append(q + [entry[0]]) }
            prev = entry
            let n = table.count + early
            width = n >= 2048 ? 12 : n >= 1024 ? 11 : n >= 512 ? 10 : 9
        }
        return out
    }

    static func ascii85(_ data: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var group: [UInt32] = []
        func flush(_ g: [UInt32], _ n: Int) {
            var v: UInt32 = 0
            for d in g { v = v &* 85 &+ d }
            for i in 0..<n { out.append(UInt8(truncatingIfNeeded: v >> UInt32(24 - 8 * i))) }
        }
        for c in data {
            if c == 126 { break }
            if c == 122, group.isEmpty { out += [0, 0, 0, 0]; continue }
            guard c >= 33, c <= 117 else { continue }
            group.append(UInt32(c - 33))
            if group.count == 5 { flush(group, 4); group = [] }
        }
        if group.count > 1 {
            let n = group.count - 1
            while group.count < 5 { group.append(84) }
            flush(group, n)
        }
        return out
    }

    static func runLength(_ d: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var i = 0
        while i < d.count, d[i] != 128 {
            if d[i] < 128 {
                out += d[min(i + 1, d.count)..<min(i + 2 + Int(d[i]), d.count)]
                i += 2 + Int(d[i])
            } else {
                if i + 1 < d.count { out += [UInt8](repeating: d[i + 1], count: 257 - Int(d[i])) }
                i += 2
            }
        }
        return out
    }
}
