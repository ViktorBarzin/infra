# OIDC clients contract

Serves `access.household-only`, `access.phone-app-sign-in`, `access.invite-household`.

## Authentik providers

| | Web | iPhone app |
|---|---|---|
| Provider and application slug | `wardrobe` | `wardrobe-mobile` |
| Client id | `wardrobe` | `wardrobe-mobile` |
| Client type | confidential, secret from `secret/generated/wardrobe/oidc#client_secret` | public, no secret, PKCE (S256) |
| Grant types | `authorization_code` | `authorization_code` |
| Redirect URI, strict | `https://wardrobe.viktorbarzin.me/api/auth/callback/oidc` | `https://wardrobe.viktorbarzin.me/api/v1/auth/mobile-callback` |
| Scopes | `openid email profile` | `openid email profile` |
| `issuer_mode` | `global` | `global` |
| Signing key | `authentik Self-signed Certificate` (RS256) | same key |
| `include_claims_in_id_token` | true | true |
| `sub_mode` | default (hashed user id, the same for both providers) | default |
| Access | bindings to `Home Server Admins` and `Home Users`, engine mode `any` | same |

Both id tokens carry `iss = https://authentik.viktorbarzin.me/`.

## Wardrowbe settings

| Variable | Value | Read by |
|---|---|---|
| `OIDC_ISSUER_URL` | `https://authentik.viktorbarzin.me/application/o/wardrobe/` | backend, frontend |
| `OIDC_CLIENT_ID` | `wardrobe` | backend, frontend |
| `OIDC_CLIENT_SECRET` | from Secret | backend, frontend |
| `OIDC_MOBILE_CLIENT_ID` | `wardrobe-mobile` | backend |
| `OIDC_END_SESSION_URL` | `https://authentik.viktorbarzin.me/application/o/wardrobe/end-session/` | frontend |
| `NEXTAUTH_URL`, `APP_URL` | `https://wardrobe.viktorbarzin.me` | frontend, backend |

`FORWARD_AUTH_SECRET` stays unset: sign-in is OIDC only.

## Flows

- **Web**: browser opens `/`, NextAuth sends it to Authentik with client `wardrobe`, Authentik returns to `/api/auth/callback/oidc`, NextAuth exchanges the code with the secret and posts the id token to `POST /api/v1/auth/sync`.
- **iPhone**: the user types `https://wardrobe.viktorbarzin.me`. The app reads `GET /api/v1/auth/config` and gets `{"oidc": {"enabled": true, "issuer_url": "<OIDC_ISSUER_URL without trailing slash>", "client_id": "wardrobe-mobile"}}`. It runs PKCE against Authentik. Authentik redirects to `/api/v1/auth/mobile-callback?code=…&state=…`; the backend answers `302 wardrowbe://auth/callback?code=…&state=…`. The app exchanges the code and posts the id token to `/api/v1/auth/sync`.
- **Backend check**: discovery from `OIDC_ISSUER_URL`, JWKS from its `jwks_uri`, `iss` must equal the discovery `issuer`, `aud` must be `wardrobe` or `wardrobe-mobile`.
- **Outsider**: an account outside both groups is refused by Authentik at the authorize step, so no token and no Wardrowbe account exist for it.
- **Invite**: a household member signs in and gets their own wardrobe. To share a family view, Viktor gives them the Family invite code; the email invite link is not used, since no SMTP is set.
