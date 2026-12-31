# Feature Specification: Office hosts

**Feature Branch**: `wizard/office-hosts`

**Created**: 2026-12-28

**Status**: Implemented

**Amended**: 2026-12-28, a repeat visit reopens an untouched blank file instead of making another (Viktor: "if a document is not saved, next opens point to the same document so that we don't create empty documents over and over"), and older untouched blanks go to the trash bin.

**Amended**: 2026-12-29, the bare address opens the list of files, as docs.google.com does, and the new-file address moves to /new, as Google's docs.new (Viktor: "let's make it follow google's behavior - docs opens the list of documents, not a new doc"). /home stays a second name for the list.

**Amended**: 2026-12-29, the bare address opens the person's Documents folder in Nextcloud Files instead of the Office list, so each file has the usual menu: rename, move, copy, delete, share, download (Viktor: "can i also have a menu per file so i can do the same things i normally would with files - rename, move, delete etc"; the Office list has no per-file menu).

**Input**: User description: "docs.viktorbarzin.me and sheets.viktorbarzin.me that work like the Google versions, on the household Nextcloud and its office editor."

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Start a new document or spreadsheet from one address (Priority: P1)

A household member types docs.viktorbarzin.me/new (or sheets.viktorbarzin.me/new) and lands in a new blank document (or spreadsheet), ready to type, as with Google's docs.new.

**Why this priority**: Starting a file in one step is half of what the two addresses are for.

**Independent Test**: Open each /new address while signed in; a blank file opens in the editor and appears in the person's Documents folder. Open it again without typing: the same file opens.

**Acceptance Scenarios**:

1. **Given** a signed-in household member, **When** they open docs.viktorbarzin.me/new, **Then** a new blank file "Untitled document.docx" is created in their Documents folder and opens in the editor, and the address bar stays on docs.viktorbarzin.me.
2. **Given** a signed-in household member, **When** they open sheets.viktorbarzin.me/new, **Then** a new blank "Untitled spreadsheet.xlsx" is created in their Documents folder and opens in the editor.
3. **Given** "Untitled document.docx" exists and holds text, **When** they open docs.viktorbarzin.me/new again, **Then** the new file is "Untitled document (2).docx" and the existing file is unchanged.
6. **Given** "Untitled document.docx" is still blank and no editor has it open, **When** they open docs.viktorbarzin.me/new again, **Then** that same file opens and no new file is made.
7. **Given** two or more blank "Untitled document" files, **When** they open docs.viktorbarzin.me/new, **Then** the newest opens and the older blank ones move to the trash bin.
4. **Given** a signed-out visitor, **When** they open docs.viktorbarzin.me/new, **Then** they see the sign-in page, and after signing in the new document opens.
5. **Given** a person types text into the new document, **When** they close the tab and reopen the file, **Then** the text is there.

---

### User Story 2 - Find and manage existing documents and spreadsheets (Priority: P1)

A household member opens docs.viktorbarzin.me (or sheets.viktorbarzin.me) and sees the files in their Documents folder, where new documents and spreadsheets go. They open one to edit, or use its menu to rename, move, copy, delete, share or download it.

**Why this priority**: It is what the bare address shows, as on docs.google.com; without a way back to old files the new-file address alone is not usable.

**Independent Test**: Open each bare address signed in; the Documents folder shows, a click opens a file in the editor, and each file's menu offers rename, move or copy, delete, share and download.

**Acceptance Scenarios**:

1. **Given** a signed-in household member, **When** they open docs.viktorbarzin.me or sheets.viktorbarzin.me, **Then** they see their Documents folder in Files, with a "New" button that makes a document or spreadsheet.
2. **Given** a file in the folder, **When** they open its menu, **Then** they can rename, move or copy, delete, share and download it.
5. **Given** an old bookmark, **When** they open docs.viktorbarzin.me/home, **Then** they see the same folder.
3. **Given** the folder, **When** they click a file, **Then** it opens in the editor and the address bar stays on the same office host.
6. **Given** a desktop Files tab with a prepared editor, **When** the user clicks a file, **Then** the current permissions, file type and editor settings decide whether it can reuse that editor. An early click or a different file type still opens normally.
4. **Given** any page of the household Nextcloud on an office host, **When** they click its logo or menu entries, **Then** no new file is created.

