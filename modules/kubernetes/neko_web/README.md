# neko_web: one setup for every neko browser

Every neko browser in the homelab uses this module:

| Consumer | Pods | Image | Pipeline |
|---|---|---|---|
| `stacks/proxy` | one per user, built by `files/broker/broker.py` | `nvidia-chromium` | `pipelines.nvenc` (T4, 60 fps) |
| `stacks/chrome-service` | the master browser Deployment | `google-chrome` | `pipelines.x264` (CPU, 30 fps) |

The module creates, in the consumer's namespace:

- ConfigMap `config_map_name`: the phone layer (`touchpad.js`, `touchpad.css`,
  the Home Screen icons), `patch-www.sh`, `input_helper.py` and `layer.env`
  (title, user name, whether the hostname holds the password).
- Traefik Middleware `middleware_name`: `Cache-Control: no-cache`.

Its outputs give the neko settings every browser shares (`env`), the two
capture pipelines, the ports, and the middleware reference.

## What a consumer wires into its pod

1. Init container `neko-client` on the neko image: `sh /client/patch-www.sh`,
   the ConfigMap at `/client`, an emptyDir at `/www`. Set `NEKO_TOKEN` only when
   the token may appear in the Home Screen start URL (the proxy, whose hostname
   holds it already).
2. The neko container mounts that emptyDir read-only at `/var/www`.
3. neko env: `env`, one of `pipelines`, plus the consumer's screen size,
   passwords and ICE servers.
4. Sidecar `input-helper`: `python3 /app/input_helper.py` with the ConfigMap's
   `input_helper.py`. Env `TOKEN` (neko's admin password), `PORT`
   (`input_helper_port`), `CDP_URL` (Chrome's DevTools on loopback), `OWNER`
   (a name for the log lines).
5. The Service exposes `input_helper_port`. The Ingress routes `/_input/` to
   it, and `/` to neko with `no_cache_middleware`. A NetworkPolicy, if any,
   admits Traefik on that port.

A change to the files reaches a browser when its pod next starts: the proxy at
its next launch, chrome-service on the rollout that `tofu apply` triggers when
the pod spec changes. A change only to the ConfigMap needs a pod restart.

## Signing in

`touchpad.js` keeps neko signed in when a tab is reopened after the pod
restarted. neko removes `?usr=&pwd=` from the address after sign-in. The layer
puts them back, taking the password from the hostname when `host_token` is
true, or else from the last `?pwd=` or sign-in form use on that device, kept
in `localStorage`. The same password is the input helper's token.

## Behaviour on a phone

The remote screen takes the phone's shape at 1.5 remote pixels per phone point,
and the next computer that opens the page puts the old size back. The phone
draws the pointer itself; the video leaves it out (`show-pointer=false`).
`touchpad.js` lists the gestures. `stacks/proxy/README.md` has the details and
the history of each fix.
