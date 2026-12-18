-- ============================================================================
-- Migration: Fix reject_sto_order users_profile PK lookup (up.uid)
-- Date: 2026-12-18
-- Description:
--   Fixes SQLSTATE 42703 ("column up.id does not exist") in public.reject_sto_order
--   by querying public.users_profile using column `uid` (up.uid = v_uid) and
--   resolving role via COALESCE(up.user_role, up.role_user).
-- ============================================================================

CREATE OR REPLACE FUNCTION public.reject_sto_order(
  p_sto_id UUID,
  p_reason TEXT,
  p_stage TEXT DEFAULT 'RECEIPT',
  p_image_url TEXT DEFAULT NULL,
  p_image_url_2 TEXT DEFAULT NULL,
  p_image_url_3 TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_role INTEGER;
  v_user_outlet TEXT;
  v_stage TEXT := UPPER(TRIM(COALESCE(p_stage, 'RECEIPT')));
  v_reason TEXT := TRIM(COALESCE(p_reason, ''));
  v_sto RECORD;
  v_returned_items_count INTEGER := 0;
  v_returned_total_qty NUMERIC := 0;
  v_now TIMESTAMPTZ := NOW();
BEGIN
  -- 1. Auth check
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Autentikasi diperlukan untuk menolak kiriman STO.'
      USING ERRCODE = '42501';
  END IF;

  -- 2. Profile & RBAC lookup (users_profile uses `uid` as PK)
  SELECT COALESCE(up.user_role, up.role_user), up.kode_outlet
  INTO v_role, v_user_outlet
  FROM public.users_profile up
  WHERE up.uid = v_uid;

  IF NOT FOUND OR v_role IS NULL THEN
    RAISE EXCEPTION 'Profil pengguna tidak ditemukan atau tidak memiliki hak akses.'
      USING ERRCODE = '42501';
  END IF;

  -- 3. Stage validation
  IF v_stage NOT IN ('APPROVAL', 'RECEIPT') THEN
    RAISE EXCEPTION 'Tahap penolakan STO tidak valid (%).', v_stage
      USING ERRCODE = '22023';
  END IF;

  -- 4. Role enforcement per stage
  IF v_stage = 'RECEIPT' AND v_role NOT IN (7, 8) THEN
    RAISE EXCEPTION 'Akses ditolak: Penolakan pada tahap penerimaan gudang hanya diizinkan untuk staf gudang (Role 7) atau Superuser.'
      USING ERRCODE = '42501';
  END IF;

  IF v_stage = 'APPROVAL' AND v_role NOT IN (6, 8, 10) THEN
    RAISE EXCEPTION 'Akses ditolak: Penolakan pada kotak persetujuan hanya diizinkan untuk Admin/Finance Outlet (Role 6/10) atau Superuser.'
      USING ERRCODE = '42501';
  END IF;

  -- 5. Reason validation
  IF char_length(v_reason) < 10 THEN
    RAISE EXCEPTION 'Alasan penolakan wajib diisi minimal 10 karakter.'
      USING ERRCODE = '22023';
  END IF;

  -- 6. Lock target STO row to prevent concurrent receipt/rejection race condition
  SELECT *
  INTO v_sto
  FROM public.sto_orders
  WHERE id = p_sto_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Dokumen STO tidak ditemukan.'
      USING ERRCODE = 'P0002';
  END IF;

  -- 7. Outlet scoping (non-SUPERUSER must match recipient to_outlet)
  IF v_role <> 8 AND v_user_outlet IS DISTINCT FROM v_sto.to_outlet THEN
    RAISE EXCEPTION 'Akses ditolak: Anda hanya dapat menolak kiriman STO yang ditujukan ke outlet Anda.'
      USING ERRCODE = '42501';
  END IF;

  -- 8. State checks
  IF COALESCE(v_sto.sender_status, '') <> 'SHIPPED' THEN
    RAISE EXCEPTION 'Dokumen STO belum berstatus SHIPPED sehingga tidak dapat ditolak.'
      USING ERRCODE = '22023';
  END IF;

  IF v_sto.recipient_status = 'REJECTED' THEN
    RAISE EXCEPTION 'Dokumen STO ini sudah ditolak sebelumnya.'
      USING ERRCODE = '22023';
  END IF;

  IF v_sto.recipient_status = 'COMPLETED' THEN
    RAISE EXCEPTION 'Dokumen STO sudah selesai diterima sehingga tidak dapat ditolak.'
      USING ERRCODE = '22023';
  END IF;

  IF v_stage = 'RECEIPT' AND COALESCE(v_sto.recipient_status, '') <> 'ACCEPTED' THEN
    RAISE EXCEPTION 'Dokumen STO belum berstatus ACCEPTED untuk ditolak pada tahap penerimaan.'
      USING ERRCODE = '22023';
  END IF;

  IF v_stage = 'APPROVAL' AND COALESCE(v_sto.recipient_status, '') <> 'PENDING' THEN
    RAISE EXCEPTION 'Dokumen STO tidak lagi berstatus PENDING pada kotak persetujuan.'
      USING ERRCODE = '22023';
  END IF;

  -- 9. Integrity guards
  IF EXISTS (SELECT 1 FROM public.sto_receipts WHERE sto_id = p_sto_id) THEN
    RAISE EXCEPTION 'Dokumen STO sudah memiliki catatan penerimaan barang sehingga tidak dapat ditolak.'
      USING ERRCODE = '22023';
  END IF;

  IF EXISTS (SELECT 1 FROM public.sto_invoices WHERE sto_id = p_sto_id) THEN
    RAISE EXCEPTION 'Dokumen STO sudah memiliki faktur sehingga tidak dapat ditolak.'
      USING ERRCODE = '22023';
  END IF;

  -- 10. Compute returned stock summary
  SELECT COUNT(*)::INTEGER, COALESCE(SUM(si.qty_shipped), 0)
  INTO v_returned_items_count, v_returned_total_qty
  FROM public.sto_shipment_items si
  JOIN public.sto_shipments s ON s.id = si.shipment_id
  WHERE s.sto_id = p_sto_id;

  -- 11. Update sto_orders -> fires trigger_sto_rejection (process_sto_rejection_reversal)
  UPDATE public.sto_orders
  SET
    recipient_status = 'REJECTED',
    rejection_reason = v_reason,
    rejected_by = v_uid,
    rejected_at = v_now,
    rejection_stage = v_stage,
    rejection_image_url = NULLIF(TRIM(COALESCE(p_image_url, '')), ''),
    rejection_image_url_2 = NULLIF(TRIM(COALESCE(p_image_url_2, '')), ''),
    rejection_image_url_3 = NULLIF(TRIM(COALESCE(p_image_url_3, '')), '')
  WHERE id = p_sto_id;

  -- 12. Return structured confirmation payload
  RETURN jsonb_build_object(
    'success', true,
    'sto_id', p_sto_id,
    'document_number', v_sto.document_number,
    'from_outlet', v_sto.from_outlet,
    'to_outlet', v_sto.to_outlet,
    'rejection_stage', v_stage,
    'rejected_at', v_now,
    'returned_items_count', COALESCE(v_returned_items_count, 0),
    'returned_total_qty', COALESCE(v_returned_total_qty, 0)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.reject_sto_order(UUID, TEXT, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.reject_sto_order(UUID, TEXT, TEXT, TEXT, TEXT, TEXT) FROM anon;
GRANT EXECUTE ON FUNCTION public.reject_sto_order(UUID, TEXT, TEXT, TEXT, TEXT, TEXT) TO authenticated, service_role;
