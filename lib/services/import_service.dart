import 'dart:convert';
import 'dart:io';
import '../models/ai_key.dart';
import '../models/platform_type.dart';
import '../services/platform_registry.dart';
import '../models/mcp_server.dart';
import '../services/database_service.dart';
import '../services/crypt_service.dart';
import '../services/auth_service.dart';
import '../services/mcp_database_service.dart';
import '../services/settings_service.dart';
import 'backup/backup_extras.dart';

/// 导入服务
class ImportService {
  ImportService({BackupExtras? extras}) : _extras = extras;

  final BackupExtras? _extras;
  final DatabaseService _databaseService = DatabaseService.instance;
  final McpDatabaseService _mcpDatabaseService = McpDatabaseService();
  final CryptService _cryptService = CryptService();
  final AuthService _authService = AuthService();
  final SettingsService _settingsService = SettingsService();

  /// 检测文件是否加密
  /// 返回 true 如果文件是加密的，false 如果是明文
  Future<bool> _isFileEncrypted(String fileContent) async {
    try {
      // 尝试直接解析JSON
      jsonDecode(fileContent);
      return false; // 能解析说明是明文
    } catch (e) {
      // 不能解析，可能是加密的
      // 检查是否是加密格式（以 { 开头，包含 data 和 iv 字段）
      try {
        final json = jsonDecode(fileContent);
        if (json is Map && json.containsKey('data') && json.containsKey('iv')) {
          return true; // 是加密格式
        }
      } catch (_) {
        // 不是JSON格式，可能是加密的
      }
      return true; // 默认认为是加密的
    }
  }

