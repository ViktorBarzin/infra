# URL contract

| Request | Signed in | Signed out |
|---|---|---|
| `https://docs.viktorbarzin.me/` | 302 to `/apps/eurooffice/new?name=Untitled%20document.docx&dir=/Documents`, then editor | same 302, then `/login?redirect_url=…` |
| `https://sheets.viktorbarzin.me/` | as above with `Untitled%20spreadsheet.xlsx` | as above |
| `https://{docs,sheets}.viktorbarzin.me/home` | 302 to `/apps/office/{documents,spreadsheets}` | 302, then login |
| `https://{docs,sheets}.viktorbarzin.me/s/<token>` | Turnstile, then share page | Turnstile, then share page |
| any other path on docs. or sheets. | Nextcloud, host kept | Nextcloud, host kept |
| `https://{nextcloud,docs,sheets}.viktorbarzin.me/apps/user_oidc/code` | Authentik redirect target | |

Redirects are 302, never 301: a cached bare-host redirect is harmless, but a permanent one would outlive a change of target.
