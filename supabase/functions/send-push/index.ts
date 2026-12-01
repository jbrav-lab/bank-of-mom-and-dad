// ════════════════════════════════════════════════════════════════════
//  send-push — Supabase Edge Function
//  Sends whatever is waiting in public.notifications to the recipients'
//  phones (Web Push). The database calls it after each new message
//  (migration 007). It takes no input, so calling it from outside only
//  sends messages that were already queued.
//
//  Deploy with JWT verification OFF (the database calls it without a login):
//    supabase functions deploy send-push --no-verify-jwt
//  Secrets (Edge Functions → Secrets): VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY, VAPID_SUBJECT
//  SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided automatically.
// ════════════════════════════════════════════════════════════════════
import { createClient } from 'npm:@supabase/supabase-js@2.118.0';
import webpush from 'npm:web-push@3.6.7';

const sb = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
  auth: { persistSession: false, autoRefreshToken: false },
});

webpush.setVapidDetails(
  Deno.env.get('VAPID_SUBJECT') || 'https://jbrav-lab.github.io/bank-of-mom-and-dad/',
  Deno.env.get('VAPID_PUBLIC_KEY')!,
  Deno.env.get('VAPID_PRIVATE_KEY')!,
);

// Same list as save_push_subscription(): only real browser push services.
const ALLOWED = /^https:\/\/(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|web\.push\.apple\.com|[a-z0-9-]+\.notify\.windows\.com)\//;

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

Deno.serve(async (req) => {
  if (req.method !== 'POST') return json({ error: 'POST only' }, 405);

  const { data: items, error } = await sb.rpc('claim_notifications');
  if (error) { console.error(error); return json({ error: 'claim failed' }, 500); }

  let sent = 0;
  for (const n of items ?? []) {
    const { data: subs } = await sb.from('push_subscriptions')
      .select('endpoint,p256dh,auth').eq('profile_id', n.profile_id);
    const results: string[] = [];
    for (const s of subs ?? []) {
      if (!ALLOWED.test(s.endpoint)) { results.push('blocked'); continue; }
      try {
        await webpush.sendNotification(
          { endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } },
          JSON.stringify({ title: n.title, body: n.body, tag: `n${n.id}` }),
          { TTL: 60 * 60 * 24, urgency: 'normal' },
        );
        results.push('ok');
        sent++;
      } catch (e) {
        const code = (e as { statusCode?: number }).statusCode;
        if (code === 404 || code === 410) {
          // The phone unsubscribed or the app was removed: forget it.
          await sb.from('push_subscriptions').delete().eq('endpoint', s.endpoint);
          results.push('gone');
        } else {
          console.error('push failed', code, (e as Error).message);
          results.push(`err ${code ?? ''}`.trim());
        }
      }
    }
    await sb.from('notifications').update({ result: results.join(',') || 'no device' }).eq('id', n.id);
  }
  return json({ claimed: items?.length ?? 0, sent });
});