  /// 从JSON文件导入密钥
  /// filePassword: 如果文件是加密的，需要提供解密密码（可能是导出时的主密码）
  Future<ImportResult> importKeys(
      String filePath, String? filePassword) async {
    try {
      final file = File(filePath);
      if (!await file.exists()) {
        throw Exception('文件不存在');
      }

      final fileContent = await file.readAsString();

      // 检测文件是否加密
      final isEncrypted = await _isFileEncrypted(fileContent);
      
      String jsonContent;
      if (isEncrypted) {
        // 文件是加密的，需要密码解密
        if (filePassword == null || filePassword.isEmpty) {
          throw Exception('文件已加密，需要提供解密密码');
        }
        
        try {
          final encryptionKey = await _cryptService.generateEncryptionKey(filePassword);
          jsonContent = await _cryptService.decrypt(fileContent, encryptionKey);
        } catch (e) {
          throw Exception('解密失败，密码可能不正确');
        }
      } else {
        // 文件是明文的，直接使用
        jsonContent = fileContent;
      }

      final jsonData = jsonDecode(jsonContent) as Map<String, dynamic>;

      // 验证版本
      final version = jsonData['version'] as String?;
      if (version == null) {
        throw Exception('无效的导出文件格式');
      }

      final keysData = jsonData['keys'] as List<dynamic>?;
      final mcpServersData = jsonData['mcp_servers'] as List<dynamic>?;
      final extras = _extras ?? BackupExtras();

      // 兼容旧版本导出文件（可能没有mcp_servers字段）
      if (keysData == null &&
          (mcpServersData == null || mcpServersData.isEmpty) &&
          jsonData['prompts'] == null &&
          jsonData['skills'] == null) {
        throw Exception('文件中没有密钥或MCP服务数据');
      }

      // 检查当前应用是否设置了主密码
      final hasPassword = await _authService.hasMasterPassword();
      final encryptionKey = hasPassword ? await _authService.getEncryptionKey() : null;

      final importedKeys = <AIKey>[];
      final updatedKeys = <AIKey>[];
      final importedMcpServers = <McpServer>[];
      final updatedMcpServers = <McpServer>[];
      final errors = <String>[];

      // 导入时的基准时间，用于根据 sort_order 恢复排列顺序
      final importBaseTime = DateTime.now();

      // 处理密钥（如果存在）
      if (keysData != null && keysData.isNotEmpty) {
        for (final keyData in keysData) {
        try {
          final keyMap = keyData as Map<String, dynamic>;

          // 验证必需字段
          if (keyMap['name'] == null || keyMap['key_value'] == null) {
            errors.add('密钥缺少必需字段: ${keyMap['name'] ?? '未知'}');
            continue;
          }

          // 根据当前应用的主密码设置决定如何存储
          String finalKeyValue;
          if (hasPassword && encryptionKey != null) {
            // 如果当前应用设置了主密码，加密存储
            finalKeyValue = await _cryptService.encrypt(
              keyMap['key_value'] as String,
              encryptionKey,
            );
          } else {
            // 如果当前应用没有设置主密码，明文存储
            finalKeyValue = keyMap['key_value'] as String;
          }

          // 解析平台类型
          // 优先使用 platform 字段（平台名称）来恢复，因为它更可靠
          // 如果 platform 字段无法匹配，再尝试使用 platform_type 索引
          PlatformType platformType = PlatformType.custom;

          // 方法0：新版导出带 platform_type_id（稳定 ID），最可靠
          final typeId = keyMap['platform_type_id'];
          if (typeId is String && typeId.isNotEmpty) {
            platformType = PlatformRegistry.get(typeId) ?? PlatformType.custom;
          }

          // 方法1：使用 platform 字段（平台名称）恢复
          if (platformType == PlatformType.custom && keyMap['platform'] != null) {
            final platformName = keyMap['platform'] as String;
            if (platformName.isNotEmpty) {
              final platformTypeByName = PlatformRegistry.fromString(platformName);
              if (platformTypeByName != PlatformType.custom) {
                platformType = platformTypeByName;
              }
            }
          }
          
          // 方法2：旧版导出文件只有 platform_type 索引（索引随平台注册表变化，可能不准，最后才用）
          if (platformType == PlatformType.custom && typeId == null && keyMap['platform_type'] is int) {
            final typeIndex = keyMap['platform_type'] as int;
            if (typeIndex >= 0) {
              final allPlatforms = PlatformRegistry.values;
              if (typeIndex < allPlatforms.length) {
                platformType = allPlatforms[typeIndex];
              }
            }
          }
          
          // 如果都失败，使用 Custom
          if (platformType == PlatformType.custom) {
            platformType = PlatformType.custom;
          }

          // 解析标签
          List<String> tags = [];
          if (keyMap['tags'] != null) {
            if (keyMap['tags'] is List) {
              tags = List<String>.from(keyMap['tags']);
            } else if (keyMap['tags'] is String) {
              tags = (keyMap['tags'] as String)
                  .split(',')
                  .map((tag) => tag.trim())
                  .where((tag) => tag.isNotEmpty)
                  .toList();
            }
          }

          // 解析日期
          DateTime? expiryDate;
          if (keyMap['expiry_date'] != null) {
            try {
              expiryDate = DateTime.parse(keyMap['expiry_date'] as String);
            } catch (e) {
              // 忽略日期解析错误
            }
          }

          DateTime createdAt;
          try {
            createdAt = DateTime.parse(keyMap['created_at'] as String? ??
                DateTime.now().toIso8601String());
          } catch (e) {
            createdAt = DateTime.now();
          }

          DateTime updatedAt;
          try {
            updatedAt = DateTime.parse(keyMap['updated_at'] as String? ??
                DateTime.now().toIso8601String());
          } catch (e) {
            updatedAt = DateTime.now();
          }

          final keyName = keyMap['name'] as String;
          final keyPlatform = keyMap['platform'] as String? ?? platformType.value;

          // 检查是否已存在（根据 name + platform）
          final existingKey = await _databaseService.getKeyByNameAndPlatform(keyName, keyPlatform);

          // 子密钥：导出文件带 key_entries 时逐把解析，并按当前应用的主密码状态重新加密；
          // 无该字段（旧文件）→ 由 key_value 合成单把（与老数据零迁移一致）
          final (parsedEntries, parsedActive) = AIKey.parseKeyEntries(keyMap['key_entries']);
          List<KeyEntry>? finalEntries;
          if (parsedEntries != null) {
            finalEntries = <KeyEntry>[];
            for (final e in parsedEntries) {
              final plain = e.value;
              final stored = (hasPassword && encryptionKey != null && !plain.startsWith('{'))
                  ? await _cryptService.encrypt(plain, encryptionKey)
                  : plain;
              finalEntries.add(e.copyWith(value: stored));
            }
          }
          final activeIndex = finalEntries == null
              ? 0
              : parsedActive.clamp(0, finalEntries.length - 1);
          final activeEntry = finalEntries == null ? null : finalEntries[activeIndex];

          final key = AIKey(
            id: existingKey?.id, // 如果存在，保留原有ID
            name: keyName,
            platform: keyPlatform,
            platformType: platformType,
            managementUrl: keyMap['management_url'] as String?,
            apiEndpoint: keyMap['api_endpoint'] as String?,
            keyValue: activeEntry?.value ?? finalKeyValue,
            keyEntriesRaw: finalEntries,
            activeKeyIndex: activeIndex,
            isValidated: activeEntry?.validated ?? false,
            lastUsedAt: activeEntry?.lastUsedAt,
            expiryDate: expiryDate,
            tags: tags,
            notes: keyMap['notes'] as String?,
            isActive: keyMap['is_active'] as bool? ?? true,
            createdAt: existingKey != null ? existingKey.createdAt : createdAt,
            updatedAt: importBaseTime.subtract(Duration(microseconds: keyMap['sort_order'] as int? ?? 0)),
            isFavorite: keyMap['is_favorite'] as bool? ?? false,
            icon: keyMap['icon'] as String?,
            enableClaudeCode: keyMap['enable_claude_code'] as bool? ?? false,
            claudeCodeApiEndpoint: keyMap['claude_code_api_endpoint'] as String?,
            claudeCodeModel: keyMap['claude_code_model'] as String?,
            claudeCodeHaikuModel: keyMap['claude_code_haiku_model'] as String?,
            claudeCodeSonnetModel: keyMap['claude_code_sonnet_model'] as String?,
            claudeCodeOpusModel: keyMap['claude_code_opus_model'] as String?,
            claudeCodeBaseUrl: keyMap['claude_code_base_url'] as String?,
            enableCodex: keyMap['enable_codex'] as bool? ?? false,
            codexApiEndpoint: keyMap['codex_api_endpoint'] as String?,
            codexModel: keyMap['codex_model'] as String?,
            codexBaseUrl: keyMap['codex_base_url'] as String?,
            codexConfig: keyMap['codex_config'] != null
                ? (keyMap['codex_config'] is Map
                    ? (keyMap['codex_config'] as Map<String, dynamic>?)
                    : (keyMap['codex_config'] is String
                        ? (jsonDecode(keyMap['codex_config'] as String) as Map<String, dynamic>?)
                        : null))
                : null,
            enableGemini: keyMap['enable_gemini'] as bool? ?? false,
            geminiApiEndpoint: keyMap['gemini_api_endpoint'] as String?,
            geminiModel: keyMap['gemini_model'] as String?,
            geminiBaseUrl: keyMap['gemini_base_url'] as String?,
            enableOpenclaw: keyMap['enable_openclaw'] as bool? ?? false,
            openclawBaseUrl: keyMap['openclaw_base_url'] as String?,
            openclawModel: keyMap['openclaw_model'] as String?,
            claudeCodeConfig: _jsonMap(keyMap['claude_code_config']),
            enableClaudeDesktop: keyMap['enable_claude_desktop'] as bool? ?? false,
            claudeDesktopBaseUrl: keyMap['claude_desktop_base_url'] as String?,
            claudeDesktopModel: keyMap['claude_desktop_model'] as String?,
            toolConfigs: AIKey.parseToolConfigs(keyMap['tool_configs']),
            claudeDesktopSonnetModel: keyMap['claude_desktop_sonnet_model'] as String?,
            claudeDesktopHaikuModel: keyMap['claude_desktop_haiku_model'] as String?,
            claudeDesktopOpusModel: keyMap['claude_desktop_opus_model'] as String?,
          );

          if (existingKey != null) {
            updatedKeys.add(key);
          } else {
            importedKeys.add(key);
          }
        } catch (e) {
          final keyName = keyData is Map ? (keyData['name'] ?? '未知') : '未知';
          errors.add('导入密钥失败: $keyName: ${e.toString()}');
        }
      }
      }

      // 处理密钥：新增和更新
      if (importedKeys.isNotEmpty) {
        await _databaseService.insertKeys(importedKeys);
      }
      for (final key in updatedKeys) {
        try {
          await _databaseService.updateKey(key);
        } catch (e) {
          errors.add('更新密钥失败: ${key.name}: ${e.toString()}');
        }
      }

      // 处理MCP服务
      if (mcpServersData != null && mcpServersData.isNotEmpty) {
        for (final serverData in mcpServersData) {
          try {
            final serverMap = serverData as Map<String, dynamic>;
            
            // 验证必需字段
            if (serverMap['server_id'] == null || serverMap['name'] == null) {
              errors.add('MCP服务缺少必需字段: ${serverMap['name'] ?? '未知'}');
              continue;
            }

            final serverId = serverMap['server_id'] as String;
            
            // 检查是否已存在（根据 serverId）
            final existingServer = await _mcpDatabaseService.getMcpServerByServerId(serverId);

            // 解析参数
            List<String>? args;
            if (serverMap['args'] != null) {
              if (serverMap['args'] is List) {
                args = List<String>.from(serverMap['args']);
              }
            }

            Map<String, String>? env;
            if (serverMap['env'] != null) {
              if (serverMap['env'] is Map) {
                final envMap = serverMap['env'] as Map;
                if (envMap.isNotEmpty) {
                  env = Map<String, String>.from(envMap.map((key, value) => MapEntry(key.toString(), value.toString())));
                } else {
                  env = null; // 空Map视为null
                }
              }
            }

            Map<String, String>? headers;
            if (serverMap['headers'] != null) {
              if (serverMap['headers'] is Map) {
                final headersMap = serverMap['headers'] as Map;
                if (headersMap.isNotEmpty) {
                  headers = Map<String, String>.from(headersMap.map((key, value) => MapEntry(key.toString(), value.toString())));
                } else {
                  headers = null; // 空Map视为null
                }
              }
            }

            List<String>? tags;
            if (serverMap['tags'] != null) {
              if (serverMap['tags'] is List) {
                tags = List<String>.from(serverMap['tags']);
              }
            }

            DateTime createdAt;
            try {
              createdAt = DateTime.parse(serverMap['created_at'] as String? ?? DateTime.now().toIso8601String());
            } catch (e) {
              createdAt = DateTime.now();
            }

            DateTime updatedAt;
            try {
              updatedAt = DateTime.parse(serverMap['updated_at'] as String? ?? DateTime.now().toIso8601String());
            } catch (e) {
              updatedAt = DateTime.now();
            }

            final server = McpServer(
              id: existingServer?.id, // 如果存在，保留原有ID
              serverId: serverId,
              name: serverMap['name'] as String,
              description: serverMap['description'] as String?,
              icon: serverMap['icon'] as String?,
              serverType: McpServerType.fromString(serverMap['server_type'] as String? ?? 'stdio'),
              command: serverMap['command'] as String?,
              args: args,
              env: env,
              cwd: serverMap['cwd'] as String?,
              url: serverMap['url'] as String?,
              headers: headers,
              tags: tags,
              homepage: serverMap['homepage'] as String?,
              docs: serverMap['docs'] as String?,
              isActive: serverMap['is_active'] as bool? ?? true,
              createdAt: existingServer != null ? existingServer.createdAt : createdAt, // 保留原始创建时间
              updatedAt: DateTime.now(), // 更新时间为当前时间
            );

            if (existingServer != null) {
              await _mcpDatabaseService.updateMcpServer(server);
              updatedMcpServers.add(server);
            } else {
              await _mcpDatabaseService.addMcpServer(server);
              importedMcpServers.add(server);
            }
            // 按工具启用关系（只记录，不直接写工具配置）
            await extras.importMcpEnabledTools(serverId, serverMap['enabled_tools']);
          } catch (e) {
            final serverName = serverData is Map ? (serverData['name'] ?? '未知') : '未知';
            errors.add('导入MCP服务失败: $serverName: ${e.toString()}');
          }
        }
      }

      // 提示词 / Skills（新版导出文件才有）
      final promptCount = await extras.importPrompts(jsonData['prompts'], errors);
      final skillsResult = await extras.importSkills(jsonData['skills'], errors);

      // 处理官方 API Key 配置（如果存在）
      final officialApiKeysData = jsonData['official_api_keys'] as Map<String, dynamic>?;
      if (officialApiKeysData != null) {
        try {
          await _settingsService.init();
          
          // 导入官方 Claude API Key
          if (officialApiKeysData['claude'] != null) {
            final claudeApiKey = officialApiKeysData['claude'] as String?;
            if (claudeApiKey != null && claudeApiKey.isNotEmpty) {
              await _settingsService.setOfficialClaudeApiKey(claudeApiKey);
            }
          }
          
          // 导入官方 Codex API Key
          if (officialApiKeysData['codex'] != null) {
            final codexApiKey = officialApiKeysData['codex'] as String?;
            if (codexApiKey != null && codexApiKey.isNotEmpty) {
              await _settingsService.setOfficialCodexApiKey(codexApiKey);
            }
          }
          
          // 导入官方 Gemini API Key
          if (officialApiKeysData['gemini'] != null) {
            final geminiApiKey = officialApiKeysData['gemini'] as String?;
            if (geminiApiKey != null && geminiApiKey.isNotEmpty) {
              await _settingsService.setOfficialGeminiApiKey(geminiApiKey);
            }
          }
        } catch (e) {
          errors.add('导入官方 API Key 配置失败: ${e.toString()}');
        }
      }

      return ImportResult(
        success: true,
        importedCount: importedKeys.length,
        updatedCount: updatedKeys.length,
        mcpImportedCount: importedMcpServers.length,
        mcpUpdatedCount: updatedMcpServers.length,
        promptCount: promptCount,
        skillCount: skillsResult.skills,
        skillRepoCount: skillsResult.repos,
        errorCount: errors.length,
        errors: errors,
      );
    } catch (e) {
      return ImportResult(
        success: false,
        importedCount: 0,
        errorCount: 0,
        errors: [e.toString()],
      );
    }
  }
}

