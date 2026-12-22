import type { Source } from './api';
import { citationTarget, rankedPreviewPages, searchHitPages } from './citations';
import { Icon } from './Icon';
import { FileText } from 'lucide-react';

export function SourceCard({ source, number, pages = [source], onPreview }: { source: Source; number: number; pages?: Source[]; onPreview?: (source: Source, hits: Source[]) => void }) {
  const target = citationTarget(source);
  const hits = searchHitPages(pages);
  const firstPage = hits[0] ?? rankedPreviewPages(pages)[0];
  const previewable = onPreview && firstPage;
  return (
    <li className="source-card">
      <span className="source-number" aria-label={`引用元${number}`}>{`\uFF3B${number}\uFF3D`}</span>
      <div className="source-content">
        <p className="source-title">{source.title || '名称未設定の文書'}</p>
        {previewable ? (
          <div className="source-preview-row"><button type="button" className="source-preview-button" onClick={() => onPreview(firstPage, hits)}><FileText size={14} />PDFを開く<span className="sr-only">：{source.title}</span></button>
            <span className="source-page-state">{hits.length > 0 ? `検索ヒット：${hits.map(hit => `${hit.preview!.page_number}ページ`).join('、')}` : firstPage.preview?.status === 'confirmed' ? '閾値以上の検索ヒットなし' : 'ページ情報なし'}</span>
          </div>
        ) : target.kind === 'public' ? (
          <a className="source-link" href={target.href} target="_blank" rel="noopener noreferrer" referrerPolicy="no-referrer">
            {target.hostname}<Icon name="external" width="13" height="13" /><span className="sr-only">（新しいタブで開きます）</span>
          </a>
        ) : (
          <span className="source-note">
            <Icon name={target.kind === 'private' ? 'lock' : 'book'} width="13" height="13" />
            {source.preview?.status === 'unavailable' ? 'PDFプレビューを利用できません' : target.kind === 'private' ? '非公開文書・Azureへのサインインが必要です' : '安全性を確認できないか、未対応のリンクです'}
          </span>
        )}
      </div>
    </li>
  );
}