import type { Data, Layout } from 'plotly.js';
import { apiEndpoint, ChatError, MAX_QUESTION_LENGTH } from './api';

export type Scalar = string | number | boolean | null;
export interface AnalysisChart { title: string; kind: 'plotly' | 'image'; filename: string }
export interface AnalysisTable { title: string; columns: string[]; rows: Scalar[][]; total_rows: number }
export interface AnalysisResult {
  metrics: Record<string, Scalar>; tables: AnalysisTable[]; charts: AnalysisChart[]; notes: string[];
}
export interface AnalysisJob {
  id: string; question: string; status: 'queued' | 'running' | 'completed' | 'failed' | 'timed_out' | 'cancelled';
  phase: string; attempt: number; max_attempts: number; timeout_seconds: number;
  created_at: number; elapsed_seconds: number; data_version: string;
  reply: string; result: AnalysisResult | null; error: { code: string; message: string } | null; code: string;
}
export interface PlotlyFigure { data: Data[]; layout: Partial<Layout> }

const record = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === 'object' && !Array.isArray(value);
const scalar = (value: unknown): value is Scalar => value === null || typeof value === 'boolean'
  || (typeof value === 'string' && value.length <= 10_000)
  || (typeof value === 'number' && Number.isFinite(value));
const uuid = (value: unknown): value is string =>
  typeof value === 'string' && /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
const finite = (value: unknown): value is number => typeof value === 'number' && Number.isFinite(value);
const nonnegativeInteger = (value: unknown): value is number => finite(value) && Number.isSafeInteger(value) && value >= 0;
function figure(value: unknown): value is PlotlyFigure {
  return record(value) && Array.isArray(value.data) && value.data.length > 0
    && value.data.every(record) && record(value.layout);
}

function table(value: unknown): value is AnalysisTable {
  if (!record(value)) return false;
  const columns = value.columns;
  return typeof value.title === 'string' && Array.isArray(columns)
    && columns.length > 0 && columns.length <= 30
    && columns.every(column => typeof column === 'string')
    && Array.isArray(value.rows) && value.rows.length <= 100
    && value.rows.every(row => Array.isArray(row) && row.length === columns.length && row.every(scalar))
    && nonnegativeInteger(value.total_rows) && value.total_rows >= value.rows.length;
}
function chart(value: unknown): value is AnalysisChart {
  return record(value) && typeof value.title === 'string' && typeof value.filename === 'string'
    && ((value.kind === 'plotly' && /^chart-[0-9]+\.plotly\.json$/.test(value.filename))
      || (value.kind === 'image' && /^chart-[0-9]+\.png$/.test(value.filename)));
}
function result(value: unknown): value is AnalysisResult {
  return record(value) && record(value.metrics) && Object.keys(value.metrics).length <= 50
    && Object.values(value.metrics).every(scalar)
    && Array.isArray(value.tables) && value.tables.length <= 10 && value.tables.every(table)
    && Array.isArray(value.charts) && value.charts.length <= 5 && value.charts.every(chart)
    && Array.isArray(value.notes) && value.notes.length <= 10
    && value.notes.every(note => typeof note === 'string')
    && (Object.keys(value.metrics).length > 0 || value.tables.length > 0 || value.charts.length > 0);
}
export function isAnalysisJob(value: unknown): value is AnalysisJob {
  return record(value) && uuid(value.id) && typeof value.question === 'string'
    && typeof value.status === 'string' && ['queued', 'running', 'completed', 'failed', 'timed_out', 'cancelled'].includes(value.status)
    && typeof value.phase === 'string' && nonnegativeInteger(value.attempt)
    && nonnegativeInteger(value.max_attempts) && value.max_attempts >= 1 && value.max_attempts <= 10
    && value.attempt <= value.max_attempts && finite(value.timeout_seconds)
    && value.timeout_seconds > 0 && value.timeout_seconds <= 600
    && finite(value.created_at) && finite(value.elapsed_seconds) && value.elapsed_seconds >= 0
    && typeof value.data_version === 'string' && typeof value.reply === 'string'
    && (value.result === null || result(value.result))
    && (value.error === null || (record(value.error) && typeof value.error.code === 'string' && typeof value.error.message === 'string'))
    && typeof value.code === 'string';
}
export const isTerminal = (job: AnalysisJob): boolean =>
  ['completed', 'failed', 'timed_out', 'cancelled'].includes(job.status);

