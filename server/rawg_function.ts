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
  r.meta = meta;
  return r;
};

async function rawg(path: string, params: Record<string, string | number> = {}) {
  if (!KEY) throw new Error("RAWG_KEY missing");
  const u = new URL("https://api.rawg.io/api/" + path);
  u.searchParams.set("key", KEY);
  for (const k in params) u.searchParams.set(k, String(params[k]));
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

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const token = (req.headers.get("Authorization") || "").replace("Bearer ", "");
  const { data: { user } } = await sb.auth.getUser(token);
  if (!user) return json({ error: "auth" }, 401);

  try {
    const b = await req.json();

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
  }
});
