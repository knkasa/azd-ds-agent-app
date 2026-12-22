import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, expect, it, vi } from 'vitest';
import DiagnosticsDashboard from '../src/DiagnosticsDashboard';
import { getDiagnostics, type DiagnosticsSnapshot } from '../src/diagnosticsApi';

vi.mock('../src/diagnosticsApi', () => ({ getDiagnostics: vi.fn() }));
const id = '02cfae0d-b698-42a3-88f7-821fdf61a92b';
const timestamp = '2026-11-05T08:00:00Z';
const fixture: DiagnosticsSnapshot = {
  fetched_at: timestamp, hours: 24, total_errors: 350, pending_count: 19, last_summary_at: timestamp,
  analysis_status: 'waiting',
  groups: [{ category: 'search', severity: 'high', error_code: 'upstream_failure', count: 350 }],
  errors: [{
    timestamp, ingested_at: timestamp, key: id, event: 'chat_failed', request_id: id,
    operation: 'chat', stage: 'search', error_code: 'upstream_failure', exception_type: 'RuntimeError',
    status_code: 502, duration_ms: 0, account_id: 'shared-app', category: 'search', severity: 'high',
  }],
  activity: ['request_received', 'processing_started', 'chat_failed', 'request_completed'].map(event => ({
    timestamp, ingested_at: timestamp, key: `${id}:${event}`, event, request_id: id,
    operation: 'chat', stage: 'search', error_code: '', exception_type: '',
    status_code: event === 'request_completed' ? 502 : 0, duration_ms: 10,
    account_id: 'shared-app', category: 'search', severity: 'high',
  })),
  summaries: [{
    id: 'a'.repeat(64), created_at: timestamp, count: 20, first_error_at: timestamp,
    last_error_at: timestamp, request_ids: Array.from({ length: 20 }, () => id), model: 'test-model',
    analysis: { summary: '検索エラーの推定分析', findings: [{
      category: 'search', explanation: '検索段階の失敗です。', likely_cause: '一時停止の可能性があります。',
      suggested_check: '<img src=x onerror=alert(1)>',
    }] },
  }],
};

beforeEach(() => { vi.mocked(getDiagnostics).mockResolvedValue(fixture); });

it('shows complete counts, Japanese categories and the exact pending batch count', async () => {
  render(<DiagnosticsDashboard />);
  expect(await screen.findByText('19 / 20')).toBeVisible();
  expect(screen.getAllByText('350')).toHaveLength(3);
  expect(screen.getByRole('meter', { name: '検索' })).toHaveAttribute('value', '350');
  expect(screen.getByText(/重要度はHTTP状態/)).toBeVisible();
});

it('filters errors and opens a correlated shared-account timeline', async () => {
  render(<DiagnosticsDashboard />);
  await screen.findByText('19 / 20');
  await userEvent.click(screen.getByRole('button', { name: 'エラー一覧' }));
  expect(screen.getByRole('table')).toHaveTextContent('upstream_failure');
  await userEvent.selectOptions(screen.getByLabelText('カテゴリー'), 'preview');
  expect(screen.getByText('条件に一致するエラーはありません。')).toBeVisible();
  await userEvent.click(screen.getByRole('button', { name: '解除' }));
  await userEvent.click(screen.getByRole('button', { name: id }));
  expect(screen.getByText('リクエストを受信')).toBeVisible();
  expect(screen.getByText('HTTP応答を送信')).toBeVisible();
  expect(screen.getByLabelText('アカウント')).toHaveValue('shared-app');
  expect(screen.getByText(/個人を区別できません/)).toBeVisible();
});

it('labels AI output as a hypothesis and renders it as text, never raw HTML', async () => {
  const view = render(<DiagnosticsDashboard />);
  await screen.findByText('19 / 20');
  await userEvent.click(screen.getByRole('button', { name: 'AI分析' }));
  expect(screen.getByText('検索エラーの推定分析')).toBeVisible();
  expect(screen.getByText('<img src=x onerror=alert(1)>')).toBeVisible();
  expect(view.container.querySelector('img')).toBeNull();
  expect(screen.getByText(/AIの説明は仮説/)).toBeVisible();
});

it('surfaces service failures rather than displaying zero errors', async () => {
  vi.mocked(getDiagnostics).mockRejectedValue(new Error('診断データを取得できませんでした。'));
  render(<DiagnosticsDashboard />);
  expect(await screen.findByRole('alert')).toHaveTextContent('診断データを取得できませんでした。');
  expect(screen.queryByText('19 / 20')).not.toBeInTheDocument();
  vi.mocked(getDiagnostics).mockResolvedValue(fixture);
  await userEvent.click(screen.getByRole('button', { name: '再試行' }));
  expect(await screen.findByText('19 / 20')).toBeVisible();
});

it('refetches a selected period and cancels unfinished work on unmount', async () => {
  const view = render(<DiagnosticsDashboard />);
  await screen.findByText('19 / 20');
  await userEvent.selectOptions(screen.getByLabelText('対象期間'), '168');
  await waitFor(() => expect(getDiagnostics).toHaveBeenLastCalledWith(168, expect.any(AbortSignal)));
  const signal = vi.mocked(getDiagnostics).mock.calls.at(-1)![1];
  view.unmount();
  expect(signal.aborted).toBe(true);
});