async function request<T>(
  path: string, session: string, read: (response: Response) => Promise<T>,
  signal?: AbortSignal, body?: string,
): Promise<T> {
  if (!uuid(session)) throw new ChatError('分析セッションが無効です。', 'validation');
  const endpoint = apiEndpoint(import.meta.env.VITE_API_BASE_URL ?? '', 'analysis/jobs');
  if (new URL(endpoint, window.location.origin).origin !== window.location.origin) {
    throw new ChatError('分析APIは画面と同じ配信元でのみ利用できます。', 'validation');
  }
  const controller = new AbortController();
  const abort = () => controller.abort();
  signal?.addEventListener('abort', abort, { once: true });
  if (signal?.aborted) controller.abort();
  const timer = setTimeout(abort, 60_000);
  try {
    const response = await fetch(endpoint + path, {
      method: body === undefined ? 'GET' : 'POST',
      headers: { 'X-Analysis-Session': session, ...(body === undefined ? {} : { 'Content-Type': 'application/json' }) },
      ...(body === undefined ? {} : { body }),
      signal: controller.signal, credentials: 'same-origin', cache: 'no-store',
      redirect: 'error', referrerPolicy: 'no-referrer',
    });
    if (!response.ok) {
      const error: unknown = await response.json();
      const message = record(error) && record(error.error) && typeof error.error.message === 'string'
        ? error.error.message : `分析APIとの通信に失敗しました（HTTP ${response.status}）。`;
      const requestId = record(error) && typeof error.request_id === 'string' && uuid(error.request_id)
        ? error.request_id : undefined;
      throw new ChatError(message, 'http', requestId, response.status >= 500 || response.status === 429);
    }
    return await read(response);
  } catch (error) {
    if (error instanceof ChatError) throw error;
    if (signal?.aborted) throw new DOMException('Aborted', 'AbortError');
    if (controller.signal.aborted) throw new ChatError('分析APIへのリクエストがタイムアウトしました。', 'timeout');
    throw new ChatError('分析APIの応答を取得できませんでした。', 'network');
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener('abort', abort);
  }
}
async function readJob(response: Response): Promise<AnalysisJob> {
  const value: unknown = await response.json();
  if (!isAnalysisJob(value)) throw new ChatError('分析APIの応答形式が正しくありません。', 'invalid-response');
  return value;
}
function jobPath(identifier: string): string {
  if (!uuid(identifier)) throw new ChatError('分析IDが無効です。', 'validation');
  return `/${identifier}`;
}
export function startAnalysis(question: string, session: string, signal?: AbortSignal): Promise<AnalysisJob> {
  if (!question.trim() || question.trim().length > MAX_QUESTION_LENGTH) {
    throw new ChatError(`質問は1〜${MAX_QUESTION_LENGTH}文字で入力してください。`, 'validation');
  }
  return request('', session, readJob, signal, JSON.stringify({ question: question.trim() }));
}
export const getAnalysis = (identifier: string, session: string, signal?: AbortSignal) =>
  request(jobPath(identifier), session, readJob, signal);
export const cancelAnalysis = (identifier: string, session: string, signal?: AbortSignal) =>
  request(`${jobPath(identifier)}/cancel`, session, readJob, signal, '{}');

function chartPath(identifier: string, descriptor: AnalysisChart): string {
  if (!chart(descriptor)) throw new ChatError('グラフの参照が無効です。', 'validation');
  return `${jobPath(identifier)}/artifacts/${encodeURIComponent(descriptor.filename)}`;
}
export function getAnalysisFigure(identifier: string, session: string, descriptor: AnalysisChart, signal: AbortSignal): Promise<PlotlyFigure> {
  return request(chartPath(identifier, descriptor), session, async response => {
    const value: unknown = await response.json();
    if (!figure(value)) {
      throw new ChatError('グラフの応答形式が正しくありません。', 'invalid-response');
    }
    return value;
  }, signal);
}
export function getAnalysisImage(identifier: string, session: string, descriptor: AnalysisChart, signal: AbortSignal): Promise<Blob> {
  return request(chartPath(identifier, descriptor), session, async response => {
    const blob = await response.blob();
    if (blob.type !== 'image/png' || !blob.size || blob.size > 2 * 1024 * 1024) {
      throw new ChatError('画像の応答形式が正しくありません。', 'invalid-response');
    }
    return blob;
  }, signal);
}
