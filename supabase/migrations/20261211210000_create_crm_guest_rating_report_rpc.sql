-- ============================================================================
-- Migration: 20261211210000_create_crm_guest_rating_report_rpc.sql
-- Purpose  :
--   1. Update SELECT RLS policy on public.web_guest_rating_submissions so
--      Role 20 (IT-SUPPORT) is included alongside [1, 5, 8, 13, 16, 18].
--   2. Create SECURITY DEFINER RPC public.get_crm_guest_rating_report(...)
--      for WHM menu CRM > Guest Rating Report with strict RBAC:
--        - Allowed Roles : [5, 8, 13, 14, 15, 18, 20]
--        - Role 14 & 15  : Strictly locked to own users_profile.kode_outlet
--        - Role 5,8,13,18,20 : Multi-outlet ('ALL' or specific kode_outlet)
--        - Date filter   : tanggal (visit date, fallback WIB submitted_at date)
--        - Privacy       : Hides guest_name/guest_email when as_anonim = true
-- ============================================================================

-- 1. Refresh RLS SELECT policy on public.web_guest_rating_submissions
DROP POLICY IF EXISTS "Management and HRD can view web_guest_rating_submissions"
    ON public.web_guest_rating_submissions;

CREATE POLICY "Management and HRD can view web_guest_rating_submissions"
    ON public.web_guest_rating_submissions
    FOR SELECT
    TO authenticated
    USING (
        EXISTS (
            SELECT 1
            FROM public.users_profile up
            WHERE up.uid = auth.uid()
              AND COALESCE(up.is_active, true) = true
              AND (
                  COALESCE(up.user_role, up.role_user) = ANY (ARRAY[1, 5, 8, 13, 16, 18, 20])
                  OR (
                      COALESCE(up.user_role, up.role_user) = ANY (ARRAY[6, 14, 15])
                      AND up.kode_outlet = public.web_guest_rating_submissions.kode_outlet
                  )
              )
        )
    );

