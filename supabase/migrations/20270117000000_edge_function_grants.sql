-- Table privileges the edge functions need under service_role.
--
-- These tables predate explicit grants and relied on Supabase's old default
-- privileges, which gave service_role everything on new tables. Projects with
-- the newer defaults (including local and CI) give it none, so:
--   * invite-user added a member but could not write their profile, so the
--     person had access and never appeared in the members list;
--   * v1-chat-completions could not look up a key and refused every one.
-- Only what the functions use is granted.
GRANT SELECT                 ON public.api_keys      TO service_role;
GRANT SELECT                 ON public.policies      TO service_role;
GRANT INSERT                 ON public.requests      TO service_role;
GRANT SELECT, INSERT, UPDATE ON public.users         TO service_role;
