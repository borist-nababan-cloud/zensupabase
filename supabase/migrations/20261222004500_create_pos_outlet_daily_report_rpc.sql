-- ==============================================================================
-- Migration: Create Per-Outlet Daily POS Report RPC for n8n (H-1)
-- Date: 2026-12-22
-- Description:
--   Creates public.get_pos_outlet_daily_report(p_date DATE, p_kode_outlet TEXT)
--   SECURITY DEFINER, strictly restricted to service_role ONLY.
--
--   Includes:
--     1. Core Sales & KPI (Gross, Promo, Disc, Drivers, Net, Settled, Cash,
--        Target Progress, Average Ticket Size, H-7 Comparison, MTD vs Target)
--     2. Category Mix (BJ, BA, BP Beverage/Non-Beverage, BG, RF/BM)
--     3. Top 10 Best Sellers per category (BJ, BA, BP, BG) with Happy Hour flag
--     4. Payment Methods & Promo Impact (hardened against orphan payments)
--     5. Operations (RF/BM Count, On-Duty TR/TB, Therapist Ratio, Room Ratio,
--        Gender, Booking vs Walk-In Share, Zen Member Share, By Request Rate)
--     6. Top Therapists split RF (TR) Top 3 & BM (TB) Top 3 (No Rp amounts):
--        Most By Request & Most Treatment (Name, Kode, ID Karyawan)
--     7. Booking Summary by TOTAL GUESTS (Completed, Cancelled, No Show, Open)
--     8. Guest Ratings (Total Points, Overall + 3D Averages, Bad Rating Alerts)
--     9. Peak Hours & Hourly Distribution (start_time of completed guests)
--    10. Walk-In Rejections (by service & Top 5 reasons)
--    11. GC Activity (Sold POS, Compliment Activated, Redeemed, Cross-Outlet)
--    12. Operational Alerts (hrd_tr_faults & crm_wa_sessions status)
--
--   Avoids untyped RECORD variables completely (SQLSTATE 55000 immune).
-- ==============================================================================

SET ROLE postgres;

DROP FUNCTION IF EXISTS public.get_pos_outlet_daily_report(DATE, TEXT);

