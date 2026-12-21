/* SANAY3Y service worker — scope /sanay3y/ only.
   Never move this file to the origin root: the origin is shared with another app. */
const BUILD = 'v0.9.20-2026-12-21';
const CACHE = 'sanay3y-' + BUILD;
const SHELL = ['./index.html', './vendor/supabase.js', './manifest.json', './icon-192.png', './icon-512.png', './icon-512-maskable.png'];
const SHELL_TIMEOUT = 4000;

self.addEventListener('install', (event) => {
  event.waitUntil(
    caches.open(CACHE).then((c) => c.addAll(SHELL)).then(() => self.skipWaiting())
  );
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

/* Network-first for the shell so a new deploy shows up on the next open,
   cache-first for the rest so the app still opens with no network. */
self.addEventListener('fetch', (event) => {
  if (event.request.method !== 'GET') return;
  const url = new URL(event.request.url);
  if (url.origin !== self.location.origin) return;

  const isShell = event.request.mode === 'navigate' ||
    url.pathname === '/sanay3y/' ||
    url.pathname.endsWith('/index.html');

  if (isShell) {
    const net = fetch(event.request).then((res) => {
      if (res && res.ok) {
        const copy = res.clone();
        caches.open(CACHE).then((c) => c.put('./index.html', copy)).catch(() => {});
      }
      return res;
    });
    net.catch(() => {});
    event.respondWith(
      Promise.race([
        net,
        new Promise((resolve) => setTimeout(() => resolve(caches.match('./index.html')), SHELL_TIMEOUT)),
      ]).then((res) => res || caches.match('./index.html'))
    );
    return;
  }

  event.respondWith(
    caches.match(event.request).then((hit) => hit || fetch(event.request).then((res) => {
      if (res && res.ok && (url.pathname.endsWith('.png') || url.pathname.endsWith('.json'))) {
        const copy = res.clone();
        caches.open(CACHE).then((c) => c.put(event.request, copy)).catch(() => {});
      }
      return res;
    }).catch(() => caches.match('./index.html')))
  );
});

/* let the page ask which build the worker is running, so a stale shell is visible */
self.addEventListener('message', (event) => {
  if (event.data === 'build') event.source && event.source.postMessage({ build: BUILD });
});

/* ================= web push ================= */
self.addEventListener('push', (event) => {
  let d = {};
  try { d = event.data ? event.data.json() : {}; } catch (e) { d = { title: 'صنايعي', body: event.data ? event.data.text() : '' }; }
  const title = d.title || 'صنايعي';
  const body = d.body || '';
  const url = d.url || './';
  event.waitUntil(self.registration.showNotification(title, {
    body, icon: './icon-192.png', badge: './icon-192.png', dir: 'rtl', lang: 'ar',
    tag: d.tag || 'sanay3y', renotify: true, data: { url },
  }));
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  const url = (event.notification.data && event.notification.data.url) || './';
  event.waitUntil((async () => {
    const all = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    for (const c of all) {
      if (c.url.includes('/sanay3y/') && 'focus' in c) { try { await c.focus(); c.postMessage({ open: url }); return; } catch (e) {} }
    }
    await self.clients.openWindow(url);
  })());
});
