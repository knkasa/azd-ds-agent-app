import { describe, expect, it, vi } from 'vitest';
import { askQuestion, chatEndpoint, getCategories, getServiceSearchDemo, searchServices, MAX_QUESTION_LENGTH, REQUEST_TIMEOUT_MS } from '../src/api';
import { answer, jsonResponse, pendingFetch, serviceDemo, serviceSearch } from './fixtures';

describe('searchServices', () => {
  it('posts only the trimmed query using the shared transport and configured base', async () => {
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse(serviceSearch));
    vi.stubGlobal('fetch', fetchMock);
    expect(await searchServices('  東京都で屋内施設を探したい  ', { baseUrl: 'http://127.0.0.1:8000/prefix/' })).toEqual(serviceSearch);
    const [url, options] = fetchMock.mock.calls[0];
    expect(url).toBe('http://127.0.0.1:8000/prefix/api/service-search');
    expect(options).toMatchObject({ method: 'POST', credentials: 'same-origin', cache: 'no-store', redirect: 'error' });
    expect(JSON.parse(options.body)).toEqual({ query: '東京都で屋内施設を探したい' });
  });

  it.each(['', '   ', 'x'.repeat(4001)])('rejects invalid input without calling any API', async (query) => {
    const fetchMock = vi.fn();
    vi.stubGlobal('fetch', fetchMock);
    await expect(searchServices(query)).rejects.toMatchObject({ kind: 'validation' });
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it.each([
    { ...serviceSearch, search_mode: 'semantic' },
    { ...serviceSearch, keywords: null },
    { ...serviceSearch, keywords: [1] }, { ...serviceSearch, keywords: [''] },
    { ...serviceSearch, total: 0 },
    { ...serviceSearch, min_price: -1 }, { ...serviceSearch, max_price: '3000' },
    { ...serviceSearch, min_price: 3001, max_price: 3000 }, { ...serviceSearch, sort_order: 'unknown' },
  ])('rejects malformed or misleading search metadata', async (data) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse(data)));
    await expect(searchServices('屋内')).rejects.toMatchObject({ kind: 'invalid-response' });
  });

  it('sends explicit empty context without inventing keywords when all filters are removed', async () => {
    const context = { keywords: [], min_price: null, max_price: null, sort_order: 'price_desc' } as const;
    const result = { ...serviceSearch, ...context, keywords: [] };
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse(result));
    vi.stubGlobal('fetch', fetchMock);
    expect(await searchServices('', { context: result })).toEqual(result);
    expect(JSON.parse(fetchMock.mock.calls[0][1].body)).toEqual({ query: '', ...context });
  });
});

