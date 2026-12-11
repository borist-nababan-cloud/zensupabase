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

function toFonnteTarget(normalized08: string): string {
  if (normalized08.startsWith('0')) {
    return '62' + normalized08.slice(1)
  }
  return normalized08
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
    const fonnteToken = (Deno.env.get('FONNTE_TOKEN') || '').trim()

    if (!supabaseUrl || !serviceRoleKey || !fonnteToken) {
      return jsonResponse({ error: 'Server WhatsApp OTP configuration is incomplete.' }, 500)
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
    const rawPhone = typeof body.phone_wa === 'string' ? body.phone_wa.trim() : ''
    const normalizedPhone = normalizePhoneWa(rawPhone)

    if (!/^08\d{8,12}$/.test(normalizedPhone)) {
      return jsonResponse(
        { error: 'Invalid Indonesian WhatsApp number format (expected 08xxxxxxxxxx).' },
        400
      )
    }

    // 1. Fetch member profile
    const { data: member, error: memberErr } = await supabaseAdmin
      .from('web_members')
      .select('id, full_name, phone_otentication')
      .eq('auth_user_id', authUserId)
      .single()

    if (memberErr || !member) {
      return jsonResponse({ error: 'Member profile not found.' }, 404)
    }

    if (member.phone_otentication) {
      return jsonResponse(
        { error: 'Your WhatsApp number is already verified and locked.' },
        409
      )
    }

    // 2. Check uniqueness across other members
    const { data: isAvailable, error: availErr } = await supabaseAdmin.rpc(
      'check_member_phone_wa_available',
      { p_member_id: member.id, p_phone_wa: normalizedPhone }
    )
    if (availErr) {
      return jsonResponse({ error: 'Failed to validate phone uniqueness.' }, 500)
    }
    if (!isAvailable) {
      return jsonResponse(
        { error: 'This WhatsApp number is already registered to another member.' },
        409
      )
    }

    // 3. Cooldown check (60s) & hourly limit (5/hour)
    const oneHourAgo = new Date(Date.now() - 60 * 60 * 1000).toISOString()
    const { data: recentOtps } = await supabaseAdmin
      .from('web_wa_otp_requests')
      .select('created_at')
      .eq('auth_user_id', authUserId)
      .gte('created_at', oneHourAgo)
      .order('created_at', { ascending: false })

    if (recentOtps && recentOtps.length >= 5) {
      return jsonResponse(
        { error: 'Too many OTP requests. Please try again in 1 hour.' },
        429
      )
    }
    if (recentOtps && recentOtps.length > 0) {
      const elapsedSec = (Date.now() - new Date(recentOtps[0].created_at).getTime()) / 1000
      if (elapsedSec < 60) {
        return jsonResponse(
          { error: `Please wait ${Math.ceil(60 - elapsedSec)}s before requesting a new OTP.` },
          429
        )
      }
    }

    // 4. Generate 6-digit OTP and store SHA-256 hash
    const otpArray = new Uint32Array(1)
    crypto.getRandomValues(otpArray)
    const otpCode = String(100000 + (otpArray[0] % 900000))
    const otpHash = await sha256Hex(`${authUserId}:${normalizedPhone}:${otpCode}`)
    const expiresAt = new Date(Date.now() + 5 * 60 * 1000).toISOString()

    const { data: insertedOtp, error: insertErr } = await supabaseAdmin
      .from('web_wa_otp_requests')
      .insert({
        auth_user_id: authUserId,
        member_id: member.id,
        phone_wa: normalizedPhone,
        otp_hash: otpHash,
        expires_at: expiresAt,
      })
      .select('id')
      .single()

    if (insertErr) {
      return jsonResponse({ error: 'Failed to create OTP request.' }, 500)
    }

    // 5. Dispatch WhatsApp message via Fonnte API
    const fonnteMessage =
      `*Zen Family Spa & Reflexology*\n\n` +
      `Kode verifikasi (OTP) Anda: *${otpCode}*\n` +
      `Berlaku selama 5 menit.\n\n` +
      `Nomor ini akan menjadi ID Member Anda dan tujuan pengiriman struk digital transaksi. Jangan bagikan kode ini kepada siapa pun.`

    const formBody = new URLSearchParams({
      target: toFonnteTarget(normalizedPhone),
      message: fonnteMessage,
      countryCode: '62',
    })

    const rollbackOtpRow = async () => {
      if (insertedOtp?.id) {
        await supabaseAdmin
          .from('web_wa_otp_requests')
          .delete()
          .eq('id', insertedOtp.id)
      }
    }

    let fonnteRes: Response
    try {
      fonnteRes = await fetch('https://api.fonnte.com/send', {
        method: 'POST',
        headers: {
          Authorization: fonnteToken,
          'Content-Type': 'application/x-www-form-urlencoded',
        },
        body: formBody.toString(),
      })
    } catch (fetchErr) {
      const reason =
        fetchErr instanceof Error ? fetchErr.message : 'Network error calling Fonnte API.'
      await rollbackOtpRow()
      console.error(
        '[send-wa-otp] Fonnte send failed:',
        JSON.stringify({
          http_status: null,
          fonnte_status: false,
          reason,
          member_id: member.id,
        })
      )
      return jsonResponse(
        { error: reason || 'Failed to send WhatsApp OTP via Fonnte.' },
        502
      )
    }

    const fonnteData = await fonnteRes.json().catch(() => ({}))
    if (!fonnteRes.ok || fonnteData?.status === false) {
      const reason =
        typeof fonnteData?.reason === 'string' && fonnteData.reason.trim()
          ? fonnteData.reason.trim()
          : 'Failed to send WhatsApp OTP via Fonnte.'
      await rollbackOtpRow()
      console.error(
        '[send-wa-otp] Fonnte send failed:',
        JSON.stringify({
          http_status: fonnteRes.status,
          fonnte_status: fonnteData?.status ?? null,
          reason,
          member_id: member.id,
        })
      )
      return jsonResponse({ error: reason }, 502)
    }

    return jsonResponse({
      success: true,
      phone_wa: normalizedPhone,
      expires_in_seconds: 300,
    })
  } catch (err) {
    return jsonResponse(
      { error: err instanceof Error ? err.message : 'Unexpected server error.' },
      500
    )
  }
})
