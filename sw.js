// Service worker: shows push notifications and opens the app when one is tapped.
// It does not cache anything (the app always loads fresh from GitHub Pages).
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', e => e.waitUntil(self.clients.claim()));

self.addEventListener('push', e => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch { d = { body: e.data ? e.data.text() : '' }; }
  e.waitUntil(self.registration.showNotification(d.title || 'בנק אמא ואבא', {
    body: d.body || '',
    icon: 'icon-192.png',
    badge: 'icon-192.png',
    tag: d.tag || undefined,
    lang: 'he',
    dir: 'rtl',
  }));
});

self.addEventListener('notificationclick', e => {
  e.notification.close();
  e.waitUntil((async () => {
    const wins = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    for (const w of wins) {
      w.postMessage({ type: 'refresh' });     // the open app reloads its numbers
      if ('focus' in w) return w.focus();
    }
    return self.clients.openWindow(self.registration.scope);
  })());
});
