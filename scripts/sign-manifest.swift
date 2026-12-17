#!/usr/bin/env swift
import CryptoKit
import Foundation

// Release signing utility for Blueski signed update manifests (pure Swift CryptoKit Ed25519).
// Usage:
//   swift scripts/sign-manifest.swift --keygen
//   BLUESKI_UPDATE_PRIVKEY=<base64> swift scripts/sign-manifest.swift --sign <zip> --version 1.0.0 --build 58 --url <https-url> --notes "..." --out update-manifest.signed.json

struct ManifestPayload: Codable {
    let version: String
    let build: Int
    let minMacOS: String
    let zipURL: String
    let sha256: String
    let notes: String
}

struct SignedEnvelope: Codable {
    let manifestBase64: String
    let signatureBase64: String
    let keyID: String
}

let args = Array(CommandLine.arguments.dropFirst())
if args.contains("--keygen") {
    let priv = Curve25519.Signing.PrivateKey()
    let pub = priv.publicKey
    print("BLUESKI_UPDATE_PRIVKEY=\(priv.rawRepresentation.base64EncodedString())")
    print("BlueskiUpdatePublicKey=\(pub.rawRepresentation.base64EncodedString())")
    exit(0)
}

func flag(_ name: String) -> String? {
    guard let idx = args.firstIndex(of: name), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

guard let zipPath = flag("--sign"),
      let version = flag("--version"),
      let buildStr = flag("--build"), let build = Int(buildStr),
      let url = flag("--url"), url.hasPrefix("https://"),
      let outPath = flag("--out") else {
    fputs("Usage: sign-manifest.swift --keygen | --sign <zip> --version <v> --build <b> --url <https://...> --out <file> [--notes <text>]\n", stderr)
    exit(2)
}

guard let keyB64 = ProcessInfo.processInfo.environment["BLUESKI_UPDATE_PRIVKEY"],
      let keyData = Data(base64Encoded: keyB64),
      let priv = try? Curve25519.Signing.PrivateKey(rawRepresentation: keyData) else {
    fputs("Error: Set BLUESKI_UPDATE_PRIVKEY to a Base64-encoded 32-byte Ed25519 private key.\n", stderr)
    exit(1)
}

let zipData = try Data(contentsOf: URL(fileURLWithPath: zipPath))
let sha = SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()
let notes = flag("--notes") ?? "Blueski \(version)"
let payload = ManifestPayload(version: version, build: build, minMacOS: "14.0", zipURL: url, sha256: sha, notes: notes)
let enc = JSONEncoder()
enc.outputFormatting = [.sortedKeys]
let payloadData = try enc.encode(payload)
let sig = try priv.signature(for: payloadData)
let keyID = SHA256.hash(data: priv.publicKey.rawRepresentation).prefix(4).map { String(format: "%02x", $0) }.joined()
let env = SignedEnvelope(
    manifestBase64: payloadData.base64EncodedString(),
    signatureBase64: sig.base64EncodedString(),
    keyID: keyID
)
enc.outputFormatting = [.prettyPrinted, .sortedKeys]
try enc.encode(env).write(to: URL(fileURLWithPath: outPath))
print("Signed \(outPath) (sha256=\(sha), keyID=\(keyID))")
