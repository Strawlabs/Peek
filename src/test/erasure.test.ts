// @vitest-environment node
import { describe, expect, it } from 'vitest';
import {
  ErasureError, certificate, erasePerson, localTombKey, replayLedger, subjectHmacs,
  type Completion, type ErasureDb, type Ledger, type Tombstone,
} from '../../supabase/functions/_shared/erasure';
import { storageLedger } from '../../supabase/functions/_shared/erasurePorts';

const SECRET = btoa(String.fromCharCode(...new Uint8Array(32).map((_, i) => i + 1)));

function memoryLedger(fail = false): Ledger & { log: string[]; files: Map<string, unknown> } {
  const files = new Map<string, unknown>();
  const log: string[] = [];
  const put = (k: string, v: unknown) => {
    if (fail) throw new Error('down');
    if (files.has(k)) throw new Error('exists');
    files.set(k, v); log.push(k);
  };
  return {
    files, log,
    async putTombstone(t) { put(`${t.org_id}/${t.tombstone_id}.tombstone`, t); },
    async putCompletion(c) { put(`${c.org_id}/${c.tombstone_id}.completed`, c); },
    async tombstones(org) { return [...files.entries()].filter(([k]) => k.startsWith(`${org}/`) && k.endsWith('.tombstone')).map(([, v]) => v as Tombstone); },
  };
}

// A database of people and identifiers; erase() removes the person.
function fakeDb(people: Record<string, string[]>, log: string[] = [], failErase = false): ErasureDb & { people: Record<string, string[]>; calls: unknown[] } {
  const calls: unknown[] = [];
  return {
    people, calls,
    async identifiers(_org, personId) {
      return Object.entries(people).filter(([p]) => personId === null || p === personId)
        .flatMap(([p, ids]) => ids.map((identifier) => ({ person_id: p, identifier })));
    },
    async erase(a) {
      log.push(`erase:${a.personId}`);
      calls.push(a);
      if (failErase) throw new Error('erasure incomplete');
      delete people[a.personId];
      return { counts: { principals: 1 }, completed_at: '2026-12-01T10:00:00.000Z' };
    },
  };
}

describe('keyed hashes', () => {
  it('are per tenant, deterministic, and never the identifier', async () => {
    const key = await localTombKey(SECRET);
    const a = await subjectHmacs(key, 'org_a', ['email:pat@rs.test', 'email:pat@rs.test']);
    expect(a).toHaveLength(1);
    expect(a[0]).toMatch(/^[0-9a-f]{64}$/);
    expect(await subjectHmacs(key, 'org_a', ['email:pat@rs.test'])).toEqual(a);
    expect(await subjectHmacs(key, 'org_b', ['email:pat@rs.test'])).not.toEqual(a);
    expect(await subjectHmacs(await localTombKey(btoa('x'.repeat(32))), 'org_a', ['email:pat@rs.test'])).not.toEqual(a);
  });
  it('refuse a short local key', async () => {
    await expect(localTombKey(btoa('short'))).rejects.toBeInstanceOf(ErasureError);
  });
});

describe('erasing a person', () => {
  it('writes the tombstone before erasing, then the completion, and certifies', async () => {
    const log: string[] = [];
    const ledger = memoryLedger();
    const db = fakeDb({ p1: ['email:pat@rs.test', 'anthropic_user:user_01'] }, log);
    const origPut = ledger.putTombstone;
    ledger.putTombstone = async (t) => { log.push('tombstone'); return origPut(t); };
    const cert = await erasePerson({ db, key: await localTombKey(SECRET), ledger, now: () => new Date('2026-12-01T09:00:00Z'), newId: () => 't-1' },
      { orgId: 'org_a', personId: 'p1', requestedBy: 'u-1', controllerRef: 'DSAR-42' });
    expect(log).toEqual(['tombstone', 'erase:p1']);
    expect(ledger.log).toEqual(['org_a/t-1.tombstone', 'org_a/t-1.completed']);
    const t = ledger.files.get('org_a/t-1.tombstone') as Tombstone;
    expect(t.subject_hmacs).toHaveLength(2);
    expect(JSON.stringify(t)).not.toMatch(/pat@|user_01|p1/);
    expect(cert).toMatchObject({ tombstone_id: 't-1', controller_ref: 'DSAR-42', requested_at: '2026-12-01T09:00:00.000Z',
      completed_at: '2026-12-01T10:00:00.000Z', backups_expire_by: '2027-01-05T10:00:00.000Z', counts: { principals: 1 } });
    expect(cert.not_covered.join(' ')).toContain('Raw evidence objects');
  });
  it('erases nothing if the tombstone cannot be written', async () => {
    const db = fakeDb({ p1: ['email:pat@rs.test'] });
    await expect(erasePerson({ db, key: await localTombKey(SECRET), ledger: memoryLedger(true) },
      { orgId: 'org_a', personId: 'p1', requestedBy: null, controllerRef: null })).rejects.toMatchObject({ code: 'ledger' });
    expect(db.calls).toHaveLength(0);
  });
  it('keeps the tombstone when the database refuses, so a replay finishes it', async () => {
    const ledger = memoryLedger();
    await expect(erasePerson({ db: fakeDb({ p1: ['email:pat@rs.test'] }, [], true), key: await localTombKey(SECRET), ledger, newId: () => 't-2' },
      { orgId: 'org_a', personId: 'p1', requestedBy: null, controllerRef: null })).rejects.toMatchObject({ code: 'erase' });
    expect(ledger.log).toEqual(['org_a/t-2.tombstone']);
  });
  it('refuses a person with no identifier to hash', async () => {
    await expect(erasePerson({ db: fakeDb({ p1: [] }), key: await localTombKey(SECRET), ledger: memoryLedger() },
      { orgId: 'org_a', personId: 'p1', requestedBy: null, controllerRef: null })).rejects.toMatchObject({ code: 'no_identifiers' });
  });
});

