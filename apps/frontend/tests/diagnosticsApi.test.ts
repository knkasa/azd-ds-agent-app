import { expect, it, vi } from 'vitest';
import { getDiagnostics, getLogs } from '../src/diagnosticsApi';

it.each([401, 429, 503])('does not expose a raw %s server error body', async status => {
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response('PRIVATE_SECRET', { status })));
  await expect(getDiagnostics(24, new AbortController().signal)).rejects.not.toThrow('PRIVATE_SECRET');
});

it('validates operational system logs and sends bounded filters with diagnostics credentials', async () => {
  const data = { until: '2026-11-05T08:00:00Z', offset: 200, has_more: false, entries: [{
    timestamp: '2026-11-05T08:00:00Z', level: 'DEBUG', event: 'request_validated',
    request_id: null, operation: 'chat', stage: '', error_code: '', exception_type: '',
    status_code: 0, duration_ms: 0,
  }] };
  const fetch = vi.fn().mockResolvedValue(new Response(JSON.stringify(data)));
  vi.stubGlobal('fetch', fetch);
  await expect(getLogs(24, 'DEBUG', 200, data.until, new AbortController().signal)).resolves.toEqual(data);
  const url = String(fetch.mock.calls[0][0]);
  expect(url).toContain('view=logs');
  expect(url).toContain('level=DEBUG');
  expect(url).toContain('offset=200');
  expect(fetch.mock.calls[0][1]).toMatchObject({ credentials: 'same-origin', cache: 'no-store' });
});

it.each([{}, { until: '2026-11-05T08:00:00Z', offset: 1, entries: [], has_more: false }])(
  'rejects invalid operational pages', async data => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(JSON.stringify(data))));
    await expect(getLogs(24, '', 0, null, new AbortController().signal)).rejects.toThrow('形式');
  },
);

it('does not expose raw log query failures', async () => {
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response('PRIVATE', { status: 503 })));
  await expect(getLogs(24, '', 0, null, new AbortController().signal)).rejects.not.toThrow('PRIVATE');
});

it('rejects malformed success data instead of showing made-up zero counts', async () => {
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(JSON.stringify({ total_errors: 0 }), { status: 200 })));
  await expect(getDiagnostics(24, new AbortController().signal)).rejects.toThrow('形式');
});

it('uses same-origin credentials without browser-stored tokens and validates empty data', async () => {
  const data = {
    fetched_at: '2026-11-05T08:00:00Z', hours: 24, total_errors: 0, groups: [],
    errors: [], activity: [], summaries: [], pending_count: 0, last_summary_at: null,
    analysis_status: 'waiting',
  };
  const fetch = vi.fn().mockResolvedValue(new Response(JSON.stringify(data), { status: 200 }));
  vi.stubGlobal('fetch', fetch);
  const signal = new AbortController().signal;
  await expect(getDiagnostics(24, signal)).resolves.toEqual(data);
  expect(fetch).toHaveBeenCalledWith('/api/diagnostics?hours=24', expect.objectContaining({
    signal, credentials: 'same-origin', cache: 'no-store',
  }));
});
