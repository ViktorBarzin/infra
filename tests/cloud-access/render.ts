/**
 * Renders one Project with Cloud's own renderer (the cloud repo's
 * src/reconciler/render.ts and its test fixtures), for cloud-access.test.sh.
 *
 * Usage: bun render.ts <cloud repo> <out dir>
 *
 * Writes into <out dir>:
 *   main.tf.json           the root module, without the pg backend (the test
 *                          runs `tofu test`, which keeps state in memory)
 *   terraform.tfvars.json  the Project's variables
 *   contract.json          the names infra matches: the edge and
 *                          oauth2-proxy images, the egress exclusions, the
 *                          strip list, the Authentik slug, the namespace and
 *                          the ServersTransport the edge Service names, and
 *                          App sign-in's (spec 002-app-sign-in): the client
 *                          slug prefix, the group limits, Authentik's
 *                          sign-in address and its pods and port
 *
 *   migrate-job.json       the migrate Job Cloud starts for a Deploy of the
 *                          public App (src/reconciler/migrate-job.ts, B16)
 *   one-off-job.json       a one-off job of the public App, as the reconciler
 *                          starts it for `cloud run` (src/reconciler/job-runs.ts,
 *                          B20)
 *   toolbox-job.json       the psql toolbox Job of a session on the Postgres,
 *                          as the reconciler starts it for `cloud psql`
 *                          (src/reconciler/toolbox.ts, B22)
 *   pg-tasks.json          the Postgres task Jobs and their Secrets, by kind
 *                          (src/reconciler/pg-task-jobs.ts, B28b and B28c),
 *                          and the image they pin
 *   bucket-tasks.json      a Bucket restore Job and its key Secret
 *                          (src/reconciler/bucket-task-jobs.ts, B26c), and
 *                          the image it pins
 *   fixtures/<n>/          the same two files for each of Cloud's snapshot
 *                          fixtures (render.fixtures.ts FIXTURES), then for
 *                          this file's own (SOURCE_FIXTURES, spec
 *                          003-app-sources), with first-run.txt, the run
 *                          block of its first apply, when that renders
 *                          other variables (firstRun), and
 *   fixtures.json          [{dir, name, namespace}] listing them in order
 *
 * The combined Project holds a private App, a public App connected to a
 * Postgres Service and to an internal App (with a built image, a migrate
 * init container, HTTP health check probes and 2 instances, so a
 * PodDisruptionBudget), the internal App (no edge,
 * oauth2-proxy or Ingress) and
 * the Postgres Service, so every object kind Cloud renders appears at least
 * once; the forbidden variants are built from it. With spec 003-app-sources
 * the internal App listens on port 7745 (port.per-app), so the ingress
 * floor's internal-App Pass must hold for a port other than 3000.
 * The fixtures are the shapes Cloud's own tests render (a Postgres-only
 * Project, a single App, a Service removed, hostile env values), so each one
 * is applied as well and its objects must be admitted as they are.
 */
import { mkdir, writeFile } from "node:fs/promises";
import { join, resolve } from "node:path";

const [repoArg, outArg] = process.argv.slice(2);
if (!repoArg || !outArg) {
	console.error("usage: bun render.ts <cloud repo> <out dir>");
	process.exit(2);
}
const repo = resolve(repoArg);
const out = resolve(outArg);

const renderer = await import(join(repo, "src/reconciler/render.ts"));
const fixtures = await import(join(repo, "src/reconciler/render.fixtures.ts"));
const appConfig = await import(join(repo, "src/app.config.ts"));
const projectFileLib = await import(join(repo, "src/lib/project-file.ts"));
// Spec 003-app-sources, each absent in a cloud checkout from before it:
// an App's own port, Apps from published images (and Workers and Crons
// with their own), and rollout: recreate.
const hasPort = typeof projectFileLib.portOf === "function";
const hasImages =
	typeof projectFileLib.appSourceOf === "function" &&
	typeof renderer.pullSettingsOf === "function";
const hasProcessImages = typeof projectFileLib.processSourceOf === "function";
const hasRecreate = typeof projectFileLib.rolloutOf === "function";
/** The internal App's port when Apps choose their own (port.per-app). */
const INTERNAL_PORT = 7745;
// App sign-in (spec 002-app-sign-in): absent in a cloud checkout from
// before it.
const signInFile = join(repo, "src/lib/sign-in.ts");
const signInLib = (await Bun.file(signInFile).exists())
	? await import(signInFile)
	: null;