describe('restore replay', () => {
  it('finds the erased person again in a restored database, by keyed hash, under a new id', async () => {
    const key = await localTombKey(SECRET);
    const ledger = memoryLedger();
    await erasePerson({ db: fakeDb({ p1: ['email:pat@rs.test'] }), key, ledger, newId: () => 't-3' },
      { orgId: 'org_a', personId: 'p1', requestedBy: null, controllerRef: 'DSAR-7' });
    // The restore brings Pat back, re-created under another id, next to Sam.
    const restored = fakeDb({ p9: ['email:pat@rs.test'], p2: ['email:sam@rs.test'] });
    const r = await replayLedger({ db: restored, key, ledger }, 'org_a');
    expect(r).toEqual({ tombstones: 1, matched: [{ person_id: 'p9', tombstone_id: 't-3' }], clean: true });
    expect(restored.calls).toEqual([expect.objectContaining({ personId: 'p9', tombstoneId: 't-3', replay: true, controllerRef: 'DSAR-7' })]);
    expect(Object.keys(restored.people)).toEqual(['p2']);
  });
  it('is not clean while a match remains', async () => {
    const key = await localTombKey(SECRET);
    const ledger = memoryLedger();
    await ledger.putTombstone({ tombstone_id: 't-4', org_id: 'org_a', subject_hmacs: await subjectHmacs(key, 'org_a', ['email:pat@rs.test']),
      requested_at: '2026-12-01T00:00:00Z', scope: 'person', controller_ref: null });
    const stuck = fakeDb({ p9: ['email:pat@rs.test'] }, [], true);
    await expect(replayLedger({ db: stuck, key, ledger }, 'org_a')).rejects.toThrow('erasure incomplete');
  });
});

describe('certificate and storage ledger', () => {
  it('dates the backup expiry from completion', () => {
    const t: Tombstone = { tombstone_id: 't', org_id: 'o', subject_hmacs: [], requested_at: '2026-12-01T00:00:00Z', scope: 'person', controller_ref: null };
    const c: Completion = { tombstone_id: 't', org_id: 'o', completed_at: '2026-12-31T00:00:00.000Z', counts: {} };
    expect(certificate(t, c).backups_expire_by).toBe('2027-02-04T00:00:00.000Z');
  });
  it('the storage ledger never overwrites and refuses unsafe paths', async () => {
    const uploads: Array<[string, boolean]> = [];
    const client = { rpc: async () => ({ data: null, error: null }), storage: { from: () => ({
      upload: async (path: string, _b: unknown, o: { upsert: boolean }) => { uploads.push([path, o.upsert]); return { error: null }; },
      list: async () => ({ data: [], error: null }), download: async () => ({ data: null, error: null }) }) } };
    const l = storageLedger(client, 'b');
    await l.putTombstone({ tombstone_id: 't-1', org_id: 'org_a', subject_hmacs: [], requested_at: '', scope: 'person', controller_ref: null });
    expect(uploads).toEqual([['org_a/t-1.tombstone.json', false]]);
    await expect(l.putTombstone({ tombstone_id: '../x', org_id: 'org_a', subject_hmacs: [], requested_at: '', scope: 'person', controller_ref: null }))
      .rejects.toThrow('unsafe');
  });
});
