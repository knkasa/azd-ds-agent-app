import React, { lazy, Suspense } from 'react';
import ReactDOM from 'react-dom/client';
import App from './AnalysisApp';
import { ErrorBoundary } from './ErrorBoundary';
import { installGlobalErrorReporting } from './clientErrors';
import './styles.css';

const DiagnosticsDashboard = lazy(() => import('./DiagnosticsDashboard'));
const diagnosticsPage = /^\/diagnostics\/?$/.test(window.location.pathname);
if (!diagnosticsPage) installGlobalErrorReporting();

ReactDOM.createRoot(document.getElementById('root')!).render(
  <React.StrictMode>
    <ErrorBoundary report={!diagnosticsPage}>{diagnosticsPage
      ? <Suspense fallback={<p role="status">診断画面を読み込んでいます...</p>}><DiagnosticsDashboard /></Suspense>
      : <App />}</ErrorBoundary>
  </React.StrictMode>,
);