import { useEffect, useRef, useState } from 'react';
import { ArrowUpRight, MapPin, Search, X } from 'lucide-react';
import {
  isServiceAgentSort, MAX_QUESTION_LENGTH, serviceSortLabels, type ServiceRow, type ServiceSearchAction,
  type ServiceSearchContextSnapshot, type ServiceSearchTableResult,
} from './api';

const priceText = (value: number | null) => value === null ? '価格未設定' : `${value.toLocaleString('ja-JP')}円`;
const ratingText = (value: number | null) => value === null ? '未評価' : `${value.toLocaleString('ja-JP')} / 5`;
const labels = (value: string): string[] => JSON.parse(value);

function ServiceDetails({ service, onClose }: { service: ServiceRow; onClose: () => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const closeButton = useRef<HTMLButtonElement>(null);

  useEffect(() => {
    const previous = document.activeElement;
    const element = dialog.current;
    if (element?.showModal) element.showModal();
    else element?.setAttribute('open', '');
    closeButton.current?.focus();
    return () => {
      element?.close?.();
      if (previous instanceof HTMLElement && previous.isConnected) previous.focus();
    };
  }, []);

  return <dialog ref={dialog} className="benefit-details" aria-labelledby="service-detail-title"
    onCancel={(event) => { event.preventDefault(); onClose(); }}
    onKeyDown={(event) => { if (event.key === 'Escape') { event.preventDefault(); onClose(); } }}>
    <header className="benefit-details-header">
      <div><span className="benefit-demo-label">プレビュー版</span><h2 id="service-detail-title">{service.serviceName}</h2></div>
      <button ref={closeButton} type="button" className="benefit-icon-button" aria-label="サービス詳細を閉じる" onClick={onClose}><X size={20} aria-hidden="true" /></button>
    </header>
    <div className="benefit-details-body">
      <p className="benefit-description">{service.summary}</p>
      <dl className="benefit-metadata">
        <div><dt>サービスID</dt><dd>{service.serviceId}</dd></div>
        <div><dt>カテゴリ</dt><dd>{labels(service.categories).join('、') || '未設定'}</dd></div>
        <div><dt>地域</dt><dd>{labels(service.regions).join('、') || '未設定'}</dd></div>
        <div><dt>優待価格</dt><dd>{priceText(service.benefitPrice)}</dd></div>
        <div><dt>必要ポイント</dt><dd>{service.requiredPoints === null ? '未設定' : `${service.requiredPoints.toLocaleString('ja-JP')}ポイント`}</dd></div>
        <div><dt>レビュー評価</dt><dd>{ratingText(service.reviewRating)}</dd></div>
        <div><dt>利用回数</dt><dd>{service.usageCount.toLocaleString('ja-JP')}回</dd></div>
        <div><dt>タグ</dt><dd>{labels(service.tags).join('、') || '未設定'}</dd></div>
      </dl>
    </div>
  </dialog>;
}

function SearchControls({ context, busy, onAction }: {
  context: ServiceSearchContextSnapshot;
  busy: boolean;
  onAction: (action: ServiceSearchAction, message: string) => void;
}) {
  const chips: { key: string; label: string; action: ServiceSearchAction }[] = [];
  for (const [field, title] of [['categories', 'カテゴリ'], ['regions', '地域'], ['tags', 'タグ']] as const) {
    context[field].forEach((value, index) => chips.push({
      key: `${field}-${index}`, label: `${title}：${value}`, action: { type: 'remove_filter', field, value },
    }));
  }
  if (context.keyword !== null) chips.push({ key: 'keyword', label: `キーワード：${context.keyword}`, action: { type: 'remove_filter', field: 'keyword' } });
  for (const field of ['min_price', 'max_price', 'max_points'] as const) {
    const value = context[field];
    if (value !== null) chips.push({
      key: field,
      label: field === 'max_points' ? `必要ポイント：${value.toLocaleString('ja-JP')}以下`
        : `料金：${priceText(value)}${field === 'min_price' ? '以上' : '以下'}`,
      action: { type: 'remove_filter', field },
    });
  }
  return <>
    <div className="benefit-filters" role="group" aria-label="有効な絞り込み条件">
      {chips.map(({ key, label, action }) => <button key={key} type="button" className="benefit-filter-chip"
        disabled={busy} aria-label={`条件「${label}」を外す`}
        onClick={() => {
          const message = `条件「${label}」を外す`;
          onAction(action, message.length > MAX_QUESTION_LENGTH ? '選択した条件を外す' : message);
        }}>{label}<X size={14} aria-hidden="true" /></button>)}
      {chips.length === 0 && <span>絞り込み条件なし</span>}
    </div>
    <div className="benefit-sort">
      <label htmlFor="service-sort-order">並び順</label>
      <select id="service-sort-order" value={context.sort_by} disabled={busy} onChange={(event) => {
        const sort = event.target.value;
        if (isServiceAgentSort(sort)) onAction({ type: 'set_sort', sort_by: sort }, `${serviceSortLabels[sort]}に並べ替える`);
      }}>
        {Object.entries(serviceSortLabels).map(([value, label]) => <option key={value} value={value}>{label}</option>)}
      </select>
    </div>
  </>;
}

export function ServiceResults({ result, context, busy, onAction }: {
  result: ServiceSearchTableResult | null;
  context: ServiceSearchContextSnapshot | null;
  busy: boolean;
  onAction: (action: ServiceSearchAction, message: string) => void;
}) {
  const [selected, setSelected] = useState<ServiceRow | null>(null);
  useEffect(() => { setSelected(null); }, [result]);

  if (result === null) return <div className="service-table-placeholder">
    <Search size={30} aria-hidden="true" />
    <h3>まだ検索していません</h3>
    <p>左の会話から希望を送信してください。サービスを検索したときに、ここに結果が表示されます。</p>
  </div>;

  return <div className="service-card-result" aria-busy={busy}>
    {context && <SearchControls context={context} busy={busy} onAction={onAction} />}
    <div className="service-table-count" role="status">
      <p>全{result.total_count.toLocaleString('ja-JP')}件中{result.rows.length.toLocaleString('ja-JP')}件を表示</p>
      {result.truncated && <span>表示は最大20件です。条件を追加して絞り込めます。</span>}
    </div>
    {result.rows.length === 0 ? <div className="service-table-empty">
      <h3>{result.total_count === 0 ? '該当するサービスが見つかりませんでした' : '今回の検索に表示できるサービスはありません'}</h3>
      <p>会話で条件を変えるか、条件の×を外して、もう一度探してみてください。</p>
    </div> : <ul className="benefit-card-list" aria-label="サービス検索結果" tabIndex={0}>
      {result.rows.map((service, index) => <li className="benefit-card" key={`${index}-${service.serviceId}`}>
        <div className="benefit-card-cover" data-category={labels(service.categories)[0]}>
          <div className="benefit-category-list">{labels(service.categories).map((category, i) => <span key={`${i}-${category}`}>{category}</span>)}</div>
          <span className="benefit-card-demo">デモ</span>
        </div>
        <div className="benefit-card-body">
          <div className="benefit-card-title"><h3>{service.serviceName}</h3><span className="benefit-price">{priceText(service.benefitPrice)}</span></div>
          <p className="benefit-region"><MapPin size={14} aria-hidden="true" />{labels(service.regions).join('、') || '地域未設定'}</p>
          <p className="benefit-description">{service.summary}</p>
          <p className="benefit-points">評価 {ratingText(service.reviewRating)}</p>
          {labels(service.tags).length > 0 && <div className="benefit-tags">{labels(service.tags).map((tag, i) => <span key={`${i}-${tag}`}>{tag}</span>)}</div>}
          <div className="benefit-card-action">
            <button type="button" className="benefit-detail-button" aria-label={`${service.serviceName}を詳しく見る`} aria-haspopup="dialog"
              onClick={() => setSelected(service)}>詳しく見る<ArrowUpRight size={15} aria-hidden="true" /></button>
          </div>
        </div>
      </li>)}
    </ul>}
    {selected && <ServiceDetails service={selected} onClose={() => setSelected(null)} />}
  </div>;
}
