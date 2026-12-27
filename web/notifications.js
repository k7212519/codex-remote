// Android Chromium displays persistent notifications through a service worker.
// Do not intercept requests or retain conversation data in a page cache.
self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  event.waitUntil(
    (async () => {
      const windows = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
      const target = windows.find((client) => client.url === self.location.origin + '/');
      if (target) await target.focus();
      else await self.clients.openWindow('/');
    })()
  );
});
