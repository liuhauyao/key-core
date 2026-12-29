import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../../models/ai_key.dart';
import '../../services/import_service.dart';
import '../../theme/kc_tokens.dart';
import '../../viewmodels/key_manager_viewmodel.dart';
import 'kc_logo.dart';
import 'kc_toast.dart';

/// 本机自动发现与一键导入密钥对话框（扫描 CLI 配置、~/.zshrc 及用户选择的 .env 文件）
class LocalKeyDiscoveryDialog extends StatefulWidget {
  const LocalKeyDiscoveryDialog({
    super.key,
    required this.viewModel,
    this.initialItems,
  });

  final KeyManagerViewModel viewModel;

  /// 仅供测试注入扫描结果
  final List<DiscoveredKey>? initialItems;

  static Future<int?> show(BuildContext context, KeyManagerViewModel viewModel) {
    return showDialog<int>(
      context: context,
      builder: (_) => LocalKeyDiscoveryDialog(viewModel: viewModel),
    );
  }

  @override
  State<LocalKeyDiscoveryDialog> createState() => _LocalKeyDiscoveryDialogState();
}

class _LocalKeyDiscoveryDialogState extends State<LocalKeyDiscoveryDialog> {
  final ImportService _importService = ImportService();
  final List<String> _extraEnvFiles = [];
  List<DiscoveredKey> _items = const [];
  final Set<String> _selectedValues = {};
  bool _scanning = true;
  bool _importing = false;

  @override
  void initState() {
    super.initState();
    if (widget.initialItems != null) {
      _items = widget.initialItems!;
      _selectedValues.addAll(_items.where((e) => !e.alreadyManaged).map((e) => e.keyValue));
      _scanning = false;
    } else {
      _scan();
    }
  }

  Future<void> _scan() async {
    setState(() => _scanning = true);
    final found = await _importService.scanLocalKeys(extraEnvFiles: _extraEnvFiles);
    if (!mounted) return;
    setState(() {
      _items = found;
      _selectedValues
        ..clear()
        ..addAll(found.where((e) => !e.alreadyManaged).map((e) => e.keyValue));
      _scanning = false;
    });
  }

