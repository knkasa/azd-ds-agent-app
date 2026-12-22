import type { SVGProps } from 'react';

type IconName = 'spark' | 'arrow' | 'book' | 'lock' | 'external' | 'plus' | 'stop' | 'check' | 'alert';

const paths: Record<IconName, string> = {
  spark: 'm12 3 2.6 6.4L21 12l-6.4 2.6L12 21l-2.6-6.4L3 12l6.4-2.6L12 3Z',
  arrow: 'M12 19V5m-6 6 6-6 6 6',
  book: 'M4 4h6a3 3 0 0 1 3 3v14a4 4 0 0 0-4-3H4V4Zm16 0h-4a3 3 0 0 0-3 3m0 14a4 4 0 0 1 4-3h3V4Z',
  lock: 'M7 10V7a5 5 0 0 1 10 0v3M5 10h14v11H5V10Zm7 4v3',
  external: 'M14 4h6v6m0-6L10 14M10 4H4v16h16v-6',
  plus: 'M12 5v14M5 12h14',
  stop: 'M6 6h12v12H6V6Z',
  check: 'm5 12 4 4L19 6',
  alert: 'M12 8v5m0 4h.01M12 3 2 21h20L12 3Z',
};

export function Icon({ name, ...props }: SVGProps<SVGSVGElement> & { name: IconName }) {
  return (
    <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" focusable="false" {...props}>
      <path d={paths[name]} />
    </svg>
  );
}