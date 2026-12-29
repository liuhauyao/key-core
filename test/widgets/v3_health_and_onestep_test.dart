import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:key_core/models/mcp_server.dart';
import 'package:key_core/utils/platform_icon_service.dart';
import 'package:key_core/viewmodels/key_manager_viewmodel.dart';
import 'package:key_core/views/screens/main_screen.dart';
import 'package:key_core/views/widgets/key_card.dart';

import '../fixtures/fake_key_manager_viewmodel.dart';
import '../fixtures/fake_keys.dart';
import '../fixtures/test_app.dart';

Finder cardFor(int id) => find.byWidgetPredicate((w) => w is KeyCard && w.aiKey.id == id);

void main() {
  setUpAll(() async {
    installTestPlatformMocks();
    await PlatformIconService.init();
  });

  testWidgets('顶部健康巡检条一键批量测活并更新卡片角标与余额标签，底栏 5 图标按钮不变', (tester) async {
    await setSurface(tester, const Size(1280, 820));
    final vm = FakeKeyManagerViewModel(buildFakeKeys());
    vm.debugHealthChecker = (key) async {
      if (key.id == 1) {
        return KeyHealthSnapshot(
          keyId: 1,
          isValid: true,
          latencyMs: 120,
          message: '200 OK',
          balanceText: '¥186.40',
          balanceAmount: 186.40,
          checkedAt: DateTime(2026, 12, 29),
        );
      }
      if (key.id == 3) {
        return KeyHealthSnapshot(
          keyId: 3,
          isValid: false,
          latencyMs: 85,
          message: '401 鉴权失败',
          checkedAt: DateTime(2026, 12, 29),
        );
      }
      return KeyHealthSnapshot(
        keyId: key.id!,
        isValid: true,
        latencyMs: 95,
        message: '200 OK',
        checkedAt: DateTime(2026, 12, 29),
      );
    };

    await tester.pumpWidget(buildTestApp(viewModel: vm, home: const MainScreen()));
    await settle(tester);

    expect(find.byKey(const ValueKey('keyGrid.healthBar')), findsOneWidget);
    expect(find.byKey(const ValueKey('keyGrid.healthCheckBtn')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('keyGrid.healthCheckBtn')));
    await settle(tester);

    expect(vm.healthSnapshots.length, vm.allKeys.length);
    expect(find.textContaining('把健康'), findsOneWidget);
    expect(find.textContaining('把失效'), findsOneWidget);

    // 卡片内容区显示健康圆点与余额/失效标签
    final card1 = cardFor(1);
    expect(find.descendant(of: card1, matching: find.byKey(const ValueKey('keyCard.healthDot'))), findsOneWidget);
    expect(find.descendant(of: card1, matching: find.byKey(const ValueKey('keyCard.healthBalance'))), findsOneWidget);
    // 底栏 5 个固定图标按钮保持原样
    expect(find.descendant(of: card1, matching: find.byKey(const ValueKey('keyCard.copy'))), findsOneWidget);
    expect(find.descendant(of: card1, matching: find.byKey(const ValueKey('keyCard.copyEndpoint'))), findsOneWidget);
    expect(find.descendant(of: card1, matching: find.byKey(const ValueKey('keyCard.hoverEdit'))), findsOneWidget);
    expect(find.descendant(of: card1, matching: find.byKey(const ValueKey('keyCard.openConsole'))), findsOneWidget);
    expect(find.descendant(of: card1, matching: find.byKey(const ValueKey('keyCard.more'))), findsOneWidget);

    final card3 = cardFor(3);
    expect(find.descendant(of: card3, matching: find.byKey(const ValueKey('keyCard.healthInvalid'))), findsOneWidget);
  });

  testWidgets('详情抽屉显示实时健康诊断看板并支持未启用工具一步「立即切换」', (tester) async {
    await setSurface(tester, const Size(1280, 820));
    final vm = FakeKeyManagerViewModel(buildFakeKeys());
    vm.debugHealthChecker = (key) async => KeyHealthSnapshot(
          keyId: key.id!,
          isValid: true,
          latencyMs: 142,
          message: '200 OK',
          balanceText: '¥98.50',
          balanceAmount: 98.50,
          checkedAt: DateTime(2026, 12, 29),
        );

    await tester.pumpWidget(buildTestApp(viewModel: vm, home: const MainScreen()));
    await settle(tester);

    // 点卡片 1 打开详情抽屉
    await tester.tap(cardFor(1));
    await settle(tester);

    expect(find.byKey(const ValueKey('keyDetails.healthCard')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('keyDetails.checkHealth')));
    await settle(tester);
    expect(find.text('¥98.50'), findsOneWidget);
    expect(find.text('200 OK · 142ms'), findsOneWidget);

    // 卡片 1 未启用 Gemini，点击「立即切换」一步完成启用+切换
    final oneStepGemini = find.byKey(const ValueKey('keyDetails.oneStepSwitch.gemini'));
    expect(oneStepGemini, findsOneWidget);
    await tester.ensureVisible(oneStepGemini);
    await tester.tap(oneStepGemini);
    await settle(tester);

    expect(vm.current[AiToolType.gemini], 1);
  });
}
