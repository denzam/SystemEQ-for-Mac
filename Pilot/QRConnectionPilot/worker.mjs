import {DurableObject} from "cloudflare:workers";
import relayWorker, {SessionDurableObject as RelaySession} from "./relay-worker.mjs";

const paths = new Set([
  "/stage3a/peer.html",
  "/phone/connection.css",
  "/phone/connection.mjs",
  "/phone/vendor/secure-link.mjs",
  "/phone/vendor/secure-pairing.mjs"
]);

export class SessionDurableObject extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.relay = new RelaySession(ctx, {...env, BIND_DIAGNOSTIC_OFFER: true});
  }

  fetch(request) {
    return this.relay.fetch(request);
  }
}

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    if (url.protocol !== "https:" || url.origin !== env.ALLOWED_ORIGIN) {
      return new Response("Pilot origin is not configured.", {status: 403});
    }
    const headers = {
      "Cache-Control": "no-store",
      "Referrer-Policy": "no-referrer",
      "Permissions-Policy": "microphone=(), camera=(), autoplay=()",
      "X-Content-Type-Options": "nosniff"
    };
    if (paths.has(url.pathname)) {
      if (request.method !== "GET" && request.method !== "HEAD") {
        return new Response(null, {status: 405, headers});
      }
      const response = await env.ASSETS.fetch(request);
      if (response.status !== 200) return new Response(null, {status: 404, headers});
      const result = new Headers(response.headers);
      for (const [name, value] of Object.entries(headers)) result.set(name, value);
      result.set("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; media-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'");
      return new Response(response.body, {status: 200, headers: result});
    }
    if (url.pathname === "/v1/sessions" || url.pathname.startsWith("/v1/sessions/")) {
      const macOrigin = "https://systemeq-qr.invalid";
      const fromMacPage = request.headers.get("Origin") === macOrigin;
      if (fromMacPage && (
        !/^\/v1\/sessions\/[A-Za-z0-9_-]{22}\/messages$/.test(url.pathname) ||
        (request.method !== "OPTIONS" && request.headers.get("X-Pairing-Role") !== "mac")
      )) {
        return new Response(null, {status: 403, headers});
      }
      return relayWorker.fetch(request, {
        ...env,
        ALLOWED_ORIGIN: fromMacPage ? macOrigin : env.ALLOWED_ORIGIN,
        BIND_DIAGNOSTIC_OFFER: true
      }, ctx);
    }
    return new Response(null, {status: 404, headers});
  }
};