describe('getServiceSearchDemo', () => {
  it('uses the existing base URL and GET transport without input or history', async () => {
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse(serviceDemo));
    vi.stubGlobal('fetch', fetchMock);
    expect(await getServiceSearchDemo({ baseUrl: 'http://127.0.0.1:8000/prefix/' })).toEqual(serviceDemo);
    expect(fetchMock).toHaveBeenCalledWith('http://127.0.0.1:8000/prefix/api/service-search/demo', expect.objectContaining({
      method: 'GET', cache: 'no-store', credentials: 'same-origin', redirect: 'error',
    }));
    expect(fetchMock.mock.calls[0][1]).not.toHaveProperty('body');
  });

  it('keeps every candidate but copies only fields from the API contract', async () => {
    const items = Array.from({ length: 15 }, (_, index) => ({
      ...serviceDemo.items[0],
      id: `test-${index}`, name: `Service ${index}`, description: 'Full description', price: 99, url: 'https://example.com',
    }));
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({ ...serviceDemo, items, total: items.length })));
    const result = await getServiceSearchDemo();
    expect(result.items).toEqual(items.map(({ price: _price, url: _url, ...item }) => item));
    expect(result.total).toBe(15);
  });

  it('accepts a genuine empty response', async () => {
    const empty = { ...serviceDemo, items: [], total: 0 };
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse(empty)));
    expect(await getServiceSearchDemo()).toEqual(empty);
  });

  it.each([
    null, {}, { ...serviceDemo, is_demo: false }, { ...serviceDemo, total: 1 },
    { ...serviceDemo, total: '2' }, { ...serviceDemo, request_id: '' },
    { ...serviceDemo, items: null }, { ...serviceDemo, items: [{ id: 'a', name: 'A' }], total: 1 },
    { ...serviceDemo, items: [{ id: 1, name: 'A', description: 'Description' }], total: 1 },
    { ...serviceDemo, items: [{ id: 'a', name: 'A', description: null }], total: 1 },
    ...[
      { categories: 'レジャー' }, { regions: [1] }, { tags: null },
      { benefit_price: -1 }, { benefit_price: '1000' }, { benefit_price: 1.5 },
      { required_points: -1 }, { required_points: '0' }, { detail_url: null },
      { usage_count: -1 }, { usage_count: 1.5 }, { usage_count: null },
      { review_rating: 5.1 }, { review_rating: '4.2' },
    ].map((invalid) => ({ ...serviceDemo, items: [{ ...serviceDemo.items[0], ...invalid }], total: 1 })),
  ])('rejects malformed or inconsistent success responses rather than treating them as zero results', async (data) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse(data)));
    await expect(getServiceSearchDemo()).rejects.toMatchObject({ kind: 'invalid-response' });
  });

  it('times out a pending demo request after 15 seconds', async () => {
    vi.useFakeTimers();
    const fetchMock = vi.fn().mockImplementation(pendingFetch);
    vi.stubGlobal('fetch', fetchMock);
    const result = expect(getServiceSearchDemo()).rejects.toMatchObject({ kind: 'timeout' });
    await vi.advanceTimersByTimeAsync(15_000);
    await result;
    expect(fetchMock.mock.calls[0][1].signal.aborted).toBe(true);
  });
});

describe('chat endpoint', () => {
  it.each([
    ['', '/api/chat'],
    ['   ', '/api/chat'],
    ['https://api.example.com/', 'https://api.example.com/api/chat'],
    ['https://api.example.com/prefix/', 'https://api.example.com/prefix/api/chat'],
    ['http://127.0.0.1:8000', 'http://127.0.0.1:8000/api/chat'],
    ['http://localhost:8000', 'http://localhost:8000/api/chat'],
  ])('uses the configured origin %s', (base, endpoint) => {
    expect(chatEndpoint(base)).toBe(endpoint);
  });

  it.each(['//evil.example', 'http://api.example.com', 'javascript:alert(1)', 'https://user:pass@example.com', 'https://example.com/?key=value', 'https://example.com/#fragment'])('rejects unsafe API base %s', (base) => {
    expect(() => chatEndpoint(base)).toThrow('APIの接続先が正しく設定されていません');
  });
});

