# Pilot fixtures

Sanitized, made-up files in the shape the S3 adapters expect. No customer data:
every name and email is invented (`acme.test`, `other.test`).

| File | Adapter |
|---|---|
| `invoices_2026-10.csv` | `generic_invoice_csv` (two invoices; quoted fields, `$1,290.00` amounts) |
| `claude_team_spend_2026-10.csv` | `claude_team_spend_csv` (BOM, CRLF, a title row above the header, blank vs zero cells) |
| `chatgpt_workspace_users_2026-10.csv` | `chatgpt_workspace_users_csv` (daily cadence) |
| `seat_inventory_2026-10.csv` | `seat_inventory_csv` |
| `seat_inventory_2026-10.xlsx` | `seat_inventory_csv` from a spreadsheet: shared and inline strings, Excel serial dates |

The provider layouts (Claude Team spend, ChatGPT workspace users) are our reading
of the vendor docs, not real exports. Check them against the pilot's first real
files and add a new schema version if they differ.

Regenerate the spreadsheet with `python3 make_xlsx_fixture.py seat_inventory_2026-10.xlsx`.