const spec = {
	project: fixtures.CTX.project,
	services: {
		recipes: fixtures.app({
			access: "private",
			size: "nano",
			allow: ["ana@example.com"],
		}),
		// A built image, so its migrations render as init container migrate
		// and its health check as httpGet probes (the placeholder runs
		// neither). The image need not exist: the test checks admission, not
		// that the App runs.
		menu: fixtures.app({
			access: "public",
			size: "nano",
			connects: ["db", "pricing"],
			migrate: ["entrypoints/migrate.js"],
			healthCheckPath: "/healthz",
			// Two App pods and the PodDisruptionBudget that keeps one.
			instances: 2,
		}),
		// Internal: only menu reaches it, on its own port.
		pricing: fixtures.app({
			access: "internal",
			size: "nano",
			...(hasPort ? { port: INTERNAL_PORT } : {}),
		}),
		db: { kind: "postgres", size: "small" },
	},
};
const MENU_IMAGE =
	"ghcr.io/viktorbarzin/cloud-recipe-box_menu@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

/** The root module and the variables the worker would pass for one render. */
function rootOf(projectFile: unknown, ctx: Record<string, unknown>) {
	const r = renderer.render(projectFile, { ...fixtures.CTX, ...ctx });
	const main = structuredClone(r.mainTfJson);
	delete main.terraform.backend;
	// Each Bucket's Garage key, which the reconciler's worker passes as
	// TF_VAR_bucket_keys (B26) and never writes to a file; a stand-in here.
	const buckets = (r.tfvarsJson as { buckets?: Record<string, unknown> }).buckets;
	const withKeys =
		main.variable?.bucket_keys && buckets && Object.keys(buckets).length > 0
			? {
					...r.tfvarsJson,
					bucket_keys: Object.fromEntries(
						Object.keys(buckets).map((b) => [
							b,
							{ access_key_id: `GK${b}-test`, secret_access_key: "not-a-real-secret" },
						]),
					),
				}
			: r.tfvarsJson;
	// Each App's Authentik client, which the reconciler makes before tofu and
	// passes as TF_VAR_sign_in (spec 002-app-sign-in); Cloud's own stand-in.
	const tfvars =
		main.variable?.sign_in && fixtures.signInTfVars
			? { ...withKeys, sign_in: fixtures.signInTfVars(r.tfvarsJson) }
			: withKeys;
	return { r, main, tfvars: tfvars as Record<string, unknown> };
}

async function writeRoot(
	dir: string,
	projectFile: unknown,
	ctx: Record<string, unknown> = {},
) {
	const { r, main, tfvars } = rootOf(projectFile, ctx);
	await mkdir(dir, { recursive: true });
	await writeFile(join(dir, "main.tf.json"), JSON.stringify(main, null, 2));
	await writeFile(
		join(dir, "terraform.tfvars.json"),
		JSON.stringify(tfvars, null, 2),
	);
	return { r, tfvars };
}

/**
 * The run block of a fixture's first apply, when it differs from the one
 * its tfvars describe, else null. The fixture context says some Apps' pods
 * already run on signIn app or oidc (render.fixtures.ts CTX podSignIns),
 * so their edges pass requests through. The reconciler reaches that only
 * in a follow-up apply: a new App starts behind the gated edge, since
 * Cloud's modules write the edge ConfigMap before Deployment app-<name>
 * and Kyverno's cloud-edge-sign-in admits a pass-through one only while
 * that Deployment carries the same label (edge.flip-after-rollout). So
 * the test applies what the first apply renders (no Deployment yet), then
 * the fixture. Values are JSON, which HCL reads as an expression once `${`
 * and `%{` are escaped.
 */
function firstRun(
	projectFile: unknown,
	tfvars: Record<string, unknown>,
	ctx: Record<string, unknown> = {},
) {
	const first = rootOf(projectFile, { ...ctx, podSignIns: {} }).tfvars;
	const changed = Object.keys(first).filter(
		(k) => JSON.stringify(first[k]) !== JSON.stringify(tfvars[k]),
	);
	if (changed.length === 0) return null;
	const hcl = (v: unknown) =>
		JSON.stringify(v, null, 2).replaceAll("${", "$${").replaceAll("%{", "%%{");
	return [
		'run "first" {',
		"  command = apply",
		"  variables {",
		...changed.map((k) => `    ${k} = ${hcl(first[k])}`),
		"  }",
		"}",
		"",
	].join("\n");
}