/// 导入结果
class ImportResult {
  final bool success;
  final int importedCount; // 新增的密钥数量
  final int updatedCount; // 更新的密钥数量
  final int mcpImportedCount; // 新增的MCP服务数量
  final int mcpUpdatedCount; // 更新的MCP服务数量
  final int promptCount; // 新增的提示词数量
  final int skillCount; // 恢复的 Skill 记录数量
  final int skillRepoCount; // 新增的 Skills 仓库数量
  final int errorCount;
  final List<String> errors;

  ImportResult({
    required this.success,
    required this.importedCount,
    this.updatedCount = 0,
    this.mcpImportedCount = 0,
    this.mcpUpdatedCount = 0,
    this.promptCount = 0,
    this.skillCount = 0,
    this.skillRepoCount = 0,
    required this.errorCount,
    required this.errors,
  });

  String get message {
    if (success) {
      final parts = <String>[];
      if (importedCount > 0 || updatedCount > 0) {
        final keyParts = <String>[];
        if (importedCount > 0) keyParts.add('新增 $importedCount 个密钥');
        if (updatedCount > 0) keyParts.add('更新 $updatedCount 个密钥');
        parts.add(keyParts.join('，'));
      }
      if (mcpImportedCount > 0 || mcpUpdatedCount > 0) {
        final mcpParts = <String>[];
        if (mcpImportedCount > 0) mcpParts.add('新增 $mcpImportedCount 个MCP服务');
        if (mcpUpdatedCount > 0) mcpParts.add('更新 $mcpUpdatedCount 个MCP服务');
        parts.add(mcpParts.join('，'));
      }
      if (promptCount > 0) parts.add('新增 $promptCount 条提示词');
      if (skillCount > 0 || skillRepoCount > 0) {
        parts.add('恢复 $skillCount 个 Skill 记录、$skillRepoCount 个仓库');
      }
      if (errorCount > 0) {
        parts.add('$errorCount 个失败');
      }
      return parts.isNotEmpty ? parts.join('；') : '导入完成';
    }
    return '导入失败: ${errors.join(', ')}';
  }
}

