import {DurableObject} from "cloudflare:workers";
import relayWorker, {SessionDurableObject as RelaySession} from "./relay-worker.mjs";

export class SessionDurableObject extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.relay = new RelaySession(ctx, env);
  }

  fetch(request) {
    return this.relay.fetch(request);
  }
}

const SECURITY_HEADERS = Object.freeze({
  "Content-Security-Policy": "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; worker-src 'self'; media-src 'none'; img-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  "Referrer-Policy": "no-referrer",
  "Cache-Control": "no-store",
  "X-Content-Type-Options": "nosniff"
});

function isStaticPath(pathname) {
  return pathname === "/stage3a/peer.html" || (pathname.startsWith("/phone/") && !pathname.startsWith("/phone/fixture/"));
}

function notFound() {
  return new Response("not found", {
    status: 404,
    headers: {
      "Content-Type": "text/plain; charset=utf-8",
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff"
    }
  });
}

async function serveStatic(request, env) {
  if (!env.ASSETS || typeof env.ASSETS.fetch !== "function") return notFound();
  const url = new URL(request.url);
  if (url.pathname.startsWith("/phone/fixture/")) return notFound();
  const asset = await env.ASSETS.fetch(request);
  if (asset.status === 404) return notFound();
  const headers = new Headers(asset.headers);
  for (const [key, value] of Object.entries(SECURITY_HEADERS)) headers.set(key, value);
  return new Response(asset.body, {status: asset.status, headers});
}

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    if (isStaticPath(url.pathname)) return serveStatic(request, env);
    return relayWorker.fetch(request, env, ctx);
  }
};
