-- ==============================================================================
-- Migration: POS Automation Schema Extensions, Drivers Trans & Email Audit Logs
-- Description:
--   1. Extends ot_pos_trans_master with gender & promo columns.
--   2. Extends ot_pos_trans_detail with paket, taked, jenis_jasa_id, is_beverage.
--   3. Creates ot_pos_drivers_trans_master for SyncAgent Drivers Fee ingestion.
--   4. Creates automation_email_logs for n8n audit trail & idempotency guard.
-- ==============================================================================

SET ROLE postgres;

-- 1. Extend public.ot_pos_trans_master
ALTER TABLE public.ot_pos_trans_master
  ADD COLUMN IF NOT EXISTS gender TEXT,
  ADD COLUMN IF NOT EXISTS promo TEXT;

-- 2. Extend public.ot_pos_trans_detail
ALTER TABLE public.ot_pos_trans_detail
  ADD COLUMN IF NOT EXISTS paket TEXT,
  ADD COLUMN IF NOT EXISTS taked TEXT,
  ADD COLUMN IF NOT EXISTS jenis_jasa_id TEXT,
  ADD COLUMN IF NOT EXISTS is_beverage BOOLEAN NOT NULL DEFAULT false;

CREATE INDEX IF NOT EXISTS idx_ot_pos_trans_detail_outlet_tgl_type
  ON public.ot_pos_trans_detail (kode_outlet, tanggal, trans_type_id);

-- 3. Create public.ot_pos_drivers_trans_master
CREATE TABLE IF NOT EXISTS public.ot_pos_drivers_trans_master (
  uid UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  kode_outlet TEXT NOT NULL,
  local_autonum INTEGER NOT NULL,
  id_trans_driver TEXT NOT NULL,
  tanggal DATE,
  waktu TIME WITHOUT TIME ZONE,
  id_drivers TEXT,
  nama_drivers TEXT,
  total_items TEXT,
  subtotal NUMERIC(15,2) NOT NULL DEFAULT 0,
  fee_value NUMERIC(15,2) NOT NULL DEFAULT 0,
  total_fee NUMERIC(15,2) NOT NULL DEFAULT 0,
  notes TEXT,
  synced_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'uq_ot_pos_drivers_trans_autonum'
  ) THEN
    ALTER TABLE public.ot_pos_drivers_trans_master
      ADD CONSTRAINT uq_ot_pos_drivers_trans_autonum UNIQUE (kode_outlet, local_autonum);
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_ot_pos_drivers_outlet_tanggal
  ON public.ot_pos_drivers_trans_master (kode_outlet, tanggal);

ALTER TABLE public.ot_pos_drivers_trans_master ENABLE ROW LEVEL SECURITY;

GRANT ALL ON TABLE public.ot_pos_drivers_trans_master TO service_role;
GRANT SELECT, INSERT, UPDATE ON TABLE public.ot_pos_drivers_trans_master TO anon;
GRANT SELECT ON TABLE public.ot_pos_drivers_trans_master TO authenticated;

DROP POLICY IF EXISTS "Service role full access on ot_pos_drivers_trans_master" ON public.ot_pos_drivers_trans_master;
CREATE POLICY "Service role full access on ot_pos_drivers_trans_master"
  ON public.ot_pos_drivers_trans_master
  FOR ALL
  TO service_role
  USING (true)
  WITH CHECK (true);

DROP POLICY IF EXISTS "Allow anon select ot_pos_drivers_trans_master" ON public.ot_pos_drivers_trans_master;
CREATE POLICY "Allow anon select ot_pos_drivers_trans_master"
  ON public.ot_pos_drivers_trans_master
  FOR SELECT
  TO anon
  USING (true);

DROP POLICY IF EXISTS "Allow anon insert ot_pos_drivers_trans_master" ON public.ot_pos_drivers_trans_master;
CREATE POLICY "Allow anon insert ot_pos_drivers_trans_master"
  ON public.ot_pos_drivers_trans_master
  FOR INSERT
  TO anon
  WITH CHECK (true);

DROP POLICY IF EXISTS "Allow anon update ot_pos_drivers_trans_master" ON public.ot_pos_drivers_trans_master;
CREATE POLICY "Allow anon update ot_pos_drivers_trans_master"
  ON public.ot_pos_drivers_trans_master
  FOR UPDATE
  TO anon
  USING (true)
  WITH CHECK (true);

DROP POLICY IF EXISTS "Allow authenticated read ot_pos_drivers_trans_master" ON public.ot_pos_drivers_trans_master;
CREATE POLICY "Allow authenticated read ot_pos_drivers_trans_master"
  ON public.ot_pos_drivers_trans_master
  FOR SELECT
  TO authenticated
  USING (true);

-- 4. Create public.automation_email_logs (Idempotency & Audit Trail)
CREATE TABLE IF NOT EXISTS public.automation_email_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  report_type TEXT NOT NULL CHECK (report_type IN ('monthly', 'daily')),
  period_start DATE NOT NULL,
  period_end DATE NOT NULL,
  kode_outlet TEXT NOT NULL DEFAULT 'ALL',
  status TEXT NOT NULL CHECK (status IN ('SENT', 'FAILED', 'SKIPPED')),
  recipient_count INTEGER NOT NULL DEFAULT 0,
  recipients JSONB,
  subject TEXT,
  error_message TEXT,
  sent_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_automation_email_logs_sent
  ON public.automation_email_logs (report_type, period_start, period_end, kode_outlet)
  WHERE status = 'SENT';

CREATE INDEX IF NOT EXISTS idx_automation_email_logs_lookup
  ON public.automation_email_logs (report_type, period_start, period_end, kode_outlet, status);

ALTER TABLE public.automation_email_logs ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.automation_email_logs FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.automation_email_logs TO service_role;

DROP POLICY IF EXISTS "Service role full access on automation_email_logs" ON public.automation_email_logs;
CREATE POLICY "Service role full access on automation_email_logs"
  ON public.automation_email_logs
  FOR ALL
  TO service_role
  USING (true)
  WITH CHECK (true);