/// 导出文件中的 JSON 对象字段既可能是 Map 也可能是 JSON 字符串
Map<String, dynamic>? _jsonMap(Object? v) {
  if (v is Map) return v.cast<String, dynamic>();
  if (v is String && v.isNotEmpty) {
    try {
      final d = jsonDecode(v);
      if (d is Map) return d.cast<String, dynamic>();
    } catch (_) {}
  }
  return null;
}


/// 本机自动扫描发现的候选 API 密钥
class DiscoveredKey {
  final String source;
  final String envName;
  final String keyValue;
  final String? apiEndpoint;
  final PlatformType platformType;
  final String suggestedName;
  final bool alreadyManaged;

  const DiscoveredKey({
    required this.source,
    required this.envName,
    required this.keyValue,
    this.apiEndpoint,
    required this.platformType,
    required this.suggestedName,
    this.alreadyManaged = false,
  });

  String get maskedPreview {
    if (keyValue.length <= 8) return '••••••••';
    final dash = keyValue.indexOf('-');
    final prefix = (dash > 0 && dash <= 6) ? keyValue.substring(0, dash + 1) : keyValue.substring(0, 3);
    return prefix + '••••' + keyValue.substring(keyValue.length - 4);
  }
}

extension LocalKeyDiscovery on ImportService {
  static const Map<String, String> _knownEnvToPlatformId = {
    'ANTHROPIC_AUTH_TOKEN': 'anthropic',
    'ANTHROPIC_API_KEY': 'anthropic',
    'OPENAI_API_KEY': 'openAI',
    'DEEPSEEK_API_KEY': 'deepSeek',
    'DASHSCOPE_API_KEY': 'bailian',
    'GEMINI_API_KEY': 'gemini',
    'GOOGLE_API_KEY': 'gemini',
    'ZHIPU_API_KEY': 'zhipu',
    'BIGMODEL_API_KEY': 'zhipu',
    'MOONSHOT_API_KEY': 'kimi',
    'KIMI_API_KEY': 'kimi',
    'SILICONFLOW_API_KEY': 'siliconFlow',
    'MINIMAX_API_KEY': 'minimax',
    'OPENROUTER_API_KEY': 'openRouter',
    'GROQ_API_KEY': 'groq',
    'FIREWORKS_API_KEY': 'fireworks',
    'CEREBRAS_API_KEY': 'cerebras',
    'SAMBANOVA_API_KEY': 'sambanova',
    'DEEPINFRA_API_KEY': 'deepinfra',
    'ARK_API_KEY': 'volcengine',
    'VOLCENGINE_API_KEY': 'volcengine',
    'XAI_API_KEY': 'xai',
    'PERPLEXITY_API_KEY': 'perplexity',
    'MISTRAL_API_KEY': 'mistral',
    'MODELSCOPE_API_KEY': 'modelScope',
  };

