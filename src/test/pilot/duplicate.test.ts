import { describe, expect, it } from 'vitest';
import { duplicateResult } from '../../../supabase/functions/_shared/pilot/duplicate';

describe('an upload that is already loaded', () => {
  it('describes the earlier load and carries no errors from the type picked now', () => {
    expect(duplicateResult({ source_kind: 'claude_team_spend_csv', schema_version: 'claude_team_spend.v1', row_count: 5 }, 'spend.csv')).toEqual({
      status: 'duplicate', file_name: 'spend.csv', loaded_as: 'claude_team_spend_csv',
      schema_version: 'claude_team_spend.v1', row_count: 5, errors: [], warnings: [],
    });
  });
  it('still says duplicate when the earlier load cannot be read', () => {
    expect(duplicateResult(null, 'spend.csv')).toMatchObject({ status: 'duplicate', loaded_as: null, errors: [] });
  });
});
