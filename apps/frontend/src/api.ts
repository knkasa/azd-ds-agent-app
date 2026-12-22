import { reportClientError, type ClientOperation } from './clientErrors';

export const MAX_QUESTION_LENGTH = 4_000;
export const REQUEST_TIMEOUT_MS = 150_000;

const HTTP_ERROR_MESSAGES = new Map([
  ['configuration_unavailable', 'サービスの設定を確認できません。管理者にお問い合わせください。'],
  ['input_pii_detected', '質問に個人識別番号、金融情報、または認証情報が含まれています。該当する情報を削除して、もう一度お試しください。'],
  ['input_guardrail_unavailable', '入力の安全性を確認できませんでした。時間をおいてもう一度お試しください。'],
  ['upstream_failure', '回答を取得できませんでした。もう一度お試しください。'],
  ['upstream_timeout', '回答の取得がタイムアウトしました。時間をおいてもう一度お試しください。'],
  ['queue_timeout', '処理の順番待ちがタイムアウトしました。時間をおいてもう一度お試しください。'],
  ['request_timeout', 'リクエスト全体の処理がタイムアウトしました。時間をおいてもう一度お試しください。'],
  ['upstream_throttled', '接続先サービスが混み合っています。時間をおいてもう一度お試しください。'],
  ['service_unavailable', '現在サービスを利用できません。時間をおいてもう一度お試しください。'],
  ['server_busy', '現在サービスが混み合っています。時間をおいてもう一度お試しください。'],
  ['conversation_expired', '会話の有効期限が切れたか、利用できなくなりました。「新しい会話」から希望をもう一度送信してください。'],
  ['conversation_limit', '会話の上限に達しました。「新しい会話」から希望をもう一度送信してください。'],
  ['invalid_tool_result', '検索結果を確認できませんでした。もう一度お試しください。繰り返す場合は管理者にお問い合わせください。'],
  ['invalid_action', '条件の変更を適用できませんでした。現在の条件を確認して、もう一度操作してください。'],
  ['search_context_required', '条件を変更する前にサービスを検索してください。'],
  ['service_data_unavailable', 'サービス情報を読み込めませんでした。時間をおいてもう一度お試しください。解消しない場合は管理者にお問い合わせください。'],
  ['unknown_category', '選択したカテゴリは利用できません。カテゴリを選び直してください。'],
  ['invalid_request', '入力内容を確認して、もう一度お試しください。'],
  ['http_error', 'この操作には対応していません。画面を再読み込みしてください。'],
]);

export interface DocumentMatch {
  status: 'confirmed' | 'ambiguous' | 'unavailable';
  document_ids: string[];
  reason: 'explicit_reference' | 'url_candidates_only' | 'no_tool_documents'
    | 'invalid_tool_output' | 'no_document_reference' | 'invalid_reference'
    | 'unmatched_reference' | 'conflicting_reference';
}

export interface Source {
  search_score?: number;
  document_key?: string;
  title: string;
  url: string | null;
  start_index: number | null;
  end_index: number | null;
  document_match?: DocumentMatch;
  preview?: PreviewResolution;
}

export interface PreviewResolution {
  status: 'confirmed' | 'ambiguous' | 'unavailable';
  document_id: string | null;
  page_number: number | null;
  reason: 'verified_reference' | 'explicit_reference_required' | 'page_unavailable'
    | 'matching_unavailable' | 'invalid_configuration' | 'missing_document'
    | 'invalid_document' | 'multiple_documents' | 'document_mismatch' | 'lookup_failed'
    | 'lookup_limit' | 'lookup_timeout' | 'lookup_busy';
}

export interface ChatResponse {
  answer: string;
  sources: Source[];
  request_id: string;
}

export interface Category {
  id: string;
  name: string;
}

export interface ServiceCandidate {
  id: string;
  name: string;
  description: string;
  categories: string[];
  regions: string[];
  benefit_price: number | null;
  required_points: number | null;
  tags: string[];
  detail_url: string;
  usage_count: number;
  review_rating: number | null;
}

