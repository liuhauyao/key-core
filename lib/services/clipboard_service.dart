import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class ClipboardService {
  ClipboardService._internal();
  static final ClipboardService _instance = ClipboardService._internal();
  factory ClipboardService() => _instance;

  /// 当前自动清空剩余秒数（0 表示无待清空任务）
  final ValueNotifier<int> remainingSecondsNotifier = ValueNotifier<int>(0);

  /// 仅供测试注入自定义剪贴板读写器
  @visibleForTesting
  Future<void> Function(String text)? debugWriteOverride;

  @visibleForTesting
  Future<String?> Function()? debugReadOverride;

  Timer? _countdownTimer;
  String? _lastCopiedSecret;

  int get remainingSeconds => remainingSecondsNotifier.value;

  Future<void> copyToClipboard(String text) async {
    if (debugWriteOverride != null) {
      await debugWriteOverride!(text);
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
  }

  Future<String?> getFromClipboard() async {
    if (debugReadOverride != null) {
      return await debugReadOverride!();
    }
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    return data?.text;
  }

  /// 复制敏感文本并在 [delaySeconds] 秒后自动清空剪贴板。
  /// 到期前会比对当前剪贴板内容：仅当仍为本次复制的密钥时才清空，绝不误删用户后来复制的内容。
  Future<void> copyWithAutoClear(String text, {int delaySeconds = 30}) async {
    cancelAutoClear();
    await copyToClipboard(text);
    if (delaySeconds <= 0) return;

    _lastCopiedSecret = text;
    remainingSecondsNotifier.value = delaySeconds;

    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
      final next = remainingSecondsNotifier.value - 1;
      if (next > 0) {
        remainingSecondsNotifier.value = next;
        return;
      }
      timer.cancel();
      _countdownTimer = null;
      remainingSecondsNotifier.value = 0;
      final expected = _lastCopiedSecret;
      _lastCopiedSecret = null;
      if (expected == null) return;
      try {
        final current = await getFromClipboard();
        if (current == expected) {
          await clearClipboard();
        }
      } catch (_) {}
    });
  }

  /// 取消当前待执行的自动清空计时器
  void cancelAutoClear() {
    _countdownTimer?.cancel();
    _countdownTimer = null;
    _lastCopiedSecret = null;
    if (remainingSecondsNotifier.value != 0) {
      remainingSecondsNotifier.value = 0;
    }
  }

  Future<void> clearClipboard() async {
    try {
      await copyToClipboard('');
    } catch (_) {}
  }
}
