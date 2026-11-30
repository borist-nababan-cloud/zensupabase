import { createClient } from 'npm:@supabase/supabase-js@2'

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}

function jsonResponse(payload: unknown, status = 200): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  })
}

function normalizePhoneWa(raw: string): string {
  const digits = raw.replace(/\D/g, '')
  if (digits.startsWith('62')) {
    return '0' + digits.slice(2)
  }
  if (digits.startsWith('8')) {
    return '0' + digits
  }
  return digits
}

async function sha256Hex(input: string): Promise<string> {
  const data = new TextEncoder().encode(input)
  const hashBuf = await crypto.subtle.digest('SHA-256', data)
  return Array.from(new Uint8Array(hashBuf))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('')
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders })
  }
  if (req.method !== 'POST') {
    return jsonResponse({ error: 'Method not allowed' }, 405)
  }

  try {
    const supabaseUrl = Deno.env.get('SUPABASE_URL')
    const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')

    if (!supabaseUrl || !serviceRoleKey) {
      return jsonResponse({ error: 'Server configuration is incomplete.' }, 500)
    }

    const authHeader = req.headers.get('Authorization') || ''
    const token = authHeader.replace(/^Bearer\s+/i, '').trim()
    if (!token) {
      return jsonResponse({ error: 'Unauthorized' }, 401)
    }

    const supabaseAdmin = createClient(supabaseUrl, serviceRoleKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    })

    const { data: userData, error: userErr } = await supabaseAdmin.auth.getUser(token)
    if (userErr || !userData?.user) {
      return jsonResponse({ error: 'Invalid or expired session.' }, 401)
    }
    const authUserId = userData.user.id

    const body = await req.json().catch(() => ({}))
    // The phone number is NOT trusted from the client: it is taken from the latest OTP request
    // stored server-side at send time (body.phone_wa is ignored; kept only for backward compatibility).
    const otpInput = typeof body.otp === 'string' ? body.otp.replace(/\D/g, '').trim() : ''

    if (!/^\d{6}$/.test(otpInput)) {
      return jsonResponse({ error: 'OTP must be exactly 6 digits.' }, 400)
    }

    // 1. Fetch latest unverified OTP request for this user
    const { data: otpRow, error: otpErr } = await supabaseAdmin
      .from('web_wa_otp_requests')
      .select('*')
      .eq('auth_user_id', authUserId)
      .is('verified_at', null)
      .order('created_at', { ascending: false })
      .limit(1)
      .maybeSingle()

    if (otpErr || !otpRow) {
      return jsonResponse({ error: 'No active OTP request found. Please request a new code.' }, 404)
    }

    const normalizedPhone = normalizePhoneWa(String(otpRow.phone_wa || ''))
    if (!/^08\d{8,12}$/.test(normalizedPhone)) {
      return jsonResponse({ error: 'Stored WhatsApp number is invalid. Please request a new code.' }, 400)
    }

    if (new Date(otpRow.expires_at).getTime() < Date.now()) {
      return jsonResponse({ error: 'OTP has expired. Please request a new code.' }, 400)
    }

    if (otpRow.attempts >= 5) {
      return jsonResponse({ error: 'Too many invalid attempts. Please request a new OTP.' }, 429)
    }

    // 2. Compare SHA-256 hash
    const expectedHash = await sha256Hex(`${authUserId}:${normalizedPhone}:${otpInput}`)
    if (expectedHash !== otpRow.otp_hash) {
      await supabaseAdmin
        .from('web_wa_otp_requests')
        .update({ attempts: otpRow.attempts + 1 })
        .eq('id', otpRow.id)
      return jsonResponse({ error: 'Incorrect OTP code.' }, 400)
    }

    // 3. Mark OTP verified and lock verified phone on web_members
    const nowIso = new Date().toISOString()
    await supabaseAdmin
      .from('web_wa_otp_requests')
      .update({ verified_at: nowIso })
      .eq('id', otpRow.id)

    const { data: updatedMember, error: updateErr } = await supabaseAdmin
      .from('web_members')
      .update({
        phone_wa: normalizedPhone,
        phone_otentication: true,
        update_at: nowIso,
      })
      .eq('auth_user_id', authUserId)
      .select('*')
      .single()

    if (updateErr || !updatedMember) {
      return jsonResponse({ error: updateErr?.message || 'Failed to update verified number.' }, 500)
    }

    return jsonResponse({
      success: true,
      member: updatedMember,
    })
  } catch (err) {
    return jsonResponse(
      { error: err instanceof Error ? err.message : 'Unexpected server error.' },
      500
    )
  }
})
