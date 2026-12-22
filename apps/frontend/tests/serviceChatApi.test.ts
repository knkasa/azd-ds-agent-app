import { describe, expect, it, vi } from 'vitest';
import { chatServices, MAX_QUESTION_LENGTH, REQUEST_TIMEOUT_MS } from '../src/api';
import { jsonResponse, pendingFetch } from './fixtures';
import { conversationA, searchContext, serviceAgent, serviceRow, serviceTable } from './serviceChatFixtures';

// Test parsed values directly as well as real JSON so NaN/Infinity are not
// silently serialized to null before the strict numeric validators see them.
function parsedResponse(data: unknown): Response {
  const response = jsonResponse();
  vi.spyOn(response, 'json').mockResolvedValue(data);
  return response;
}

describe('chatServices', () => {
  it('sends explicit actions without client-provided condition snapshots or history', async () => {
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse(serviceAgent));
    vi.stubGlobal('fetch', fetchMock);
    await chatServices('価格上限を外す', { conversationId: conversationA, action: { type: 'remove_filter', field: 'max_price' } });
    expect(JSON.parse(fetchMock.mock.calls[0][1].body)).toEqual({
      message: '価格上限を外す', conversation_id: conversationA, action: { type: 'remove_filter', field: 'max_price' },
    });
    await expect(chatServices('価格上限を外す', { action: { type: 'remove_filter', field: 'max_price' } })).rejects.toMatchObject({ kind: 'validation' });
    expect(fetchMock).toHaveBeenCalledOnce();
  });

  it.each([
    undefined, {}, { ...searchContext, regions: '東京都' }, { ...searchContext, tags: [1] },
    { ...searchContext, sort_by: 'popular' }, { ...searchContext, max_points: -1 },
    { ...searchContext, min_price: 4000 }, { ...searchContext, limit: 21 },
    { ...searchContext, keyword: '' }, null,
  ])('rejects invalid search context without accepting partial result updates', async (search_context) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(parsedResponse({ ...serviceAgent, search_context })));
    await expect(chatServices('探して')).rejects.toMatchObject({ kind: 'invalid-response' });
  });

  it('POSTs only the trimmed message using the shared secure no-cache transport', async () => {
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse(serviceAgent));
    vi.stubGlobal('fetch', fetchMock);
    await expect(chatServices('  東京で家族向けのレジャーを探して  ')).resolves.toEqual(serviceAgent);
    expect(fetchMock).toHaveBeenCalledOnce();
    expect(fetchMock).toHaveBeenCalledWith('/api/service-search/chat', expect.objectContaining({
      method: 'POST', headers: { 'Content-Type': 'application/json', Accept: 'application/json' },
      body: JSON.stringify({ message: '東京で家族向けのレジャーを探して' }),
      signal: expect.any(AbortSignal), credentials: 'same-origin', cache: 'no-store', redirect: 'error',
    }));
  });

  it('sends an optional UUID conversation_id with a configured API prefix and no client history or tool configuration', async () => {
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse({ ...serviceAgent, table_update: null }));
    vi.stubGlobal('fetch', fetchMock);
    await chatServices('  もっと安いものを  ', { conversationId: conversationA, baseUrl: 'http://127.0.0.1:8000/prefix/' });
    expect(fetchMock.mock.calls[0][0]).toBe('http://127.0.0.1:8000/prefix/api/service-search/chat');
    expect(JSON.parse(fetchMock.mock.calls[0][1].body)).toEqual({ message: 'もっと安いものを', conversation_id: conversationA });
  });

  it.each(['', '  \n', 'x'.repeat(MAX_QUESTION_LENGTH + 1)])('rejects invalid input without fetching', async (message) => {
    const fetchMock = vi.fn();
    vi.stubGlobal('fetch', fetchMock);
    await expect(chatServices(message)).rejects.toMatchObject({ kind: 'validation' });
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it('accepts a message of exactly 4,000 characters', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse(serviceAgent)));
    await expect(chatServices('あ'.repeat(MAX_QUESTION_LENGTH))).resolves.toEqual(serviceAgent);
  });

  it.each(['', 'request-123', `${conversationA}\n`, 'x'.repeat(36)])('rejects an invalid outgoing conversation ID before fetching: %j', async (conversationId) => {
    const fetchMock = vi.fn();
    vi.stubGlobal('fetch', fetchMock);
    await expect(chatServices('質問', { conversationId })).rejects.toMatchObject({ kind: 'validation' });
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it.each(['http://api.example.com', '//evil.example', 'https://user:pass@example.com', 'https://example.com/?secret=x', 'javascript:alert(1)'])(
    'uses the existing unsafe-base validation: %s', async (baseUrl) => {
      const fetchMock = vi.fn();
      vi.stubGlobal('fetch', fetchMock);
      await expect(chatServices('質問', { baseUrl })).rejects.toMatchObject({ kind: 'validation' });
      expect(fetchMock).not.toHaveBeenCalled();
    },
  );

  it('retains the exact CSV JSON array strings and copies only the eleven original row columns', async () => {
    const row = {
      ...serviceRow, categories: ' [ "レジャー", "レジャー", " A " ] ',
      regions: '["\\u6771\\u4eac\\u90fd"]', tags: '["a,b","引用\\\"符","<b>文字列</b>"]',
    };
    const expected = { ...serviceAgent, table_update: { rows: [row], total_count: 1, truncated: false } };
    const wire = { ...expected, extra: 'ignored', table_update: {
      ...expected.table_update, extra: 'ignored', rows: [{ ...row, extra: 'ignored' }],
    } };
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse(wire)));
    const result = await chatServices('探して');
    expect(result).toEqual(expected);
    expect(result.table_update?.rows[0].categories).toBe(row.categories);
    expect(result.table_update?.rows[0].regions).toBe(row.regions);
    expect(result.table_update?.rows[0].tags).toBe(row.tags);
    expect(JSON.stringify(result)).not.toContain('ignored');
  });

  it.each([null, { rows: [], total_count: 0, truncated: false }, {
    rows: Array.from({ length: 20 }, () => serviceRow), total_count: 23, truncated: true,
  }, { rows: Array.from({ length: 20 }, () => serviceRow), total_count: 20, truncated: false }])(
    'accepts null, real empty results, exactly twenty rows and consistent truncation', async (table_update) => {
      const response = { ...serviceAgent, table_update };
      vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse(response)));
      await expect(chatServices('探して')).resolves.toEqual(response);
    },
  );

  it.each([
    null, {}, [], { ...serviceAgent, reply: null }, { ...serviceAgent, reply: 1 },
    ...['conversation_id', 'request_id'].flatMap((field) => [undefined, null, '', 'not-a-uuid', `${conversationA}\n`, 1].map((value) => ({
      ...serviceAgent, [field]: value,
    }))),
    { ...serviceAgent, table_update: undefined }, { ...serviceAgent, table_update: [] },
  ])('rejects malformed agent envelopes and non-UUID IDs', async (data) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(parsedResponse(data)));
    await expect(chatServices('探して')).rejects.toMatchObject({ kind: 'invalid-response' });
  });

  it.each([
    {}, { ...serviceTable, rows: null }, { ...serviceTable, rows: [null] },
    { rows: Array.from({ length: 21 }, () => serviceRow), total_count: 21, truncated: false },
    ...[-1, 1, 1.5, '2', null, NaN, Infinity, Number.MAX_SAFE_INTEGER + 1].map((total_count) => ({ ...serviceTable, total_count })),
    { ...serviceTable, truncated: true }, { ...serviceTable, truncated: 'false' }, { ...serviceTable, truncated: undefined },
    { ...serviceTable, total_count: 3, truncated: false }, { rows: [], total_count: 0, truncated: true },
  ])('rejects oversized or inconsistent tables, counts and truncated flags', async (table_update) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(parsedResponse({ ...serviceAgent, table_update })));
    await expect(chatServices('探して')).rejects.toMatchObject({ kind: 'invalid-response' });
  });

  it.each(Object.keys(serviceRow))('requires the original row column %s', async (column) => {
    const row: Record<string, unknown> = { ...serviceRow };
    delete row[column];
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({
      ...serviceAgent, table_update: { rows: [row], total_count: 1, truncated: false },
    })));
    await expect(chatServices('探して')).rejects.toMatchObject({ kind: 'invalid-response' });
  });

  it.each(['categories', 'regions', 'tags'].flatMap((field) => [
    undefined, null, [], ['有効そうな値'], 1, '', 'not JSON', 'null', '"文字列"', '{}', '[1]', '["文字列",null]', '[true]', '[[]]',
  ].map((value) => ({ field, value }))))('rejects malformed JSON array string $field=$value', async ({ field, value }) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(parsedResponse({
      ...serviceAgent, table_update: { rows: [{ ...serviceRow, [field]: value }], total_count: 1, truncated: false },
    })));
    await expect(chatServices('探して')).rejects.toMatchObject({ kind: 'invalid-response' });
  });

  it.each([
    ...['serviceId', 'serviceName', 'summary', 'detailUrl'].flatMap((field) => [null, 1, {}, []].map((value) => ({ field, value }))),
    ...['benefitPrice', 'requiredPoints', 'usageCount'].flatMap((field) => [-1, 0.1, '0', true, NaN, Infinity, Number.MAX_SAFE_INTEGER + 1]
      .map((value) => ({ field, value }))),
    { field: 'usageCount', value: null },
    ...[-0.1, 5.1, '4.2', true, NaN, Infinity, -Infinity].map((value) => ({ field: 'reviewRating', value })),
  ])('strictly validates original row field $field=$value', async ({ field, value }) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(parsedResponse({
      ...serviceAgent, table_update: { rows: [{ ...serviceRow, [field]: value }], total_count: 1, truncated: false },
    })));
    await expect(chatServices('探して')).rejects.toMatchObject({ kind: 'invalid-response' });
  });

  it.each([0, 5, null])('accepts nullable prices/points, safe integer boundaries and rating %j without coercion', async (reviewRating) => {
    const row = { ...serviceRow, benefitPrice: null, requiredPoints: Number.MAX_SAFE_INTEGER, usageCount: Number.MAX_SAFE_INTEGER, reviewRating };
    const response = { ...serviceAgent, table_update: { rows: [row], total_count: 1, truncated: false } };
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse(response)));
    await expect(chatServices('探して')).resolves.toEqual(response);
  });

  it('rejects HTML rather than interpreting it as an empty search', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response('<html>proxy page</html>')));
    await expect(chatServices('探して')).rejects.toMatchObject({ kind: 'invalid-response' });
  });

  it.each([
    ['configuration_unavailable', 503, 'サービスの設定を確認できません。管理者にお問い合わせください。'],
    ['upstream_failure', 502, '回答を取得できませんでした。もう一度お試しください。'],
    ['upstream_timeout', 504, '回答の取得がタイムアウトしました。時間をおいてもう一度お試しください。'],
    ['server_busy', 429, '現在サービスが混み合っています。時間をおいてもう一度お試しください。'],
    ['conversation_expired', 404, '会話の有効期限が切れたか、利用できなくなりました。「新しい会話」から希望をもう一度送信してください。'],
    ['conversation_limit', 409, '会話の上限に達しました。「新しい会話」から希望をもう一度送信してください。'],
    ['invalid_tool_result', 502, '検索結果を確認できませんでした。もう一度お試しください。繰り返す場合は管理者にお問い合わせください。'],
    ['invalid_action', 422, '条件の変更を適用できませんでした。現在の条件を確認して、もう一度操作してください。'],
    ['search_context_required', 409, '条件を変更する前にサービスを検索してください。'],
    ['service_data_unavailable', 503, 'サービス情報を読み込めませんでした。時間をおいてもう一度お試しください。解消しない場合は管理者にお問い合わせください。'],
  ] as const)('maps %s errors to Japanese without displaying backend details or automatically retrying', async (code, status, message) => {
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse({ error: { code, message: 'PRIVATE_ERROR' }, request_id: serviceAgent.request_id }, status));
    vi.stubGlobal('fetch', fetchMock);
    await expect(chatServices('探して')).rejects.toMatchObject({ kind: 'http', message, requestId: serviceAgent.request_id });
    expect(fetchMock).toHaveBeenCalledOnce();
  });

  it('maps network failures without leaking the underlying exception', async () => {
    vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new TypeError('PRIVATE_ERROR')));
    await expect(chatServices('探して')).rejects.toMatchObject({
      kind: 'network', message: 'サービスに接続できません。接続を確認してもう一度お試しください。',
    });
  });

  it('waits beyond the 120-second agent deadline and aborts at the shared 150-second timeout', async () => {
    vi.useFakeTimers();
    const fetchMock = vi.fn().mockImplementation(pendingFetch);
    vi.stubGlobal('fetch', fetchMock);
    const request = expect(chatServices('探して')).rejects.toMatchObject({ kind: 'timeout', message: expect.stringContaining('150秒') });
    await vi.advanceTimersByTimeAsync(120_000);
    expect(fetchMock.mock.calls[0][1].signal.aborted).toBe(false);
    await vi.advanceTimersByTimeAsync(REQUEST_TIMEOUT_MS - 120_000);
    await request;
    expect(fetchMock.mock.calls[0][1].signal.aborted).toBe(true);
    expect(vi.getTimerCount()).toBe(0);
  });

  it('supports an explicit timeout override from the existing request conventions', async () => {
    vi.useFakeTimers();
    vi.stubGlobal('fetch', vi.fn().mockImplementation(pendingFetch));
    const request = expect(chatServices('探して', { timeoutMs: 2000 })).rejects.toMatchObject({ kind: 'timeout' });
    await vi.advanceTimersByTimeAsync(2000);
    await request;
    expect(vi.getTimerCount()).toBe(0);
  });

  it('forwards cancellation and cleans up the caller listener and timeout', async () => {
    vi.useFakeTimers();
    vi.stubGlobal('fetch', vi.fn().mockImplementation(pendingFetch));
    const controller = new AbortController();
    const removeListener = vi.spyOn(controller.signal, 'removeEventListener');
    const request = chatServices('探して', { signal: controller.signal });
    controller.abort();
    await expect(request).rejects.toMatchObject({ kind: 'aborted' });
    expect(removeListener).toHaveBeenCalledWith('abort', expect.any(Function));
    expect(vi.getTimerCount()).toBe(0);
  });

  it('does not fetch with an already aborted signal', async () => {
    const fetchMock = vi.fn();
    vi.stubGlobal('fetch', fetchMock);
    const controller = new AbortController();
    controller.abort();
    await expect(chatServices('探して', { signal: controller.signal })).rejects.toMatchObject({ kind: 'aborted' });
    expect(fetchMock).not.toHaveBeenCalled();
  });
});