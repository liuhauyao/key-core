import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:key_core/models/ai_key.dart';
import 'package:key_core/models/platform_type.dart';
import 'package:key_core/services/auth_service.dart';
import 'package:key_core/services/clipboard_service.dart';
import 'package:key_core/services/crypt_service.dart';
import 'package:key_core/services/database_service.dart';
import 'package:key_core/services/platform_registry.dart';
import 'package:key_core/services/settings_service.dart';
import 'package:key_core/utils/key_mask.dart';
import 'package:key_core/viewmodels/key_manager_viewmodel.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory tmp;
  late String home;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('kc_sec_');
    home = p.join(tmp.path, 'home');
    Directory(p.join(home, '.claude')).createSync(recursive: true);
    File(p.join(home, '.claude', 'settings.json')).writeAsStringSync('{}');
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    SettingsService.debugHomeDirOverride = home;
    PlatformRegistry.initBuiltinPlatforms();
    await DatabaseService.instance.close();
    DatabaseService.debugDatabasePathOverride = p.join(tmp.path, 'key_core.db');
    KeyMaskCache.clear();
    ClipboardService().cancelAutoClear();
    ClipboardService().debugWriteOverride = null;
    ClipboardService().debugReadOverride = null;
  });

  tearDown(() async {
    ClipboardService().cancelAutoClear();
    ClipboardService().debugWriteOverride = null;
    ClipboardService().debugReadOverride = null;
    await DatabaseService.instance.close();
    DatabaseService.debugDatabasePathOverride = null;
    SettingsService.debugHomeDirOverride = null;
    tmp.deleteSync(recursive: true);
  });

  group('CryptService PBKDF2-HMAC-SHA256', () {
    test('随机盐派生不同密钥，相同盐可稳定复现', () async {
      final crypt = CryptService();
      final salt1 = crypt.generateSalt();
      final salt2 = crypt.generateSalt();
      expect(salt1, isNot(salt2));

      final k1a = await crypt.generateEncryptionKey('Demo#Pass2026', saltBase64: salt1, iterations: 1000);
      final k1b = await crypt.generateEncryptionKey('Demo#Pass2026', saltBase64: salt1, iterations: 1000);
      final k2 = await crypt.generateEncryptionKey('Demo#Pass2026', saltBase64: salt2, iterations: 1000);
      expect(k1a, k1b);
      expect(k1a, isNot(k2));
      expect(base64Decode(k1a).length, 32);
    });

    test('主密码哈希使用随机盐 PBKDF2，并兼容旧版无盐 SHA-256 自动升级', () async {
      final crypt = CryptService();
      final h1 = await crypt.hashPassword('Demo#Pass2026', iterations: 1000);
      final h2 = await crypt.hashPassword('Demo#Pass2026', iterations: 1000);
      expect(h1, startsWith(r'pbkdf2$sha256$'));
      expect(h1, isNot(h2));
      expect(await crypt.verifyPassword('Demo#Pass2026', h1), isTrue);
      expect(await crypt.verifyPassword('WrongPass', h1), isFalse);

      // 模拟旧版无盐 SHA-256 哈希
      final legacy = sha256.convert(utf8.encode('OldPass#1')).toString();
      expect(crypt.isLegacyPasswordHash(legacy), isTrue);
      expect(await crypt.verifyPassword('OldPass#1', legacy), isTrue);
      FlutterSecureStorage.setMockInitialValues({'master_password_hash': legacy});
      final auth = AuthService();
      final res = await auth.verifyPassword('OldPass#1');
      expect(res.success, isTrue);
    });
  });

  group('Secure-by-Default 与零数据丢失迁移', () {
    test('未设置主密码时，新增密钥默认由 Keychain 随机密钥加密落盘，写入工具为明文', () async {
      final auth = AuthService();
      expect(await auth.hasMasterPassword(), isFalse);

      final vm = KeyManagerViewModel();
      final now = DateTime(2026, 12, 29);
      expect(
        await vm.addKey(AIKey(
          name: 'DeepSeek Default',
          platform: 'DeepSeek',
          platformType: PlatformType.deepSeek,
          keyValue: 'sk-default-secret-1234',
          apiEndpoint: 'https://api.deepseek.com/anthropic',
          enableClaudeCode: true,
          claudeCodeBaseUrl: 'https://api.deepseek.com/anthropic',
          claudeCodeModel: 'deepseek-chat',
          tags: const [],
          createdAt: now,
          updatedAt: now,
        )),
        isTrue,
      );

      final stored = (await DatabaseService.instance.getAllKeys()).single;
      expect(stored.keyValue, isNot(contains('sk-default-secret-1234')), reason: 'SQLite 中不得存在明文');
      expect(stored.keyValue.trimLeft().startsWith('{'), isTrue);
      expect(maskKeyForCard(vm.allKeys.single), 'sk-••••1234');

      // 切换到 Claude Code 时应自动解密为明文写入
      expect(await vm.switchClaudeCodeProvider(stored.id!), isTrue);
      final written = File(p.join(home, '.claude', 'settings.json')).readAsStringSync();
      expect(written, contains('sk-default-secret-1234'));
    });

    test('升级旧版明文数据库：首次 loadKeys 自动备份并迁移为密文，不丢数据', () async {
      final now = DateTime(2026, 12, 29);
      // 直接往 SQLite 写入历史明文密钥
      await DatabaseService.instance.insertKey(AIKey(
        name: 'Legacy Plaintext Key',
        platform: 'DeepSeek',
        platformType: PlatformType.deepSeek,
        keyValue: 'sk-legacy-plain-5678',
        tags: const [],
        createdAt: now,
        updatedAt: now,
      ));
      final before = (await DatabaseService.instance.getAllKeys()).single;
      expect(before.keyValue, 'sk-legacy-plain-5678');

      final vm = KeyManagerViewModel();
      await vm.loadKeys(showLoading: false);

      final after = (await DatabaseService.instance.getAllKeys()).single;
      expect(after.keyValue, isNot('sk-legacy-plain-5678'));
      expect(after.keyValue.startsWith('{'), isTrue);
      final decrypted = await vm.getDecryptedKey(after.id!);
      expect(decrypted?.keyValue, 'sk-legacy-plain-5678');

      // 验证迁移前在 backups/ 下生成了备份文件
      final backupDir = Directory(p.join(tmp.path, 'backups'));
      expect(backupDir.existsSync(), isTrue);
      expect(backupDir.listSync().whereType<File>().where((f) => p.basename(f.path).contains('.pre-encrypt.')), isNotEmpty);
    });

    test('设置主密码 → 修改主密码 → 清除主密码：全程重加密不丢密钥', () async {
      final auth = AuthService();
      final vm = KeyManagerViewModel();
      final now = DateTime(2026, 12, 29);
      await vm.addKey(AIKey(
        name: 'Rotate Test',
        platform: 'DeepSeek',
        platformType: PlatformType.deepSeek,
        keyValue: 'sk-rotate-secret-9999',
        tags: const [],
        createdAt: now,
        updatedAt: now,
      ));
      final id = (await DatabaseService.instance.getAllKeys()).single.id!;

      // 1. 从默认 Keychain 密钥迁移到主密码 A
      final key0 = await auth.getEncryptionKey();
      await auth.setMasterPassword('PassA#2026', skipValidation: true);
      final keyA = await auth.getEncryptionKey();
      expect(keyA, isNot(key0));
      expect(await vm.reEncryptAllKeys(oldEncryptionKey: key0, newEncryptionKey: keyA), isTrue);
      expect((await vm.getDecryptedKey(id))?.keyValue, 'sk-rotate-secret-9999');

      // 2. 修改为主密码 B
      await auth.setMasterPassword('PassB#2026', skipValidation: true);
      final keyB = await auth.getEncryptionKey();
      expect(keyB, isNot(keyA));
      expect(await vm.reEncryptAllKeys(oldEncryptionKey: keyA, newEncryptionKey: keyB), isTrue);
      expect((await vm.getDecryptedKey(id))?.keyValue, 'sk-rotate-secret-9999');

      // 3. 清除主密码并回落到新 Keychain 默认密钥（仍加密，不退回明文）
      final keyC = await auth.clearMasterPasswordKeepKeychain();
      expect(keyC, isNotNull);
      expect(keyC, isNot(keyB));
      expect(await vm.reEncryptAllKeys(oldEncryptionKey: keyB, newEncryptionKey: keyC), isTrue);
      final rawAfterClear = (await DatabaseService.instance.getKeyById(id))!.keyValue;
      expect(rawAfterClear.startsWith('{'), isTrue);
      expect((await vm.getDecryptedKey(id))?.keyValue, 'sk-rotate-secret-9999');
    });
  });

  group('ClipboardService 自动清空', () {
    test('倒计时结束后自动清空剪贴板', () async {
      String clip = '';
      final svc = ClipboardService();
      svc.debugWriteOverride = (t) async => clip = t;
      svc.debugReadOverride = () async => clip;

      await svc.copyWithAutoClear('sk-secret-abc', delaySeconds: 1);
      expect(clip, 'sk-secret-abc');
      expect(svc.remainingSeconds, 1);

      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(clip, isEmpty);
      expect(svc.remainingSeconds, 0);
    });

    test('期间用户复制了其他内容时，到期不会误清', () async {
      String clip = '';
      final svc = ClipboardService();
      svc.debugWriteOverride = (t) async => clip = t;
      svc.debugReadOverride = () async => clip;

      await svc.copyWithAutoClear('sk-secret-abc', delaySeconds: 1);
      expect(clip, 'sk-secret-abc');

      // 模拟用户在倒计时期间复制了别的文本
      clip = 'something else user copied';
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(clip, 'something else user copied');
      expect(svc.remainingSeconds, 0);
    });
  });
}
