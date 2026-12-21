// Shows alerts on a device that joined a shared cook. The Mac app serves the same worker from push.swift.
self.addEventListener('push', e => { const {title, body, tag} = e.data.json(); e.waitUntil(self.registration.showNotification(title, {body, tag, renotify: true})); });
self.addEventListener('notificationclick', e => { e.notification.close(); e.waitUntil(clients.openWindow('/')); });