-- 2. Create CRM > Guest Rating Report RPC
CREATE OR REPLACE FUNCTION public.get_crm_guest_rating_report(
    p_date_from     DATE DEFAULT NULL,
    p_date_to       DATE DEFAULT NULL,
    p_kode_outlet   TEXT DEFAULT NULL,
    p_rating_filter TEXT DEFAULT 'ALL',
    p_search        TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
    v_uid               UUID := auth.uid();
    v_user_role         INTEGER;
    v_user_outlet       TEXT;
    v_is_outlet_locked  BOOLEAN := false;
    v_locked_outlet     TEXT := NULL;
    v_effective_outlet  TEXT := NULL;
    v_today_wib         DATE := (CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Jakarta')::DATE;
    v_date_from         DATE;
    v_date_to           DATE;
    v_rating_filter     TEXT;
    v_search            TEXT;
    v_summary           JSONB;
    v_rows              JSONB;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: login required' USING ERRCODE = '42501';
    END IF;

    SELECT
        COALESCE(up.user_role, up.role_user),
        NULLIF(TRIM(up.kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile up
    WHERE up.uid = v_uid
      AND COALESCE(up.is_active, true) = true;

    IF v_user_role IS NULL OR v_user_role NOT IN (5, 8, 13, 14, 15, 18, 20) THEN
        RAISE EXCEPTION 'Forbidden: role % tidak diizinkan mengakses CRM Guest Rating Report',
            COALESCE(v_user_role::TEXT, 'NULL')
            USING ERRCODE = '42501';
    END IF;

    IF v_user_role IN (14, 15) THEN
        IF v_user_outlet IS NULL THEN
            RAISE EXCEPTION 'Forbidden: outlet assignment tidak ditemukan untuk user ini'
                USING ERRCODE = '42501';
        END IF;
        v_is_outlet_locked := true;
        v_locked_outlet    := v_user_outlet;
        v_effective_outlet := v_user_outlet;
    ELSE
        v_effective_outlet := NULLIF(TRIM(p_kode_outlet), '');
        IF UPPER(COALESCE(v_effective_outlet, '')) = 'ALL' THEN
            v_effective_outlet := NULL;
        END IF;
    END IF;

    v_date_from := COALESCE(p_date_from, date_trunc('month', v_today_wib)::DATE);
    v_date_to   := COALESCE(p_date_to, v_today_wib);

    IF v_date_from > v_date_to THEN
        RAISE EXCEPTION 'Rentang tanggal tidak valid: Dari Tanggal (%) melebihi Sampai Tanggal (%)',
            v_date_from, v_date_to
            USING ERRCODE = '22023';
    END IF;

    v_rating_filter := UPPER(COALESCE(NULLIF(TRIM(p_rating_filter), ''), 'ALL'));
    IF v_rating_filter NOT IN ('ALL', 'BAD', 'GOOD') THEN
        v_rating_filter := 'ALL';
    END IF;

    v_search := NULLIF(TRIM(p_search), '');

    WITH filtered AS (
        SELECT
            s.uid,
            s.ratingcode,
            s.kode_outlet,
            mo.name_outlet,
            mo.city,
            s.tanggal,
            s.trans_id,
            s.id_payment,
            s.kodekaryawan,
            k.namakaryawan,
            k.departemen,
            k.foto_url AS therapist_photo_url,
            s.room_id,
            s.outlet_rate,
            s.outlet_tags,
            s.outlet_notes,
            s.tr_rate,
            s.tr_tags,
            s.tr_notes,
            s.room_rate,
            s.room_tags,
            s.room_notes,
            s.avg_rate,
            s.is_bad_rating,
            s.as_anonim,
            CASE WHEN s.as_anonim THEN NULL::TEXT ELSE s.guest_name END AS guest_name,
            CASE WHEN s.as_anonim THEN NULL::TEXT ELSE s.guest_email END AS guest_email,
            s.language,
            s.submitted_at,
            s.notified_at
        FROM public.web_guest_rating_submissions s
        LEFT JOIN public.master_outlet mo
            ON mo.kode_outlet = s.kode_outlet
        LEFT JOIN public.ot_hrd_karyawan_info k
            ON k.kodekaryawan = s.kodekaryawan
        WHERE (
            (s.tanggal BETWEEN v_date_from AND v_date_to)
            OR (
                s.tanggal IS NULL
                AND (s.submitted_at AT TIME ZONE 'Asia/Jakarta')::DATE BETWEEN v_date_from AND v_date_to
            )
        )
          AND (v_effective_outlet IS NULL OR s.kode_outlet = v_effective_outlet)
          AND (
              v_rating_filter = 'ALL'
              OR (v_rating_filter = 'BAD' AND s.is_bad_rating = true)
              OR (v_rating_filter = 'GOOD' AND s.is_bad_rating = false)
          )
          AND (
              v_search IS NULL
              OR s.ratingcode ILIKE '%' || v_search || '%'
              OR COALESCE(s.trans_id, '') ILIKE '%' || v_search || '%'
              OR COALESCE(s.kodekaryawan, '') ILIKE '%' || v_search || '%'
              OR COALESCE(k.namakaryawan, '') ILIKE '%' || v_search || '%'
              OR COALESCE(s.room_id, '') ILIKE '%' || v_search || '%'
              OR COALESCE(mo.name_outlet, '') ILIKE '%' || v_search || '%'
              OR COALESCE(s.outlet_notes, '') ILIKE '%' || v_search || '%'
              OR COALESCE(s.tr_notes, '') ILIKE '%' || v_search || '%'
              OR COALESCE(s.room_notes, '') ILIKE '%' || v_search || '%'
              OR array_to_string(s.outlet_tags, ' ') ILIKE '%' || v_search || '%'
              OR array_to_string(s.tr_tags, ' ') ILIKE '%' || v_search || '%'
              OR array_to_string(s.room_tags, ' ') ILIKE '%' || v_search || '%'
              OR (NOT s.as_anonim AND COALESCE(s.guest_name, '') ILIKE '%' || v_search || '%')
          )
    )
    SELECT
        jsonb_build_object(
            'total_count',   COUNT(*),
            'bad_count',     COUNT(*) FILTER (WHERE is_bad_rating = true),
            'good_count',    COUNT(*) FILTER (WHERE is_bad_rating = false),
            'avg_overall',   COALESCE(ROUND(AVG(avg_rate), 2), 0),
            'avg_outlet',    COALESCE(ROUND(AVG(outlet_rate), 2), 0),
            'avg_therapist', COALESCE(ROUND(AVG(tr_rate), 2), 0),
            'avg_room',      COALESCE(ROUND(AVG(room_rate), 2), 0),
            'anon_count',    COUNT(*) FILTER (WHERE as_anonim = true),
            'named_count',   COUNT(*) FILTER (WHERE as_anonim = false)
        ),
        COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'uid',                 uid,
                    'ratingcode',          ratingcode,
                    'kode_outlet',         kode_outlet,
                    'name_outlet',         name_outlet,
                    'city',                city,
                    'tanggal',             tanggal,
                    'trans_id',            trans_id,
                    'id_payment',          id_payment,
                    'kodekaryawan',        kodekaryawan,
                    'namakaryawan',        namakaryawan,
                    'departemen',          departemen,
                    'therapist_photo_url', therapist_photo_url,
                    'room_id',             room_id,
                    'outlet_rate',         outlet_rate,
                    'outlet_tags',         outlet_tags,
                    'outlet_notes',        outlet_notes,
                    'tr_rate',             tr_rate,
                    'tr_tags',             tr_tags,
                    'tr_notes',            tr_notes,
                    'room_rate',           room_rate,
                    'room_tags',           room_tags,
                    'room_notes',          room_notes,
                    'avg_rate',            avg_rate,
                    'is_bad_rating',       is_bad_rating,
                    'as_anonim',           as_anonim,
                    'guest_name',          guest_name,
                    'guest_email',         guest_email,
                    'language',            language,
                    'submitted_at',        submitted_at,
                    'notified_at',         notified_at
                )
                ORDER BY
                    COALESCE(tanggal, (submitted_at AT TIME ZONE 'Asia/Jakarta')::DATE) DESC,
                    submitted_at DESC
            ),
            '[]'::jsonb
        )
    INTO v_summary, v_rows
    FROM filtered;

    RETURN jsonb_build_object(
        'is_outlet_locked', v_is_outlet_locked,
        'locked_outlet',    v_locked_outlet,
        'date_from',        v_date_from,
        'date_to',          v_date_to,
        'summary',          v_summary,
        'rows',             v_rows
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.get_crm_guest_rating_report(DATE, DATE, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_crm_guest_rating_report(DATE, DATE, TEXT, TEXT, TEXT) TO authenticated, service_role;
