import { Component, type ReactNode } from 'react';
import { createReferenceId, reportClientError } from './clientErrors';

export class ErrorBoundary extends Component<{ children: ReactNode; report?: boolean }, { reference: string | null }> {
  state: { reference: string | null } = { reference: null };

  static getDerivedStateFromError() {
    return { reference: createReferenceId() };
  }

  componentDidCatch(error: unknown) {
    if (this.props.report === false) return;
    const reference = reportClientError('ui_crash', 'ui', undefined, error, this.state.reference!);
    if (reference !== this.state.reference) this.setState({ reference });
  }

  render() {
    if (!this.state.reference) return this.props.children;
    return <main className="recovery-screen" lang="ja">
      <section role="alert" aria-labelledby="recovery-heading">
        <h1 id="recovery-heading">画面を表示できませんでした</h1>
        <p>もう一度お試しください。解決しない場合は、参照IDを管理者にお伝えください。</p>
        <p>参照ID: <code>{this.state.reference}</code></p>
        <p>再試行や再読み込みを行うと、入力中の内容や会話の表示は失われます。</p>
        <button type="button" className="text-button" onClick={() => this.setState({ reference: null })}>再試行</button>
        <button type="button" className="text-button" onClick={() => window.location.reload()}>画面を再読み込み</button>
      </section>
    </main>;
  }
}