export interface ServiceSearchDemoResponse {
  is_demo: true;
  items: ServiceCandidate[];
  total: number;
  request_id: string;
}

export type ServiceSortOrder = 'popular' | 'price_asc' | 'price_desc' | 'rating_desc';

export interface ServiceSearchContext {
  keywords: string[];
  min_price: number | null;
  max_price: number | null;
  sort_order: ServiceSortOrder;
}

export interface ServiceSearchResponse extends ServiceSearchDemoResponse, ServiceSearchContext {
  search_mode: 'keyword';
}

/** Original CSV columns. List columns remain JSON array strings on the wire. */
export interface ServiceRow {
  serviceId: string;
  serviceName: string;
  categories: string;
  regions: string;
  benefitPrice: number | null;
  requiredPoints: number | null;
  tags: string;
  summary: string;
  detailUrl: string;
  usageCount: number;
  reviewRating: number | null;
}

export interface ServiceSearchTableResult {
  rows: ServiceRow[];
  total_count: number;
  truncated: boolean;
}

export const serviceSortLabels = {
  price_asc: '料金 安い順',
  price_desc: '料金 高い順',
  rating_desc: '評価 高い順',
  popularity_desc: '人気順',
};

export type ServiceAgentSort = keyof typeof serviceSortLabels;

export function isServiceAgentSort(value: unknown): value is ServiceAgentSort {
  return typeof value === 'string' && Object.hasOwn(serviceSortLabels, value);
}

export interface ServiceSearchContextSnapshot {
  categories: string[];
  regions: string[];
  tags: string[];
  keyword: string | null;
  min_price: number | null;
  max_price: number | null;
  max_points: number | null;
  sort_by: ServiceAgentSort;
  limit: number;
}

export type ServiceSearchAction =
  | { type: 'remove_filter'; field: 'categories' | 'regions' | 'tags'; value: string }
  | { type: 'remove_filter'; field: 'keyword' | 'min_price' | 'max_price' | 'max_points' }
  | { type: 'set_sort'; sort_by: ServiceAgentSort };

export interface ServiceAgentResponse {
  reply: string;
  conversation_id: string;
  table_update: ServiceSearchTableResult | null;
  search_context: ServiceSearchContextSnapshot | null;
  request_id: string;
}

type ErrorKind = 'validation' | 'http' | 'network' | 'timeout' | 'aborted' | 'invalid-response';

export class ChatError extends Error {
  constructor(
    message: string,
    public readonly kind: ErrorKind,
    public readonly requestId?: string,
    public readonly reportable = true,
  ) {
    super(message);
    this.name = 'ChatError';
  }
}

const isRecord = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === 'object' && !Array.isArray(value);

const isIndex = (value: unknown): value is number | null =>
  value === null || (typeof value === 'number' && Number.isSafeInteger(value) && value >= 0);

function safeRequestId(value: unknown): string | undefined {
  // IDs are opaque support tokens, not arbitrary server strings, URLs, or diagnostics.
  return typeof value === 'string' && value.length <= 128
    && /^[A-Za-z0-9]/.test(value) && !/[^A-Za-z0-9._-]/.test(value)
    ? value
    : undefined;
}

function httpError(value: unknown, status: number): ChatError {
  const fallback = `サービスとの通信に失敗しました（HTTP ${status}）。時間をおいてもう一度お試しください。`;
  const reportable = status >= 500 || status === 408 || status === 429;
  if (!isRecord(value)) return new ChatError(fallback, 'http', undefined, reportable);
  const code = isRecord(value.error) && typeof value.error.code === 'string' ? value.error.code : '';
  const message = HTTP_ERROR_MESSAGES.get(code) ?? fallback;
  return new ChatError(message, 'http', safeRequestId(value.request_id), reportable);
}

