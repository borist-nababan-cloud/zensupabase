-- ==============================================================================
-- Migration: WhatsApp OTP Verification & Change Request Workflow (Fonnte)
-- Description:
--   1. Creates `public.web_wa_otp_requests` (service_role only) for hashed OTPs.
--   2. Creates `public.web_wa_change_requests` for locked-number change requests
--      (to be reviewed/approved in WHMS later).
--   3. Adds DB trigger `trg_web_members_lock_verified_phone` to prevent direct
--      client tampering with `phone_wa` or `phone_otentication` once verified.
-- ==============================================================================

-- 1. OTP Requests Table (Server-side only)
CREATE TABLE IF NOT EXISTS public.web_wa_otp_requests (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    auth_user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    member_id UUID NOT NULL REFERENCES public.web_members(id) ON DELETE CASCADE,
    phone_wa TEXT NOT NULL,
    otp_hash TEXT NOT NULL,
    attempts SMALLINT NOT NULL DEFAULT 0,
    expires_at TIMESTAMPTZ NOT NULL,
    verified_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_web_wa_otp_user_phone
    ON public.web_wa_otp_requests(auth_user_id, phone_wa, created_at DESC);

ALTER TABLE public.web_wa_otp_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.web_wa_otp_requests FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.web_wa_otp_requests TO service_role;

-- 2. WhatsApp Change Requests Table (for future WHMS approval workflow)
CREATE TABLE IF NOT EXISTS public.web_wa_change_requests (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    member_id UUID NOT NULL REFERENCES public.web_members(id) ON DELETE CASCADE,
    auth_user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    old_phone_wa TEXT NOT NULL,
    new_phone_wa TEXT NOT NULL,
    reason TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING', 'APPROVED', 'REJECTED')),
    reviewed_by UUID REFERENCES auth.users(id) ON DELETE SET NULL,
    reviewed_at TIMESTAMPTZ,
    review_notes TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_web_wa_change_req_pending
    ON public.web_wa_change_requests(member_id)
    WHERE status = 'PENDING';

CREATE INDEX IF NOT EXISTS idx_web_wa_change_req_status
    ON public.web_wa_change_requests(status, created_at DESC);

ALTER TABLE public.web_wa_change_requests ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Members can view own wa change requests" ON public.web_wa_change_requests;
CREATE POLICY "Members can view own wa change requests"
    ON public.web_wa_change_requests FOR SELECT
    TO authenticated
    USING (auth.uid() = auth_user_id);

DROP POLICY IF EXISTS "Members can create own wa change request" ON public.web_wa_change_requests;
CREATE POLICY "Members can create own wa change request"
    ON public.web_wa_change_requests FOR INSERT
    TO authenticated
    WITH CHECK (
        auth.uid() = auth_user_id
        AND status = 'PENDING'
        AND EXISTS (
            SELECT 1 FROM public.web_members m
            WHERE m.id = member_id
              AND m.auth_user_id = auth.uid()
              AND m.phone_otentication = true
        )
    );

-- 3. Database-level lock on verified phone_wa & phone_otentication
CREATE OR REPLACE FUNCTION public.fn_web_members_lock_verified_phone()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_role TEXT;
BEGIN
    v_role := COALESCE(current_setting('request.jwt.claim.role', true), auth.role(), '');

    -- Allow service_role (Edge Functions & Admin RPCs) to update freely
    IF v_role = 'service_role' THEN
        RETURN NEW;
    END IF;

    -- Prevent non-service_role from self-verifying phone_otentication
    IF COALESCE(OLD.phone_otentication, false) = false AND COALESCE(NEW.phone_otentication, false) = true THEN
        RAISE EXCEPTION 'Forbidden: phone_otentication can only be set by server verification.' USING ERRCODE = '42501';
    END IF;

    -- Once verified, lock phone_wa and phone_otentication against direct client edits
    IF COALESCE(OLD.phone_otentication, false) = true THEN
        IF NEW.phone_wa IS DISTINCT FROM OLD.phone_wa OR NEW.phone_otentication IS DISTINCT FROM OLD.phone_otentication THEN
            RAISE EXCEPTION 'Forbidden: verified WhatsApp number is locked. Please submit a change request.' USING ERRCODE = '42501';
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_web_members_lock_verified_phone ON public.web_members;
CREATE TRIGGER trg_web_members_lock_verified_phone
    BEFORE UPDATE ON public.web_members
    FOR EACH ROW
    EXECUTE FUNCTION public.fn_web_members_lock_verified_phone();
