// W5.2: person erasure outside the database (v3.2 C5, v3.2.1 §3.2).
//
//   1. the caller is checked (an owner of the org: erasure_authorize);
//   2. the person's identifiers are read (erasure_identifiers) and HMAC'd
//      with the tenant's k_tomb; the identifiers themselves go nowhere else;
//   3. the tombstone is written to the ledger FIRST (write-once, outside the
//      database backups), so a failure afterwards can be replayed;
//   4. person_erase does the database part in one transaction;
//   5. a completion record goes to the ledger and a certificate is returned.
//
// Restore replay (W5.3) reads the ledger, HMACs every identifier in the
// restored database and erases each match again.
//
// k_tomb and the ledger are ports. Production needs a KMS HMAC key per
// tenant and an object-lock bucket in the cell's region: neither exists yet
// (no cloud region chosen). The local implementations below refuse to run
// unless explicitly allowed.

export interface Tombstone {
  tombstone_id: string;
  org_id: string;
  subject_hmacs: string[];
  requested_at: string;
  scope: 'person';
  controller_ref: string | null;
}
export interface Completion { tombstone_id: string; org_id: string; completed_at: string; counts: Record<string, number> }

export interface TombKey { hmacHex(orgId: string, message: string): Promise<string> }
export interface Ledger {
  /** Write-once: refuses to overwrite. */
  putTombstone(t: Tombstone): Promise<void>;
  putCompletion(c: Completion): Promise<void>;
  tombstones(orgId: string): Promise<Tombstone[]>;
}
export interface ErasureDb {
  identifiers(orgId: string, personId: string | null): Promise<Array<{ person_id: string; identifier: string }>>;
  erase(args: { orgId: string; personId: string; tombstoneId: string; hmacs: string[]; requestedAt: string;
    requestedBy: string | null; controllerRef: string | null; replay: boolean }): Promise<{ counts: Record<string, number>; completed_at: string }>;
}

export type ErasureErrorCode = 'not_enabled' | 'no_identifiers' | 'ledger' | 'erase';
export class ErasureError extends Error {
  readonly code: ErasureErrorCode;
  constructor(code: ErasureErrorCode, message: string) {
    super(message);
    this.code = code;
  }
}

const hex = (b: ArrayBuffer) => [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, '0')).join('');

/**
 * Local k_tomb: HMAC(secret, "k_tomb:" + org) as the per-tenant key. Only
 * for development; production keys live in KMS and never leave it.
 */
