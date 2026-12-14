// Spec 050 Behavior 14 (MB30): verify a Sparkle EdDSA (Ed25519) signature with the public key alone.
//   swift scripts/verify-ed25519.swift <SUPublicEDKey base64> <file> <signature base64>
// Exit 0 when the signature is valid; this never needs the private key.
import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count == 4,
      let keyData = Data(base64Encoded: args[1]),
      let signature = Data(base64Encoded: args[3]),
      let payload = FileManager.default.contents(atPath: args[2]) else {
    FileHandle.standardError.write(Data("usage: verify-ed25519.swift <public key b64> <file> <signature b64>\n".utf8))
    exit(2)
}
let key = try Curve25519.Signing.PublicKey(rawRepresentation: keyData)
if key.isValidSignature(signature, for: payload) {
    print("ed25519 signature ok")
} else {
    FileHandle.standardError.write(Data("ed25519 signature INVALID for this public key\n".utf8))
    exit(1)
}
