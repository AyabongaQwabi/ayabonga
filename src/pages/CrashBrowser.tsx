import { useEffect } from 'react';
import { Helmet } from 'react-helmet-async';
import { SITE_NAME } from '../lib/site-config';

/**
 * Browser crash test page.
 *
 * Visiting this route runs client-side resource-exhaustion loops that hang or
 * crash the current browser tab. It is a deliberate test page for checking how
 * a browser (in particular the stock Android browser / WebView) handles a
 * runaway page. It is marked noindex/nofollow and is not linked from the nav or
 * sitemap, so it is only reached by typing or clicking the URL directly.
 *
 * Techniques are stacked so the page fires on both WebKit-era and Blink-era
 * engines:
 *   1. history.pushState flood  (the classic crashsafari approach, WebKit)
 *   2. memory exhaustion        (giant arrays, Blink / Chromium WebView)
 *   3. unbounded string growth  (extra memory pressure)
 */
export default function CrashBrowser() {
  useEffect(() => {
    // 1) history.pushState flood.
    try {
      let i = 0;
      setInterval(() => {
        for (let n = 0; n < 5000; n++) {
          history.pushState({}, '', 'crash' + i++);
        }
      }, 0);
    } catch {
      /* ignore */
    }

    // 2) Memory exhaustion via large arrays.
    try {
      const hog: unknown[] = [];
      setInterval(() => {
        for (let n = 0; n < 50; n++) {
          hog.push(new Array(1e7).fill('x'));
        }
      }, 0);
    } catch {
      /* ignore */
    }

    // 3) Unbounded string growth.
    try {
      let s = 'x';
      setInterval(() => {
        s += s;
      }, 0);
    } catch {
      /* ignore */
    }
  }, []);

  return (
    <div className="min-h-screen flex items-center justify-center bg-background text-foreground font-sans px-6">
      <Helmet>
        <title>{`Browser crash test | ${SITE_NAME}`}</title>
        <meta
          name="description"
          content="A deliberate browser crash test page. Visiting it will hang or crash the tab."
        />
        <meta name="robots" content="noindex, nofollow" />
      </Helmet>
      <main id="main-content" className="max-w-md text-center">
        <h1 className="text-2xl font-semibold mb-3">Crashing the browser</h1>
        <p className="text-muted-foreground leading-relaxed">
          This is a test page. It is running resource-exhaustion loops right now.
          If you can still read this, your browser is holding up. Give it a
          moment, or close the tab to stop it.
        </p>
      </main>
    </div>
  );
}
