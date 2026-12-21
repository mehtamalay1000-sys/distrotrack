import { createContext, useContext, useEffect, useState, useCallback, type ReactNode } from 'react';
import type { Session, User } from '@supabase/supabase-js';
import { supabase, activeSupabaseUrl, activeSupabaseAnonKey } from '@/lib/supabase';
import { queryClient } from '@/app/queryClient';
import type { Profile, UserRole, Worker, PinUser } from '@/lib/database.types';

interface AuthState {
  session: Session | null;
  user: User | null;
  profile: Profile | null;
  role: UserRole;
  loading: boolean;
  isMockSession: boolean;
  isMaster: boolean;
  // Legacy methods (kept for compatibility)
  signIn: (email: string, password: string) => Promise<{ error: string | null }>;
  signUp: (email: string, password: string, fullName: string) => Promise<{ error: string | null }>;
  // PIN-based auth
  signInWithPin: (userId: string, pin: string, role: UserRole) => Promise<{ error: string | null }>;
  issueSafeDeleteReauthToken: (picklistId: string, pin: string) => Promise<{ token: string | null; error: string | null }>;
  getAvailableWorkers: () => Promise<Pick<Worker, 'id' | 'name' | 'phone'>[]>;
  getAvailableAdmins: () => Promise<Pick<PinUser, 'id' | 'name' | 'phone'>[]>;
  signOut: () => Promise<void>;
}

const AuthContext = createContext<AuthState | null>(null);

/**
 * Fire-and-forget audit event logger.
 * NEVER pass passwords, tokens, PINs, or any secret as `detail`.
 */
async function logEvent(
  userId: string | null,
  userName: string | null,
  role: string | null,
  module: string,
  action: string,
  status: 'success' | 'failure' | 'warning' = 'success',
  detail?: string
) {
  try {
    await supabase.rpc('log_system_event', {
      p_user_id: userId ?? '',
      p_user_name: userName ?? '',
      p_role: role ?? '',
      p_module: module,
      p_action: action,
      p_status: status,
      p_detail: detail ?? null,
    });
  } catch {
    // Audit failures are always silently swallowed — never surface to UI
  }
}

/**
 * Resolves the server-trusted Profile associated with the authenticated Supabase user.
 * Fails closed if the profile does not exist or database query fails.
 */
async function fetchProfileForUser(user: User): Promise<Profile | null> {
  try {
    const { data, error } = await supabase
      .from('profiles')
      .select('*')
      .eq('id', user.id)
      .single();

    if (error || !data) {
      console.error('Failed to resolve server-trusted profile for authenticated identity:', error?.message);
      return null;
    }
    return data as Profile;
  } catch (err) {
    console.error('Exception resolving profile:', err);
    return null;
  }
}

