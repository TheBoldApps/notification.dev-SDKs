import 'dart:async';
import 'dart:convert';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:notification_dev/notification_dev.dart';
import 'package:notification_dev/src/background.dart';

final handled = <NotificationActionEvent>[];

@pragma('vm:entry-point')
Future<void> recordAction(NotificationActionEvent action) async {
  handled.add(action);
}

@pragma('vm:entry-point')
Future<void> failingAction(NotificationActionEvent action) async {
  throw StateError('offline');
}

const event = {
  'actionId': 'archive',
  'deliveryId': 'delivery',
  'notification': {
    'deliveryId': 'delivery',
    'associationId': 'association',
    'expiresAt': 1900000000000,
    'title': 'Title',
    'body': 'Body',
    'data': {'orderId': '1'},
    'actions': [
      {'id': 'archive', 'title': 'Archive', 'opensApp': false},
    ],
  },
  'occurredAt': 1900000000000,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.notification/sdk');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    handled.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('registration sends the dispatcher and handler handles', () async {
    await NotificationDev.onBackgroundAction(recordAction);
    final arguments = calls.single.arguments as Map;
    expect(calls.single.method, 'setBackgroundActionHandler');
    expect(
      arguments['callbackHandle'],
      PluginUtilities.getCallbackHandle(recordAction)!.toRawHandle(),
    );
    expect(
      arguments['dispatcherHandle'],
      PluginUtilities.getCallbackHandle(
        notificationDevBackgroundDispatcher,
      )!.toRawHandle(),
    );
    final dispatcher = PluginUtilities.getCallbackFromHandle(
      CallbackHandle.fromRawHandle(arguments['dispatcherHandle'] as int),
    );
    expect(dispatcher, same(notificationDevBackgroundDispatcher));
  });

  test('registration works before initialize and can be removed', () async {
    await NotificationDev.onBackgroundAction(null);
    expect(calls.single.arguments, {
      'dispatcherHandle': null,
      'callbackHandle': null,
    });
  });

  test('closures are rejected because they have no callback handle', () {
    expect(
      () => NotificationDev.onBackgroundAction((_) async {}),
      throwsA(
        isA<SdkException>().having((e) => e.code, 'code', 'INVALID_ARGUMENT'),
      ),
    );
    expect(calls, isEmpty);
  });

  group('dispatcher', () {
    MethodCall action(Function handler) => MethodCall('action', {
      'handle': PluginUtilities.getCallbackHandle(handler)!.toRawHandle(),
      'event': jsonEncode(event),
    });

    test('signals ready, then runs the looked-up handler per tap', () async {
      final native = <MethodCall>[];
      messenger.setMockMethodCallHandler(backgroundChannel, (call) async {
        native.add(call);
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(backgroundChannel, null),
      );
      notificationDevBackgroundDispatcher();
      await Future<void>.delayed(Duration.zero);
      expect(native.single.method, 'ready');

      final reply = Completer<ByteData?>();
      messenger.handlePlatformMessage(
        backgroundChannel.name,
        const StandardMethodCodec().encodeMethodCall(action(recordAction)),
        reply.complete,
      );
      final envelope = await reply.future;
      expect(const StandardMethodCodec().decodeEnvelope(envelope!), isNull);
      expect(handled.single.actionId, 'archive');
      expect(handled.single.notification.data['orderId'], '1');
      expect(handled.single.action!.opensApp, isFalse);
    });

    test('handler errors are reported and returned as failures', () async {
      final reported = <FlutterErrorDetails>[];
      final previous = FlutterError.onError;
      FlutterError.onError = reported.add;
      addTearDown(() => FlutterError.onError = previous);
      await expectLater(
        handleBackgroundCall(action(failingAction)),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'BACKGROUND_ACTION_FAILED',
          ),
        ),
      );
      expect(reported.single.exception, isA<StateError>());
    });

    test('a stale handle is reported as unhandled', () async {
      await expectLater(
        handleBackgroundCall(action(recordAction), lookup: (_) => null),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'BACKGROUND_ACTION_UNHANDLED',
          ),
        ),
      );
      expect(handled, isEmpty);
    });

    test('unknown methods are not implemented', () async {
      await expectLater(
        handleBackgroundCall(const MethodCall('other')),
        throwsA(isA<MissingPluginException>()),
      );
    });
  });
}
