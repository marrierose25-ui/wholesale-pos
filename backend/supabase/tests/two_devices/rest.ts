// Lets supabase-js talk to a PostgREST on this machine, with a made-up key.
export const b64url = (b: Uint8Array) =>
  btoa(String.fromCharCode(...b)).replace(/\+/g, "-").replace(/\//g, "_")
    .replace(/=+$/, "");
export const text = (s: string) => new TextEncoder().encode(s);

export async function startRest(
  restUrl: string,
  port: number,
  jwtSecret: string,
) {
  // supabase-js asks for <url>/rest/v1/...; PostgREST serves from the root.
  Deno.serve({ hostname: "127.0.0.1", port: port, onListen() {} }, (req) => {
    const u = new URL(req.url);
    return fetch(
      restUrl + u.pathname.replace(/^\/rest\/v1/, "") + u.search,
      { method: req.method, headers: req.headers, body: req.body },
    );
  });

  const head = b64url(text(JSON.stringify({ alg: "HS256", typ: "JWT" })));
  const claims = b64url(text(JSON.stringify({ role: "service_role" })));
  const mac = await crypto.subtle.importKey(
    "raw",
    text(jwtSecret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signed = await crypto.subtle.sign(
    "HMAC",
    mac,
    text(`${head}.${claims}`),
  );
  const serviceKey = `${head}.${claims}.${b64url(new Uint8Array(signed))}`;
  return { url: `http://127.0.0.1:${port}`, serviceKey };
}
