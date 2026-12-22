import { beforeEach, describe, expect, it, vi } from 'vitest';
import { createClientErrorReporter, installGlobalErrorReporting } from '../src/clientErrors';
import { ChatError, reportOperationFailure } from '../src/api';
import { pendingFetch } from './fixtures';

const requestId = '55b987ac-5485-43a4-b251-e7264f0563e8';
const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;

beforeEach(() => {
  vi.useFakeTimers();
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(null, { status: 204 })));
});

describe('privacy-safe client reports', () => {
  it('only serializes allowlisted enums and UUIDs, never the failure itself', async () => {
    const report = createClientErrorReporter();
    const failure = { message: 'SECRET', stack: 'SECRET', url: 'https://secret', toJSON() { throw new Error('Do not serialize'); } };
    const reference = report('operation_failed', 'chat', requestId, failure);
    expect(reference).toMatch(uuid);
    const [url, options] = vi.mocked(fetch).mock.calls[0];
    expect(url).toBe('/api/client-errors');
    expect(JSON.parse(options!.body as string)).toEqual({
      event: 'operation_failed', operation: 'chat', reference_id: reference, request_id: requestId,
    });
    expect(options).toMatchObject({ method: 'POST', credentials: 'same-origin', redirect: 'error', referrerPolicy: 'no-referrer' });
    await vi.advanceTimersByTimeAsync(10_001);
    report('operation_failed', 'preview', 'https://secret/?token=SECRET', failure.message);
    expect(JSON.parse(vi.mocked(fetch).mock.calls[1][1]!.body as string)).not.toHaveProperty('request_id');
    expect(report('SECRET' as never, 'ui')).toMatch(uuid);
    expect(fetch).toHaveBeenCalledTimes(2);
  });

  it('deduplicates bursts and the same error across global and boundary handlers', async () => {
    const report = createClientErrorReporter();
    const error = new Error('SECRET');
    const reference = report('uncaught_error', 'ui', undefined, error);
    expect(report('ui_crash', 'ui', undefined, error)).toBe(reference);
    for (let index = 0; index < 100; index++) report('uncaught_error', 'ui', undefined, new Error('Different private text'));
    expect(fetch).toHaveBeenCalledOnce();
    await vi.advanceTimersByTimeAsync(10_001);
    report('uncaught_error', 'ui');
    expect(fetch).toHaveBeenCalledTimes(2);
  });

  it.each([`${requestId}\n`, 'request-123', 'https://private', '', 'x'.repeat(1_000)])('omits non-UUID request tokens: %j', request => {
    createClientErrorReporter()('operation_failed', 'library', request);
    expect(JSON.parse(vi.mocked(fetch).mock.calls[0][1]!.body as string)).not.toHaveProperty('request_id');
  });

  it('bounds total attempts per page even across windows and request IDs', async () => {
    const report = createClientErrorReporter();
    for (let index = 0; index < 100; index++) {
      report('operation_failed', 'chat');
      await vi.advanceTimersByTimeAsync(10_001);
    }
    expect(fetch).toHaveBeenCalledTimes(20);
  });

  it('bounds concurrent requests and aborts slow reports without retrying', async () => {
    vi.mocked(fetch).mockImplementation(pendingFetch);
    const report = createClientErrorReporter();
    report('operation_failed', 'chat');
    report('operation_failed', 'library');
    report('operation_failed', 'preview');
    expect(fetch).toHaveBeenCalledTimes(2);
    await vi.advanceTimersByTimeAsync(5_000);
    expect(vi.mocked(fetch).mock.calls[0][1]!.signal!.aborted).toBe(true);
    await vi.advanceTimersByTimeAsync(60_000);
    expect(fetch).toHaveBeenCalledTimes(2);
  });

  it('stops after 429 and never retries or reads response diagnostics', async () => {
    vi.mocked(fetch).mockResolvedValue(new Response('SECRET', { status: 429 }));
    const report = createClientErrorReporter();
    report('operation_failed', 'chat');
    await vi.advanceTimersByTimeAsync(60_000);
    report('operation_failed', 'library');
    expect(fetch).toHaveBeenCalledOnce();
  });

  it.each(['reject', 'throw'] as const)('swallows reporting failures: %s', async mode => {
    vi.mocked(fetch).mockImplementation(() => {
      if (mode === 'throw') throw new Error('Network failed');
      return Promise.reject(new Error('Network failed'));
    });
    const report = createClientErrorReporter();
    expect(() => report('ui_crash', 'ui')).not.toThrow();
    await vi.advanceTimersByTimeAsync(60_000);
    expect(fetch).toHaveBeenCalledOnce();
  });

  it('installs removable global handlers without overriding browser behavior', async () => {
    const target = new EventTarget();
    const remove = installGlobalErrorReporting(target as Window);
    try {
      const error = new Error('SECRET');
      const event = new ErrorEvent('error', { error, message: 'SECRET', filename: 'https://secret' });
      target.dispatchEvent(event);
      expect(event.defaultPrevented).toBe(false);
      const rejection = new Event('unhandledrejection', { cancelable: true });
      Object.defineProperty(rejection, 'reason', { value: new Error('SECRET_REJECTION') });
      target.dispatchEvent(rejection);
      await vi.advanceTimersByTimeAsync(0);
      expect(vi.mocked(fetch).mock.calls.map(call => JSON.parse(call[1]!.body as string).event))
        .toEqual(['uncaught_error', 'unhandled_rejection']);
      expect(JSON.stringify(vi.mocked(fetch).mock.calls)).not.toContain('SECRET');
      expect(rejection.defaultPrevented).toBe(false);
      const abort = new Event('unhandledrejection');
      Object.defineProperty(abort, 'reason', { value: new DOMException('PRIVATE', 'AbortError') });
      target.dispatchEvent(abort);
      target.dispatchEvent(new ErrorEvent('error', { error: new ChatError('Private', 'validation') }));
      expect(fetch).toHaveBeenCalledTimes(2);
      remove();
      target.dispatchEvent(new ErrorEvent('error', { error: new Error('After cleanup') }));
      expect(fetch).toHaveBeenCalledTimes(2);
    } finally { remove(); }
  });

  it('does not report intentional cancellation, validation, or expected HTTP failures', () => {
    for (const failure of [
      new ChatError('Private', 'aborted'), new ChatError('Private', 'validation'),
      new ChatError('Private', 'http', requestId, false),
      new DOMException('Private', 'AbortError'),
    ]) reportOperationFailure('chat', failure);
    reportOperationFailure('preview', { status: 403, message: 'Private' });
    expect(fetch).not.toHaveBeenCalled();
  });

  it('reports only supported operations and carries valid request IDs', () => {
    reportOperationFailure('chat', new ChatError('Private', 'network', requestId));
    const [url, options] = vi.mocked(fetch).mock.calls[0];
    expect(url).toBe('/api/client-errors');
    expect(JSON.parse(options!.body as string)).toMatchObject({
      event: 'operation_failed', operation: 'chat', request_id: requestId,
    });
    expect(() => reportOperationFailure('chat', new ChatError('Private', 'network', 'not-a-uuid'))).not.toThrow();
    expect(JSON.parse(vi.mocked(fetch).mock.calls[1][1]!.body as string)).not.toHaveProperty('request_id');
  });

  it('does not let inaccessible error properties break operation recovery', () => {
    const failure = new Proxy({}, { getPrototypeOf() { throw new Error('Private'); } });
    expect(() => reportOperationFailure('preview', failure)).not.toThrow();
    expect(fetch).not.toHaveBeenCalled();
  });
});
