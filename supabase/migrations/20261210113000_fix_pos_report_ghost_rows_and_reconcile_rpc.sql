-- ==============================================================================
-- Migration: Fix POS Consolidated Report Ghost/Orphan Rows & Daily Reconcile RPC
-- Description:
--   1. Lapis 1: Update public.get_pos_consolidated_report(DATE, DATE, TEXT) to:
--      - Exclude unpaid/voided ghost rows (NULL/empty id_payment) from tmp_details
--        and monthly_trend_ytd.
--      - Exclude orphaned payment rows (from desktop DeleteDouble) that have no
--        matching record in ot_pos_trans_master or ot_pos_trans_detail from tmp_payments.
--   2. Lapis 2: Create public.reconcile_pos_day_deletions(...) SECURITY DEFINER RPC
--      with rolling 45-day guard, empty-list circuit breaker, and safe orphan-only
--      deletion criteria for SyncAgent RunFullResyncForDate.
-- ==============================================================================

SET ROLE postgres;

-- ------------------------------------------------------------------------------
-- 1. RPC: get_pos_consolidated_report (Hardened against void ghost rows & orphan payments)
-- ------------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.get_pos_consolidated_report(DATE, DATE, TEXT);

CREATE OR REPLACE FUNCTION public.get_pos_consolidated_report(
  p_start_date DATE,
  p_end_date DATE,
  p_kode_outlet TEXT DEFAULT 'ALL'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_outlet_filter TEXT;
  v_total_days INTEGER;
  v_target_year INTEGER;
  v_ytd_start DATE;
  v_ytd_end DATE;

  v_active_outlet_count INTEGER := 0;
  v_gross_sales NUMERIC(18,2) := 0;
  v_total_promo NUMERIC(18,2) := 0;
  v_total_discount NUMERIC(18,2) := 0;
  v_drivers_fee NUMERIC(18,2) := 0;
  v_net_sales NUMERIC(18,2) := 0;
  v_settled_revenue NUMERIC(18,2) := 0;
  v_cash_on_hand NUMERIC(18,2) := 0;
  v_gc_payment_value NUMERIC(18,2) := 0;
  v_gc_payment_count INTEGER := 0;
  v_redeem_value NUMERIC(18,2) := 0;
  v_completed_transactions INTEGER := 0;
  v_total_rejections INTEGER := 0;
  v_total_target_sales NUMERIC(18,2) := 0;
  v_target_progress_percent NUMERIC(10,2) := 0;

  v_bj_amount NUMERIC(18,2) := 0;
  v_bj_qty NUMERIC(18,2) := 0;
  v_ba_amount NUMERIC(18,2) := 0;
  v_ba_qty NUMERIC(18,2) := 0;
  v_bp_amount NUMERIC(18,2) := 0;
  v_bp_qty NUMERIC(18,2) := 0;
  v_bp_beverage_amount NUMERIC(18,2) := 0;
  v_bp_non_beverage_amount NUMERIC(18,2) := 0;
  v_bg_amount NUMERIC(18,2) := 0;
  v_bg_qty NUMERIC(18,2) := 0;
  v_rf_amount NUMERIC(18,2) := 0;
  v_bm_amount NUMERIC(18,2) := 0;

  v_therapist_rf_count INTEGER := 0;
  v_therapist_bm_count INTEGER := 0;
  v_on_duty_tr INTEGER := 0;
  v_on_duty_tb INTEGER := 0;
  v_distinct_served_tr INTEGER := 0;
  v_distinct_served_tb INTEGER := 0;
  v_room_rf_count INTEGER := 0;
  v_room_bm_count INTEGER := 0;
  v_gender_f INTEGER := 0;
  v_gender_m INTEGER := 0;
  v_gender_other INTEGER := 0;

  v_outlets_json JSONB := '[]'::JSONB;
  v_payments_json JSONB := '[]'::JSONB;
  v_promos_json JSONB := '[]'::JSONB;
  v_best_bj_json JSONB := '[]'::JSONB;
  v_fewest_bj_json JSONB := '[]'::JSONB;
  v_best_ba_json JSONB := '[]'::JSONB;
  v_fewest_ba_json JSONB := '[]'::JSONB;
  v_top_therapists_json JSONB := '[]'::JSONB;
  v_bottom_therapists_json JSONB := '[]'::JSONB;
  v_rej_service_json JSONB := '[]'::JSONB;
  v_rej_reason_json JSONB := '[]'::JSONB;
  v_trend_ytd_json JSONB := '[]'::JSONB;
BEGIN
  IF p_start_date IS NULL OR p_end_date IS NULL THEN
    RAISE EXCEPTION 'p_start_date and p_end_date are required.';
  END IF;
  IF p_start_date > p_end_date THEN
    RAISE EXCEPTION 'p_start_date (%) cannot be greater than p_end_date (%).', p_start_date, p_end_date;
  END IF;

  v_outlet_filter := COALESCE(NULLIF(UPPER(TRIM(p_kode_outlet)), ''), 'ALL');
  v_total_days := (p_end_date - p_start_date) + 1;
  v_target_year := EXTRACT(YEAR FROM p_end_date)::INTEGER;
  v_ytd_start := make_date(v_target_year, 1, 1);
  v_ytd_end := (date_trunc('month', p_end_date)::DATE + INTERVAL '1 month - 1 day')::DATE;

  -- Active outlets & scaled targets
  CREATE TEMP TABLE tmp_target_outlets ON COMMIT DROP AS
  SELECT
    mo.kode_outlet,
    mo.name_outlet,
    mo.city,
    mo.province,
    (COALESCE(t.target_harian, 5000000)::NUMERIC(18,2) * v_total_days) AS scaled_target
  FROM public.master_outlet mo
  LEFT JOIN public.master_outlet_sales_targets t
    ON t.kode_outlet = mo.kode_outlet
   AND t.year = v_target_year
  WHERE mo.active = true
    AND (v_outlet_filter = 'ALL' OR UPPER(mo.kode_outlet) = v_outlet_filter)
  ORDER BY mo.kode_outlet ASC;

  SELECT
    COUNT(*)::INTEGER,
    COALESCE(SUM(scaled_target), 0)::NUMERIC(18,2)
  INTO v_active_outlet_count, v_total_target_sales
  FROM tmp_target_outlets;

  -- Materialize filtered POS detail rows for active outlets (exclude unpaid/void ghost rows)
  CREATE TEMP TABLE tmp_details ON COMMIT DROP AS
  SELECT
    d.kode_outlet,
    d.tanggal,
    UPPER(COALESCE(d.trans_type_id, '')) AS trans_type_id,
    COALESCE(d.produk_jasa_id, '') AS produk_jasa_id,
    COALESCE(NULLIF(TRIM(d.produk_jasa_nama), ''), 'Unknown Item') AS produk_jasa_nama,
    COALESCE(d.qty, 1)::NUMERIC(18,2) AS qty,
    COALESCE(d.subtotal, 0)::NUMERIC(18,2) AS subtotal,
    UPPER(COALESCE(d.paket, '')) AS paket,
    COALESCE(d.is_beverage, false) AS is_beverage,
    CASE
      WHEN NULLIF(UPPER(TRIM(COALESCE(d.jenis_jasa_id, ''))), '') IS NOT NULL
        THEN UPPER(TRIM(d.jenis_jasa_id))
      WHEN UPPER(COALESCE(d.room_id, '')) LIKE '%.RF%' OR UPPER(COALESCE(d.room_id, '')) LIKE 'RF%'
        THEN 'RF'
      WHEN NULLIF(TRIM(COALESCE(d.room_id, '')), '') IS NOT NULL
        AND UPPER(COALESCE(d.room_id, '')) NOT LIKE '%.NONE'
        THEN 'BM'
      ELSE ''
    END AS resolved_type_jasa
  FROM public.ot_pos_trans_detail d
  INNER JOIN tmp_target_outlets o ON o.kode_outlet = d.kode_outlet
  WHERE d.tanggal >= p_start_date
    AND d.tanggal <= p_end_date
    AND NULLIF(TRIM(COALESCE(d.id_payment, '')), '') IS NOT NULL
    AND (d.taked IS NULL OR UPPER(TRIM(d.taked)) NOT IN ('Y', 'T'));

  SELECT
    COALESCE(SUM(subtotal), 0)::NUMERIC(18,2),
    COALESCE(SUM(subtotal) FILTER (WHERE trans_type_id LIKE 'BJ%'), 0)::NUMERIC(18,2),
    COALESCE(SUM(qty) FILTER (WHERE trans_type_id LIKE 'BJ%'), 0)::NUMERIC(18,2),
    COALESCE(SUM(subtotal) FILTER (WHERE trans_type_id LIKE 'BA%'), 0)::NUMERIC(18,2),
    COALESCE(SUM(qty) FILTER (WHERE trans_type_id LIKE 'BA%'), 0)::NUMERIC(18,2),
    COALESCE(SUM(subtotal) FILTER (WHERE trans_type_id LIKE 'BP%'), 0)::NUMERIC(18,2),
    COALESCE(SUM(qty) FILTER (WHERE trans_type_id LIKE 'BP%'), 0)::NUMERIC(18,2),
    COALESCE(SUM(subtotal) FILTER (WHERE trans_type_id LIKE 'BP%' AND is_beverage = true), 0)::NUMERIC(18,2),
    COALESCE(SUM(subtotal) FILTER (WHERE trans_type_id LIKE 'BP%' AND is_beverage = false), 0)::NUMERIC(18,2),
    COALESCE(SUM(subtotal) FILTER (WHERE trans_type_id LIKE 'BG%'), 0)::NUMERIC(18,2),
    COALESCE(SUM(qty) FILTER (WHERE trans_type_id LIKE 'BG%'), 0)::NUMERIC(18,2),
    COALESCE(SUM(subtotal) FILTER (WHERE resolved_type_jasa = 'RF'), 0)::NUMERIC(18,2),
    COALESCE(SUM(subtotal) FILTER (WHERE resolved_type_jasa = 'BM'), 0)::NUMERIC(18,2)
  INTO
    v_gross_sales,
    v_bj_amount, v_bj_qty,
    v_ba_amount, v_ba_qty,
    v_bp_amount, v_bp_qty,
    v_bp_beverage_amount, v_bp_non_beverage_amount,
    v_bg_amount, v_bg_qty,
    v_rf_amount, v_bm_amount
  FROM tmp_details;

  -- Materialize filtered Payment Details (exclude DeleteDouble orphan payments)
  CREATE TEMP TABLE tmp_payments ON COMMIT DROP AS
  SELECT
    p.id_payment,
    p.kode_outlet,
    p.tanggal,
    COALESCE(p.total, 0)::NUMERIC(18,2) AS total,
    COALESCE(p.vcash, 0)::NUMERIC(18,2) AS vcash,
    COALESCE(p.vgift, 0)::NUMERIC(18,2) AS vgift,
    COALESCE(p.vredeem, 0)::NUMERIC(18,2) AS vredeem,
    COALESCE(p.vpromo, 0)::NUMERIC(18,2) AS vpromo,
    COALESCE(p.vdisc, 0)::NUMERIC(18,2) AS vdisc,
    TRIM(COALESCE(p.namapromo, '')) AS namapromo,
    UPPER(TRIM(COALESCE(p.payment1, ''))) AS payment1,
    UPPER(TRIM(COALESCE(p.bank1, ''))) AS bank1,
    COALESCE(p.vpayment1, 0)::NUMERIC(18,2) AS vpayment1,
    UPPER(TRIM(COALESCE(p.payment2, ''))) AS payment2,
    UPPER(TRIM(COALESCE(p.bank2, ''))) AS bank2,
    COALESCE(p.vpayment2, 0)::NUMERIC(18,2) AS vpayment2
  FROM public.ot_pos_trans_payment_details p
  INNER JOIN tmp_target_outlets o ON o.kode_outlet = p.kode_outlet
  WHERE p.tanggal >= p_start_date
    AND p.tanggal <= p_end_date
    AND (
      EXISTS (
        SELECT 1
        FROM public.ot_pos_trans_master m
        WHERE m.kode_outlet = p.kode_outlet
          AND m.id_payment = p.id_payment
      )
      OR EXISTS (
        SELECT 1
        FROM public.ot_pos_trans_detail d
        WHERE d.kode_outlet = p.kode_outlet
          AND d.id_payment = p.id_payment
      )
    );

  SELECT
    COALESCE(SUM(total), 0)::NUMERIC(18,2),
    COALESCE(SUM(vcash), 0)::NUMERIC(18,2),
    COALESCE(SUM(vgift), 0)::NUMERIC(18,2),
    COUNT(*) FILTER (WHERE vgift > 0)::INTEGER,
    COALESCE(SUM(vredeem), 0)::NUMERIC(18,2),
    COALESCE(SUM(vpromo), 0)::NUMERIC(18,2),
    COALESCE(SUM(vdisc), 0)::NUMERIC(18,2)
  INTO
    v_settled_revenue,
    v_cash_on_hand,
    v_gc_payment_value,
    v_gc_payment_count,
    v_redeem_value,
    v_total_promo,
    v_total_discount
  FROM tmp_payments;

  -- Materialize Drivers Fee
  CREATE TEMP TABLE tmp_drivers ON COMMIT DROP AS
  SELECT
    dr.kode_outlet,
    COALESCE(dr.total_fee, 0)::NUMERIC(18,2) AS total_fee
  FROM public.ot_pos_drivers_trans_master dr
  INNER JOIN tmp_target_outlets o ON o.kode_outlet = dr.kode_outlet
  WHERE dr.tanggal >= p_start_date
    AND dr.tanggal <= p_end_date;

  SELECT COALESCE(SUM(total_fee), 0)::NUMERIC(18,2)
  INTO v_drivers_fee
  FROM tmp_drivers;

  v_net_sales := v_gross_sales - v_total_promo - v_total_discount - v_drivers_fee;
  v_target_progress_percent := CASE
    WHEN v_total_target_sales > 0 THEN ROUND((v_gross_sales / v_total_target_sales) * 100.0, 2)
    ELSE 0
  END;

  -- Materialize Trans Master (Completed guests, RF/BM counts, Gender)
  CREATE TEMP TABLE tmp_masters ON COMMIT DROP AS
  SELECT
    m.trans_id,
    m.kode_outlet,
    m.tanggal,
    UPPER(TRIM(COALESCE(m.status_trans, ''))) AS status_trans,
    COALESCE(m.subtotal, 0)::NUMERIC(18,2) AS subtotal,
    NULLIF(TRIM(COALESCE(m.kodekaryawan, '')), '') AS kodekaryawan,
    UPPER(TRIM(COALESCE(m.gender, ''))) AS gender,
    UPPER(TRIM(COALESCE(m.promo, ''))) AS promo,
    CASE
      WHEN UPPER(TRIM(COALESCE(m.typejasa, ''))) IN ('RF', 'BM') THEN UPPER(TRIM(m.typejasa))
      WHEN UPPER(COALESCE(m.room_id, '')) LIKE '%.RF%' OR UPPER(COALESCE(m.room_id, '')) LIKE 'RF%' THEN 'RF'
      WHEN UPPER(TRIM(COALESCE(k.departemen, ''))) = 'TR' THEN 'RF'
      WHEN UPPER(TRIM(COALESCE(k.departemen, ''))) = 'TB' THEN 'BM'
      WHEN NULLIF(TRIM(COALESCE(m.room_id, '')), '') IS NOT NULL
        AND UPPER(COALESCE(m.room_id, '')) NOT LIKE '%.NONE' THEN 'BM'
      ELSE ''
    END AS resolved_service_type,
    UPPER(TRIM(COALESCE(k.departemen, ''))) AS dept,
    COALESCE(NULLIF(TRIM(k.namakaryawan), ''), m.kodekaryawan, 'Unknown') AS therapist_name
  FROM public.ot_pos_trans_master m
  INNER JOIN tmp_target_outlets o ON o.kode_outlet = m.kode_outlet
  LEFT JOIN public.ot_hrd_karyawan_info k ON k.kodekaryawan = m.kodekaryawan
  WHERE m.tanggal >= p_start_date
    AND m.tanggal <= p_end_date;

  SELECT
    COUNT(*) FILTER (WHERE status_trans IN ('PAID', 'CHECKOUT', 'FINISHED') AND subtotal > 0)::INTEGER,
    COUNT(*) FILTER (WHERE status_trans IN ('PAID', 'CHECKOUT', 'FINISHED') AND subtotal > 0 AND resolved_service_type = 'RF')::INTEGER,
    COUNT(*) FILTER (WHERE status_trans IN ('PAID', 'CHECKOUT', 'FINISHED') AND subtotal > 0 AND resolved_service_type = 'BM')::INTEGER,
    COUNT(*) FILTER (WHERE status_trans IN ('PAID', 'CHECKOUT', 'FINISHED') AND subtotal > 0 AND gender = 'F')::INTEGER,
    COUNT(*) FILTER (WHERE status_trans IN ('PAID', 'CHECKOUT', 'FINISHED') AND subtotal > 0 AND gender = 'M')::INTEGER,
    COUNT(*) FILTER (WHERE status_trans IN ('PAID', 'CHECKOUT', 'FINISHED') AND subtotal > 0 AND gender NOT IN ('F', 'M'))::INTEGER,
    COUNT(DISTINCT kodekaryawan) FILTER (WHERE status_trans IN ('PAID', 'CHECKOUT', 'FINISHED') AND subtotal > 0 AND dept = 'TR')::INTEGER,
    COUNT(DISTINCT kodekaryawan) FILTER (WHERE status_trans IN ('PAID', 'CHECKOUT', 'FINISHED') AND subtotal > 0 AND dept = 'TB')::INTEGER
  INTO
    v_completed_transactions,
    v_therapist_rf_count,
    v_therapist_bm_count,
    v_gender_f,
    v_gender_m,
    v_gender_other,
    v_distinct_served_tr,
    v_distinct_served_tb
  FROM tmp_masters;

  -- On-duty therapist-days from biometric attendance (ot_hrd_absen_harian)
  SELECT
    COUNT(*) FILTER (WHERE UPPER(TRIM(COALESCE(k.departemen, ''))) = 'TR')::INTEGER,
    COUNT(*) FILTER (WHERE UPPER(TRIM(COALESCE(k.departemen, ''))) = 'TB')::INTEGER
  INTO v_on_duty_tr, v_on_duty_tb
  FROM (
    SELECT DISTINCT a.kode_outlet, a.kodekaryawan, a.tanggal
    FROM public.ot_hrd_absen_harian a
    INNER JOIN tmp_target_outlets o ON o.kode_outlet = a.kode_outlet
    WHERE a.tanggal >= p_start_date
      AND a.tanggal <= p_end_date
      AND NULLIF(TRIM(COALESCE(a.kodekaryawan, '')), '') IS NOT NULL
  ) ab
  INNER JOIN public.ot_hrd_karyawan_info k ON k.kodekaryawan = ab.kodekaryawan;

  -- Active room counts (RF vs BM)
  SELECT
    COUNT(*) FILTER (WHERE UPPER(TRIM(COALESCE(r.jenis_jasa, ''))) = 'RF')::INTEGER,
    COUNT(*) FILTER (WHERE UPPER(TRIM(COALESCE(r.jenis_jasa, ''))) = 'BM')::INTEGER
  INTO v_room_rf_count, v_room_bm_count
  FROM public.ot_master_room r
  INNER JOIN tmp_target_outlets o ON o.kode_outlet = r.kode_outlet
  WHERE COALESCE(r.active, true) = true;

  -- Rejections materialized
  CREATE TEMP TABLE tmp_rejects ON COMMIT DROP AS
  SELECT
    rj.kode_outlet,
    COALESCE(NULLIF(TRIM(rj.jenis_jasa), ''), 'General') AS jenis_jasa,
    COALESCE(NULLIF(TRIM(rj.reason), ''), 'Kapasitas Penuh') AS reason
  FROM public.ot_pos_trans_reject rj
  INNER JOIN tmp_target_outlets o ON o.kode_outlet = rj.kode_outlet
  WHERE rj.tanggal >= p_start_date
    AND rj.tanggal <= p_end_date;

  SELECT COUNT(*)::INTEGER INTO v_total_rejections FROM tmp_rejects;

  -- 1. Outlets Breakdown JSON
  SELECT COALESCE(jsonb_agg(row_to_json(t)::JSONB ORDER BY t.gross_sales DESC, t.kode_outlet ASC), '[]'::JSONB)
  INTO v_outlets_json
  FROM (
    SELECT
      o.kode_outlet,
      o.name_outlet,
      COALESCE(d.gross_sales, 0)::NUMERIC(18,2) AS gross_sales,
      (COALESCE(d.gross_sales, 0) - COALESCE(p.total_promo, 0) - COALESCE(p.total_discount, 0) - COALESCE(dr.drivers_fee, 0))::NUMERIC(18,2) AS net_sales,
      COALESCE(p.settled_revenue, 0)::NUMERIC(18,2) AS settled_revenue,
      o.scaled_target::NUMERIC(18,2) AS target_sales,
      CASE
        WHEN o.scaled_target > 0 THEN ROUND((COALESCE(d.gross_sales, 0) / o.scaled_target) * 100.0, 2)
        ELSE 0
      END AS progress_percent,
      COALESCE(m.completed_guests, 0)::INTEGER AS completed_guests,
      COALESCE(d.mix_bj, 0)::NUMERIC(18,2) AS mix_bj,
      COALESCE(d.mix_ba, 0)::NUMERIC(18,2) AS mix_ba,
      COALESCE(d.mix_bp, 0)::NUMERIC(18,2) AS mix_bp,
      COALESCE(d.mix_bg, 0)::NUMERIC(18,2) AS mix_bg,
      COALESCE(p.cash_on_hand, 0)::NUMERIC(18,2) AS cash_on_hand,
      COALESCE(p.gc_payment, 0)::NUMERIC(18,2) AS gc_payment,
      COALESCE(dr.drivers_fee, 0)::NUMERIC(18,2) AS drivers_fee,
      COALESCE(rj.rejection_count, 0)::INTEGER AS rejection_count
    FROM tmp_target_outlets o
    LEFT JOIN (
      SELECT
        kode_outlet,
        SUM(subtotal) AS gross_sales,
        SUM(subtotal) FILTER (WHERE trans_type_id LIKE 'BJ%') AS mix_bj,
        SUM(subtotal) FILTER (WHERE trans_type_id LIKE 'BA%') AS mix_ba,
        SUM(subtotal) FILTER (WHERE trans_type_id LIKE 'BP%') AS mix_bp,
        SUM(subtotal) FILTER (WHERE trans_type_id LIKE 'BG%') AS mix_bg
      FROM tmp_details
      GROUP BY kode_outlet
    ) d ON d.kode_outlet = o.kode_outlet
    LEFT JOIN (
      SELECT
        kode_outlet,
        SUM(total) AS settled_revenue,
        SUM(vcash) AS cash_on_hand,
        SUM(vgift) AS gc_payment,
        SUM(vpromo) AS total_promo,
        SUM(vdisc) AS total_discount
      FROM tmp_payments
      GROUP BY kode_outlet
    ) p ON p.kode_outlet = o.kode_outlet
    LEFT JOIN (
      SELECT kode_outlet, SUM(total_fee) AS drivers_fee
      FROM tmp_drivers
      GROUP BY kode_outlet
    ) dr ON dr.kode_outlet = o.kode_outlet
    LEFT JOIN (
      SELECT
        kode_outlet,
        COUNT(*) FILTER (WHERE status_trans IN ('PAID', 'CHECKOUT', 'FINISHED') AND subtotal > 0) AS completed_guests
      FROM tmp_masters
      GROUP BY kode_outlet
    ) m ON m.kode_outlet = o.kode_outlet
    LEFT JOIN (
      SELECT kode_outlet, COUNT(*) AS rejection_count
      FROM tmp_rejects
      GROUP BY kode_outlet
    ) rj ON rj.kode_outlet = o.kode_outlet
  ) t;

  -- 2. Payment Methods Breakdown JSON
  SELECT COALESCE(jsonb_agg(row_to_json(pm)::JSONB ORDER BY pm.total_amount DESC), '[]'::JSONB)
  INTO v_payments_json
  FROM (
    SELECT label, SUM(tx_count)::INTEGER AS tx_count, SUM(total_amount)::NUMERIC(18,2) AS total_amount
    FROM (
      SELECT 'CASH'::TEXT AS label, COUNT(*)::INTEGER AS tx_count, COALESCE(SUM(vcash), 0)::NUMERIC(18,2) AS total_amount
      FROM tmp_payments WHERE vcash > 0
      UNION ALL
      SELECT
        TRIM('#1 ' || COALESCE(NULLIF(payment1, ''), 'CARD') || ' ' || bank1) AS label,
        COUNT(*)::INTEGER AS tx_count,
        COALESCE(SUM(vpayment1), 0)::NUMERIC(18,2) AS total_amount
      FROM tmp_payments WHERE vpayment1 > 0
      GROUP BY 1
      UNION ALL
      SELECT
        TRIM('#2 ' || COALESCE(NULLIF(payment2, ''), 'SPLIT') || ' ' || bank2) AS label,
        COUNT(*)::INTEGER AS tx_count,
        COALESCE(SUM(vpayment2), 0)::NUMERIC(18,2) AS total_amount
      FROM tmp_payments WHERE vpayment2 > 0
      GROUP BY 1
      UNION ALL
      SELECT 'GIFT CERTIFICATE (GC)'::TEXT AS label, COUNT(*)::INTEGER AS tx_count, COALESCE(SUM(vgift), 0)::NUMERIC(18,2) AS total_amount
      FROM tmp_payments WHERE vgift > 0
      UNION ALL
      SELECT 'REDEEM POINT'::TEXT AS label, COUNT(*)::INTEGER AS tx_count, COALESCE(SUM(vredeem), 0)::NUMERIC(18,2) AS total_amount
      FROM tmp_payments WHERE vredeem > 0
    ) raw_pm
    WHERE total_amount > 0
    GROUP BY label
  ) pm;

  -- 3. Promo Impact JSON
  SELECT COALESCE(jsonb_agg(row_to_json(pr)::JSONB ORDER BY pr.total_amount DESC), '[]'::JSONB)
  INTO v_promos_json
  FROM (
    SELECT
      CASE WHEN namapromo <> '' THEN namapromo ELSE 'Promo Tanpa Nama' END AS promo_name,
      COUNT(*)::INTEGER AS usage_count,
      SUM(vpromo)::NUMERIC(18,2) AS total_amount
    FROM tmp_payments
    WHERE vpromo > 0
    GROUP BY 1
  ) pr;

  -- 4. Best & Fewest Sellers (BJ & BA)
  SELECT COALESCE(jsonb_agg(row_to_json(x)::JSONB), '[]'::JSONB) INTO v_best_bj_json
  FROM (
    SELECT produk_jasa_nama AS item_name, (paket = 'Y') AS is_hh, SUM(qty)::NUMERIC(18,2) AS qty, SUM(subtotal)::NUMERIC(18,2) AS amount
    FROM tmp_details WHERE trans_type_id LIKE 'BJ%'
    GROUP BY produk_jasa_nama, (paket = 'Y')
    ORDER BY qty DESC, amount DESC LIMIT 5
  ) x;

  SELECT COALESCE(jsonb_agg(row_to_json(x)::JSONB), '[]'::JSONB) INTO v_fewest_bj_json
  FROM (
    SELECT produk_jasa_nama AS item_name, (paket = 'Y') AS is_hh, SUM(qty)::NUMERIC(18,2) AS qty, SUM(subtotal)::NUMERIC(18,2) AS amount
    FROM tmp_details WHERE trans_type_id LIKE 'BJ%'
    GROUP BY produk_jasa_nama, (paket = 'Y')
    ORDER BY qty ASC, amount ASC LIMIT 5
  ) x;

  SELECT COALESCE(jsonb_agg(row_to_json(x)::JSONB), '[]'::JSONB) INTO v_best_ba_json
  FROM (
    SELECT produk_jasa_nama AS item_name, (paket = 'Y') AS is_hh, SUM(qty)::NUMERIC(18,2) AS qty, SUM(subtotal)::NUMERIC(18,2) AS amount
    FROM tmp_details WHERE trans_type_id LIKE 'BA%'
    GROUP BY produk_jasa_nama, (paket = 'Y')
    ORDER BY qty DESC, amount DESC LIMIT 5
  ) x;

  SELECT COALESCE(jsonb_agg(row_to_json(x)::JSONB), '[]'::JSONB) INTO v_fewest_ba_json
  FROM (
    SELECT produk_jasa_nama AS item_name, (paket = 'Y') AS is_hh, SUM(qty)::NUMERIC(18,2) AS qty, SUM(subtotal)::NUMERIC(18,2) AS amount
    FROM tmp_details WHERE trans_type_id LIKE 'BA%'
    GROUP BY produk_jasa_nama, (paket = 'Y')
    ORDER BY qty ASC, amount ASC LIMIT 5
  ) x;

  -- 5. Top & Bottom Therapists (by handled guests)
  SELECT COALESCE(jsonb_agg(row_to_json(t)::JSONB), '[]'::JSONB) INTO v_top_therapists_json
  FROM (
    SELECT kodekaryawan, therapist_name, kode_outlet, dept, COUNT(*)::INTEGER AS guest_count
    FROM tmp_masters
    WHERE status_trans IN ('PAID', 'CHECKOUT', 'FINISHED') AND subtotal > 0 AND kodekaryawan IS NOT NULL
    GROUP BY kodekaryawan, therapist_name, kode_outlet, dept
    ORDER BY guest_count DESC, kodekaryawan ASC LIMIT 5
  ) t;

  SELECT COALESCE(jsonb_agg(row_to_json(t)::JSONB), '[]'::JSONB) INTO v_bottom_therapists_json
  FROM (
    SELECT kodekaryawan, therapist_name, kode_outlet, dept, COUNT(*)::INTEGER AS guest_count
    FROM tmp_masters
    WHERE status_trans IN ('PAID', 'CHECKOUT', 'FINISHED') AND subtotal > 0 AND kodekaryawan IS NOT NULL
    GROUP BY kodekaryawan, therapist_name, kode_outlet, dept
    ORDER BY guest_count ASC, kodekaryawan ASC LIMIT 5
  ) t;

  -- 6. Rejections by Service & Reason
  SELECT COALESCE(jsonb_agg(row_to_json(rs)::JSONB ORDER BY rs.count DESC), '[]'::JSONB) INTO v_rej_service_json
  FROM (
    SELECT jenis_jasa, COUNT(*)::INTEGER AS count
    FROM tmp_rejects
    GROUP BY jenis_jasa
  ) rs;

  SELECT COALESCE(jsonb_agg(row_to_json(rr)::JSONB ORDER BY rr.count DESC), '[]'::JSONB) INTO v_rej_reason_json
  FROM (
    SELECT reason, jenis_jasa, COUNT(*)::INTEGER AS count
    FROM tmp_rejects
    GROUP BY reason, jenis_jasa
  ) rr;

  -- 7. Monthly Trend YTD (Januari s/d bulan p_end_date; exclude unpaid/void ghost rows)
  SELECT COALESCE(jsonb_agg(row_to_json(tr)::JSONB ORDER BY tr.month_index ASC), '[]'::JSONB)
  INTO v_trend_ytd_json
  FROM (
    WITH months AS (
      SELECT
        gs AS month_index,
        (ARRAY['Januari','Februari','Maret','April','Mei','Juni','Juli','Agustus','September','Oktober','November','Desember'])[gs] || ' ' || v_target_year::TEXT AS month_label
      FROM generate_series(1, EXTRACT(MONTH FROM p_end_date)::INTEGER) AS gs
    ),
    monthly_sales AS (
      SELECT
        EXTRACT(MONTH FROM d.tanggal)::INTEGER AS month_index,
        COALESCE(SUM(d.subtotal), 0)::NUMERIC(18,2) AS total_sales
      FROM public.ot_pos_trans_detail d
      INNER JOIN tmp_target_outlets o ON o.kode_outlet = d.kode_outlet
      WHERE d.tanggal >= v_ytd_start
        AND d.tanggal <= v_ytd_end
        AND NULLIF(TRIM(COALESCE(d.id_payment, '')), '') IS NOT NULL
        AND (d.taked IS NULL OR UPPER(TRIM(d.taked)) NOT IN ('Y', 'T'))
      GROUP BY 1
    ),
    max_val AS (
      SELECT GREATEST(COALESCE(MAX(total_sales), 0), 1)::NUMERIC(18,2) AS max_sales FROM monthly_sales
    )
    SELECT
      m.month_index,
      m.month_label,
      COALESCE(ms.total_sales, 0)::NUMERIC(18,2) AS total_sales,
      ROUND((COALESCE(ms.total_sales, 0) / mv.max_sales) * 100.0, 1) AS percent_of_max
    FROM months m
    LEFT JOIN monthly_sales ms ON ms.month_index = m.month_index
    CROSS JOIN max_val mv
  ) tr;

  RETURN jsonb_build_object(
    'metadata', jsonb_build_object(
      'start_date', p_start_date,
      'end_date', p_end_date,
      'kode_outlet', v_outlet_filter,
      'total_days', v_total_days,
      'active_outlet_count', v_active_outlet_count,
      'generated_at_wib', to_char(now() AT TIME ZONE 'Asia/Jakarta', 'YYYY-MM-DD HH24:MI:SS') || ' WIB'
    ),
    'summary', jsonb_build_object(
      'gross_sales', v_gross_sales,
      'total_promo', v_total_promo,
      'total_discount', v_total_discount,
      'drivers_fee', v_drivers_fee,
      'net_sales', v_net_sales,
      'settled_revenue', v_settled_revenue,
      'cash_on_hand', v_cash_on_hand,
      'gc_payment_value', v_gc_payment_value,
      'gc_payment_count', v_gc_payment_count,
      'redeem_value', v_redeem_value,
      'completed_transactions', v_completed_transactions,
      'total_rejections', v_total_rejections,
      'total_target_sales', v_total_target_sales,
      'target_progress_percent', v_target_progress_percent
    ),
    'category_breakdown', jsonb_build_object(
      'bj_amount', v_bj_amount,
      'bj_qty', v_bj_qty,
      'ba_amount', v_ba_amount,
      'ba_qty', v_ba_qty,
      'bp_amount', v_bp_amount,
      'bp_qty', v_bp_qty,
      'bp_beverage_amount', v_bp_beverage_amount,
      'bp_non_beverage_amount', v_bp_non_beverage_amount,
      'bg_amount', v_bg_amount,
      'bg_qty', v_bg_qty,
      'rf_amount', v_rf_amount,
      'bm_amount', v_bm_amount
    ),
    'outlets', v_outlets_json,
    'payment_methods', v_payments_json,
    'promo_impact', v_promos_json,
    'operational_metrics', jsonb_build_object(
      'therapist_rf_count', v_therapist_rf_count,
      'therapist_bm_count', v_therapist_bm_count,
      'on_duty_tr', v_on_duty_tr,
      'on_duty_tb', v_on_duty_tb,
      'distinct_served_tr', v_distinct_served_tr,
      'distinct_served_tb', v_distinct_served_tb,
      'therapist_ratio_rf', COALESCE(ROUND(v_therapist_rf_count::NUMERIC / NULLIF(v_on_duty_tr, 0), 2), 0),
      'therapist_ratio_bm', COALESCE(ROUND(v_therapist_bm_count::NUMERIC / NULLIF(v_on_duty_tb, 0), 2), 0),
      'room_rf_count', v_room_rf_count,
      'room_bm_count', v_room_bm_count,
      'productivity_rp_per_room_rf', COALESCE(ROUND(v_rf_amount / NULLIF(v_room_rf_count, 0), 2), 0),
      'productivity_rp_per_room_bm', COALESCE(ROUND(v_bm_amount / NULLIF(v_room_bm_count, 0), 2), 0),
      'productivity_rp_per_tr_rf', COALESCE(ROUND(v_rf_amount / NULLIF(v_distinct_served_tr, 0), 2), 0),
      'productivity_rp_per_tr_bm', COALESCE(ROUND(v_bm_amount / NULLIF(v_distinct_served_tb, 0), 2), 0),
      'guest_gender', jsonb_build_object('F', v_gender_f, 'M', v_gender_m, 'OTHER', v_gender_other),
      'best_sellers_bj', v_best_bj_json,
      'fewest_sellers_bj', v_fewest_bj_json,
      'best_sellers_ba', v_best_ba_json,
      'fewest_sellers_ba', v_fewest_ba_json,
      'top_therapists', v_top_therapists_json,
      'bottom_therapists', v_bottom_therapists_json,
      'rejections_by_service', v_rej_service_json,
      'rejections_by_reason', v_rej_reason_json
    ),
    'monthly_trend_ytd', v_trend_ytd_json
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_pos_consolidated_report(DATE, DATE, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_pos_consolidated_report(DATE, DATE, TEXT) TO service_role;

-- ------------------------------------------------------------------------------
-- 2. RPC: reconcile_pos_day_deletions (Lapis 2 - Daily Deletion Reconciliation)
-- ------------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.reconcile_pos_day_deletions(TEXT, DATE, BIGINT[], TEXT[]);

CREATE OR REPLACE FUNCTION public.reconcile_pos_day_deletions(
  p_kode_outlet TEXT,
  p_tanggal DATE,
  p_valid_detail_autonums BIGINT[],
  p_valid_payment_ids TEXT[]
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_outlet TEXT;
  v_today_wib DATE;
  v_paid_master_count INTEGER := 0;
  v_deleted_details INTEGER := 0;
  v_deleted_payment_details INTEGER := 0;
  v_deleted_payments INTEGER := 0;
BEGIN
  v_outlet := NULLIF(TRIM(COALESCE(p_kode_outlet, '')), '');
  IF v_outlet IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.master_outlet mo WHERE mo.kode_outlet = v_outlet
  ) THEN
    RAISE EXCEPTION 'Invalid or unknown p_kode_outlet: %', p_kode_outlet;
  END IF;

  IF p_tanggal IS NULL THEN
    RAISE EXCEPTION 'p_tanggal is required.';
  END IF;

  v_today_wib := (now() AT TIME ZONE 'Asia/Jakarta')::DATE;
  IF p_tanggal < (v_today_wib - 45) OR p_tanggal > (v_today_wib + 1) THEN
    RAISE EXCEPTION 'p_tanggal (%) is outside allowed rolling reconciliation window (% to %).',
      p_tanggal, (v_today_wib - 45), (v_today_wib + 1);
  END IF;

  IF p_valid_detail_autonums IS NULL THEN
    RAISE EXCEPTION 'p_valid_detail_autonums must not be NULL.';
  END IF;
  IF p_valid_payment_ids IS NULL THEN
    RAISE EXCEPTION 'p_valid_payment_ids must not be NULL.';
  END IF;

  -- Circuit-breaker guard: never wipe details if local sent empty list while cloud has PAID masters
  SELECT COUNT(*)::INTEGER
  INTO v_paid_master_count
  FROM public.ot_pos_trans_master m
  WHERE m.kode_outlet = v_outlet
    AND m.tanggal = p_tanggal
    AND UPPER(TRIM(COALESCE(m.status_trans, ''))) IN ('PAID', 'CHECKOUT', 'FINISHED');

  IF v_paid_master_count > 0 AND COALESCE(cardinality(p_valid_detail_autonums), 0) = 0 THEN
    RETURN jsonb_build_object(
      'success', true,
      'skipped', true,
      'reason', 'EMPTY_DETAIL_LIST_GUARD',
      'kode_outlet', v_outlet,
      'tanggal', p_tanggal,
      'deleted_details', 0,
      'deleted_payment_details', 0,
      'deleted_payments', 0
    );
  END IF;

  -- 1. Delete voided/orphaned detail rows no longer present in local MySQL trans_detail
  DELETE FROM public.ot_pos_trans_detail d
  WHERE d.kode_outlet = v_outlet
    AND d.tanggal = p_tanggal
    AND NOT (d.local_autonum::BIGINT = ANY(p_valid_detail_autonums))
    AND (
      NULLIF(TRIM(COALESCE(d.id_payment, '')), '') IS NULL
      OR NOT EXISTS (
        SELECT 1
        FROM public.ot_pos_trans_master m
        WHERE m.kode_outlet = v_outlet
          AND m.id_payment = d.id_payment
      )
    )
    AND (p_tanggal < v_today_wib OR d.created_at < now() - INTERVAL '5 minutes');
  GET DIAGNOSTICS v_deleted_details = ROW_COUNT;

  -- 2. Delete DeleteDouble-orphaned payment detail rows no longer present in local MySQL
  DELETE FROM public.ot_pos_trans_payment_details pd
  WHERE pd.kode_outlet = v_outlet
    AND pd.tanggal = p_tanggal
    AND NOT (pd.id_payment = ANY(p_valid_payment_ids))
    AND NOT EXISTS (
      SELECT 1
      FROM public.ot_pos_trans_master m
      WHERE m.kode_outlet = v_outlet
        AND m.id_payment = pd.id_payment
    )
    AND NOT EXISTS (
      SELECT 1
      FROM public.ot_pos_trans_detail d
      WHERE d.kode_outlet = v_outlet
        AND d.id_payment = pd.id_payment
    )
    AND (p_tanggal < v_today_wib OR pd.created_at < now() - INTERVAL '5 minutes');
  GET DIAGNOSTICS v_deleted_payment_details = ROW_COUNT;

  -- 3. Delete DeleteDouble-orphaned payment header rows no longer present in local MySQL
  DELETE FROM public.ot_pos_trans_payment pm
  WHERE pm.kode_outlet = v_outlet
    AND pm.tanggal = p_tanggal
    AND NOT (pm.id_payment = ANY(p_valid_payment_ids))
    AND NOT EXISTS (
      SELECT 1
      FROM public.ot_pos_trans_master m
      WHERE m.kode_outlet = v_outlet
        AND m.id_payment = pm.id_payment
    )
    AND NOT EXISTS (
      SELECT 1
      FROM public.ot_pos_trans_detail d
      WHERE d.kode_outlet = v_outlet
        AND d.id_payment = pm.id_payment
    )
    AND (p_tanggal < v_today_wib OR pm.created_at < now() - INTERVAL '5 minutes');
  GET DIAGNOSTICS v_deleted_payments = ROW_COUNT;

  RETURN jsonb_build_object(
    'success', true,
    'skipped', false,
    'kode_outlet', v_outlet,
    'tanggal', p_tanggal,
    'deleted_details', v_deleted_details,
    'deleted_payment_details', v_deleted_payment_details,
    'deleted_payments', v_deleted_payments
  );
END;
$$;

REVOKE ALL ON FUNCTION public.reconcile_pos_day_deletions(TEXT, DATE, BIGINT[], TEXT[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.reconcile_pos_day_deletions(TEXT, DATE, BIGINT[], TEXT[]) TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';
