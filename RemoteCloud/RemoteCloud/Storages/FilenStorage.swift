//
//  FilenStorage.swift
//  RemoteCloud
//
//  Created by rei8 on 2019/11/22.
//  Copyright © 2019 lithium03. All rights reserved.
//

import Foundation
import os.log
import CoreData
import SwiftUI
import AuthenticationServices
import CommonCrypto
import CryptoKit
internal import openssl_kdf
internal import UniformTypeIdentifiers

struct FilenLoginView: View {
    let authContinuation: CheckedContinuation<Bool, Never>
    let callback: (String, String, String) async -> String?
    let onDismiss: () -> Void
    @State var ok = false

    @State var textEmail = ""
    @State var textPass = ""
    @State var showPassword = false
    @State var textCode = ""
    @State var useTwoFactorCode = false
    @State var errorMessage = ""
    @State var isPresent = false

    var body: some View {
        ZStack {
            Form {
                Section("email") {
                    TextField("user@example.com", text: $textEmail)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                }
                Section("Password") {
                    HStack {
                        if showPassword {
                            TextField("password", text: $textPass)
                                .textInputAutocapitalization(.never)
                                .disableAutocorrection(true)
                        } else {
                            SecureField("password", text: $textPass)
                        }
                        Button {
                            showPassword.toggle()
                        } label: {
                            Image(systemName: showPassword ? "eye.slash" : "eye")
                                .tint(showPassword ? .accentColor : .gray)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                Section("twoFactorCode") {
                    Toggle("Use twoFactor Login", isOn: $useTwoFactorCode)
                    TextField("XXXXXX", text: $textCode)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .disabled(!useTwoFactorCode)
                }
                Button("Connect") {
                    if textEmail.isEmpty {
                        return
                    }
                    if !useTwoFactorCode {
                        textCode = "XXXXXX"
                    }
                    ok = true
                    Task {
                        if let error = await callback(textEmail, textPass, textCode) {
                            errorMessage = error
                            isPresent.toggle()
                        }
                        else {
                            authContinuation.resume(returning: true)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            .disabled(ok)
            .alert("Error", isPresented: $isPresent) {
                if #available(iOS 26.0, *) {
                    Button(role: .confirm) {
                        ok = false
                    }
                } else {
                    Button("OK") {
                        ok = false
                    }
                }
            } message: {
                Text(errorMessage)
            }

            if ok {
                ProgressView()
                    .padding(30)
                    .background {
                        Color(uiColor: .systemBackground)
                            .opacity(0.9)
                    }
                    .scaleEffect(3)
                    .cornerRadius(10)
            }
        }
        .onDisappear {
            if ok { return }
            onDismiss()
        }
    }
}

public class FilenStorage: NetworkStorage, URLSessionDataDelegate {
    
    public override func getStorageType() -> CloudStorages {
        return .Filen
    }
    
    let uploadSemaphore = Semaphore(value: 5)
    
    var cache_apiKey = ""
    var cache_baseFolder = ""
    var cache_masterKeys = ""
    
    func apiKey() async -> String {
        if cache_apiKey != "" {
            return cache_apiKey
        }
        if let name = storageName {
            if let key = await getKeyChain(key: "\(name)_accessApiKey") {
                cache_apiKey = key
            }
            return cache_apiKey
        }
        else {
            return ""
        }
    }
    
    func baseFolder() async -> String {
        if cache_baseFolder != "" {
            return cache_baseFolder
        }
        if let name = storageName {
            if let uuid = await getKeyChain(key: "\(name)_accessBaseFolder") {
                cache_baseFolder = uuid
            }
            return cache_baseFolder
        }
        else {
            return ""
        }
    }
    
    func masterKeys() async -> [String] {
        if cache_masterKeys != "" {
            return cache_masterKeys.components(separatedBy: "|").reversed()
        }
        if let name = storageName {
            if let key = await getKeyChain(key: "\(name)_accessMasterKeys") {
                cache_masterKeys = key
            }
            return cache_masterKeys.components(separatedBy: "|").reversed()
        }
        else {
            return []
        }
    }
    
    // auth v3 (Argon2id): the metadata is encrypted with the DEK ("003") instead of a master key ("002"),
    // and names are hashed with an HMAC key made from the RSA private key.
    // For such an account masterKeys() ends with the DEK, so that it is the key to encrypt with (first).
    var cache_authVersion = 0
    var cache_hmacKey: String?
    
    func authVersion() async -> Int {
        if cache_authVersion != 0 {
            return cache_authVersion
        }
        if let name = storageName, let str = await getKeyChain(key: "\(name)_accessAuthVersion"), let v = Int(str) {
            cache_authVersion = v
        }
        else {
            // storages made before v3 was known
            cache_authVersion = 2
        }
        return cache_authVersion
    }
    
    func hmacKey() async -> String {
        if let cache_hmacKey {
            return cache_hmacKey
        }
        var key = ""
        if let name = storageName, let str = await getKeyChain(key: "\(name)_accessHmacKey") {
            key = str
        }
        cache_hmacKey = key
        return key
    }
    
    /// The hash of a name the server keeps to find doubles. nil: the key for it is missing (v3 without a private key).
    func nameHash(_ name: String) async -> String? {
        guard await authVersion() == 3 else {
            return hashFn(name)
        }
        let key = str2Data(await hmacKey())
        guard key.count == 32 else { return nil }
        let mac = HMAC<SHA256>.authenticationCode(for: Data(name.lowercased().utf8), using: SymmetricKey(data: key))
        return data2hex(Data(mac))
    }
    
    /// Argon2id with the parameters of Filen: 64 MiB, 3 passes, 4 lanes, 64 bytes
    func argon2id(password: Data, salt: Data) -> Data? {
        guard !salt.isEmpty, let kdf = EVP_KDF_fetch(nil, "ARGON2ID", nil) else { return nil }
        defer { EVP_KDF_free(kdf) }
        guard let ctx = EVP_KDF_CTX_new(kdf) else { return nil }
        defer { EVP_KDF_CTX_free(ctx) }
        
        // the params keep pointers only: everything stays alive until the derive
        let keys: [String] = ["pass", "salt", "iter", "lanes", "memcost", "threads"]
        let names: [UnsafeMutablePointer<CChar>?] = keys.map { strdup($0) }
        defer { names.forEach { free($0) } }
        var pass = [UInt8](password)
        if pass.isEmpty {
            pass = [0]
        }
        var saltBytes = [UInt8](salt)
        var iter: UInt32 = 3
        var lanes: UInt32 = 4
        var memcost: UInt32 = 65536
        var threads: UInt32 = 1
        var out = [UInt8](repeating: 0, count: 64)
        let passLen = password.count
        let saltLen = saltBytes.count
        let ok = pass.withUnsafeMutableBytes { passPtr in
            saltBytes.withUnsafeMutableBytes { saltPtr in
                var params = [
                    OSSL_PARAM_construct_octet_string(names[0], passPtr.baseAddress, passLen),
                    OSSL_PARAM_construct_octet_string(names[1], saltPtr.baseAddress, saltLen),
                    OSSL_PARAM_construct_uint32(names[2], &iter),
                    OSSL_PARAM_construct_uint32(names[3], &lanes),
                    OSSL_PARAM_construct_uint32(names[4], &memcost),
                    OSSL_PARAM_construct_uint32(names[5], &threads),
                    OSSL_PARAM_construct_end(),
                ]
                return EVP_KDF_derive(ctx, &out, out.count, &params) == 1
            }
        }
        return ok ? Data(out) : nil
    }
    
    /// The private exponent of an RSA key in PKCS#8 DER, without leading zero bytes
    func rsaPrivateExponent(pkcs8: Data) -> Data? {
        let bytes = [UInt8](pkcs8)
        // one element at pos: its tag, and the range of its content
        func element(_ pos: Int, _ end: Int) -> (tag: UInt8, content: Range<Int>)? {
            guard pos + 2 <= end else { return nil }
            let tag = bytes[pos]
            var len = Int(bytes[pos + 1])
            var p = pos + 2
            if len & 0x80 != 0 {
                let n = len & 0x7f
                guard n >= 1, n <= 4, p + n <= end else { return nil }
                len = 0
                for i in 0..<n {
                    len = len << 8 | Int(bytes[p + i])
                }
                p += n
            }
            guard p + len <= end else { return nil }
            return (tag, p..<(p + len))
        }
        func children(_ range: Range<Int>) -> [(tag: UInt8, content: Range<Int>)] {
            var result: [(tag: UInt8, content: Range<Int>)] = []
            var pos = range.lowerBound
            while pos < range.upperBound, let e = element(pos, range.upperBound) {
                result.append(e)
                pos = e.content.upperBound
            }
            return result
        }
        // PrivateKeyInfo { version, algorithm, OCTET STRING { RSAPrivateKey { version, n, e, d, ... } } }
        guard let outer = element(0, bytes.count), outer.tag == 0x30 else { return nil }
        guard let octets = children(outer.content).first(where: { $0.tag == 0x04 }) else { return nil }
        guard let inner = element(octets.content.lowerBound, octets.content.upperBound), inner.tag == 0x30 else { return nil }
        let fields = children(inner.content)
        guard fields.count >= 4, fields[3].tag == 0x02 else { return nil }
        let d = bytes[fields[3].content].drop(while: { $0 == 0 })
        return d.isEmpty ? nil : Data(d)
    }
    
    override func checkToken() async -> Bool {
        if await apiKey().isEmpty {
            return false
        }
        if await baseFolder().isEmpty {
            return false
        }
        return true
    }
    
    public convenience init(name: String) {
        self.init()
        service = CloudFactory.getServiceName(service: .Filen)
        storageName = name
    }
    
    func data2hex(_ data: Data) -> String {
        var hex = ""
        let table = Array("0123456789abcdef")
        for d in data {
            let hi = (Int(d) & 0xF0) >> 4
            let lo = (Int(d) & 0x0F)
            hex += String(table[hi]) + String(table[lo])
        }
        return hex
    }
    
    func str2Data(_ str: some StringProtocol) -> Data {
        var data = Data()
        var tmp: UInt8 = 0
        for (i, c) in str.enumerated() {
            if c >= "0" && c <= "9" {
                tmp |= c.asciiValue! - Character("0").asciiValue!
            }
            else if c >= "a" && c <= "f" {
                tmp |= c.asciiValue! - Character("a").asciiValue! + 10
            }
            else if c >= "A" && c <= "F" {
                tmp |= c.asciiValue! - Character("A").asciiValue! + 10
            }
            else {
                continue
            }
            if i % 2 == 1 {
                data.append(tmp)
                tmp = 0
            }
            else {
                tmp <<= 4
            }
        }
        return data
    }
    
    func pbkdf2(password: String, salt: Data, iterations: UInt32) -> Data {
        let passwordArray = Array(password.utf8)
        let saltBuffer = [UInt8](salt)
        var hashed = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
        
        let result = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            passwordArray, passwordArray.count,
            saltBuffer, saltBuffer.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512),
            iterations,
            &hashed, hashed.count
        )
        
        guard result == kCCSuccess else { fatalError("pbkdf2 error") }
        return Data(hashed)
    }
    
    func pbkdf2(key: String) -> Data {
        let keyArray = Array(key.utf8)
        let saltBuffer = keyArray
        let hashedLen = Int(CC_SHA256_DIGEST_LENGTH)
        var hashed = [UInt8](repeating: 0, count: hashedLen)
        
        let result = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            keyArray, keyArray.count,
            saltBuffer, saltBuffer.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512),
            1,
            &hashed, hashedLen
        )
        
        guard result == kCCSuccess else { fatalError("pbkdf2 error") }
        return Data(hashed)
    }
    
    func sha512(_ str: String) -> Data {
        return sha512(str.data(using: .utf8)!)
    }
    
    func sha512(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
        data.withUnsafeBytes { bytes in
            if let baseAddress = bytes.baseAddress {
                _ = CC_SHA512(baseAddress, CC_LONG(data.count), &digest)
            }
        }
        return Data(digest)
    }
    
    func sha1(_ str: String) -> Data {
        return sha1(str.data(using: .utf8)!)
    }
    
    func sha1(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        data.withUnsafeBytes { bytes in
            if let baseAddress = bytes.baseAddress {
                _ = CC_SHA1(baseAddress, CC_LONG(data.count), &digest)
            }
        }
        return Data(digest)
    }
    
    func hashFn(_ str: String) -> String {
        data2hex(sha1(data2hex(sha512(str.lowercased()))))
    }
    
    func generateRandomString(_ length: Int) -> String {
        let base64Charset = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        var bytes = [UInt8](repeating: 0, count: length)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return ""
        }
        return bytes.map({ String(base64Charset[Int($0) % base64Charset.count]) }).joined()
    }
    
    func generateRandomBytes(_ length: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: length)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return Data()
        }
        return Data(bytes)
    }
    
    func generateRandomHexString(_ length: Int) -> String {
        data2hex(generateRandomBytes(length))
    }
    
    func decodeMetadata(key: String, metadata: String) async -> String? {
        if metadata.prefix(3) == "002" {
            guard metadata.count > 15+16 else { return nil }
            let keyBuffer = pbkdf2(key: key)
            guard let ivBuffer = metadata.dropFirst(3).prefix(12).data(using: .utf8) else { return nil }
            guard let encrypted = Data(base64Encoded: String(metadata.dropFirst(15))) else { return nil }
            let authTag = encrypted.suffix(16)
            let cipherText = encrypted[0..<encrypted.count-16]
            guard let decipher = try? AES.GCM.SealedBox(nonce: .init(data: ivBuffer), ciphertext: cipherText, tag: authTag) else { return nil }
            guard let plain = try? AES.GCM.open(decipher, using: .init(data: keyBuffer)) else { return nil }
            return String(data: plain, encoding: .utf8)
        }
        else if metadata.prefix(3) == "003" {
            guard key.count == 64 else { return nil }
            guard metadata.count > 27+16 else { return nil }
            let keyBuffer = str2Data(key)
            let ivBuffer = str2Data(metadata.dropFirst(3).prefix(24))
            guard let encrypted = Data(base64Encoded: String(metadata.dropFirst(27))) else { return nil }
            let authTag = encrypted.suffix(16)
            let cipherText = encrypted[0..<encrypted.count-16]
            guard let decipher = try? AES.GCM.SealedBox(nonce: .init(data: ivBuffer), ciphertext: cipherText, tag: authTag) else { return nil }
            guard let plain = try? AES.GCM.open(decipher, using: .init(data: keyBuffer)) else { return nil }
            return String(data: plain, encoding: .utf8)
        }
        return nil
    }
    
    /// The version follows the kind of the key, as the other clients take the key by the prefix:
    /// - the key of the account: auth v3 has the DEK, a v3 key ("003").
    ///   A master key (auth v2) is a v2 key, whatever it looks like: always "002".
    ///   (This one is the hex of 32 bytes, so it would pass as a v3 key, but filen-rs refuses "003" under a master key.)
    /// - the key of a file is v3 when it is the hex of 32 bytes (files of version 3), else v2.
    func encodeMetadata(key: String, metadata: String, fileKey: Bool = false) async -> String? {
        var version = 3
        if !fileKey, await authVersion() != 3 {
            version = 2
        }
        if key.count != 64 || !key.allSatisfy({ "0123456789ABCDEFabcdef".contains($0) }) {
            version = 2
        }
        if (version == 2) {
            let iv = generateRandomString(12)
            let ivBuffer = iv.data(using: .utf8)!
            let keyBuffer = pbkdf2(key: key)
            let dataBuffer = metadata.data(using: .utf8)!
            guard let cipher = try? AES.GCM.seal(dataBuffer, using: .init(data: keyBuffer), nonce: .init(data: ivBuffer)) else { return nil }
            let ciphertext = cipher.ciphertext + cipher.tag
            return "002\(iv)\(ciphertext.base64EncodedString())"
        }
        else if(version == 3) {
            let ivBuffer = generateRandomBytes(12)
            let keyBuffer = str2Data(key)
            let dataBuffer = metadata.data(using: .utf8)!
            guard let cipher = try? AES.GCM.seal(dataBuffer, using: .init(data: keyBuffer), nonce: .init(data: ivBuffer)) else { return nil }
            let ciphertext = cipher.ciphertext + cipher.tag
            return "003\(data2hex(ivBuffer))\(ciphertext.base64EncodedString())"
        }
        return nil
    }
    
    func authCallcack(_ email: String, _ pass: String, _ code: String) async -> String? {
        await signIn(email, pass, code, sameAccount: false)
    }
    
    func reauthCallback(_ email: String, _ pass: String, _ code: String) async -> String? {
        await signIn(email, pass, code, sameAccount: true)
    }
    
    /// Logs in and saves the API key and the master keys. Nothing is saved before all of it is known.
    /// A changed password makes a new API key (the old one is refused from then on) and adds a master key,
    /// so both are replaced. With sameAccount the login must be to the account this storage has:
    /// the base folder of an account does not change, and the cached items hold ids below it.
    func signIn(_ email: String, _ pass: String, _ code: String, sameAccount: Bool) async -> String? {
        let (data, message) = await getAuthInfo(email: email)
        guard let authVersion = data["authVersion"] as? Int, authVersion == 2 || authVersion == 3 else {
            return message + " authVersion is not 2 or 3"
        }
        guard let salt = data["salt"] as? String else {
            return message + " salt error"
        }
        os_log("%{public}@", log: log, type: .info, "sign in: auth v\(authVersion) (Filen:\(storageName ?? ""))")
        // the key for what the login answers (v2: the master key of the password, v3: the KEK), and the password to send
        let derivedMasterKeys: String
        let loginPassword: String
        if authVersion == 2 {
            let saltData = salt.data(using: .utf8)!
            let derivedKey = pbkdf2(password: pass, salt: saltData, iterations: 200000)
            derivedMasterKeys = data2hex(derivedKey[0..<derivedKey.count/2])
            let derivedPassword = derivedKey[derivedKey.count/2..<derivedKey.count]
            loginPassword = data2hex(sha512(data2hex(derivedPassword)))
        }
        else {
            // the salt is the hex of 256 bytes
            let saltData = str2Data(salt)
            guard saltData.count * 2 == salt.count, let derivedKey = argon2id(password: Data(pass.utf8), salt: saltData), derivedKey.count == 64 else {
                return "password derivation error"
            }
            let hex = data2hex(derivedKey)
            derivedMasterKeys = String(hex.prefix(64))
            loginPassword = String(hex.suffix(64))
        }
        let (data2, message2) = await login(email: email, password: loginPassword, twoFactorCode: code, authVersion: authVersion)
        guard let apiKey = data2["apiKey"] as? String else {
            return message2 + " apiKey error"
        }
        let plainMasterKeys: String
        var newHmacKey = ""
        if authVersion == 2 {
            guard let masterKeys = data2["masterKeys"] as? String else {
                return message2 + " masterKeys error"
            }
            guard let plain = await decodeMetadata(key: derivedMasterKeys, metadata: masterKeys) else {
                return message2 + " masterKeys decode error"
            }
            plainMasterKeys = plain
        }
        else {
            guard let dekEncrypted = data2["dek"] as? String else {
                return "This account has no DEK yet. Log in once with an official Filen app."
            }
            guard let dek = await decodeMetadata(key: derivedMasterKeys, metadata: dekEncrypted), dek.count == 64 else {
                return message2 + " dek decode error"
            }
            // an account moved from v2 still has items under its master keys: keep them for reading, before the DEK
            var keys: [String] = []
            if let masterKeys = data2["masterKeys"] as? String {
                for key in [dek, derivedMasterKeys] {
                    if let plain = await decodeMetadata(key: key, metadata: masterKeys) {
                        keys = plain.components(separatedBy: "|").filter { $0 != "" && $0 != dek }
                        break
                    }
                }
            }
            keys.append(dek)
            plainMasterKeys = keys.joined(separator: "|")
            // names are hashed with a key made from the private exponent of the account's RSA key
            if let privateKey = data2["privateKey"] as? String {
                for key in keys.reversed() {
                    if let plain = await decodeMetadata(key: key, metadata: privateKey),
                       let der = Data(base64Encoded: plain),
                       let d = rsaPrivateExponent(pkcs8: der) {
                        let hmac = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: d), info: Data("hmac-sha256-key".utf8), outputByteCount: 32)
                        newHmacKey = data2hex(hmac.withUnsafeBytes { Data($0) })
                        break
                    }
                }
            }
            if newHmacKey == "" {
                // reading works without it; making, renaming and uploading need it
                os_log("%{public}@", log: log, type: .error, "no hmac key (Filen:\(storageName ?? ""))")
            }
        }
        let newBaseFolder = await getBaseFolder(apiKey: apiKey)
        guard newBaseFolder != "" else {
            return "Could not get the base folder."
        }
        if sameAccount {
            let expected = await baseFolder()
            if expected != "", expected != newBaseFolder {
                os_log("%{public}@", log: log, type: .error, "sign in again(Filen:\(storageName ?? "")) another account")
                return "You signed in with a different account. Sign in with the account this storage was added with."
            }
        }
        let _ = await setKeyChain(key: "\(storageName ?? "")_accessApiKey", value: apiKey)
        let _ = await setKeyChain(key: "\(storageName ?? "")_accessDerivedMasterKeys", value: derivedMasterKeys)
        let _ = await setKeyChain(key: "\(storageName ?? "")_accessMasterKeys", value: plainMasterKeys)
        let _ = await setKeyChain(key: "\(storageName ?? "")_accessBaseFolder", value: newBaseFolder)
        let _ = await setKeyChain(key: "\(storageName ?? "")_accessAuthVersion", value: "\(authVersion)")
        let _ = await setKeyChain(key: "\(storageName ?? "")_accessHmacKey", value: newHmacKey)
        cache_authVersion = authVersion
        cache_hmacKey = newHmacKey
        os_log("%{public}@", log: log, type: .info, "signed in: auth v\(authVersion), \(plainMasterKeys.components(separatedBy: "|").count) key(s), hmac key \(newHmacKey == "" ? "no" : "yes") (Filen:\(storageName ?? ""))")
        cache_apiKey = apiKey
        cache_masterKeys = plainMasterKeys
        cache_baseFolder = newBaseFolder
        await tokenCache.setToken(access: apiKey, refresh: "")
        reauthRefused = false
        return nil
    }
    
    /// Filen answers a request with an API key it does not know (after the password was changed, or the
    /// account was logged out everywhere) with status false and a code about the api key.
    func failIfKeyRefused(_ json: [String: Any]) throws {
        guard let status = json["status"] as? Bool, !status else { return }
        let code = json["code"] as? String ?? ""
        os_log("%{public}@", log: log, type: .info, "error \(code) \(json["message"] as? String ?? "") (Filen:\(storageName ?? ""))")
        if code.contains("api_key") {
            reauthRefused = true
            throw RetryError.Failed
        }
    }
    
    // MARK: - sign in again
    
    public override var canReauth: Bool {
        get async { true }
    }
    
    public override func needsReauth() async -> Bool {
        reauthRefused
    }
    
    public override func reauth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void, webAuthenticationSession: WebAuthenticationSession) async -> ReauthResult {
        let ret = await withCheckedContinuation { authContinuation in
            Task {
                let presentRet = await withCheckedContinuation { continuation in
                    callback(FilenLoginView(authContinuation: authContinuation, callback: reauthCallback, onDismiss: {
                        authContinuation.resume(returning: false)
                    }), continuation)
                }
                guard presentRet else {
                    authContinuation.resume(returning: false)
                    return
                }
            }
        }
        return ret ? .success : .cancelled
    }
    
    func login(email: String, password: String, twoFactorCode: String, authVersion: Int) async -> ([String: Any], String) {
        var request: URLRequest = URLRequest(url: URL(string: "https://gateway.filen.io/v3/login")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        
        let jsondata: [String: Any] = [
            "email": email,
            "password": password,
            "twoFactorCode": twoFactorCode,
            "authVersion": authVersion,
        ]
        guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else {
            return ([:], "internal error")
        }
        request.httpBody = postData
        
        guard let (data, _) = try? await URLSession.shared.data(for: request) else {
            return ([:], "network error")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return ([:], "response error")
        }
        guard let json = object as? [String: Any] else {
            return ([:], "response error")
        }
        let message = json["message"] as? String ?? "unknown error"
        guard let code = json["code"] as? String, code == "login_success" else {
            return ([:], message)
        }
        guard let d = json["data"] as? [String: Any] else {
            return ([:], message)
        }
        return (d, message)
    }
    
    func getAuthInfo(email: String) async -> ([String: Any], String) {
        var request: URLRequest = URLRequest(url: URL(string: "https://gateway.filen.io/v3/auth/info")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        
        let jsondata: [String: Any] = ["email": email]
        guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else {
            return ([:], "internal error")
        }
        request.httpBody = postData
        
        guard let (data, _) = try? await URLSession.shared.data(for: request) else {
            return ([:], "network error")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return ([:], "response error")
        }
        guard let json = object as? [String: Any] else {
            return ([:], "response error")
        }
        let message = json["message"] as? String ?? "unknown error"
        guard let dataField = json["data"] as? [String: Any] else {
            return ([:], message)
        }
        return (dataField, message)
    }
    
    public override func auth(callback: @escaping (any View, CheckedContinuation<Bool, Never>) -> Void,  webAuthenticationSession: WebAuthenticationSession, selectItem: @escaping () async -> (String, String)?) async -> Bool {
        let authRet = await withCheckedContinuation { authContinuation in
            Task {
                let presentRet = await withCheckedContinuation { continuation in
                    callback(FilenLoginView(authContinuation: authContinuation, callback: authCallcack, onDismiss: {
                        authContinuation.resume(returning: false)
                    }), continuation)
                }
                guard presentRet else {
                    authContinuation.resume(returning: false)
                    return
                }
            }
        }
        return authRet
    }
    
    public override func logout() async {
        if let name = storageName {
            let _ = await delKeyChain(key: "\(name)_accessApiKey")
            let _ = await delKeyChain(key: "\(name)_accessDerivedMasterKeys")
            let _ = await delKeyChain(key: "\(name)_accessMasterKeys")
            let _ = await delKeyChain(key: "\(name)_accessBaseFolder")
            let _ = await delKeyChain(key: "\(name)_accessAuthVersion")
            let _ = await delKeyChain(key: "\(name)_accessHmacKey")
        }
        await super.logout()
    }
    
    func getBaseFolder(apiKey: String) async -> String {
        var request: URLRequest = URLRequest(url: URL(string: "https://gateway.filen.io/v3/user/baseFolder")!)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        
        guard let (data, _) = try? await URLSession.shared.data(for: request) else {
            return ""
        }
        guard let object = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return ""
        }
        guard let json = object as? [String: Any] else {
            return ""
        }
        guard let status = json["status"] as? Bool, status else {
            return ""
        }
        guard let dataField = json["data"] as? [String: Any] else {
            return ""
        }
        guard let uuid = dataField["uuid"] as? String else {
            return ""
        }
        return uuid
    }
    
    func storeItem(item: [String: Any], existingItem: RemoteData? = nil, parentPath: String? = nil, baseFolderId: String, context: NSManagedObjectContext) {
        guard let id = item["uuid"] as? String,
              let name = item["name"] as? String,
              let parent = item["parent"] as? String,
              let isFolder = item["isFolder"] as? Bool else {
            return
        }
        var ctime = Date(timeIntervalSince1970: 0)
        var mtime = Date(timeIntervalSince1970: 0)
        var hashstr = ""
        var size = 0
        
        if let lastModified = item["lastModified"] as? Int {
            mtime = Date(timeIntervalSince1970: Double(lastModified)/1000)
        } else if let timestamp = item["timestamp"] as? Int {
            mtime = Date(timeIntervalSince1970: Double(timestamp))
        }
        if let creation = item["creation"] as? Int {
            ctime = Date(timeIntervalSince1970: Double(creation)/1000)
        }
        if let hash = item["hash"] as? String {
            hashstr = hash
        }
        if let s = item["size"] as? Int {
            size = s
        }
        
        let targetItem: RemoteData
        if let existing = existingItem {
            targetItem = existing
            targetItem.hashstr = nil
            targetItem.subinfo = nil
            targetItem.subid = nil
            targetItem.substart = 0
            targetItem.subend = 0
            targetItem.baseId = nil
            targetItem.baseStorage = nil
        } else {
            targetItem = RemoteData(context: context)
        }
        
        targetItem.storage = self.storageName
        targetItem.id = id
        targetItem.name = name
        
        let comp = name.components(separatedBy: ".")
        if comp.count >= 1 {
            targetItem.ext = comp.last!.lowercased()
        } else {
            targetItem.ext = ""
        }
        targetItem.cdate = ctime
        targetItem.mdate = mtime
        targetItem.folder = isFolder
        targetItem.size = Int64(size)
        targetItem.hashstr = hashstr
        
        targetItem.parent = parent == baseFolderId ? "" : parent
        if parent == baseFolderId {
            targetItem.path = "\(self.storageName ?? ""):/\(name)"
        } else {
            let pPath = (parentPath == nil) ? targetItem.path?.components(separatedBy: "/").dropLast().joined(separator: "/") : parentPath
            if let pPath = pPath {
                targetItem.path = "\(pPath)/\(name)"
            }
        }
    }
    
    override func listChildren(fileId: String, path: String) async {
        guard let items = await listFolder(fileId: fileId) else { return }
        
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        let baseFolderId = await baseFolder()
        
        await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "parent == %@ && storage == %@", fileId, storage)
            let existingItems = (try? viewContext.fetch(fetchRequest)) ?? []
            
            var existingDict = [String: RemoteData]()
            for item in existingItems {
                if let id = item.id { existingDict[id] = item }
            }
            
            for item in items {
                if let id = item["uuid"] as? String {
                    let existing = existingDict.removeValue(forKey: id)
                    self.storeItem(item: item, existingItem: existing, parentPath: path, baseFolderId: baseFolderId, context: viewContext)
                }
            }
            
            for (_, orphan) in existingDict {
                FilenStorage.cascadeDelete(item: orphan, in: viewContext)
            }
            
            try? viewContext.save()
        }
    }
    
    func listFolder(fileId: String) async -> [[String:Any]]? {
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "listFolder(Filen:\(storageName ?? "")) auth v\(await authVersion())")
                
                var request: URLRequest = URLRequest(url: URL(string: "https://gateway.filen.io/v3/dir/content")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer \(await apiKey())", forHTTPHeaderField: "Authorization")
                
                let jsondata: [String: Any] = await ["uuid": fileId == "" ? baseFolder() : fileId]
                guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else {
                    return nil
                }
                request.httpBody = postData
                
                guard let (data, _) = try? await URLSession.shared.data(for: request) else {
                    return nil
                }
                guard let object = try? JSONSerialization.jsonObject(with: data, options: []) else {
                    return nil
                }
                guard let json = object as? [String: Any] else {
                    return nil
                }
                try failIfKeyRefused(json)
                guard let dataField = json["data"] as? [String: Any] else {
                    return nil
                }
                var result = [[String: Any]]()
                if let uploads = dataField["uploads"] as? [[String: Any]] {
                    for item in uploads {
                        guard let uuid = item["uuid"] as? String else {
                            continue
                        }
                        guard let metadata = item["metadata"] as? String else {
                            continue
                        }
                        guard let bucket = item["bucket"] as? String else {
                            continue
                        }
                        guard let region = item["region"] as? String else {
                            continue
                        }
                        guard let parent = item["parent"] as? String else {
                            continue
                        }
                        guard let chunks = item["chunks"] as? Int else {
                            continue
                        }
                        guard let version = item["version"] as? Int else {
                            continue
                        }
                        for key in await masterKeys() {
                            if let plainMetadata = await decodeMetadata(key: key, metadata: metadata) {
                                guard let plainObject = try? JSONSerialization.jsonObject(with: plainMetadata.data(using: .utf8)!, options: []) else {
                                    continue
                                }
                                guard var itemJson = plainObject as? [String: Any] else {
                                    continue
                                }
                                itemJson["uuid"] = uuid
                                itemJson["bucket"] = bucket
                                itemJson["region"] = region
                                itemJson["parent"] = parent
                                itemJson["isFolder"] = false
                                itemJson["chunks"] = chunks
                                itemJson["version"] = version
                                result.append(itemJson)
                                break
                            }
                        }
                    }
                }
                if let folders = dataField["folders"] as? [[String: Any]] {
                    for item in folders {
                        guard let uuid = item["uuid"] as? String else {
                            continue
                        }
                        guard let encrypedName = item["name"] as? String else {
                            continue
                        }
                        guard let parent = item["parent"] as? String else {
                            continue
                        }
                        guard let timestamp = item["timestamp"] as? Int else {
                            continue
                        }
                        for key in await masterKeys() {
                            if let plainMetadata = await decodeMetadata(key: key, metadata: encrypedName) {
                                guard let plainObject = try? JSONSerialization.jsonObject(with: plainMetadata.data(using: .utf8)!, options: []) else {
                                    continue
                                }
                                guard var itemJson = plainObject as? [String: Any] else {
                                    continue
                                }
                                itemJson["uuid"] = uuid
                                itemJson["parent"] = parent
                                itemJson["timestamp"] = timestamp
                                itemJson["isFolder"] = true
                                result.append(itemJson)
                                break
                            }
                        }
                    }
                }
                return result
            })
        }
        catch {
            return nil
        }
    }
    
    func getFileInfo(fileId: String) async -> [String:Any]? {
        guard !fileId.isEmpty else { return nil }
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "getFileInfo(Filen:\(storageName ?? ""))")
                
                var request: URLRequest = URLRequest(url: URL(string: "https://gateway.filen.io/v3/file")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer \(await apiKey())", forHTTPHeaderField: "Authorization")
                
                let jsondata: [String: Any] = ["uuid": fileId]
                guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else {
                    return nil
                }
                request.httpBody = postData
                
                guard let (data, _) = try? await URLSession.shared.data(for: request) else {
                    return nil
                }
                guard let object = try? JSONSerialization.jsonObject(with: data, options: []) else {
                    return nil
                }
                guard let json = object as? [String: Any] else {
                    return nil
                }
                try failIfKeyRefused(json)
                guard var dataField = json["data"] as? [String: Any] else {
                    return nil
                }
                guard let metadata = dataField["metadata"] as? String else {
                    return nil
                }
                for key in await masterKeys() {
                    if let plainMetadata = await decodeMetadata(key: key, metadata: metadata) {
                        guard let plainObject = try? JSONSerialization.jsonObject(with: plainMetadata.data(using: .utf8)!, options: []) else {
                            continue
                        }
                        guard let itemJson = plainObject as? [String: Any] else {
                            continue
                        }
                        dataField.merge(itemJson, uniquingKeysWith: { $1 })
                        break
                    }
                }
                return dataField
            })
        }
        catch {
            return nil
        }
    }
    
    func downloadChunk(fileinfo: [String:Any], chunk: Int) async -> Data? {
        guard let region = fileinfo["region"] as? String else {
            return nil
        }
        guard let bucket = fileinfo["bucket"] as? String else {
            return nil
        }
        guard let uuid = fileinfo["uuid"] as? String else {
            return nil
        }
        if let cache = await CloudFactory.shared.cache.getCache(storage: storageName!, id: uuid, offset: Int64(chunk * 1024 * 1024), size: -1) {
            if let data = try? Data(contentsOf: cache) {
                os_log("%{public}@", log: log, type: .debug, "hit cache(Filen:\(storageName ?? "") \(uuid) \(chunk)")
                return data
            }
        }
        let hosts = ["egest.filen.io","egest.filen.net"] + (1...6).map({ "egest.filen-\($0).net" })
        let host = hosts.randomElement()!
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "downloadChunk(Filen:\(storageName ?? "") \(uuid) \(chunk))")
                
                var request: URLRequest = URLRequest(url: URL(string: "https://\(host)/\(region)/\(bucket)/\(uuid)/\(chunk)")!)
                request.httpMethod = "GET"
                request.setValue("Bearer \(await apiKey())", forHTTPHeaderField: "Authorization")
                
                guard let (data, _) = try? await URLSession.shared.data(for: request) else {
                    throw RetryError.Retry
                }
                guard !data.isEmpty else {
                    throw RetryError.Retry
                }
                await CloudFactory.shared.cache.saveCache(storage: storageName!, id: uuid, offset: Int64(chunk * 1024 * 1024), data: data)
                return data
            })
        }
        catch {
            return nil
        }
    }
    
    // Storages layered on Filen (CryptRclone, Cryptomator, ...) read through here; without it the base returns nil (#56)
    override func readFile(fileId: String, start: Int64? = nil, length: Int64? = nil) async throws -> Data? {
        guard let item = await getRaw(fileId: fileId), let info = await getFileInfo(fileId: fileId),
              let key = info["key"] as? String, let version = info["version"] as? Int, version == 2 || version == 3 else {
            return nil
        }
        let chunkSize: Int64 = 1024 * 1024
        let s = start ?? 0
        let end = min(item.size, length.map { s + $0 } ?? item.size)
        guard s >= 0, s < end else { return Data() }
        var plain = Data()
        for chunk in s / chunkSize ... (end - 1) / chunkSize {
            try Task.checkCancellation()
            guard let data = await downloadChunk(fileinfo: info, chunk: Int(chunk)),
                  let p = await decodeData(key: key, data: data) else {
                return nil
            }
            plain.append(p)
        }
        let offset = Int(s % chunkSize)
        guard offset + Int(end - s) <= plain.count else { return nil }
        return plain.subdata(in: offset ..< offset + Int(end - s))
    }
    
    func decodeData(key: String, data: Data) async -> Data? {
        var version = 3
        if key.count != 64 || !key.allSatisfy({ "0123456789ABCDEFabcdef".contains($0) }) {
            version = 2
        }
        for v in (2...version).reversed() {
            if v == 3 {
                guard data.count >= 12+16 else { return nil }
                let keyBuffer = str2Data(key)
                let iv = data[0..<12]
                let encData = data[12..<data.count]
                let authTag = encData.suffix(16)
                let ciphertext = encData.dropLast(16)
                guard let decipher = try? AES.GCM.SealedBox(nonce: .init(data: iv), ciphertext: ciphertext, tag: authTag) else { continue }
                guard let plain = try? AES.GCM.open(decipher, using: .init(data: keyBuffer)) else { continue }
                return plain
            }
            if v == 2 {
                guard data.count >= 12+16 else { return nil }
                guard let keyBuffer = key.data(using: .utf8) else { continue }
                let iv = data[0..<12]
                let encData = data[12..<data.count]
                let authTag = encData.suffix(16)
                let ciphertext = encData.dropLast(16)
                guard let decipher = try? AES.GCM.SealedBox(nonce: .init(data: iv), ciphertext: ciphertext, tag: authTag) else { continue }
                guard let plain = try? AES.GCM.open(decipher, using: .init(data: keyBuffer)) else { continue }
                return plain
            }
        }
        return nil
    }

    public override func getRaw(fileId: String) async -> RemoteItem? {
        return await FilenRemoteItem(storage: storageName ?? "", id: fileId)
    }
    
    public override func getRaw(path: String) async -> RemoteItem? {
        return await FilenRemoteItem(path: path)
    }
    
    public override func makeFolder(parentId: String, parentPath: String, newname: String) async -> String? {
        do {
            guard let key = await masterKeys().first else { return nil }
            guard let json = try? JSONSerialization.data(withJSONObject: ["name": newname]) else { return nil }
            guard let metadataEncrypted = await encodeMetadata(key: key, metadata: String(data: json, encoding: .utf8)!) else { return nil }
            guard let nameHashed = await nameHash(newname) else { return nil }
            let uuid = UUID().uuidString.lowercased()
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "makeFolder(Filen:\(storageName ?? "")) \(newname)")
                
                var request: URLRequest = URLRequest(url: URL(string: "https://gateway.filen.io/v3/dir/create")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer \(await apiKey())", forHTTPHeaderField: "Authorization")
                
                let baseId = await baseFolder()
                let targetParent = parentId == "" ? baseId : parentId
                
                let jsondata: [String: Any] = [
                    "uuid": uuid,
                    "name": metadataEncrypted,
                    "nameHashed": nameHashed,
                    "parent": targetParent,
                ]
                guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else { return nil }
                request.httpBody = postData
                
                guard let (data, _) = try? await URLSession.shared.data(for: request) else { return nil }
                guard let object = try? JSONSerialization.jsonObject(with: data, options: []) else { return nil }
                guard let jsonObj = object as? [String: Any], let dataField = jsonObj["data"] as? [String: Any], let newid = dataField["uuid"] as? String else {
                    return nil
                }
                
                let viewContext = CloudFactory.shared.data.backgroundContext
                let storage = storageName ?? ""
                
                await viewContext.perform {
                    let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
                    fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", newid, storage)
                    fetchRequest.fetchLimit = 1
                    let existing = (try? viewContext.fetch(fetchRequest))?.first
                    
                    let mockItem: [String: Any] = [
                        "uuid": newid,
                        "name": newname,
                        "isFolder": true,
                        "parent": targetParent,
                        "timestamp": Int(Date().timeIntervalSince1970)
                    ]
                    
                    self.storeItem(item: mockItem, existingItem: existing, parentPath: parentPath, baseFolderId: baseId, context: viewContext)
                    try? viewContext.save()
                }
                
                return newid
            })
        }
        catch {
            return nil
        }
    }
    
    func deleteFile(fileId: String, objectID: NSManagedObjectID?) async -> Bool {
        do {
            let ret = try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "deleteFile(Filen:\(storageName ?? "") \(fileId)")
                
                var request: URLRequest = URLRequest(url: URL(string: "https://gateway.filen.io/v3/file/trash")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer \(await apiKey())", forHTTPHeaderField: "Authorization")
                
                let jsondata: [String: Any] = [
                    "uuid": fileId,
                ]
                guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else { return false }
                request.httpBody = postData
                
                guard let (data, _) = try? await URLSession.shared.data(for: request) else { return false }
                guard let object = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else { return false }
                guard let status = object["status"] as? Bool, status else { return false }
                
                let viewContext = CloudFactory.shared.data.backgroundContext
                await viewContext.perform {
                    if let objID = objectID, let existing = try? viewContext.existingObject(with: objID) as? RemoteData {
                        FilenStorage.cascadeDelete(item: existing, in: viewContext)
                    }
                    try? viewContext.save()
                }
                return true
            })
            if ret {
                await CloudFactory.shared.cache.remove(storage: storageName!, id: fileId)
            }
            return ret
        }
        catch {
            return false
        }
    }
    
    func deleteDir(fileId: String, objectID: NSManagedObjectID?) async -> Bool {
        do {
            let ret = try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "deleteDir(Filen:\(storageName ?? "") \(fileId)")
                
                var request: URLRequest = URLRequest(url: URL(string: "https://gateway.filen.io/v3/dir/trash")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer \(await apiKey())", forHTTPHeaderField: "Authorization")
                
                let jsondata: [String: Any] = [
                    "uuid": fileId,
                ]
                guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else { return false }
                request.httpBody = postData
                
                guard let (data, _) = try? await URLSession.shared.data(for: request) else { return false }
                guard let object = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else { return false }
                guard let status = object["status"] as? Bool, status else { return false }
                
                let viewContext = CloudFactory.shared.data.backgroundContext
                await viewContext.perform {
                    if let objID = objectID, let existing = try? viewContext.existingObject(with: objID) as? RemoteData {
                        FilenStorage.cascadeDelete(item: existing, in: viewContext)
                    }
                    try? viewContext.save()
                }
                return true
            })
            if ret {
                await CloudFactory.shared.cache.remove(storage: storageName!, id: fileId)
            }
            return ret
        }
        catch {
            return false
        }
    }
    
    override func deleteItem(fileId: String) async -> Bool {
        var isFolder = false
        var targetObjectID: NSManagedObjectID? = nil
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        
        await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
            fetchRequest.fetchLimit = 1
            if let item = (try? viewContext.fetch(fetchRequest))?.first {
                isFolder = item.folder
                targetObjectID = item.objectID
            }
        }
        
        if isFolder {
            return await deleteDir(fileId: fileId, objectID: targetObjectID)
        }
        else {
            return await deleteFile(fileId: fileId, objectID: targetObjectID)
        }
    }
    
    override func renameItem(fileId: String, newname: String) async -> String? {
        if fileId == "" { return nil }
        
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        var isFolder = false
        var targetObjectID: NSManagedObjectID? = nil
        
        await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
            fetchRequest.fetchLimit = 1
            if let item = (try? viewContext.fetch(fetchRequest))?.first {
                isFolder = item.folder
                targetObjectID = item.objectID
            }
        }
        
        if isFolder {
            let newid = await renameDir(fileId: fileId, newname: newname, objectID: targetObjectID)
            if newid != nil { await CloudFactory.shared.cache.remove(storage: storageName!, id: fileId) }
            return newid
        }
        else {
            let newid = await renameFile(fileId: fileId, newname: newname, objectID: targetObjectID)
            if newid != nil { await CloudFactory.shared.cache.remove(storage: storageName!, id: fileId) }
            return newid
        }
    }
    
    func renameFile(fileId: String, newname: String, objectID: NSManagedObjectID?) async -> String? {
        guard let oldInfo = await getFileInfo(fileId: fileId) else { return nil }
        guard let key = await masterKeys().first else { return nil }
        
        guard let nameHashed = await nameHash(newname) else { return nil }
        let json1: [String: Any] = [
            "name": newname,
            "size": oldInfo["size"] as! Int,
            "mime": oldInfo["mime"] as! String,
            "lastModified": oldInfo["lastModified"] as! Int,
            "creation": oldInfo["creation"] as! Int,
            "hash": oldInfo["hash"] as! String,
            "key": oldInfo["key"] as! String,
            "chunks": oldInfo["chunks"] as! Int,
            "region": oldInfo["region"] as! String,
            "bucket": oldInfo["bucket"] as! String,
            "version": oldInfo["version"] as! Int,
        ]
        guard let json1data = try? JSONSerialization.data(withJSONObject: json1) else { return nil }
        guard let metadataEncrypted = await encodeMetadata(key: key, metadata: String(data: json1data, encoding: .utf8)!) else { return nil }
        guard let json2data = try? JSONSerialization.data(withJSONObject: ["name": newname]) else { return nil }
        guard let nameEncrypted = await encodeMetadata(key: oldInfo["key"] as! String, metadata: String(data: json2data, encoding: .utf8)!, fileKey: true) else { return nil }
        
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "renameFile(Filen:\(storageName ?? "")) \(newname)")
                
                var request: URLRequest = URLRequest(url: URL(string: "https://gateway.filen.io/v3/file/rename")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer \(await apiKey())", forHTTPHeaderField: "Authorization")
                
                let jsondata: [String: Any] = [
                    "uuid": fileId,
                    "name": nameEncrypted,
                    "metadata": metadataEncrypted,
                    "nameHashed": nameHashed,
                ]
                guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else { return nil }
                request.httpBody = postData
                
                guard let (data, _) = try? await URLSession.shared.data(for: request) else { return nil }
                guard let object = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else { return nil }
                guard let status = object["status"] as? Bool, status else { return nil }
                
                let viewContext = CloudFactory.shared.data.backgroundContext
                await viewContext.perform {
                    if let objID = objectID, let existing = try? viewContext.existingObject(with: objID) as? RemoteData {
                        existing.name = newname
                        let comp = newname.components(separatedBy: ".")
                        if comp.count > 1 {
                            existing.ext = comp.last!.lowercased()
                        } else {
                            existing.ext = ""
                        }
                    }
                    try? viewContext.save()
                }
                
                return fileId
            })
        }
        catch {
            return nil
        }
    }
    
    func renameDir(fileId: String, newname: String, objectID: NSManagedObjectID?) async -> String? {
        guard let key = await masterKeys().first else { return nil }
        
        guard let nameHashed = await nameHash(newname) else { return nil }
        guard let jsondata = try? JSONSerialization.data(withJSONObject: ["name": newname]) else { return nil }
        guard let metadataEncrypted = await encodeMetadata(key: key, metadata: String(data: jsondata, encoding: .utf8)!) else { return nil }
        
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "renameDir(Filen:\(storageName ?? "")) \(newname)")
                
                var request: URLRequest = URLRequest(url: URL(string: "https://gateway.filen.io/v3/dir/rename")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer \(await apiKey())", forHTTPHeaderField: "Authorization")
                
                let jsondata: [String: Any] = [
                    "uuid": fileId,
                    "name": metadataEncrypted,
                    "nameHashed": nameHashed,
                ]
                guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else { return nil }
                request.httpBody = postData
                
                guard let (data, _) = try? await URLSession.shared.data(for: request) else { return nil }
                guard let object = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else { return nil }
                guard let status = object["status"] as? Bool, status else { return nil }
                
                let viewContext = CloudFactory.shared.data.backgroundContext
                await viewContext.perform {
                    if let objID = objectID, let existing = try? viewContext.existingObject(with: objID) as? RemoteData {
                        FilenStorage.cascadeDelete(item: existing, in: viewContext)
                    }
                    try? viewContext.save()
                }
                
                return fileId
            })
        }
        catch {
            return nil
        }
    }
    
    override func moveItem(fileId: String, fromParentId: String, toParentId: String) async -> String? {
        if fromParentId == toParentId { return nil }
        
        var targetObjectID: NSManagedObjectID? = nil
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        var isFolder = false
        
        await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", fileId, storage)
            fetchRequest.fetchLimit = 1
            if let item = (try? viewContext.fetch(fetchRequest))?.first {
                isFolder = item.folder
                targetObjectID = item.objectID
            }
        }
        
        let targetParent = toParentId == "" ? await baseFolder() : toParentId
        
        if isFolder {
            let newid = await moveDir(fileId: fileId, toParentId: targetParent, objectID: targetObjectID)
            if newid != nil {
                await CloudFactory.shared.cache.remove(storage: storageName!, id: fromParentId)
                await CloudFactory.shared.cache.remove(storage: storageName!, id: toParentId)
            }
            return newid
        }
        else {
            let newid = await moveFile(fileId: fileId, toParentId: targetParent, objectID: targetObjectID)
            if newid != nil {
                await CloudFactory.shared.cache.remove(storage: storageName!, id: fromParentId)
                await CloudFactory.shared.cache.remove(storage: storageName!, id: toParentId)
            }
            return newid
        }
    }
    
    func moveFile(fileId: String, toParentId: String, objectID: NSManagedObjectID?) async -> String? {
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "moveFile(Filen:\(storageName ?? "")) \(toParentId)")
                
                var request: URLRequest = URLRequest(url: URL(string: "https://gateway.filen.io/v3/file/move")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer \(await apiKey())", forHTTPHeaderField: "Authorization")
                
                let jsondata: [String: Any] = [
                    "uuid": fileId,
                    "to": toParentId,
                ]
                guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else { return nil }
                request.httpBody = postData
                
                guard let (data, _) = try? await URLSession.shared.data(for: request) else { return nil }
                guard let object = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else { return nil }
                guard let status = object["status"] as? Bool, status else { return nil }
                
                let viewContext = CloudFactory.shared.data.backgroundContext
                await viewContext.perform {
                    if let objID = objectID, let existing = try? viewContext.existingObject(with: objID) as? RemoteData {
                        FilenStorage.cascadeDelete(item: existing, in: viewContext)
                    }
                    try? viewContext.save()
                }
                
                return fileId
            })
        }
        catch {
            return nil
        }
    }
    
    func moveDir(fileId: String, toParentId: String, objectID: NSManagedObjectID?) async -> String? {
        do {
            return try await callWithRetry(action: { [self] in
                os_log("%{public}@", log: log, type: .debug, "moveDir(Filen:\(storageName ?? "")) \(toParentId)")
                
                var request: URLRequest = URLRequest(url: URL(string: "https://gateway.filen.io/v3/dir/move")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer \(await apiKey())", forHTTPHeaderField: "Authorization")
                
                let jsondata: [String: Any] = [
                    "uuid": fileId,
                    "to": toParentId,
                ]
                guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else { return nil }
                request.httpBody = postData
                
                guard let (data, _) = try? await URLSession.shared.data(for: request) else { return nil }
                guard let object = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else { return nil }
                guard let status = object["status"] as? Bool, status else { return nil }
                
                let viewContext = CloudFactory.shared.data.backgroundContext
                await viewContext.perform {
                    if let objID = objectID, let existing = try? viewContext.existingObject(with: objID) as? RemoteData {
                        FilenStorage.cascadeDelete(item: existing, in: viewContext)
                    }
                    try? viewContext.save()
                }
                
                return fileId
            })
        }
        catch {
            return nil
        }
    }
    
    func encryptData(data: Data, key: String) -> Data? {
        var version = 3
        if key.count != 64 || !key.allSatisfy({ "0123456789ABCDEFabcdef".contains($0) }) {
            version = 2
        }
        if version == 2 {
            let iv = generateRandomString(12)
            let ivBuffer = iv.data(using: .utf8)!
            
            guard let cipher = try? AES.GCM.seal(data, using: .init(data: key.data(using: .utf8)!), nonce: .init(data: ivBuffer)) else { return nil }
            let ciphertext = cipher.ciphertext + cipher.tag
            
            return ivBuffer + ciphertext
        }
        else if version == 3 {
            let ivBuffer = generateRandomBytes(12)
            let keyBuffer = str2Data(key)
            
            guard let cipher = try? AES.GCM.seal(data, using: .init(data: keyBuffer), nonce: .init(data: ivBuffer)) else { return nil }
            let ciphertext = cipher.ciphertext + cipher.tag
            
            return ivBuffer + ciphertext
        }
        return nil
    }
    
    func processFile(target: URL, key: String) -> (url: URL, pos: [Int], digest: [UInt8])? {
        let crypttarget = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID.init().uuidString)
        
        guard let input = InputStream(url: target) else {
            return nil
        }
        input.open()
        defer {
            input.close()
        }
        guard let output = OutputStream(url: crypttarget, append: false) else {
            return nil
        }
        output.open()
        defer {
            output.close()
        }
        
        var context = CC_SHA512_CTX()
        CC_SHA512_Init(&context)
        
        // body
        var buffer = [UInt8](repeating: 0, count: 1*1024*1024)
        var len = 0
        var encryptedLen = 0
        var pos: [Int] = []
        repeat {
            len = input.readFully(&buffer, maxLength: buffer.count)
            if len < 0 {
                print(input.streamError ?? "")
                return nil
            }
            if len == 0 {
                // no empty chunk: after the last full one, or for an empty file (sent with upload/empty)
                break
            }
            let plainData = Data(buffer[0..<len])
            CC_SHA512_Update(&context, &buffer, CC_LONG(len))
            
            guard let encryptedData = encryptData(data: plainData, key: key) else {
                return nil
            }
            pos.append(encryptedLen)
            encryptedLen += encryptedData.count
            
            let outLength = encryptedData.withUnsafeBytes { ptr in
                output.write(ptr.baseAddress!, maxLength: encryptedData.count)
            }
            guard outLength == encryptedData.count else {
                return nil
            }
        } while len == 1*1024*1024
        pos.append(encryptedLen)
        
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
        CC_SHA512_Final(&digest, &context)
        
        return (url: crypttarget, pos: pos, digest: digest)
    }
    
    override func uploadFile(parentId: String, uploadname: String, target: URL, progress: ((Int64, Int64) async throws -> Void)? = nil) async throws -> String? {
        defer {
            try? FileManager.default.removeItem(at: target)
        }
        guard let key = await masterKeys().first else { return nil }
        guard let ext = uploadname.components(separatedBy: ".").last else { return nil }
        let mimeType = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        let hosts = ["ingest.filen.io","ingest.filen.net"] + (1...6).map({ "ingest.filen-\($0).net" })
        let attr = try FileManager.default.attributesOfItem(atPath: target.path(percentEncoded: false))
        let fileSize = attr[.size] as! UInt64
        let modifiedDate = attr[.modificationDate] as! Date
        let creationDate = attr[.creationDate] as! Date
        os_log("%{public}@", log: log, type: .debug, "uploadFile(Filen:\(storageName ?? "") \(uploadname)->\(parentId) \(target)")
        
        let fileUUID = UUID().uuidString.lowercased()
        let encryptionKey = generateRandomHexString(32)
        let rm = generateRandomString(32)
        let uploadKey = generateRandomString(32)
        let baseId = await getBaseFolder(apiKey: await apiKey())
        let targetParentId = parentId == "" ? baseId : parentId
        
        guard let (url, pos, hash) = processFile(target: target, key: encryptionKey) else { return nil }
        defer {
            try? FileManager.default.removeItem(at: url)
        }
        let chunks = pos.count-1
        var doneCount = 0
        let api_key = await apiKey()
        try await progress?(0, Int64(pos.last!))
        await withTaskGroup { group in
            var count = 0
            for chunk in 0..<chunks {
                if Task.isCancelled { break }
                group.addTask { ()->(Int, String)? in
                    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
                    defer { try? handle.close() }
                    try? handle.seek(toOffset: UInt64(pos[chunk]))
                    guard let srcData = try? handle.read(upToCount: pos[chunk+1]-pos[chunk]) else { return nil }
                    let chunkHash = SHA512.hash(data: srcData).map({ String(format: "%02x", $0) }).joined()
                    let host = hosts.randomElement()!
                    let url = URL(string: "https://\(host)/v3/upload")!.appending(queryItems: [
                        .init(name: "uuid", value: fileUUID),
                        .init(name: "index", value: "\(chunk)"),
                        .init(name: "parent", value: targetParentId),
                        .init(name: "uploadKey", value: uploadKey),
                        .init(name: "hash", value: chunkHash),
                    ])
                    
                    var request: URLRequest = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.setValue("Bearer \(api_key)", forHTTPHeaderField: "Authorization")
                    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                    
                    guard let (data, _) = try? await URLSession.shared.upload(for: request, from: srcData) else { return nil }
                    return (chunk, String(data: data, encoding: .utf8)!)
                }
                count += 1
                while count > 10 {
                    if let next = await group.next(), let (i, str) = next {
                        print(i, str)
                        doneCount += 1
                        do { try await progress?(Int64(pos[doneCount]), Int64(pos.last!)) } catch { return }
                    }
                    count -= 1
                }
            }
            while count > 0 {
                if Task.isCancelled { break }
                if let next = await group.next(), let (i, str) = next {
                    print(i, str)
                    doneCount += 1
                    do { try await progress?(Int64(pos[doneCount]), Int64(pos.last!)) } catch { return }
                }
                count -= 1
            }
        }
        guard chunks == doneCount else { return nil }
        
        guard let nameEncrypted = await encodeMetadata(key: encryptionKey, metadata: uploadname, fileKey: true) else { return nil }
        guard let mimeEncrypted = await encodeMetadata(key: encryptionKey, metadata: mimeType, fileKey: true) else { return nil }
        guard let sizeEncrypted = await encodeMetadata(key: encryptionKey, metadata: "\(fileSize)", fileKey: true) else { return nil }
        let metadataJson: [String: Any] = [
            "name": uploadname,
            "size": fileSize,
            "mime": mimeType,
            "key": encryptionKey,
            "lastModified": Int(modifiedDate.timeIntervalSince1970 * 1000),
            "creation": Int(creationDate.timeIntervalSince1970 * 1000),
            "hash": hash.map({ String(format: "%02x", $0) }).joined(),
        ]
        guard let metadataData = try? JSONSerialization.data(withJSONObject: metadataJson) else { return nil }
        guard let metadata = await encodeMetadata(key: key, metadata: String(data: metadataData, encoding: .utf8)!) else { return nil }
        guard let hashFilename = await nameHash(uploadname) else { return nil }
        
        // an empty file has no chunk and is registered with upload/empty instead of upload/done
        let endpoint = chunks > 0 ? "done" : "empty"
        var request: URLRequest = URLRequest(url: URL(string: "https://gateway.filen.io/v3/upload/\(endpoint)")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(await apiKey())", forHTTPHeaderField: "Authorization")
        
        let jsondata: [String: Any] = chunks > 0 ? [
            "uuid": fileUUID,
            "name": nameEncrypted,
            "nameHashed": hashFilename,
            "size": sizeEncrypted,
            "chunks": chunks,
            "mime": mimeEncrypted,
            "rm": rm,
            "metadata": metadata,
            "version": 3,
            "uploadKey": uploadKey,
        ] : [
            "uuid": fileUUID,
            "name": nameEncrypted,
            "nameHashed": hashFilename,
            "size": sizeEncrypted,
            "parent": targetParentId,
            "mime": mimeEncrypted,
            "metadata": metadata,
            "version": 3,
        ]
        guard let postData = try? JSONSerialization.data(withJSONObject: jsondata) else { return nil }
        request.httpBody = postData
        
        guard let (data, _) = try? await URLSession.shared.data(for: request) else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else { return nil }
        guard let status = object["status"] as? Bool, status else { return nil }
        
        let viewContext = CloudFactory.shared.data.backgroundContext
        let storage = storageName ?? ""
        var parentPath = "\(storage):/"
        if parentId != "" {
            parentPath = await getParentPath(parentId: parentId) ?? parentPath
        }
        
        await viewContext.perform {
            let fetchRequest = NSFetchRequest<RemoteData>(entityName: "RemoteData")
            fetchRequest.predicate = NSPredicate(format: "id == %@ && storage == %@", fileUUID, storage)
            fetchRequest.fetchLimit = 1
            let existing = (try? viewContext.fetch(fetchRequest))?.first
            
            let mockItem: [String: Any] = [
                "uuid": fileUUID,
                "name": uploadname,
                "parent": targetParentId,
                "isFolder": false,
                "lastModified": Int(modifiedDate.timeIntervalSince1970 * 1000),
                "creation": Int(creationDate.timeIntervalSince1970 * 1000),
                "hash": hash.map({ String(format: "%02x", $0) }).joined(),
                "size": Int(fileSize)
            ]
            self.storeItem(item: mockItem, existingItem: existing, parentPath: parentPath, baseFolderId: baseId, context: viewContext)
            try? viewContext.save()
        }
        
        return fileUUID
    }
}