const rendered = (
	await writeRoot(out, spec, {
		images: { ...fixtures.CTX.images, menu: MENU_IMAGE },
	})
).r;

// A Job's sign-in as the reconciler passes it (migrate-job.ts JobSignIn):
// Authentik's public URL and sign-in address, and menu's client. Undefined
// before spec 002-app-sign-in, so the Job has no hostAliases entry.
const menuSignIn = fixtures.signInTfVars
	? {
			authentik: {
				url: fixtures.INSTANCE.authentik.url,
				address: fixtures.INSTANCE.authentik.address,
			},
			entry: fixtures.signInTfVars(rendered.tfvarsJson).menu ?? null,
		}
	: undefined;

// The migrate Job Cloud starts for a Deploy of menu (B16), built by Cloud's
// own code from menu's rendered variables. A cloud checkout from before B16
// has no migrate-job.ts and writes none.
const migrateJobFile = join(repo, "src/reconciler/migrate-job.ts");
if (await Bun.file(migrateJobFile).exists()) {
	const { migrateJob } = await import(migrateJobFile);
	const { APP_EPHEMERAL } = await import(join(repo, "src/lib/plan.ts"));
	const job = migrateJob({
		namespace: rendered.namespace,
		project: rendered.tfvarsJson.project,
		app: "menu",
		deployId: "0f9a8b7c-1d2e-4f30-8a9b-0c1d2e3f4a5b",
		args: ["entrypoints/migrate.js"],
		vars: rendered.tfvarsJson.apps.menu,
		appPort: fixtures.INSTANCE.appPort,
		ephemeral: APP_EPHEMERAL,
		activeDeadlineSeconds: 900,
		signIn: menuSignIn,
	});
	await writeFile(join(out, "migrate-job.json"), JSON.stringify(job, null, 2));
}

// A one-off job of menu (B20), built by Cloud's own code as its job loop
// builds it: the App's rendered variables, the argv as the command. A cloud
// checkout from before B20 has no job-runs.ts and writes none.
const jobRunsFile = join(repo, "src/reconciler/job-runs.ts");
if (await Bun.file(jobRunsFile).exists()) {
	const { oneOffJob } = await import(migrateJobFile);
	const runs = await import(jobRunsFile);
	const { APP_EPHEMERAL } = await import(join(repo, "src/lib/plan.ts"));
	const runId = "7a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d";
	const job = oneOffJob({
		namespace: rendered.namespace,
		project: rendered.tfvarsJson.project,
		app: "menu",
		name: runs.jobRunName("menu", runId),
		component: runs.JOB_COMPONENT,
		container: "job",
		vars: rendered.tfvarsJson.apps.menu,
		image: MENU_IMAGE,
		command: ["sh", "-c", "exit 7"],
		args: [],
		extraEnv: [
			{
				name: "CLOUD_DATABASE_POOL_SIZE",
				value: String(runs.JOB_DATABASE_CONNECTIONS),
			},
		],
		labels: { "cloud.viktorbarzin.me/job": runId },
		appPort: fixtures.INSTANCE.appPort,
		ephemeral: APP_EPHEMERAL,
		activeDeadlineSeconds: runs.JOB_ACTIVE_DEADLINE_SECONDS,
		ttlSecondsAfterFinished: runs.JOB_RUN_TTL_SECONDS,
		signIn: menuSignIn,
	});
	await writeFile(join(out, "one-off-job.json"), JSON.stringify(job, null, 2));
}

// The psql toolbox of a session on the Postgres (B22), built by Cloud's own
// code with the image Cloud pins. A cloud checkout from before B22 has no
// toolbox.ts and writes none.
const toolboxFile = join(repo, "src/reconciler/toolbox.ts");
if (await Bun.file(toolboxFile).exists()) {
	const { toolboxJob } = await import(toolboxFile);
	const [postgres] = Object.keys(rendered.tfvarsJson.postgres);
	const job = toolboxJob({
		project: rendered.tfvarsJson.project,
		sessionId: "5c4d3e2f-1a0b-4c9d-8e7f-6a5b4c3d2e1f",
		target: "postgres",
		service: postgres,
		image: renderer.TOOLBOX_IMAGES.postgres,
	});
	await writeFile(join(out, "toolbox-job.json"), JSON.stringify(job, null, 2));
}

