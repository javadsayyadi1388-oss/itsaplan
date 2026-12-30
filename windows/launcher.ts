// Itsaplan all-in-one Windows launcher. Runs under the bundled bun.exe.
// Starts: embedded PostgreSQL, a local S3-compatible file store, migrations,
// api, worker, bot and the Next.js web app; then opens the browser.
import { spawn, spawnSync, type ChildProcess } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, writeFileSync, rmSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const dataDir = process.env.ITSAPLAN_DATA || join(process.env.LOCALAPPDATA || root, 'Itsaplan');
const pgData = join(dataDir, 'postgres');
const storageDir = join(dataDir, 'storage');
const logsDir = join(dataDir, 'logs');
for (const d of [dataDir, storageDir, logsDir, join(dataDir, 'backups')]) mkdirSync(d, { recursive: true });

const PG_PORT = 55432, S3_PORT = 59000, API_PORT = 3000, WEB_PORT = 3001;
const exe = (p: string) => (process.platform === 'win32' ? `${p}.exe` : p);
const bun = join(root, 'runtime', exe('bun'));
const node = join(root, 'runtime', exe('node'));
const pgBin = join(root, 'postgres', 'bin');

// --- secrets (generated once, kept in the data dir, never in the install dir)
const secretsPath = join(dataDir, 'secrets.json');
let secrets: Record<string, string>;
if (existsSync(secretsPath)) secrets = JSON.parse(readFileSync(secretsPath, 'utf8'));
else {
  const gen = () => randomBytes(32).toString('base64');
  secrets = { BETTER_AUTH_SECRET: gen(), APP_ENCRYPTION_KEY: gen(), S3_ACCESS_KEY_ID: 'itsaplan', S3_SECRET_ACCESS_KEY: gen() };
  writeFileSync(secretsPath, JSON.stringify(secrets, null, 2), { mode: 0o600 });
}

const env: NodeJS.ProcessEnv = {
  ...process.env,
  NODE_ENV: 'production',
  PATH: `${pgBin};${process.env.PATH || ''}`,
  DATABASE_URL: `postgres://itsaplan@127.0.0.1:${PG_PORT}/itsaplan`,
  BETTER_AUTH_SECRET: secrets.BETTER_AUTH_SECRET,
  APP_ENCRYPTION_KEY: secrets.APP_ENCRYPTION_KEY,
  API_URL: `http://127.0.0.1:${API_PORT}`,
  APP_URL: `http://127.0.0.1:${WEB_PORT}`,
  API_PORT: String(API_PORT),
  S3_ENDPOINT: `http://127.0.0.1:${S3_PORT}`,
  S3_BUCKET: 'planner-attachments',
  S3_ACCESS_KEY_ID: secrets.S3_ACCESS_KEY_ID,
  S3_SECRET_ACCESS_KEY: secrets.S3_SECRET_ACCESS_KEY,
  S3_REGION: 'us-east-1',
  S3_FORCE_PATH_STYLE: 'true',
  BACKUP_DIR: join(dataDir, 'backups'),
  TELEMETRY_DISABLED: '1',
  DO_NOT_TRACK: '1',
  BUN_RUNTIME_TRANSPILER_CACHE_PATH: '0',
};

const children: ChildProcess[] = [];
function run(name: string, cmd: string, args: string[], extraEnv: NodeJS.ProcessEnv = {}, cwd = root) {
  console.log(`[itsaplan] starting ${name}...`);
  const child = spawn(cmd, args, { cwd, env: { ...env, ...extraEnv }, stdio: 'inherit', windowsHide: true });
  child.on('exit', (code) => { if (!shuttingDown) { console.error(`[itsaplan] ${name} exited (${code})`); shutdown(code ?? 1); } });
  children.push(child);
  return child;
}
async function waitHttp(url: string, label: string, tries = 90) {
  for (let i = 0; i < tries; i++) {
    try { const r = await fetch(url); if (r.status < 500) return; } catch {}
    await Bun.sleep(1000);
  }
  throw new Error(`${label} did not start: ${url}`);
}

