-- ==============================================================================
-- Migration: Add Booking Metadata & Validated Customer WhatsApp to ot_pos_trans_master
-- Date: 2026-12-06
-- Description:
--   1. Adds `book_number`, `booking_id`, `guest_order`, `customer_phone_wa`,
--      and `member_id` columns to `public.ot_pos_trans_master` with partial indexes.
--   2. Adds `public.normalize_valid_pos_whatsapp(TEXT)` implementing Option 1
--      Indonesian validation (`08xxxxxxxxxx`, 10-14 digits) plus international
--      E.164 support (`+...` or `00...`, 8-15 digits) for foreign guests.
--   3. Adds `BEFORE INSERT OR UPDATE` trigger on `public.ot_pos_trans_master`
--      to silently normalize/nullify invalid WhatsApp inputs (never blocking
--      SyncAgent batches) and auto-link `member_id` / `user_uid` when matched
--      against `public.web_members`, while retaining `customer_phone_wa` for
--      non-members (`member_id = NULL`).
-- ==============================================================================

-- 1. Columns (no hard FK on booking_id to avoid blocking SyncAgent batches)
ALTER TABLE public.ot_pos_trans_master
    ADD COLUMN IF NOT EXISTS book_number TEXT,
    ADD COLUMN IF NOT EXISTS booking_id UUID,
    ADD COLUMN IF NOT EXISTS guest_order SMALLINT,
    ADD COLUMN IF NOT EXISTS customer_phone_wa TEXT,
    ADD COLUMN IF NOT EXISTS member_id UUID REFERENCES public.web_members(id) ON DELETE SET NULL;

-- 2. Partial B-Tree Indexes
CREATE INDEX IF NOT EXISTS idx_ot_pos_trans_master_customer_phone_wa
    ON public.ot_pos_trans_master (customer_phone_wa)
    WHERE customer_phone_wa IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_ot_pos_trans_master_booking_id
    ON public.ot_pos_trans_master (booking_id)
    WHERE booking_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_ot_pos_trans_master_member_id
    ON public.ot_pos_trans_master (member_id)
    WHERE member_id IS NOT NULL;

-- 3. WhatsApp Normalizer & Validator (Option 1 ID + E.164 International)
CREATE OR REPLACE FUNCTION public.normalize_valid_pos_whatsapp(p_raw TEXT)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    v_trimmed TEXT;
    v_has_intl_prefix BOOLEAN;
    v_digits TEXT;
    v_id TEXT;
BEGIN
    v_trimmed := TRIM(COALESCE(p_raw, ''));
    IF v_trimmed = '' OR UPPER(v_trimmed) = '(NONE)' THEN
        RETURN NULL;
    END IF;

    v_has_intl_prefix := (left(v_trimmed, 1) = '+' OR left(v_trimmed, 2) = '00');
    v_digits := regexp_replace(v_trimmed, '[^0-9]', '', 'g');
    IF v_digits = '' THEN
        RETURN NULL;
    END IF;

    IF left(v_trimmed, 2) = '00' AND left(v_digits, 2) = '00' THEN
        v_digits := substr(v_digits, 3);
    END IF;

    v_id := NULL;
    IF v_digits LIKE '628%' THEN
        v_id := '0' || substr(v_digits, 3);
    ELSIF NOT v_has_intl_prefix AND v_digits LIKE '08%' THEN
        v_id := v_digits;
    ELSIF NOT v_has_intl_prefix AND v_digits LIKE '8%' THEN
        v_id := '0' || v_digits;
    END IF;

    IF v_id IS NOT NULL THEN
        IF v_id ~ '^08[0-9]{8,12}$' AND v_id !~ '^080+$' THEN
            RETURN v_id;
        END IF;
        RETURN NULL;
    END IF;

    IF v_has_intl_prefix AND v_digits ~ '^[1-9][0-9]{7,14}$' AND v_digits !~ '^([0-9])\1+$' THEN
        RETURN '+' || v_digits;
    END IF;

    RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.normalize_valid_pos_whatsapp(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.normalize_valid_pos_whatsapp(TEXT) TO anon, authenticated, service_role;

-- 4. Trigger Function: Normalize WA, Clean book_number, Auto-Link web_members
CREATE OR REPLACE FUNCTION public.fn_ot_pos_trans_master_normalize_wa_and_member()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_member_id UUID;
    v_auth_uid UUID;
BEGIN
    NEW.book_number := NULLIF(TRIM(COALESCE(NEW.book_number, '')), '');
    NEW.customer_phone_wa := public.normalize_valid_pos_whatsapp(NEW.customer_phone_wa);

    IF NEW.customer_phone_wa IS NOT NULL
       AND (NEW.member_id IS NULL OR NULLIF(TRIM(COALESCE(NEW.user_uid, '')), '') IS NULL) THEN
        SELECT m.id, m.auth_user_id
        INTO v_member_id, v_auth_uid
        FROM public.web_members m
        WHERE m.active = true
          AND (
              public.normalize_valid_pos_whatsapp(m.phone_wa) = NEW.customer_phone_wa
              OR public.normalize_id_phone_wa(m.phone_wa) = NEW.customer_phone_wa
          )
        ORDER BY COALESCE(m.phone_otentication, false) DESC, m.created_at ASC
        LIMIT 1;

        IF FOUND THEN
            IF NEW.member_id IS NULL THEN
                NEW.member_id := v_member_id;
            END IF;
            IF NULLIF(TRIM(COALESCE(NEW.user_uid, '')), '') IS NULL AND v_auth_uid IS NOT NULL THEN
                NEW.user_uid := v_auth_uid::text;
            END IF;
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_ot_pos_trans_master_normalize_wa_and_member ON public.ot_pos_trans_master;
CREATE TRIGGER trg_ot_pos_trans_master_normalize_wa_and_member
    BEFORE INSERT OR UPDATE ON public.ot_pos_trans_master
    FOR EACH ROW
    EXECUTE FUNCTION public.fn_ot_pos_trans_master_normalize_wa_and_member();
