import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif

/// Minimal AES-128 CBC decryption (PKCS#7), pure Swift so it behaves the same on
/// macOS and Linux. HLS segments are small, so table-based decryption is plenty fast.
public enum AES128 {
    public enum Failure: Error { case badKeyLength, badIVLength, badDataLength, badPadding }

    public static func decryptCBC(_ data: [UInt8], key: [UInt8], iv: [UInt8], removePadding: Bool = true) throws -> [UInt8] {
        guard key.count == 16 else { throw Failure.badKeyLength }
        guard iv.count == 16 else { throw Failure.badIVLength }
        guard data.count % 16 == 0 else { throw Failure.badDataLength }
        if data.isEmpty { return [] }
        #if canImport(CommonCrypto)
        // Hardware-accelerated path on Apple platforms.
        if let fast = commonCryptoDecrypt(data, key: key, iv: iv, removePadding: removePadding) { return fast }
        #endif
        let rk = expandKey(key)
        var out = [UInt8](repeating: 0, count: data.count)
        var prev = iv
        var block = [UInt8](repeating: 0, count: 16)
        var offset = 0
        while offset < data.count {
            for i in 0..<16 { block[i] = data[offset + i] }
            let plain = decryptBlock(block, rk)
            for i in 0..<16 { out[offset + i] = plain[i] ^ prev[i] }
            for i in 0..<16 { prev[i] = data[offset + i] }
            offset += 16
        }
        guard removePadding else { return out }
        guard let pad = out.last, pad >= 1, pad <= 16, Int(pad) <= out.count else { throw Failure.badPadding }
        return Array(out.dropLast(Int(pad)))
    }

    #if canImport(CommonCrypto)
    private static func commonCryptoDecrypt(_ data: [UInt8], key: [UInt8], iv: [UInt8], removePadding: Bool) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let options = CCOptions(removePadding ? kCCOptionPKCS7Padding : 0)
        let status = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), options,
                             key, key.count, iv, data, data.count, &out, out.count, &moved)
        guard status == kCCSuccess else { return nil }
        return Array(out.prefix(moved))
    }
    #endif

    // MARK: Internals

    private static let sbox: [UInt8] = {
        // Generate the S-box instead of embedding 256 constants.
        var s = [UInt8](repeating: 0, count: 256)
        var p: UInt8 = 1, q: UInt8 = 1
        repeat {
            p = p ^ (p << 1) ^ ((p & 0x80) != 0 ? 0x1B : 0)
            q ^= q << 1; q ^= q << 2; q ^= q << 4
            if q & 0x80 != 0 { q ^= 0x09 }
            let x = q ^ rotl(q, 1) ^ rotl(q, 2) ^ rotl(q, 3) ^ rotl(q, 4)
            s[Int(p)] = x ^ 0x63
        } while p != 1
        s[0] = 0x63
        return s
    }()

    private static let invSbox: [UInt8] = {
        var inv = [UInt8](repeating: 0, count: 256)
        for (i, v) in sbox.enumerated() { inv[Int(v)] = UInt8(i) }
        return inv
    }()

    private static func rotl(_ x: UInt8, _ n: UInt8) -> UInt8 { (x << n) | (x >> (8 - n)) }

    private static func xtime(_ x: UInt8) -> UInt8 { (x << 1) ^ ((x & 0x80) != 0 ? 0x1B : 0) }

    private static func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        var a = a, b = b, r: UInt8 = 0
        while b != 0 {
            if b & 1 != 0 { r ^= a }
            a = xtime(a)
            b >>= 1
        }
        return r
    }

    private static func expandKey(_ key: [UInt8]) -> [[UInt8]] {
        var w = [[UInt8]](repeating: [0, 0, 0, 0], count: 44)
        for i in 0..<4 { w[i] = Array(key[(4 * i)..<(4 * i + 4)]) }
        var rcon: UInt8 = 1
        for i in 4..<44 {
            var t = w[i - 1]
            if i % 4 == 0 {
                t = [sbox[Int(t[1])] ^ rcon, sbox[Int(t[2])], sbox[Int(t[3])], sbox[Int(t[0])]]
                rcon = xtime(rcon)
            }
            w[i] = (0..<4).map { w[i - 4][$0] ^ t[$0] }
        }
        // Round keys as 11 x 16 bytes.
        return (0..<11).map { r in (0..<4).flatMap { w[4 * r + $0] } }
    }

    private static func decryptBlock(_ input: [UInt8], _ rk: [[UInt8]]) -> [UInt8] {
        var s = input
        addRoundKey(&s, rk[10])
        for round in stride(from: 9, through: 1, by: -1) {
            invShiftRows(&s)
            for i in 0..<16 { s[i] = invSbox[Int(s[i])] }
            addRoundKey(&s, rk[round])
            invMixColumns(&s)
        }
        invShiftRows(&s)
        for i in 0..<16 { s[i] = invSbox[Int(s[i])] }
        addRoundKey(&s, rk[0])
        return s
    }

    private static func addRoundKey(_ s: inout [UInt8], _ k: [UInt8]) {
        for i in 0..<16 { s[i] ^= k[i] }
    }

    /// State is column-major: index = 4 * column + row.
    private static func invShiftRows(_ s: inout [UInt8]) {
        let t = s
        for c in 0..<4 {
            for r in 1..<4 {
                s[4 * ((c + r) % 4) + r] = t[4 * c + r]
            }
        }
    }

    private static func invMixColumns(_ s: inout [UInt8]) {
        for c in 0..<4 {
            let a = Array(s[(4 * c)..<(4 * c + 4)])
            s[4 * c + 0] = mul(a[0], 14) ^ mul(a[1], 11) ^ mul(a[2], 13) ^ mul(a[3], 9)
            s[4 * c + 1] = mul(a[0], 9) ^ mul(a[1], 14) ^ mul(a[2], 11) ^ mul(a[3], 13)
            s[4 * c + 2] = mul(a[0], 13) ^ mul(a[1], 9) ^ mul(a[2], 14) ^ mul(a[3], 11)
            s[4 * c + 3] = mul(a[0], 11) ^ mul(a[1], 13) ^ mul(a[2], 9) ^ mul(a[3], 14)
        }
    }
}