---

### User Story 3 - Share an edit link with someone outside the household (Priority: P2)

A household member shares a document with an edit link; the person who gets the link opens and edits it in the browser, on a computer or a phone, without an account.

**Why this priority**: "Anyone with the link can edit" is the main reason the household uses Google Docs and Sheets today.

**Independent Test**: Make an edit link on an office host, open it in a signed-out browser and on a phone, change the file, and check the change is saved.

**Acceptance Scenarios**:

1. **Given** a document opened on docs.viktorbarzin.me, **When** the owner makes an edit link, **Then** the link starts with https://docs.viktorbarzin.me/.
2. **Given** an edit link, **When** a signed-out person opens it on a computer, **Then** they pass the same bot check as share links on nextcloud.viktorbarzin.me and can edit the file in the editor, and the owner sees the change.
3. **Given** an edit link, **When** a signed-out person opens it on a phone, **Then** they can edit the file.

---

### User Story 4 - Sign in with the household Authentik account (Priority: P2)

On the sign-in page, a household member chooses "Log in with Authentik" and arrives in their existing Nextcloud account, with their existing files, shares and calendars.

**Why this priority**: One household sign-in, like one Google account; it also makes the office hosts usable without a separate password.

**Independent Test**: Sign in through Authentik as each linked person and check the account is their existing one.

**Acceptance Scenarios**:

1. **Given** the sign-in page on any of the three addresses, **When** it loads, **Then** it shows the password form and a "Log in with Authentik" button.
2. **Given** Viktor's Authentik user in the Nextcloud Users group, **When** they log in with Authentik, **Then** they are in the existing admin account.
3. **Given** Anca's or emo's Authentik user, **When** they log in with Authentik, **Then** they are in the existing anca or emo account respectively.
4. **Given** an Authentik user outside the Nextcloud Users group, **When** they try to log in with Authentik, **Then** they are refused and no account is created.
5. **Given** an Authentik user in the group but with no linked account, **When** they log in with Authentik, **Then** they are refused and no account is created.
6. **Given** a desktop or phone sync app signed in before this change, **When** it syncs after this change, **Then** it keeps working without signing in again.

---

### Edge Cases

- A visitor abandons a new blank file: the next visit reopens it; only a second, older blank file is moved to the trash bin.
- A blank file is open in another tab, typed in but not yet saved (the editor writes back when it closes): the editor's lock marks it in use, so it is neither reopened nor deleted.
- A blank file has a share: it counts as in use and is left alone.
- A person has no Documents folder: it exists before they first use an office host.
- A link preview bot or a signed-out prefetch hits /new on an office host: it gets the sign-in page and no file is created.
- Authentik is down: the password form still signs people in.
- A person's Authentik email changes: the link is by an explicit mapping, so it is updated by hand; a mismatch refuses sign-in and never creates a second account.

## Requirements *(mandatory)*

### Functional Requirements

