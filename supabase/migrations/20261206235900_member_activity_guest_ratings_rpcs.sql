-- ==============================================================================
-- MIGRATION: 20261206235900_member_activity_guest_ratings_rpcs.sql
-- Description:
--   1. Add partial composite index on ot_pos_guest_rating(user_uid, created_at DESC)
--      for fast member pending-visit lookups.
--   2. Create RPC public.get_member_pending_rating_count() for lightweight
--      BottomNav badge indicator (capped at 10).
--   3. Create RPC public.get_member_guest_ratings_activity(p_limit INT DEFAULT 10)
--      returning up to 10 pending visits (from ot_pos_guest_rating without
--      submission) and up to 10 submitted read-only ratings (from
--      web_guest_rating_submissions), matching both auth.uid()::TEXT and
--      web_members.member_code while strictly hiding therapist namakaryawan,
--      id_payment, and trans_id.
--   4. Upgrade public.get_my_member_ratings(p_limit INT DEFAULT 10) to match
--      both auth.uid()::TEXT and web_members.member_code via UNION.
-- ==============================================================================

SET ROLE postgres;

-- 1. Performance index on ot_pos_guest_rating
CREATE INDEX IF NOT EXISTS idx_ot_pos_guest_rating_user_created
    ON public.ot_pos_guest_rating (user_uid, created_at DESC)
    WHERE user_uid IS NOT NULL;

-- 2. RPC 1: Lightweight scalar count of pending visits (max 10)
CREATE OR REPLACE FUNCTION public.get_member_pending_rating_count()
RETURNS INT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_uid UUID;
    v_member_code TEXT;
    v_owner_keys TEXT[];
    v_count INT := 0;
BEGIN
    v_uid := auth.uid();
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: authentication required' USING ERRCODE = '42501';
    END IF;

    SELECT NULLIF(btrim(COALESCE(m.member_code, '')), '')
    INTO v_member_code
    FROM public.web_members m
    WHERE m.auth_user_id = v_uid
    LIMIT 1;

    v_owner_keys := ARRAY[v_uid::TEXT];
    IF v_member_code IS NOT NULL THEN
        v_owner_keys := array_append(v_owner_keys, v_member_code);
    END IF;

    SELECT COUNT(*)::INT
    INTO v_count
    FROM (
        SELECT 1
        FROM public.ot_pos_guest_rating r
        WHERE r.user_uid = ANY(v_owner_keys)
          AND NOT EXISTS (
              SELECT 1
              FROM public.web_guest_rating_submissions s
              WHERE s.ratingcode = r.ratingcode
          )
        LIMIT 10
    ) sub;

    RETURN COALESCE(v_count, 0);
END;
$$;

REVOKE ALL ON FUNCTION public.get_member_pending_rating_count() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_member_pending_rating_count() TO authenticated, service_role;

-- 3. RPC 2: Full Activity Visit Ratings (max 10 pending + max 10 rated)
CREATE OR REPLACE FUNCTION public.get_member_guest_ratings_activity(p_limit INT DEFAULT 10)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_uid UUID;
    v_member_code TEXT;
    v_owner_keys TEXT[];
    v_limit INT;
    v_pending_count INT := 0;
    v_pending JSONB := '[]'::jsonb;
    v_rated JSONB := '[]'::jsonb;
