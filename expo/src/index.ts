import { requireOptionalNativeModule } from 'expo';
import { AppRegistry, Platform } from 'react-native';
import { BackgroundActions } from './backgroundActions';
import { NativeBridge, NotificationDevClient, SdkException } from './client';
import type { BackgroundActionHandler } from './types';

export * from './types';
export { SdkException } from './client';
export { BACKGROUND_ACTION_TASK } from './backgroundActions';

let client: NotificationDevClient | undefined;
let backgroundActions: BackgroundActions | undefined;
export const NotificationDev = {
  async initialize(): Promise<NotificationDevClient> {
    if (!client) {
      const native = requireOptionalNativeModule<NativeBridge>('NotificationDev');
      if (!native) throw new SdkException('UNSUPPORTED_PLATFORM', 'notification.dev requires an Android or iOS development/production build with its config plugin');
      client = new NotificationDevClient(native);
    }
    return client.initialize();
  },

  /**
   * Runs `handler` when the user taps a notification button with `opensApp: false`. The app is not
   * brought to the foreground, and the tap is already recorded when the handler runs.
   *
   * Call it synchronously at the top level of your entry file (`index.js`), before
   * `registerRootComponent`, so it is registered in every JavaScript context, including the one
   * Android starts only for the tap. It does not need `initialize()`. Pass null to remove it.
   *
   * Time limits from the tap, including JavaScript startup: about 9 seconds on Android and
   * 25 seconds on iOS. Errors and timeouts are reported in `diagnostics` as
   * `BACKGROUND_ACTION_FAILED` / `BACKGROUND_ACTION_TIMEOUT`. Does nothing on unsupported platforms.
   */
  onBackgroundAction(handler: BackgroundActionHandler | null): void {
    if (!backgroundActions) {
      backgroundActions = new BackgroundActions(requireOptionalNativeModule<NativeBridge>('NotificationDev'), Platform.OS, AppRegistry);
    }
    backgroundActions.setHandler(handler);
  },
};