- **host.serves-nextcloud**: docs.viktorbarzin.me and sheets.viktorbarzin.me MUST serve the whole household Nextcloud; every page reached from one MUST stay on that address.
- **host.main-unchanged**: nextcloud.viktorbarzin.me MUST stay the address for sync apps, calendars and contacts, and its behaviour MUST NOT change.
- **new.docs-creates-document**: Opening docs.viktorbarzin.me/new MUST open a blank "Untitled document.docx" from the person's Documents folder in the editor, creating it when no blank one exists.
- **new.sheets-creates-spreadsheet**: Opening sheets.viktorbarzin.me/new MUST open a blank "Untitled spreadsheet.xlsx" from the person's Documents folder in the editor, creating it when no blank one exists.
- **new.unique-name**: A new file MUST NOT replace an existing one; a taken name MUST get " (2)", " (3)" and so on.
- **new.reuse-blank**: When the Documents folder holds blank files of that kind, /new MUST open the newest one instead of creating a file. A blank file has the "Untitled" name with or without " (n)", contents identical to the editor's empty template, no editor lock and no share.
- **new.trash-older-blanks**: On the same visit, the older blank files of that kind MUST move to the trash bin. A file with text, a lock or a share MUST NOT be touched.
- **new.signin-first**: A signed-out visitor to /new on an office host MUST be asked to sign in, and the new file MUST be created only after sign-in.
- **new.documents-folder**: Each linked account MUST have a Documents folder.
- **new.no-stray-links**: Following a link inside Nextcloud on an office host, such as the logo or a menu entry, MUST NOT create a file.
- **list.documents-folder**: The bare docs.viktorbarzin.me and sheets.viktorbarzin.me, and their /home, MUST open the person's Documents folder in Nextcloud Files, and MUST NOT create a file.
- **list.prepare-editor**: The Documents folder on a signed-in desktop may load one empty DOCX editor on docs or one empty XLSX editor on sheets. A browser requesting reduced data use skips preparation. It MUST wait for a click before requesting file configuration, opening the file or starting an editing session. After a click, a reused editor may start common font downloads during authorization. It MUST still resolve and wait for all fonts required by the file. Public shares, mobile and the main Nextcloud host keep their normal startup.
- **list.numbering-fonts**: When a Word list explicitly maps a private-use bullet to a glyph in its symbol font, opening the file MUST preserve that glyph without requesting a Unicode fallback solely for the bullet. Unmapped characters still use normal font selection.
- **list.file-menu**: Each file in that view MUST have a menu with rename, move or copy, delete, share and download.
- **share.link-carries-host**: A share link made on an office host MUST use that host.
- **share.edit-without-account**: An edit link MUST let a person without an account open and edit the file on a computer and a phone.
- **share.bot-check**: Share links on the office hosts MUST have the same bot check as share links on nextcloud.viktorbarzin.me.
- **signin.authentik-button**: The sign-in page MUST offer "Log in with Authentik" beside the password form, with no automatic redirect.
- **signin.linked-accounts**: Authentik sign-in MUST reach only the three linked accounts: Viktor to admin, Anca to anca, emo to emo. The mapping lives in Vault, not in the repo.
- **signin.group-gate**: Only members of the Authentik group Nextcloud Users MUST be able to sign in with Authentik.
- **signin.no-auto-create**: Authentik sign-in MUST NOT create a Nextcloud account.
- **signin.password-stays**: Password sign-in and existing app passwords MUST keep working.
- **config.repeatable**: Every Nextcloud setting this feature needs MUST be applied by a repeatable script in the repo, so running it again changes nothing.

### Key Entities

- **Office host**: docs.viktorbarzin.me or sheets.viktorbarzin.me; see GLOSSARY.md.
- **Edit link**: a share link that lets anyone holding it edit one file; see GLOSSARY.md.
- **Linked account**: a Nextcloud account paired with one Authentik user by explicit mapping; see GLOSSARY.md.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.existing-document**: With the Documents list at rest, median time from click to `onDocumentReady` for a small DOCX on docs must be below 2.5 seconds over seven opens on the devvm at load below 10. The prepared editor can have a viewer before it has a document, so viewer presence cannot measure readiness.
- **outcome.new-doc-one-step**: From a signed-in browser, typing one address gives a ready-to-type blank document or spreadsheet in under 5 seconds.
- **outcome.three-accounts-sso**: All 3 linked people sign in with Authentik into their existing account on the first try.
- **outcome.outsider-edits**: A person without an account edits a shared document through an edit link on both a computer and a phone.
- **outcome.no-regression**: Sync apps and calendars on nextcloud.viktorbarzin.me work unchanged; zero re-sign-ins needed.

## Assumptions

- The office editor already running for Nextcloud is reused; no new office suite.
- New files are Microsoft formats (.docx, .xlsx), which open in Google, Word and Excel.
- Blank files are cleaned up only by the next visit to the same office host; nothing runs on a schedule.
- The three household accounts are the only users in scope; adding a person later is a group membership plus one mapping.
