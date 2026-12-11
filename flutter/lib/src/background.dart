import 'dart:convert';
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'models.dart';

/// Runs app code for a tap on a notification button whose `opensApp` is
/// false. It runs in a background isolate: see `NotificationDev.onBackgroundAction`.
typedef BackgroundActionHandler =
    Future<void> Function(NotificationActionEvent action);

/// The channel between the native SDK and the background isolate.
const backgroundChannel = MethodChannel('dev.notification/sdk/background');

/// Entry point of the background engine the native plugin starts for
/// background button taps. Its callback handle is stored with the app's.
@pragma('vm:entry-point')
void notificationDevBackgroundDispatcher() {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  backgroundChannel.setMethodCallHandler(handleBackgroundCall);
  // Native queues taps until this arrives, then sends one `action` per tap.
  backgroundChannel.invokeMethod<void>('ready');
}

/// Handles one native call in the background isolate: `action` carries
/// `{handle, event}`, where `handle` is the app handler's raw callback handle
/// and `event` the JSON-encoded [NotificationActionEvent].
@visibleForTesting
Future<void> handleBackgroundCall(
  MethodCall call, {
  Function? Function(CallbackHandle handle) lookup =
      PluginUtilities.getCallbackFromHandle,
}) async {
  if (call.method != 'action') throw MissingPluginException();
  final arguments = call.arguments as Map;
  final callback = lookup(
    CallbackHandle.fromRawHandle(arguments['handle'] as int),
  );
  if (callback is! BackgroundActionHandler) {
    throw PlatformException(
      code: 'BACKGROUND_ACTION_UNHANDLED',
      message:
          'The background action handler was not found; open the app once '
          'so it calls NotificationDev.onBackgroundAction again',
    );
  }
  final event = NotificationActionEvent.fromJson(
    jsonDecode(arguments['event'] as String) as JsonMap,
  );
  try {
    await callback(event);
  } catch (error, stack) {
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: error,
        stack: stack,
        library: 'notification_dev',
        context: ErrorDescription(
          'while handling notification button "${event.actionId}"',
        ),
      ),
    );
    throw PlatformException(
      code: 'BACKGROUND_ACTION_FAILED',
      message: 'Background action handler failed',
    );
  }
}

/// Raw callback handles for the dispatcher and [handler]; throws
/// [SdkException] when [handler] is not a top-level or static function.
({int dispatcher, int callback}) backgroundHandles(
  BackgroundActionHandler handler,
) {
  final callback = PluginUtilities.getCallbackHandle(handler);
  final dispatcher = PluginUtilities.getCallbackHandle(
    notificationDevBackgroundDispatcher,
  );
  if (callback == null || dispatcher == null) {
    throw const SdkException(
      'INVALID_ARGUMENT',
      'The background action handler must be a top-level or static function '
          "annotated with @pragma('vm:entry-point')",
    );
  }

  return (
    dispatcher: dispatcher.toRawHandle(),
    callback: callback.toRawHandle(),
  );
}
