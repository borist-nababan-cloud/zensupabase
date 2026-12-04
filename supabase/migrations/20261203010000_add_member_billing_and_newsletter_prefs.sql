-- ==============================================================================
-- Migration: Add Billing Receipt & Newsletter Preferences to public.web_members
-- Date: 2026-12-03
-- Description:
--   1. Adds `send_bill_wa`, `send_bill_email`, and `subscribe_newsletter`
--      boolean columns to `public.web_members` with DEFAULT true NOT NULL.
--   2. Updates `public.handle_new_web_member()` trigger function so initial
--      registrations explicitly default all three preferences to true without
--      overwriting existing member preferences on conflict.
--   3. Adds lookup indexes for normalized WhatsApp and newsletter subscribers.
-- ==============================================================================

-- 1. Add columns safely (idempotent)
ALTER TABLE public.web_members
    ADD COLUMN IF NOT EXISTS send_bill_wa BOOLEAN NOT NULL DEFAULT true,
    ADD COLUMN IF NOT EXISTS send_bill_email BOOLEAN NOT NULL DEFAULT true,
    ADD COLUMN IF NOT EXISTS subscribe_newsletter BOOLEAN NOT NULL DEFAULT true;

-- 2. Update Google OAuth auto-sync trigger function
CREATE OR REPLACE FUNCTION public.handle_new_web_member()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
    v_full_name TEXT;
    v_avatar_url TEXT;
    v_email TEXT;
BEGIN
    v_email := NEW.email;

    -- Extract full name from Google OAuth metadata
    v_full_name := COALESCE(
        NULLIF(NEW.raw_user_meta_data->>'full_name', ''),
        NULLIF(NEW.raw_user_meta_data->>'name', ''),
        split_part(v_email, '@', 1)
    );

    -- Extract avatar URL from Google OAuth metadata
    v_avatar_url := COALESCE(
        NULLIF(NEW.raw_user_meta_data->>'avatar_url', ''),
        NULLIF(NEW.raw_user_meta_data->>'picture', ''),
        ''
    );

    -- Insert into web_members if not exists (never overwriting existing phone/address/preferences)
    INSERT INTO public.web_members (
        auth_user_id,
        email,
        full_name,
        avatar_url,
        active,
        send_bill_wa,
        send_bill_email,
        subscribe_newsletter,
        register_date,
        created_at,
        update_at
    ) VALUES (
        NEW.id,
        v_email,
        v_full_name,
        v_avatar_url,
        true,
        true,
        true,
        true,
        now(),
        now(),
        now()
    )
    ON CONFLICT (auth_user_id) DO UPDATE SET
        full_name = COALESCE(NULLIF(web_members.full_name, ''), EXCLUDED.full_name),
        avatar_url = COALESCE(NULLIF(EXCLUDED.avatar_url, ''), web_members.avatar_url),
        update_at = now();

    RETURN NEW;
END;
$$;

-- 3. Performance indexes
CREATE INDEX IF NOT EXISTS idx_web_members_phone_wa
    ON public.web_members (phone_wa);

CREATE INDEX IF NOT EXISTS idx_web_members_subscribe_newsletter
    ON public.web_members (id)
    WHERE subscribe_newsletter = true;
