import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:encrypt/encrypt.dart';

class CryptService {
  static const int pbkdf2Iterations = 100000;
  static const int _legacyIterations = 10000;
  static const int _keySize = 32;
  static const int _saltSize = 16;
  static const String _legacySalt = 'matrees-ai-key-salt-2024';
  static const String _pbkdf2HashPrefix = r'pbkdf2$sha256$';

  /// 生成加密安全的随机盐（Base64）
  String generateSalt([int length = _saltSize]) {
    final rng = Random.secure();
    final bytes = Uint8List.fromList(List<int>.generate(length, (_) => rng.nextInt(256)));
    return base64Encode(bytes);
  }

  /// 生成随机 256-bit AES 数据加密密钥（Base64），用于默认 Keychain 托管加密
  String generateRandomEncryptionKey() {
    return generateSalt(_keySize);
  }

  /// 标准 RFC 2898 PBKDF2-HMAC-SHA256 密钥派生
  Uint8List deriveKeyPbkdf2(
    String password,
    Uint8List salt, {
    int iterations = pbkdf2Iterations,
    int keyLength = _keySize,
  }) {
    final passwordBytes = Uint8List.fromList(utf8.encode(password));
    final hmac = Hmac(sha256, passwordBytes);
    const hashLen = 32;
    final numBlocks = (keyLength + hashLen - 1) ~/ hashLen;
    final output = Uint8List(numBlocks * hashLen);

    for (var block = 1; block <= numBlocks; block++) {
      final blockInput = Uint8List(salt.length + 4);
      blockInput.setRange(0, salt.length, salt);
      blockInput[salt.length] = (block >> 24) & 0xff;
      blockInput[salt.length + 1] = (block >> 16) & 0xff;
      blockInput[salt.length + 2] = (block >> 8) & 0xff;
      blockInput[salt.length + 3] = block & 0xff;

      var u = Uint8List.fromList(hmac.convert(blockInput).bytes);
      final t = Uint8List.fromList(u);

      for (var i = 1; i < iterations; i++) {
        u = Uint8List.fromList(hmac.convert(u).bytes);
        for (var j = 0; j < hashLen; j++) {
          t[j] ^= u[j];
        }
      }
      output.setRange((block - 1) * hashLen, block * hashLen, t);
    }

    return Uint8List.sublistView(output, 0, keyLength);
  }

  /// 使用标准 PBKDF2-HMAC-SHA256 派生 AES-256 密钥。
  /// [saltBase64] 缺省时回退到旧固定盐循环 SHA-256，保持历史导出/兼容调用不崩溃。
  Future<String> generateEncryptionKey(
    String masterPassword, {
    String? saltBase64,
    int iterations = pbkdf2Iterations,
  }) async {
    if (saltBase64 != null && saltBase64.isNotEmpty) {
      final saltBytes = base64Decode(saltBase64);
      final derived = deriveKeyPbkdf2(
        masterPassword,
        Uint8List.fromList(saltBytes),
        iterations: iterations,
        keyLength: _keySize,
      );
      return base64Encode(derived);
    }
    return generateLegacyEncryptionKey(masterPassword);
  }

  /// 兼容旧版固定盐循环 SHA-256 派生（仅用于迁移旧数据与旧备份包解密）
  Future<String> generateLegacyEncryptionKey(String masterPassword) async {
    var key = Uint8List.fromList(utf8.encode(masterPassword + _legacySalt));
    for (int i = 0; i < _legacyIterations; i++) {
      final digest = sha256.convert(key);
      key = Uint8List.fromList(digest.bytes);
    }
    final keyBytes = key.take(_keySize).toList();
    return base64Encode(keyBytes);
  }

  Future<String> encrypt(String data, String encryptionKey) async {
    final key = Key.fromBase64(encryptionKey);
    final iv = IV.fromSecureRandom(16);
    final encrypter = Encrypter(AES(key, mode: AESMode.gcm));

    final encrypted = encrypter.encrypt(data, iv: iv);
    return jsonEncode({
      'data': encrypted.base64,
      'iv': iv.base64,
    });
  }

  Future<String> decrypt(String encryptedData, String encryptionKey) async {
    final key = Key.fromBase64(encryptionKey);
    final encrypter = Encrypter(AES(key, mode: AESMode.gcm));

    final payload = jsonDecode(encryptedData);
    final iv = IV.fromBase64(payload['iv']);
    final data = Encrypted.fromBase64(payload['data']);

    return encrypter.decrypt(data, iv: iv);
  }

  /// 使用随机盐 + PBKDF2-HMAC-SHA256 哈希主密码
  Future<String> hashPassword(String password, {int iterations = pbkdf2Iterations}) async {
    final saltBase64 = generateSalt(_saltSize);
    final saltBytes = Uint8List.fromList(base64Decode(saltBase64));
    final derived = deriveKeyPbkdf2(password, saltBytes, iterations: iterations, keyLength: _keySize);
    return '$_pbkdf2HashPrefix$iterations' + r'$' + saltBase64 + r'$' + base64Encode(derived);
  }

  /// 是否为旧版无盐单次 SHA-256 哈希
  bool isLegacyPasswordHash(String hash) => !hash.startsWith(_pbkdf2HashPrefix);

  /// 校验主密码（同时支持新版 PBKDF2 哈希与旧版无盐 SHA-256 哈希）
  Future<bool> verifyPassword(String password, String hash) async {
    if (hash.startsWith(_pbkdf2HashPrefix)) {
      final parts = hash.split(r'$');
      if (parts.length != 5) return false;
      final iterations = int.tryParse(parts[2]);
      if (iterations == null || iterations <= 0) return false;
      try {
        final saltBytes = Uint8List.fromList(base64Decode(parts[3]));
        final expectedBytes = base64Decode(parts[4]);
        final actualBytes = deriveKeyPbkdf2(
          password,
          saltBytes,
          iterations: iterations,
          keyLength: expectedBytes.length,
        );
        return _constantTimeEquals(actualBytes, expectedBytes);
      } catch (_) {
        return false;
      }
    }
    // 旧版无盐 SHA-256 兼容
    final legacyHash = sha256.convert(utf8.encode(password)).toString();
    return _constantTimeEquals(utf8.encode(legacyHash), utf8.encode(hash));
  }

  bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  bool validatePasswordStrength(String password) {
    if (password.length < 8) return false;
    if (!password.contains(RegExp(r'[a-z]'))) return false;
    if (!password.contains(RegExp(r'[A-Z]'))) return false;
    if (!password.contains(RegExp(r'[0-9]'))) return false;
    if (!password.contains(RegExp(r'[!@#\$%^&*()_+\-=\[\]{}|;:,.<>?]'))) {
      return false;
    }
    return true;
  }

  int getPasswordStrengthScore(String password) {
    int score = 0;
    if (password.length >= 8) score += 20;
    if (password.length >= 12) score += 10;
    if (password.length >= 16) score += 10;
    if (password.contains(RegExp(r'[a-z]'))) score += 15;
    if (password.contains(RegExp(r'[A-Z]'))) score += 15;
    if (password.contains(RegExp(r'[0-9]'))) score += 15;
    if (password.contains(RegExp(r'[!@#\$%^&*()_+\-=\[\]{}|;:,.<>?]'))) {
      score += 15;
    }
    return score.clamp(0, 100);
  }

  IV generateIV() {
    return IV.fromSecureRandom(16);
  }
}