CREATE OR REPLACE FUNCTION public.get_pos_outlet_daily_report(
    p_date DATE,
    p_kode_outlet TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_outlet TEXT := NULLIF(TRIM(COALESCE(p_kode_outlet, '')), '');
    v_outlet_name TEXT := '';
    v_outlet_city TEXT := '';
    v_outlet_province TEXT := '';
    v_tz_name TEXT := 'Asia/Jakarta';
    v_tz_label TEXT := 'WIB';

    v_h7_date DATE;
    v_mtd_start DATE;
    v_mtd_days INTEGER := 1;
    v_days_in_month INTEGER := 30;
    v_target_year INTEGER;

    v_daily_target NUMERIC(18,2) := 5000000;
    v_monthly_target NUMERIC(18,2) := 150000000;
    v_mtd_target_to_date NUMERIC(18,2) := 5000000;

    v_gross_sales NUMERIC(18,2) := 0;
    v_total_promo NUMERIC(18,2) := 0;
    v_total_discount NUMERIC(18,2) := 0;
    v_drivers_fee NUMERIC(18,2) := 0;
    v_net_sales NUMERIC(18,2) := 0;
    v_settled_revenue NUMERIC(18,2) := 0;
    v_cash_on_hand NUMERIC(18,2) := 0;
    v_gc_payment_value NUMERIC(18,2) := 0;
    v_redeem_value NUMERIC(18,2) := 0;

    v_completed_tx INTEGER := 0;
    v_avg_ticket NUMERIC(18,2) := 0;
    v_target_progress_pct NUMERIC(10,2) := 0;

    v_h7_gross_sales NUMERIC(18,2) := 0;
    v_h7_completed_tx INTEGER := 0;
    v_h7_growth_pct NUMERIC(10,2) := 0;

    v_mtd_gross_sales NUMERIC(18,2) := 0;
    v_mtd_progress_to_date_pct NUMERIC(10,2) := 0;
    v_mtd_progress_monthly_pct NUMERIC(10,2) := 0;
    v_mtd_avg_daily NUMERIC(18,2) := 0;

    v_bj_amount NUMERIC(18,2) := 0;
    v_bj_qty NUMERIC(18,2) := 0;
    v_ba_amount NUMERIC(18,2) := 0;
    v_ba_qty NUMERIC(18,2) := 0;
    v_bp_amount NUMERIC(18,2) := 0;
    v_bp_qty NUMERIC(18,2) := 0;
    v_bp_bev_amount NUMERIC(18,2) := 0;
    v_bp_non_bev_amount NUMERIC(18,2) := 0;
    v_bg_amount NUMERIC(18,2) := 0;
    v_bg_qty NUMERIC(18,2) := 0;
    v_rf_amount NUMERIC(18,2) := 0;
    v_bm_amount NUMERIC(18,2) := 0;

    v_rf_tx_count INTEGER := 0;
    v_bm_tx_count INTEGER := 0;
    v_on_duty_tr INTEGER := 0;
    v_on_duty_tb INTEGER := 0;
    v_room_rf_count INTEGER := 0;
    v_room_bm_count INTEGER := 0;
    v_gender_f INTEGER := 0;
    v_gender_m INTEGER := 0;
    v_gender_other INTEGER := 0;
    v_booking_guest_count INTEGER := 0;
    v_walkin_guest_count INTEGER := 0;
    v_member_guest_count INTEGER := 0;
    v_by_request_count INTEGER := 0;

    v_top_items_bj JSONB := '[]'::JSONB;
    v_top_items_ba JSONB := '[]'::JSONB;
    v_top_items_bp JSONB := '[]'::JSONB;
    v_top_items_bg JSONB := '[]'::JSONB;

    v_payments_json JSONB := '[]'::JSONB;
    v_promos_json JSONB := '[]'::JSONB;

    v_most_req_rf JSONB := '[]'::JSONB;
    v_most_req_bm JSONB := '[]'::JSONB;
    v_most_tr_rf JSONB := '[]'::JSONB;
    v_most_tr_bm JSONB := '[]'::JSONB;

    v_bk_total_guests INTEGER := 0;
    v_bk_total_bookings INTEGER := 0;
    v_bk_completed_guests INTEGER := 0;
    v_bk_completed_bookings INTEGER := 0;
    v_bk_cancelled_guests INTEGER := 0;
    v_bk_cancelled_bookings INTEGER := 0;
    v_bk_no_show_guests INTEGER := 0;
    v_bk_no_show_bookings INTEGER := 0;
    v_bk_open_guests INTEGER := 0;
    v_bk_open_bookings INTEGER := 0;

    v_gr_total_sub INTEGER := 0;
    v_gr_total_points NUMERIC(12,2) := 0;
    v_gr_avg_overall NUMERIC(6,2) := 0;
    v_gr_avg_outlet NUMERIC(6,2) := 0;
    v_gr_avg_therapist NUMERIC(6,2) := 0;
    v_gr_avg_room NUMERIC(6,2) := 0;
    v_gr_bad_count INTEGER := 0;
    v_gr_bad_highlights JSONB := '[]'::JSONB;

    v_peak_hour_label TEXT := '-';
    v_peak_hour_guests INTEGER := 0;
    v_peak_hour_share_pct NUMERIC(10,2) := 0;
    v_off_peak_hour_label TEXT := '-';
    v_off_peak_hour_guests INTEGER := 0;
    v_hourly_json JSONB := '[]'::JSONB;

    v_rej_total INTEGER := 0;
    v_rej_by_service JSONB := '[]'::JSONB;
    v_rej_by_reason JSONB := '[]'::JSONB;

    v_gc_sold_count INTEGER := 0;
    v_gc_sold_value NUMERIC(18,2) := 0;
    v_gc_compliment_count INTEGER := 0;
    v_gc_redeemed_count INTEGER := 0;
    v_gc_redeemed_value NUMERIC(18,2) := 0;
    v_gc_cross_outlet_count INTEGER := 0;

    v_faults_count INTEGER := 0;
    v_faults_total_points INTEGER := 0;
    v_faults_items JSONB := '[]'::JSONB;

    v_wa_status TEXT := 'UNKNOWN';
    v_wa_phone TEXT := NULL;
    v_wa_last_connected TIMESTAMPTZ := NULL;
    v_wa_last_error TEXT := NULL;
BEGIN
    IF p_date IS NULL OR v_outlet IS NULL THEN
        RAISE EXCEPTION 'p_date and p_kode_outlet are required.' USING ERRCODE = '22023';
    END IF;

    SELECT
        mo.name_outlet,
        COALESCE(mo.city, ''),
        COALESCE(mo.province, '')
    INTO v_outlet_name, v_outlet_city, v_outlet_province
    FROM public.master_outlet mo
    WHERE mo.kode_outlet = v_outlet
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Outlet % not found in master_outlet.', v_outlet USING ERRCODE = '22023';
    END IF;

    IF v_outlet IN ('107', '110', '115') THEN
        v_tz_name := 'Asia/Makassar';
        v_tz_label := 'WITA';
    ELSE
        v_tz_name := 'Asia/Jakarta';
        v_tz_label := 'WIB';
    END IF;

    v_h7_date := p_date - 7;
    v_mtd_start := date_trunc('month', p_date)::DATE;
    v_mtd_days := (p_date - v_mtd_start) + 1;
    v_days_in_month := EXTRACT(DAY FROM (date_trunc('month', p_date) + INTERVAL '1 month - 1 day'))::INTEGER;
    v_target_year := EXTRACT(YEAR FROM p_date)::INTEGER;

    SELECT
        COALESCE(t.target_harian, 5000000)::NUMERIC(18,2),
        COALESCE(t.target_bulanan, COALESCE(t.target_harian, 5000000) * v_days_in_month)::NUMERIC(18,2)
    INTO v_daily_target, v_monthly_target
    FROM public.master_outlet_sales_targets t
    WHERE t.kode_outlet = v_outlet
      AND t.year = v_target_year
    LIMIT 1;

    IF NOT FOUND THEN
        v_daily_target := 5000000;
        v_monthly_target := 5000000 * v_days_in_month;
    END IF;

    v_mtd_target_to_date := v_daily_target * v_mtd_days;

    -- 1. Materialize paid & non-voided POS detail rows for target date
    CREATE TEMP TABLE tmp_od_details ON COMMIT DROP AS
    SELECT
        UPPER(COALESCE(d.trans_type_id, '')) AS trans_type_id,
        COALESCE(NULLIF(TRIM(d.produk_jasa_nama), ''), 'Item Tanpa Nama') AS produk_jasa_nama,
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
    WHERE d.kode_outlet = v_outlet
      AND d.tanggal = p_date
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
        v_bp_bev_amount, v_bp_non_bev_amount,
        v_bg_amount, v_bg_qty,
        v_rf_amount, v_bm_amount
    FROM tmp_od_details;

    -- 2. H-7 and MTD gross sales (consistent void filtering)
    SELECT COALESCE(SUM(COALESCE(d.subtotal, 0)), 0)::NUMERIC(18,2)
    INTO v_h7_gross_sales
    FROM public.ot_pos_trans_detail d
    WHERE d.kode_outlet = v_outlet
      AND d.tanggal = v_h7_date
      AND NULLIF(TRIM(COALESCE(d.id_payment, '')), '') IS NOT NULL
      AND (d.taked IS NULL OR UPPER(TRIM(d.taked)) NOT IN ('Y', 'T'));

    SELECT COUNT(*)::INTEGER
    INTO v_h7_completed_tx
    FROM public.ot_pos_trans_master m
    WHERE m.kode_outlet = v_outlet
      AND m.tanggal = v_h7_date
      AND UPPER(TRIM(COALESCE(m.status_trans, ''))) IN ('PAID', 'CHECKOUT', 'FINISHED')
      AND COALESCE(m.subtotal, 0) > 0;

    SELECT COALESCE(SUM(COALESCE(d.subtotal, 0)), 0)::NUMERIC(18,2)
    INTO v_mtd_gross_sales
    FROM public.ot_pos_trans_detail d
    WHERE d.kode_outlet = v_outlet
      AND d.tanggal >= v_mtd_start
      AND d.tanggal <= p_date
      AND NULLIF(TRIM(COALESCE(d.id_payment, '')), '') IS NOT NULL
      AND (d.taked IS NULL OR UPPER(TRIM(d.taked)) NOT IN ('Y', 'T'));

    -- 3. Payment details (exclude DeleteDouble orphan payments)
    CREATE TEMP TABLE tmp_od_payments ON COMMIT DROP AS
    SELECT
        p.id_payment,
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
    WHERE p.kode_outlet = v_outlet
      AND p.tanggal = p_date
      AND (
          EXISTS (
              SELECT 1 FROM public.ot_pos_trans_master m
              WHERE m.kode_outlet = p.kode_outlet
                AND m.id_payment = p.id_payment
          )
          OR EXISTS (
              SELECT 1 FROM public.ot_pos_trans_detail d
              WHERE d.kode_outlet = p.kode_outlet
                AND d.id_payment = p.id_payment
          )
      );

    SELECT
        COALESCE(SUM(total), 0)::NUMERIC(18,2),
        COALESCE(SUM(vcash), 0)::NUMERIC(18,2),
        COALESCE(SUM(vgift), 0)::NUMERIC(18,2),
        COALESCE(SUM(vredeem), 0)::NUMERIC(18,2),
        COALESCE(SUM(vpromo), 0)::NUMERIC(18,2),
        COALESCE(SUM(vdisc), 0)::NUMERIC(18,2)
    INTO
        v_settled_revenue,
        v_cash_on_hand,
        v_gc_payment_value,
        v_redeem_value,
        v_total_promo,
        v_total_discount
    FROM tmp_od_payments;

    -- Drivers fee
    SELECT COALESCE(SUM(COALESCE(dr.total_fee, 0)), 0)::NUMERIC(18,2)
    INTO v_drivers_fee
    FROM public.ot_pos_drivers_trans_master dr
    WHERE dr.kode_outlet = v_outlet
      AND dr.tanggal = p_date;

    v_net_sales := v_gross_sales - v_total_promo - v_total_discount - v_drivers_fee;
    v_target_progress_pct := CASE WHEN v_daily_target > 0 THEN ROUND((v_gross_sales / v_daily_target) * 100.0, 2) ELSE 0 END;
    v_h7_growth_pct := CASE WHEN v_h7_gross_sales > 0 THEN ROUND(((v_gross_sales - v_h7_gross_sales) / v_h7_gross_sales) * 100.0, 2) ELSE 0 END;
    v_mtd_progress_to_date_pct := CASE WHEN v_mtd_target_to_date > 0 THEN ROUND((v_mtd_gross_sales / v_mtd_target_to_date) * 100.0, 2) ELSE 0 END;
    v_mtd_progress_monthly_pct := CASE WHEN v_monthly_target > 0 THEN ROUND((v_mtd_gross_sales / v_monthly_target) * 100.0, 2) ELSE 0 END;
    v_mtd_avg_daily := CASE WHEN v_mtd_days > 0 THEN ROUND(v_mtd_gross_sales / v_mtd_days, 0) ELSE 0 END;

    -- 4. Top 10 Best Sellers per category (Opsi B)
    SELECT COALESCE(jsonb_agg(row_to_json(x)::JSONB), '[]'::JSONB) INTO v_top_items_bj
    FROM (
        SELECT produk_jasa_nama AS name, (paket = 'Y') AS is_hh, SUM(qty)::NUMERIC(18,2) AS qty, SUM(subtotal)::NUMERIC(18,2) AS subtotal
        FROM tmp_od_details WHERE trans_type_id LIKE 'BJ%'
        GROUP BY produk_jasa_nama, (paket = 'Y')
        ORDER BY subtotal DESC, qty DESC LIMIT 10
    ) x;

    SELECT COALESCE(jsonb_agg(row_to_json(x)::JSONB), '[]'::JSONB) INTO v_top_items_ba
    FROM (
        SELECT produk_jasa_nama AS name, (paket = 'Y') AS is_hh, SUM(qty)::NUMERIC(18,2) AS qty, SUM(subtotal)::NUMERIC(18,2) AS subtotal
        FROM tmp_od_details WHERE trans_type_id LIKE 'BA%'
        GROUP BY produk_jasa_nama, (paket = 'Y')
        ORDER BY subtotal DESC, qty DESC LIMIT 10
    ) x;

    SELECT COALESCE(jsonb_agg(row_to_json(x)::JSONB), '[]'::JSONB) INTO v_top_items_bp
    FROM (
        SELECT produk_jasa_nama AS name, (paket = 'Y') AS is_hh, SUM(qty)::NUMERIC(18,2) AS qty, SUM(subtotal)::NUMERIC(18,2) AS subtotal
        FROM tmp_od_details WHERE trans_type_id LIKE 'BP%'
        GROUP BY produk_jasa_nama, (paket = 'Y')
        ORDER BY subtotal DESC, qty DESC LIMIT 10
    ) x;

    SELECT COALESCE(jsonb_agg(row_to_json(x)::JSONB), '[]'::JSONB) INTO v_top_items_bg
    FROM (
        SELECT produk_jasa_nama AS name, (paket = 'Y') AS is_hh, SUM(qty)::NUMERIC(18,2) AS qty, SUM(subtotal)::NUMERIC(18,2) AS subtotal
        FROM tmp_od_details WHERE trans_type_id LIKE 'BG%'
        GROUP BY produk_jasa_nama, (paket = 'Y')
        ORDER BY subtotal DESC, qty DESC LIMIT 10
    ) x;

    -- 5. Payment methods & Promos
    SELECT COALESCE(jsonb_agg(row_to_json(pm)::JSONB ORDER BY pm.amount DESC), '[]'::JSONB)
    INTO v_payments_json
    FROM (
        SELECT label, SUM(tx_count)::INTEGER AS tx_count, SUM(amount)::NUMERIC(18,2) AS amount
        FROM (
            SELECT 'CASH'::TEXT AS label, COUNT(*)::INTEGER AS tx_count, COALESCE(SUM(vcash), 0)::NUMERIC(18,2) AS amount
            FROM tmp_od_payments WHERE vcash > 0
            UNION ALL
            SELECT TRIM('#1 ' || COALESCE(NULLIF(payment1, ''), 'CARD') || ' ' || bank1) AS label,
                   COUNT(*)::INTEGER, COALESCE(SUM(vpayment1), 0)::NUMERIC(18,2)
            FROM tmp_od_payments WHERE vpayment1 > 0 GROUP BY 1
            UNION ALL
            SELECT TRIM('#2 ' || COALESCE(NULLIF(payment2, ''), 'SPLIT') || ' ' || bank2) AS label,
                   COUNT(*)::INTEGER, COALESCE(SUM(vpayment2), 0)::NUMERIC(18,2)
            FROM tmp_od_payments WHERE vpayment2 > 0 GROUP BY 1
            UNION ALL
            SELECT 'GIFT CERTIFICATE (GC)'::TEXT, COUNT(*)::INTEGER, COALESCE(SUM(vgift), 0)::NUMERIC(18,2)
            FROM tmp_od_payments WHERE vgift > 0
            UNION ALL
            SELECT 'REDEEM POINT'::TEXT, COUNT(*)::INTEGER, COALESCE(SUM(vredeem), 0)::NUMERIC(18,2)
            FROM tmp_od_payments WHERE vredeem > 0
        ) raw_pm
        WHERE amount > 0
        GROUP BY label
    ) pm;

    SELECT COALESCE(jsonb_agg(row_to_json(pr)::JSONB ORDER BY pr.amount DESC), '[]'::JSONB)
    INTO v_promos_json
    FROM (
        SELECT
            CASE WHEN namapromo <> '' AND UPPER(namapromo) <> '(NONE)' THEN namapromo ELSE 'Promo Tanpa Nama' END AS name,
            COUNT(*)::INTEGER AS usage_count,
            SUM(vpromo)::NUMERIC(18,2) AS amount
        FROM tmp_od_payments
        WHERE vpromo > 0
          AND UPPER(TRIM(COALESCE(namapromo, ''))) <> '(NONE)'
        GROUP BY 1
    ) pr;

    -- 6. Trans master (Operations, Therapists, Booking/Member Share, Peak Hours)
    CREATE TEMP TABLE tmp_od_masters ON COMMIT DROP AS
    SELECT
        m.trans_id,
        m.start_time,
        UPPER(TRIM(COALESCE(m.status_trans, ''))) AS status_trans,
        COALESCE(m.subtotal, 0)::NUMERIC(18,2) AS subtotal,
        NULLIF(TRIM(COALESCE(m.kodekaryawan, '')), '') AS kodekaryawan,
        COALESCE(NULLIF(TRIM(k.idkaryawan), ''), '-') AS idkaryawan,
        COALESCE(NULLIF(TRIM(k.namakaryawan), ''), NULLIF(TRIM(m.kodekaryawan), ''), 'Unknown') AS namakaryawan,
        UPPER(TRIM(COALESCE(k.departemen, ''))) AS dept,
        UPPER(TRIM(COALESCE(m.gender, ''))) AS gender,
        UPPER(TRIM(COALESCE(m.byrequest, ''))) AS byrequest,
        (m.booking_id IS NOT NULL OR NULLIF(TRIM(COALESCE(m.book_number, '')), '') IS NOT NULL) AS is_booking,
        (m.member_id IS NOT NULL) AS is_member,
        CASE
            WHEN UPPER(TRIM(COALESCE(m.typejasa, ''))) IN ('RF', 'BM') THEN UPPER(TRIM(m.typejasa))
            WHEN UPPER(COALESCE(m.room_id, '')) LIKE '%.RF%' OR UPPER(COALESCE(m.room_id, '')) LIKE 'RF%' THEN 'RF'
            WHEN UPPER(TRIM(COALESCE(k.departemen, ''))) = 'TR' THEN 'RF'
            WHEN UPPER(TRIM(COALESCE(k.departemen, ''))) = 'TB' THEN 'BM'
            WHEN NULLIF(TRIM(COALESCE(m.room_id, '')), '') IS NOT NULL
                AND UPPER(COALESCE(m.room_id, '')) NOT LIKE '%.NONE' THEN 'BM'
            ELSE ''
        END AS resolved_service_type
    FROM public.ot_pos_trans_master m
    LEFT JOIN public.ot_hrd_karyawan_info k ON k.kodekaryawan = m.kodekaryawan
    WHERE m.kode_outlet = v_outlet
      AND m.tanggal = p_date
      AND UPPER(TRIM(COALESCE(m.status_trans, ''))) IN ('PAID', 'CHECKOUT', 'FINISHED')
      AND COALESCE(m.subtotal, 0) > 0;

    SELECT
        COUNT(*)::INTEGER,
        COUNT(*) FILTER (WHERE resolved_service_type = 'RF')::INTEGER,
        COUNT(*) FILTER (WHERE resolved_service_type = 'BM')::INTEGER,
        COUNT(*) FILTER (WHERE gender = 'F')::INTEGER,
        COUNT(*) FILTER (WHERE gender = 'M')::INTEGER,
        COUNT(*) FILTER (WHERE gender NOT IN ('F', 'M'))::INTEGER,
        COUNT(*) FILTER (WHERE is_booking = true)::INTEGER,
        COUNT(*) FILTER (WHERE is_booking = false)::INTEGER,
        COUNT(*) FILTER (WHERE is_member = true)::INTEGER,
        COUNT(*) FILTER (WHERE byrequest = 'Y')::INTEGER
    INTO
        v_completed_tx,
        v_rf_tx_count,
        v_bm_tx_count,
        v_gender_f,
        v_gender_m,
        v_gender_other,
        v_booking_guest_count,
        v_walkin_guest_count,
        v_member_guest_count,
        v_by_request_count
    FROM tmp_od_masters;

    v_avg_ticket := CASE WHEN v_completed_tx > 0 THEN ROUND(v_gross_sales / v_completed_tx, 0) ELSE 0 END;

    -- On-duty TR / TB & Rooms
    SELECT
        COUNT(*) FILTER (WHERE UPPER(TRIM(COALESCE(k.departemen, ''))) = 'TR')::INTEGER,
        COUNT(*) FILTER (WHERE UPPER(TRIM(COALESCE(k.departemen, ''))) = 'TB')::INTEGER
    INTO v_on_duty_tr, v_on_duty_tb
    FROM (
        SELECT DISTINCT a.kodekaryawan
        FROM public.ot_hrd_absen_harian a
        WHERE a.kode_outlet = v_outlet
          AND a.tanggal = p_date
          AND NULLIF(TRIM(COALESCE(a.kodekaryawan, '')), '') IS NOT NULL
    ) ab
    INNER JOIN public.ot_hrd_karyawan_info k ON k.kodekaryawan = ab.kodekaryawan;

    SELECT
        COUNT(*) FILTER (WHERE UPPER(TRIM(COALESCE(r.jenis_jasa, ''))) = 'RF')::INTEGER,
        COUNT(*) FILTER (WHERE UPPER(TRIM(COALESCE(r.jenis_jasa, ''))) = 'BM')::INTEGER
    INTO v_room_rf_count, v_room_bm_count
    FROM public.ot_master_room r
    WHERE r.kode_outlet = v_outlet
      AND COALESCE(r.active, true) = true;

    -- 7. Top 3 Therapists split RF (TR) & BM (TB) — NO Rp values
    CREATE TEMP TABLE tmp_od_therapist_agg ON COMMIT DROP AS
    SELECT
        kodekaryawan,
        MAX(idkaryawan) AS idkaryawan,
        MAX(namakaryawan) AS namakaryawan,
        MAX(dept) AS departemen,
        COUNT(*)::INTEGER AS treatment_count,
        COUNT(*) FILTER (WHERE byrequest = 'Y')::INTEGER AS by_request_count
    FROM tmp_od_masters
    WHERE kodekaryawan IS NOT NULL
      AND dept IN ('TR', 'TB')
    GROUP BY kodekaryawan;

    SELECT COALESCE(jsonb_agg(row_to_json(t)::JSONB), '[]'::JSONB) INTO v_most_req_rf
    FROM (
        SELECT namakaryawan, kodekaryawan, idkaryawan, departemen, treatment_count, by_request_count
        FROM tmp_od_therapist_agg
        WHERE departemen = 'TR' AND by_request_count > 0
        ORDER BY by_request_count DESC, treatment_count DESC, namakaryawan ASC
        LIMIT 3
    ) t;

    SELECT COALESCE(jsonb_agg(row_to_json(t)::JSONB), '[]'::JSONB) INTO v_most_req_bm
    FROM (
        SELECT namakaryawan, kodekaryawan, idkaryawan, departemen, treatment_count, by_request_count
        FROM tmp_od_therapist_agg
        WHERE departemen = 'TB' AND by_request_count > 0
        ORDER BY by_request_count DESC, treatment_count DESC, namakaryawan ASC
        LIMIT 3
    ) t;

    SELECT COALESCE(jsonb_agg(row_to_json(t)::JSONB), '[]'::JSONB) INTO v_most_tr_rf
    FROM (
        SELECT namakaryawan, kodekaryawan, idkaryawan, departemen, treatment_count, by_request_count
        FROM tmp_od_therapist_agg
        WHERE departemen = 'TR'
        ORDER BY treatment_count DESC, by_request_count DESC, namakaryawan ASC
        LIMIT 3
    ) t;

    SELECT COALESCE(jsonb_agg(row_to_json(t)::JSONB), '[]'::JSONB) INTO v_most_tr_bm
    FROM (
        SELECT namakaryawan, kodekaryawan, idkaryawan, departemen, treatment_count, by_request_count
        FROM tmp_od_therapist_agg
        WHERE departemen = 'TB'
        ORDER BY treatment_count DESC, by_request_count DESC, namakaryawan ASC
        LIMIT 3
    ) t;

    -- 8. Booking Summary by TOTAL GUESTS (web_bookings + web_booking_guests)
    SELECT
        COALESCE(SUM(g_cnt), 0)::INTEGER,
        COUNT(*)::INTEGER,
        COALESCE(SUM(g_cnt) FILTER (WHERE status = 'COMPLETED'), 0)::INTEGER,
        COUNT(*) FILTER (WHERE status = 'COMPLETED')::INTEGER,
        COALESCE(SUM(g_cnt) FILTER (WHERE status = 'CANCELLED'), 0)::INTEGER,
        COUNT(*) FILTER (WHERE status = 'CANCELLED')::INTEGER,
        COALESCE(SUM(g_cnt) FILTER (WHERE status = 'NO_SHOW'), 0)::INTEGER,
        COUNT(*) FILTER (WHERE status = 'NO_SHOW')::INTEGER,
        COALESCE(SUM(g_cnt) FILTER (WHERE status IN ('PENDING_APPROVAL', 'CONFIRMED', 'CHECKED_IN')), 0)::INTEGER,
        COUNT(*) FILTER (WHERE status IN ('PENDING_APPROVAL', 'CONFIRMED', 'CHECKED_IN'))::INTEGER
    INTO
        v_bk_total_guests, v_bk_total_bookings,
        v_bk_completed_guests, v_bk_completed_bookings,
        v_bk_cancelled_guests, v_bk_cancelled_bookings,
        v_bk_no_show_guests, v_bk_no_show_bookings,
        v_bk_open_guests, v_bk_open_bookings
    FROM (
        SELECT
            b.id,
            UPPER(TRIM(COALESCE(b.status, ''))) AS status,
            GREATEST(
                COALESCE(b.guest_count, 0),
                COALESCE((SELECT COUNT(*)::INTEGER FROM public.web_booking_guests bg WHERE bg.booking_id = b.id), 0)
            ) AS g_cnt
        FROM public.web_bookings b
        WHERE b.kode_outlet = v_outlet
          AND b.booking_date = p_date
    ) bk;

    -- 9. Guest Ratings (web_guest_rating_submissions)
    SELECT
        COUNT(*)::INTEGER,
        ROUND(COALESCE(SUM(s.avg_rate), 0), 2)::NUMERIC(12,2),
        ROUND(COALESCE(AVG(s.avg_rate), 0), 2)::NUMERIC(6,2),
        ROUND(COALESCE(AVG(s.outlet_rate), 0), 2)::NUMERIC(6,2),
        ROUND(COALESCE(AVG(s.tr_rate), 0), 2)::NUMERIC(6,2),
        ROUND(COALESCE(AVG(s.room_rate), 0), 2)::NUMERIC(6,2),
        COUNT(*) FILTER (WHERE COALESCE(s.is_bad_rating, false) = true OR COALESCE(s.avg_rate, 5) < 3)::INTEGER
    INTO
        v_gr_total_sub,
        v_gr_total_points,
        v_gr_avg_overall,
        v_gr_avg_outlet,
        v_gr_avg_therapist,
        v_gr_avg_room,
        v_gr_bad_count
    FROM public.web_guest_rating_submissions s
    WHERE s.kode_outlet = v_outlet
      AND s.tanggal = p_date;

    SELECT COALESCE(jsonb_agg(row_to_json(bh)::JSONB), '[]'::JSONB) INTO v_gr_bad_highlights
    FROM (
        SELECT
            CASE WHEN COALESCE(s.as_anonim, false) = true THEN 'Anonim' ELSE COALESCE(NULLIF(TRIM(s.guest_name), ''), 'Tamu') END AS guest_name,
            ROUND(COALESCE(s.avg_rate, 0), 2)::NUMERIC(6,2) AS avg_rate,
            s.outlet_rate,
            s.tr_rate,
            s.room_rate,
            NULLIF(TRIM(CONCAT_WS(' | ',
                CASE WHEN NULLIF(TRIM(COALESCE(s.outlet_notes, '')), '') IS NOT NULL THEN 'Outlet: ' || TRIM(s.outlet_notes) END,
                CASE WHEN NULLIF(TRIM(COALESCE(s.tr_notes, '')), '') IS NOT NULL THEN 'TR: ' || TRIM(s.tr_notes) END,
                CASE WHEN NULLIF(TRIM(COALESCE(s.room_notes, '')), '') IS NOT NULL THEN 'Ruang: ' || TRIM(s.room_notes) END
            )), '') AS notes
        FROM public.web_guest_rating_submissions s
        WHERE s.kode_outlet = v_outlet
          AND s.tanggal = p_date
          AND (COALESCE(s.is_bad_rating, false) = true OR COALESCE(s.avg_rate, 5) < 3)
        ORDER BY s.avg_rate ASC, s.submitted_at DESC
        LIMIT 5
    ) bh;

    -- 10. Peak Hours & Hourly Distribution (start_time of completed guests)
    CREATE TEMP TABLE tmp_od_hourly ON COMMIT DROP AS
    SELECT
        EXTRACT(HOUR FROM start_time)::INTEGER AS hr,
        COUNT(*)::INTEGER AS guests
    FROM tmp_od_masters
    WHERE start_time IS NOT NULL
    GROUP BY 1
    ORDER BY 1 ASC;

    SELECT
        LPAD(hr::TEXT, 2, '0') || ':00 - ' || LPAD(((hr + 1) % 24)::TEXT, 2, '0') || ':00',
        guests,
        CASE WHEN v_completed_tx > 0 THEN ROUND((guests::NUMERIC / v_completed_tx) * 100.0, 2) ELSE 0 END
    INTO v_peak_hour_label, v_peak_hour_guests, v_peak_hour_share_pct
    FROM tmp_od_hourly
    ORDER BY guests DESC, hr ASC
    LIMIT 1;

    IF NOT FOUND THEN
        v_peak_hour_label := '-';
        v_peak_hour_guests := 0;
        v_peak_hour_share_pct := 0;
    END IF;

    SELECT
        LPAD(hr::TEXT, 2, '0') || ':00 - ' || LPAD(((hr + 1) % 24)::TEXT, 2, '0') || ':00',
        guests
    INTO v_off_peak_hour_label, v_off_peak_hour_guests
    FROM tmp_od_hourly
    ORDER BY guests ASC, hr ASC
    LIMIT 1;

    IF NOT FOUND THEN
        v_off_peak_hour_label := '-';
        v_off_peak_hour_guests := 0;
    END IF;

    SELECT COALESCE(jsonb_agg(row_to_json(hd)::JSONB ORDER BY hd.hour ASC), '[]'::JSONB)
    INTO v_hourly_json
    FROM (
        SELECT
            hr AS hour,
            LPAD(hr::TEXT, 2, '0') || ':00' AS label,
            guests,
            CASE WHEN v_completed_tx > 0 THEN ROUND((guests::NUMERIC / v_completed_tx) * 100.0, 1) ELSE 0 END AS share_pct
        FROM tmp_od_hourly
    ) hd;

    -- 11. Walk-In Rejections
    CREATE TEMP TABLE tmp_od_rejects ON COMMIT DROP AS
    SELECT
        COALESCE(NULLIF(TRIM(rj.jenis_jasa), ''), 'General') AS jenis_jasa,
        COALESCE(NULLIF(TRIM(rj.reason), ''), 'Kapasitas Penuh') AS reason
    FROM public.ot_pos_trans_reject rj
    WHERE rj.kode_outlet = v_outlet
      AND rj.tanggal = p_date;

    SELECT COUNT(*)::INTEGER INTO v_rej_total FROM tmp_od_rejects;

    SELECT COALESCE(jsonb_agg(row_to_json(rs)::JSONB ORDER BY rs.count DESC), '[]'::JSONB)
    INTO v_rej_by_service
    FROM (SELECT jenis_jasa AS service, COUNT(*)::INTEGER AS count FROM tmp_od_rejects GROUP BY 1) rs;

    SELECT COALESCE(jsonb_agg(row_to_json(rr)::JSONB ORDER BY rr.count DESC), '[]'::JSONB)
    INTO v_rej_by_reason
    FROM (SELECT reason, COUNT(*)::INTEGER AS count FROM tmp_od_rejects GROUP BY 1 ORDER BY 2 DESC LIMIT 5) rr;

    -- 12. Gift Certificate Activity (outlet timezone aware)
    SELECT
        COUNT(*) FILTER (
            WHERE g.kode_outlet_buy = v_outlet
              AND (g.buy_at AT TIME ZONE v_tz_name)::DATE = p_date
              AND COALESCE(g.id_payment_buy, '') NOT LIKE 'WHMAPP.%'
        )::INTEGER,
        COALESCE(SUM(g.value) FILTER (
            WHERE g.kode_outlet_buy = v_outlet
              AND (g.buy_at AT TIME ZONE v_tz_name)::DATE = p_date
              AND COALESCE(g.id_payment_buy, '') NOT LIKE 'WHMAPP.%'
        ), 0)::NUMERIC(18,2),
        COUNT(*) FILTER (
            WHERE g.kode_outlet_buy = v_outlet
              AND (g.buy_at AT TIME ZONE v_tz_name)::DATE = p_date
              AND COALESCE(g.id_payment_buy, '') LIKE 'WHMAPP.%'
        )::INTEGER,
        COUNT(*) FILTER (
            WHERE g.kode_outlet_used = v_outlet
              AND COALESCE(g.has_used, false) = true
              AND (g.used_at AT TIME ZONE v_tz_name)::DATE = p_date
        )::INTEGER,
        COALESCE(SUM(g.value) FILTER (
            WHERE g.kode_outlet_used = v_outlet
              AND COALESCE(g.has_used, false) = true
              AND (g.used_at AT TIME ZONE v_tz_name)::DATE = p_date
        ), 0)::NUMERIC(18,2),
        COUNT(*) FILTER (
            WHERE g.kode_outlet_used = v_outlet
              AND COALESCE(g.has_used, false) = true
              AND (g.used_at AT TIME ZONE v_tz_name)::DATE = p_date
              AND COALESCE(g.kode_outlet_buy, '') <> ''
              AND g.kode_outlet_buy <> v_outlet
        )::INTEGER
    INTO
        v_gc_sold_count,
        v_gc_sold_value,
        v_gc_compliment_count,
        v_gc_redeemed_count,
        v_gc_redeemed_value,
        v_gc_cross_outlet_count
    FROM public.ot_pos_gc_transaction g
    WHERE (g.kode_outlet_buy = v_outlet AND g.buy_at IS NOT NULL AND (g.buy_at AT TIME ZONE v_tz_name)::DATE = p_date)
       OR (g.kode_outlet_used = v_outlet AND g.used_at IS NOT NULL AND (g.used_at AT TIME ZONE v_tz_name)::DATE = p_date);

    -- 13. Operational Alerts: hrd_tr_faults & crm_wa_sessions
    SELECT
        COUNT(*)::INTEGER,
        COALESCE(SUM(f.pengurang), 0)::INTEGER
    INTO v_faults_count, v_faults_total_points
    FROM public.hrd_tr_faults f
    WHERE f.kode_outlet = v_outlet
      AND f.tanggal = p_date;

    SELECT COALESCE(jsonb_agg(row_to_json(fi)::JSONB), '[]'::JSONB) INTO v_faults_items
    FROM (
        SELECT
            COALESCE(NULLIF(TRIM(k.namakaryawan), ''), f.kodekaryawan) AS namakaryawan,
            f.kodekaryawan,
            f.nama_faults,
            f.kategori,
            f.pengurang,
            NULLIF(TRIM(COALESCE(f.keterangan, '')), '') AS keterangan
        FROM public.hrd_tr_faults f
        LEFT JOIN public.ot_hrd_karyawan_info k ON k.kodekaryawan = f.kodekaryawan
        WHERE f.kode_outlet = v_outlet
          AND f.tanggal = p_date
        ORDER BY f.pengurang DESC, f.created_at DESC
        LIMIT 5
    ) fi;

    SELECT
        COALESCE(s.status, 'NOT_CONFIGURED'),
        s.wa_phone,
        s.last_connected_at,
        s.last_error
    INTO v_wa_status, v_wa_phone, v_wa_last_connected, v_wa_last_error
    FROM public.crm_wa_sessions s
    WHERE s.kode_outlet = v_outlet
    LIMIT 1;

    IF NOT FOUND THEN
        v_wa_status := 'NOT_CONFIGURED';
        v_wa_phone := NULL;
        v_wa_last_connected := NULL;
        v_wa_last_error := NULL;
    END IF;

    RETURN jsonb_build_object(
        'outlet', jsonb_build_object(
            'kode_outlet', v_outlet,
            'name_outlet', v_outlet_name,
            'city', v_outlet_city,
            'province', v_outlet_province,
            'timezone', v_tz_label
        ),
        'period', jsonb_build_object(
            'report_date', p_date,
            'h7_date', v_h7_date,
            'mtd_start', v_mtd_start,
            'mtd_days', v_mtd_days,
            'days_in_month', v_days_in_month
        ),
        'kpi', jsonb_build_object(
            'gross_sales', v_gross_sales,
            'total_promo', v_total_promo,
            'total_discount', v_total_discount,
            'drivers_fee', v_drivers_fee,
            'net_sales', v_net_sales,
            'settled_revenue', v_settled_revenue,
            'cash_on_hand', v_cash_on_hand,
            'gc_payment_value', v_gc_payment_value,
            'redeem_value', v_redeem_value,
            'completed_transactions', v_completed_tx,
            'average_ticket_size', v_avg_ticket,
            'daily_target', v_daily_target,
            'target_progress_pct', v_target_progress_pct,
            'h7_gross_sales', v_h7_gross_sales,
            'h7_completed_transactions', v_h7_completed_tx,
            'h7_growth_pct', v_h7_growth_pct,
            'mtd_gross_sales', v_mtd_gross_sales,
            'mtd_target_to_date', v_mtd_target_to_date,
            'mtd_monthly_target', v_monthly_target,
            'mtd_progress_to_date_pct', v_mtd_progress_to_date_pct,
            'mtd_progress_monthly_pct', v_mtd_progress_monthly_pct,
            'mtd_avg_daily_sales', v_mtd_avg_daily
        ),
        'category_mix', jsonb_build_object(
            'bj_amount', v_bj_amount,
            'bj_qty', v_bj_qty,
            'ba_amount', v_ba_amount,
            'ba_qty', v_ba_qty,
            'bp_amount', v_bp_amount,
            'bp_qty', v_bp_qty,
            'bp_beverage_amount', v_bp_bev_amount,
            'bp_non_beverage_amount', v_bp_non_bev_amount,
            'bg_amount', v_bg_amount,
            'bg_qty', v_bg_qty,
            'rf_amount', v_rf_amount,
            'bm_amount', v_bm_amount
        ),
        'top_items', jsonb_build_object(
            'bj', v_top_items_bj,
            'ba', v_top_items_ba,
            'bp', v_top_items_bp,
            'bg', v_top_items_bg
        ),
        'payment_methods', v_payments_json,
        'promos', v_promos_json,
        'operations', jsonb_build_object(
            'rf_treatment_count', v_rf_tx_count,
            'bm_treatment_count', v_bm_tx_count,
            'on_duty_tr', v_on_duty_tr,
            'on_duty_tb', v_on_duty_tb,
            'therapist_ratio_rf', CASE WHEN v_on_duty_tr > 0 THEN ROUND(v_rf_tx_count::NUMERIC / v_on_duty_tr, 2) ELSE 0 END,
            'therapist_ratio_bm', CASE WHEN v_on_duty_tb > 0 THEN ROUND(v_bm_tx_count::NUMERIC / v_on_duty_tb, 2) ELSE 0 END,
            'room_rf_count', v_room_rf_count,
            'room_bm_count', v_room_bm_count,
            'room_ratio_rf', CASE WHEN v_room_rf_count > 0 THEN ROUND(v_rf_tx_count::NUMERIC / v_room_rf_count, 2) ELSE 0 END,
            'room_ratio_bm', CASE WHEN v_room_bm_count > 0 THEN ROUND(v_bm_tx_count::NUMERIC / v_room_bm_count, 2) ELSE 0 END,
            'gender_female', v_gender_f,
            'gender_male', v_gender_m,
            'gender_other', v_gender_other,
            'booking_guest_count', v_booking_guest_count,
            'walkin_guest_count', v_walkin_guest_count,
            'booking_share_pct', CASE WHEN v_completed_tx > 0 THEN ROUND((v_booking_guest_count::NUMERIC / v_completed_tx) * 100.0, 2) ELSE 0 END,
            'member_guest_count', v_member_guest_count,
            'member_share_pct', CASE WHEN v_completed_tx > 0 THEN ROUND((v_member_guest_count::NUMERIC / v_completed_tx) * 100.0, 2) ELSE 0 END,
            'by_request_count', v_by_request_count,
            'by_request_rate_pct', CASE WHEN v_completed_tx > 0 THEN ROUND((v_by_request_count::NUMERIC / v_completed_tx) * 100.0, 2) ELSE 0 END
        ),
        'top_therapists', jsonb_build_object(
            'most_by_request_rf', v_most_req_rf,
            'most_by_request_bm', v_most_req_bm,
            'most_treatment_rf', v_most_tr_rf,
            'most_treatment_bm', v_most_tr_bm
        ),
        'booking_summary', jsonb_build_object(
            'total_guests', v_bk_total_guests,
            'total_bookings', v_bk_total_bookings,
            'completed_guests', v_bk_completed_guests,
            'completed_bookings', v_bk_completed_bookings,
            'completed_rate_pct', CASE WHEN v_bk_total_guests > 0 THEN ROUND((v_bk_completed_guests::NUMERIC / v_bk_total_guests) * 100.0, 2) ELSE 0 END,
            'cancelled_guests', v_bk_cancelled_guests,
            'cancelled_bookings', v_bk_cancelled_bookings,
            'cancelled_rate_pct', CASE WHEN v_bk_total_guests > 0 THEN ROUND((v_bk_cancelled_guests::NUMERIC / v_bk_total_guests) * 100.0, 2) ELSE 0 END,
            'no_show_guests', v_bk_no_show_guests,
            'no_show_bookings', v_bk_no_show_bookings,
            'no_show_rate_pct', CASE WHEN v_bk_total_guests > 0 THEN ROUND((v_bk_no_show_guests::NUMERIC / v_bk_total_guests) * 100.0, 2) ELSE 0 END,
            'open_guests', v_bk_open_guests,
            'open_bookings', v_bk_open_bookings
        ),
        'guest_ratings', jsonb_build_object(
            'total_submissions', v_gr_total_sub,
            'total_rating_points', v_gr_total_points,
            'avg_overall', v_gr_avg_overall,
            'avg_outlet', v_gr_avg_outlet,
            'avg_therapist', v_gr_avg_therapist,
            'avg_room', v_gr_avg_room,
            'bad_rating_count', v_gr_bad_count,
            'bad_rating_highlights', v_gr_bad_highlights
        ),
        'peak_hours', jsonb_build_object(
            'peak_hour_label', v_peak_hour_label,
            'peak_hour_guests', v_peak_hour_guests,
            'peak_hour_share_pct', v_peak_hour_share_pct,
            'off_peak_hour_label', v_off_peak_hour_label,
            'off_peak_hour_guests', v_off_peak_hour_guests,
            'hourly_distribution', v_hourly_json
        ),
        'rejections', jsonb_build_object(
            'total_rejections', v_rej_total,
            'by_service', v_rej_by_service,
            'by_reason', v_rej_by_reason
        ),
        'gc_activity', jsonb_build_object(
            'sold_count', v_gc_sold_count,
            'sold_value', v_gc_sold_value,
            'compliment_activated_count', v_gc_compliment_count,
            'redeemed_count', v_gc_redeemed_count,
            'redeemed_value', v_gc_redeemed_value,
            'redeemed_cross_outlet_count', v_gc_cross_outlet_count
        ),
        'operational_alerts', jsonb_build_object(
            'faults_count', v_faults_count,
            'faults_total_points', v_faults_total_points,
            'faults_items', v_faults_items,
            'wa_session', jsonb_build_object(
                'status', v_wa_status,
                'wa_phone', v_wa_phone,
                'last_connected_at', v_wa_last_connected,
                'last_error', v_wa_last_error
            )
        )
    );
END;
$$;

REVOKE ALL ON FUNCTION public.get_pos_outlet_daily_report(DATE, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_pos_outlet_daily_report(DATE, TEXT) TO service_role;
