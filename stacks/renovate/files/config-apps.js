// Renovate self-hosted (global) config for the stacks/renovate "renovate-apps"
// CronJob: dependency updates for first-party app repos on the default app
// stack (docs/adr/0001-default-app-stack.md in app-stack, "Delivery" row).
// Written 2026-10-16 against Renovate 44.115.9 source. The infra job's config
// is config.js next to this file; the two jobs share the renovate-bot account
// and the wrapper, and nothing else.
// Mounted from the renovate-apps ConfigMap at /opt/renovate/config.js.
// Secrets come from env (the shared renovate-env Secret), never from this file:
//   RENOVATE_TOKEN             Forgejo PAT of renovate-bot (secret/renovate forgejo_token)
//   RENOVATE_GITHUB_COM_TOKEN  read-only github.com PAT (secret/viktor ghcr_pull_token):
//                              release notes, the Bun download lookup and the OSV database
//
// The whole policy lives here, so an app repo needs no renovate.json. A repo
// that adds one can still narrow or extend it (repo config merges over this).
//
// Per-repo prerequisites on Forgejo (outside Terraform, like viktor/infra's):
// renovate-bot is a write collaborator, and pull requests are enabled with
// fast-forward-only merges allowed. Renovate aborts a repo that lacks either
// (gitea platform initRepo: REPOSITORY_ACCESS_FORBIDDEN / REPOSITORY_BLOCKED).
'use strict';

// The `image:` lines of a Cloud Project File (cloud.yaml, Cloud spec
// 003-app-sources), the same shape as infra's renovate.json5 HCL manager.
// Only a line pinned by digest matches, quoted or not: Cloud refuses an
// image without one. The recursive second regex re-matches only the
// reference, so the template rewrites it whole and keeps the tag and the
// digest. Cloud checks the moved digest before the merge (the
// cloud/project-file status) and makes a Deploy at the sync after it.
// config-cloud-apps.js carries the same; keep the two equal.
const CLOUD_YAML_IMAGES = {
  customType: 'regex',
  description: 'image: lines of a Cloud Project File, pinned by digest',
  managerFilePatterns: ['/(^|/)cloud\\.ya?ml$/'],
  matchStringsStrategy: 'recursive',
  matchStrings: [
    '(?:^|\\n)[ \\t]*image:[ \\t]*["\']?[a-z0-9][^"\'\\s#]*@sha256:[a-f0-9]{64}["\']?',
    '(?<depName>[a-z0-9][a-z0-9._/-]*(?::[0-9]+/[a-z0-9._/-]+)?)(?::(?<currentValue>[A-Za-z0-9_][A-Za-z0-9._-]{0,127}))?@(?<currentDigest>sha256:[a-f0-9]{64})',
  ],
  datasourceTemplate: 'docker',
  autoReplaceStringTemplate:
    '{{{depName}}}{{#if newValue}}:{{{newValue}}}{{/if}}{{#if newDigest}}@{{{newDigest}}}{{/if}}',
};

