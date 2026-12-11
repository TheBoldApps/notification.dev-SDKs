import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:notification_dev/notification_dev.dart';

void main() {
  final legacy = <String, Object?>{
    'deliveryId': 'delivery',
    'associationId': 'association',
    'expiresAt': 1900000000000,
    'title': 'Title',
    'body': 'Body',
    'data': {
      'nested': [1, true, null],
    },
  };

  test('legacy payloads retain defaults', () {
    final payload = NotificationPayload.fromJson(legacy);
    expect(payload.version, 1);
    expect(payload.ios, isNull);
    expect(payload.collapseId, isNull);
    expect(payload.data['nested'], [1, true, null]);
  });

  test('advanced payloads preserve options and explicit silence', () {
    final payload = NotificationPayload.fromJson({
      ...legacy,
      'collapseId': 'chat:1',
      'threadId': 'chat:1',
      'ttlSeconds': 60,
      'priority': 'normal',
      'ios': {'sound': null, 'badge': 0, 'mutableContent': true},
      'android': {
        'channelId': 'chat',
        'groupKey': 'chat:1',
        'groupSummary': 'Two messages',
      },
      'imageUrl': 'https://example.com/image.png',
      'contentAvailable': true,
    });
    expect(payload.collapseId, 'chat:1');
    expect(payload.ios!.hasSound, isTrue);
    expect(payload.ios!.sound, isNull);
    expect(payload.ios!.badge, 0);
    expect(payload.android!.groupSummary, 'Two messages');
    expect(payload.contentAvailable, isTrue);
    expect(IosNotificationOptions.fromJson({}).hasSound, isFalse);
    expect(() => payload.data['new'] = true, throwsUnsupportedError);
  });

  test('communication metadata survives native bridge decoding', () {
    final payload = NotificationPayload.fromJson({
      ...legacy,
      'communication': {
        'sender': {
          'id': 'sender-1',
          'name': 'Anna',
          'avatarUrl': 'https://example.com/avatar.jpg',
        },
        'conversationId': 'chat-1',
      },
    });
    expect(payload.communication!.sender.id, 'sender-1');
    expect(payload.communication!.sender.name, 'Anna');
    expect(
      payload.communication!.sender.avatarUrl,
      'https://example.com/avatar.jpg',
    );
    expect(payload.communication!.conversationId, 'chat-1');
    expect(payload.deliveryId, 'delivery');
    expect(NotificationPayload.fromJson(legacy).communication, isNull);
  });

  test('APNs environment is optional native startup configuration', () {
    expect(
      const SdkConfig(
        projectId: 'p',
      ).toJson().containsKey('iosApnsEnvironment'),
      isFalse,
    );
    expect(
      const SdkConfig(
        projectId: 'p',
        iosApnsEnvironment: 'production',
      ).toJson()['iosApnsEnvironment'],
      'production',
    );
  });

  test('buttons decode with native defaults and look up by id', () {
    final payload = NotificationPayload.fromJson({
      ...legacy,
      'actions': [
        {
          'id': 'track',
          'title': 'Track order',
          'deepLink': 'example://orders/1/tracking',
        },
        {'id': 'mark_received', 'title': 'Received', 'opensApp': false},
        {
          'id': 'cancel',
          'title': 'Cancel',
          'opensApp': false,
          'destructive': true,
          'requiresUnlock': true,
        },
      ],
    });
    expect(payload.actions.map((action) => action.id), [
      'track',
      'mark_received',
      'cancel',
    ]);
    final track = payload.action('track')!;
    expect(track.opensApp, isTrue);
    expect(track.destructive, isFalse);
    expect(track.requiresUnlock, isFalse);
    expect(track.deepLink, 'example://orders/1/tracking');
    expect(payload.action('mark_received')!.opensApp, isFalse);
    expect(payload.action('cancel')!.requiresUnlock, isTrue);
    expect(payload.action('missing'), isNull);
    expect(NotificationPayload.fromJson(legacy).actions, isEmpty);
    expect(() => payload.actions.add(track), throwsUnsupportedError);
    expect(
      NotificationAction.fromJson(track.toJson()).toJson(),
      track.toJson(),
    );
  });

  test('button opens carry the action id and its deep link', () {
    final notification = {
      ...legacy,
      'deepLink': 'example://orders/1',
      'actions': [
        {'id': 'track', 'title': 'Track', 'deepLink': 'example://track'},
        {'id': 'reply', 'title': 'Reply'},
      ],
    };
    final body = NotificationOpen.fromJson({
      'interactionId': 'open:delivery',
      'notification': notification,
      'openedAt': 1,
    });
    expect(body.actionId, isNull);
    expect(body.action, isNull);
    expect(body.deepLink, 'example://orders/1');
    final track = NotificationOpen.fromJson({
      'interactionId': 'action:delivery:track',
      'notification': notification,
      'openedAt': 1,
      'actionId': 'track',
    });
    expect(track.action!.title, 'Track');
    expect(track.deepLink, 'example://track');
    final reply = NotificationOpen.fromJson({
      'interactionId': 'action:delivery:reply',
      'notification': notification,
      'openedAt': 1,
      'actionId': 'reply',
    });
    expect(reply.deepLink, 'example://orders/1');
  });

  test('action events round-trip the native JSON', () {
    final json = <String, Object?>{
      'actionId': 'mark_received',
      'deliveryId': 'delivery',
      'notification': {
        ...legacy,
        'actions': [
          {'id': 'mark_received', 'title': 'Received', 'opensApp': false},
        ],
      },
      'occurredAt': 1900000000123,
    };
    final event = NotificationActionEvent.fromJson(json);
    expect(event.actionId, 'mark_received');
    expect(event.deliveryId, 'delivery');
    expect(event.occurredAt, 1900000000123);
    expect(event.action!.opensApp, isFalse);
    expect(event.notification.data['nested'], [1, true, null]);
    expect(jsonDecode(jsonEncode(event.toJson())), json);
  });
}
