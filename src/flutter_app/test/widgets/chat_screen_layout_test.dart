import 'package:acp_remote/core/database/app_database.dart';
import 'package:acp_remote/core/models/agent_capabilities.dart';
import 'package:acp_remote/core/models/connection_state.dart';
import 'package:acp_remote/core/providers/connection_provider.dart';
import 'package:acp_remote/core/providers/database_provider.dart';
import 'package:acp_remote/features/chat/view/chat_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ConnectedForLayout extends ConnectionNotifier {
  _ConnectedForLayout(super.ref, {bool reconnecting = false}) {
    state = AcpConnection(
      state: reconnecting
          ? const AcpConnectionState.reconnecting()
          : const AcpConnectionState.connected(),
      paired: true,
      daemonConnected: !reconnecting,
      capabilities: const AgentCapabilities(supportsLoadSession: false),
    );
  }
}

void main() {
  testWidgets('reconnecting state has a clear retry action', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final db = AppDatabase.test();
    addTearDown(db.close);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWith((ref) => db),
          connectionProvider.overrideWith(
            (ref) => _ConnectedForLayout(ref, reconnecting: true),
          ),
        ],
        child: const MaterialApp(
          home: ChatScreen(sessionId: 'layout-session', cwd: '/project'),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text('Reconnecting'), findsWidgets);
    expect(find.text('Retry'), findsWidgets);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 11));
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets(
      'small phone composer stays visible with keyboard: $brightness',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final db = AppDatabase.test();
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1;
        addTearDown(() async {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          tester.view.resetViewInsets();
          await db.close();
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWith((ref) => db),
              connectionProvider.overrideWith(
                (ref) => _ConnectedForLayout(ref),
              ),
            ],
            child: MaterialApp(
              theme: ThemeData(brightness: brightness, useMaterial3: true),
              home: const ChatScreen(
                sessionId: 'layout-session',
                cwd: '/project',
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));

        expect(find.text('project'), findsOneWidget);
        expect(find.byTooltip('Search messages'), findsOneWidget);
        await tester.tap(find.byTooltip('Search messages'));
        await tester.pump();
        expect(find.byType(TextField), findsNWidgets(2));
        await tester.tap(find.byTooltip('Search messages'));
        await tester.pump();
        expect(find.byTooltip('Session options'), findsOneWidget);
        await tester.tap(find.byTooltip('Session options'));
        await tester.pumpAndSettle();
        expect(find.text('Commands'), findsOneWidget);
        expect(find.text('Close session'), findsOneWidget);
        await tester.tapAt(const Offset(8, 180));
        await tester.pumpAndSettle();
        expect(find.byTooltip('Attach file'), findsOneWidget);
        expect(find.byKey(const ValueKey('send')), findsOneWidget);
        expect(tester.takeException(), isNull);

        tester.view.viewInsets = const FakeViewPadding(bottom: 280);
        await tester.pump();
        await tester.enterText(
          find.byType(TextField).last,
          'First line\nSecond line\nThird line\nFourth line',
        );
        await tester.pump();

        final send = tester.getRect(find.byKey(const ValueKey('send')));
        expect(send.bottom, lessThanOrEqualTo(360));
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(seconds: 11));
      },
    );
  }
}