export function reportOperationFailure(operation: ClientOperation, failure: unknown): void {
  try {
    if (failure instanceof ChatError && (!failure.reportable || failure.kind === 'aborted' || failure.kind === 'validation')) return;
    if (failure instanceof DOMException && failure.name === 'AbortError') return;
    if (operation === 'preview' && failure !== null && typeof failure === 'object'
      && 'status' in failure && typeof failure.status === 'number'
      && failure.status >= 400 && failure.status < 500 && ![408, 429].includes(failure.status)) return;
    reportClientError('operation_failed', operation, failure instanceof ChatError ? failure.requestId : undefined, failure);
  } catch { /* Reporting must not interfere with the operation's error UI. */ }
}

function isSource(value: unknown): value is Source {
  return isRecord(value)
    && typeof value.title === 'string'
    && (typeof value.url === 'string' || value.url === null)
    && isIndex(value.start_index)
    && isIndex(value.end_index)
    && (value.start_index === null || value.end_index === null || value.start_index <= value.end_index);
}

function parseDocumentMatch(value: unknown): DocumentMatch | undefined {
  if (!isRecord(value)
    || !Array.isArray(value.document_ids)
    || value.document_ids.length > 100
    || !value.document_ids.every((identifier: unknown) => typeof identifier === 'string'
      && identifier.length >= 1 && identifier.length <= 1024
      && !/[^A-Za-z0-9_-]/.test(identifier))
    || new Set(value.document_ids).size !== value.document_ids.length) return undefined;
  const { status, document_ids: documentIds, reason } = value;
  const unavailableReasons = ['no_tool_documents', 'invalid_tool_output', 'no_document_reference',
    'invalid_reference', 'unmatched_reference', 'conflicting_reference'];
  const valid = (status === 'confirmed' && documentIds.length === 1 && reason === 'explicit_reference')
    || (status === 'ambiguous' && documentIds.length > 0
      && (reason === 'url_candidates_only' || reason === 'conflicting_reference'))
    || (status === 'unavailable' && documentIds.length === 0 && typeof reason === 'string'
      && unavailableReasons.includes(reason));
  if (!valid) return undefined;
  return { status, document_ids: [...documentIds], reason } as DocumentMatch;
}

function parsePreview(value: unknown, match: DocumentMatch | undefined): PreviewResolution | undefined {
  if (!isRecord(value)) return undefined;
  const { status, document_id: documentId, page_number: page, reason } = value;
  const validId = typeof documentId === 'string' && documentId.length >= 1
    && documentId.length <= 1024 && !/[^A-Za-z0-9_-]/.test(documentId);
  const hasReference = validId && match?.document_ids.includes(documentId)
    && match.reason !== 'conflicting_reference';
  const unavailableReasons = ['matching_unavailable', 'invalid_configuration', 'missing_document',
    'invalid_document', 'multiple_documents', 'document_mismatch', 'lookup_failed',
    'lookup_limit', 'lookup_timeout', 'lookup_busy'];
  const valid = (status === 'confirmed' && hasReference && match?.status === 'confirmed'
    && reason === 'verified_reference' && typeof page === 'number' && Number.isSafeInteger(page)
    && page >= 1 && page <= 999999)
    || (status === 'ambiguous' && hasReference && page === null
      && ((reason === 'page_unavailable' && match?.status === 'confirmed')
        || (reason === 'explicit_reference_required' && match?.status === 'ambiguous')))
    || (status === 'unavailable' && documentId === null && page === null
      && typeof reason === 'string' && unavailableReasons.includes(reason));
  if (!valid) return undefined;
  return { status, document_id: documentId, page_number: page, reason } as PreviewResolution;
}

