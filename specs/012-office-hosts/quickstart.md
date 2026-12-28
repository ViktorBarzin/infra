# Quickstart: validate Office hosts

Prerequisites: `vault login -method=oidc`; the stack applied.

1. `curl -sI https://docs.viktorbarzin.me/` shows `302` and `location: /apps/eurooffice/new?name=Untitled%20document.docx&dir=/Documents` (`new.docs-creates-document`); same for sheets (`new.sheets-creates-spreadsheet`) and `/home` (`list.home`).
2. Signed in as admin (Playwright, Basic auth recipe), open docs. twice: two files, "Untitled document.docx" and "Untitled document (2).docx", in /Documents, both open in the editor and the address stays on docs. (`new.unique-name`, `host.serves-nextcloud`). Delete them afterwards.
3. Signed out, open docs.: the login page shows the password form and "Log in with Authentik" (`new.signin-first`, `signin.authentik-button`).
4. `homelab browser as wizard`: Log in with Authentik on docs.: lands as admin (`signin.linked-accounts`). Preview the token claims for a user outside the group: refused (`signin.group-gate`, `signin.no-auto-create`).
5. Make an edit link on docs.: it starts with https://docs.viktorbarzin.me/s/ (`share.link-carries-host`); open it signed out, pass Turnstile, type text, owner sees it (`share.edit-without-account`, `share.bot-check`); repeat on the iPhone with `homelab ios shot`.
6. `php occ user:list` still lists 3 users; WebDAV PROPFIND with the existing app password on nextcloud. answers 207 (`signin.password-stays`, `host.main-unchanged`).
7. Restart the pod; the hook output in the logs shows no changes made (`config.repeatable`).
8. On docs., click Nextcloud's logo and a menu link, then confirm in Files that no new document appeared (`new.no-stray-links`).
