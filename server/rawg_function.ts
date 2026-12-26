// GameVault server: RAWG proxy + shared catalog + cover thumbnails
import { createClient } from "npm:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const KEY = (Deno.env.get("RAWG_KEY") || "").replace(/\s+/g, "");
let admin = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
try { const s = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") || "{}"); admin = s.default || Object.values(s)[0] || admin; } catch { /* legacy key */ }
const sb = createClient(Deno.env.get("SUPABASE_URL")!, admin as string);
const json = (b: unknown, s = 200) =>
  new Response(JSON.stringify(b), { status: s, headers: { ...cors, "Content-Type": "application/json" } });

// deno-lint-ignore no-explicit-any
const ns = (a: any[] = []) => a.map((x) => ({ n: x.name, s: x.slug }));
// deno-lint-ignore no-explicit-any
const toRow = (x: any) => {
  const r: Record<string, unknown> = {
    id: x.id,
    name: x.name,
    slug: x.slug,
    year: x.released ? +x.released.slice(0, 4) : null,
    // deno-lint-ignore no-explicit-any
    plats: (x.platforms || []).map((p: any) => p.platform?.name).filter(Boolean),
    // deno-lint-ignore no-explicit-any
    genres: (x.genres || []).map((g: any) => g.name),
    img: x.background_image || null,
    rating: typeof x.rating === "number" ? x.rating : null,
    ratings_count: x.ratings_count ?? null,
    metacritic: x.metacritic ?? null,
    added: x.added ?? null,
    scored: true,
  };
  // deno-lint-ignore no-explicit-any
  const meta: any = { genres: ns(x.genres), tags: ns((x.tags || []).filter((t: any) => !t.language || t.language === "eng")) };
  if (x.developers) meta.developers = ns(x.developers);
  if (x.publishers) meta.publishers = ns(x.publishers);
  if (x.released !== undefined) { meta.rel = x.released || null; meta.tba = !!x.tba; }
  if (x.playtime) meta.pt = x.playtime;
  if (x.esrb_rating?.slug) meta.esrb = x.esrb_rating.slug;
  r.meta = meta;
  return r;
};

// how many requests we made, for the founder's usage page: added up here and written once when the work ends
let nRawg = 0, nEdge = 0;
async function flush() {
  if (!nRawg && !nEdge) return;
  const r = nRawg, e = nEdge; nRawg = nEdge = 0;
  const { error } = await sb.rpc("bump_usage", { r, e }); if (error) console.log("usage", error.message);
}
// deno-lint-ignore no-explicit-any
const later = (p: Promise<unknown>) => { const rt = (globalThis as any).EdgeRuntime; if (rt?.waitUntil) rt.waitUntil(p); else p.catch(() => {}); };

async function rawg(path: string, params: Record<string, string | number> = {}) {
  if (!KEY) throw new Error("RAWG_KEY missing");
  const u = new URL("https://api.rawg.io/api/" + path);
  u.searchParams.set("key", KEY);
  for (const k in params) u.searchParams.set(k, String(params[k]));
  nRawg++;
  const r = await fetch(u);
  if (!r.ok) { console.log("RAWG error", r.status, (await r.text()).slice(0, 200)); throw new Error("RAWG " + r.status); }
  return r.json();
}

// optional per-user filters sent by the app: parent platform ids and "no DLC"
// deno-lint-ignore no-explicit-any
const filters = (b: any) => {
  const f: Record<string, string> = {};
  const pp = String(b.pp || "").replace(/[^0-9,]/g, "");
  if (pp) f.parent_platforms = pp;
  if (b.noDlc) f.exclude_additions = "true";
  return f;
};

// save rows, keep our own fields (Arabic name, thumbnail, description), return stored rows
// deno-lint-ignore no-explicit-any
async function store(rows: any[]) {
  if (!rows.length) return [];
  const ids = rows.map((r) => r.id);
  const { data: old } = await sb.from("games").select("id,meta").in("id", ids);
  // deno-lint-ignore no-explicit-any
  const oldMeta = new Map((old || []).map((g: any) => [g.id, g.meta || {}]));
  for (const r of rows) r.meta = { ...oldMeta.get(r.id), ...r.meta };
  const up = await sb.from("games").upsert(rows, { onConflict: "id" });
  if (up.error) console.log("store error", up.error.message);
  const { data } = await sb.from("games").select("*").in("id", ids);
  // deno-lint-ignore no-explicit-any
  const byId = new Map((data || []).map((g: any) => [g.id, g]));
  return rows.map((r) => byId.get(r.id) || r);
}

/* ---- lists of the browse page: rebuilt here, in the background, whenever someone opens the app and they are old ---- */
const DAY = 864e5, day = (n = 0) => new Date(Date.now() + n * DAY).toISOString().slice(0, 10);
const GENRES = ["action", "indie", "adventure", "role-playing-games-rpg", "strategy", "shooter", "casual", "simulation", "puzzle", "arcade", "platformer", "massively-multiplayer", "racing", "sports", "fighting", "family", "board-games", "educational", "card"];
// deno-lint-ignore no-explicit-any
type Any = any;
async function pages(p: Record<string, string | number>, n: number): Promise<Any[]> {
  const out: Any[] = [], seen = new Set();
  for (let i = 1; i <= n; i += 5) {
    const got = await Promise.all(Array.from({ length: Math.min(5, n - i + 1) }, (_, k) => rawg("games", { page_size: 40, ...p, page: i + k }).catch((e) => { if (i + k === 1) throw e; return null; })));
    for (const d of got) for (const x of d?.results || []) if (!seen.has(x.id)) { seen.add(x.id); out.push(x); }
    if (got.some((d) => !d?.next)) break;
  }
  return out;
}
// [[score, rank]]: a game's place = how many have a higher critics score + 1
const places = (l: Any[]) => { const t: number[][] = []; l.forEach((x, i) => { if (!t.length || t[t.length - 1][0] !== x.metacritic) t.push([x.metacritic, i + 1]); }); return t; };
const byMeta = (l: Any[]) => l.filter((x) => x.metacritic).sort((a, b) => b.metacritic - a.metacritic || (b.added || 0) - (a.added || 0));
const plain = (s: string) => s.toLowerCase().normalize("NFKD").replace(/[^a-z0-9]+/g, " ").trim();
async function findGame(name: string, year: number) {
  const l: Any[] = (await rawg("games", { search: name, page_size: 10 })).results || [];
  const near = (x: Any) => !x.released || Math.abs(+x.released.slice(0, 4) - year) <= 1;
  return l.filter((x) => plain(x.name) === plain(name) && near(x)).sort((a, b) => (b.added || 0) - (a.added || 0))[0] || l.filter(near).filter((x) => plain(x.name).startsWith(plain(name))).sort((a, b) => (b.added || 0) - (a.added || 0))[0] || null;
}
// winner of The Game Awards, read from the ceremony's Wikipedia page (its first table is Game of the Year, the winner is in bold)
async function winner(year: number) {
  const r = await fetch(`https://en.wikipedia.org/w/index.php?action=raw&title=The_Game_Awards_${year}`, { headers: { "User-Agent": "GameVault/4.0 (https://azoozx449.github.io/game-vault/)" } });
  if (!r.ok) return null;
  const t = (await r.text()).replace(/<ref[^>]*\/>/g, "").replace(/<ref[\s\S]*?<\/ref>/g, ""), i = t.search(/^!.*Game of the Year\]\]/m);
  const m = i < 0 ? null : t.slice(i, i + 3000).match(/'''''\[\[([^\]|]+)(?:\|([^\]]+))?\]\]/);
  return m ? (m[2] || m[1]).replace(/&nbsp;/g, " ").replace(/\s*\([^)]*(game|\d{4})[^)]*\)$/i, "").trim() : null;
}
const WINNERS = ["Dragon Age: Inquisition", "The Witcher 3: Wild Hunt", "Overwatch", "The Legend of Zelda: Breath of the Wild", "God of War (2018)", "Sekiro: Shadows Die Twice", "The Last of Us Part II", "It Takes Two", "Elden Ring", "Baldur's Gate III", "Astro Bot", "Clair Obscur: Expedition 33"]; // 2014 to 2025
const JOBS: [string, number, (old: Any) => Promise<{ ids: number[]; total?: number; data?: Any }>][] = [
  ["h:up", DAY, async () => {
    const l = (await pages({ dates: `${day(1)},${day(1000)}`, ordering: "-added", exclude_additions: "true" }, 4)).filter((x) => x.released > day());
    return { ids: (await store(l.map(toRow))).map((r) => r.id) };
  }],
  ["h:top", 7 * DAY, async (old) => {
    const l = byMeta(await pages({ metacritic: "1,100", ordering: "-metacritic", exclude_additions: "true" }, 15)); await store(l.slice(0, 200).map(toRow));
    return { ids: l.slice(0, 200).map((x) => x.id), data: { th: places(l), prev: old?.ids || [] } };
  }],
  ["h:gen", 7 * DAY, async (old) => {
    const th: Any = {}, top: Any = {}, save = new Map();
    for (const g of GENRES) {
      const l = byMeta(await pages({ genres: g, metacritic: "1,100", ordering: "-metacritic", exclude_additions: "true" }, 5).catch(() => []));
      if (!l.length) { if (old?.data?.th?.[g]) { th[g] = old.data.th[g]; top[g] = old.data.top[g]; } continue; }
      th[g] = places(l); top[g] = l.slice(0, 40).map((x) => x.id); l.slice(0, 40).forEach((x) => save.set(x.id, x));
    }
    const rows = [...save.values()].map(toRow); for (let i = 0; i < rows.length; i += 200) await store(rows.slice(i, i + 200));
    return { ids: [], data: { th, top, prev: old?.data?.top || {} } };
  }],
  ["h:year", 3 * DAY, async (old) => { // the critics' numbers for new games are mostly missing in RAWG, so this one goes by its players
    let y = new Date().getUTCFullYear(), l: Any[] = [];
    for (; y > 2020; y--) { l = (await pages({ dates: `${y}-01-01,${y}-12-31`, ordering: "-added", exclude_additions: "true" }, 5)).filter((x) => (x.ratings_count || 0) >= 15 && x.rating).sort((a, b) => b.rating - a.rating).slice(0, 40); if (l.length >= 10) break; }
    await store(l.map(toRow)); return { ids: l.map((x) => x.id), data: { y, prev: old?.data?.y === y ? old.ids : [] } };
  }],
  ["h:ply", 7 * DAY, async (old) => {
    const l = (await pages({ ordering: "-added", exclude_additions: "true" }, 8)).filter((x) => (x.ratings_count || 0) >= 300).sort((a, b) => b.rating - a.rating).slice(0, 60);
    await store(l.map(toRow)); return { ids: l.map((x) => x.id), data: { prev: old?.ids || [] } };
  }],
  ["h:goty", 2 * DAY, async (old) => {
    const won: Any = { ...(old?.data?.won || {}) }, now = new Date(), last = now.getUTCMonth() === 11 && now.getUTCDate() > 4 ? now.getUTCFullYear() : now.getUTCFullYear() - 1;
    for (let y = 2014; y <= last; y++) {
      if (won[y]) continue;
      try { const n = WINNERS[y - 2014] || await winner(y), g = n && await findGame(n.replace(/ \(2018\)$/, ""), y); if (g) { await store([toRow(g)]); won[y] = g.id; } } catch (e) { console.log("goty", y, String(e)); }
    }
    return { ids: Object.keys(won).sort().map((y) => won[y]), data: { won } };
  }],
];
async function refreshLists() {
  const { data } = await sb.from("game_lists").select("*").like("key", "h:%"), have = new Map((data || []).map((x: Any) => [x.key, x])), log: Any = {};
  for (const [key, age, build] of JOBS) {
    const old: Any = have.get(key); if (old && Date.now() - Date.parse(old.at) < age) continue;
    // take the job, so two people opening the app together do not do it twice; when it fails it is tried again an hour later
    const again = new Date(Date.now() - age + 36e5).toISOString();
    if (old) { const { data: got } = await sb.from("game_lists").update({ at: again }).eq("key", key).eq("at", old.at).select("key"); if (!got?.length) continue; }
    else { const { error } = await sb.from("game_lists").insert({ key, at: again }); if (error) continue; }
    try {
      const v = await build(old); if (!v.ids.length && !Object.keys(v.data?.th || {}).length) throw new Error("empty");
      const { error } = await sb.from("game_lists").upsert({ key, ids: v.ids, total: v.total ?? v.ids.length, data: v.data || {}, at: new Date().toISOString() }); log[key] = error?.message || v.ids.length;
    } catch (e) { log[key] = String((e as Error).message || e); console.log("list", key, log[key]); }
  }
  return log;
}

// can this be answered from what we keep, without RAWG?
async function stored(b: Any): Promise<boolean> {
  if (b.action === "details" && b.id) { const { data: g } = await sb.from("games").select("descr,meta,scored").eq("id", +b.id).maybeSingle(); return !!(g?.descr && g?.meta?.developers && g?.scored); }
  if (b.action === "related") {
    const dev = String(b.dev || "").replace(/[^a-z0-9-]/g, "").slice(0, 100), { data: c } = await sb.from("game_lists").select("at").eq("key", dev ? "d:" + dev : "s:" + +b.id).maybeSingle();
    return !!c && Date.now() - Date.parse(c.at) <= 60 * DAY;
  }
  return false;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  nEdge++;
  const token = (req.headers.get("Authorization") || "").replace("Bearer ", "");
  try {
    const b = await req.json();
    // the app asks this when a list of the browse page is missing or old; only old lists are rebuilt, so anyone may ask. the work goes on after the answer
    if (b.action === "home") {
      // deno-lint-ignore no-explicit-any
      const work = refreshLists().finally(flush), rt = (globalThis as any).EdgeRuntime;
      if (rt?.waitUntil && !b.wait) { rt.waitUntil(work); return json({ ok: true }); }
      return json({ ok: true, log: await work });
    }
    const { data: { user } } = await sb.auth.getUser(token);
    // visitors without an account: the search and a game's page only, with a small daily share of the RAWG allowance.
    // an address is kept as a scrambled code that changes every day, never as it is
    if (!user) {
      if (!["search", "list", "details", "related"].includes(b.action)) return json({ error: "auth" }, 401);
      const free = await stored(b); // already in our catalog: nothing is asked from RAWG, nothing is counted
      if (!free) {
        const ip = (req.headers.get("x-forwarded-for") || "").split(",")[0].trim() || "none";
        const h = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(ip + day() + admin));
        const who = [...new Uint8Array(h)].slice(0, 16).map((x) => x.toString(16).padStart(2, "0")).join("");
        const { data: ok, error } = await sb.rpc("guest_hit", { who, one: 30, everyone: 200 });
        if (error || !ok) return json({ error: "guest-limit" }, 429);
      }
    }

    if (b.action === "diag") return json({ keyLen: KEY.length, hex: /^[0-9a-f]+$/.test(KEY) });

    if (b.action === "search") {
      const q = String(b.q || "").slice(0, 100);
      if (!q) return json({ results: [] });
      const res = (await rawg("games", { search: q, page_size: Math.min(+b.size || 12, 20), ...filters(b) })).results || [];
      return json({ results: await store(res.map(toRow)) });
    }

    // one page of 50 for the search page: name and / or tags, genres, developer, publisher (RAWG gives 40 at most per request)
    if (b.action === "list") {
      const slugs = (v: unknown) => (Array.isArray(v) ? v : []).map((x) => String(x).replace(/[^a-z0-9-]/g, "")).filter(Boolean).slice(0, 10).join(",");
      const p: Record<string, string | number> = { page_size: 25, ...filters(b) };
      const q = String(b.q || "").trim().slice(0, 100);
      if (q) p.search = q;
      for (const k of ["tags", "genres", "developers", "publishers"]) { const v = slugs(b[k]); if (v) p[k] = v; }
      if (["-added", "-rating", "-released", "-metacritic", "name"].includes(b.ordering)) p.ordering = b.ordering;
      else if (!q) p.ordering = "-added";
      const n = Math.max(1, Math.min(+b.page || 1, 200));
      const [one, two] = await Promise.all([rawg("games", { ...p, page: 2 * n - 1 }), rawg("games", { ...p, page: 2 * n }).catch(() => null)]);
      // deno-lint-ignore no-explicit-any
      const seen = new Set(), rows = [...(one.results || []), ...(two?.results || [])].filter((x: any) => !seen.has(x.id) && seen.add(x.id));
      return json({ results: await store(rows.map(toRow)), next: !!(two ? two.next : false), count: one.count || 0 });
    }

    // same series / same developer, for the bottom of a game page: asked from RAWG once, then kept (refreshed after 60 days)
    if (b.action === "related") {
      const id = +b.id, dev = String(b.dev || "").replace(/[^a-z0-9-]/g, "").slice(0, 100);
      const key = dev ? "d:" + dev : "s:" + id;
      if (!dev && !id) return json({ error: "id" }, 400);
      const { data: c } = await sb.from("game_lists").select("*").eq("key", key).maybeSingle();
      let ids: number[] = c?.ids || [], total = c?.total || 0;
      if (!c || Date.now() - Date.parse(c.at) > 60 * 864e5) {
        try {
          const d = dev ? await rawg("games", { developers: dev, ordering: "-added", page_size: 30, exclude_additions: "true" }) : await rawg(`games/${id}/game-series`, { page_size: 40 });
          const rows = await store((d.results || []).map(toRow));
          ids = rows.map((r) => r.id); total = d.count || ids.length;
          await sb.from("game_lists").upsert({ key, ids, total, at: new Date().toISOString() });
          return json({ results: rows, total });
        } catch (e) { if (!c) throw e; } // keep the old list when RAWG does not answer
      }
      if (!ids.length) return json({ results: [], total: 0 });
      const { data } = await sb.from("games").select("*").in("id", ids);
      // deno-lint-ignore no-explicit-any
      const m = new Map((data || []).map((g: any) => [g.id, g]));
      return json({ results: ids.map((i) => m.get(i)).filter(Boolean), total });
    }

    // same list as clicking a tag / genre / developer / publisher on rawg.io
    if (b.action === "browse") {
      const kinds = ["tags", "genres", "developers", "publishers", "platforms"];
      if (!kinds.includes(b.kind)) return json({ error: "kind" }, 400);
      const d = await rawg("games", { [b.kind]: String(b.slug), page: +b.page || 1, page_size: 20, ordering: b.ordering || "-added", ...filters(b) });
      return json({ results: await store((d.results || []).map(toRow)), next: !!d.next, count: d.count || 0 });
    }

    // full details by id or by rawg.io slug (fetched once, then served from the catalog)
    // opening a game puts it in the shared catalog view
    if (b.action === "details") {
      if (b.id) {
        const { data: g } = await sb.from("games").select("*").eq("id", +b.id).maybeSingle();
        if (g?.descr && g?.meta?.developers && g?.scored) {
          if (!g.opened) await sb.from("games").update({ opened: true }).eq("id", g.id);
          return json({ ...g, opened: true });
        }
      }
      const d = await rawg("games/" + (b.id ? +b.id : encodeURIComponent(String(b.slug))));
      const row = { ...toRow(d), descr: (d.description_raw || "").slice(0, 700), opened: true };
      return json((await store([row]))[0]);
    }

    if (b.action === "thumb") {
      const id = +b.id;
      const { data: g } = await sb.from("games").select("id,img,thumb").eq("id", id).maybeSingle();
      if (!g) return json({ error: "not found" }, 404);
      if (g.thumb || !g.img) return json({ thumb: g.thumb || null });
      const src = g.img.replace("/media/games/", "/media/crop/600/400/games/").replace("/media/screenshots/", "/media/crop/600/400/screenshots/");
      const r = await fetch(src);
      if (!r.ok) return json({ thumb: null });
      const bytes = new Uint8Array(await r.arrayBuffer());
      const path = `${id}.jpg`;
      const up = await sb.storage.from("covers").upload(path, bytes, { contentType: r.headers.get("content-type") || "image/jpeg", upsert: true });
      if (up.error) return json({ thumb: null, error: up.error.message });
      const url = sb.storage.from("covers").getPublicUrl(path).data.publicUrl;
      await sb.from("games").update({ thumb: url }).eq("id", id);
      return json({ thumb: url });
    }

    return json({ error: "unknown action" }, 400);
  } catch (e) {
    return json({ error: String((e as Error).message || e) }, 500);
  } finally { later(flush()); }
});
