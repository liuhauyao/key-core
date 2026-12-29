import 'dart:async';
import 'secure_storage_service.dart';
import 'crypt_service.dart';

class AuthService {
  static const String _kdfSaltKey = 'master_password_kdf_salt';

  final SecureStorageService _storage = SecureStorageService();
  final CryptService _crypt = CryptService();

  int _failedAttempts = 0;
  bool _isLocked = false;
  bool _keychainAvailable = true;
  static const int _maxAttempts = 5;

  bool get isKeychainAvailable => _keychainAvailable;

  Future<bool> hasMasterPassword() async {
    try {
      return await _storage.hasMasterPassword();
    } catch (_) {
      _keychainAvailable = false;
      return false;
    }
  }

  /// Secure-by-Default：确保存在一个可用的数据加密密钥。
  /// - 已设置主密码时：返回主密码派生的加密密钥。
  /// - 未设置主密码时：自动生成 256-bit 随机密钥并托管到系统 Keychain，使 SQLite 零明文落盘。
  /// - 系统无 Keychain（如部分 Linux 无桌面密钥环）时：安全降级返回 null，不阻断启动。
  Future<String?> ensureEncryptionKey() async {
    try {
      final existing = await _storage.getEncryptionKey();
      if (existing != null && existing.isNotEmpty) {
        _keychainAvailable = true;
        return existing;
      }
      final generated = _crypt.generateRandomEncryptionKey();
      await _storage.storeEncryptionKey(generated);
      _keychainAvailable = true;
      return generated;
    } catch (_) {
      _keychainAvailable = false;
      return null;
    }
  }

  Future<bool> setMasterPassword(String password, {bool skipValidation = false}) async {
    // 如果密码为空，清除主密码并回落到默认 Keychain 自动密钥
    if (password.isEmpty) {
      await clearMasterPasswordKeepKeychain();
      return true;
    }

    // 可选：验证密码强度（如果启用）
    if (!skipValidation && !_crypt.validatePasswordStrength(password)) {
      throw AuthException('密码强度不足，建议包含大小写字母、数字和特殊字符');
    }

    final passwordHash = await _crypt.hashPassword(password);
    await _storage.storeMasterPasswordHash(passwordHash);

    final salt = _crypt.generateSalt();
    await _storage.writeSecret(_kdfSaltKey, salt);

    final encryptionKey = await _crypt.generateEncryptionKey(password, saltBase64: salt);
    await _storage.storeEncryptionKey(encryptionKey);

    return true;
  }

  /// 清除主密码但保留默认 Keychain 托管加密（生成新的随机数据密钥，外部调用方负责重加密）
  Future<String?> clearMasterPasswordKeepKeychain() async {
    await _storage.deleteMasterPassword();
    await _storage.deleteSecret(_kdfSaltKey);
    _failedAttempts = 0;
    _isLocked = false;
    try {
      final newDefaultKey = _crypt.generateRandomEncryptionKey();
      await _storage.storeEncryptionKey(newDefaultKey);
      _keychainAvailable = true;
      return newDefaultKey;
    } catch (_) {
      _keychainAvailable = false;
      return null;
    }
  }

  Future<AuthResult> verifyPassword(String password) async {
    if (_isLocked) {
      return AuthResult(
        success: false,
        message: '账户已锁定',
        isLocked: true,
      );
    }

    final storedHash = await _storage.getMasterPasswordHash();
    if (storedHash == null) {
      return AuthResult(
        success: false,
        message: '未设置主密码',
      );
    }

    final isValid = await _crypt.verifyPassword(password, storedHash);
    if (isValid) {
      _failedAttempts = 0;
      // 无感升级旧版无盐 SHA-256 密码哈希为 PBKDF2-HMAC-SHA256
      if (_crypt.isLegacyPasswordHash(storedHash)) {
        try {
          final upgraded = await _crypt.hashPassword(password);
          await _storage.storeMasterPasswordHash(upgraded);
        } catch (_) {}
      }
      return AuthResult(success: true, message: '验证成功');
    } else {
      _failedAttempts++;
      final remainingAttempts = _maxAttempts - _failedAttempts;

      if (_failedAttempts >= _maxAttempts) {
        _isLocked = true;
        return AuthResult(
          success: false,
          message: '验证失败次数过多',
          isLocked: true,
        );
      }

      return AuthResult(
        success: false,
        message: '验证失败，剩余尝试次数：$remainingAttempts',
      );
    }
  }

  Future<String?> getEncryptionKey() async {
    try {
      return await _storage.getEncryptionKey();
    } catch (_) {
      _keychainAvailable = false;
      return null;
    }
  }

  void lock() {
    _isLocked = true;
  }

  void unlock() {
    _isLocked = false;
    _failedAttempts = 0;
  }

  bool get isLocked => _isLocked;
  int get failedAttempts => _failedAttempts;
  void resetFailedAttempts() => _failedAttempts = 0;

  Future<void> clearAuthData() async {
    await _storage.deleteMasterPassword();
    await _storage.deleteEncryptionKey();
    await _storage.deleteSecret(_kdfSaltKey);
    _failedAttempts = 0;
    _isLocked = false;
  }

  /// 清除所有认证数据（包括 Keychain）
  Future<void> clearAllAuthData() async {
    await _storage.clearAll();
    _failedAttempts = 0;
    _isLocked = false;
  }
}

class AuthResult {
  final bool success;
  final String message;
  final bool isLocked;

  const AuthResult({
    required this.success,
    required this.message,
    this.isLocked = false,
  });
}

class AuthException implements Exception {
  final String message;
  AuthException(this.message);

  @override
  String toString() => 'AuthException: $message';
}