// --- minimal S3-compatible store (path-style Put/Get/Head/Delete/List), files on disk
function s3Path(bucket: string, key: string) { return join(storageDir, bucket, ...key.split('/').filter((s) => s && s !== '..')); }
Bun.serve({
  port: S3_PORT, hostname: '127.0.0.1',
  async fetch(req) {
    const url = new URL(req.url);
    const parts = url.pathname.split('/').filter(Boolean).map(decodeURIComponent);
    const [bucket, ...rest] = parts; const key = rest.join('/');
    if (!bucket) return new Response('ok');
    if (req.method === 'PUT' && !key) { mkdirSync(join(storageDir, bucket), { recursive: true }); return new Response(null, { status: 200 }); }
    if (req.method === 'GET' && !key) { // ListObjectsV2 (minimal)
      const { readdirSync, statSync } = await import('node:fs');
      const base = join(storageDir, bucket); const keys: string[] = [];
      const walk = (d: string, p: string) => { if (!existsSync(d)) return; for (const e of readdirSync(d)) { if (e.endsWith('.meta.json')) continue; const f = join(d, e); if (statSync(f).isDirectory()) walk(f, `${p}${e}/`); else keys.push(`${p}${e}`); } };
      walk(base, '');
      const xml = `<?xml version="1.0" encoding="UTF-8"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>${bucket}</Name><IsTruncated>false</IsTruncated>${keys.map((k) => `<Contents><Key>${k}</Key></Contents>`).join('')}</ListBucketResult>`;
      return new Response(xml, { headers: { 'content-type': 'application/xml' } });
    }
    const file = s3Path(bucket, key); const meta = `${file}.meta.json`;
    if (req.method === 'PUT') {
      mkdirSync(dirname(file), { recursive: true });
      const body = Buffer.from(await req.arrayBuffer());
      writeFileSync(file, body);
      writeFileSync(meta, JSON.stringify({ contentType: req.headers.get('content-type') || 'application/octet-stream' }));
      return new Response(null, { headers: { etag: `"${createHash('md5').update(body).digest('hex')}"` } });
    }
    if (req.method === 'DELETE') { rmSync(file, { force: true }); rmSync(meta, { force: true }); return new Response(null, { status: 204 }); }
    if (!existsSync(file)) return new Response('<?xml version="1.0"?><Error><Code>NoSuchKey</Code></Error>', { status: 404, headers: { 'content-type': 'application/xml' } });
    const data = readFileSync(file);
    const ct = existsSync(meta) ? JSON.parse(readFileSync(meta, 'utf8')).contentType : 'application/octet-stream';
    const headers = { 'content-type': ct, 'content-length': String(data.length), etag: `"${createHash('md5').update(data).digest('hex')}"` };
    return new Response(req.method === 'HEAD' ? null : data, { headers });
  },
});
mkdirSync(join(storageDir, 'planner-attachments'), { recursive: true });

// --- PostgreSQL (embedded binaries, localhost only)
if (!existsSync(join(pgData, 'PG_VERSION'))) {
  console.log('[itsaplan] first run: initializing database...');
  const r = spawnSync(join(pgBin, exe('initdb')), ['-D', pgData, '-U', 'itsaplan', '--auth=trust', '-E', 'UTF8'], { stdio: 'inherit' });
  if (r.status !== 0) throw new Error('initdb failed');
}
run('postgres', join(pgBin, exe('postgres')), ['-D', pgData, '-p', String(PG_PORT), '-h', '127.0.0.1']);
for (let i = 0; ; i++) {
  const r = spawnSync(join(pgBin, exe('pg_isready')), ['-h', '127.0.0.1', '-p', String(PG_PORT), '-U', 'itsaplan']);
  if (r.status === 0) break;
  if (i > 60) throw new Error('postgres did not start');
  await Bun.sleep(1000);
}
if (!existsSync(join(dataDir, '.db-created'))) {
  spawnSync(join(pgBin, exe('createdb')), ['-h', '127.0.0.1', '-p', String(PG_PORT), '-U', 'itsaplan', 'itsaplan'], { stdio: 'inherit' });
  writeFileSync(join(dataDir, '.db-created'), '1');
}

console.log('[itsaplan] running migrations...');
const mig = spawnSync(bun, ['run', 'packages/db/src/migrate.ts'], { cwd: root, env, stdio: 'inherit' });
if (mig.status !== 0) throw new Error('migrations failed');

run('api', bun, ['run', 'apps/api/src/index.ts']);
run('worker', bun, ['run', 'apps/worker/src/index.ts']);
run('bot', bun, ['run', 'apps/bot/src/index.ts']);
run('web', node, [join(root, 'apps/web/server.js')], { PORT: String(WEB_PORT), HOSTNAME: '127.0.0.1', SERVICE_URL_API: `http://127.0.0.1:${API_PORT}` });

await waitHttp(`http://127.0.0.1:${WEB_PORT}/login`, 'web');
console.log(`[itsaplan] ready: http://127.0.0.1:${WEB_PORT}  (close this window to stop)`);
if (process.platform === 'win32' && !process.env.ITSAPLAN_NO_BROWSER)
  spawn('cmd', ['/c', 'start', '', `http://127.0.0.1:${WEB_PORT}`], { detached: true, stdio: 'ignore' });

let shuttingDown = false;
function shutdown(code = 0) {
  if (shuttingDown) return; shuttingDown = true;
  for (const c of children.reverse()) try { c.kill(); } catch {}
  spawnSync(join(pgBin, exe('pg_ctl')), ['-D', pgData, '-m', 'fast', 'stop'], { stdio: 'ignore' });
  process.exit(code);
}
process.on('SIGINT', () => shutdown(0));
process.on('SIGTERM', () => shutdown(0));
await new Promise(() => {}); // keep alive