// The Postgres task Jobs (B28b, B28c), each with its credentials Secret,
// built by Cloud's own code in namespace cloud. A cloud checkout from
// before B28 has no pg-task-jobs.ts and writes none.
const pgTaskFile = join(repo, "src/reconciler/pg-task-jobs.ts");
if (await Bun.file(pgTaskFile).exists()) {
	const tasks = await import(pgTaskFile);
	const taskId = "5c4b3a29-1807-4f6e-9d5c-4b3a29180765";
	const database = renderer.postgresRoleName(rendered.tfvarsJson.project, "db");
	const b64 = (v: string) => Buffer.from(v).toString("base64");
	const found: Record<string, unknown> = { image: tasks.PG_TASK_IMAGE };
	for (const kind of ["backups", "backup", "export", "restore"]) {
		const job = tasks.pgTaskJob({
			namespace: "cloud",
			taskId,
			kind,
			project: rendered.tfvarsJson.project,
			database,
			// The reconciler runs the image infra gives it as PG_TASK_IMAGE
			// (deploy_rules.tf); pg_tasks.py checks Cloud's default equals
			// infra's pin, and cloud-deploy.test.sh that the env carries it.
			image: tasks.PG_TASK_IMAGE,
			...(kind === "restore" ? { file: "dump_2026_11_19_00_00.dump" } : {}),
		});
		const secret = tasks.connects(kind)
			? tasks.pgTaskSecret({
					namespace: "cloud",
					taskId,
					kind,
					job: {
						name: job.metadata.name,
						uid: "00000000-0000-4000-8000-000000000030",
					},
					credentials: {
						host: b64("pg-cluster-rw.dbaas"),
						port: b64("5432"),
						database: b64(database),
						username: b64(database),
						password: b64("not-a-real-password"),
					},
					...(kind === "export" ? { exportToken: "t".repeat(64) } : {}),
				})
			: null;
		found[kind] = { job, secret };
	}
	await writeFile(join(out, "pg-tasks.json"), JSON.stringify(found, null, 2));
}

// A Bucket restore (B26c) and its key Secret, built by Cloud's own code in
// namespace cloud. A cloud checkout from before B26 writes none.
const bucketTaskFile = join(repo, "src/reconciler/bucket-task-jobs.ts");
if (await Bun.file(bucketTaskFile).exists()) {
	const tasks = await import(bucketTaskFile);
	const taskId = "a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d";
	const job = tasks.bucketTaskJob({
		namespace: "cloud",
		taskId,
		project: rendered.tfvarsJson.project,
		bucket: `p-${rendered.tfvarsJson.project}-files-0123456789`,
		key: "photos/2026/cat.jpg",
		from: "2026-11-18",
		// The reconciler runs the image infra gives it as BUCKET_TASK_IMAGE
		// (deploy_rules.tf); bucket_tasks.py checks Cloud's default equals
		// infra's pin, and cloud-deploy.test.sh that the env carries it.
		image: tasks.BUCKET_TASK_IMAGE,
		s3Endpoint: "http://garage.garage.svc.cluster.local:3900",
		region: "garage",
	});
	const secret = tasks.bucketTaskSecret({
		namespace: "cloud",
		taskId,
		job: { name: job.metadata.name, uid: "00000000-0000-4000-8000-000000000026" },
		accessKeyId: "GK0123456789abcdef01234567",
		secretAccessKey: "not-a-real-secret",
	});
	await writeFile(
		join(out, "bucket-tasks.json"),
		JSON.stringify({ image: tasks.BUCKET_TASK_IMAGE, job, secret }, null, 2),
	);
}

// This file's own fixtures (spec 003-app-sources), applied after Cloud's.
// cloud-access.test.sh finds them by name (SOURCES_FIXTURE, STOPPED_FIXTURE).
const PUBLISHED_APP =
	"docker.io/library/nginx:1.27.3@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const PUBLISHED_WORKER =
	"docker.io/library/busybox:1.37.0@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const PUBLISHED_CRON =
	"ghcr.io/someone/tick:2.1@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc";
