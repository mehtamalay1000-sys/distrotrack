import { createClient } from '@supabase/supabase-js';

const metaEnv = typeof import.meta !== 'undefined' && (import.meta as any).env ? (import.meta as any).env : {};
const procEnv = typeof process !== 'undefined' ? process.env : {};

if ((!procEnv.VITE_SUPABASE_URL || !procEnv.VITE_SUPABASE_ANON_KEY) && typeof process !== 'undefined' && typeof process.loadEnvFile === 'function') {
  const isStagingNode =
    procEnv.MODE === 'staging' ||
    procEnv.VITE_APP_ENV === 'staging' ||
    procEnv.NODE_ENV === 'staging';
  try {
    process.loadEnvFile(isStagingNode ? '.env.staging' : '.env');
  } catch {
    // ignore missing env file
  }
}

const supabaseUrl = (metaEnv?.VITE_SUPABASE_URL || (typeof process !== 'undefined' ? process.env?.VITE_SUPABASE_URL : '') || '') as string;
const supabaseAnonKey = (metaEnv?.VITE_SUPABASE_ANON_KEY || (typeof process !== 'undefined' ? process.env?.VITE_SUPABASE_ANON_KEY : '') || '') as string;

export const activeSupabaseUrl = supabaseUrl;
export const activeSupabaseAnonKey = supabaseAnonKey;
export const activeSupabaseProjectRef = (() => {
  const m = supabaseUrl.match(/^https:\/\/([a-z0-9-]+)\.supabase\.co/i);
  return m ? m[1] : '';
})();
export const activeAppMode = (metaEnv?.MODE || (typeof process !== 'undefined' ? process.env?.MODE || process.env?.NODE_ENV : '') || 'development') as string;

export const isSupabaseConfigured = Boolean(
  supabaseUrl &&
  supabaseAnonKey &&
  !supabaseUrl.includes('placeholder') &&
  supabaseAnonKey !== 'placeholder-key'
);

if (!isSupabaseConfigured) {
  console.warn(
    `[SUPABASE] Credentials not configured for mode="${activeAppMode}". Set VITE_SUPABASE_URL and VITE_SUPABASE_ANON_KEY.`
  );
} else if (typeof console !== 'undefined') {
  console.info(`[SUPABASE] Connected (mode="${activeAppMode}", project="${activeSupabaseProjectRef || supabaseUrl}")`);
}

// Fast return 400 response when credentials are not configured to avoid DNS/timeout delays and PostgREST retries
const offlineFetch = () => Promise.resolve(new Response(JSON.stringify({ message: 'Supabase credentials not configured' }), {
  status: 400,
  headers: { 'Content-Type': 'application/json' }
}));

// Initialize Supabase client
// eslint-disable-next-line @typescript-eslint/no-explicit-any
export const supabase = createClient<any>(
  supabaseUrl || 'https://placeholder.supabase.co',
  supabaseAnonKey || 'placeholder-key',
  !isSupabaseConfigured ? { global: { fetch: offlineFetch } } : undefined
);

/**
 * Isolated check for Development Mock Mode.
 * IN STAGING / PRODUCTION / LIVE SUPABASE MODE, THIS IS ALWAYS FALSE unless explicitly forced.
 * Mock fallback is NEVER inferred from empty query results or API errors.
 */
export function isMockMode(): boolean {
  if (typeof window !== 'undefined' && (window as any).__DISTROTRACK_FORCE_MOCK__ !== undefined) {
    return Boolean((window as any).__DISTROTRACK_FORCE_MOCK__);
  }
  const explicitMock =
    metaEnv?.VITE_USE_MOCK === 'true' ||
    (typeof process !== 'undefined' && process.env?.VITE_USE_MOCK === 'true');
  return explicitMock || !isSupabaseConfigured;
}
