// DOCPHARMA : reçoit les notifications quand l'application est fermée. Rien n'est gardé en cache.
// Chiffre sur l'icône : iPhone et ordinateur l'affichent avec setAppBadge ; Android compte les notifications encore
// affichées, d'où une notification par message non lu. index.html (pnSync) les retire une fois les messages lus.
self.addEventListener('install',()=>self.skipWaiting());
self.addEventListener('activate',e=>e.waitUntil(self.clients.claim()));
const APPLE=/iPhone|iPad|Macintosh.*Version\//.test(self.navigator.userAgent),MAX=20;
const pages=()=>self.clients.matchAll({type:'window',includeUncontrolled:true}).then(l=>l.filter(c=>c.url.startsWith(self.registration.scope)&&!c.url.includes('/demo.html')));
const uid=()=>Date.now()+'-'+Math.random().toString(36).slice(2,7);
const note=(title,body,kind,view,quiet)=>self.registration.showNotification(title,{body,tag:kind+'|'+uid(),silent:!!quiet,icon:'icons/icon-192.png',badge:'icons/badge-96.png',lang:'fr',data:{kind,view}});
async function push(d){
 const l=await pages(),n=Number.isInteger(d.unread)?d.unread:null,kind=d.tag||'dp';
 l.forEach(c=>c.postMessage({dp:'poll'}));
 if(n!==null&&'setAppBadge' in self.navigator)await (n?self.navigator.setAppBadge(n):self.navigator.clearAppBadge()).catch(()=>{});
 // Application ouverte à l'écran : elle se met à jour, inutile de sonner. Safari exige toujours une notification.
 if(!APPLE&&kind!=='essai'&&l.some(c=>c.focused))return;
 const old=(await self.registration.getNotifications()).filter(x=>(x.data||{}).kind!=='essai');
 if(kind==='message'){
  const msg=old.filter(x=>(x.data||{}).kind==='message').sort((a,b)=>a.timestamp-b.timestamp);
  if(APPLE||n===null)msg.forEach(x=>x.close());
  else{
   // Messages lus ailleurs : retirer les plus anciennes. Plusieurs messages arrivés d'un coup : compléter sans sonner.
   msg.slice(0,Math.max(0,msg.length-Math.max(0,Math.min(n,MAX)-1))).forEach(x=>x.close());
   for(let i=Math.min(old.length,MAX)+1;i<Math.min(n,MAX);i++)await note(d.title,d.body,'message','messages',true);
  }
 }
 await note(d.title||'DOCPHARMA',d.body||'Ouvrez DOCPHARMA.',kind,d.view||'');
}
self.addEventListener('push',e=>{let d={};try{d=e.data.json()}catch(x){}e.waitUntil(push(d))});
self.addEventListener('notificationclick',e=>{
 e.notification.close();const v=(e.notification.data||{}).view||'';
 e.waitUntil(pages().then(l=>{const c=l[0];if(!c)return self.clients.openWindow('./'+(v?'#'+v:''));if(v)c.postMessage({dp:'go',view:v});return c.focus()}));
});