module.exports = {
  platform: 'forgejo',
  endpoint: 'http://forgejo.forgejo.svc.cluster.local/api/v1/',
  // API calls and git go to Forgejo's in-cluster Service, not through Traefik
  // (cuts needless public-path requests). gitUrl 'endpoint' builds the clone
  // URL from the endpoint; 'default' would take clone_url from the API, which
  // Forgejo builds from its public ROOT_URL. Links Renovate writes into pull
  // requests and the dashboard are relative or point at the dependency's own
  // source, so no Service address reaches a person.
  gitUrl: 'endpoint',
  // Every Forgejo repo whose app we run (46 on 2027-01-01; the rest of
  // stacks/ci-route/repos.txt is in not-renovated.txt with the reason).
  // Renovate works through them in this order, and prCommitsPerRunLimit is
  // shared, so the repos at the top land first. Each needs renovate-bot as a
  // write collaborator and pull requests enabled (see the header).
  // baseBranchPatterns: the branch the GitHub build follows.
  // viktor/priority-pass builds from `main`.
  repositories: [
    // First: the images that carried the Brotli KEV CVE-2026-111497 when
    // Dockerfile FROM lines were added (2026-12-08).
    { repository: 'viktor/trading', baseBranchPatterns: ['master'] },
    { repository: 'viktor/broker-sync', baseBranchPatterns: ['master'] },
    { repository: 'viktor/job-hunter', baseBranchPatterns: ['master'] },
    { repository: 'viktor/stremio-nvenc', baseBranchPatterns: ['master'] },
    { repository: 'viktor/insta2spotify', baseBranchPatterns: ['master'] },
    // The app-stack repos this job served before 2026-12-08 (bun.lock too).
    { repository: 'viktor/tasks', baseBranchPatterns: ['master'] },
    { repository: 'viktor/datenight', baseBranchPatterns: ['master'] },
    { repository: 'viktor/trip-reel', baseBranchPatterns: ['master'] },
    { repository: 'viktor/cloud', baseBranchPatterns: ['master'] },
    { repository: 'viktor/wealth', baseBranchPatterns: ['master'] },
    // Every other first-party image repo, added 2026-12-08 for its Dockerfile.
    { repository: 'viktor/beadboard', baseBranchPatterns: ['master'] },
    { repository: 'viktor/book-search', baseBranchPatterns: ['master'] },
    { repository: 'viktor/browser-bridge', baseBranchPatterns: ['master'] },
    { repository: 'viktor/claude-agent-service', baseBranchPatterns: ['master'] },
    { repository: 'viktor/claude-memory-mcp', baseBranchPatterns: ['master'] },
    { repository: 'viktor/crowdsec_web', baseBranchPatterns: ['master'] },
    { repository: 'viktor/goldmane-edge-aggregator', baseBranchPatterns: ['master'] },
    { repository: 'viktor/health', baseBranchPatterns: ['master'] },
    { repository: 'viktor/immich-memories', baseBranchPatterns: ['master'] },
    { repository: 'viktor/immich-rate', baseBranchPatterns: ['master'] },
    { repository: 'viktor/infra-map', baseBranchPatterns: ['master'] },
    { repository: 'viktor/kms-website', baseBranchPatterns: ['master'] },
    { repository: 'viktor/nextcloud-todos', baseBranchPatterns: ['master'] },
    { repository: 'viktor/offline-reader', baseBranchPatterns: ['master'] },
    { repository: 'viktor/payslip-ingest', baseBranchPatterns: ['master'] },
    { repository: 'viktor/priority-pass', baseBranchPatterns: ['main'] },
    { repository: 'viktor/tripit', baseBranchPatterns: ['master'] },
    { repository: 'viktor/tuya_bridge', baseBranchPatterns: ['master'] },
    { repository: 'viktor/vpn-portal', baseBranchPatterns: ['master'] },
    { repository: 'viktor/webhook-handler', baseBranchPatterns: ['master'] },
    { repository: 'viktor/Website', baseBranchPatterns: ['master'] },
    { repository: 'viktor/wifi', baseBranchPatterns: ['master'] },
    { repository: 'viktor/x402-gateway', baseBranchPatterns: ['master'] },
    // The gha-runner pipeline: its own renovate.json limits Renovate to the
    // digest pin of ghcr.io/viktorbarzin/gha-runner:latest in
    // .woodpecker/gha-runner.yml, which infra's images/gha-runner build moves
    // (2026-12-29). Pinned, the step gets IfNotPresent and each node pulls a
    // build once; on :latest with pull: true it pulled at every run.
    { repository: 'viktor/gha-runner', baseBranchPatterns: ['master'] },
    // Running apps that were built without being added here, added
    // 2027-01-01 with Python, Go and npm upgrades (Viktor: our apps are
    // upgraded by Renovate). scripts/check-renovate-coverage.sh now fails a
    // repo that builds and is in neither this list nor not-renovated.txt.
    { repository: 'viktor/basket', baseBranchPatterns: ['master'] },
    { repository: 'viktor/bite-to-watch', baseBranchPatterns: ['master'] },
    { repository: 'viktor/chess-coach', baseBranchPatterns: ['master'] },
    { repository: 'viktor/freedify', baseBranchPatterns: ['master'] },
    { repository: 'viktor/ha-fleet-manager', baseBranchPatterns: ['master'] },
    { repository: 'viktor/jobs', baseBranchPatterns: ['master'] },
    { repository: 'viktor/recruiter-responder', baseBranchPatterns: ['master'] },
    { repository: 'viktor/tatkovagradina', baseBranchPatterns: ['master'] },
    { repository: 'viktor/agentmd', baseBranchPatterns: ['master'] },
    { repository: 'viktor/agent-inbox', baseBranchPatterns: ['master'] },
    { repository: 'viktor/terminal-lobby', baseBranchPatterns: ['master'] },
    // Last: repos with long-running work in progress on 2026-12-08, so their
    // first Renovate commit comes after the rest.
    { repository: 'viktor/chesscom-streak', baseBranchPatterns: ['master'] },
    { repository: 'viktor/tv', baseBranchPatterns: ['master'] },
  ],
  autodiscover: false,

  gitAuthor: 'Renovate Bot <renovate-bot@viktorbarzin.me>',
  username: 'renovate-bot',

  // Run limit for this job: every git push counts (a branch push is 1, the
  // fast-forward of master another 1), and the counter is process-wide across
  // all repos. A pull request costs 1 (its branch push). 10 since 2026-12-08
  // (6 before): with 40 repos, a repo's first run is a pin commit (2) plus a
  // pull request per base image minor or major (1 each), and 6 let only two
  // repos through a run. Four runs a day. Each landed bump starts that app's
  // build and deploy.
  prCommitsPerRunLimit: 10,

  onboarding: false,
  requireConfig: 'optional', // the policy below applies without a repo file

  baseDir: '/tmp/renovate',
  cacheDir: '/tmp/renovate/cache',
  // Each repo is cloned fresh and its directory deleted when Renovate moves
  // on. Kept clones held every Bun app's node_modules from its lock file
  // updates (tv 1.6 GB, bite-to-watch 1.1 GB, 7.8 GB over 8 apps on
  // 2027-01-01), so 46 apps outgrew the volume's 20 GiB cap and a run
  // stopped with ENOSPC. All the app repos' git data is about 0.5 GB, cloned
  // from the in-cluster Forgejo; the repository cache below still spares
  // Renovate from re-reading unchanged branches.
  persistRepoData: false,
  repositoryCache: 'enabled',

  // Bun for bun.lock updates. `install` makes containerbase download the exact
  // version the app pins in package.json ("packageManager": "bun@1.4.3" is read
  // as the bun constraint) into cacheDir/containerbase on the PVC, about 40 MB
  // once. The -full image (about 2.6 GB) would be pulled through the registry
  // cache onto whichever node the pod lands on, and carries whatever Bun its
  // tag ships rather than the app's pin.
  binarySource: 'install',
  // Both Forgejo names resolve to private addresses; the Service one is the
  // endpoint, the public one stays for image and package references to it.
  hostRules: [
    { matchHost: 'forgejo.viktorbarzin.me', allowInternal: true },
    { matchHost: 'forgejo.forgejo.svc.cluster.local', allowInternal: true },
  ],

  // CVE fixes from osv.dev. They skip minimumReleaseAge (Renovate's
  // vulnerabilityAlerts defaults), but the app's own bunfig.toml wait still
  // applies to `bun install`, so a fix younger than 3 days fails the lock
  // update and stays a branch with an artifact error instead of landing
  // (ADR-0001: urgent fixes go through minimumReleaseAgeExcludes and a manual
  // bump). They also bypass prCommitsPerRunLimit.
  osvVulnerabilityAlerts: true,

  // Every library an app depends on (Viktor, 2027-01-01: our apps are
  // upgraded by Renovate, in whatever language): bun (package.json with a
  // sibling bun.lock), npm (package-lock.json; Renovate leaves a package.json
  // the bun manager took to bun), pep621 (pyproject.toml [project], uv.lock),
  // poetry (pyproject.toml [tool.poetry], poetry.lock), pip_requirements
  // (requirements*.txt pins) and gomod (go.mod, go.sum). Until 2027-01-01 only
  // bun was on, so the Python, Go and npm apps got their Dockerfile base
  // bumps and nothing else. dockerfile: every FROM line (since 2026-12-08,
  // Viktor). github-actions: only the Bun runtime pin (a packageRule below
  // disables the rest). Gradle (portal-immich-frame, tv's Android app) stays
  // off.
  // custom.regex: the image: lines of a synced cloud.yaml (CLOUD_YAML_IMAGES,
  // Cloud spec 003-app-sources BD20), gated by a pull request (below).
  enabledManagers: ['bun', 'npm', 'pep621', 'poetry', 'pip_requirements', 'gomod', 'dockerfile', 'github-actions', 'custom.regex'],

  customManagers: [CLOUD_YAML_IMAGES],

  // Landing: straight to master, no PR and no review, like viktor/infra
  // (Viktor's call, ADR-0001; no exceptions from 2026-10-18 until 2026-12-08,
  // when Dockerfile base minors and majors became pull requests, below). ignoreTests: these repos report no commit statuses to Forgejo,
  // so Renovate would otherwise wait forever. A failed bun.lock update still
  // blocks the automerge (artifact errors are checked before ignoreTests).
  automerge: true,
  automergeType: 'branch',
  ignoreTests: true,
  rebaseWhen: 'behind-base-branch',
  // No Dependency Dashboard issue in the app repos (Viktor, 2026-12-27). The
  // title stays so Renovate closes each repo's old "Renovate dashboard" issue.
  dependencyDashboard: false,
  dependencyDashboardTitle: 'Renovate dashboard',
  separateMajorMinor: true,
  commitBody:
    'Why: upstream released {{depName}} {{newValue}} ({{updateType}}). The renovate-apps job lands app dependency updates per ADR-0001 (Delivery), after a 3-day wait for npm, PyPI and Go module releases; the app build runs afterwards.',

  packageRules: [
    {
      description:
        'Our @viktorbarzin/* packages come from Forgejo\'s npm registry, where the apps install them from (app-stack ADR-0003, 2026-11-12); npmjs.org only carries a mirror that can lag',
      matchDatasources: ['npm'],
      matchPackageNames: ['@viktorbarzin/**'],
      registryUrls: ['http://forgejo.forgejo.svc.cluster.local/api/packages/viktor/npm/'],
    },
    {
      description:
        'Wait 3 days before taking a new npm, PyPI or Go module release (ADR-0001): most hijacked releases are found and pulled within that time. Our own @viktorbarzin/* packages are excluded. Matches the app\'s bunfig.toml install.minimumReleaseAge',
      matchDatasources: ['npm', 'pypi', 'go'],
      matchPackageNames: ['!@viktorbarzin/**'], // only a negation: every npm package except ours
      minimumReleaseAge: '3 days',
    },
    {
      description:
        "Minor and patch updates of an app's dependencies (npm, PyPI, Go modules) land once a week, on Monday (UTC), all in one commit per repo, so the app builds once a week for them instead of once per package. Each landed commit starts a GitHub build, and in December 2026 these bumps started 104 builds, about 250 of the account's 2,000 free minutes (GitHub minutes, 2026-12-27). Security fixes keep landing at once: Renovate's vulnerabilityAlerts ignore groupName and schedule. Majors stay one commit each. Monorepo groups that a repo's own renovate.json brings through config:recommended (aws-sdk-js-v3, better-auth, tanstack-router) and TanStack Start and Router (below) keep their own commits, on the same day (dry run on viktor/cloud and viktor/wealth, 2026-12-27). The Bun runtime is out: its group spans the Dockerfile and the workflow",
      matchManagers: ['bun', 'npm', 'pep621', 'poetry', 'pip_requirements', 'gomod'],
      matchPackageNames: ['!bun'],
      matchUpdateTypes: ['minor', 'patch'],
      groupName: 'dependencies (minor and patch)',
      groupSlug: 'deps-minor-patch',
      schedule: ['* * * * 1'],
    },
    {
      description:
        'Go modules: go mod tidy after each update, so go.sum holds exactly what the new versions need and the build\'s `go mod download` or -mod=readonly passes. The go directive stays where it is (Renovate\'s default); the toolchain directive moves like any other dependency',
      matchManagers: ['gomod'],
      postUpdateOptions: ['gomodTidy'],
    },
    {
      description:
        'TanStack Start and Router: pinned to exact versions and moved together in one commit. Start ships breaking changes in minor and patch releases; the app CI (lint, typecheck, unit and e2e tests) runs before the deploy job, so a breaking bump stops at CI and the running version stays up. Landed without review since 2026-10-18 (Viktor), like every other update',
      matchDatasources: ['npm'],
      matchPackageNames: ['@tanstack/*start*', '@tanstack/*router*'],
      rangeStrategy: 'pin',
      groupName: 'TanStack Start and Router',
      groupSlug: 'tanstack-start-router',
    },
    {
      description:
        'The Bun runtime: the packageManager / engines pin, the oven/bun base image tags in the Dockerfile and setup-bun\'s bun-version in the GitHub workflow move together in one commit, so the build never runs a different Bun from the one the app pins. The whole group waits 3 days, because a docker tag would otherwise land before the npm release it belongs with',
      matchPackageNames: ['bun', 'oven/bun'],
      groupName: 'Bun runtime',
      groupSlug: 'bun-runtime',
      minimumReleaseAge: '3 days',
    },
    {
      description:
        'The github-actions manager is on for the Bun runtime only. Other actions in an app repo are left alone',
      matchManagers: ['github-actions'],
      matchPackageNames: ['!bun', '!oven/bun'],
      enabled: false,
    },
    {
      description:
        "Dockerfile FROM lines carry a digest (Viktor, 2026-12-08, which lifted the 2026-11-10 rule that automation leaves first-party images alone). An upstream that republishes the same tag with its distro's package fixes then arrives as a digest bump, and the push rebuilds the image on the fixed base. The first run pins every FROM line of a repo in one commit (Renovate's Pin Dependencies group; oven/bun stays in the Bun runtime group)",
      matchManagers: ['dockerfile'],
      pinDigests: true,
      commitBody:
        'Why: Renovate moves Dockerfile base images, digest-pinned, so the image rebuilds on the newest base with its distro package fixes (Viktor, 2026-12-08). The app build runs afterwards.\n\n{{#each upgrades}}- {{depName}}:{{currentValue}}{{#if currentDigestShort}}@{{currentDigestShort}}{{/if}} -> {{newValue}}{{#if newDigestShort}}@{{newDigestShort}}{{/if}} ({{updateType}}) in {{packageFile}}\n{{/each}}',

    },
    {
      description:
        'Dockerfile base minors and majors (python 3.12 -> 3.14, node 22 -> 24) open a pull request for Viktor instead of landing: these repos have no post-deploy verify or revert, and a new runtime can break the app while its build passes. Digest and patch bumps land. Not oven/bun: the Bun runtime group lands whole (above), and one PR-only member would hold the group',
      matchManagers: ['dockerfile'],
      matchPackageNames: ['!oven/bun'],
      matchUpdateTypes: ['minor', 'major'],
      automerge: false,
    },
    {
      description:
        "Image digests in a Cloud Project File (cloud.yaml) that Cloud syncs from the repo (Cloud spec 003-app-sources, BD20). A merge to the synced branch is a Deploy of the new image, so these open a pull request that Renovate merges only when every commit status of its head is success, Cloud's cloud/project-file among them (the file at that commit parses, plans with no errors and every image it changes exists). platformAutomerge false: Forgejo's merge-when-checks-succeed merges at once on a branch with no required checks. A commit with no status reads pending, so nothing merges before Cloud posts one",
      matchManagers: ['custom.regex'],
      matchFileNames: ['**/cloud.{yaml,yml}', 'cloud.{yaml,yml}'],
      automerge: true,
      automergeType: 'pr',
      platformAutomerge: false,
      ignoreTests: false,
      internalChecksAsSuccess: false,
      commitBody:
        'Why: upstream published {{depName}} {{newValue}} ({{updateType}}). Cloud checks the moved image (the cloud/project-file status), Renovate merges once it is success, and the next sync deploys it.',
    },
  ],

  logContext: 'renovate-apps',

  // Renovate logs "Reached commits per run limit - skipping branch" at debug
  // (lib/workers/repository/update/branch/index.ts, 44.115.9) and the CronJob
  // logs at info, so a run's log did not show which branches the
  // prCommitsPerRunLimit held back. Raised to info so it does (2026-10-19).
  logLevelRemap: [
    { matchMessage: '/^Reached commits per run limit/', newLogLevel: 'info' },
  ],
};