describe('askQuestion', () => {
  it.each([0, 0.02, 3.8])('retains the actual finite search score %s', async (score) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({ ...answer,
      sources: [{ ...answer.sources[0], search_score: score }],
    })));
    expect((await askQuestion('Question')).sources[0].search_score).toBe(score);
  });

  it.each([null, '3.8', true, {}, Infinity, NaN])('ignores malformed optional search scores %s', async (score) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({ ...answer,
      sources: [{ ...answer.sources[0], search_score: score }],
    })));
    const result = await askQuestion('Question');
    expect(result.answer).toBe(answer.answer);
    expect(result.sources[0]).not.toHaveProperty('search_score');
  });

  const explicitMatch = { status: 'confirmed', document_ids: ['chunk-a'], reason: 'explicit_reference' };
  const candidateMatch = { status: 'ambiguous', document_ids: ['chunk-a'], reason: 'url_candidates_only' };

  it.each([
    [{ status: 'confirmed', document_id: 'chunk-a', page_number: 3, reason: 'verified_reference' }, explicitMatch],
    [{ status: 'ambiguous', document_id: 'chunk-a', page_number: null, reason: 'page_unavailable' }, explicitMatch],
    [{ status: 'ambiguous', document_id: 'chunk-a', page_number: null, reason: 'explicit_reference_required' }, candidateMatch],
    [{ status: 'unavailable', document_id: null, page_number: null, reason: 'lookup_failed' }, undefined],
  ])('retains verified preview metadata independently from delivery availability', async (preview, match) => {
    const source = { ...answer.sources[0], document_match: match, preview };
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({ ...answer, sources: [source] })));
    const result = await askQuestion('Question');
    expect(result.sources[0].preview).toEqual(preview);
  });

  it.each([
    null, {},
    { status: 'confirmed', document_id: 'chunk-a', page_number: null, reason: 'verified_reference' },
    { status: 'confirmed', document_id: 'chunk-a', page_number: true, reason: 'verified_reference' },
    { status: 'confirmed', document_id: 'chunk-a', page_number: '3', reason: 'verified_reference' },
    { status: 'confirmed', document_id: 'chunk-a', page_number: 0, reason: 'verified_reference' },
    { status: 'confirmed', document_id: 'chunk-a', page_number: 1.5, reason: 'verified_reference' },
    { status: 'confirmed', document_id: 'chunk-a', page_number: 1000000, reason: 'verified_reference' },
    { status: 'confirmed', document_id: 'unknown', page_number: 3, reason: 'verified_reference' },
    { status: 'confirmed', document_id: '../secret', page_number: 3, reason: 'verified_reference' },
    { status: 'confirmed', document_id: 'chunk-a\n', page_number: 3, reason: 'verified_reference' },
    { status: 'confirmed', document_id: 'x'.repeat(1025), page_number: 3, reason: 'verified_reference' },
    { status: 'ambiguous', document_id: 'chunk-a', page_number: 3, reason: 'page_unavailable' },
    { status: 'unavailable', document_id: 'chunk-a', page_number: null, reason: 'lookup_failed' },
    { status: 'unavailable', document_id: null, page_number: 3, reason: 'lookup_failed' },
    { status: 'unavailable', document_id: null, page_number: null, reason: 'SECRET_REASON' },
  ])('drops malformed optional preview without losing a good answer', async (preview) => {
    const source = { ...answer.sources[0], document_match: explicitMatch };
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({
      ...answer, sources: [{ ...source, preview }],
    })));
    const result = await askQuestion('Question');
    expect(result.answer).toBe(answer.answer);
    expect(result.sources).toEqual([source]);
  });

  it.each([undefined, candidateMatch, { ...explicitMatch, reason: 'conflicting_reference' }])(
    'never accepts a confirmed page without explicit matching provenance', async (match) => {
      const preview = { status: 'confirmed', document_id: 'chunk-a', page_number: 3, reason: 'verified_reference' };
      vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({
        ...answer, sources: [{ ...answer.sources[0], document_match: match, preview }],
      })));
      expect((await askQuestion('Question')).sources[0]).not.toHaveProperty('preview');
    },
  );

  it('copies only allowlisted preview fields', async () => {
    const preview = { status: 'confirmed', document_id: 'chunk-a', page_number: 3, reason: 'verified_reference' };
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({
      ...answer, sources: [{ ...answer.sources[0], document_match: explicitMatch,
        preview: { ...preview, url: 'SECRET_URL', token: 'SECRET_TOKEN' } }],
    })));
    const result = await askQuestion('Question');
    expect(result.sources[0].preview).toEqual(preview);
    expect(JSON.stringify(result)).not.toContain('SECRET');
  });

  it.each([
    { status: 'confirmed', document_ids: ['chunk-a'], reason: 'explicit_reference' },
    { status: 'ambiguous', document_ids: ['chunk-a'], reason: 'url_candidates_only' },
    { status: 'ambiguous', document_ids: ['chunk-a', 'chunk-b'], reason: 'conflicting_reference' },
    { status: 'unavailable', document_ids: [], reason: 'no_tool_documents' },
  ])('preserves valid document matching without claiming Search or page verification', async (match) => {
    const data = { ...answer, sources: [{ ...answer.sources[0], document_match: match }] };
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse(data)));
    const result = await askQuestion('Question');
    expect(result.sources[0].document_match).toEqual(match);
    expect(result.sources[0]).not.toHaveProperty('page_number');
  });

  it.each([
    null, {}, { status: 'confirmed', document_ids: [], reason: 'explicit_reference' },
    { status: 'confirmed', document_ids: ['chunk-a'], reason: 'url_candidates_only' },
    { status: 'unavailable', document_ids: ['chunk-a'], reason: 'unmatched_reference' },
    { status: 'ambiguous', document_ids: [], reason: 'url_candidates_only' },
    { status: 'confirmed', document_ids: ['a', 'b'], reason: 'explicit_reference' },
    { status: 'confirmed', document_ids: ['../secret'], reason: 'explicit_reference' },
    { status: 'confirmed', document_ids: ['chunk-a\n'], reason: 'explicit_reference' },
    { status: 'confirmed', document_ids: ['x'.repeat(1025)], reason: 'explicit_reference' },
    { status: 'ambiguous', document_ids: ['a', 'a'], reason: 'url_candidates_only' },
    { status: 'ambiguous', document_ids: Array.from({ length: 101 }, (_, index) => `id-${index}`), reason: 'url_candidates_only' },
    { status: 'unavailable', document_ids: [], reason: 'SECRET_UNRECOGNIZED_REASON' },
  ])('discards malformed optional matching but preserves the answer and legacy source', async (match) => {
    const data = { ...answer, sources: [{ ...answer.sources[0], document_match: match }] };
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse(data)));
    const result = await askQuestion('Question');
    expect(result.answer).toBe(answer.answer);
    expect(result.sources).toEqual([answer.sources[0]]);
  });

  it('does not preserve unexpected values inside document matching', async () => {
    const match = { status: 'confirmed', document_ids: ['chunk-a'], reason: 'explicit_reference' };
    const data = { ...answer, sources: [{ ...answer.sources[0], document_match: { ...match, url: 'SECRET_URL' } }] };
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse(data)));
    const result = await askQuestion('Question');
    expect(result.sources[0].document_match).toEqual(match);
    expect(JSON.stringify(result)).not.toContain('SECRET');
  });

  it.each(['ガバナンス', '人事・労務', 'システム'])('sends the selected category %s without history or tool configuration', async (category) => {
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse());
    vi.stubGlobal('fetch', fetchMock);
    await askQuestion('Question', { category });
    expect(JSON.parse(fetchMock.mock.calls[0][1].body)).toEqual({ question: 'Question', category });
  });

  it.each(['', 'ガバナンス,システム', 'ガバナンス\n', "common' or true", 'x'.repeat(129)])('rejects malformed category before fetching: %s', async (category) => {
    const fetchMock = vi.fn();
    vi.stubGlobal('fetch', fetchMock);
    await expect(askQuestion('Question', { category })).rejects.toMatchObject({ kind: 'validation' });
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it('sends exactly one trimmed question, no conversation or persisted credentials', async () => {
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse());
    vi.stubGlobal('fetch', fetchMock);
    expect(await askQuestion('  Benefits?  ')).toEqual(answer);
    expect(fetchMock).toHaveBeenCalledWith('/api/chat', expect.objectContaining({
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Accept: 'application/json' },
      body: JSON.stringify({ question: 'Benefits?' }),
      credentials: 'same-origin', cache: 'no-store', redirect: 'error', signal: expect.any(AbortSignal),
    }));
  });

  it('supports a configured API base', async () => {
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse());
    vi.stubGlobal('fetch', fetchMock);
    await askQuestion('Benefits?', { baseUrl: 'https://api.example.com/' });
    expect(fetchMock.mock.calls[0][0]).toBe('https://api.example.com/api/chat');
  });

  it.each(['', '  \n', 'x'.repeat(MAX_QUESTION_LENGTH + 1)])('rejects empty or oversized input before fetching', async (question) => {
    const fetchMock = vi.fn();
    vi.stubGlobal('fetch', fetchMock);
    await expect(askQuestion(question)).rejects.toMatchObject({ kind: 'validation' });
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it('allows exactly 4,000 characters', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse()));
    await expect(askQuestion('x'.repeat(MAX_QUESTION_LENGTH))).resolves.toEqual(answer);
  });

  it.each([
    null,
    { ...answer, answer: 42 },
    { ...answer, request_id: '' },
    { ...answer, request_id: 'x'.repeat(129) },
    { ...answer, request_id: 'request-id\ninternal detail' },
    { ...answer, request_id: 'request-id\n' },
    { ...answer, request_id: { token: 'do-not-render' } },
    { ...answer, sources: null },
    { ...answer, sources: [{ title: 'Bad', url: null }] },
    { ...answer, sources: [{ ...answer.sources[0], start_index: -1 }] },
    { ...answer, sources: [{ ...answer.sources[0], start_index: 0.5 }] },
    { ...answer, sources: [{ ...answer.sources[0], start_index: 100, end_index: 1 }] },
  ])('rejects a malformed success response', async (data) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse(data)));
    await expect(askQuestion('Benefits?')).rejects.toMatchObject({ kind: 'invalid-response' });
  });

  it('rejects an HTML response instead of rendering it', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response('<html>not JSON</html>')));
    await expect(askQuestion('Benefits?')).rejects.toMatchObject({ kind: 'invalid-response' });
  });

  it('localizes known error codes and preserves the request ID, not server text', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({
      error: {
        code: 'service_unavailable',
        message: 'The upstream service is unavailable.',
        exception: 'do-not-render-sdk-secret',
      },
      request_id: '55b987ac-5485-43a4-b251-e7264f0563e8',
      detail: 'do-not-render-legacy-detail',
      traceback: 'do-not-render-traceback',
    }, 503)));
    await expect(askQuestion('Benefits?')).rejects.toMatchObject({
      kind: 'http',
      message: '現在サービスを利用できません。時間をおいてもう一度お試しください。',
      requestId: '55b987ac-5485-43a4-b251-e7264f0563e8',
    });
  });

  it.each([
    { code: 'input_pii_detected', status: 400, message: '質問に個人識別番号、金融情報、または認証情報が含まれています。該当する情報を削除して、もう一度お試しください。' },
    { code: 'input_guardrail_unavailable', status: 503, message: '入力の安全性を確認できませんでした。時間をおいてもう一度お試しください。' },
    { code: 'queue_timeout', status: 504, message: '処理の順番待ちがタイムアウトしました。時間をおいてもう一度お試しください。' },
    { code: 'request_timeout', status: 504, message: 'リクエスト全体の処理がタイムアウトしました。時間をおいてもう一度お試しください。' },
    { code: 'upstream_throttled', status: 503, message: '接続先サービスが混み合っています。時間をおいてもう一度お試しください。' },
  ])('localizes $code and preserves requestId without displaying backend text or retrying', async ({ code, status, message }) => {
    const requestId = `failure-${code}`;
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse({
      error: { code, message: 'do-not-render-backend-message', exception: 'do-not-render-sdk-secret' },
      request_id: requestId,
      detail: 'do-not-render-legacy-detail',
    }, status));
    vi.stubGlobal('fetch', fetchMock);
    await expect(askQuestion('Benefits?')).rejects.toMatchObject({ kind: 'http', message, requestId });
    expect(fetchMock).toHaveBeenCalledTimes(1);
  });

  it.each([
    { status: 429, backendMessage: 'Service is busy. Please try again shortly' },
    { status: 503, backendMessage: 'The backend is busy. Try again later.' },
  ])('preserves the server_busy message and requestId for HTTP $status without retrying', async ({ status, backendMessage }) => {
    const requestId = `busy-${status}`;
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse({
      error: { code: 'server_busy', message: backendMessage }, request_id: requestId,
    }, status));
    vi.stubGlobal('fetch', fetchMock);
    await expect(askQuestion('Benefits?')).rejects.toMatchObject({
      kind: 'http',
      message: '現在サービスが混み合っています。時間をおいてもう一度お試しください。',
      requestId,
    });
    expect(fetchMock).toHaveBeenCalledTimes(1);
  });

  it('uses a Japanese fallback for proxy errors without displaying detail', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({ detail: 'Please try again later.', request_id: 'failure-123' }, 429)));
    await expect(askQuestion('Benefits?')).rejects.toMatchObject({ kind: 'http', message: 'サービスとの通信に失敗しました（HTTP 429）。時間をおいてもう一度お試しください。', requestId: 'failure-123' });
  });

  it.each([
    null, [], 'do-not-render', 42,
    { error: null },
    { error: 'do-not-render' },
    { error: [{ message: 'do-not-render' }] },
    { error: { message: null } },
    { error: { message: 42 } },
    { error: { message: { secret: 'do-not-render' } } },
    { error: { message: ['do-not-render'] } },
    { error: { message: ' \t ' } },
    { error: { message: 'do-not-render\u0000internal' } },
    { error: { message: 'do-not-render\nstack trace' } },
    { error: { message: 'do-not-render\u2028stack trace' } },
    { error: { message: 'do-not-render\u202einternal' } },
    { detail: { secret: 'do-not-render' } },
    { detail: [{ msg: 'do-not-render', input: 'do-not-render-user-input' }] },
    { detail: 'do-not-render\u202einternal' },
  ])('uses a generic HTTP error for malformed or unsafe error fields: %j', async (data) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse(data, 422)));
    await expect(askQuestion('Benefits?')).rejects.toMatchObject({
      kind: 'http',
      message: 'サービスとの通信に失敗しました（HTTP 422）。時間をおいてもう一度お試しください。',
      requestId: undefined,
    });
  });

  it('does not display detail when the nested message is malformed', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({
      error: { message: { secret: 'do-not-render' } }, detail: 'The request body is invalid.',
    }, 422)));
    await expect(askQuestion('Benefits?')).rejects.toMatchObject({ kind: 'http', message: 'サービスとの通信に失敗しました（HTTP 422）。時間をおいてもう一度お試しください。' });
  });

  it.each(['message', 'detail'])('never displays arbitrary server %s, even when long', async (field) => {
    const message = `  ${'x'.repeat(600)}  `;
    const data = field === 'message' ? { error: { code: 'unknown', message } } : { detail: message };
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse(data, 502)));
    await expect(askQuestion('Benefits?')).rejects.toMatchObject({ kind: 'http', message: 'サービスとの通信に失敗しました（HTTP 502）。時間をおいてもう一度お試しください。' });
  });

  it.each([
    null, 42, [], { secret: 'do-not-render' }, '', ' ',
    'x'.repeat(129), 'request\ninternal', 'request\u202einternal',
    'request\n', 'request\r', 'request\u2028', 'request\u2029', '_request',
    'https://internal.example/?sig=do-not-render', '<img src=x>',
  ])('omits a malformed or unsafe request ID: %j', async (requestId) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({
      error: { code: 'server_busy', message: 'The backend is busy. Try again later.' }, request_id: requestId,
    }, 503)));
    await expect(askQuestion('Benefits?')).rejects.toMatchObject({
      kind: 'http', message: '現在サービスが混み合っています。時間をおいてもう一度お試しください。', requestId: undefined,
    });
  });

  it.each(['r', `r${'x'.repeat(127)}`, 'request.id_123-456'])('preserves a valid support token: %s', async (requestId) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({
      error: { code: 'upstream_timeout', message: 'The upstream service timed out.' }, request_id: requestId,
    }, 504)));
    await expect(askQuestion('Benefits?')).rejects.toMatchObject({
      kind: 'http', message: '回答の取得がタイムアウトしました。時間をおいてもう一度お試しください。', requestId,
    });
  });

  it('handles a non-JSON gateway error', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response('Bad gateway', { status: 502 })));
    await expect(askQuestion('Benefits?')).rejects.toMatchObject({ kind: 'http', message: expect.stringContaining('HTTP 502') });
  });

  it('handles network errors without leaking internal details', async () => {
    vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new TypeError('internal host detail')));
    await expect(askQuestion('Benefits?')).rejects.toMatchObject({ kind: 'network', message: expect.not.stringContaining('internal host') });
  });

  it('aborts at 150 seconds and clears the timeout', async () => {
    vi.useFakeTimers();
    const fetchMock = vi.fn(pendingFetch);
    vi.stubGlobal('fetch', fetchMock);
    const request = askQuestion('Benefits?');
    const result = expect(request).rejects.toMatchObject({ kind: 'timeout', message: expect.stringContaining('150秒') });
    await vi.advanceTimersByTimeAsync(REQUEST_TIMEOUT_MS - 1);
    expect(fetchMock.mock.calls[0][1]?.signal?.aborted).toBe(false);
    await vi.advanceTimersByTimeAsync(1);
    await result;
    expect(fetchMock.mock.calls[0][1]?.signal?.aborted).toBe(true);
    expect(vi.getTimerCount()).toBe(0);
  });

  it('forwards user cancellation and cleans up listeners', async () => {
    vi.stubGlobal('fetch', vi.fn(pendingFetch));
    const controller = new AbortController();
    const removeListener = vi.spyOn(controller.signal, 'removeEventListener');
    const request = askQuestion('Benefits?', { signal: controller.signal });
    controller.abort();
    await expect(request).rejects.toMatchObject({ kind: 'aborted' });
    expect(removeListener).toHaveBeenCalledWith('abort', expect.any(Function));
  });

  it('never fetches with an already canceled signal', async () => {
    const fetchMock = vi.fn();
    vi.stubGlobal('fetch', fetchMock);
    const controller = new AbortController();
    controller.abort();
    await expect(askQuestion('Benefits?', { signal: controller.signal })).rejects.toMatchObject({ kind: 'aborted' });
    expect(fetchMock).not.toHaveBeenCalled();
  });
});