public class FilenRemoteItem: RemoteItem {
    let remoteStorage: FilenStorage

    override init?(storage: String, id: String) async {
        guard let s = await CloudFactory.shared.storageList.get(storage) as? FilenStorage else {
            return nil
        }
        remoteStorage = s
        await super.init(storage: storage, id: id)
    }
    
    public override func open() async -> RemoteStream {
        return await RemoteFilenStream(remote: self)
    }
}

public class RemoteFilenStream: SlotStream {
    let chunkSize = 1024*1024
    let remote: FilenRemoteItem
    var info: [String: Any] = [:]
    
    init(remote: FilenRemoteItem) async {
        self.remote = remote
        await super.init(size: remote.size)
    }
    
    override func cancelInternal() async {
        await remote.cancel()
    }
    
    override func fillHeader() async {
        if let info = await remote.remoteStorage.getFileInfo(fileId: remote.id) {
            self.info = info
        }
        else {
            print("error on getinfo")
            await setError()
        }
        await super.fillHeader()
    }
    
    override func subFillBuffer(pos: ClosedRange<Int64>) async {
        guard await initialized.wait(timeout: .seconds(60)) == .success else {
            await setError()
            return
        }
        guard pos.lowerBound >= 0 && pos.upperBound < size else {
            return
        }
        let len = min(size-1, pos.upperBound) - pos.lowerBound + 1
        
        let slot_start = Int(pos.lowerBound) / chunkSize
        let slot_count = Int(len) / chunkSize + 1
        for s in slot_start..<slot_count+slot_start {
            let start = Int64(s) * Int64(chunkSize)
            if await !buffer.dataAvailable(pos: start...start+Int64(chunkSize)) {
                await decodeAndFill(chunk: s)
            }
        }
    }

    func decodeAndFill(chunk: Int) async {
        guard let key = info["key"] as? String else { return }
        guard let version = info["version"] as? Int, version == 2 || version == 3 else { return }
        guard let data = await remote.remoteStorage.downloadChunk(fileinfo: info, chunk: chunk) else {
            await setError()
            return
        }
        guard let plain = await remote.remoteStorage.decodeData(key: key, data: data) else { return }
        await buffer.store(pos: Int64(chunk * chunkSize), data: plain)
    }
}
