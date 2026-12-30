import Foundation
import Security

/// NCBL v3 封装的纯 Swift 实现（官方桌面端 clientlog 加密日志格式）。
///
/// 协议事实（互操作必需参数，独立重写，未复制任何参考实现代码）：
/// - 明文 body 为记录串 `<unix秒>\u{01}<action>\u{01}<JSON>`，经 zstd 压缩后
///   按 0x8000 字节切帧，每帧用 keyA 做裸 ChaCha20（每帧从同一 counter 重启流）。
/// - meta JSON 不压缩，用 keyB 做裸 ChaCha20；keyB 是 keyA 经 256 位裸模幂
///   （无 padding，e=65537）包裹的结果，服务端可反解，仅防明文直读。
/// - iOS 系统框架无 zstd 压缩 API，这里写出合法的 zstd 帧（原始块），
///   服务端按标准 zstd 解压；载荷为几百字节日志，不压缩的体积代价可忽略。
enum NCBLCrypto {
    static let maxFrameSize = 0x8000
    private static let metaBlockType: UInt16 = 0x4343
    private static let headerFixedLength = 70
    /// 256 位模数（大端字节序），e = 65537。
    private static let rsaModulus: [UInt8] = [
        0xfd, 0x90, 0xbd, 0x46, 0x6f, 0xf9, 0xbc, 0x8a,
        0x3f, 0xec, 0x2f, 0xbc, 0xf2, 0x63, 0xb9, 0x0d,
        0x5c, 0x56, 0x48, 0x79, 0xfa, 0x5d, 0x7a, 0xab,
        0x89, 0xb3, 0x1c, 0x1d, 0x5c, 0xb4, 0x13, 0x9d,
    ]

    /// 打包一帧 NCBL 上传体。随机源失败时返回 nil，调用方按发送失败处理。
    static func pack(meta: Data, body: Data) -> Data? {
        guard var keyA = randomBytes(32), var uuid = randomBytes(16),
              let seqBytes = randomBytes(2) else { return nil }
        // 保证 keyA 作为大整数小于模数。
        if keyA[0] >= 0xa3 { keyA[0] = 0xa2 }
        uuid[6] = (uuid[6] & 0x0f) | 0x40
        uuid[8] = (uuid[8] & 0x3f) | 0x80
        let baseSeq = UInt32(seqBytes[0]) | (UInt32(seqBytes[1]) << 8)
        return pack(meta: meta, body: body, keyA: keyA, uuid: uuid,
                    baseSeq: baseSeq, maxFrameSize: maxFrameSize,
                    compress: zstdStoredFrame)
    }

    /// 可注入参数的打包核心（离线对拍测试向量用）。
    static func pack(meta: Data, body: Data, keyA: [UInt8], uuid: [UInt8],
                     baseSeq: UInt32, maxFrameSize: Int,
                     compress: (Data) -> Data) -> Data? {
        guard keyA.count == 32, uuid.count == 16, maxFrameSize > 0 else { return nil }
        let keyB = rsaWrap(keyA)
        let nonce = Array(uuid[0..<12])
        let counter = (UInt32(uuid[12]) | (UInt32(uuid[13]) << 8)
            | (UInt32(uuid[14]) << 16) | (UInt32(uuid[15]) << 24)) >> 2

        let metaCipher = chacha20(key: keyB, counter: counter, nonce: nonce, data: meta)
        guard metaCipher.count <= Int(UInt16.max),
              headerFixedLength + 4 + metaCipher.count <= Int(UInt16.max) else { return nil }
        var metaBlock = Data()
        appendUInt16LE(metaBlockType, to: &metaBlock)
        appendUInt16LE(UInt16(metaCipher.count), to: &metaBlock)
        metaBlock.append(metaCipher)
        let headerLength = headerFixedLength + metaBlock.count

        let compressed = compress(body)
        var frames = Data()
        var seq = baseSeq
        var offset = 0
        while true {
            let end = min(offset + maxFrameSize, compressed.count)
            let slice = compressed.subdata(in: offset..<end)
            let cipher = chacha20(key: keyA, counter: counter, nonce: nonce, data: slice)
            appendUInt16LE(UInt16(cipher.count), to: &frames)
            appendUInt32LE(seq, to: &frames)
            frames.append(cipher)
            seq &+= 1
            offset = end
            if offset >= compressed.count { break }
        }

        var out = Data()
        out.append(contentsOf: [0x4e, 0x43, 0x42, 0x4c]) // "NCBL"
        appendUInt32LE(3, to: &out)
        appendUInt16LE(UInt16(headerLength), to: &out)
        out.append(contentsOf: uuid)
        out.append(contentsOf: keyB)
        appendUInt32LE(baseSeq, to: &out)
        appendUInt32LE(seq &- 1, to: &out)
        appendUInt32LE(UInt32(frames.count), to: &out)
        out.append(metaBlock)
        out.append(frames)
        return out
    }

