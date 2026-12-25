// Только уведомления: страницы и данные не кешируются, поэтому обновления ERP приходят как раньше.
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', e => e.waitUntil(self.clients.claim()));
self.addEventListener('push', e => {
  let d = {}; try { d = e.data.json(); } catch (x) {}
  e.waitUntil(self.registration.showNotification(d.title || 'VM Beauty ERP', { body: d.body || '', icon: 'logos/vm-192.png', data: { open: d.open || '' } }));
});
self.addEventListener('notificationclick', e => {
  e.notification.close();
  const open = (e.notification.data || {}).open || '';
  e.waitUntil((async () => {
    const w = (await self.clients.matchAll({ type: 'window', includeUncontrolled: true })).find(c => c.url.startsWith(self.registration.scope));
    if (w) { try { await w.focus(); w.postMessage({ open }); return; } catch (x) {} }
    await self.clients.openWindow('./' + (open ? '?open=' + encodeURIComponent(open) : ''));
  })());
});