  /// 扫描本机常见 CLI 配置（Claude / Codex / Gemini / OpenClaw）、Shell 环境（~/.zshrc 等）以及指定 .env 文件。
  Future<List<DiscoveredKey>> scanLocalKeys({
    String? homeDirOverride,
    List<String> extraEnvFiles = const [],
    Set<String>? existingPlaintextKeys,
  }) async {
    final home = homeDirOverride ?? Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '';
    final managed = existingPlaintextKeys ?? await _loadExistingPlaintextKeySet();
    final seenValues = <String>{};
    final results = <DiscoveredKey>[];

    void collect({
      required String source,
      required String envName,
      required String rawValue,
      String? endpoint,
      String? providerHint,
    }) {
      final value = rawValue.trim();
      if (!_looksLikeApiKey(value)) return;
      if (!seenValues.add(value)) return;
      final platform = _inferPlatform(envName: envName, value: value, endpoint: endpoint, providerHint: providerHint);
      results.add(DiscoveredKey(
        source: source,
        envName: envName,
        keyValue: value,
        apiEndpoint: endpoint,
        platformType: platform,
        suggestedName: platform.value + ' (' + source.split('/').last + ')',
        alreadyManaged: managed.contains(value),
      ));
    }

    if (home.isNotEmpty) {
      // 1. ~/.claude/settings.json
      _scanJsonFile(home + '/.claude/settings.json', '~/.claude/settings.json', (json) {
        final env = json['env'];
        if (env is Map) {
          final baseUrl = env['ANTHROPIC_BASE_URL']?.toString();
          for (final k in const ['ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_API_KEY']) {
            final v = env[k]?.toString();
            if (v != null && v.isNotEmpty) {
              collect(source: '~/.claude/settings.json', envName: k, rawValue: v, endpoint: baseUrl);
            }
          }
        }
      });

      // 2. ~/.codex/auth.json
      _scanJsonFile(home + '/.codex/auth.json', '~/.codex/auth.json', (json) {
        final v = json['OPENAI_API_KEY']?.toString();
        if (v != null && v.isNotEmpty) {
          collect(source: '~/.codex/auth.json', envName: 'OPENAI_API_KEY', rawValue: v);
        }
      });

      // 3. ~/.gemini/.env
      _scanEnvStyleFile(home + '/.gemini/.env', '~/.gemini/.env', collect);

      // 4. ~/.openclaw/openclaw.json
      _scanJsonFile(home + '/.openclaw/openclaw.json', '~/.openclaw/openclaw.json', (json) {
        final models = json['models'];
        final providers = models is Map ? models['providers'] : null;
        if (providers is Map) {
          for (final entry in providers.entries) {
            final p = entry.value;
            if (p is Map) {
              final apiKey = p['apiKey']?.toString();
              final baseUrl = p['baseUrl']?.toString();
              if (apiKey != null && apiKey.isNotEmpty) {
                collect(
                  source: '~/.openclaw/openclaw.json',
                  envName: entry.key.toString(),
                  rawValue: apiKey,
                  endpoint: baseUrl,
                  providerHint: entry.key.toString(),
                );
              }
            }
          }
        }
      });

      // 5. Shell profiles (~/.zshrc, ~/.zprofile, ~/.bash_profile, ~/.bashrc)
      for (final rc in const ['.zshrc', '.zprofile', '.bash_profile', '.bashrc']) {
        _scanEnvStyleFile(home + '/' + rc, '~/' + rc, collect);
      }
    }

    // 6. 用户额外指定的 .env 文件
    for (final envPath in extraEnvFiles) {
      final display = (home.isNotEmpty && envPath.startsWith(home))
          ? '~' + envPath.substring(home.length)
          : envPath;
      _scanEnvStyleFile(envPath, display, collect);
    }

    return results;
  }

