//
//  BackupCrypto.swift
//  QRScanner
//
//  备份文件加密：AES-GCM（CryptoKit）+ PBKDF2-HMAC-SHA256 派生密钥（CommonCrypto）。
//  备份文件是加密的，没有密码打不开；密码存在钥匙串里，不存在备份文件里。
//
//  文件格式：magic "QRBKP1"（6 字节）+ salt（16 字节）
//          + AES.GCM.SealedBox.combined（nonce 12 + 密文 + tag 16）。
//  没 magic 的就是旧的明文 JSON 备份，照常导入。
//

import CommonCrypto
import CryptoKit
import Foundation
import Security

enum BackupCrypto {
    static let magic = Data("QRBKP1".utf8)
    static let saltLength = 16
    static let keyLength = 32
    static let pbkdf2Iterations = 100_000

    /// 是不是加密备份（看文件头有没有 magic）
    static func isEncrypted(_ data: Data) -> Bool {
        data.count > magic.count && data.prefix(magic.count) == magic
    }

    /// 加密：随机 salt 派生密钥，AES-GCM 加密，返回 magic + salt + combined
    static func encrypt(_ plaintext: Data, password: String) -> Data? {
        guard let salt = randomBytes(count: saltLength),
              let key = deriveKey(password: password, salt: salt) else { return nil }
        guard let sealed = try? AES.GCM.seal(plaintext, using: SymmetricKey(data: key)),
              let combined = sealed.combined else { return nil }
        var out = magic
        out.append(salt)
        out.append(combined)
        return out
    }

    /// 解密：密码不对或文件被改过都会失败（AES-GCM 自带校验），返回 nil
    static func decrypt(_ data: Data, password: String) -> Data? {
        guard isEncrypted(data), data.count > magic.count + saltLength else { return nil }
        let salt = data.subdata(in: magic.count..<(magic.count + saltLength))
        let combined = data.subdata(in: (magic.count + saltLength)..<data.count)
        guard let key = deriveKey(password: password, salt: salt),
              let sealed = try? AES.GCM.SealedBox(combined: combined) else { return nil }
        return try? AES.GCM.open(sealed, using: SymmetricKey(data: key))
    }

    // MARK: - 密钥派生（PBKDF2-HMAC-SHA256，10 万次迭代）

    private static func deriveKey(password: String, salt: Data) -> Data? {
        guard let passwordData = password.data(using: .utf8),
              !passwordData.isEmpty, !salt.isEmpty else { return nil }
        var derived = Data(count: keyLength)
        let status: Int32 = derived.withUnsafeMutableBytes { derivedPtr in
            guard let derivedBase = derivedPtr.baseAddress else { return Int32(kCCParamError) }
            return salt.withUnsafeBytes { saltPtr in
                guard let saltBase = saltPtr.baseAddress else { return Int32(kCCParamError) }
                return passwordData.withUnsafeBytes { pwPtr in
                    guard let pwBase = pwPtr.baseAddress else { return Int32(kCCParamError) }
                    return CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwBase.assumingMemoryBound(to: CChar.self),
                        passwordData.count,
                        saltBase.assumingMemoryBound(to: UInt8.self),
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(pbkdf2Iterations),
                        derivedBase.assumingMemoryBound(to: UInt8.self),
                        keyLength
                    )
                }
            }
        }
        return status == kCCSuccess ? derived : nil
    }

    private static func randomBytes(count: Int) -> Data? {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        return status == errSecSuccess ? data : nil
    }
}

/// 备份密码存钥匙串（本机专用，不随 iCloud 同步、不进备份）。
/// 换手机后钥匙串里没有密码，导入加密备份时要手动输入密码。
enum BackupPasswordStore {
    private static let service = "com.shidongliang.qrscanner.backup-password"
    private static let account = "backup-password"

    static var password: String? { load() }

    static func save(_ password: String) -> Bool {
        guard let data = password.data(using: .utf8) else { return false }
        delete()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let password = String(data: data, encoding: .utf8) else { return nil }
        return password
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
