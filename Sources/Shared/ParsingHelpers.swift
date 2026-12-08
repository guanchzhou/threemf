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
            if result != 0 {
                if expNeg {
                    result /= pow(10.0, Double(exp))
                } else {
                    result *= pow(10.0, Double(exp))
                }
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
        guard let cp = codePoint, cp > 0, let scalar = UnicodeScalar(cp), isLegalXMLCharacter(cp) else { return nil }
        return Character(scalar)
    }

    private static func isLegalXMLCharacter(_ cp: UInt32) -> Bool {
        if cp == 0x09 || cp == 0x0A || cp == 0x0D {
            return true
        }
        if cp < 0x20 {
            return false
        }
        if cp >= 0x7F, cp <= 0x9F {
            return false
        }
        if cp >= 0xFDD0, cp <= 0xFDEF {
            return false
        }
        if (cp & 0xFFFE) == 0xFFFE {
            return false
        }
        if isBiDiFormatControl(cp) {
            return false
        }
        return true
    }

    private static func isBiDiFormatControl(_ cp: UInt32) -> Bool {
        switch cp {
        case 0x061C, 0x200E, 0x200F:
            true
        case 0x202A ... 0x202E, 0x2066 ... 0x2069:
            true
        default:
            false
        }
    }
}

/// Strips control/BiDi noise and collapses whitespace for untrusted display strings.
public enum UntrustedTextSanitizer {
    public static func singleLine(_ input: String, maxScalars: Int = 256) -> String {
        if input.isEmpty || maxScalars <= 0 {
            return ""
        }

        var out = String()
        out.reserveCapacity(min(input.utf8.count, maxScalars * 4))
        var keptCount = 0
        var pendingSpace = false
        var scalars = input.unicodeScalars.makeIterator()

        while let scalar = scalars.next() {
            if isDroppedScalar(scalar) {
                continue
            }

            if isCollapsibleWhitespace(scalar) {
                pendingSpace = keptCount > 0
                continue
            }

            if keptCount == maxScalars {
                if out.last == " " {
                    out.removeLast()
                }
                out.append("\u{2026}")
                break
            }

            if pendingSpace {
                out.append(" ")
                keptCount += 1
                pendingSpace = false
                if keptCount == maxScalars {
                    if hasMoreNonWhitespaceAhead(scalars: &scalars) {
                        out.append("\u{2026}")
                    }
                    break
                }
            }

            out.append(Character(scalar))
            keptCount += 1
            if keptCount == maxScalars, hasMoreNonWhitespaceAhead(scalars: &scalars) {
                out.append("\u{2026}")
                break
            }
        }

        if out.last == " " {
            out.removeLast()
        }
        return out
    }

    public static func terminalSafe(_ input: String, maxScalars: Int = 512) -> String {
        singleLine(input, maxScalars: maxScalars)
    }

    private static func isDroppedScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v <= 0x08 {
            return true
        }
        if v == 0x0B || v == 0x0C {
            return true
        }
        if v >= 0x0E, v <= 0x1F {
            return true
        }
        if v >= 0x7F, v <= 0x9F {
            return true
        }
        if v == 0xFEFF {
            return true
        }
        return isBiDiFormatControlScalar(v)
    }

    private static func isBiDiFormatControlScalar(_ cp: UInt32) -> Bool {
        switch cp {
        case 0x061C, 0x200E, 0x200F:
            true
        case 0x202A ... 0x202E, 0x2066 ... 0x2069:
            true
        default:
            false
        }
    }

    private static func isCollapsibleWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0D, 0x20, 0x0085, 0x2028, 0x2029:
            true
        default:
            scalar.properties.isWhitespace
        }
    }

    private static func hasMoreNonWhitespaceAhead(scalars: inout String.UnicodeScalarView.Iterator) -> Bool {
        while let scalar = scalars.next() {
            if isDroppedScalar(scalar) {
                continue
            }
            if isCollapsibleWhitespace(scalar) {
                continue
            }
            return true
        }
        return false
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
