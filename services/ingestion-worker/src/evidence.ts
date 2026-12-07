// Where the worker keeps evidence (the raw API rows of each sync).
// Production: a Cloud Storage bucket in the same region, written only by the
// worker's service account. Development: a local folder.
// Paths start with the org id, like the edge functions' Supabase Storage
// paths; raw_manifest.storage_backend records which store holds them.

export interface EvidenceStore {
  backend: 'gcs' | 'local';
  /** Writes once; writing the same path again is not an error. */
  put(path: string, bytes: Uint8Array): Promise<void>;
}

const SAFE_PATH = /^[A-Za-z0-9_-]+(\/[A-Za-z0-9_.:-]+)+\.json$/;

export function checkPath(path: string): void {
  if (!SAFE_PATH.test(path) || path.split('/').some((p) => p === '..' || p === '.')) {
    throw new Error('unsafe evidence path');
  }
}

/** Cloud Storage JSON API, simple upload, only if the object does not exist yet. */
export function gcsEvidenceStore(bucket: string, accessToken: () => Promise<string>, fetchImpl: typeof fetch = fetch): EvidenceStore {
  return {
    backend: 'gcs',
    async put(path, bytes) {
      checkPath(path);
      const url = `https://storage.googleapis.com/upload/storage/v1/b/${encodeURIComponent(bucket)}/o`
        + `?uploadType=media&ifGenerationMatch=0&name=${encodeURIComponent(path)}`;
      const res = await fetchImpl(url, {
        method: 'POST',
        headers: { Authorization: `Bearer ${await accessToken()}`, 'Content-Type': 'application/json' },
        body: bytes as BodyInit,
      });
      // 412: the object already exists (same content hash in the name).
      if (res.ok || res.status === 412) return;
      throw new Error(`Cloud Storage returned ${res.status}`);
    },
  };
}

/** A local folder; `writeFile` is Deno.writeFile or node:fs/promises.writeFile. */
export function localEvidenceStore(
  root: string,
  fs: { mkdir(p: string, o: { recursive: boolean }): Promise<unknown>; writeFile(p: string, d: Uint8Array, o: { createNew: boolean }): Promise<void> },
): EvidenceStore {
  return {
    backend: 'local',
    async put(path, bytes) {
      checkPath(path);
      const full = `${root.replace(/\/$/, '')}/${path}`;
      await fs.mkdir(full.slice(0, full.lastIndexOf('/')), { recursive: true });
      try {
        await fs.writeFile(full, bytes, { createNew: true });
      } catch (e) {
        if ((e as { name?: string; code?: string }).name === 'AlreadyExists' || (e as { code?: string }).code === 'EEXIST') return;
        throw e;
      }
    },
  };
}