BEGIN
    v_uid := auth.uid();
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: authentication required' USING ERRCODE = '42501';
    END IF;

    v_limit := LEAST(GREATEST(COALESCE(p_limit, 10), 1), 10);

    SELECT NULLIF(btrim(COALESCE(m.member_code, '')), '')
    INTO v_member_code
    FROM public.web_members m
    WHERE m.auth_user_id = v_uid
    LIMIT 1;

    v_owner_keys := ARRAY[v_uid::TEXT];
    IF v_member_code IS NOT NULL THEN
        v_owner_keys := array_append(v_owner_keys, v_member_code);
    END IF;

    SELECT COUNT(*)::INT
    INTO v_pending_count
    FROM (
        SELECT 1
        FROM public.ot_pos_guest_rating r
        WHERE r.user_uid = ANY(v_owner_keys)
          AND NOT EXISTS (
              SELECT 1
              FROM public.web_guest_rating_submissions s
              WHERE s.ratingcode = r.ratingcode
          )
        LIMIT 10
    ) sub_cnt;

    -- Pending visits (not yet in web_guest_rating_submissions)
    SELECT COALESCE(
        jsonb_agg(p_row.item ORDER BY p_row.sort_date DESC, p_row.sort_created DESC),
        '[]'::jsonb
    )
    INTO v_pending
    FROM (
        SELECT
            COALESCE(r.tanggal, (r.created_at AT TIME ZONE 'Asia/Jakarta')::date) AS sort_date,
            r.created_at AS sort_created,
            jsonb_build_object(
                'uid', r.uid,
                'ratingcode', r.ratingcode,
                'tanggal', COALESCE(r.tanggal, (r.created_at AT TIME ZONE 'Asia/Jakarta')::date),
                'created_at', r.created_at,
                'outlet', jsonb_build_object(
                    'kode_outlet', r.kode_outlet,
                    'name_outlet', COALESCE(o.name_outlet, r.kode_outlet, 'Zen Family Spa'),
                    'alamat', o.alamat,
                    'city', o.city
                ),
                'therapist', CASE
                    WHEN NULLIF(btrim(COALESCE(k.kodekaryawan, r.kodekaryawan, '')), '') IS NOT NULL
                         OR NULLIF(btrim(COALESCE(k.idkaryawan, '')), '') IS NOT NULL THEN
                        jsonb_build_object(
                            'kodekaryawan', NULLIF(btrim(COALESCE(k.kodekaryawan, r.kodekaryawan, '')), ''),
                            'idkaryawan', NULLIF(btrim(COALESCE(k.idkaryawan, '')), ''),
                            'departemen', k.departemen,
                            'photo_url', k.foto_url
                        )
                    ELSE NULL
                END,
                'room', CASE
                    WHEN NULLIF(btrim(COALESCE(rm_clean.room_id, '')), '') IS NOT NULL THEN
                        jsonb_build_object(
                            'room_id', rm_clean.room_id,
                            'jenis_jasa', rm.jenis_jasa,
                            'room_gender', rm.room_gender,
                            'keterangan', rm.keterangan
                        )
                    ELSE NULL
                END
            ) AS item
        FROM public.ot_pos_guest_rating r
        LEFT JOIN public.master_outlet o
            ON o.kode_outlet = r.kode_outlet
        LEFT JOIN public.ot_hrd_karyawan_info k
            ON k.kodekaryawan = r.kodekaryawan
        LEFT JOIN LATERAL (
            SELECT rm_in.room_id, rm_in.jenis_jasa, rm_in.room_gender, rm_in.keterangan
            FROM public.ot_master_room rm_in
            WHERE rm_in.kode_outlet = r.kode_outlet
              AND (
                  rm_in.room_id = r.room_id
                  OR rm_in.room_id = r.kode_outlet || '.' || r.room_id
              )
            ORDER BY CASE WHEN rm_in.room_id = r.room_id THEN 0 ELSE 1 END
            LIMIT 1
        ) rm ON NULLIF(btrim(COALESCE(r.room_id, '')), '') IS NOT NULL
        CROSS JOIN LATERAL (
            SELECT CASE
                WHEN NULLIF(btrim(COALESCE(rm.room_id, r.room_id, '')), '') LIKE r.kode_outlet || '.%'
                    THEN substr(NULLIF(btrim(COALESCE(rm.room_id, r.room_id, '')), ''), length(r.kode_outlet) + 2)
                ELSE NULLIF(btrim(COALESCE(rm.room_id, r.room_id, '')), '')
            END AS room_id
        ) rm_clean
        WHERE r.user_uid = ANY(v_owner_keys)
          AND NOT EXISTS (
              SELECT 1
              FROM public.web_guest_rating_submissions s
              WHERE s.ratingcode = r.ratingcode
          )
        ORDER BY COALESCE(r.tanggal, (r.created_at AT TIME ZONE 'Asia/Jakarta')::date) DESC, r.created_at DESC
        LIMIT v_limit
    ) p_row;

    -- Already rated visits (strictly read-only from web_guest_rating_submissions)
    WITH owned_submissions AS (
        SELECT s.uid
        FROM public.web_guest_rating_submissions s
        WHERE s.user_uid = ANY(v_owner_keys)
        UNION
        SELECT s.uid
        FROM public.ot_pos_guest_rating r
        INNER JOIN public.web_guest_rating_submissions s
            ON s.ratingcode = r.ratingcode
        WHERE r.user_uid = ANY(v_owner_keys)
    )
    SELECT COALESCE(
        jsonb_agg(r_row.item ORDER BY r_row.sort_submitted DESC),
        '[]'::jsonb
    )
    INTO v_rated
    FROM (
        SELECT
            COALESCE(s.submitted_at, s.created_at) AS sort_submitted,
            jsonb_build_object(
                'uid', s.uid,
                'ratingcode', s.ratingcode,
                'tanggal', COALESCE(s.tanggal, (s.submitted_at AT TIME ZONE 'Asia/Jakarta')::date),
                'submitted_at', s.submitted_at,
                'created_at', s.created_at,
                'outlet', jsonb_build_object(
                    'kode_outlet', s.kode_outlet,
                    'name_outlet', COALESCE(o.name_outlet, s.kode_outlet, 'Zen Family Spa'),
                    'alamat', o.alamat,
                    'city', o.city
                ),
                'therapist', CASE
                    WHEN NULLIF(btrim(COALESCE(k.kodekaryawan, s.kodekaryawan, '')), '') IS NOT NULL
                         OR NULLIF(btrim(COALESCE(k.idkaryawan, '')), '') IS NOT NULL THEN
                        jsonb_build_object(
                            'kodekaryawan', NULLIF(btrim(COALESCE(k.kodekaryawan, s.kodekaryawan, '')), ''),
                            'idkaryawan', NULLIF(btrim(COALESCE(k.idkaryawan, '')), ''),
                            'departemen', k.departemen,
                            'photo_url', k.foto_url
                        )
                    ELSE NULL
                END,
                'room', CASE
                    WHEN NULLIF(btrim(COALESCE(rm_clean.room_id, '')), '') IS NOT NULL THEN
                        jsonb_build_object(
                            'room_id', rm_clean.room_id,
                            'jenis_jasa', rm.jenis_jasa,
                            'room_gender', rm.room_gender,
                            'keterangan', rm.keterangan
                        )
                    ELSE NULL
                END,
                'outlet_rate', s.outlet_rate,
                'outlet_tags', COALESCE(s.outlet_tags, '{}'::TEXT[]),
                'outlet_notes', s.outlet_notes,
                'tr_rate', s.tr_rate,
                'tr_tags', COALESCE(s.tr_tags, '{}'::TEXT[]),
                'tr_notes', s.tr_notes,
                'room_rate', s.room_rate,
                'room_tags', COALESCE(s.room_tags, '{}'::TEXT[]),
                'room_notes', s.room_notes,
                'avg_rate', s.avg_rate,
                'as_anonim', s.as_anonim,
                'language', s.language
            ) AS item
        FROM owned_submissions os
        INNER JOIN public.web_guest_rating_submissions s
            ON s.uid = os.uid
        LEFT JOIN public.master_outlet o
            ON o.kode_outlet = s.kode_outlet
        LEFT JOIN public.ot_hrd_karyawan_info k
            ON k.kodekaryawan = s.kodekaryawan
        LEFT JOIN LATERAL (
            SELECT rm_in.room_id, rm_in.jenis_jasa, rm_in.room_gender, rm_in.keterangan
            FROM public.ot_master_room rm_in
            WHERE rm_in.kode_outlet = s.kode_outlet
              AND (
                  rm_in.room_id = s.room_id
                  OR rm_in.room_id = s.kode_outlet || '.' || s.room_id
              )
            ORDER BY CASE WHEN rm_in.room_id = s.room_id THEN 0 ELSE 1 END
            LIMIT 1
        ) rm ON NULLIF(btrim(COALESCE(s.room_id, '')), '') IS NOT NULL
        CROSS JOIN LATERAL (
            SELECT CASE
                WHEN NULLIF(btrim(COALESCE(rm.room_id, s.room_id, '')), '') LIKE s.kode_outlet || '.%'
                    THEN substr(NULLIF(btrim(COALESCE(rm.room_id, s.room_id, '')), ''), length(s.kode_outlet) + 2)
                ELSE NULLIF(btrim(COALESCE(rm.room_id, s.room_id, '')), '')
            END AS room_id
        ) rm_clean
        ORDER BY COALESCE(s.submitted_at, s.created_at) DESC
        LIMIT v_limit
    ) r_row;

    RETURN jsonb_build_object(
        'pending_total_count', COALESCE(v_pending_count, 0),
        'pending', COALESCE(v_pending, '[]'::jsonb),
        'rated', COALESCE(v_rated, '[]'::jsonb)
    );
