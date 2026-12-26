// A file is recognised by its contents, whatever source type was picked. When
// it is already loaded, describe that earlier load: the check against the
// picked type says nothing useful, and its errors would contradict "already
// loaded".

export interface LoadedManifest { source_kind: string; schema_version: string; row_count: number | null }

export function duplicateResult(loaded: LoadedManifest | null, fileName: string) {
  return {
    status: 'duplicate' as const,
    file_name: fileName,
    loaded_as: loaded?.source_kind ?? null,
    schema_version: loaded?.schema_version,
    row_count: loaded?.row_count ?? undefined,
    errors: [],
    warnings: [],
  };
}
