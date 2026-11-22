'use strict';
// The Flutter app used to live at the site root and registered this worker with
// scope "/". It now lives under /flutter/ (with its own worker there) and the JS
// frontend owns "/". Browsers that still have the old root worker fetch this file
// on their next visit: it removes the old Flutter caches, unregisters itself and
// reloads open pages so they are served straight from the network again.
self.addEventListener('install', () => self.skipWaiting());

self.addEventListener('activate', (event) => {
  event.waitUntil((async () => {
    const keys = await caches.keys();
    await Promise.all(keys
      .filter((key) => key.startsWith('flutter-'))
      .map((key) => caches.delete(key)));
    await self.registration.unregister();
    const windows = await self.clients.matchAll({ type: 'window' });
    windows.forEach((client) => client.navigate(client.url));
  })());
});