  Future<Set<String>> _loadExistingPlaintextKeySet() async {
    final out = <String>{};
    try {
      final keys = await _databaseService.getAllKeys();
      final encryptionKey = await _authService.getEncryptionKey();
      for (final k in keys) {
        for (final entry in k.keyEntries) {
          var v = entry.value;
          if (v.startsWith('{') && encryptionKey != null) {
            try {
              v = await _cryptService.decrypt(v, encryptionKey);
            } catch (_) {}
          }
          if (v.isNotEmpty && !v.startsWith('{')) out.add(v.trim());
        }
      }
    } catch (_) {}
    return out;
  }

  void _scanJsonFile(String filePath, String sourceLabel, void Function(Map<String, dynamic>) onParsed) {
    try {
      final f = File(filePath);
      if (!f.existsSync()) return;
      final decoded = jsonDecode(f.readAsStringSync());
      if (decoded is Map<String, dynamic>) onParsed(decoded);
    } catch (_) {}
  }

  void _scanEnvStyleFile(
    String filePath,
    String sourceLabel,
    void Function({required String source, required String envName, required String rawValue, String? endpoint, String? providerHint}) collect,
  ) {
    try {
      final f = File(filePath);
      if (!f.existsSync()) return;
      final lines = f.readAsLinesSync();
      final vars = <String, String>{};
      final lineRe = RegExp(r'^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.+?)\s*$');
      for (final rawLine in lines) {
        final trimmed = rawLine.trim();
        if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
        final m = lineRe.firstMatch(trimmed);
        if (m == null) continue;
        final k = m.group(1)!;
        var v = m.group(2)!.trim();
        // 先提取引号内值（兼容引号后带行尾注释），否则去掉行尾注释
        if (v.startsWith('"') && v.indexOf('"', 1) > 0) {
          v = v.substring(1, v.indexOf('"', 1));
        } else if (v.startsWith("'") && v.indexOf("'", 1) > 0) {
          v = v.substring(1, v.indexOf("'", 1));
        } else {
          final hashIdx = v.indexOf(' #');
          if (hashIdx > 0) v = v.substring(0, hashIdx).trim();
        }
        vars[k] = v;
      }
      for (final entry in vars.entries) {
        final keyUpper = entry.key.toUpperCase();
        final isKnown = _knownEnvToPlatformId.containsKey(keyUpper);
        final looksLikeKeyVar = keyUpper.endsWith('_API_KEY') || keyUpper.endsWith('_AUTH_TOKEN');
        if (!isKnown && !looksLikeKeyVar) continue;
        String? endpoint;
        if (keyUpper.startsWith('ANTHROPIC_')) {
          endpoint = vars['ANTHROPIC_BASE_URL'];
        } else if (keyUpper.startsWith('OPENAI_')) {
          endpoint = vars['OPENAI_BASE_URL'];
        } else if (keyUpper.startsWith('GEMINI_') || keyUpper.startsWith('GOOGLE_')) {
          endpoint = vars['GOOGLE_GEMINI_BASE_URL'];
        }
        collect(source: sourceLabel, envName: entry.key, rawValue: entry.value, endpoint: endpoint);
      }
    } catch (_) {}
  }

