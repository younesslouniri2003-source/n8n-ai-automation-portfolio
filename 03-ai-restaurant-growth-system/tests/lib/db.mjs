// Shared helpers for the database and end-to-end tests.
// Needs a local PostgreSQL (psql on PATH). Connection settings via env:
//   PGHOST (default /tmp), PGPORT (5432), PGADMINUSER (postgres), TEST_DB (restaurant)
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import pg from 'pg';

const here = path.dirname(fileURLToPath(import.meta.url));
export const DB_DIR = path.resolve(here, '../../database');
const HOST = process.env.PGHOST || '/tmp';
const PORT = Number(process.env.PGPORT || 5432);
const ADMIN = process.env.PGADMINUSER || 'postgres';
export const DB = process.env.TEST_DB || 'restaurant';
export const APP_PASSWORD = process.env.RG_N8N_PASSWORD || 'local-test-only';

export const STAFF = 'demo-staff-token-change-me';
export const MANAGER = 'demo-manager-token-change-me';

function psql(args) {
  return execFileSync('psql', ['-h', HOST, '-p', String(PORT), '-U', ADMIN, '-v', 'ON_ERROR_STOP=1', '-q', ...args], {
    encoding: 'utf8',
  });
}

/** Drops and recreates the database from the SQL files, and gives rg_n8n a local password. */
export function resetDatabase() {
  psql(['-d', 'postgres', '-c', `drop database if exists ${DB} with (force)`, '-c', `create database ${DB}`]);
  for (const f of ['01_schema.sql', '02_functions.sql', '03_analytics_and_roles.sql', '04_seed_demo.sql']) {
    psql(['-d', DB, '-f', path.join(DB_DIR, f)]);
  }
  psql(['-d', DB, '-c', `alter role rg_n8n with login password '${APP_PASSWORD}'`]);
}

export async function connect(asApp = true) {
  const client = new pg.Client({
    host: HOST,
    port: PORT,
    database: DB,
    user: asApp ? 'rg_n8n' : ADMIN,
    password: asApp ? APP_PASSWORD : undefined,
  });
  await client.connect();
  return client;
}

/** Calls rg.<fn>(jsonb) and returns the parsed result. */
export async function call(client, fn, payload = {}) {
  const { rows } = await client.query(`select rg.${fn}($1::jsonb) as r`, [JSON.stringify(payload)]);
  return rows[0].r;
}

/** Moves the application clock (settings.test_clock_offset_seconds) to N days from now. */
export async function setClockDays(admin, days) {
  await admin.query(`update rg.settings set value = to_jsonb($1::int) where key = 'test_clock_offset_seconds'`, [
    Math.round(days * 86400),
  ]);
}

export async function q(admin, sql, params = []) {
  const { rows } = await admin.query(sql, params);
  return rows;
}

export const uuid = () => crypto.randomUUID();
