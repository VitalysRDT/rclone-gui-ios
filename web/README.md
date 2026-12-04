# Hosting of rclone.rougetet.com

Since December 2026 the website (`docs/`) is served by Dokploy, on the server that also hosts altorbe.com, behind Cloudflare's proxy. It used to be the Vercel project `rclone-gui-ios`, which still exists and is the way back.

- `web/Dockerfile` copies `docs/` as-is into nginx. It builds from the root of the repository; `.dockerignore` keeps only `docs/` and `web/` in the context.
- `web/nginx.conf` answers like Vercel did: every file at its own address, no clean URLs, 404 otherwise, the same headers plus `Cache-Control: no-transform` so that Cloudflare never rewrites the pages.
- Dokploy rebuilds on every push to `main` that touches `docs/`, `web/` or `.dockerignore`, and on nothing else: an iOS commit never redeploys the site.
- `/api/` on the same address is the API of the forum and the trial codes (repository `rclone-gui-trial`), routed by Dokploy to its own container. The pages call it at `https://rclone.rougetet.com/api/…`.
- `share.rclone.rougetet.com` is its own repository, `rclone-sealed-share-web`.

## Tests

```sh
node --test web/          # unit: nginx headers, build context, sitemap, API addresses, privacy policy
sh web/check-container.sh # integration: builds the image and checks every file and header (Docker)
ESBUILD_PATH=/tmp/esb node scripts/build-site.mjs --check   # compiled docs/*.js up to date
```