    // MARK: - ChaCha20（RFC 8439 裸流，无 Poly1305）

    static func chacha20(key: [UInt8], counter: UInt32, nonce: [UInt8], data: Data) -> Data {
        precondition(key.count == 32 && nonce.count == 12)
        var out = Data(count: data.count)
        let bytes = [UInt8](data)
        var offset = 0
        var blockCounter = counter
        while offset < bytes.count {
            let keystream = chachaBlock(key: key, counter: blockCounter, nonce: nonce)
            let end = min(offset + 64, bytes.count)
            for i in offset..<end {
                out[i] = bytes[i] ^ keystream[i - offset]
            }
            offset = end
            blockCounter &+= 1
        }
        return out
    }

    private static func chachaBlock(key: [UInt8], counter: UInt32, nonce: [UInt8]) -> [UInt8] {
        func load32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
            UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
        }
        var state: [UInt32] = [0x61707865, 0x3320646e, 0x79622d32, 0x6b206574]
        for i in 0..<8 { state.append(load32(key, i * 4)) }
        state.append(counter)
        for i in 0..<3 { state.append(load32(nonce, i * 4)) }

        var work = state
        func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 { (x << n) | (x >> (32 - n)) }
        func quarterRound(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            work[a] &+= work[b]; work[d] ^= work[a]; work[d] = rotl(work[d], 16)
            work[c] &+= work[d]; work[b] ^= work[c]; work[b] = rotl(work[b], 12)
            work[a] &+= work[b]; work[d] ^= work[a]; work[d] = rotl(work[d], 8)
            work[c] &+= work[d]; work[b] ^= work[c]; work[b] = rotl(work[b], 7)
        }
        for _ in 0..<10 {
            quarterRound(0, 4, 8, 12); quarterRound(1, 5, 9, 13)
            quarterRound(2, 6, 10, 14); quarterRound(3, 7, 11, 15)
            quarterRound(0, 5, 10, 15); quarterRound(1, 6, 11, 12)
            quarterRound(2, 7, 8, 13); quarterRound(3, 4, 9, 14)
        }
        var out = [UInt8](repeating: 0, count: 64)
        for i in 0..<16 {
            let value = work[i] &+ state[i]
            out[i * 4] = UInt8(value & 0xff)
            out[i * 4 + 1] = UInt8((value >> 8) & 0xff)
            out[i * 4 + 2] = UInt8((value >> 16) & 0xff)
            out[i * 4 + 3] = UInt8((value >> 24) & 0xff)
        }
        return out
    }

    // MARK: - RSA 裸模幂包裹（256 位，e = 65537）

    static func rsaWrap(_ keyA: [UInt8]) -> [UInt8] {
        precondition(keyA.count == 32)
        let base = BigUInt256(bigEndianBytes: keyA)
        let modulus = BigUInt256(bigEndianBytes: rsaModulus)
        var result = BigUInt256.one
        var factor = base
        var exponent: UInt32 = 65537
        while exponent > 0 {
            if exponent & 1 == 1 {
                result = result.multiplied(by: factor).modulo(modulus)
            }
            exponent >>= 1
            if exponent > 0 {
                factor = factor.multiplied(by: factor).modulo(modulus)
            }
        }
        return result.bigEndianBytes
    }

    // MARK: - zstd 原始块帧（合法 zstd 格式，服务端标准解压）

    /// 写出单段 zstd 帧：8 字节帧内容大小 + 原始（未压缩）块，每块 ≤128KB。
    static func zstdStoredFrame(_ data: Data) -> Data {
        var out = Data()
        out.append(contentsOf: [0x28, 0xb5, 0x2f, 0xfd]) // zstd magic
        out.append(0xe0) // FCS 字段 8 字节 + 单段标志，无字典、无校验和
        var size = UInt64(data.count)
        for _ in 0..<8 {
            out.append(UInt8(size & 0xff))
            size >>= 8
        }
        if data.isEmpty {
            out.append(contentsOf: [0x01, 0x00, 0x00]) // 末块、原始类型、长度 0
            return out
        }
        var offset = 0
        while offset < data.count {
            let end = min(offset + 131072, data.count)
            let blockSize = end - offset
            let isLast: UInt32 = end == data.count ? 1 : 0
            // 块头 3 字节小端：bit0 末块，bit1-2 类型（0=原始），bit3-23 块大小
            let header = isLast | (UInt32(blockSize) << 3)
            out.append(UInt8(header & 0xff))
            out.append(UInt8((header >> 8) & 0xff))
            out.append(UInt8((header >> 16) & 0xff))
            out.append(data.subdata(in: offset..<end))
            offset = end
        }
        return out
    }

    // MARK: - 辅助

    private static func randomBytes(_ count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return status == errSecSuccess ? bytes : nil
    }

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 24) & 0xff))
    }
}

