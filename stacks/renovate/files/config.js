// Renovate self-hosted (global) config for the stacks/renovate CronJob.
// Written 2026-10-10 against Renovate 44.115.9 source. The repo config is
// renovate.json5 at the repo root; this file holds runtime-only options.
// Mounted from a ConfigMap at /opt/renovate/config.js (RENOVATE_CONFIG_FILE).
// Secrets come from env (ESO -> Secret renovate-env -> envFrom), never from this file:
//   RENOVATE_TOKEN                 Forgejo PAT of renovate-bot (secret/renovate forgejo_token)
//   RENOVATE_GITHUB_COM_TOKEN      read-only github.com PAT, read:packages scope only
//                                  (secret/viktor ghcr_pull_token): release-note links and
//                                  the authenticated GitHub API rate limit
//   DOCKERHUB_USERNAME / DOCKERHUB_TOKEN   the registry cache's Docker Hub account
//                                  (secret/registry-cache); lifts the anonymous limit
'use strict';

const hostRules = [
  // forgejo.viktorbarzin.me resolves to a private address on our network.
  // Renovate 44 warns on every request to it ("internalHostAccess=block would
  // refuse", seen in the 2026-10-10 dry run) and the default becomes `block`
  // in a future major, which would stop Renovate cold.
  { matchHost: 'forgejo.viktorbarzin.me', allowInternal: true },
  // The endpoint below is Forgejo's in-cluster Service, also a private address.
  { matchHost: 'forgejo.forgejo.svc.cluster.local', allowInternal: true },
  // Docker Hub (index.docker.io, auth.docker.io): one image used in several
  // stacks is looked up once per stack, in parallel, and each lookup asks
  // auth.docker.io for a token. On 2026-10-11 those bursts got 429 "too many
  // failed login attempts for username or IP address" for library/nginx and
  // actualbudget/actual-server although the credentials are valid. Two
  // requests at a time, at most 5 per second, spreads the token requests out.
  { matchHost: 'docker.io', concurrentRequestLimit: 2, maxRequestsPerSecond: 5 },
];
// Trimmed: until 2026-10-12 both Vault values ended in a newline, every login
// failed, and Docker Hub locked the home IP out ("too many failed login
// attempts"), so every run aborted on 429s.
const dockerhubUser = (process.env.DOCKERHUB_USERNAME || '').trim();
const dockerhubToken = (process.env.DOCKERHUB_TOKEN || '').trim();
if (dockerhubUser && dockerhubToken) {
  hostRules.push({
    hostType: 'docker',
    matchHost: 'docker.io',
    username: dockerhubUser,
    password: dockerhubToken,
  });
}

module.exports = {
  platform: 'forgejo',
  // Renovate strips a trailing /api/v1 and re-adds it; either form works.
  endpoint: 'http://forgejo.forgejo.svc.cluster.local/api/v1/',
  // API calls and git go to Forgejo's in-cluster Service, not through Traefik
  // (cuts needless public-path requests). gitUrl 'endpoint' builds the clone
  // URL from the endpoint; 'default' would take clone_url from the API, which
  // Forgejo builds from its public ROOT_URL. Links Renovate writes into pull
  // requests and the dashboard are relative or point at the dependency's own
  // source, so no Service address reaches a person.
  gitUrl: 'endpoint',
  // token: from RENOVATE_TOKEN
  repositories: ['viktor/infra'],
  autodiscover: false,

  // Must match the Forgejo account (full name + email set on the account).
  // The rails key on this author; Renovate would otherwise derive it from the
  // account's profile at startup.
  gitAuthor: 'Renovate Bot <renovate-bot@viktorbarzin.me>',
  username: 'renovate-bot',

  // Exactly one bump lands per CronJob run. Every git push counts: the
  // renovate/<dep> branch push is 1, the fast-forward of master is 2. Once the
  // count is >= 1, processBranch() skips every further branch with
  // 'commit-per-run-limit-reached', including in the repository job Renovate
  // restarts once after an automerge (workers/repository/index.ts). The counter
  // is process-wide and set once in workers/global/initialize.ts.
  prCommitsPerRunLimit: 1,

  onboarding: false,
  requireConfig: 'required', // no renovate.json5 on master -> do nothing
  // Only inherited presets from this Forgejo; never fetch presets from github.com.
  // (local> resolves against platform=forgejo.)

  // Caches on the CronJob's PVC so 30-minute runs do not re-clone or re-query
  // every registry. Without it each run is a cold clone + ~300 lookups.
  baseDir: '/tmp/renovate',
  cacheDir: '/tmp/renovate/cache',
  persistRepoData: true,
  repositoryCache: 'enabled',

  binarySource: 'global', // no lockfiles in infra, so no tool downloads needed
  hostRules,

  // Vulnerability alerts bypass prCommitsPerRunLimit (processBranch skips the
  // Commits check when isVulnerabilityAlert). Forgejo has no alert API, and
  // osvVulnerabilityAlerts stays off so nothing reintroduces that bypass.
  osvVulnerabilityAlerts: false,

  // Fail loudly: any ERROR-level log makes renovate exit 1, which the wrapper
  // treats as a failed run (no liveness push).
  logContext: 'renovate-infra',

  // Renovate logs "Reached commits per run limit - skipping branch" at debug
  // (lib/workers/repository/update/branch/index.ts, 44.115.9) and the CronJob
  // logs at info, so a run's log did not show which branches the
  // prCommitsPerRunLimit held back. Raised to info so it does (2026-10-19).
  logLevelRemap: [
    { matchMessage: '/^Reached commits per run limit/', newLogLevel: 'info' },
  ],
};
