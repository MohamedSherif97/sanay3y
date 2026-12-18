// SANAY3Y — web push sender. Called only by the database (x-hook-secret).
import webpush from 'npm:web-push@3.6.7'
import { createClient } from 'npm:@supabase/supabase-js@2'

const SUPABASE_URL = Deno.env.get('SUPABASE_URL')!
const SERVICE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
const HOOK_SECRET = Deno.env.get('HOOK_SECRET') ?? ''
const VAPID_PUBLIC = Deno.env.get('VAPID_PUBLIC_KEY') ?? ''
const VAPID_PRIVATE = Deno.env.get('VAPID_PRIVATE_KEY') ?? ''
const VAPID_SUBJECT = Deno.env.get('VAPID_SUBJECT') ?? 'mailto:sanay3y@mohamedsherif97.dev'
const APP_URL = 'https://mohamedsherif97.github.io/sanay3y/'

webpush.setVapidDetails(VAPID_SUBJECT, VAPID_PUBLIC, VAPID_PRIVATE)
const db = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } })

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } })

const CAT: Record<string, string> = {
  plumbing: 'سباكة', electrical: 'كهرباء', hvac: 'تكييف',
  appliances: 'أجهزة منزلية', carpentry: 'نجارة',
}

type Sub = { endpoint: string; p256dh: string; auth: string; user_id: string }

async function send(subs: Sub[], title: string, body: string, url: string, kind: string, payload: unknown) {
  const results: { endpoint: string; status: string; http?: number; error?: string }[] = []
  for (const s of subs) {
    let status = 'sent', http: number | undefined, error: string | undefined
    try {
      const res = await webpush.sendNotification(
        { endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } },
        JSON.stringify({ title, body, url, tag: kind }),
        { TTL: 3600, urgency: 'high' },
      )
      http = res.statusCode
    } catch (e: any) {
      status = 'failed'
      http = e?.statusCode
      error = String(e?.body || e?.message || e).slice(0, 300)
      if (e?.statusCode === 404 || e?.statusCode === 410) {
        await db.from('push_subscriptions').update({ active: false }).eq('endpoint', s.endpoint)
      }
    }
    results.push({ endpoint: s.endpoint, status, http, error })
    await db.from('push_deliveries').insert({
      kind, user_id: s.user_id, endpoint: s.endpoint, status,
      http_status: http ?? null, error: error ?? null, payload: { title, body, url },
    })
  }
  return results
}

async function subsFor(userIds: string[]): Promise<Sub[]> {
  if (!userIds.length) return []
  const { data } = await db.from('push_subscriptions')
    .select('endpoint,p256dh,auth,user_id').eq('active', true).in('user_id', userIds)
  return (data ?? []) as Sub[]
}

Deno.serve(async (req) => {
  if (req.method !== 'POST') return json({ error: 'METHOD' }, 405)
  if (!HOOK_SECRET || req.headers.get('x-hook-secret') !== HOOK_SECRET) return json({ error: 'FORBIDDEN' }, 403)

  let kind = '', payload: any = {}
  try { const b = await req.json(); kind = b.kind; payload = b.payload ?? {} }
  catch { return json({ error: 'BAD_JSON' }, 400) }

  if (kind === 'test') {
    const userId = payload.user_id
    if (!userId) return json({ error: 'USER_REQUIRED' }, 400)
    const subs = await subsFor([userId])
    const title = payload.title ?? 'إشعار تجريبي من صنايعي'
    const body = payload.body ?? 'لو شفت الرسالة دي، الإشعارات شغالة على موبايلك ✓'
    const res = await send(subs, title, body, APP_URL, 'test', payload)
    return json({ kind, subscriptions: subs.length, results: res })
  }

  if (kind === 'new_request') {
    const { data: r } = await db.from('service_requests')
      .select('id,request_code,category,governorate,district,urgency,current_state')
      .eq('id', payload.request_id).maybeSingle()
    if (!r) return json({ error: 'NOT_FOUND' }, 404)

    const { data: pros } = await db.from('profiles')
      .select('id,professional_profiles!inner(verification_status,is_available)')
      .eq('role', 'professional').eq('governorate', r.governorate)
      .eq('is_active', true)
    const ids = (pros ?? [])
      .filter((p: any) => p.professional_profiles?.verification_status === 'verified'
        && p.professional_profiles?.is_available !== false)
      .map((p: any) => p.id)

    const subs = await subsFor(ids)
    const cat = CAT[r.category] ?? r.category
    const urgent = r.urgency === 'urgent' || r.urgency === 'emergency' ? ' · مستعجل' : ''
    const title = 'طلب جديد قريب منك'
    const body = `${cat} — ${r.governorate}، ${r.district}${urgent}. افتح التطبيق تشوف التفاصيل.`
    const res = await send(subs, title, body, `${APP_URL}?req=${r.id}`, kind, payload)
    return json({ kind, recipients: ids.length, subscriptions: subs.length, sent: res.filter(x => x.status === 'sent').length, failed: res.filter(x => x.status !== 'sent').length })
  }

  if (kind === 'new_offer') {
    const { data: o } = await db.from('offers')
      .select('id,request_id,professional_id,inspection_fee_egp,status').eq('id', payload.offer_id).maybeSingle()
    if (!o) return json({ error: 'NOT_FOUND' }, 404)
    const { data: r } = await db.from('service_requests')
      .select('id,customer_id,category,request_code').eq('id', o.request_id).maybeSingle()
    if (!r) return json({ error: 'NOT_FOUND' }, 404)
    const { data: pro } = await db.from('professional_profiles')
      .select('display_name').eq('user_id', o.professional_id).maybeSingle()

    const subs = await subsFor([r.customer_id])
    const cat = CAT[r.category] ?? r.category
    const title = 'عرض جديد على طلبك'
    const body = `${pro?.display_name ?? 'صنايعي'} قدّم عرض على ${cat}: معاينة ${o.inspection_fee_egp} ج.م.`
    const res = await send(subs, title, body, `${APP_URL}?req=${r.id}`, kind, payload)
    return json({ kind, subscriptions: subs.length, sent: res.filter(x => x.status === 'sent').length, failed: res.filter(x => x.status !== 'sent').length })
  }

  return json({ error: 'UNKNOWN_KIND', kind }, 400)
})
