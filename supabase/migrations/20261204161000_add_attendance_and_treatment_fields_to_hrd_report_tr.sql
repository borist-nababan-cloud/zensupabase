-- ==============================================================================
-- MIGRATION: 20261204161000_add_attendance_and_treatment_fields_to_hrd_report_tr.sql
-- Description:
--   Add rekap_kehadiran (TEXT), total_treatment (INTEGER), and
--   total_by_request (INTEGER) columns to public.hrd_report_tr.
-- ==============================================================================

SET ROLE postgres;

ALTER TABLE public.hrd_report_tr
    ADD COLUMN IF NOT EXISTS rekap_kehadiran TEXT,
    ADD COLUMN IF NOT EXISTS total_treatment INTEGER NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS total_by_request INTEGER NOT NULL DEFAULT 0;

NOTIFY pgrst, 'reload schema';