export function AuthProvider({ children }: { children: ReactNode }) {
  const [session, setSession] = useState<Session | null>(null);
  const [profile, setProfile] = useState<Profile | null>(null);
  const [loading, setLoading] = useState(true);

  // Restore authentic Supabase session on mount and subscribe to auth state changes
  useEffect(() => {
    let mounted = true;
    // Guard: prevent onAuthStateChange from double-resolving the initial SIGNED_IN
    // event that Supabase fires when restoring a persisted session (same session
    // that getSession() already resolved). Without this, both paths call
    // fetchProfileForUser concurrently, causing two renders and visual flicker.
    let sessionInitialized = false;

    // 1. Restore authentic Supabase session
    supabase.auth
      .getSession()
      .then(async ({ data: { session: existingSession } }) => {
        if (!mounted) return;
        if (existingSession?.user) {
          const prof = await fetchProfileForUser(existingSession.user);
          if (mounted) {
            if (prof) {
              setSession(existingSession);
              setProfile(prof);
            } else {
              // Fail closed: authenticated user without valid profile is signed out
              await supabase.auth.signOut();
              setSession(null);
              setProfile(null);
            }
          }
        } else {
          setSession(null);
          setProfile(null);
        }
        if (mounted) {
          sessionInitialized = true;
          setLoading(false);
        }
      })
      .catch((err) => {
        console.error('Error restoring session:', err);
        if (mounted) {
          sessionInitialized = true;
          setSession(null);
          setProfile(null);
          setLoading(false);
        }
      });

    // 2. Subscribe to auth state transitions
    const {
      data: { subscription },
    } = supabase.auth.onAuthStateChange(async (event, newSession) => {
      if (!mounted) return;

      if (event === 'SIGNED_OUT' || !newSession?.user) {
        // Clear ALL React Query cache on sign-out to prevent previous user's
        // business data from leaking to the next user/role that logs in.
        queryClient.clear();
        setSession(null);
        setProfile(null);
        setLoading(false);
        return;
      }

      if (event === 'SIGNED_IN' || event === 'TOKEN_REFRESHED' || event === 'USER_UPDATED') {
        // Skip the initial SIGNED_IN that Supabase fires when restoring a
        // persisted session — getSession() above has already handled it.
        // Only process SIGNED_IN events that occur AFTER initialization
        // (e.g., explicit login calls that set session via signInWithPin).
        if (event === 'SIGNED_IN' && !sessionInitialized) {
          return;
        }
        const prof = await fetchProfileForUser(newSession.user);
        if (mounted) {
          if (prof) {
            setSession(newSession);
            setProfile(prof);
          } else {
            await supabase.auth.signOut();
            setSession(null);
            setProfile(null);
          }
          setLoading(false);
        }
      }
    });

    return () => {
      mounted = false;
      subscription.unsubscribe();
    };
  }, []);

  // ── PIN-based login ────────────────────────────────────────────

  const signInWithPin = useCallback(
    async (userId: string, pin: string, role: UserRole): Promise<{ error: string | null }> => {
      try {
        const cleanPin = String(pin ?? '').trim();
        if (!cleanPin) {
          return { error: 'Please enter your PIN.' };
        }

        // ── 0. RATE-LIMITED EDGE FUNCTION GATEWAY (071 staging compatibility) ──
        if (activeSupabaseUrl && activeSupabaseAnonKey) {
          try {
            const fnResp = await fetch(`${activeSupabaseUrl}/functions/v1/pin-login`, {
              method: 'POST',
              headers: {
                apikey: activeSupabaseAnonKey,
                Authorization: `Bearer ${activeSupabaseAnonKey}`,
                'Content-Type': 'application/json',
              },
              body: JSON.stringify({ role, actorId: userId, pin: cleanPin }),
            });

            if (fnResp.status !== 404) {
              const fnBody = (await fnResp.json().catch(() => ({}))) as {
                session?: { access_token?: string; refresh_token?: string };
                user?: User;
                error?: string;
              };
              if (!fnResp.ok || !fnBody?.session?.access_token || !fnBody?.session?.refresh_token) {
                return { error: fnBody?.error || 'Incorrect PIN. Please try again.' };
              }
              const { data: setData, error: setErr } = await supabase.auth.setSession({
                access_token: fnBody.session.access_token,
                refresh_token: fnBody.session.refresh_token,
              });
              if (setErr) {
                return { error: setErr.message };
              }
              const activeSession = setData.session ?? (fnBody.session as Session);
              const activeUser = setData.user ?? fnBody.user;
              if (!activeUser) {
                await supabase.auth.signOut();
                return { error: 'Authentication failed.' };
              }
              const prof = await fetchProfileForUser(activeUser);
              if (!prof) {
                await supabase.auth.signOut();
                return { error: 'Account is disabled or profile authorization failed.' };
              }
              setSession(activeSession);
              setProfile(prof);
              return { error: null };
            }
          } catch {
            // Only fall through if Edge Function endpoint is absent (069 production baseline)
          }
        }

        // ── 1. MASTER LOGIN (069 fallback) ──────────────────────────
        // Authenticates against GoTrue with Master credentials + rate limit check
        if (role === 'master') {
          const { error: rateErr } = await supabase.rpc('check_pin_rate_limit', {
            p_identifier: 'master',
            p_max_attempts: 5,
            p_window: '15 minutes',
          });
          if (rateErr) {
            return { error: rateErr.message };
          }

          const { data: authData, error: authError } = await supabase.auth.signInWithPassword({
            email: 'master@distrotrack.local',
            password: cleanPin,
          });

          if (authError || !authData.session || !authData.user) {
            void supabase.rpc('record_pin_attempt', { p_identifier: 'master', p_actor_type: 'master', p_success: false });
            void logEvent('master-001', 'Master Administrator', 'master', 'auth', 'failed_login', 'failure', 'Incorrect Master PIN');
            return { error: 'Incorrect Master PIN. Please try again.' };
          }

          const prof = await fetchProfileForUser(authData.user);
          if (!prof || prof.role !== 'master') {
            await supabase.auth.signOut();
            void supabase.rpc('record_pin_attempt', { p_identifier: 'master', p_actor_type: 'master', p_success: false });
            return { error: 'Master profile authorization failed. Contact system administrator.' };
          }

          void supabase.rpc('record_pin_attempt', { p_identifier: 'master', p_actor_type: 'master', p_success: true });
          setSession(authData.session);
          setProfile(prof);
          void logEvent(authData.user.id, prof.full_name, 'master', 'auth', 'login', 'success', 'Master authenticated via Supabase Auth');
          return { error: null };
        }

        // ── 2. ADMIN LOGIN ──────────────────────────────────────────
        // Authenticates against GoTrue with Admin credentials + PIN rate limit.
        // Also checks Master PIN if Master oversight is invoked on the Admin screen.
        if (role === 'owner') {
          const adminIdentifier = `admin:${userId}`;
          const { error: rateErr } = await supabase.rpc('check_pin_rate_limit', {
            p_identifier: adminIdentifier,
            p_max_attempts: 5,
            p_window: '15 minutes',
          });
          if (rateErr) {
            return { error: rateErr.message };
          }

          const adminEmail = `admin.${userId}@distrotrack.local`;
          const { data: authData, error: authError } = await supabase.auth.signInWithPassword({
            email: adminEmail,
            password: cleanPin,
          });

          if (!authError && authData.session && authData.user) {
            const prof = await fetchProfileForUser(authData.user);
            if (!prof || prof.role !== 'owner') {
              await supabase.auth.signOut();
              void supabase.rpc('record_pin_attempt', { p_identifier: adminIdentifier, p_actor_type: 'admin', p_success: false });
              return { error: 'Admin profile authorization failed.' };
            }
            void supabase.rpc('record_pin_attempt', { p_identifier: adminIdentifier, p_actor_type: 'admin', p_success: true });
            setSession(authData.session);
            setProfile(prof);
            void logEvent(authData.user.id, prof.full_name, 'owner', 'auth', 'login', 'success', 'Admin authenticated via Supabase Auth');
            return { error: null };
          }

          // If Admin PIN didn't match, check if Master PIN was used on Admin screen
          const { data: masterData, error: masterError } = await supabase.auth.signInWithPassword({
            email: 'master@distrotrack.local',
            password: cleanPin,
          });

          if (!masterError && masterData.session && masterData.user) {
            const prof = await fetchProfileForUser(masterData.user);
            if (!prof || prof.role !== 'master') {
              await supabase.auth.signOut();
              void supabase.rpc('record_pin_attempt', { p_identifier: adminIdentifier, p_actor_type: 'admin', p_success: false });
              return { error: 'Master profile authorization failed.' };
            }
            void supabase.rpc('record_pin_attempt', { p_identifier: adminIdentifier, p_actor_type: 'admin', p_success: true });
            setSession(masterData.session);
            setProfile(prof);
            void logEvent(masterData.user.id, prof.full_name, 'master', 'auth', 'login', 'success', 'Master authenticated via Admin screen');
            return { error: null };
          }

          void supabase.rpc('record_pin_attempt', { p_identifier: adminIdentifier, p_actor_type: 'admin', p_success: false });
          void logEvent(userId, 'Unknown Admin', 'owner', 'auth', 'failed_login', 'failure', 'Incorrect Admin PIN');
          return { error: 'Incorrect PIN. Please try again.' };
        }

        // ── 3. WORKER / SALESMAN LOGIN ──────────────────────────────
        // Server-side authentication via GoTrue + PIN rate limiting.
        if (role === 'worker') {
          const workerIdentifier = `worker:${userId}`;
          const { error: rateErr } = await supabase.rpc('check_pin_rate_limit', {
            p_identifier: workerIdentifier,
            p_max_attempts: 5,
            p_window: '15 minutes',
          });
          if (rateErr) {
            return { error: rateErr.message };
          }

          const workerEmail = `worker.${userId}@distrotrack.local`;
          const { data: authData, error: authError } = await supabase.auth.signInWithPassword({
            email: workerEmail,
            password: cleanPin,
          });

          if (authError || !authData.session || !authData.user) {
            void supabase.rpc('record_pin_attempt', { p_identifier: workerIdentifier, p_actor_type: 'worker', p_success: false });
            void logEvent(userId, 'Unknown Worker', 'worker', 'auth', 'failed_login', 'failure', 'Incorrect Worker PIN');
            return { error: 'Incorrect PIN. Please try again.' };
          }

          const prof = await fetchProfileForUser(authData.user);
          if (!prof || prof.role !== 'worker') {
            await supabase.auth.signOut();
            void supabase.rpc('record_pin_attempt', { p_identifier: workerIdentifier, p_actor_type: 'worker', p_success: false });
            return { error: 'Worker profile authorization failed.' };
          }

          void supabase.rpc('record_pin_attempt', { p_identifier: workerIdentifier, p_actor_type: 'worker', p_success: true });
          setSession(authData.session);
          setProfile(prof);
          void logEvent(authData.user.id, prof.full_name, 'worker', 'auth', 'login', 'success', 'Worker authenticated via Supabase Auth');
          return { error: null };
        }

        return { error: 'Invalid login role specified.' };
      } catch (err) {
        console.error('signInWithPin exception:', err);
        return { error: 'Connection error. Please check your network.' };
      }
    },
    []
  );

  // ── Fetch available users via anon-safe directory RPC (never exposes PINs/PII) ─

  const getAvailableWorkers = useCallback(async (): Promise<Pick<Worker, 'id' | 'name' | 'phone'>[]> => {
    const { data, error } = await supabase.rpc('get_login_directory', { p_role: 'worker' });
    if (error) {
      throw new Error(`Unable to fetch worker login directory: ${error.message}`);
    }

    const seen = new Set<string>();
    const uniqueWorkers: Pick<Worker, 'id' | 'name' | 'phone'>[] = [];
    for (const w of ((data || []) as Array<{ id: string; name: string }>)) {
      const key = String(w.name || '').toLowerCase().trim();
      if (!seen.has(key)) {
        seen.add(key);
        uniqueWorkers.push({ id: w.id, name: w.name, phone: null });
      }
    }
    return uniqueWorkers;
  }, []);

  const getAvailableAdmins = useCallback(async (): Promise<Pick<PinUser, 'id' | 'name' | 'phone'>[]> => {
    const { data, error } = await supabase.rpc('get_login_directory', { p_role: 'owner' });
    if (error) {
      throw new Error(`Unable to fetch admin login directory: ${error.message}`);
    }

    const seen = new Set<string>();
    const uniqueAdmins: Pick<PinUser, 'id' | 'name' | 'phone'>[] = [];
    for (const a of ((data || []) as Array<{ id: string; name: string }>)) {
      const key = String(a.name || '').toLowerCase().trim();
      if (!seen.has(key)) {
        seen.add(key);
        uniqueAdmins.push({ id: a.id, name: a.name, phone: null });
      }
    }
    return uniqueAdmins;
  }, []);

  // ── Legacy email/password methods ──────────────────────────────

  const signIn = async (email: string, password: string) => {
    try {
      const { error } = await supabase.auth.signInWithPassword({ email, password });
      return { error: error?.message ?? null };
    } catch {
      return { error: 'Connection error.' };
    }
  };

  const signUp = async (email: string, password: string, fullName: string) => {
    try {
      const { error } = await supabase.auth.signUp({
        email,
        password,
        options: { data: { full_name: fullName } },
      });
      return { error: error?.message ?? null };
    } catch {
      return { error: 'Connection error.' };
    }
  };

  const issueSafeDeleteReauthToken = useCallback(
    async (picklistId: string, pin: string): Promise<{ token: string | null; error: string | null }> => {
      const cleanPin = String(pin ?? '').trim();
      if (!cleanPin) {
        return { token: null, error: 'Please enter your Admin/Master PIN.' };
      }
      if (!profile || (profile.role !== 'owner' && profile.role !== 'master')) {
        return { token: null, error: 'Only Admin or Master may authorize this action.' };
      }

      const actorId = profile.pin_user_id || profile.id;

      // 1. Try rate-limited Edge Function gateway (071 staging) via raw fetch so active session is NEVER replaced
      if (activeSupabaseUrl && activeSupabaseAnonKey) {
        try {
          const fnResp = await fetch(`${activeSupabaseUrl}/functions/v1/pin-login`, {
            method: 'POST',
            headers: {
              apikey: activeSupabaseAnonKey,
              Authorization: `Bearer ${activeSupabaseAnonKey}`,
              'Content-Type': 'application/json',
            },
            body: JSON.stringify({ role: profile.role, actorId, pin: cleanPin }),
          });

          if (fnResp.status !== 404) {
            const fnBody = (await fnResp.json().catch(() => ({}))) as {
              session?: { access_token?: string };
              error?: string;
            };
            if (!fnResp.ok || !fnBody?.session?.access_token) {
              return { token: null, error: fnBody?.error || 'PIN verification failed.' };
            }

            // Mint single-use DB re-auth token bound to the pin-login audit row (p_via_gateway=true)
            const rpcResp = await fetch(`${activeSupabaseUrl}/rest/v1/rpc/issue_safe_delete_reauth_token`, {
              method: 'POST',
              headers: {
                apikey: activeSupabaseAnonKey,
                Authorization: `Bearer ${fnBody.session.access_token}`,
                'Content-Type': 'application/json',
              },
              body: JSON.stringify({ p_picklist_id: picklistId, p_pin: null, p_via_gateway: true }),
            });
            const rpcData = (await rpcResp.json().catch(() => null)) as {
              ok?: boolean;
              token?: string;
              error?: string;
              message?: string;
            } | null;
            if (!rpcResp.ok || !rpcData?.ok || !rpcData.token) {
              return { token: null, error: rpcData?.error || rpcData?.message || 'Failed to issue server re-auth token.' };
            }
            return { token: rpcData.token, error: null };
          }
        } catch {
          // Network/unreachable check only when Edge Function endpoint is absent; auth errors above already returned
        }
      }

      // 2. 069 production baseline: server-side PIN verification & single-use token issuance in PostgreSQL
      const { data, error } = await (supabase.rpc as any)('issue_safe_delete_reauth_token', {
        p_picklist_id: picklistId,
        p_pin: cleanPin,
        p_via_gateway: false,
      });

      const res = data as { ok?: boolean; token?: string; error?: string } | null;
      if (error || !res?.ok || !res.token) {
        return { token: null, error: error?.message || res?.error || 'Incorrect PIN. Please try again.' };
      }
      return { token: res.token, error: null };
    },
    [profile]
  );

  // ── Sign out ───────────────────────────────────────────────────

  const signOut = async () => {
    if (session?.user && profile) {
      void logEvent(session.user.id, profile.full_name, profile.role, 'auth', 'logout', 'success', 'User signed out');
    }

    // Clear ALL React Query cache before signing out so the next user/role
    // cannot see cached business data from the previous session.
    queryClient.clear();

    try {
      await supabase.auth.signOut();
    } catch (err) {
      console.error('Error during signOut:', err);
    }
    setSession(null);
    setProfile(null);
  };

  const currentRole: UserRole = (profile?.role as UserRole) ?? 'owner';

  return (
    <AuthContext.Provider
      value={{
        session,
        user: session?.user ?? null,
        profile,
        role: currentRole,
        loading,
        isMockSession: false,
        isMaster: currentRole === 'master',
        signIn,
        signUp,
        signInWithPin,
        issueSafeDeleteReauthToken,
        getAvailableWorkers,
        getAvailableAdmins,
        signOut,
      }}
    >
      {children}
    </AuthContext.Provider>
  );
}

export function useAuth(): AuthState {
  const ctx = useContext(AuthContext);
  if (!ctx) throw new Error('useAuth must be used inside AuthProvider');
  return ctx;
}
