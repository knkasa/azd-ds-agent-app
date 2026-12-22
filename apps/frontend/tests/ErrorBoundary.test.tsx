import { useEffect } from 'react';
import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, expect, it, vi } from 'vitest';
import { ErrorBoundary } from '../src/ErrorBoundary';
import * as errors from '../src/clientErrors';

beforeEach(() => {
  vi.spyOn(console, 'error').mockImplementation(() => {});
  vi.spyOn(errors, 'reportClientError').mockImplementation((_event, _operation, _request, _failure, reference) => reference!);
});

it.each(['render', 'effect'] as const)('recovers a %s crash with Japanese controls and a safe reference ID', async phase => {
  let broken = true;
  const failure = new Error('SECRET_STACK_URL_USER_DATA');
  function Child() {
    useEffect(() => { if (broken && phase === 'effect') throw failure; }, []);
    if (broken && phase === 'render') throw failure;
    return <p>利用可能</p>;
  }
  render(<ErrorBoundary><Child /></ErrorBoundary>);
  expect(screen.getByRole('heading', { name: '画面を表示できませんでした' })).toBeVisible();
  const alert = screen.getByRole('alert');
  expect(alert).not.toHaveTextContent('SECRET');
  const reference = alert.querySelector('code')!.textContent;
  expect(reference).toMatch(/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i);
  expect(errors.reportClientError).toHaveBeenCalledWith('ui_crash', 'ui', undefined, failure, reference);
  expect(screen.getByRole('button', { name: '画面を再読み込み' })).toBeEnabled();
  broken = false;
  await userEvent.click(screen.getByRole('button', { name: '再試行' }));
  expect(screen.getByText('利用可能')).toBeVisible();
  expect(screen.queryByRole('alert')).not.toBeInTheDocument();
});

it('keeps recovery visible if an explicit retry crashes again, without an automatic retry loop', async () => {
  function Broken(): never { throw new Error('Private'); }
  render(<ErrorBoundary><Broken /></ErrorBoundary>);
  expect(errors.reportClientError).toHaveBeenCalledOnce();
  await userEvent.click(screen.getByRole('button', { name: '再試行' }));
  expect(screen.getByRole('alert')).toBeVisible();
  expect(errors.reportClientError).toHaveBeenCalledTimes(2);
});

it('does not send diagnostics-page crashes to the normal app reporting endpoint', () => {
  function Broken(): never { throw new Error('Private'); }
  render(<ErrorBoundary report={false}><Broken /></ErrorBoundary>);
  expect(screen.getByRole('alert')).toBeVisible();
  expect(errors.reportClientError).not.toHaveBeenCalled();
});
