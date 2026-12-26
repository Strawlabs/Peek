import { createClient } from '@supabase/supabase-js';

const supabaseUrl = import.meta.env.NEXT_PUBLIC_SUPABASE_URL;
const supabaseAnonKey = import.meta.env.NEXT_PUBLIC_SUPABASE_ANON_KEY;

if (!supabaseUrl || !supabaseAnonKey) {
  console.warn(
    'Supabase environment variables are missing. Please ensure NEXT_PUBLIC_SUPABASE_URL and NEXT_PUBLIC_SUPABASE_ANON_KEY are set.'
  );
} else {
  console.log('[Peek] Supabase client initialized with URL:', supabaseUrl);
}

/** The address hash the page opened with. Read here because the client below clears it once it has used it. */
export const openingHash = typeof window === 'undefined' ? '' : window.location.hash;

export const supabase = createClient(
  supabaseUrl || '',
  supabaseAnonKey || ''
);
