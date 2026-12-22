import { useEffect, useId, useRef } from 'react';
import { BookOpen, ChevronDown, X } from 'lucide-react';

const documents = [
  { category: 'ガバナンス', title: 'AI事業者ガイドライン（第1.1版）本編／経済産業省', example: 'AIの活用に関する考え方や留意点' },
  { category: '人事・労務', title: 'モデル就業規則について／厚生労働省', example: '労働時間、休暇、就業規則の規定例' },
  { category: 'システム', title: '第一生命 ニュースリリース：AI-OCR基盤更改（2026年4月28日）', example: 'AI-OCR基盤更改の目的や取り組み' },
  { category: 'システム', title: '第一生命 ニュースリリース：デジタルバディ導入（2026年8月28日）', example: 'デジタルバディ導入の目的や支援内容' },
];

export function UsageGuide({ onClose }: { onClose: () => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const closeButton = useRef<HTMLButtonElement>(null);
  const titleId = useId();

  useEffect(() => {
    const previous = document.activeElement as HTMLElement | null;
    const element = dialog.current;
    if (element?.showModal) element.showModal();
    else element?.setAttribute('open', '');
    closeButton.current?.focus();
    return () => {
      element?.close?.();
      if (previous?.isConnected) previous.focus();
    };
  }, []);

  return (
    <dialog ref={dialog} className="usage-guide" aria-labelledby={titleId}
      onCancel={(event) => { event.preventDefault(); onClose(); }}
      onKeyDown={(event) => { if (event.key === 'Escape') { event.preventDefault(); onClose(); } }}>
      <header className="guide-header">
        <h2 id={titleId}><BookOpen size={20} aria-hidden="true" />使い方</h2>
        <button ref={closeButton} type="button" className="guide-close" title="使い方を閉じる" aria-label="使い方を閉じる" onClick={onClose}><X size={20} /></button>
      </header>
      <div className="guide-body">
        <section className="guide-intro" aria-labelledby={`${titleId}-preview`}>
          <span className="guide-preview-label">プレビュー版</span>
          <h3 id={`${titleId}-preview`}>はじめに：プレビュー公開について</h3>
          <p>このアプリは現在、<strong>プレビュー版</strong>として公開しています。</p>
          <p>検証用の小規模な構成で運用しており、多人数での同時利用や、高度・複雑な質問への対応には限りがあります。</p>
          <p>しばらく利用されていない状態からの初回アクセスや、利用が集中した際には、画面の表示や回答に時間がかかったりする場合があります。</p>
          <p>また、開発・改善を進めているため、予告なく機能や画面の内容が変わったり、更新作業などにより一時的に利用できなくなったりする場合があります。</p>
          <p>ご不便をおかけする場合がありますが、プレビュー版であることをご理解のうえ、ぜひお試しください。</p>
        </section>

        <details className="guide-section" open>
          <summary><h3>このアプリについて</h3><ChevronDown size={18} aria-hidden="true" /></summary>
          <div className="guide-section-body">
            <p><strong>Knowledge Assistant</strong>は、登録された文書を検索し、その内容を根拠に質問へ回答するAIアシスタントです。</p>
            <p>知りたいことを文章で質問すると、関連する情報を探して回答し、参考にした文書を「引用元」として表示します。引用元のPDFを開き、原文を確認することもできます。</p>
            <p>インターネット全体の検索や、登録されていない社内文書の参照は行いません。</p>
          </div>
        </details>

        <details className="guide-section">
          <summary><h3>基本的な使い方</h3><ChevronDown size={18} aria-hidden="true" /></summary>
          <div className="guide-section-body">
            <ol className="guide-steps">
              <li><strong>カテゴリを選ぶ</strong><p>調べたい分野が決まっている場合はカテゴリを選びます。「指定なし」では、カテゴリを絞り込まずに検索します。</p></li>
              <li><strong>質問を入力して送信する</strong><p>対象の文書・制度・知りたい条件を具体的に入力します。最初の画面にある質問例から始めることもできます。</p></li>
              <li><strong>回答と引用元を確認する</strong><p>回答を読み、必要に応じて「PDFを開く」から根拠となる原文を確認します。</p></li>
            </ol>
            <p className="guide-note">各質問は独立して処理されます。前の質問・回答は引き継がれないため、続けて質問する場合も、対象の文書名や条件を含めて入力してください。</p>
          </div>
        </details>

        <details className="guide-section">
          <summary><h3>登録ドキュメントとカテゴリ</h3><ChevronDown size={18} aria-hidden="true" /></summary>
          <div className="guide-section-body">
            <p>現在の対象文書は、次の4件です。</p>
            <table className="guide-documents">
              <caption className="sr-only">登録ドキュメント4件とカテゴリ</caption>
              <thead><tr><th scope="col">カテゴリ</th><th scope="col">ドキュメント</th><th scope="col">調べられる内容の例</th></tr></thead>
              <tbody>{documents.map((item) => <tr key={item.title}><td>{item.category}</td><td>{item.title}</td><td>{item.example}</td></tr>)}</tbody>
            </table>
            <p>文書に記載されていない情報や、文書作成後の変更については回答できない場合があります。特に、モデル就業規則は規定例であり、自社の就業規則を示すものではありません。</p>
          </div>
        </details>

        <details className="guide-section">
          <summary><h3>引用元とPDF</h3><ChevronDown size={18} aria-hidden="true" /></summary>
          <div className="guide-section-body">
            <p>回答の下に、参考にした文書を「引用元」として表示します。</p>
            <ul>
              <li><strong>PDFを開く：</strong>文書の原文を画面内で確認できます。</li>
              <li><strong>検索ヒットのページ：</strong>関連する情報が見つかったページへ移動できます。</li>
              <li><strong>ページ移動・拡大／縮小：</strong>前後の内容や細かな文字を確認できます。</li>
            </ul>
            <p>検索ヒットのページは、回答のすべての記述を保証するものではありません。必要に応じて前後のページも確認してください。文書やページ情報の状態によっては、プレビューを利用できない場合があります。</p>
          </div>
        </details>

        <details className="guide-section">
          <summary><h3>利用上の注意</h3><ChevronDown size={18} aria-hidden="true" /></summary>
          <div className="guide-section-body">
            <ul>
              <li><strong>顧客情報・個人情報・入力が認められていない機密情報は入力しないでください。</strong></li>
              <li>本ツールを利用が認められていない方へ共有・提供しないでください。</li>
            </ul>
          </div>
        </details>
      </div>
    </dialog>
  );
}