export async function localTombKey(secretBase64: string): Promise<TombKey> {
  const raw = Uint8Array.from(atob(secretBase64), (c) => c.charCodeAt(0));
  if (raw.length < 32) throw new ErasureError('not_enabled', 'the local tombstone key must be at least 32 bytes');
  const root = await crypto.subtle.importKey('raw', raw, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const perOrg = new Map<string, CryptoKey>();
  return {
    async hmacHex(orgId, message) {
      let key = perOrg.get(orgId);
      if (!key) {
        const derived = await crypto.subtle.sign('HMAC', root, new TextEncoder().encode(`k_tomb:${orgId}`));
        key = await crypto.subtle.importKey('raw', derived, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
        perOrg.set(orgId, key);
      }
      return hex(await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(message)));
    },
  };
}

export async function subjectHmacs(key: TombKey, orgId: string, identifiers: string[]): Promise<string[]> {
  const out = await Promise.all([...new Set(identifiers)].map((i) => key.hmacHex(orgId, i)));
  return [...new Set(out)].sort();
}

export const BACKUP_RETENTION_DAYS = 35;

export interface Certificate {
  kind: 'peek.person_erasure_certificate.v1';
  tombstone_id: string;
  org_id: string;
  controller_ref: string | null;
  requested_at: string;
  completed_at: string;
  covered: string[];
  not_covered: string[];
  backups_expire_by: string;
  counts: Record<string, number>;
}

const COVERED = [
  'Person record deleted; the person\'s principals keep no subject and belong to the erased_person bucket',
  'Bindings, allocations, cost assignments and seats re-keyed to erased_person (totals unchanged)',
  'Identifiers removed from provider members, group memberships, compliance activity, consumption, charges and reconciliations',
  'FinOps snapshot person detail merged into erased_person; pilot snapshots redacted',
  'A scan of every organization table found none of the person\'s identifiers',
  'Keyed hashes kept for suppression and restore replay (pseudonymised; while the instruction stands)',
];
const NOT_COVERED = [
  'Raw evidence objects (uploaded files, provider payloads) are not redacted: pending the redact vs legal-hold decision',
  'The person\'s former principal UUIDs remain on cost facts (now unlinked from any identifier): pending the ledger re-key decision',
  'Re-ingestion is not yet suppressed in the ingestion adapters',
  'Audit trail entries are hash-chained and are not changed',
  'Database backups hold the person until they expire; any restore replays the ledger first',
];

export function certificate(t: Tombstone, c: Completion): Certificate {
  const expires = new Date(Date.parse(c.completed_at) + BACKUP_RETENTION_DAYS * 86_400_000).toISOString();
  return {
    kind: 'peek.person_erasure_certificate.v1', tombstone_id: t.tombstone_id, org_id: t.org_id, controller_ref: t.controller_ref,
    requested_at: t.requested_at, completed_at: c.completed_at, covered: COVERED, not_covered: NOT_COVERED,
    backups_expire_by: expires, counts: c.counts,
  };
}

/** Erase one person. The tombstone is in the ledger before anything is erased. */
export async function erasePerson(
  deps: { db: ErasureDb; key: TombKey; ledger: Ledger; now?: () => Date; newId?: () => string },
  req: { orgId: string; personId: string; requestedBy: string | null; controllerRef: string | null },
): Promise<Certificate> {
  const now = deps.now ?? (() => new Date());
  const ids = (await deps.db.identifiers(req.orgId, req.personId)).map((r) => r.identifier);
  if (ids.length === 0) {
    // v3.2.1 §3.2: every person must carry an identifier that can be hashed,
    // or a restore could not find them again.
    throw new ErasureError('no_identifiers', 'this person has no identifier that can be hashed, so the erasure could not be replayed after a restore');
  }
  const tombstone: Tombstone = {
    tombstone_id: (deps.newId ?? (() => crypto.randomUUID()))(), org_id: req.orgId,
    subject_hmacs: await subjectHmacs(deps.key, req.orgId, ids), requested_at: now().toISOString(), scope: 'person',
    controller_ref: req.controllerRef,
  };
  try {
    await deps.ledger.putTombstone(tombstone);
  } catch {
    throw new ErasureError('ledger', 'could not write the tombstone; nothing was erased');
  }
  let done: { counts: Record<string, number>; completed_at: string };
  try {
    done = await deps.db.erase({ orgId: req.orgId, personId: req.personId, tombstoneId: tombstone.tombstone_id, hmacs: tombstone.subject_hmacs,
      requestedAt: tombstone.requested_at, requestedBy: req.requestedBy, controllerRef: req.controllerRef, replay: false });
  } catch (e) {
    // The tombstone stays: the next replay (or a retry) completes the erasure.
    throw new ErasureError('erase', `the tombstone ${tombstone.tombstone_id} is recorded but the erasure failed: ${(e as Error).message}`);
  }
  const completion: Completion = { tombstone_id: tombstone.tombstone_id, org_id: req.orgId, completed_at: done.completed_at, counts: done.counts };
  await deps.ledger.putCompletion(completion);
  return certificate(tombstone, completion);
}

/**
 * Restore replay: erase again every person in the (restored) database whose
 * identifiers match a tombstone. Returns what it did; `clean` is the gate.
 */
export async function replayLedger(
  deps: { db: ErasureDb; key: TombKey; ledger: Ledger },
  orgId: string,
): Promise<{ tombstones: number; matched: Array<{ person_id: string; tombstone_id: string }>; clean: boolean }> {
  const tombstones = await deps.ledger.tombstones(orgId);
  const byHmac = new Map<string, Tombstone>();
  for (const t of tombstones) for (const h of t.subject_hmacs) byHmac.set(h, t);
  const matched = new Map<string, Tombstone>();
  for (const row of await deps.db.identifiers(orgId, null)) {
    const t = byHmac.get(await deps.key.hmacHex(orgId, row.identifier));
    if (t && !matched.has(row.person_id)) matched.set(row.person_id, t);
  }
  for (const [personId, t] of matched) {
    await deps.db.erase({ orgId, personId, tombstoneId: t.tombstone_id, hmacs: t.subject_hmacs, requestedAt: t.requested_at,
      requestedBy: null, controllerRef: t.controller_ref, replay: true });
  }
  // Clean only if nothing matches any more.
  let left = 0;
  for (const row of await deps.db.identifiers(orgId, null)) if (byHmac.has(await deps.key.hmacHex(orgId, row.identifier))) left += 1;
  return { tombstones: tombstones.length, matched: [...matched].map(([person_id, t]) => ({ person_id, tombstone_id: t.tombstone_id })), clean: left === 0 };
}
