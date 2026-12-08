const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type",
  "Access-Control-Allow-Methods": "GET, OPTIONS",
};

type GifVariants = Partial<Record<"hd" | "md" | "sm" | "xs", { gif?: { url?: string } }>>;
type KlipyResponse = {
  result?: boolean;
  data?: {
    data?: Array<{ file?: GifVariants }>;
    has_next?: boolean;
  };
};

function json(body: unknown, status = 200) {
  return Response.json(body, {
    status,
    headers: { ...corsHeaders, "Cache-Control": "no-store" },
  });
}

function gifUrl(value: unknown) {
  return typeof value === "string"
    && /^https:\/\/static[12]?\.klipy\.com\/[a-z0-9_./-]+\.gif$/i.test(value)
    ? value
    : "";
}

function positiveInt(value: string | null, fallback: number, limit: number) {
  const input = Number(value);
  return Number.isSafeInteger(input) && input > 0 ? Math.min(input, limit) : fallback;
}

Deno.serve(async (request) => {
  if (request.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: corsHeaders });
  }
  if (request.method !== "GET") return json({ error: "method_not_allowed" }, 405);

  const authorization = request.headers.get("Authorization") || "";
  if (!/^Bearer \S+$/i.test(authorization)) return json({ error: "sign_in_required" }, 401);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const publishableKeys = Deno.env.get("SUPABASE_PUBLISHABLE_KEYS");
  const authKey = (publishableKeys ? JSON.parse(publishableKeys).default : undefined)
    || Deno.env.get("SUPABASE_ANON_KEY");
  if (!supabaseUrl || !authKey) return json({ error: "auth_unavailable" }, 503);

  let user: { id?: string; is_anonymous?: boolean };
  try {
    const auth = await fetch(`${supabaseUrl}/auth/v1/user`, {
      headers: { authorization, apikey: authKey },
      signal: AbortSignal.timeout(2200),
    });
    if (auth.status === 401 || auth.status === 403) {
      return json({ error: "sign_in_required" }, 401);
    }
    if (!auth.ok) return json({ error: "auth_unavailable" }, 503);
    user = await auth.json();
  } catch {
    return json({ error: "auth_unavailable" }, 503);
  }
  if (!user?.id || user.is_anonymous) return json({ error: "sign_in_required" }, 401);

  const key = Deno.env.get("KLIPY_API_KEY")?.trim();
  if (!key) return json({ error: "klipy_key_missing" }, 503);

  const params = new URL(request.url).searchParams;
  const query = (params.get("q") || "").trim().slice(0, 100);
  const pageSize = positiveInt(params.get("per_page"), 24, 50);
  const locale = (params.get("locale") || "").toLowerCase();
  const customerDigest = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode(`${supabaseUrl}:klipy:${user.id}`),
  );
  const customerId = Array.from(new Uint8Array(customerDigest), (byte) =>
    byte.toString(16).padStart(2, "0")
  ).join("");
  const upstream = new URL(`https://api.klipy.com/api/v1/${encodeURIComponent(key)}/gifs/${query ? "search" : "trending"}`);
  upstream.search = new URLSearchParams({
    page: String(positiveInt(params.get("page"), 1, 1000)),
    per_page: String(pageSize),
    customer_id: customerId,
    locale: /^[a-z]{2}$/.test(locale) ? locale : "us",
    format_filter: "gif",
    content_filter: "high",
  }).toString();
  if (query) upstream.searchParams.set("q", query);

  try {
    const response = await fetch(upstream, {
      redirect: "error",
      signal: AbortSignal.timeout(4600),
    });
    if (response.status === 401 || response.status === 403) {
      return json({ error: "klipy_key_rejected" }, 502);
    }
    if (response.status === 429) return json({ error: "klipy_rate_limited" }, 429);
    if (!response.ok) return json({ error: "klipy_unavailable" }, 502);
    const result: KlipyResponse = await response.json();
    const rows = result?.data?.data;
    if (result?.result === false || !Array.isArray(rows)) {
      return json({ error: "klipy_invalid_response" }, 502);
    }
    const items = rows.flatMap((row) => {
      const file = row?.file;
      const medium = gifUrl(file?.md?.gif?.url);
      const small = gifUrl(file?.sm?.gif?.url) || gifUrl(file?.xs?.gif?.url);
      const url = gifUrl(file?.hd?.gif?.url) || medium || small;
      return url ? [{ url, preview: small || medium || url }] : [];
    });
    return json({ items, has_next: result.data?.has_next ?? rows.length >= pageSize });
  } catch {
    return json({ error: "klipy_unavailable" }, 502);
  }
});
