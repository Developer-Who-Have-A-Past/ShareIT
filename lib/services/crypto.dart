import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Protocol magic: "SL2".
const List<int> kMagic = [0x53, 0x4C, 0x32];

String toHex(List<int> b) =>
    b.map((e) => e.toRadixString(16).padLeft(2, '0')).join();

List<int> fromHex(String s) {
  if (s.length.isOdd) return const [];
  try {
    return [
      for (var i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16)
    ];
  } catch (_) {
    return const [];
  }
}

bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

Future<List<int>> hmacSha256(List<int> key, List<int> data) async {
  final mac = await Hmac.sha256().calculateMac(data, secretKey: SecretKey(key));
  return mac.bytes;
}

/// Short, stable id for a file (name + size + modified time).
Future<String> shortHash(String text) async {
  final h = await Sha256().hash(utf8.encode(text));
  return toHex(h.bytes).substring(0, 32);
}

/// Key derived from the one-time pairing PIN. Only used during pairing, and
/// bound to this connection's transcript so proofs can't be replayed.
Future<List<int>> pinKeyBytes(String pin, List<int> transcript) async {
  final kdf = Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: 30000, bits: 256);
  final k = await kdf.deriveKeyFromPassword(password: pin, nonce: transcript);
  return k.extractBytes();
}

List<int> proofLabel(String who, List<int> transcript) =>
    [...utf8.encode(who), ...transcript];

/// AES-256-GCM frame crypto. AAD = direction byte + sequence number, so
/// frames can't be replayed, reordered, or reflected.
class SessionCrypto {
  final SecretKey _key;
  final AesGcm _aes = AesGcm.with256bits();

  SessionCrypto(this._key);

  static Uint8List aad(int direction, int seq) {
    final b = ByteData(9);
    b.setUint8(0, direction);
    b.setUint64(1, seq);
    return b.buffer.asUint8List();
  }

  /// Returns nonce(12) + ciphertext + mac(16).
  Future<Uint8List> seal(List<int> plain, Uint8List aad) async {
    final box = await _aes.encrypt(plain, secretKey: _key, aad: aad);
    return Uint8List.fromList(box.concatenation());
  }

  /// Returns null if authentication fails.
  Future<Uint8List?> open(List<int> data, Uint8List aad) async {
    try {
      final box = SecretBox.fromConcatenation(
        data,
        nonceLength: 12,
        macLength: 16,
      );
      final clear = await _aes.decrypt(box, secretKey: _key, aad: aad);
      return Uint8List.fromList(clear);
    } catch (_) {
      return null;
    }
  }
}

class HandshakeResult {
  final SessionCrypto crypto;
  final List<int> transcript;
  HandshakeResult(this.crypto, this.transcript);
}

/// Ephemeral X25519 key agreement. The session key is fresh for every
/// connection, so recorded traffic can't be decrypted later (forward secrecy).
/// Authentication happens afterwards, inside the encrypted channel.
class Handshake {
  static final X25519 _x = X25519();
  final SimpleKeyPair _kp;
  final List<int> publicKey;

  Handshake._(this._kp, this.publicKey);

  static Future<Handshake> create() async {
    final kp = await _x.newKeyPair();
    final pub = await kp.extractPublicKey();
    return Handshake._(kp, pub.bytes);
  }

  Future<HandshakeResult> finish(List<int> peerPublic,
      {required bool isClient}) async {
    final remote = SimplePublicKey(peerPublic, type: KeyPairType.x25519);
    final shared =
        await _x.sharedSecretKey(keyPair: _kp, remotePublicKey: remote);
    final clientPub = isClient ? publicKey : peerPublic;
    final serverPub = isClient ? peerPublic : publicKey;
    final transcript =
        (await Sha256().hash([...kMagic, ...clientPub, ...serverPub])).bytes;
    final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: shared,
      nonce: transcript,
      info: utf8.encode('sharelan v2 session'),
    );
    return HandshakeResult(SessionCrypto(key), transcript);
  }
}
