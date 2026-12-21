-- ==============================================================================
-- MIGRATION: 20261219170000_create_get_my_work_schedule_rpc.sql
-- Description:
--   Create authenticated SECURITY DEFINER RPC `public.get_my_work_schedule`
--   for Zen Internal App "Lihat Jadwal" module:
--     - Scoped strictly to auth.uid() (Superuser Role 8 excluded).
--     - Resolves fixed weekly schedule (jadwaltetap = 'Y') via hrd_jadwal_tetap
--       with cross-outlet fallback LEFT(kodekaryawan, 3) -> hrd_master_shift.
--     - Resolves daily schedule ('H', 'N', NULL, etc.) via hrd_jadwal_harian
--       across linked dual-competency employee codes (primary_kodekaryawan)
--       with fallback to hrd_master_shift.
--     - Strict 1-7 day date range validation for daily schedules (WIB timezone),
--       no upper bound on today so future schedules can be viewed.
--     - Overlays active (is_cancelled = false) Cuti (hrd_presensi_cuti) and
--       Ijin (hrd_presensi_ijin) records joined with hrd_presensi_tag.
-- ==============================================================================

CREATE OR REPLACE FUNCTION public.get_my_work_schedule(
    p_start_date DATE DEFAULT NULL,
    p_end_date   DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
    v_uid            UUID := auth.uid();
    v_user_role      INTEGER;
    v_approval       TEXT;
    v_is_active      BOOLEAN;
    v_kodekaryawan   TEXT;
    v_primary_code   TEXT;
    v_emp_outlet     TEXT;
    v_jadwaltetap    TEXT;
    v_kodejadwal     INTEGER;
    v_is_fixed       BOOLEAN := false;
    v_today          DATE := (CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Jakarta')::DATE;
    v_start          DATE;
    v_end            DATE;
    v_week_start     DATE;
    v_week_end       DATE;
    v_header         JSONB;
    v_linked_codes   JSONB := '[]'::jsonb;
    v_jt_rec         RECORD;
    v_fixed_template JSONB := NULL;
    v_fixed_days     JSONB := '[]'::jsonb;
    v_daily_days     JSONB := '[]'::jsonb;
    v_summary        JSONB;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: login required' USING ERRCODE = '42501';
    END IF;

    v_start := COALESCE(p_start_date, v_today);
    v_end   := COALESCE(p_end_date, v_start + 6);

    IF v_end < v_start THEN
        RAISE EXCEPTION 'Tanggal akhir tidak boleh lebih awal dari tanggal awal' USING ERRCODE = '22023';
    END IF;

    IF (v_end - v_start) > 6 THEN
        RAISE EXCEPTION 'Rentang tanggal maksimal 7 hari' USING ERRCODE = '22023';
    END IF;

    SELECT
        COALESCE(up.user_role, up.role_user),
        up.approval_status,
        COALESCE(up.is_active, false),
        NULLIF(TRIM(up.kodekaryawan), '')
    INTO v_user_role, v_approval, v_is_active, v_kodekaryawan
    FROM public.users_profile up
    WHERE up.uid = v_uid;

    IF v_user_role = 8 THEN
        RAISE EXCEPTION 'Forbidden: Superuser tidak memiliki jadwal kerja pribadi' USING ERRCODE = '42501';
    END IF;

    IF v_approval <> 'APPROVED' OR NOT v_is_active OR v_kodekaryawan IS NULL THEN
        RAISE EXCEPTION 'Forbidden: akun belum terverifikasi atau belum terhubung dengan kode karyawan' USING ERRCODE = '42501';
    END IF;

    -- Fetch employee header & schedule configuration
    SELECT
        COALESCE(NULLIF(TRIM(k.primary_kodekaryawan), ''), k.kodekaryawan),
        NULLIF(TRIM(k.kode_outlet), ''),
        UPPER(TRIM(COALESCE(k.jadwaltetap, ''))),
        k.kodejadwal,
        jsonb_build_object(
            'kodekaryawan', k.kodekaryawan,
            'idkaryawan',   COALESCE(NULLIF(TRIM(k.idkaryawan), ''), '-'),
            'namakaryawan', k.namakaryawan,
            'kode_outlet',  k.kode_outlet,
            'name_outlet',  mo.name_outlet,
            'departemen',   UPPER(TRIM(COALESCE(k.departemen, ''))),
            'jadwaltetap',  UPPER(TRIM(COALESCE(k.jadwaltetap, ''))),
            'kodejadwal',   k.kodejadwal
        )
    INTO v_primary_code, v_emp_outlet, v_jadwaltetap, v_kodejadwal, v_header
    FROM public.ot_hrd_karyawan_info k
    LEFT JOIN public.master_outlet mo
        ON mo.kode_outlet = k.kode_outlet
    WHERE k.kodekaryawan = v_kodekaryawan
    LIMIT 1;

    IF v_primary_code IS NULL THEN
        v_primary_code := v_kodekaryawan;
        v_jadwaltetap  := '';
        v_header := jsonb_build_object(
            'kodekaryawan', v_kodekaryawan,
            'idkaryawan',   '-',
            'namakaryawan', 'Staff Member',
            'kode_outlet',  NULL,
            'name_outlet',  NULL,
            'departemen',   '',
            'jadwaltetap',  '',
            'kodejadwal',   NULL
        );
    END IF;

    v_is_fixed := (v_jadwaltetap = 'Y');

    -- Collect primary + dual-competency sibling employee codes
    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'kodekaryawan', k.kodekaryawan,
                'idkaryawan',   NULLIF(TRIM(k.idkaryawan), ''),
                'kode_outlet',  k.kode_outlet,
                'departemen',   UPPER(TRIM(COALESCE(k.departemen, '')))
            )
            ORDER BY CASE WHEN k.kodekaryawan = v_kodekaryawan THEN 0 ELSE 1 END, k.kodekaryawan
        ),
        '[]'::jsonb
    )
    INTO v_linked_codes
    FROM public.ot_hrd_karyawan_info k
    WHERE k.kodekaryawan = v_primary_code
       OR k.primary_kodekaryawan = v_primary_code;

    -- =========================================================================
    -- BRANCH A: FIXED WEEKLY SCHEDULE (jadwaltetap = 'Y')
    -- =========================================================================
    IF v_is_fixed THEN
        v_week_start := v_today - (EXTRACT(ISODOW FROM v_today)::INT - 1);
        v_week_end   := v_week_start + 6;

        IF v_kodejadwal IS NOT NULL AND v_kodejadwal > 0 THEN
            SELECT jt.kode_outlet, jt.local_autonum, jt.namajadwal,
                   jt.smonday, jt.stues, jt.swed, jt.sthur, jt.sfri, jt.ssat, jt.ssun
            INTO v_jt_rec
            FROM public.hrd_jadwal_tetap jt
            WHERE jt.local_autonum = v_kodejadwal
              AND jt.kode_outlet IN (v_emp_outlet, LEFT(v_kodekaryawan, 3))
            ORDER BY CASE WHEN jt.kode_outlet = v_emp_outlet THEN 0 ELSE 1 END
            LIMIT 1;
        END IF;

        IF FOUND THEN
            v_fixed_template := jsonb_build_object(
                'found',         true,
                'kode_outlet',   v_jt_rec.kode_outlet,
                'local_autonum', v_jt_rec.local_autonum,
                'namajadwal',    v_jt_rec.namajadwal
            );
        ELSE
            v_fixed_template := jsonb_build_object(
                'found',         false,
                'kode_outlet',   v_emp_outlet,
                'local_autonum', v_kodejadwal,
                'namajadwal',    NULL
            );
        END IF;

        WITH linked_emps AS (
            SELECT k.kodekaryawan
            FROM public.ot_hrd_karyawan_info k
            WHERE k.kodekaryawan = v_primary_code
               OR k.primary_kodekaryawan = v_primary_code
        ),
        days AS (
            SELECT
                d.dow,
                d.day_name,
                (v_week_start + (d.dow - 1))::DATE AS date_this_week,
                CASE WHEN v_fixed_template->>'found' = 'true' THEN
                    CASE d.dow
                        WHEN 1 THEN v_jt_rec.smonday
                        WHEN 2 THEN v_jt_rec.stues
                        WHEN 3 THEN v_jt_rec.swed
                        WHEN 4 THEN v_jt_rec.sthur
                        WHEN 5 THEN v_jt_rec.sfri
                        WHEN 6 THEN v_jt_rec.ssat
                        WHEN 7 THEN v_jt_rec.ssun
                    END
                ELSE NULL END AS shift_id
            FROM (VALUES
                (1, 'Senin'),
                (2, 'Selasa'),
                (3, 'Rabu'),
                (4, 'Kamis'),
                (5, 'Jumat'),
                (6, 'Sabtu'),
                (7, 'Minggu')
            ) AS d(dow, day_name)
        ),
        raw_leaves AS (
            SELECT
                d.date_this_week AS dt,
                'CUTI'::TEXT AS kind,
                COALESCE(NULLIF(TRIM(c.tagpresensi), ''), 'C') AS tag_code,
                COALESCE(NULLIF(TRIM(t.namatag), ''), 'CUTI') AS tag_name,
                NULLIF(TRIM(c.nomorcuti), '') AS nomor,
                NULLIF(TRIM(c.keterangan), '') AS keterangan
            FROM days d
            INNER JOIN public.hrd_presensi_cuti c
                ON c.is_cancelled = false
               AND c.kodekaryawan IN (SELECT kodekaryawan FROM linked_emps)
               AND (
                   c.tanggal = d.date_this_week
                   OR (c.tglstart IS NOT NULL AND c.tglend IS NOT NULL AND d.date_this_week BETWEEN c.tglstart AND c.tglend)
               )
            LEFT JOIN public.hrd_presensi_tag t
                ON t.kode_outlet = c.kode_outlet AND t.tagid = c.tagpresensi
            UNION ALL
            SELECT
                d.date_this_week AS dt,
                'IJIN'::TEXT AS kind,
                COALESCE(NULLIF(TRIM(i.tagpresensi), ''), 'I') AS tag_code,
                COALESCE(NULLIF(TRIM(t.namatag), ''), 'IJIN') AS tag_name,
                NULLIF(TRIM(i.nomorijin), '') AS nomor,
                NULLIF(TRIM(i.keterangan), '') AS keterangan
            FROM days d
            INNER JOIN public.hrd_presensi_ijin i
                ON i.is_cancelled = false
               AND i.kodekaryawan IN (SELECT kodekaryawan FROM linked_emps)
               AND i.tanggal = d.date_this_week
            LEFT JOIN public.hrd_presensi_tag t
                ON t.kode_outlet = i.kode_outlet AND t.tagid = i.tagpresensi
        ),
        dedup_leaves AS (
            SELECT DISTINCT ON (dt, kind, COALESCE(nomor, ''), COALESCE(tag_code, ''))
                dt, kind, tag_code, tag_name, nomor, keterangan
            FROM raw_leaves
            ORDER BY dt, kind, COALESCE(nomor, ''), COALESCE(tag_code, ''),
                     CASE WHEN keterangan IS NOT NULL THEN 0 ELSE 1 END
        ),
        leaves_by_day AS (
            SELECT
                dt,
                jsonb_agg(
                    jsonb_build_object(
                        'kind',       kind,
                        'tag_code',   tag_code,
                        'tag_name',   tag_name,
                        'nomor',      nomor,
                        'keterangan', keterangan
                    )
                    ORDER BY kind, COALESCE(nomor, '')
                ) AS leaves_json
            FROM dedup_leaves
            GROUP BY dt
        ),
        resolved AS (
            SELECT
                d.dow,
                d.day_name,
                d.date_this_week,
                (d.date_this_week = v_today) AS is_today,
                d.shift_id,
                (ms.local_autonum IS NOT NULL) AS has_shift,
                ms.namashift AS nama_shift,
                (
                    ms.local_autonum IS NULL
                    OR COALESCE(ms.jamkerja, 0) <= 0
                    OR UPPER(COALESCE(ms.namashift, '')) LIKE '%OFF%'
                    OR ms.jmasuk IS NULL
                    OR ms.jkeluar IS NULL
                    OR ms.jmasuk = ms.jkeluar
                ) AS is_off,
                (UPPER(TRIM(COALESCE(ms.overnight, 'N'))) = 'Y') AS is_overnight,
                ms.jmasuk,
                ms.jkeluar,
                ms.jamkerja,
                NULLIF(TRIM(COALESCE(ms.notes, '')), '') AS notes,
                COALESCE(lb.leaves_json, '[]'::jsonb) AS leaves
            FROM days d
            LEFT JOIN public.hrd_master_shift ms
                ON v_fixed_template->>'found' = 'true'
               AND ms.kode_outlet = v_jt_rec.kode_outlet
               AND ms.local_autonum = d.shift_id
            LEFT JOIN leaves_by_day lb
                ON lb.dt = d.date_this_week
        )
        SELECT
            COALESCE(
                jsonb_agg(
                    jsonb_build_object(
                        'day_of_week',    r.dow,
                        'day_name',       r.day_name,
                        'date_this_week', r.date_this_week,
                        'is_today',       r.is_today,
                        'shift_id',       r.shift_id,
                        'has_shift',      r.has_shift,
                        'nama_shift',     r.nama_shift,
                        'is_off',         r.is_off,
                        'is_overnight',   CASE WHEN r.is_off THEN false ELSE r.is_overnight END,
                        'jmasuk',         CASE WHEN r.is_off THEN NULL ELSE to_char(r.jmasuk, 'HH24:MI') END,
                        'jkeluar',        CASE WHEN r.is_off THEN NULL ELSE to_char(r.jkeluar, 'HH24:MI') END,
                        'jamkerja',       r.jamkerja,
                        'notes',          r.notes,
                        'leaves',         r.leaves
                    )
                    ORDER BY r.dow
                ),
                '[]'::jsonb
            ),
            jsonb_build_object(
                'work_days',        COUNT(*) FILTER (WHERE r.has_shift AND NOT r.is_off),
                'off_days',         COUNT(*) FILTER (WHERE r.has_shift AND r.is_off),
                'unscheduled_days', COUNT(*) FILTER (WHERE NOT r.has_shift),
                'leave_days',       COUNT(*) FILTER (WHERE jsonb_array_length(r.leaves) > 0)
            )
        INTO v_fixed_days, v_summary
        FROM resolved r;

        RETURN jsonb_build_object(
            'schedule_type',  'FIXED',
            'today_wib',      v_today,
            'week_start',     v_week_start,
            'week_end',       v_week_end,
            'header',         v_header,
            'linked_codes',   v_linked_codes,
            'fixed_template', v_fixed_template,
            'fixed_days',     v_fixed_days,
            'daily_days',     '[]'::jsonb,
            'summary',        v_summary
        );
    END IF;

    -- =========================================================================
    -- BRANCH B: DAILY SCHEDULE (jadwaltetap IN ('H', 'N', NULL, ...))
    -- =========================================================================
    WITH linked_emps AS (
        SELECT k.kodekaryawan
        FROM public.ot_hrd_karyawan_info k
        WHERE k.kodekaryawan = v_primary_code
           OR k.primary_kodekaryawan = v_primary_code
    ),
    days AS (
        SELECT
            gs::DATE AS dt,
            EXTRACT(ISODOW FROM gs)::INT AS dow,
            CASE EXTRACT(ISODOW FROM gs)::INT
                WHEN 1 THEN 'Senin'
                WHEN 2 THEN 'Selasa'
                WHEN 3 THEN 'Rabu'
                WHEN 4 THEN 'Kamis'
                WHEN 5 THEN 'Jumat'
                WHEN 6 THEN 'Sabtu'
                WHEN 7 THEN 'Minggu'
            END AS day_name
        FROM generate_series(v_start, v_end, interval '1 day') AS gs
    ),
    picked_harian AS (
        SELECT DISTINCT ON (jh.tglmasuk)
            jh.id,
            jh.kode_outlet,
            jh.kodekaryawan,
            jh.tglmasuk,
            jh.kodeshift,
            jh.nama_shift,
            jh.is_off,
            jh.is_overnight,
            jh.jmasuk,
            jh.tglkeluar,
            jh.jkeluar,
            jh.notes
        FROM public.hrd_jadwal_harian jh
        WHERE jh.kodekaryawan IN (SELECT kodekaryawan FROM linked_emps)
          AND jh.tglmasuk BETWEEN v_start AND v_end
        ORDER BY jh.tglmasuk,
                 CASE WHEN jh.kodekaryawan = v_kodekaryawan THEN 0 ELSE 1 END,
                 jh.lasteditdate DESC NULLS LAST,
                 jh.local_autonum DESC
    ),
    raw_leaves AS (
        SELECT
            d.dt,
            'CUTI'::TEXT AS kind,
            COALESCE(NULLIF(TRIM(c.tagpresensi), ''), 'C') AS tag_code,
            COALESCE(NULLIF(TRIM(t.namatag), ''), 'CUTI') AS tag_name,
            NULLIF(TRIM(c.nomorcuti), '') AS nomor,
            NULLIF(TRIM(c.keterangan), '') AS keterangan
        FROM days d
        INNER JOIN public.hrd_presensi_cuti c
            ON c.is_cancelled = false
           AND c.kodekaryawan IN (SELECT kodekaryawan FROM linked_emps)
           AND (
               c.tanggal = d.dt
               OR (c.tglstart IS NOT NULL AND c.tglend IS NOT NULL AND d.dt BETWEEN c.tglstart AND c.tglend)
           )
        LEFT JOIN public.hrd_presensi_tag t
            ON t.kode_outlet = c.kode_outlet AND t.tagid = c.tagpresensi
        UNION ALL
        SELECT
            d.dt,
            'IJIN'::TEXT AS kind,
            COALESCE(NULLIF(TRIM(i.tagpresensi), ''), 'I') AS tag_code,
            COALESCE(NULLIF(TRIM(t.namatag), ''), 'IJIN') AS tag_name,
            NULLIF(TRIM(i.nomorijin), '') AS nomor,
            NULLIF(TRIM(i.keterangan), '') AS keterangan
        FROM days d
        INNER JOIN public.hrd_presensi_ijin i
            ON i.is_cancelled = false
           AND i.kodekaryawan IN (SELECT kodekaryawan FROM linked_emps)
           AND i.tanggal = d.dt
        LEFT JOIN public.hrd_presensi_tag t
            ON t.kode_outlet = i.kode_outlet AND t.tagid = i.tagpresensi
    ),
    dedup_leaves AS (
        SELECT DISTINCT ON (dt, kind, COALESCE(nomor, ''), COALESCE(tag_code, ''))
            dt, kind, tag_code, tag_name, nomor, keterangan
        FROM raw_leaves
        ORDER BY dt, kind, COALESCE(nomor, ''), COALESCE(tag_code, ''),
                 CASE WHEN keterangan IS NOT NULL THEN 0 ELSE 1 END
    ),
    leaves_by_day AS (
        SELECT
            dt,
            jsonb_agg(
                jsonb_build_object(
                    'kind',       kind,
                    'tag_code',   tag_code,
                    'tag_name',   tag_name,
                    'nomor',      nomor,
                    'keterangan', keterangan
                )
                ORDER BY kind, COALESCE(nomor, '')
            ) AS leaves_json
        FROM dedup_leaves
        GROUP BY dt
    ),
    resolved AS (
        SELECT
            d.dt AS tanggal,
            d.dow AS day_of_week,
            d.day_name,
            (d.dt = v_today) AS is_today,
            (ph.id IS NOT NULL) AS has_schedule,
            ph.kodeshift,
            COALESCE(NULLIF(TRIM(ph.nama_shift), ''), ms.namashift) AS nama_shift,
            CASE
                WHEN ph.id IS NULL THEN false
                ELSE (
                    COALESCE(ph.is_off, false)
                    OR UPPER(COALESCE(NULLIF(TRIM(ph.nama_shift), ''), ms.namashift, '')) LIKE '%OFF%'
                )
            END AS is_off,
            CASE
                WHEN ph.id IS NULL THEN false
                ELSE (
                    COALESCE(ph.is_overnight, false)
                    OR UPPER(TRIM(COALESCE(ms.overnight, 'N'))) = 'Y'
                )
            END AS is_overnight,
            COALESCE(ph.jmasuk, ms.jmasuk) AS jmasuk,
            COALESCE(ph.jkeluar, ms.jkeluar) AS jkeluar,
            ph.tglkeluar,
            ms.jamkerja,
            NULLIF(TRIM(COALESCE(ph.notes, '')), '') AS notes,
            ph.kodekaryawan AS source_kodekaryawan,
            COALESCE(lb.leaves_json, '[]'::jsonb) AS leaves
        FROM days d
        LEFT JOIN picked_harian ph
            ON ph.tglmasuk = d.dt
        LEFT JOIN public.hrd_master_shift ms
            ON ph.id IS NOT NULL
           AND ms.kode_outlet = ph.kode_outlet
           AND ms.local_autonum = ph.kodeshift
        LEFT JOIN leaves_by_day lb
            ON lb.dt = d.dt
    )
    SELECT
        COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'tanggal',             r.tanggal,
                    'day_of_week',         r.day_of_week,
                    'day_name',            r.day_name,
                    'is_today',            r.is_today,
                    'has_schedule',        r.has_schedule,
                    'kodeshift',           r.kodeshift,
                    'nama_shift',          r.nama_shift,
                    'is_off',              r.is_off,
                    'is_overnight',        CASE WHEN r.is_off THEN false ELSE r.is_overnight END,
                    'jmasuk',              CASE WHEN NOT r.has_schedule OR r.is_off THEN NULL ELSE to_char(r.jmasuk, 'HH24:MI') END,
                    'jkeluar',             CASE WHEN NOT r.has_schedule OR r.is_off THEN NULL ELSE to_char(r.jkeluar, 'HH24:MI') END,
                    'tglkeluar',           CASE
                        WHEN NOT r.has_schedule OR r.is_off THEN NULL
                        WHEN r.is_overnight THEN COALESCE(r.tglkeluar, r.tanggal + 1)
                        ELSE COALESCE(r.tglkeluar, r.tanggal)
                    END,
                    'jamkerja',            r.jamkerja,
                    'notes',               r.notes,
                    'source_kodekaryawan', r.source_kodekaryawan,
                    'leaves',              r.leaves
                )
                ORDER BY r.tanggal
            ),
            '[]'::jsonb
        ),
        jsonb_build_object(
            'work_days',        COUNT(*) FILTER (WHERE r.has_schedule AND NOT r.is_off),
            'off_days',         COUNT(*) FILTER (WHERE r.has_schedule AND r.is_off),
            'unscheduled_days', COUNT(*) FILTER (WHERE NOT r.has_schedule),
            'leave_days',       COUNT(*) FILTER (WHERE jsonb_array_length(r.leaves) > 0)
        )
    INTO v_daily_days, v_summary
    FROM resolved r;

    RETURN jsonb_build_object(
        'schedule_type',  'DAILY',
        'today_wib',      v_today,
        'start_date',     v_start,
        'end_date',       v_end,
        'header',         v_header,
        'linked_codes',   v_linked_codes,
        'fixed_template', NULL,
        'fixed_days',     '[]'::jsonb,
        'daily_days',     v_daily_days,
        'summary',        v_summary
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.get_my_work_schedule(DATE, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_work_schedule(DATE, DATE) TO authenticated, service_role;
