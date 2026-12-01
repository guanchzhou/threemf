import CoreGraphics
import Foundation
import ImageIO
import simd
import UniformTypeIdentifiers

/// Shared byte-level number parsing across 3MF, STL, and G-code scanners.
enum FastFloatParser {
    /// Parses an ASCII floating-point number from `base[start ..< end]`.
    /// Saturates exponents past `400` so pathological digit runs never overflow `Int`.
    @inline(__always)
    static func parse(base: UnsafePointer<UInt8>, start: Int, end: Int) -> Float {
        var i = start
        guard i < end else { return 0 }

        var negative = false
        if base[i] == 0x2D {
            negative = true
            i += 1
        } else if base[i] == 0x2B {
            i += 1
        }

        var intPart: Double = 0
        while i < end, base[i] >= 0x30, base[i] <= 0x39 {
            intPart = intPart * 10 + Double(base[i] - 0x30)
            i += 1
        }

        var fracPart: Double = 0
        if i < end, base[i] == 0x2E {
            i += 1
            var divisor: Double = 10
            while i < end, base[i] >= 0x30, base[i] <= 0x39 {
                fracPart += Double(base[i] - 0x30) / divisor
                divisor *= 10
                i += 1
            }
        }

        var result = intPart + fracPart
        if i < end, base[i] == 0x65 || base[i] == 0x45 {
            i += 1
            var expNeg = false
            if i < end, base[i] == 0x2D {
                expNeg = true
                i += 1
            } else if i < end, base[i] == 0x2B {
                i += 1
            }
            var exp = 0
            while i < end, base[i] >= 0x30, base[i] <= 0x39 {
                if exp <= 400 {
                    exp = exp * 10 + Int(base[i] - 0x30)
                }
                i += 1
            }
            if expNeg {
                result /= pow(10.0, Double(exp))
            } else {
                result *= pow(10.0, Double(exp))
            }
        }

        return Float(negative ? -result : result)
    }
}

/// Shared `#RRGGBB` / `#RRGGBBAA` parser for 3MF `<basematerials>` and Bambu filament palettes.
enum HexColorParser {
    static func parse(_ s: String?) -> SIMD4<Float>? {
        guard let s else { return nil }
        let utf8 = Array(s.utf8)
        guard utf8.first == 0x23, utf8.count == 7 || utf8.count == 9 else { return nil }
        var value: UInt64 = 0
        for byte in utf8.dropFirst() {
            guard let nibble = hexNibble(byte) else { return nil }
            value = (value << 4) | UInt64(nibble)
        }
        let r, g, b, a: Float
        if utf8.count == 7 {
            r = Float((value >> 16) & 0xFF) / 255
            g = Float((value >> 8) & 0xFF) / 255
            b = Float(value & 0xFF) / 255
            a = 1
        } else {
            r = Float((value >> 24) & 0xFF) / 255
            g = Float((value >> 16) & 0xFF) / 255
            b = Float((value >> 8) & 0xFF) / 255
            a = Float(value & 0xFF) / 255
        }
        return SIMD4<Float>(r, g, b, a)
    }

    @inline(__always)
    static func hexNibble(_ byte: UInt8) -> Int? {
        switch byte {
        case 0x30 ... 0x39: Int(byte - 0x30)
        case 0x41 ... 0x46: Int(byte - 0x41 + 10)
        case 0x61 ... 0x66: Int(byte - 0x61 + 10)
        default: nil
        }
    }
}

/// Decodes standard XML named and numeric character references (`&amp;`, `&#38;`, `&#x26;`).
enum XMLEntityDecoder {
    static func decode(_ input: String) -> String {
        guard input.utf8.contains(0x26) else { return input } // Fast path when no '&'
        var out = String()
        out.reserveCapacity(input.utf8.count)
        var i = input.startIndex
        while i < input.endIndex {
            let ch = input[i]
            guard ch == "&" else {
                out.append(ch)
                i = input.index(after: i)
                continue
            }
            let entityStart = input.index(after: i)
            var cursor = entityStart
            var steps = 0
            while cursor < input.endIndex, input[cursor] != ";", steps < 12 {
                cursor = input.index(after: cursor)
                steps += 1
            }
            if cursor < input.endIndex, input[cursor] == ";",
               let decoded = resolveEntity(input[entityStart ..< cursor])
            {
                out.append(decoded)
                i = input.index(after: cursor)
            } else {
                out.append(ch)
                i = entityStart
            }
        }
        return out
    }

    private static func resolveEntity(_ token: Substring) -> Character? {
        switch token {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        default: break
        }
        guard token.first == "#" else { return nil }
        let body = token.dropFirst()
        let codePoint: UInt32? = if body.first == "x" || body.first == "X" {
            UInt32(body.dropFirst(), radix: 16)
        } else {
            UInt32(body, radix: 10)
        }
        guard let cp = codePoint, cp > 0, let scalar = UnicodeScalar(cp) else {
            return nil
        }
        return Character(scalar)
    }
}

/// Encodes a `CGImage` directly to PNG bytes via ImageIO without AppKit / TIFF intermediates.
public enum PNGDataEncoder {
    public static func encode(_ image: CGImage) -> Data? {
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            buffer,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return buffer as Data
    }
}