  bool _looksLikeApiKey(String v) {
    if (v.length < 12) return false;
    if (v.startsWith(r'$') || v.contains(r'${')) return false;
    final lower = v.toLowerCase();
    if (lower.contains('your_') || lower.contains('your-') || lower.contains('replace_me') || lower == 'changeme' || lower.contains('example')) {
      return false;
    }
    return !v.contains(' ');
  }

  PlatformType _resolvePlatform(String id) => PlatformRegistry.get(id) ?? PlatformType.dynamic(id: id, value: id, iconName: 'key', color: PlatformType.custom.color);

  PlatformType _inferPlatform({
    required String envName,
    required String value,
    String? endpoint,
    String? providerHint,
  }) {
    final ep = (endpoint ?? '').toLowerCase();
    if (ep.contains('deepseek.com')) return PlatformType.deepSeek;
    if (ep.contains('bigmodel.cn')) return _resolvePlatform('zhipu');
    if (ep.contains('dashscope.aliyuncs.com')) return _resolvePlatform('bailian');
    if (ep.contains('siliconflow.cn')) return _resolvePlatform('siliconFlow');
    if (ep.contains('moonshot.cn') || ep.contains('kimi.com') || ep.contains('kimi.ai')) return _resolvePlatform('kimi');
    if (ep.contains('minimaxi.com') || ep.contains('minimax.cn')) return _resolvePlatform('minimax');
    if (ep.contains('openrouter.ai')) return _resolvePlatform('openRouter');
    if (ep.contains('volces.com')) return _resolvePlatform('volcengine');
    if (ep.contains('groq.com')) return _resolvePlatform('groq');
    if (ep.contains('fireworks.ai')) return _resolvePlatform('fireworks');
    if (ep.contains('cerebras.ai')) return _resolvePlatform('cerebras');
    if (ep.contains('sambanova.ai')) return _resolvePlatform('sambanova');
    if (ep.contains('deepinfra.com')) return _resolvePlatform('deepinfra');
    if (ep.contains('api.anthropic.com')) return PlatformType.anthropic;
    if (ep.contains('api.openai.com')) return PlatformType.openAI;

    if (value.startsWith('sk-ant-')) return PlatformType.anthropic;
    if (value.startsWith('sk-or-')) return _resolvePlatform('openRouter');
    if (value.startsWith('gsk_')) return _resolvePlatform('groq');
    if (value.startsWith('AIza')) return PlatformType.google;

    final byEnv = _knownEnvToPlatformId[envName.toUpperCase()];
    if (byEnv != null) return _resolvePlatform(byEnv);

    if (providerHint != null && providerHint.isNotEmpty) {
      final h = providerHint.toLowerCase();
      if (h.contains('deepseek')) return PlatformType.deepSeek;
      if (h.contains('anthropic') || h.contains('claude')) return PlatformType.anthropic;
      if (h.contains('openai')) return PlatformType.openAI;
      if (h.contains('gemini') || h.contains('google')) return PlatformType.google;
    }
    return PlatformType.custom;
  }
}
