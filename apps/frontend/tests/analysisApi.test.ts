import { afterEach, expect, it, vi } from 'vitest';
import { getAnalysis, isAnalysisJob, startAnalysis, type AnalysisJob } from '../src/analysisApi';

const id = '11111111-1111-4111-8111-111111111111';
const session = '22222222-2222-4222-8222-222222222222';
const job: AnalysisJob = {
  id, question: 'Analyze sales', status: 'completed', phase: 'done', attempt: 2,
  max_attempts: 10, timeout_seconds: 600, created_at: 1, elapsed_seconds: 2,
  data_version: 'sample', reply: 'Computed results', code: 'emit_result(...)', error: null,
  result: { metrics: { revenue: 281271950 }, tables: [], charts: [], notes: [] },
};
afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllEnvs();
});

it('starts a short asynchronous request with a private same-origin session', async () => {
  const fetch = vi.fn().mockResolvedValue(new Response(JSON.stringify(job), { status: 202 }));
  vi.stubGlobal('fetch', fetch);
  expect(await startAnalysis(' Analyze sales ', session)).toEqual(job);
  expect(fetch).toHaveBeenCalledWith('/api/analysis/jobs', expect.objectContaining({
    method: 'POST', credentials: 'same-origin', redirect: 'error', referrerPolicy: 'same-origin',
    headers: expect.objectContaining({ 'X-Analysis-Session': session }),
    body: JSON.stringify({ question: 'Analyze sales' }),
  }));
});

it('waits a full 60 seconds before timing out an analysis request', async () => {
  vi.useFakeTimers();
  const fetch = vi.fn((_input: RequestInfo | URL, options?: RequestInit) =>
    new Promise<Response>((_resolve, reject) => {
      options?.signal?.addEventListener('abort', () => {
        reject(new DOMException('Aborted', 'AbortError'));
      }, { once: true });
    }));
  vi.stubGlobal('fetch', fetch);
  const result = expect(startAnalysis('Analyze sales', session)).rejects.toMatchObject({
    kind: 'timeout',
  });
  await vi.advanceTimersByTimeAsync(59_999);
  expect(fetch.mock.calls[0]?.[1]?.signal?.aborted).toBe(false);
  await vi.advanceTimersByTimeAsync(1);
  await result;
  expect(fetch).toHaveBeenCalledTimes(1);
});

it('rejects empty result-shaped successes and invalid table dimensions', async () => {
  expect(isAnalysisJob({ ...job, result: { metrics: {}, tables: [], charts: [], notes: [] } })).toBe(false);
  expect(isAnalysisJob({ ...job, result: { ...job.result, tables: [
    { title: 'bad', columns: ['Revenue'], rows: [[1, 2]], total_rows: 1 },
  ] } })).toBe(false);
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(JSON.stringify({ ...job, status: 'unknown' }))));
  await expect(getAnalysis(id, session)).rejects.toMatchObject({ kind: 'invalid-response' });
});

it('does not disclose the analysis capability to a configured foreign origin', async () => {
  const fetch = vi.fn();
  vi.stubGlobal('fetch', fetch);
  vi.stubEnv('VITE_API_BASE_URL', 'https://example.org');
  await expect(startAnalysis('Analyze', session)).rejects.toMatchObject({ kind: 'validation' });
  expect(fetch).not.toHaveBeenCalled();
});

it('surfaces backend errors with their request identifier', async () => {
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(JSON.stringify({
    error: { code: 'analysis_busy', message: 'The analysis queue is full.' }, request_id: id,
  }), { status: 429 })));
  await expect(startAnalysis('Analyze', session)).rejects.toMatchObject({
    message: 'The analysis queue is full.', requestId: id, kind: 'http',
  });
});
