//
//  M3U8AESDecryptor.swift
//  wBlockCoreService
//
//  Hardware-accelerated AES-128-CBC HLS segment decryption via Apple CommonCrypto.
//

import CommonCrypto
import Foundation

/// AES-128-CBC HLS segment decryption using Apple's CommonCrypto.
public enum M3U8AESDecryptor {
    public static func decrypt(
        _ encrypted: Data,
        key: Data,
        ivHex: String?,
        mediaSequence: UInt64
    ) throws -> Data {
        guard key.count == kCCKeySizeAES128 else {
            throw M3U8ParserError.invalidAESKeyLength(key.count)
        }
        guard !encrypted.isEmpty else { return encrypted }

        let ivData = makeIV(ivHex: ivHex, mediaSequence: mediaSequence)
        let outCapacity = encrypted.count + kCCBlockSizeAES128
        var outBytes = Data(count: outCapacity)
        var outLength: size_t = 0

        let status: CCCryptorStatus = outBytes.withUnsafeMutableBytes { outBuf in
            encrypted.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    ivData.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress,
                            kCCKeySizeAES128,
                            ivBuf.baseAddress,
                            inBuf.baseAddress,
                            encrypted.count,
                            outBuf.baseAddress,
                            outCapacity,
                            &outLength
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else {
            throw M3U8ParserError.decryptionFailed(status)
        }
        outBytes.count = outLength
        return outBytes
    }

    public static func makeIV(ivHex: String?, mediaSequence: UInt64) -> Data {
        if let ivHex {
            let trimmed = ivHex.trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X")
                ? String(trimmed.dropFirst(2))
                : trimmed
            if !stripped.isEmpty {
                let padded = stripped.count < 32
                    ? String(repeating: "0", count: 32 - stripped.count) + stripped
                    : String(stripped.suffix(32))
                var bytes = [UInt8]()
                bytes.reserveCapacity(16)
                var idx = padded.startIndex
                for _ in 0..<16 {
                    let next = padded.index(idx, offsetBy: 2)
                    bytes.append(UInt8(padded[idx..<next], radix: 16) ?? 0)
                    idx = next
                }
                if bytes.count == 16 {
                    return Data(bytes)
                }
            }
        }

        // RFC 8216 Section 5.2: 128-bit unsigned big-endian Media Sequence Number.
        var iv = Data(count: 16)
        var bigEndianSeq = mediaSequence.bigEndian
        withUnsafeBytes(of: &bigEndianSeq) { seqBytes in
            iv.replaceSubrange(8..<16, with: seqBytes)
        }
        return iv
    }
}