const SHOP_IMAGE = `ghcr.io/viktorbarzin/cloud-${fixtures.CTX.project}_shop@sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd`;
/** An App with no repo: what a Project File with `image` parses to. */
function imageApp(image: string, patch: Record<string, unknown>) {
	const { repo: _repo, branch: _branch, ...rest } = fixtures.app(patch);
	return { ...rest, image };
}
const SOURCE_FIXTURES: [
	string,
	unknown,
	Record<string, unknown>,
][] = [];
if (hasImages && hasPort && hasProcessImages)
	SOURCE_FIXTURES.push([
		"infra: an image App, a Worker with its own image and a Cron with an image",
		{
			project: fixtures.CTX.project,
			services: {
				// A published image on its own port: no pull secret, Always
				// (image.no-pull-credential). The apply recorded its Deploy,
				// so the render runs it (BD8).
				web: imageApp(PUBLISHED_APP, {
					access: "public",
					size: "nano",
					port: INTERNAL_PORT,
				}),
				// Its own image and no command: the image's own runs
				// (process.command-optional).
				feed: {
					kind: "worker",
					from: "web",
					image: PUBLISHED_WORKER,
					size: "nano",
				},
				tick: {
					kind: "cron",
					from: "web",
					schedule: "*/5 * * * *",
					image: PUBLISHED_CRON,
					command: ["tick", "--once"],
					size: "nano",
				},
			},
		},
		{ images: { ...fixtures.CTX.images, web: PUBLISHED_APP } },
	]);
if (hasRecreate)
	SOURCE_FIXTURES.push([
		"infra: a recreate App stopped for its Deploy",
		{
			project: fixtures.CTX.project,
			services: {
				shop: fixtures.app({
					rollout: "recreate",
					access: "private",
					size: "nano",
					migrate: ["entrypoints/migrate.js"],
				}),
				jobs: {
					kind: "worker",
					from: "shop",
					command: ["bun", "entrypoints/worker.js"],
					size: "nano",
				},
				nightly: {
					kind: "cron",
					from: "shop",
					schedule: "0 3 * * *",
					command: ["bun", "entrypoints/nightly.js"],
					size: "nano",
				},
			},
		},
		// Step 1 of recreate.order: 0 App replicas, the maintenance edge,
		// the Worker at 0 and the Cron suspended (BD14).
		{
			images: { ...fixtures.CTX.images, shop: SHOP_IMAGE },
			stoppedApps: new Set(["shop"]),
		},
	]);

const list: { dir: string; name: string; namespace: string }[] = [];
const allFixtures: [string, unknown, Record<string, unknown>][] = [
	...Object.entries(fixtures.FIXTURES as Record<string, unknown>).map(
		([name, file]): [string, unknown, Record<string, unknown>] => [
			name,
			file,
			{},
		],
	),
	...SOURCE_FIXTURES,
];
for (const [i, [name, projectFile, ctx]] of allFixtures.entries()) {
	const dir = join("fixtures", String(i));
	const { r, tfvars } = await writeRoot(join(out, dir), projectFile, ctx);
	const first = firstRun(projectFile, tfvars, ctx);
	if (first) await writeFile(join(out, dir, "first-run.txt"), first);
	list.push({ dir, name, namespace: r.namespace });
}
await writeFile(join(out, "fixtures.json"), JSON.stringify(list, null, 2));
await writeFile(
	join(out, "contract.json"),
	JSON.stringify(
		{
			namespace: rendered.namespace,
			images: renderer.IMAGES,
			// Null before B22.
			toolboxImages: renderer.TOOLBOX_IMAGES ?? null,
			egressExcluded: renderer.EGRESS_EXCLUDED,
			egressDeniedTcpPorts: renderer.EGRESS_DENIED_TCP_PORTS ?? null,
			stripCookies: fixtures.INSTANCE.stripCookies,
			authentik: fixtures.INSTANCE.authentik,
			// What every edge Service names unless an Operator sets
			// EDGE_SERVERS_TRANSPORT; null before Cloud had it.
			edgeServersTransport:
				appConfig.app.reconciler.edgeServersTransport ?? null,
			apps: Object.keys(rendered.tfvarsJson.apps),
			// App sign-in (spec 002-app-sign-in); null before it.
			signIn: signInLib
				? {
						slugPrefix: signInLib.SIGN_IN_SLUG_PREFIX,
						maxGroups: signInLib.MAX_GROUPS,
						maxGroupName: signInLib.MAX_GROUP_NAME,
					}
				: null,
			postgres: Object.keys(rendered.tfvarsJson.postgres),
			// Spec 003-app-sources: the internal App's own port, null before
			// Apps chose one; and this file's own fixtures, by name.
			internalPort: hasPort ? INTERNAL_PORT : null,
			sourceFixtures: SOURCE_FIXTURES.map(([name]) => name),
		},
		null,
		2,
	),
);
