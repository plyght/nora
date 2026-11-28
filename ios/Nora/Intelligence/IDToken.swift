import Foundation
#if canImport(Security)
import Security
#endif

// ID token validation for Sign in with ChatGPT: RS256 signature against OpenAI's
// JWKS (https://auth.openai.com/.well-known/jwks.json; the discovery document lists
// RS256 as the only signing alg), then iss / aud / exp / nonce / sub.
// Parsing and claim checks are pure; the RSA check uses Security.framework.

nonisolated struct JWT: Sendable {
    struct Header: Decodable, Sendable {
        let alg: String
        let kid: String?
    }

    struct Claims: Decodable, Sendable {
        let iss: String?
        let sub: String?
        let aud: [String]
        let exp: Double?
        let iat: Double?
        let nonce: String?
        let email: String?

        enum CodingKeys: String, CodingKey { case iss, sub, aud, exp, iat, nonce, email }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            iss = try c.decodeIfPresent(String.self, forKey: .iss)
            sub = try c.decodeIfPresent(String.self, forKey: .sub)
            if let one = try? c.decode(String.self, forKey: .aud) { aud = [one] }
            else { aud = (try? c.decode([String].self, forKey: .aud)) ?? [] }
            exp = try c.decodeIfPresent(Double.self, forKey: .exp)
            iat = try c.decodeIfPresent(Double.self, forKey: .iat)
            nonce = try c.decodeIfPresent(String.self, forKey: .nonce)
            email = try c.decodeIfPresent(String.self, forKey: .email)
        }
    }

    let header: Header
    let claims: Claims
    /// `base64url(header).base64url(payload)`: the bytes the signature covers.
    let signingInput: Data
    let signature: Data

    init(_ token: String) throws(IDTokenError) {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let h = Base64URL.decode(parts[0]), let p = Base64URL.decode(parts[1]),
              let s = Base64URL.decode(parts[2]) else { throw .malformed }
        do {
            header = try JSONDecoder().decode(Header.self, from: h)
            claims = try JSONDecoder().decode(Claims.self, from: p)
        } catch { throw .malformed }
        signingInput = Data("\(parts[0]).\(parts[1])".utf8)
        signature = s
    }

    /// Claim checks per the SIWC sign-in docs. `nonce` is nil for refreshed tokens.
    func validateClaims(issuer: String, audience: String, nonce: String?, now: Date = .now,
                        leeway: TimeInterval = 60) throws(IDTokenError) {
        guard claims.iss == issuer else { throw .issuer }
        guard claims.aud.contains(audience) else { throw .audience }
        guard let exp = claims.exp, now.timeIntervalSince1970 < exp + leeway else { throw .expired }
        if let nonce { guard claims.nonce == nonce else { throw .nonce } }
        guard let sub = claims.sub, !sub.isEmpty else { throw .subject }
    }
}

nonisolated enum IDTokenError: Error, Equatable, Sendable {
    case malformed, issuer, audience, expired, nonce, subject, unsupportedAlgorithm, unknownKey, signature

    var code: String { "\(self)" }
}

nonisolated struct JWKSet: Decodable, Sendable {
    struct Key: Decodable, Sendable {
        let kty: String
        let kid: String?
        let alg: String?
        let n: String?
        let e: String?
    }
    let keys: [Key]
}

/// DER for a PKCS#1 `RSAPublicKey ::= SEQUENCE { modulus INTEGER, publicExponent INTEGER }`,
/// the format `SecKeyCreateWithData` takes for RSA public keys.
nonisolated enum RSAPublicKeyDER {
    static func pkcs1(modulus: Data, exponent: Data) -> Data {
        sequence(integer(modulus) + integer(exponent))
    }

    static func integer(_ raw: Data) -> Data {
        var bytes = Array(raw.drop(while: { $0 == 0 }))
        if bytes.isEmpty { bytes = [0] }
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) } // keep it positive
        return Data([0x02]) + length(bytes.count) + Data(bytes)
    }

    static func sequence(_ body: Data) -> Data { Data([0x30]) + length(body.count) + body }

    static func length(_ n: Int) -> Data {
        if n < 0x80 { return Data([UInt8(n)]) }
        var value = n, out: [UInt8] = []
        while value > 0 { out.insert(UInt8(value & 0xFF), at: 0); value >>= 8 }
        return Data([0x80 | UInt8(out.count)] + out)
    }
}

#if canImport(Security)
nonisolated enum IDTokenVerifier {
    /// Full validation: RS256 signature against the JWKS, then the claims.
    static func verify(_ token: String, jwks: JWKSet, issuer: String, audience: String,
                       nonce: String?, now: Date = .now) throws(IDTokenError) -> JWT {
        let jwt = try JWT(token)
        guard jwt.header.alg == "RS256" else { throw .unsupportedAlgorithm }
        let candidates = jwks.keys.filter { $0.kty == "RSA" && (jwt.header.kid == nil || $0.kid == jwt.header.kid) }
        guard let key = candidates.first, let n = key.n.flatMap(Base64URL.decode),
              let e = key.e.flatMap(Base64URL.decode) else { throw .unknownKey }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        guard let secKey = SecKeyCreateWithData(RSAPublicKeyDER.pkcs1(modulus: n, exponent: e) as CFData,
                                                attributes as CFDictionary, nil),
              SecKeyVerifySignature(secKey, .rsaSignatureMessagePKCS1v15SHA256,
                                    jwt.signingInput as CFData, jwt.signature as CFData, nil)
        else { throw .signature }
        try jwt.validateClaims(issuer: issuer, audience: audience, nonce: nonce, now: now)
        return jwt
    }
}
#endif