/// 256 位无符号整数（8×UInt32 小端肢），只够 NCBL 模幂使用。
private struct BigUInt256 {
    private(set) var limbs: [UInt32] // 小端，恒 8 个

    static let one = BigUInt256(limbs: [1, 0, 0, 0, 0, 0, 0, 0])

    init(limbs: [UInt32]) {
        precondition(limbs.count == 8)
        self.limbs = limbs
    }

    init(bigEndianBytes bytes: [UInt8]) {
        precondition(bytes.count == 32)
        var limbs = [UInt32](repeating: 0, count: 8)
        for i in 0..<8 {
            let o = (7 - i) * 4
            limbs[i] = (UInt32(bytes[o]) << 24) | (UInt32(bytes[o + 1]) << 16)
                | (UInt32(bytes[o + 2]) << 8) | UInt32(bytes[o + 3])
        }
        self.limbs = limbs
    }

    var bigEndianBytes: [UInt8] {
        var out = [UInt8](repeating: 0, count: 32)
        for i in 0..<8 {
            let o = (7 - i) * 4
            out[o] = UInt8((limbs[i] >> 24) & 0xff)
            out[o + 1] = UInt8((limbs[i] >> 16) & 0xff)
            out[o + 2] = UInt8((limbs[i] >> 8) & 0xff)
            out[o + 3] = UInt8(limbs[i] & 0xff)
        }
        return out
    }

    /// 全宽乘法，返回 16 肢小端结果。
    func multiplied(by other: BigUInt256) -> [UInt32] {
        var result = [UInt32](repeating: 0, count: 16)
        for i in 0..<8 where limbs[i] != 0 {
            var carry: UInt64 = 0
            for j in 0..<8 {
                let index = i + j
                let sum = UInt64(result[index])
                    + UInt64(limbs[i]) * UInt64(other.limbs[j]) + carry
                result[index] = UInt32(sum & 0xffffffff)
                carry = sum >> 32
            }
            var index = i + 8
            while carry > 0 {
                let sum = UInt64(result[index]) + carry
                result[index] = UInt32(sum & 0xffffffff)
                carry = sum >> 32
                index += 1
            }
        }
        return result
    }
}

private extension Array where Element == UInt32 {
    /// 16 肢数对 256 位模数取余（逐位长除法，规模小、足够快）。
    func modulo(_ modulus: BigUInt256) -> BigUInt256 {
        var remainder = [UInt32](repeating: 0, count: 9) // 余数 < 2×模数，需 9 肢
        let totalBits = count * 32
        for bit in stride(from: totalBits - 1, through: 0, by: -1) {
            // remainder <<= 1
            var carry: UInt32 = 0
            for i in 0..<9 {
                let next = remainder[i] >> 31
                remainder[i] = (remainder[i] << 1) | carry
                carry = next
            }
            if (self[bit / 32] >> UInt32(bit % 32)) & 1 == 1 {
                remainder[0] |= 1
            }
            if remainder.isAtLeast(modulus) {
                remainder.subtract(modulus)
            }
        }
        return BigUInt256(limbs: Array(remainder[0..<8]))
    }

    func isAtLeast(_ modulus: BigUInt256) -> Bool {
        if count > 8 && self[8] != 0 { return true }
        for i in stride(from: 7, through: 0, by: -1) {
            if self[i] != modulus.limbs[i] { return self[i] > modulus.limbs[i] }
        }
        return true
    }

    mutating func subtract(_ modulus: BigUInt256) {
        var borrow: Int64 = 0
        for i in 0..<8 {
            let diff = Int64(self[i]) - Int64(modulus.limbs[i]) - borrow
            if diff < 0 {
                self[i] = UInt32(diff + (1 << 32))
                borrow = 1
            } else {
                self[i] = UInt32(diff)
                borrow = 0
            }
        }
        if borrow > 0 && count > 8 {
            self[8] &-= 1
        }
    }
}
