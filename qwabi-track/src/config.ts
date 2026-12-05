// Edit these for your environment. In a production build, inject them at build
// time instead of committing real values.

// Supabase project that hosts the Qwabi Track schema (ayabonga/supabase).
// Used only for owner auth + enrolment (the owner is signed in for those).
export const SUPABASE_URL = 'http://10.0.2.2:54321';
export const SUPABASE_ANON_KEY = 'replace-with-anon-key';

// The Next.js dashboard. The phone posts all telemetry here, never to Supabase
// directly. 10.0.2.2 is the host machine from the Android emulator; on a real
// device use the dashboard's LAN IP or deployed URL.
export const DASHBOARD_BASE_URL = 'http://10.0.2.2:3000';

// Shared client key the dashboard checks (QWABI_APP_KEY there).
export const APP_KEY = 'replace-with-app-key';

// Bump when the consent copy changes; stored with each enrolment.
export const CONSENT_VERSION = 'v1';