END;
$$;

REVOKE ALL ON FUNCTION public.get_member_guest_ratings_activity(INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_member_guest_ratings_activity(INT) TO authenticated, service_role;

-- 4. Upgrade public.get_my_member_ratings(p_limit INT DEFAULT 10)
CREATE OR REPLACE FUNCTION public.get_my_member_ratings(p_limit INT DEFAULT 10)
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
    v_member_code TEXT;
    v_owner_keys TEXT[];
BEGIN
    v_uid := auth.uid();
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: authentication required' USING ERRCODE = '42501';
    END IF;

    SELECT NULLIF(btrim(COALESCE(m.member_code, '')), '')
    INTO v_member_code
    FROM public.web_members m
    WHERE m.auth_user_id = v_uid
    LIMIT 1;

    v_owner_keys := ARRAY[v_uid::TEXT];
    IF v_member_code IS NOT NULL THEN
        v_owner_keys := array_append(v_owner_keys, v_member_code);
    END IF;

    RETURN QUERY
    WITH owned_submissions AS (
        SELECT s.uid
        FROM public.web_guest_rating_submissions s
        WHERE s.user_uid = ANY(v_owner_keys)
        UNION
        SELECT s.uid
        FROM public.ot_pos_guest_rating r
        INNER JOIN public.web_guest_rating_submissions s
            ON s.ratingcode = r.ratingcode
        WHERE r.user_uid = ANY(v_owner_keys)
    )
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
    FROM owned_submissions os
    INNER JOIN public.web_guest_rating_submissions r
        ON r.uid = os.uid
    LEFT JOIN public.master_outlet o
        ON o.kode_outlet = r.kode_outlet
    ORDER BY r.created_at DESC
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 10), 1), 100);
END;
$$;

REVOKE ALL ON FUNCTION public.get_my_member_ratings(INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_member_ratings(INT) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
