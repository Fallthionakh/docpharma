// DOCPHARMA : reçoit les notifications quand l'application est fermée. Rien n'est gardé en cache.
self.addEventListener('install',()=>self.skipWaiting());
self.addEventListener('activate',e=>e.waitUntil(self.clients.claim()));
const APPLE=/iPhone|iPad|Macintosh.*Version\//.test(self.navigator.userAgent);
const pages=()=>self.clients.matchAll({type:'window',includeUncontrolled:true}).then(l=>l.filter(c=>c.url.startsWith(self.registration.scope)&&!c.url.includes('/demo.html')));
self.addEventListener('push',e=>{
 let d={};try{d=e.data.json()}catch(x){}
 e.waitUntil(pages().then(l=>{
  l.forEach(c=>c.postMessage({dp:'poll'}));
  // Application ouverte à l'écran : elle se met à jour, inutile de sonner. Safari exige toujours une notification.
  if(!APPLE&&d.tag!=='essai'&&l.some(c=>c.focused))return;
  return self.registration.showNotification(d.title||'DOCPHARMA',{body:d.body||'Ouvrez DOCPHARMA.',tag:d.tag||'dp',renotify:true,icon:'icons/icon-192.png',badge:'icons/badge-96.png',lang:'fr',data:{view:d.view||''}});
 }));
});
self.addEventListener('notificationclick',e=>{
 e.notification.close();const v=(e.notification.data||{}).view||'';
 e.waitUntil(pages().then(l=>{const c=l[0];if(!c)return self.clients.openWindow('./'+(v?'#'+v:''));if(v)c.postMessage({dp:'go',view:v});return c.focus()}));
});
