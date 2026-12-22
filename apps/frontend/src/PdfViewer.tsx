import { useEffect, useId, useRef, useState } from 'react';
import type { PDFDocumentLoadingTask, PDFDocumentProxy, RenderTask } from 'pdfjs-dist';
import { ChevronLeft, ChevronRight, FileText, RotateCcw, X, ZoomIn, ZoomOut } from 'lucide-react';
import { pdfEndpoint, reportOperationFailure, type Source } from './api';
import { loadPdf, pdfErrorMessage, type PdfPrefetch } from './pdf';
import { searchHitPages } from './citations';

export function PdfViewer({ source, hits = [source], onClose, prefetch }: { source: Source; hits?: Source[]; onClose: () => void; prefetch?: PdfPrefetch }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const canvas = useRef<HTMLCanvasElement>(null);
  const surface = useRef<HTMLDivElement>(null);
  const closeButton = useRef<HTMLButtonElement>(null);
  const titleId = useId();
  const [document, setDocument] = useState<PDFDocumentProxy | null>(null);
  const [page, setPage] = useState(1);
  const [pageEntry, setPageEntry] = useState('1');
  const [zoom, setZoom] = useState(1);
  const [width, setWidth] = useState(600);
  const [attempt, setAttempt] = useState(0);
  const [error, setError] = useState('');
  const [rendering, setRendering] = useState(false);
  const title = source.title || 'PDF文書';
  const identifier = source.preview?.document_id ?? '';
  const hitPages = searchHitPages(hits);
  const requestedPage = hitPages[0]?.preview?.page_number
    ?? (source.preview?.status === 'confirmed' ? source.preview.page_number : null);

  useEffect(() => {
    const previous = window.document.activeElement as HTMLElement | null;
    const root = window.document.documentElement;
    const overflow = root.style.overflow;
    root.style.overflow = 'hidden';
    const element = dialog.current;
    if (element?.showModal) element.showModal();
    else element?.setAttribute('open', '');
    closeButton.current?.focus();
    return () => {
      element?.close?.();
      root.style.overflow = overflow;
      if (previous?.isConnected) previous.focus();
      else window.document.getElementById('question')?.focus();
    };
  }, []);

  useEffect(() => {
    const element = surface.current;
    if (!element || typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver(([entry]) => setWidth(Math.max(160, Math.round(entry.contentRect.width - 32))));
    observer.observe(element);
    return () => observer.disconnect();
  }, []);

  useEffect(() => {
    let active = true;
    let task: PDFDocumentLoadingTask | undefined;
    const controller = new AbortController();
    const timer = setTimeout(() => {
      if (active) {
        active = false;
        reportOperationFailure('preview', new Error('Preview timed out'));
        setError('PDFの取得がタイムアウトしました。時間をおいてもう一度お試しください。');
        controller.abort();
        void task?.destroy().catch(() => {});
      }
    }, 45_000);
    setDocument(null);
    setError('');
    setZoom(1);
    setPage(1);
    (async () => {
      await Promise.resolve();
      if (!active) return;
      try {
        task = await loadPdf(pdfEndpoint(identifier), controller.signal, prefetch);
        if (!active) { await task.destroy(); return; }
        const result = await task.promise;
        if (!active) return;
        if (!Number.isSafeInteger(result.numPages) || result.numPages < 1) throw new Error('Invalid PDF');
        setDocument(result);
        clearTimeout(timer);
      } catch (failure) {
        clearTimeout(timer);
        if (active) {
          reportOperationFailure('preview', failure);
          setError(pdfErrorMessage(failure));
        }
      }
    })();
    return () => {
      active = false;
      clearTimeout(timer);
      controller.abort();
      void task?.destroy().catch(() => {});
    };
  }, [identifier, attempt, prefetch]);

  useEffect(() => {
    if (document) setPage(requestedPage && requestedPage <= document.numPages ? requestedPage : 1);
  }, [document, requestedPage]);

  useEffect(() => { setPageEntry(String(page)); }, [page]);

  useEffect(() => {
    if (!document || !canvas.current) return;
    let active = true;
    let task: RenderTask | undefined;
    const element = canvas.current;
    setRendering(true);
    (async () => {
      try {
        const content = await document.getPage(page);
        if (!active) return;
        const natural = content.getViewport({ scale: 1 });
        if (!Number.isFinite(natural.width * natural.height) || natural.width <= 0 || natural.height <= 0) {
          throw new Error('Invalid page');
        }
        const viewport = content.getViewport({ scale: width / natural.width * zoom });
        const ratio = Math.min(window.devicePixelRatio || 1, 2, Math.sqrt(16_000_000 / (viewport.width * viewport.height)));
        const context = element.getContext('2d');
        if (!context) throw new Error('Canvas unavailable');
        element.width = Math.max(1, Math.floor(viewport.width * ratio));
        element.height = Math.max(1, Math.floor(viewport.height * ratio));
        element.style.width = `${viewport.width}px`;
        element.style.height = `${viewport.height}px`;
        task = content.render({
          canvas: element, canvasContext: context, viewport,
          transform: ratio === 1 ? undefined : [ratio, 0, 0, ratio, 0, 0],
        });
        await task.promise;
        if (active) setRendering(false);
      } catch (failure) {
        if (active && (failure as { name?: string })?.name !== 'RenderingCancelledException') {
          reportOperationFailure('preview', failure);
          setError(pdfErrorMessage(failure));
          setRendering(false);
        }
      }
    })();
    return () => { active = false; task?.cancel(); };
  }, [document, page, zoom, width]);

  function commitPage() {
    const next = Number(pageEntry);
    if (document && Number.isInteger(next) && next >= 1 && next <= document.numPages) setPage(next);
    else setPageEntry(String(page));
  }

  const outsidePdf = requestedPage !== null && document !== null && requestedPage > document.numPages;
  const controlsDisabled = !document || Boolean(error);
  return (
    <dialog ref={dialog} className="pdf-dialog" aria-labelledby={titleId} onCancel={(event) => { event.preventDefault(); onClose(); }} onKeyDown={(event) => { if (event.key === 'Escape') { event.preventDefault(); onClose(); } }}>
      <div className="pdf-header">
        <h2 id={titleId}>{title}</h2>
        <button ref={closeButton} type="button" className="pdf-icon" title="プレビューを閉じる" aria-label="プレビューを閉じる" onClick={onClose}><X size={20} /></button>
      </div>
      {hitPages.length > 0 && <nav className="pdf-hits" aria-label="検索でヒットしたページ">
        <p>検索でヒットしたページ</p>
        <div className="pdf-hit-pages">{hitPages.map(hit => {
          const hitPage = hit.preview!.page_number!;
          return <button type="button" className="pdf-hit" key={hitPage}
            aria-label={`${hitPage}ページを表示`} aria-pressed={page === hitPage}
            title={document && hitPage > document.numPages ? 'PDFの範囲外のページです' : `${hitPage}ページを表示`}
            disabled={controlsDisabled || hitPage > (document?.numPages ?? 0)} onClick={() => setPage(hitPage)}>
            <FileText size={14} /><span>{hitPage}ページ</span>
          </button>;
        })}</div>
      </nav>}
      <div className="pdf-surface" ref={surface}>
        {error ? <div className="pdf-state" role="alert"><p>{error}</p><button type="button" className="text-button" onClick={() => setAttempt(attempt + 1)}><RotateCcw size={16} />再試行</button></div> : <>
          {outsidePdf && <p className="pdf-notice" role="status">参照ページがPDFの範囲外のため、1ページ目を表示しています。</p>}
          {(!document || rendering) && <p className="pdf-loading" role="status">{document ? 'ページを描画しています…' : 'PDFを読み込んでいます…'}</p>}
          <canvas ref={canvas} className={document && !rendering ? 'pdf-canvas' : 'pdf-canvas pdf-canvas-loading'} role="img" aria-label={`${title}、${page}ページ`} />
        </>}
      </div>
      <div className="pdf-toolbar" aria-label="PDFの操作">
        <button type="button" className="pdf-icon" title="前のページ" aria-label="前のページ" disabled={controlsDisabled || page <= 1} onClick={() => setPage(page - 1)}><ChevronLeft size={18} /></button>
        <form onSubmit={(event) => { event.preventDefault(); commitPage(); }} className="pdf-page-controls">
          <input type="number" aria-label="ページ" min={1} max={document?.numPages ?? 1} step={1} value={pageEntry} disabled={controlsDisabled} onChange={(event) => setPageEntry(event.target.value)} onBlur={commitPage} />
          <span>/ {document?.numPages ?? '-'}</span>
        </form>
        <button type="button" className="pdf-icon" title="次のページ" aria-label="次のページ" disabled={controlsDisabled || page >= (document?.numPages ?? 1)} onClick={() => setPage(page + 1)}><ChevronRight size={18} /></button>
        <span className="pdf-toolbar-divider" />
        <button type="button" className="pdf-icon" title="縮小" aria-label="縮小" disabled={controlsDisabled || zoom <= 0.5} onClick={() => setZoom(Math.max(0.5, zoom - 0.25))}><ZoomOut size={18} /></button>
        <output className="pdf-zoom">{Math.round(zoom * 100)}%</output>
        <button type="button" className="pdf-icon" title="拡大" aria-label="拡大" disabled={controlsDisabled || zoom >= 3} onClick={() => setZoom(Math.min(3, zoom + 0.25))}><ZoomIn size={18} /></button>
      </div>
    </dialog>
  );
}