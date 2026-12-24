import { createClient } from 'npm:@supabase/supabase-js@2'

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const HOLDING_OUTLET = '111'
const HOLDING_ROLES = new Set([5, 8, 13, 18, 20])
const BRANCH_ALLOWED_ROLES = new Set([5, 6, 8, 13, 14, 19])
const ALLOWED_ROLES = new Set([5, 6, 8, 13, 14, 18, 19, 20])
const LOCKED_OUTLET_ROLES = new Set([6, 14, 19])
const MULTI_OUTLET_ROLES = new Set([5, 8, 13])
const ALLOWED_ACTIONS = new Set(['connect', 'disconnect', 'send_text', 'send_media', 'status'])

function jsonResponse(payload: unknown, status = 200): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  })
}

async function callBridge(
  bridgeUrl: string,
  bridgeSecret: string,
  method: 'GET' | 'POST',
  path: string,
  body?: unknown
): Promise<{ ok: boolean; status: number; data: Record<string, unknown> }> {
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), 20000)
  try {
    const cleanBase = bridgeUrl.replace(/\/+$/, '')
    const res = await fetch(`${cleanBase}${path}`, {
      method,
      headers: {
        'X-Bridge-Secret': bridgeSecret,
        ...(body !== undefined ? { 'Content-Type': 'application/json' } : {}),
      },
      body: body !== undefined ? JSON.stringify(body) : undefined,
      signal: controller.signal,
    })

    const text = await res.text()
    let parsed: Record<string, unknown> = {}
    try {
      parsed = text ? (JSON.parse(text) as Record<string, unknown>) : {}
    } catch {
      parsed = { raw: text }
    }
    return { ok: res.ok, status: res.status, data: parsed }
  } catch (err) {
    const message =
      err instanceof Error && err.name === 'AbortError'
        ? 'Koneksi ke WhatsApp Bridge melebihi batas waktu (timeout 20 detik).'
        : err instanceof Error
          ? err.message
          : 'Gagal menghubungi layanan WhatsApp Bridge.'
    return { ok: false, status: 502, data: { error: message } }
  } finally {
    clearTimeout(timer)
  }
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders })
  }

  if (req.method !== 'POST') {
    return jsonResponse({ error: 'Metode tidak diizinkan. Gunakan POST.' }, 405)
  }

  try {
    const supabaseUrl = (Deno.env.get('SUPABASE_URL') || '').trim()
    const serviceRoleKey = (Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '').trim()
    const bridgeUrl = (Deno.env.get('WA_BRIDGE_URL') || '').trim()
    const bridgeSecret = (Deno.env.get('WA_BRIDGE_SECRET') || '').trim()

    if (!supabaseUrl || !serviceRoleKey) {
      return jsonResponse({ error: 'Konfigurasi server Supabase belum lengkap.' }, 500)
    }

    const authHeader = req.headers.get('Authorization') || ''
    const token = authHeader.replace(/^Bearer\s+/i, '').trim()
    if (!token) {
      return jsonResponse({ error: 'Token otorisasi tidak ditemukan.' }, 401)
    }

    const supabaseAdmin = createClient(supabaseUrl, serviceRoleKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    })

    // 1. Verify caller JWT
    const { data: userData, error: userErr } = await supabaseAdmin.auth.getUser(token)
    if (userErr || !userData?.user) {
      return jsonResponse({ error: 'Sesi login tidak valid atau telah berakhir.' }, 401)
    }
    const callerUid = userData.user.id

    // 2. Load caller profile & enforce strict RBAC
    const { data: profile, error: profileErr } = await supabaseAdmin
      .from('users_profile')
      .select('uid, user_role, role_user, kode_outlet, full_name, email, is_active')
      .eq('uid', callerUid)
      .maybeSingle()

    if (profileErr || !profile) {
      return jsonResponse({ error: 'Profil pengguna tidak ditemukan.' }, 403)
    }

    if (profile.is_active === false) {
      return jsonResponse({ error: 'Akun pengguna berstatus nonaktif.' }, 403)
    }

    const callerRole = Number(profile.user_role ?? profile.role_user ?? 0)
    if (!ALLOWED_ROLES.has(callerRole)) {
      return jsonResponse(
        { error: `Akses ditolak. Role ${callerRole} tidak diizinkan mengakses CRM WhatsApp.` },
        403
      )
    }

    const callerOutlet = typeof profile.kode_outlet === 'string' ? profile.kode_outlet.trim() : ''

    const callerName =
      (typeof profile.full_name === 'string' && profile.full_name.trim()) ||
      (typeof profile.email === 'string' && profile.email.trim()) ||
      userData.user.email ||
      'Staf WHM'

    // 3. Parse & validate action payload
    const body = await req.json().catch(() => null)
    if (!body || typeof body !== 'object') {
      return jsonResponse({ error: 'Payload JSON tidak valid.' }, 400)
    }

    const action = typeof body.action === 'string' ? body.action.trim().toLowerCase() : ''
    if (!ALLOWED_ACTIONS.has(action)) {
      return jsonResponse({ error: 'Aksi tidak valid.' }, 400)
    }

    const requestedOutlet = typeof body.kode_outlet === 'string' ? body.kode_outlet.trim() : ''
    const isHoldingTarget = requestedOutlet === HOLDING_OUTLET
    let targetOutlet = ''

    if (isHoldingTarget) {
      if (!HOLDING_ROLES.has(callerRole)) {
        return jsonResponse(
          { error: `Akses ditolak. Role ${callerRole} tidak diizinkan mengelola WhatsApp Holding (111).` },
          403
        )
      }
      targetOutlet = HOLDING_OUTLET
    } else {
      if (!BRANCH_ALLOWED_ROLES.has(callerRole)) {
        return jsonResponse(
          { error: `Akses ditolak. Role ${callerRole} tidak diizinkan mengakses CRM WhatsApp Outlet.` },
          403
        )
      }
      if (LOCKED_OUTLET_ROLES.has(callerRole) && !callerOutlet) {
        return jsonResponse({ error: 'Kode outlet belum terdaftar pada profil Anda.' }, 403)
      }
      targetOutlet = LOCKED_OUTLET_ROLES.has(callerRole) ? callerOutlet : requestedOutlet
      if (!targetOutlet) {
        return jsonResponse({ error: 'Kode outlet tujuan wajib diisi.' }, 400)
      }
      if (LOCKED_OUTLET_ROLES.has(callerRole) && requestedOutlet && requestedOutlet !== callerOutlet) {
        return jsonResponse(
          { error: `Akses ditolak. Anda terkunci pada cabang ${callerOutlet}.` },
          403
        )
      }
    }

    if (!bridgeUrl || !bridgeSecret) {
      return jsonResponse(
        { error: 'Layanan WhatsApp Bridge belum dikonfigurasi pada environment ini.' },
        503
      )
    }

    // 4. Action-specific authorization & forwarding
    if (action === 'connect') {
      const canConnect = isHoldingTarget
        ? HOLDING_ROLES.has(callerRole)
        : callerRole === 19 && targetOutlet === callerOutlet
      if (!canConnect) {
        return jsonResponse(
          {
            error:
              'Akses ditolak. Hanya Resepsionis Cabang (Role 19) pada outlet terkait yang dapat melakukan Scan QR WhatsApp.',
          },
          403
        )
      }

      await supabaseAdmin.from('crm_wa_audit_logs').insert({
        kode_outlet: targetOutlet,
        action: 'REQUEST_QR',
        actor_uid: callerUid,
        actor_name: callerName,
        actor_role: callerRole,
        details: { source: 'crm-wa-proxy', mode: isHoldingTarget ? 'HOLDING' : 'OUTLET' },
      })

      const res = await callBridge(bridgeUrl, bridgeSecret, 'POST', '/api/sessions/connect', {
        kode_outlet: targetOutlet,
        force: Boolean(body.force),
        actor_uid: callerUid,
        actor_name: callerName,
        actor_role: callerRole,
      })
      return jsonResponse(res.data, res.status)
    }

    if (action === 'disconnect') {
      const canDisconnect = isHoldingTarget
        ? HOLDING_ROLES.has(callerRole)
        : (callerRole === 19 && targetOutlet === callerOutlet) || callerRole === 8
      if (!canDisconnect) {
        return jsonResponse(
          {
            error:
              'Akses ditolak. Hanya Resepsionis Cabang (Role 19) atau SUPERUSER (Role 8) yang dapat memutuskan koneksi WhatsApp.',
          },
          403
        )
      }

      const res = await callBridge(bridgeUrl, bridgeSecret, 'POST', '/api/sessions/disconnect', {
        kode_outlet: targetOutlet,
        actor_uid: callerUid,
        actor_name: callerName,
        actor_role: callerRole,
      })
      return jsonResponse(res.data, res.status)
    }

    if (action === 'status') {
      if (!isHoldingTarget && !MULTI_OUTLET_ROLES.has(callerRole) && targetOutlet !== callerOutlet) {
        return jsonResponse({ error: 'Akses ditolak untuk outlet lain.' }, 403)
      }
      const res = await callBridge(
        bridgeUrl,
        bridgeSecret,
        'GET',
        `/api/sessions/status?kode_outlet=${encodeURIComponent(targetOutlet)}`
      )
      return jsonResponse(res.data, res.status)
    }

    // Send actions (send_text / send_media):
    // - Holding (111): Role [5, 8, 13, 18, 20]
    // - Branch outlet: strictly Role 19 or Role 6 on own outlet
    const canSend = isHoldingTarget
      ? HOLDING_ROLES.has(callerRole)
      : (callerRole === 19 || callerRole === 6) && targetOutlet === callerOutlet
    if (!canSend) {
      return jsonResponse(
        {
          error: isHoldingTarget
            ? 'Akses ditolak. Anda tidak diizinkan mengirim pesan WhatsApp Holding (111).'
            : 'Akses ditolak. Hanya Resepsionis (Role 19) atau Admin Cabang (Role 6) pada outlet terkait yang dapat mengirim pesan.',
        },
        403
      )
    }

    const chatId = typeof body.chat_id === 'string' ? body.chat_id.trim() : ''
    if (!UUID_RE.test(chatId)) {
      return jsonResponse({ error: 'chat_id wajib berupa UUID yang valid.' }, 400)
    }

    const { data: chatRow, error: chatErr } = await supabaseAdmin
      .from('crm_wa_chats')
      .select('id, kode_outlet, remote_jid, remote_lid, phone_number')
      .eq('id', chatId)
      .maybeSingle()

    if (chatErr) {
      return jsonResponse({ error: `Gagal memverifikasi chat: ${chatErr.message}` }, 500)
    }
    if (!chatRow) {
      return jsonResponse({ error: 'Percakapan WhatsApp tidak ditemukan.' }, 404)
    }
    if (String(chatRow.kode_outlet).trim() !== targetOutlet) {
      return jsonResponse({ error: 'Akses ditolak. Percakapan ini milik cabang lain.' }, 403)
    }

    if (action === 'send_text') {
      const text = typeof body.text === 'string' ? body.text.trim() : ''
      if (!text) {
        return jsonResponse({ error: 'Isi pesan tidak boleh kosong.' }, 400)
      }
      if (text.length > 4096) {
        return jsonResponse({ error: 'Panjang pesan maksimal 4.096 karakter.' }, 400)
      }

      const res = await callBridge(bridgeUrl, bridgeSecret, 'POST', '/api/messages/send-text', {
        kode_outlet: targetOutlet,
        chat_id: chatRow.id,
        remote_jid: chatRow.remote_jid,
        text,
        sent_by_user_id: callerUid,
        sent_by_name: callerName,
        sent_by_role: callerRole,
      })
      return jsonResponse(res.data, res.status)
    }

    if (action === 'send_media') {
      const mediaPath = typeof body.media_path === 'string' ? body.media_path.trim() : ''
      const mediaMime = typeof body.media_mime === 'string' ? body.media_mime.trim() : ''
      const mediaFilename =
        typeof body.media_filename === 'string' ? body.media_filename.trim() : 'lampiran'
      const caption = typeof body.caption === 'string' ? body.caption.trim() : ''

      if (!mediaPath || !mediaMime) {
        return jsonResponse({ error: 'Path dan tipe MIME lampiran wajib diisi.' }, 400)
      }
      if (!mediaPath.startsWith(`${targetOutlet}/`) || mediaPath.includes('..')) {
        return jsonResponse({ error: 'Path media tidak valid untuk outlet ini.' }, 403)
      }
      if (caption.length > 1024) {
        return jsonResponse({ error: 'Caption lampiran maksimal 1.024 karakter.' }, 400)
      }

      const res = await callBridge(bridgeUrl, bridgeSecret, 'POST', '/api/messages/send-media', {
        kode_outlet: targetOutlet,
        chat_id: chatRow.id,
        remote_jid: chatRow.remote_jid,
        media_path: mediaPath,
        media_mime: mediaMime,
        media_filename: mediaFilename,
        caption,
        sent_by_user_id: callerUid,
        sent_by_name: callerName,
        sent_by_role: callerRole,
      })
      return jsonResponse(res.data, res.status)
    }

    return jsonResponse({ error: 'Aksi tidak dikenali.' }, 400)
  } catch (err) {
    return jsonResponse(
      { error: err instanceof Error ? err.message : 'Kesalahan internal server.' },
      500
    )
  }
})
