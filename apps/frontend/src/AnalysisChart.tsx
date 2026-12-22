import { useEffect, useRef, useState } from 'react';
import type * as Plotly from 'plotly.js';
import { getAnalysisFigure, getAnalysisImage, type AnalysisChart as Chart } from './analysisApi';
import { reportOperationFailure } from './api';

export default function AnalysisChart({ jobId, session, chart }: { jobId: string; session: string; chart: Chart }) {
  const host = useRef<HTMLDivElement>(null);
  const [image, setImage] = useState<string>();
  const [error, setError] = useState<string>();
  useEffect(() => {
    const controller = new AbortController();
    const plot = document.createElement('div');
    let renderer: typeof Plotly | undefined;
    let imageUrl: string | undefined;
    host.current?.appendChild(plot);
    setError(undefined);
    setImage(undefined);
    void (async () => {
      try {
        if (chart.kind === 'image') {
          const blob = await getAnalysisImage(jobId, session, chart, controller.signal);
          if (controller.signal.aborted) return;
          imageUrl = URL.createObjectURL(blob);
          setImage(imageUrl);
        } else {
          const [module, figure] = await Promise.all([
            import('plotly.js-strict-dist-min'),
            getAnalysisFigure(jobId, session, chart, controller.signal),
          ]);
          if (controller.signal.aborted) return;
          renderer = module.default;
          const warnings = renderer.validate(figure.data, figure.layout);
          if (warnings?.length) throw new Error('このグラフの形式は表示できません。');
          const layout = { ...figure.layout, autosize: true };
          delete layout.width;
          await renderer.newPlot(plot, figure.data, layout, {
            responsive: true, displaylogo: false, modeBarButtonsToRemove: ['toImage'],
          });
          if (controller.signal.aborted) renderer.purge(plot);
        }
      } catch (failure) {
        if (!controller.signal.aborted) {
          reportOperationFailure('ui', failure);
          setError(failure instanceof Error ? failure.message : 'グラフを表示できませんでした。');
        }
      }
    })();
    return () => {
      controller.abort();
      renderer?.purge(plot);
      plot.remove();
      if (imageUrl) URL.revokeObjectURL(imageUrl);
    };
  }, [jobId, session, chart.filename, chart.kind, chart.title]);
  return <section className="analysis-chart" aria-label={chart.title}>
    <h3>{chart.title}</h3>
    {error && <p role="alert">{error}</p>}
    {image && <img src={image} alt={chart.title} />}
    <div ref={host} />
  </section>;
}