function parseResponse(value: unknown): ChatResponse {
  const requestId = isRecord(value) ? safeRequestId(value.request_id) : undefined;
  if (!isRecord(value)
    || typeof value.answer !== 'string'
    || !Array.isArray(value.sources)
    || !value.sources.every(isSource)
    || !requestId) {
    throw new ChatError('回答の形式を確認できませんでした。もう一度お試しください。', 'invalid-response');
  }
  const sources = value.sources.map((source: Source) => {
    const { document_match: rawMatch, preview: rawPreview, document_key: rawKey, search_score: rawScore, ...original } = source;
    const match = parseDocumentMatch(rawMatch);
    const preview = parsePreview(rawPreview, match);
    const key = typeof rawKey === 'string' && /^[a-f0-9]{64}$/.test(rawKey) ? rawKey : undefined;
    const score = typeof rawScore === 'number' && Number.isFinite(rawScore) ? rawScore : undefined;
    return { ...original, ...(score !== undefined ? { search_score: score } : {}), ...(key ? { document_key: key } : {}), ...(match ? { document_match: match } : {}), ...(preview ? { preview } : {}) };
  });
  return { answer: value.answer, sources, request_id: requestId };
}

export function chatEndpoint(baseUrl: string): string {
  return apiEndpoint(baseUrl, 'chat');
}

export function pdfEndpoint(documentId: string, baseUrl = import.meta.env.VITE_API_BASE_URL ?? ''): string {
  if (!documentId || documentId.length > 1024 || /[^A-Za-z0-9_-]/.test(documentId)) {
    throw new ChatError('文書の識別子が正しくありません。', 'validation');
  }
  const endpoint = `${apiEndpoint(baseUrl, 'sources')}/${encodeURIComponent(documentId)}/pdf`;
  if (new URL(endpoint, window.location.href).origin !== window.location.origin) {
    throw new ChatError('PDFプレビューは画面と同じ配信元のAPIでのみ利用できます。', 'validation');
  }
  return endpoint;
}

export function apiEndpoint(baseUrl: string, resource: 'chat' | 'categories' | 'sources' | 'service-search/demo' | 'service-search' | 'service-search/chat' | 'analysis/jobs'): string {
  const base = baseUrl.trim().replace(/\/+$/, '');
  if (!base) return `/api/${resource}`;

  try {
    const url = new URL(base);
    const loopback = ['localhost', '127.0.0.1', '[::1]'].includes(url.hostname);
    if ((url.protocol !== 'https:' && !(url.protocol === 'http:' && loopback))
      || url.username || url.password || url.search || url.hash) {
      throw new Error('Unsafe API URL');
    }
    return `${url.href.replace(/\/+$/, '')}/api/${resource}`;
  } catch {
    throw new ChatError('APIの接続先が正しく設定されていません。管理者にお問い合わせください。', 'validation');
  }
}

interface RequestOptions {
  signal?: AbortSignal;
  baseUrl?: string;
  timeoutMs?: number;
}

const isUuid = (value: unknown): value is string => typeof value === 'string'
  && value.length === 36 && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(value);

function isJsonStringArray(value: unknown): value is string {
  if (typeof value !== 'string') return false;
  try {
    const parsed: unknown = JSON.parse(value);
    return Array.isArray(parsed) && parsed.every((item: unknown) => typeof item === 'string');
  } catch {
    return false;
  }
}

function isServiceRow(value: unknown): value is ServiceRow {
  return isRecord(value)
    && typeof value.serviceId === 'string'
    && typeof value.serviceName === 'string'
    && isJsonStringArray(value.categories)
    && isJsonStringArray(value.regions)
    && isIndex(value.benefitPrice)
    && isIndex(value.requiredPoints)
    && isJsonStringArray(value.tags)
    && typeof value.summary === 'string'
    && typeof value.detailUrl === 'string'
    && typeof value.usageCount === 'number' && Number.isSafeInteger(value.usageCount) && value.usageCount >= 0
    && (value.reviewRating === null || (typeof value.reviewRating === 'number'
      && Number.isFinite(value.reviewRating) && value.reviewRating >= 0 && value.reviewRating <= 5));
}

