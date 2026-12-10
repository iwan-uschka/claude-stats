// Checks an EdDSA signature the way Sparkle does in the installed app:
// CryptoKit's Curve25519.Signing.PublicKey against the public key committed
// in Resources/SparklePublicKey.txt. `sign_update --verify` cannot do this
// job, because it checks against the private key's own public half, so a
// signature made with the wrong key would pass.
//
//   swift scripts/verify_sparkle_signature.swift <public-key> <signature> <file>
//
// Both keys and the signature are base64. Exit 0: valid. Exit 1: the
// signature does not match. Exit 2: bad usage, undecodable input or an
// unreadable file.
import CryptoKit
import Foundation

func fail(_ code: Int32, _ message: String) -> Never {
    FileHandle.standardError.write(Data("verify_sparkle_signature: \(message)\n".utf8))
    exit(code)
}

let arguments = CommandLine.arguments
guard arguments.count == 4 else {
    fail(2, "usage: verify_sparkle_signature.swift <public-key> <signature> <file>")
}
guard let keyData = Data(base64Encoded: arguments[1]),
    let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData)
else {
    fail(2, "the public key is not a base64 Ed25519 key")
}
guard let signature = Data(base64Encoded: arguments[2]), signature.count == 64 else {
    fail(2, "the signature is not 64 bytes of base64")
}
guard let contents = FileManager.default.contents(atPath: arguments[3]) else {
    fail(2, "cannot read \(arguments[3])")
}
guard publicKey.isValidSignature(signature, for: contents) else {
    fail(1, "the signature does not match the public key")
}
