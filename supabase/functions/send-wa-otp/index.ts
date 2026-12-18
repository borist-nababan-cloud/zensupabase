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

// Keep only digit normalization; outbound dispatch uses Outlet WhatsApp Bridge (zen-wa-bridge).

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
    const supabaseUrl = (Deno.env.get('SUPABASE_URL') || '').trim()
    const serviceRoleKey = (Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '').trim()
    const bridgeUrl = (Deno.env.get('WA_BRIDGE_URL') || '').trim().replace(/\/+$/, '')
    const bridgeSecret = (Deno.env.get('WA_BRIDGE_SECRET') || '').trim()
    const defaultOtpOutlet = (Deno.env.get('WA_OTP_DEFAULT_OUTLET') || '').trim()

    if (!supabaseUrl || !serviceRoleKey || !bridgeUrl || !bridgeSecret) {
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
      .select('id, full_name, phone_otentication, preferred_outlet')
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

    // 5. Dispatch WhatsApp message via Outlet WhatsApp Bridge (zen-wa-bridge)
    const otpMessage =
      `*Zen Family Spa & Reflexology*\n\n` +
      `Kode verifikasi (OTP) Anda: *${otpCode}*\n` +
      `Berlaku selama 5 menit.\n\n` +
      `Nomor ini akan menjadi ID Member Anda dan tujuan pengiriman struk digital transaksi. Jangan bagikan kode ini kepada siapa pun.`

    const rollbackOtpRow = async () => {
      if (insertedOtp?.id) {
        await supabaseAdmin
          .from('web_wa_otp_requests')
          .delete()
          .eq('id', insertedOtp.id)
      }
    }

    const { data: connectedSessions, error: sessionsErr } = await supabaseAdmin
      .from('crm_wa_sessions')
      .select('kode_outlet, wa_phone, connected_by, last_heartbeat_at, updated_at')
      .eq('status', 'CONNECTED')
      .order('last_heartbeat_at', { ascending: false, nullsFirst: false })
      .order('kode_outlet', { ascending: true })

    if (sessionsErr || !connectedSessions || connectedSessions.length === 0) {
      await rollbackOtpRow()
      console.error(
        '[send-wa-otp] No connected WA bridge session available:',
        JSON.stringify({
          member_id: member.id,
          error: sessionsErr?.message || 'zero_connected_sessions',
        })
      )
      return jsonResponse(
        {
          error:
            'WhatsApp verification service is temporarily unavailable (no connected outlet session). Please try again shortly.',
        },
        503
      )
    }

    const sessionByOutlet = new Map<string, (typeof connectedSessions)[number]>()
    for (const s of connectedSessions) {
      const code = typeof s.kode_outlet === 'string' ? s.kode_outlet.trim() : ''
      if (code && !sessionByOutlet.has(code)) {
        sessionByOutlet.set(code, s)
      }
    }

    const candidates: Array<(typeof connectedSessions)[number]> = []
    const addedOutlets = new Set<string>()
    const addCandidateByCode = (rawCode: unknown) => {
      const code = typeof rawCode === 'string' ? rawCode.trim() : ''
      if (!code || addedOutlets.has(code)) return
      const found = sessionByOutlet.get(code)
      if (found) {
        candidates.push(found)
        addedOutlets.add(code)
      }
    }

    addCandidateByCode(member.preferred_outlet)
    addCandidateByCode(defaultOtpOutlet)
    addCandidateByCode('111')
    for (const s of connectedSessions) {
      addCandidateByCode(s.kode_outlet)
    }

    const maxAttempts = Math.min(candidates.length, 3)
    let lastError = 'Failed to send WhatsApp OTP via Outlet WhatsApp Bridge.'

    for (let idx = 0; idx < maxAttempts; idx++) {
      const sess = candidates[idx]
      const outletCode = sess.kode_outlet.trim()

      let targetChatId = ''
      let targetRemoteJid = normalizedPhone
      const { data: chatRow } = await supabaseAdmin
        .from('crm_wa_chats')
        .select('id, remote_jid, phone_number')
        .eq('kode_outlet', outletCode)
        .eq('phone_number', normalizedPhone)
        .order('last_message_at', { ascending: false })
        .limit(1)
        .maybeSingle()

      if (chatRow?.remote_jid) {
        targetChatId = chatRow.id
        targetRemoteJid = chatRow.remote_jid
      }

      let bridgeRes: Response
      try {
        bridgeRes = await fetch(`${bridgeUrl}/api/messages/send-text`, {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            'X-Bridge-Secret': bridgeSecret,
          },
          body: JSON.stringify({
            kode_outlet: outletCode,
            chat_id: targetChatId,
            remote_jid: targetRemoteJid,
            text: otpMessage,
            sent_by_user_id: authUserId,
            sent_by_name: 'Sistem OTP Zen',
            sent_by_role: 0,
          }),
          signal: AbortSignal.timeout(15000),
        })
      } catch (fetchErr) {
        lastError =
          fetchErr instanceof Error ? fetchErr.message : 'Network error calling Outlet WhatsApp Bridge.'
        console.error(
          '[send-wa-otp] WA Bridge network failure:',
          JSON.stringify({
            attempt: idx + 1,
            kode_outlet: outletCode,
            reason: lastError,
            member_id: member.id,
          })
        )
        continue
      }

      const bridgeData = await bridgeRes.json().catch(() => ({}))
      if (bridgeRes.ok && typeof bridgeData?.error !== 'string') {
        return jsonResponse({
          success: true,
          phone_wa: normalizedPhone,
          expires_in_seconds: 300,
          provider: 'OUTLET_WA_BRIDGE',
          sender_outlet: outletCode,
        })
      }

      lastError =
        typeof bridgeData?.error === 'string' && bridgeData.error.trim()
          ? bridgeData.error.trim()
          : `Outlet WhatsApp Bridge returned HTTP ${bridgeRes.status}.`
      console.error(
        '[send-wa-otp] WA Bridge send failed:',
        JSON.stringify({
          attempt: idx + 1,
          kode_outlet: outletCode,
          http_status: bridgeRes.status,
          reason: lastError,
          member_id: member.id,
        })
      )
    }

    await rollbackOtpRow()
    return jsonResponse({ error: lastError }, 502)
  } catch (err) {
    return jsonResponse(
      { error: err instanceof Error ? err.message : 'Unexpected server error.' },
      500
    )
  }
})