function isServiceTableResult(value: unknown): value is ServiceSearchTableResult {
  return isRecord(value)
    && Array.isArray(value.rows) && value.rows.length <= 20 && value.rows.every(isServiceRow)
    && typeof value.total_count === 'number' && Number.isSafeInteger(value.total_count)
    && value.total_count >= value.rows.length
    && typeof value.truncated === 'boolean' && value.truncated === (value.total_count > value.rows.length);
}

function isSearchContext(value: unknown): value is ServiceSearchContextSnapshot {
  if (!isRecord(value)) return false;
  const isText = (text: unknown): text is string => typeof text === 'string' && Boolean(text.trim()) && text.length <= MAX_QUESTION_LENGTH;
  return ['categories', 'regions', 'tags'].every((field) => Array.isArray(value[field]) && value[field].every(isText))
    && (value.keyword === null || isText(value.keyword))
    && isIndex(value.min_price) && isIndex(value.max_price) && isIndex(value.max_points)
    && (value.min_price === null || value.max_price === null || value.min_price <= value.max_price)
    && isServiceAgentSort(value.sort_by)
    && typeof value.limit === 'number' && Number.isInteger(value.limit) && value.limit >= 1 && value.limit <= 20;
}

/** Results and controls are accepted together; null updates preserve the last search. */
export async function chatServices(message: string, options: RequestOptions & { conversationId?: string; action?: ServiceSearchAction } = {}): Promise<ServiceAgentResponse> {
  if (message.length > MAX_QUESTION_LENGTH || !message.trim()) {
    throw new ChatError('メッセージを1～4,000文字で入力してください。', 'validation');
  }
  if (options.conversationId !== undefined && !isUuid(options.conversationId)) {
    throw new ChatError('会話の識別子が正しくありません。新しい会話を始めてください。', 'validation');
  }
  if (options.action && !options.conversationId) {
    throw new ChatError('条件を変更する前にサービスを検索してください。', 'validation');
  }
  const endpoint = apiEndpoint(options.baseUrl ?? import.meta.env.VITE_API_BASE_URL ?? '', 'service-search/chat');
  const body = JSON.stringify({
    message: message.trim(),
    ...(options.conversationId !== undefined ? { conversation_id: options.conversationId } : {}),
    ...(options.action !== undefined ? { action: options.action } : {}),
  });
  // The shared 150-second timeout leaves headroom for the agent's 120-second deadline.
  const data = await requestJson(endpoint, options, body);
  if (!isRecord(data) || typeof data.reply !== 'string'
    || !isUuid(data.conversation_id) || !isUuid(data.request_id)
    || (data.table_update !== null && !isServiceTableResult(data.table_update))
    || (data.search_context !== null && !isSearchContext(data.search_context))
    || (data.table_update !== null && (data.search_context === null || data.table_update.rows.length > data.search_context.limit))) {
    throw new ChatError('回答・検索結果の形式を確認できませんでした。もう一度お試しください。', 'invalid-response');
  }
  return {
    reply: data.reply,
    conversation_id: data.conversation_id,
    request_id: data.request_id,
    search_context: data.search_context === null ? null : {
      categories: [...data.search_context.categories],
      regions: [...data.search_context.regions],
      tags: [...data.search_context.tags],
      keyword: data.search_context.keyword,
      min_price: data.search_context.min_price,
      max_price: data.search_context.max_price,
      max_points: data.search_context.max_points,
      sort_by: data.search_context.sort_by,
      limit: data.search_context.limit,
    },
    table_update: data.table_update === null ? null : {
      rows: data.table_update.rows.map(({
        serviceId, serviceName, categories, regions, benefitPrice, requiredPoints,
        tags, summary, detailUrl, usageCount, reviewRating,
      }) => ({
        serviceId, serviceName, categories, regions, benefitPrice, requiredPoints,
        tags, summary, detailUrl, usageCount, reviewRating,
      })),
      total_count: data.table_update.total_count,
      truncated: data.table_update.truncated,
    },
  };
}

