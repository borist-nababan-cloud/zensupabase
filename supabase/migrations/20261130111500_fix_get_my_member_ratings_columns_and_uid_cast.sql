-- ==============================================================================
-- Migration: Fix public.get_my_member_ratings() column names & user_uid cast
-- Description:
--   Resolves HTTP 400 (PostgreSQL 42703 / 42883) when ActivityPage invokes
--   rpc('get_my_member_ratings'):
--     1. `web_guest_rating_submissions.user_uid` is TEXT, so compare `v_uid::TEXT`.
--     2. Map actual table columns (`outlet_rate`, `tr_rate`, `room_rate`,
--        `outlet_tags`/`tr_tags`/`room_tags`, `outlet_notes`/`tr_notes`/`room_notes`)
--        to the existing RPC return contract expected by `membersapp`.
--     3. Add partial index on `(user_uid, created_at DESC)` for fast lookups.
-- ==============================================================================

CREATE INDEX IF NOT EXISTS idx_web_guest_rating_sub_user_uid
    ON public.web_guest_rating_submissions (user_uid, created_at DESC)
    WHERE user_uid IS NOT NULL;

CREATE OR REPLACE FUNCTION public.get_my_member_ratings(p_limit INT DEFAULT 20)
RETURNS TABLE (
    uid UUID,
    ratingcode TEXT,
    kode_outlet TEXT,
    name_outlet TEXT,
    rate_outlet SMALLINT,
    rate_therapist SMALLINT,
    rate_room SMALLINT,
    avg_rate NUMERIC,
    quick_tags TEXT[],
    notes TEXT,
    created_at TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_uid UUID;
BEGIN
    v_uid := auth.uid();
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: authentication required' USING ERRCODE = '42501';
    END IF;

    RETURN QUERY
    SELECT
        r.uid,
        r.ratingcode,
        r.kode_outlet,
        COALESCE(o.name_outlet, r.kode_outlet)::TEXT AS name_outlet,
        r.outlet_rate AS rate_outlet,
        r.tr_rate AS rate_therapist,
        r.room_rate AS rate_room,
        r.avg_rate::NUMERIC AS avg_rate,
        ARRAY(
            SELECT DISTINCT t
            FROM unnest(
                COALESCE(r.outlet_tags, '{}'::TEXT[])
                || COALESCE(r.tr_tags, '{}'::TEXT[])
                || COALESCE(r.room_tags, '{}'::TEXT[])
            ) AS t
            WHERE NULLIF(btrim(t), '') IS NOT NULL
        ) AS quick_tags,
        NULLIF(
            concat_ws(
                ' • ',
                NULLIF(btrim(r.outlet_notes), ''),
                NULLIF(btrim(r.tr_notes), ''),
                NULLIF(btrim(r.room_notes), '')
            ),
            ''
        )::TEXT AS notes,
        r.created_at
    FROM public.web_guest_rating_submissions r
    LEFT JOIN public.master_outlet o ON o.kode_outlet = r.kode_outlet
    WHERE r.user_uid = v_uid::TEXT
    ORDER BY r.created_at DESC
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 20), 1), 100);
END;
$$;

REVOKE ALL ON FUNCTION public.get_my_member_ratings(INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_member_ratings(INT) TO authenticated, service_role;
