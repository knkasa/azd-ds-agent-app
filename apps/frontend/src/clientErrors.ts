export type ClientEvent = 'ui_crash' | 'uncaught_error' | 'unhandled_rejection' | 'operation_failed';
export type ClientOperation = 'ui' | 'chat' | 'library' | 'preview';
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const isUuid = (value: unknown): value is string => typeof value === 'string' && value.length === 36 && UUID.test(value);

export function createReferenceId(): string {
  try { return crypto.randomUUID(); } catch {
    // This is a support token, not a security credential.
    return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, character => {
      const value = Math.floor(Math.random() * 16);
      return (character === 'x' ? value : (value & 3) | 8).toString(16);
    });
  }
}

/** Page-local bounds; no storage, queue, retries, or diagnostic serialization. */
export function createClientErrorReporter() {
  const recent = new Map<string, { time: number; reference: string }>();
  const seen = new WeakMap<object, string>();
  let sent = 0;
  let inFlight = 0;
  let rateLimited = false;
  return (event: ClientEvent, operation: ClientOperation, requestId?: string, occurrence?: unknown, reference = createReferenceId()): string => {
    try {
      if (!['ui_crash', 'uncaught_error', 'unhandled_rejection', 'operation_failed'].includes(event)
        || !['ui', 'chat', 'library', 'preview'].includes(operation)
        || !isUuid(reference)) return reference;
      const request = isUuid(requestId) ? requestId : undefined;
      const key = `${event}:${operation}:${request ?? ''}`;
      const previous = recent.get(key);
      const object = occurrence !== null && (typeof occurrence === 'object' || typeof occurrence === 'function')
        ? occurrence as object : undefined;
      if (object && seen.has(object)) return seen.get(object)!;
      if (previous && Date.now() - previous.time < 10_000) return previous.reference;
      if (rateLimited || sent >= 20 || inFlight >= 2) return reference;
      recent.set(key, { time: Date.now(), reference });
      if (object) seen.set(object, reference);
      sent += 1;
      inFlight += 1;
      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), 5_000);
      const finish = () => { clearTimeout(timer); inFlight -= 1; };
      try {
        void fetch('/api/client-errors', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ event, operation, reference_id: reference, ...(request ? { request_id: request } : {}) }),
          signal: controller.signal,
          credentials: 'same-origin',
          cache: 'no-store',
          redirect: 'error',
          // Same-origin Referer lets Entra sign-in's CSRF check accept cookie-authenticated POSTs.
          referrerPolicy: 'same-origin',
        }).then(response => {
          try { if (response.status === 429) rateLimited = true; } catch { /* Ignore malformed responses. */ }
          finish();
        }, finish);
      } catch { finish(); }
    } catch { /* Reporting must never disrupt recovery. */ }
    return reference;
  };
}

export const reportClientError = createClientErrorReporter();

function expectedFailure(failure: unknown): boolean {
  try {
    if (!failure || typeof failure !== 'object') return false;
    return ('name' in failure && failure.name === 'AbortError')
      || ('kind' in failure && (failure.kind === 'aborted' || failure.kind === 'validation'));
  } catch { return false; }
}

export function installGlobalErrorReporting(target: Window = window): () => void {
  const onError = (event: ErrorEvent) => {
    if (!expectedFailure(event.error)) reportClientError('uncaught_error', 'ui', undefined, event.error);
  };
  const onRejection = (event: PromiseRejectionEvent) => {
    try {
      if (expectedFailure(event.reason)) return;
      reportClientError('unhandled_rejection', 'ui', undefined, event.reason);
    } catch { /* Ignore inaccessible rejection values. */ }
  };
  target.addEventListener('error', onError);
  target.addEventListener('unhandledrejection', onRejection);
  return () => {
    target.removeEventListener('error', onError);
    target.removeEventListener('unhandledrejection', onRejection);
  };
}
