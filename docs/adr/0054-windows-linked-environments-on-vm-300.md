# ADR-0054: Windows linked environments run on VM 300 behind Traefik https

- Status: accepted
- Date: 2026-12-22
- Plan: `docs/plans/2026-12-22-t3-windows-linked-environments.md`
- Amended by: ADR-0071 (the Precision is now a Linux Linked environment; the reason given below for rejecting it no longer holds)

Devvm agents get a Windows machine as a T3 **Linked environment**. Each devvm user gets their own T3 server on VM 300, running under that user's own Windows account. VM 300 is Emo's shared, always-on Win10 VM. We picked it over a dedicated VM: it is already up, Viktor's Windows account and the Viber relay live there, and a dedicated VM costs either a licence (about £220) or a rebuild every 90 days on the Evaluation image. The devvm reaches each server through a Traefik https route, `dns_type = "internal"` with a devvm-only allowlist. T3 0.1.17 links over plain http only to loopback or a `*.ts.net` or Tailscale IPv6 address. A Tailscale path would need the devvm's T3 to route into the tailnet, a machine-wide change that wizard's userspace tailscaled avoids on purpose.

## Considered options

- **One Windows T3 shared by every devvm user.** Rejected: a link runs the linker's agents as the server's OS user, so emo's agents would act as Viktor's Windows admin with his git tokens and Pool key.
- **T3 Connect relay.** Rejected: link traffic and credentials would pass through the vendor's service.
- **Dell Precision (London).** Rejected: it is shelved and powered off, and only someone in London can boot it.

## Consequences

- Win10 Pro shows one desktop at a time. GUI agents and the Viber relay share it through one console lock, and Emo has priority: no agent takes the screen while he has been active in the last 30 minutes.
- Emo, Valia and Administrator are local admins on VM 300, so they can read the git tokens and Pool keys stored in each user's Windows profile.

## Amendment, 2026-12-29: one desktop per session

The Windows T3 servers moved with the machine to VM 301 (Windows Server 2025, same address). Server gives each RDP session its own desktop, so the console lock is now per session and an agent's screen take no longer waits on Emo unless it is his own session (`docs/architecture/t3-windows.md`, "The screen").

## Amendment, 2027-01-01: the Precision is a Linked environment

The reason for rejecting the Dell Precision no longer holds: an HA London plug boots it from anywhere. It is now a Linux Linked environment, "Precision", switched on for agent work with `homelab precision on` (ADR-0071, `docs/architecture/t3-precision.md`). Windows work stays on the shared Windows machine.