interface AskOptions extends RequestOptions {
  category?: string;
}

function isCategoryName(value: unknown): value is string {
  return typeof value === 'string' && value.length > 0 && value.length <= 128
    && !/[^\p{L}\p{N}_\u30fb-]/u.test(value);
}

/** Each call sends only this question. No history, session ID, or browser storage. */
export async function askQuestion(question: string, options: AskOptions = {}): Promise<ChatResponse> {
  if (question.length > MAX_QUESTION_LENGTH || !question.trim()) {
    throw new ChatError(`質問を1～${MAX_QUESTION_LENGTH.toLocaleString('ja-JP')}文字で入力してください。`, 'validation');
  }
  if (options.category !== undefined && !isCategoryName(options.category)) {
    throw new ChatError('有効なカテゴリを選択してください。', 'validation');
  }
  const endpoint = chatEndpoint(options.baseUrl ?? import.meta.env.VITE_API_BASE_URL ?? '');
  const body = JSON.stringify({ question: question.trim(), ...(options.category ? { category: options.category } : {}) });
  return parseResponse(await requestJson(endpoint, options, body));
}

export async function getCategories(options: RequestOptions = {}): Promise<Category[]> {
  const endpoint = apiEndpoint(options.baseUrl ?? import.meta.env.VITE_API_BASE_URL ?? '', 'categories');
  const data = await requestJson(endpoint, { timeoutMs: 15_000, ...options });
  if (!isRecord(data) || !Array.isArray(data.categories)
    || !data.categories.every((category: unknown): category is Category => isRecord(category)
      && isCategoryName(category.id)
      && category.name === category.id)
    || new Set(data.categories.map((category: Category) => category.id)).size !== data.categories.length) {
    throw new ChatError('カテゴリ一覧の形式を確認できませんでした。', 'invalid-response');
  }
  return data.categories.map(({ id, name }) => ({ id, name }));
}

export async function getServiceSearchDemo(options: RequestOptions = {}): Promise<ServiceSearchDemoResponse> {
  const endpoint = apiEndpoint(options.baseUrl ?? import.meta.env.VITE_API_BASE_URL ?? '', 'service-search/demo');
  const data = await requestJson(endpoint, { timeoutMs: 15_000, ...options });
  return parseServiceCandidates(data);
}

export async function searchServices(query: string, options: RequestOptions & { context?: ServiceSearchContext } = {}): Promise<ServiceSearchResponse> {
  const { context, ...requestOptions } = options;
  if ((!query.trim() && !context) || [...(context?.keywords ?? []), query].join(' ').trim().length > MAX_QUESTION_LENGTH) {
    throw new ChatError('探したいサービスを1～4,000文字で入力してください。', 'validation');
  }
  const endpoint = apiEndpoint(options.baseUrl ?? import.meta.env.VITE_API_BASE_URL ?? '', 'service-search');
  const payload = context ? {
    query: query.trim(), keywords: context.keywords, min_price: context.min_price,
    max_price: context.max_price, sort_order: context.sort_order,
  } : { query: query.trim() };
  const data = await requestJson(endpoint, { timeoutMs: 15_000, ...requestOptions }, JSON.stringify(payload));
  const candidates = parseServiceCandidates(data);
  if (!isRecord(data) || data.search_mode !== 'keyword' || !Array.isArray(data.keywords)
    || !data.keywords.every((word: unknown): word is string => typeof word === 'string' && word.trim().length > 0)
    || !isIndex(data.min_price) || !isIndex(data.max_price)
    || (typeof data.min_price === 'number' && typeof data.max_price === 'number' && data.min_price > data.max_price)
    || !isServiceSortOrder(data.sort_order)) {
    throw new ChatError('検索結果の形式を確認できませんでした。もう一度お試しください。', 'invalid-response');
  }
  return {
    ...candidates, search_mode: 'keyword', keywords: [...data.keywords],
    min_price: data.min_price, max_price: data.max_price, sort_order: data.sort_order,
  };
}

