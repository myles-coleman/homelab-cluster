# website — the public pages Google's OAuth review reads

`www.cowlab.org` serves three static documents: the app homepage
(`index.html`), the privacy policy (`privacy.html`), and the terms of service
(`terms.html`). They exist because Google will not verify an external OAuth app's
brand without a homepage that describes the app and a privacy policy it can fetch.

## Why this host is not behind Authentik

Every other remote host is gated. This one intentionally is not: Google's review
fetches the homepage and the privacy policy unauthenticated, and a forward-auth
redirect fails brand verification. The pages contain no user data and no
application, so there is nothing to protect beyond the text itself, which is
meant to be public.

This is the exception the service catalog calls out. Do not add an `authentik`
`ExtensionRef` to `httproute.yaml`, and do not add this host to
`homelab-cluster/manifests/cluster/authentik` or to a Cloudflare Access
application.

## Why a ConfigMap and not an image

The pages are wording that changes when the policy changes, not code. The
ConfigMap holds all four files and the Deployment mounts each with `subPath`, so
editing a page is a one-file diff with no image build. A ConfigMap change does
not roll the pods by itself: after editing, `kubectl rollout restart
deploy/website -n website` (ArgoCD's sync does not force a restart).

## Publishing it

The route needs a DNS record to be reachable from outside the LAN. That lives in
`homelab-terraform`:

```hcl
resource "cloudflare_dns_record" "tunnel_www" {
  zone_id = cloudflare_zone.cowlab.id
  name    = "www.${var.domain}"
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.homelab.id}.cfargotunnel.com"
  proxied = true
  ttl     = 1
}
```

The tunnel already has a `*.cowlab.org` ingress rule and the Gateway's wildcard
certificate already covers `www.cowlab.org`, so the record is the whole
remote-publishing change. The apex `cowlab.org` is deliberately not served: it is
not matched by the wildcard DNS record, the tunnel's wildcard rule, or the
wildcard certificate. Use `www` everywhere in Google's configuration.

## Verification

```bash
curl -sS -o /dev/null -w '%{http_code}\n' https://www.cowlab.org/
curl -sS -o /dev/null -w '%{http_code}\n' https://www.cowlab.org/privacy
curl -sS -o /dev/null -w '%{http_code}\n' https://www.cowlab.org/terms
# With no cookie, as Googlebot: all three must be 200.
```

The OAuth console configuration that points at these URLs is documented in the
artifacts vault, `homelab-cluster/docs/oauth-verification/`.

## Editing the policy

The source drafts and the console runbook live in the vault:

- `~/ai-artifacts-vault/homelab-cluster/docs/oauth-verification/01-privacy-policy.md`
- `~/ai-artifacts-vault/homelab-cluster/docs/oauth-verification/02-terms-of-service.md`
- `~/ai-artifacts-vault/homelab-cluster/docs/oauth-verification/03-homepage.md`

Edit the Markdown draft first, then mirror the change here and bump the "Last
updated" date in both pages. If the change is about how Google user data is used,
also update the OAuth consent screen before the new use begins.
