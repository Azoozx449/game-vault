const C='gv-v17',F=['./','index.html','manifest.webmanifest','icon-192.png','icon-512.png','art.json'];
self.addEventListener('install',e=>{e.waitUntil(caches.open(C).then(c=>c.addAll(F.map(x=>new Request(x,{cache:'reload'})))));self.skipWaiting()});
self.addEventListener('activate',e=>{e.waitUntil(caches.keys().then(k=>Promise.all(k.filter(x=>x!==C).map(x=>caches.delete(x)))));self.clients.claim()});
self.addEventListener('fetch',e=>{const u=new URL(e.request.url);if(e.request.method!=='GET'||u.origin!==location.origin)return;
// the drawings come from the phone at once, and a newer copy is kept for the next time
if(u.pathname.endsWith('/art.json')){const n=fetch(e.request,{cache:'no-cache'}).then(async r=>{if(r.ok)await(await caches.open(C)).put('art.json',r.clone());return r});e.respondWith(caches.open(C).then(c=>c.match('art.json')).then(r=>r||n));e.waitUntil(n.catch(()=>{}));return}
// always ask the server, so a new version shows on the first open
e.respondWith(fetch(e.request,{cache:'no-cache'}).then(r=>{const cp=r.clone();caches.open(C).then(c=>c.put(e.request,cp));return r}).catch(()=>caches.match(e.request).then(r=>r||caches.match('index.html'))))});
