import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:key_core/models/ai_key.dart';
import 'package:key_core/models/platform_type.dart';
import 'package:key_core/services/database_service.dart';
import 'package:key_core/services/import_service.dart';
import 'package:key_core/services/platform_registry.dart';
import 'package:key_core/utils/platform_icon_service.dart';
import 'package:key_core/views/widgets/local_key_discovery_dialog.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../fixtures/fake_key_manager_viewmodel.dart';
import '../fixtures/test_app.dart';

class _RecordingVm extends FakeKeyManagerViewModel {
  _RecordingVm() : super([]);
  final List<AIKey> added = [];
  @override
  Future<bool> addKey(AIKey key) async {
    added.add(key);
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory tmp;
  late String home;

  setUpAll(() async {
    installTestPlatformMocks();
    await PlatformIconService.init();
  });

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('kc_discover_');
    home = p.join(tmp.path, 'home');
    Directory(p.join(home, '.claude')).createSync(recursive: true);
    Directory(p.join(home, '.codex')).createSync(recursive: true);
    Directory(p.join(home, '.gemini')).createSync(recursive: true);
    Directory(p.join(home, '.openclaw')).createSync(recursive: true);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    PlatformRegistry.initBuiltinPlatforms();
    await DatabaseService.instance.close();
    DatabaseService.debugDatabasePathOverride = inMemoryDatabasePath;
  });

  tearDown(() async {
    await DatabaseService.instance.close();
    DatabaseService.debugDatabasePathOverride = null;
    tmp.deleteSync(recursive: true);
  });

  test('扫描本机 CLI 配置、~/.zshrc 与项目 .env：正确识别供应商、过滤占位符并去重', () async {
    // 1. ~/.claude/settings.json (DeepSeek Anthropic 兼容地址)
    File(p.join(home, '.claude', 'settings.json')).writeAsStringSync(jsonEncode({
      'env': {
        'ANTHROPIC_BASE_URL': 'https://api.deepseek.com/anthropic',
        'ANTHROPIC_AUTH_TOKEN': 'sk-deepseek-claude-123456',
      }
    }));

    // 2. ~/.codex/auth.json
    File(p.join(home, '.codex', 'auth.json')).writeAsStringSync(jsonEncode({
      'OPENAI_API_KEY': 'sk-openai-codex-abcdef1234',
    }));

    // 3. ~/.gemini/.env
    File(p.join(home, '.gemini', '.env')).writeAsStringSync('GEMINI_API_KEY=AIzaSyTestGeminiKey123456\n');

    // 4. ~/.openclaw/openclaw.json
    File(p.join(home, '.openclaw', 'openclaw.json')).writeAsStringSync(jsonEncode({
      'models': {
        'providers': {
          'siliconflow': {
            'baseUrl': 'https://api.siliconflow.cn/v1',
            'apiKey': 'sk-siliconflow-openclaw-9999',
          }
        }
      }
    }));

    // 5. ~/.zshrc (包含有效 Key、重复 Key、占位符与变量引用)
    File(p.join(home, '.zshrc')).writeAsStringSync([
      'export GROQ_API_KEY="gsk_test_groq_key_1234567890"',
      'export OPENAI_API_KEY="sk-openai-codex-abcdef1234" # duplicate',
      'export FAKE_API_KEY="your_api_key_here"',
      r'export REF_API_KEY="$OTHER_SECRET"',
    ].join('\n'));

    // 6. 项目 .env
    final projectEnv = p.join(tmp.path, 'project.env');
    File(projectEnv).writeAsStringSync('DASHSCOPE_API_KEY=sk-dashscope-project-55556666\n');

    final found = await ImportService().scanLocalKeys(
      homeDirOverride: home,
      extraEnvFiles: [projectEnv],
      existingPlaintextKeys: {'sk-openai-codex-abcdef1234'},
    );

    expect(found.length, 6);
    expect(found.any((k) => k.keyValue == 'sk-deepseek-claude-123456' && k.platformType == PlatformType.deepSeek), isTrue);
    expect(found.any((k) => k.keyValue == 'sk-openai-codex-abcdef1234' && k.alreadyManaged), isTrue);
    expect(found.any((k) => k.keyValue == 'AIzaSyTestGeminiKey123456' && k.platformType == PlatformType.google), isTrue);
    expect(found.any((k) => k.keyValue == 'sk-siliconflow-openclaw-9999' && k.platformType.id == 'siliconFlow'), isTrue);
    expect(found.any((k) => k.keyValue == 'gsk_test_groq_key_1234567890' && k.platformType.id == 'groq'), isTrue);
    expect(found.any((k) => k.keyValue == 'sk-dashscope-project-55556666' && k.platformType.id == 'bailian'), isTrue);
  });

  testWidgets('LocalKeyDiscoveryDialog 一键导入未纳管密钥', (tester) async {
    await setSurface(tester, const Size(1280, 820));
    final vm = _RecordingVm();
    final items = [
      const DiscoveredKey(
        source: '~/.zshrc',
        envName: 'DEEPSEEK_API_KEY',
        keyValue: 'sk-discover-new-12345678',
        platformType: PlatformType.deepSeek,
        suggestedName: 'DeepSeek (.zshrc)',
        alreadyManaged: false,
      ),
      const DiscoveredKey(
        source: '~/.codex/auth.json',
        envName: 'OPENAI_API_KEY',
        keyValue: 'sk-already-managed-999999',
        platformType: PlatformType.openAI,
        suggestedName: 'OpenAI (auth.json)',
        alreadyManaged: true,
      ),
    ];

    await tester.pumpWidget(buildTestApp(
      viewModel: vm,
      home: Scaffold(body: LocalKeyDiscoveryDialog(viewModel: vm, initialItems: items)),
    ));
    await settle(tester);

    expect(find.byKey(const ValueKey('localDiscovery.dialog')), findsOneWidget);
    expect(find.text('已纳管'), findsOneWidget);
    expect(find.text('导入已选 (1)'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('localDiscovery.importBtn')));
    await settle(tester);
    expect(vm.added.length, 1);
    expect(vm.added.single.name, 'DeepSeek (.zshrc)');
  });
}
