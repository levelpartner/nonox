-- The agent avatar files were renamed to face-1 ... face-8 (third-party
-- cleanup, 18 Dec 2026). Stored ids follow; any other id is left alone.
UPDATE public.agent_profiles
   SET avatar_id = 'face-' || right(avatar_id, 1)
 WHERE avatar_id ~ '^[a-z]+-[1-8]$'
   AND avatar_id NOT LIKE 'face-%';