describe('getCategories', () => {
  it('fetches categories from the same configured API without caching or credentials changes', async () => {
    const categories = [{ id: '人事・労務', name: '人事・労務' }];
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse({ categories }));
    vi.stubGlobal('fetch', fetchMock);
    await expect(getCategories({ baseUrl: 'https://api.example.com/prefix' })).resolves.toEqual(categories);
    expect(fetchMock).toHaveBeenCalledWith('https://api.example.com/prefix/api/categories', expect.objectContaining({
      method: 'GET', credentials: 'same-origin', cache: 'no-store', redirect: 'error',
    }));
  });

  it.each([null, {}, { categories: null }, { categories: [{ id: 'BAD', name: 'Name' }] },
    { categories: [{ id: 'common', name: ' ' }] },
    { categories: [{ id: 'システム', name: 'FAQ' }] },
    { categories: [{ id: 'ガバナンス', name: 'ガバナンス' }, { id: 'ガバナンス', name: 'ガバナンス' }] }])('rejects malformed lists', async (data) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse(data)));
    await expect(getCategories()).rejects.toMatchObject({ kind: 'invalid-response' });
  });

  it('times out category loading and supports cancellation', async () => {
    vi.useFakeTimers();
    vi.stubGlobal('fetch', vi.fn(pendingFetch));
    const request = expect(getCategories()).rejects.toMatchObject({ kind: 'timeout' });
    await vi.advanceTimersByTimeAsync(15_000);
    await request;
    const controller = new AbortController();
    const canceled = getCategories({ signal: controller.signal });
    controller.abort();
    await expect(canceled).rejects.toMatchObject({ kind: 'aborted' });
  });
});