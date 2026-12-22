import { fireEvent, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it, vi } from 'vitest';
import { ServiceResults } from '../src/ServiceResults';
import { searchContext, serviceRow, serviceTable } from './serviceChatFixtures';

const props = { context: searchContext, busy: false, onAction: vi.fn() };

describe('ServiceResults', () => {
  it('can remove a maximum-length keyword without exceeding the chat message limit', async () => {
    const onAction = vi.fn();
    render(<ServiceResults {...props} onAction={onAction} context={{ ...searchContext, keyword: '語'.repeat(4000) }} result={serviceTable} />);
    await userEvent.click(screen.getByRole('button', { name: /^条件「キーワード：/ }));
    expect(onAction).toHaveBeenCalledWith({ type: 'remove_filter', field: 'keyword' }, '選択した条件を外す');
  });

  it('distinguishes typed label chips and emits scalar removals including a zero points ceiling', async () => {
    const onAction = vi.fn();
    render(<ServiceResults {...props} onAction={onAction} context={{
      ...searchContext, categories: ['同じ名前'], tags: ['同じ名前'], keyword: '家族',
      min_price: 0, max_points: 0,
    }} result={serviceTable} />);
    await userEvent.click(screen.getByRole('button', { name: '条件「タグ：同じ名前」を外す' }));
    await userEvent.click(screen.getByRole('button', { name: '条件「必要ポイント：0以下」を外す' }));
    await userEvent.click(screen.getByRole('button', { name: '条件「料金：0円以上」を外す' }));
    expect(onAction.mock.calls.map(([action]) => action)).toEqual([
      { type: 'remove_filter', field: 'tags', value: '同じ名前' },
      { type: 'remove_filter', field: 'max_points' },
      { type: 'remove_filter', field: 'min_price' },
    ]);
  });

  it('distinguishes not searched from zero results and keeps controls for empty searches', () => {
    const view = render(<ServiceResults {...props} context={null} result={null} />);
    expect(screen.getByRole('heading', { name: 'まだ検索していません' })).toBeVisible();
    expect(screen.queryByRole('combobox')).not.toBeInTheDocument();
    view.rerender(<ServiceResults {...props} result={{ rows: [], total_count: 0, truncated: false }} />);
    expect(screen.getByText('全0件中0件を表示')).toBeVisible();
    expect(screen.getByRole('heading', { name: '該当するサービスが見つかりませんでした' })).toBeVisible();
    expect(screen.getByRole('button', { name: '条件「地域：東京都」を外す' })).toBeEnabled();
    expect(screen.queryByRole('list')).not.toBeInTheDocument();
  });

  it('shows descriptions and tags, opens full details without fetching, and restores focus on Escape', async () => {
    const fetchMock = vi.fn();
    vi.stubGlobal('fetch', fetchMock);
    render(<ServiceResults {...props} result={serviceTable} />);
    const card = within(screen.getByRole('list')).getAllByRole('listitem')[0];
    expect(card).toHaveTextContent(serviceRow.summary);
    expect(card).toHaveTextContent('屋内');
    const button = within(card).getByRole('button', { name: `${serviceRow.serviceName}を詳しく見る` });
    await userEvent.click(button);
    const dialog = screen.getByRole('dialog', { name: serviceRow.serviceName });
    expect(dialog).toHaveTextContent(serviceRow.summary);
    expect(dialog).toHaveTextContent('1,234回');
    expect(within(dialog).getByText('未設定')).toBeVisible();
    expect(within(dialog).getByRole('button', { name: 'サービス詳細を閉じる' })).toHaveFocus();
    expect(dialog.querySelector('a')).toBeNull();
    expect(dialog).not.toHaveTextContent(serviceRow.detailUrl);
    fireEvent.keyDown(dialog, { key: 'Escape' });
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    expect(button).toHaveFocus();
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it('distinguishes zero from missing prices, points and ratings, and closes stale details on result replacement', async () => {
    const rows = [{ ...serviceRow, benefitPrice: 0, requiredPoints: 0, reviewRating: 0 }];
    const view = render(<ServiceResults {...props} result={{ rows, total_count: 1, truncated: false }} />);
    expect(screen.getByText('0円')).toBeVisible();
    await userEvent.click(screen.getByRole('button', { name: /詳しく見る/ }));
    expect(screen.getByRole('dialog')).toHaveTextContent('0ポイント');
    expect(screen.getByRole('dialog')).toHaveTextContent('0 / 5');
    view.rerender(<ServiceResults {...props} result={{ rows: [{ ...serviceRow, benefitPrice: null }], total_count: 1, truncated: false }} />);
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    expect(screen.getByText('価格未設定')).toBeVisible();
    await userEvent.click(screen.getByRole('button', { name: /詳しく見る/ }));
    expect(within(screen.getByRole('dialog')).getByText('未設定')).toBeVisible();
  });

  it('keeps server ordering and displays total and truncation without inventing extra cards', () => {
    const rows = Array.from({ length: 20 }, (_, index) => ({ ...serviceRow, serviceId: `id-${19 - index}`, serviceName: `候補${19 - index}` }));
    render(<ServiceResults {...props} result={{ rows, total_count: 25, truncated: true }} />);
    expect(screen.getByText('全25件中20件を表示')).toBeVisible();
    expect(screen.getByText(/表示は最大20件です/)).toBeVisible();
    const cards = within(screen.getByRole('list')).getAllByRole('listitem');
    expect(cards.map((card) => within(card).getByRole('heading').textContent)).toEqual(rows.map((row) => row.serviceName));
  });

  it('renders service content as text and never links untrusted detail URLs', async () => {
    const markup = '<img src=x onerror=alert(1)>';
    render(<ServiceResults {...props} result={{ rows: [{
      ...serviceRow, serviceName: markup, summary: markup, tags: JSON.stringify([markup]),
    }], total_count: 1, truncated: false }} />);
    const card = screen.getByRole('listitem');
    expect(within(card).getAllByText(markup)).toHaveLength(3);
    expect(card.querySelector('a,img,script,iframe')).toBeNull();
    await userEvent.click(within(card).getByRole('button'));
    expect(screen.getByRole('dialog').querySelector('a,img,script,iframe')).toBeNull();
  });
});
