// Отправляет уведомления на телефоны. Вызывает только база (push_send) и подтверждает себя секретом из push_cfg,
// поэтому проверка входа (verify_jwt) у функции выключена.
import { createClient } from 'npm:@supabase/supabase-js@2.120.0';
import { encrypt, known, newKeys, type Sub, vapid } from './webpush.ts';

const SITE = 'https://vm-beauty.github.io/beauty-erp/';
const out = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { 'Content-Type': 'application/json' } });

Deno.serve(async (req) => {
  if (req.method !== 'POST') return out({ error: 'method' }, 405);
  const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
  const { data: c } = await db.from('push_cfg').select('*').eq('id', 1).maybeSingle();
  if (!c || req.headers.get('x-push-secret') !== c.secret) return out({ error: 'forbidden' }, 403);
  const m = await req.json().catch(() => ({}));
  if (!c.pub) {
    await db.from('push_cfg').update(await newKeys()).eq('id', 1).is('pub', null);
    const { data } = await db.from('push_cfg').select('pub,priv').eq('id', 1).single();
    Object.assign(c, data);
  }
  if (m.kind === 'init') return out({ ok: true, key: c.pub });

  const { data: subs, error } = await db.rpc('push_targets', { kind: m.kind, by_uid: m.by });
  if (error) return out({ error: error.message }, 500);
  const text = JSON.stringify({ title: m.title, body: m.body, open: m.open || '' });
  const res = await Promise.all((subs as Sub[]).map(async (s) => {
    const host = known(s.endpoint) ? new URL(s.endpoint).hostname : '';
    if (!host) return { host: 'unknown', status: 0 };
    try {
      const r = await fetch(s.endpoint, {
        method: 'POST',
        headers: { Authorization: await vapid(s.endpoint, c.pub, c.priv, SITE), 'Content-Encoding': 'aes128gcm', 'Content-Type': 'application/octet-stream', TTL: '86400', Urgency: 'high' },
        body: await encrypt(s, text),
      });
      const t = r.ok ? '' : (await r.text()).slice(0, 200);
      if (r.status === 404 || r.status === 410) await db.from('push_subs').delete().eq('endpoint', s.endpoint);  // уведомления на устройстве выключили
      return { host, status: r.status, error: t || undefined };
    } catch (e) { return { host, status: 0, error: String(e).slice(0, 200) }; }
  }));
  if (res.some((r) => r.status < 200 || r.status > 299)) console.error('push', JSON.stringify(res));
  return out({ sent: res });
});