  Future<void> _pickEnvFile() async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '选择要扫描的 .env 文件',
      allowMultiple: true,
    );
    if (result == null || result.files.isEmpty) return;
    for (final f in result.files) {
      if (f.path != null && !_extraEnvFiles.contains(f.path!)) {
        _extraEnvFiles.add(f.path!);
      }
    }
    await _scan();
  }

  Future<void> _importSelected() async {
    final targets = _items.where((e) => _selectedValues.contains(e.keyValue) && !e.alreadyManaged).toList();
    if (targets.isEmpty) return;
    setState(() => _importing = true);
    var imported = 0;
    final now = DateTime.now();
    for (final item in targets) {
      final ok = await widget.viewModel.addKey(AIKey(
        name: item.suggestedName,
        platform: item.platformType.value,
        platformType: item.platformType,
        keyValue: item.keyValue,
        apiEndpoint: item.apiEndpoint,
        tags: const ['自动导入'],
        createdAt: now,
        updatedAt: now,
      ));
      if (ok) imported++;
    }
    if (!mounted) return;
    setState(() => _importing = false);
    Navigator.of(context).pop(imported);
    showKcToast(context, '已自动导入 ' + imported.toString() + ' 把密钥到钥匙包', kind: KcToastKind.success);
  }

  @override
  Widget build(BuildContext context) {
    final cs = ShadTheme.of(context).colorScheme;
    final kc = context.kc;
    final unmanagedCount = _items.where((e) => !e.alreadyManaged).length;

    return Dialog(
      key: const ValueKey('localDiscovery.dialog'),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(KcRadius.dialog)),
      backgroundColor: cs.card,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 580, maxHeight: 540),
        child: Padding(
          padding: const EdgeInsets.all(KcSpace.x5),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.travel_explore_outlined, size: 20, color: cs.foreground),
                  const SizedBox(width: KcSpace.x2),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('本机自动发现与导入', style: KcType.title.copyWith(color: cs.foreground)),
                        Text(
                          '自动扫描 ~/.claude、~/.codex、~/.gemini、~/.openclaw、~/.zshrc 与项目 .env',
                          style: KcType.caption.copyWith(color: kc.text2),
                        ),
                      ],
                    ),
                  ),
                  ShadButton.outline(
                    key: const ValueKey('localDiscovery.pickEnv'),
                    height: 28,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    onPressed: _scanning || _importing ? null : _pickEnvFile,
                    leading: const Icon(Icons.folder_open_outlined, size: 14),
                    child: const Text('扫描 .env 文件…'),
                  ),
                ],
              ),
              const SizedBox(height: KcSpace.x4),
              Expanded(
                child: _scanning
                    ? const Center(child: CircularProgressIndicator())
                    : _items.isEmpty
                        ? Center(
                            key: const ValueKey('localDiscovery.empty'),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.check_circle_outline, size: 32, color: kc.text2),
                                const SizedBox(height: KcSpace.x2),
                                Text('未在本机常见配置中发现新密钥', style: KcType.strong.copyWith(color: cs.foreground)),
                                const SizedBox(height: 4),
                                Text('可点击右上角「扫描 .env 文件…」选择项目环境文件', style: KcType.caption.copyWith(color: kc.text2)),
                              ],
                            ),
                          )
                        : ListView.separated(
                            itemCount: _items.length,
                            separatorBuilder: (_, __) => const SizedBox(height: KcSpace.x2),
                            itemBuilder: (context, i) {
                              final item = _items[i];
                              final checked = _selectedValues.contains(item.keyValue);
                              return Container(
                                key: ValueKey('localDiscovery.item.' + i.toString()),
                                padding: const EdgeInsets.symmetric(horizontal: KcSpace.x3, vertical: KcSpace.x2),
                                decoration: BoxDecoration(
                                  color: cs.background,
                                  borderRadius: BorderRadius.circular(KcRadius.panel),
                                  border: Border.all(color: cs.border),
                                ),
                                child: Row(
                                  children: [
                                    Checkbox(
                                      value: item.alreadyManaged ? false : checked,
                                      onChanged: item.alreadyManaged
                                          ? null
                                          : (v) => setState(() {
                                                if (v == true) {
                                                  _selectedValues.add(item.keyValue);
                                                } else {
                                                  _selectedValues.remove(item.keyValue);
                                                }
                                              }),
                                    ),
                                    KcPlatformLogo(platform: item.platformType, name: item.suggestedName, size: 28, logoSize: 18),
                                    const SizedBox(width: KcSpace.x2),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            item.source,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: KcType.strong.copyWith(color: cs.foreground, fontSize: 13),
                                          ),
                                          Text(
                                            item.envName + ' · ' + item.maskedPreview,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: KcType.mono.copyWith(color: kc.text2, fontSize: 11.5),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (item.alreadyManaged)
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                        decoration: BoxDecoration(
                                          color: kc.subtle,
                                          borderRadius: BorderRadius.circular(999),
                                        ),
                                        child: Text('已纳管', style: KcType.badge.copyWith(color: kc.text2)),
                                      ),
                                  ],
                                ),
                              );
                            },
                          ),
              ),
              const SizedBox(height: KcSpace.x4),
              Row(
                children: [
                  Text(
                    '共发现 ' + _items.length.toString() + ' 把（未纳管 ' + unmanagedCount.toString() + ' 把）',
                    style: KcType.caption.copyWith(color: kc.text2),
                  ),
                  const Spacer(),
                  ShadButton.outline(
                    height: KcSize.control,
                    onPressed: _importing ? null : () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: KcSpace.x2),
                  ShadButton(
                    key: const ValueKey('localDiscovery.importBtn'),
                    height: KcSize.control,
                    onPressed: (_importing || _selectedValues.isEmpty) ? null : _importSelected,
                    child: Text(_importing ? '导入中…' : '导入已选 (' + _selectedValues.length.toString() + ')'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
