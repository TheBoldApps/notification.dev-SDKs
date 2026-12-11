import { frozen, NativeBridge, SdkException } from './client';
import type { BackgroundActionHandler, NotificationActionEvent } from './types';

/** Headless JS task key owned by the SDK; the Android service starts it for each background button tap. */
export const BACKGROUND_ACTION_TASK = 'NotificationDevBackgroundAction';

/** What native sends for one tap: a correlation id, the event JSON and the epoch-ms time JS may wait for a handler. */
export interface BackgroundActionRequest { id: string; json: string; deadline?: number }

export interface HeadlessTaskRegistry {
  registerHeadlessTask(taskKey: string, provider: () => (data: BackgroundActionRequest) => Promise<void>): void;
}

/**
 * Runs the app's background action handler for native requests and reports completion with
 * `completeBackgroundAction`. Android delivers requests as a Headless JS task (which also runs in a
 * JavaScript context started only for the tap); iOS emits `backgroundAction` events, buffered natively
 * until `backgroundActionHandlerReady`.
 */
export class BackgroundActions {
  private handler?: BackgroundActionHandler;
  private waiters = new Set<() => void>();
  private attached = false;

  constructor(
    private readonly native: NativeBridge | null,
    private readonly platform: string,
    private readonly registry: HeadlessTaskRegistry,
  ) {}

  setHandler(handler: BackgroundActionHandler | null): void {
    if (handler !== null && typeof handler !== 'function') {
      throw new SdkException('INVALID_ARGUMENT', 'Provide a function or null');
    }
    const enabled = handler !== null;
    this.handler = handler ?? undefined;
    // Native persists this so a cold start installs its handler only for apps that registered one.
    void this.native?.invoke('setBackgroundActionHandlerEnabled', JSON.stringify({ enabled })).catch(() => undefined);
    if (handler) {
      const waiters = [...this.waiters];
      this.waiters.clear();
      for (const resume of waiters) resume();
    }
    if (!handler || this.attached || !this.native) return;
    this.attached = true;
    if (this.platform === 'android') {
      this.registry.registerHeadlessTask(BACKGROUND_ACTION_TASK, () => request => this.run(request));
    } else if (this.platform === 'ios') {
      const native = this.native;
      native.addListener('onEvent', event => {
        if ((event.name as string) === 'backgroundAction') void this.run(JSON.parse(event.json));
      });
      // Native emits buffered taps once JavaScript listens; it times out on its own if this never arrives.
      void native.invoke('backgroundActionHandlerReady', '{}').catch(() => undefined);
    }
  }

  /** Never rejects: a rejected Headless JS task would never be reported as finished. */
  async run(request: BackgroundActionRequest): Promise<void> {
    let error: string | undefined;
    try {
      const handler = await this.waitForHandler(request.deadline);
      if (!handler) {
        error = 'No NotificationDev.onBackgroundAction handler is registered';
      } else {
        await handler(frozen(JSON.parse(request.json)) as NotificationActionEvent);
      }
    } catch (failure) {
      error = failure instanceof Error && failure.message ? failure.message : 'onBackgroundAction failed';
    }
    const answer = error === undefined ? { id: request.id } : { id: request.id, error };
    // Native gives up on its own deadline if this answer cannot be delivered.
    await this.native?.invoke('completeBackgroundAction', JSON.stringify(answer)).catch(() => undefined);
  }

  /** The handler, waiting for it until `deadline` (epoch ms) when it was removed or is set late. */
  private waitForHandler(deadline?: number): Promise<BackgroundActionHandler | undefined> {
    if (this.handler || deadline === undefined) return Promise.resolve(this.handler);
    const delay = deadline - Date.now();
    if (delay <= 0) return Promise.resolve(undefined);
    return new Promise(resolve => {
      const resume = () => { clearTimeout(timer); this.waiters.delete(resume); resolve(this.handler); };
      const timer = setTimeout(resume, delay);
      this.waiters.add(resume);
    });
  }
}