export function isServiceSortOrder(value: unknown): value is ServiceSortOrder {
  return value === 'popular' || value === 'price_asc' || value === 'price_desc' || value === 'rating_desc';
}

function parseServiceCandidates(data: unknown): ServiceSearchDemoResponse {
  const requestId = isRecord(data) ? safeRequestId(data.request_id) : undefined;
  if (!isRecord(data) || data.is_demo !== true
    || !Array.isArray(data.items)
    || !data.items.every((item: unknown): item is ServiceCandidate => isRecord(item)
      && typeof item.id === 'string'
      && typeof item.name === 'string'
      && typeof item.description === 'string'
      && Array.isArray(item.categories) && item.categories.every((value: unknown) => typeof value === 'string')
      && Array.isArray(item.regions) && item.regions.every((value: unknown) => typeof value === 'string')
      && isIndex(item.benefit_price)
      && isIndex(item.required_points)
      && Array.isArray(item.tags) && item.tags.every((value: unknown) => typeof value === 'string')
      && typeof item.detail_url === 'string'
      && Number.isSafeInteger(item.usage_count) && typeof item.usage_count === 'number' && item.usage_count >= 0
      && (item.review_rating === null || (typeof item.review_rating === 'number'
        && Number.isFinite(item.review_rating) && item.review_rating >= 0 && item.review_rating <= 5)))
    || !Number.isSafeInteger(data.total) || data.total !== data.items.length
    || !requestId) {
    throw new ChatError('候補一覧の形式を確認できませんでした。もう一度お試しください。', 'invalid-response');
  }
  return {
    is_demo: true,
    items: data.items.map(({ id, name, description, categories, regions, benefit_price, required_points, tags, detail_url, usage_count, review_rating }) => ({
      id, name, description, categories: [...categories], regions: [...regions],
      benefit_price, required_points, tags: [...tags], detail_url, usage_count, review_rating,
    })),
    total: data.total,
    request_id: requestId,
  };
}

async function requestJson(endpoint: string, options: RequestOptions, body?: string): Promise<unknown> {
  const controller = new AbortController();
  let timedOut = false;
  const onAbort = () => controller.abort();
  options.signal?.addEventListener('abort', onAbort, { once: true });
  if (options.signal?.aborted) controller.abort();
  const timer = setTimeout(() => {
    timedOut = true;
    controller.abort();
  }, options.timeoutMs ?? REQUEST_TIMEOUT_MS);

  try {
    if (controller.signal.aborted) throw new ChatError('送信をキャンセルしました。', 'aborted');
    const response = await fetch(endpoint, {
      method: body === undefined ? 'GET' : 'POST',
      headers: body === undefined ? { Accept: 'application/json' } : { 'Content-Type': 'application/json', Accept: 'application/json' },
      ...(body === undefined ? {} : { body }),
      signal: controller.signal,
      credentials: 'same-origin',
      cache: 'no-store',
      redirect: 'error',
    });
    const data: unknown = await response.json().catch(() => null);
    if (controller.signal.aborted) throw new Error('Request aborted');
    if (!response.ok) throw httpError(data, response.status);
    return data;
  } catch (error) {
    if (timedOut) throw new ChatError(`${(options.timeoutMs ?? REQUEST_TIMEOUT_MS) / 1_000}秒以内に応答がありませんでした。もう一度お試しください。`, 'timeout');
    if (controller.signal.aborted) throw new ChatError('送信をキャンセルしました。', 'aborted');
    if (error instanceof ChatError) throw error;
    throw new ChatError('サービスに接続できません。接続を確認してもう一度お試しください。', 'network');
  } finally {
    clearTimeout(timer);
    options.signal?.removeEventListener('abort', onAbort);
  }
}