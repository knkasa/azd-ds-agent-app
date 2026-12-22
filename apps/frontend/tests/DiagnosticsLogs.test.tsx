import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, expect, it, vi } from 'vitest';
import DiagnosticsLogs from '../src/DiagnosticsLogs';
import { getLogs, type LogsPage } from '../src/diagnosticsApi';

vi.mock('../src/diagnosticsApi', () => ({ getLogs: vi.fn() }));
const fixture: LogsPage = {
  until: '2026-11-09T08:00:00Z', offset: 0, has_more: true,
  entries: ['INFO', 'WARNING', 'DEBUG', 'ERROR', 'CRITICAL'].map(level => ({
    timestamp: '2026-11-09T07:00:00Z', level: level as LogsPage['entries'][number]['level'],
    event: `event_${level}`, request_id: null, operation: 'chat', stage: '',
    error_code: '', exception_type: '', status_code: 0, duration_ms: 0,
  })),
};
beforeEach(() => vi.mocked(getLogs).mockImplementation(async (_hours, _level, offset) => ({ ...fixture, offset })));

it('shows all levels and system events, filters and resets pagination on level selection', async () => {
  render(<DiagnosticsLogs hours={24} />);
  await screen.findByText('event_DEBUG');
  expect(screen.getAllByText('システムイベント')).toHaveLength(5);
  await userEvent.click(screen.getByRole('button', { name: '次のページ' }));
  await waitFor(() => expect(getLogs).toHaveBeenLastCalledWith(24, '', 200, fixture.until, expect.any(AbortSignal)));
  await userEvent.selectOptions(screen.getByLabelText('ログレベル'), 'WARNING');
  await waitFor(() => expect(getLogs).toHaveBeenLastCalledWith(24, 'WARNING', 0, null, expect.any(AbortSignal)));
  await screen.findByText('event_WARNING');
  await userEvent.type(screen.getByLabelText('このページのイベント・リクエストID'), 'event_WARNING');
  expect(screen.queryByText('event_DEBUG')).not.toBeInTheDocument();
});

it('shows failures and retries without pretending that logs are empty', async () => {
  vi.mocked(getLogs).mockRejectedValueOnce(new Error('ログ取得失敗'));
  render(<DiagnosticsLogs hours={24} />);
  expect(await screen.findByRole('alert')).toHaveTextContent('ログ取得失敗');
  await userEvent.click(screen.getByRole('button', { name: 'ログを再試行' }));
  expect(await screen.findByText('event_INFO')).toBeVisible();
});

it('aborts pending retrieval on unmount', async () => {
  const view = render(<DiagnosticsLogs hours={24} />);
  await screen.findByText('event_INFO');
  const signal = vi.mocked(getLogs).mock.calls.at(-1)![4];
  view.unmount();
  expect(signal.aborted).toBe(true);
});
