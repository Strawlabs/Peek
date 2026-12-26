# Writes a minimal but real (deflate-compressed) .xlsx: shared strings, an
# inline string, numbers, and Excel serial dates, as Excel stores them.
import sys, zipfile
from xml.sax.saxutils import escape
out = sys.argv[1]
header = ["email","name","team","vendor","tool","plan","assigned_on","removed_on"]
rows = [
  ["alice@acme.test","Alice Example","Engineering","Anthropic","Claude Team","Team Standard",46266,None],
  ["bob@acme.test","Bob & Co","Engineering","Anthropic","Claude Team","Team Standard",46266,46315],
]
strings = []
def si(s):
  if s not in strings: strings.append(s)
  return strings.index(s)
def col(i): return chr(65+i)
xml_rows = []
for r, vals in enumerate([header]+rows, start=1):
  cells = []
  for c, v in enumerate(vals):
    ref = f"{col(c)}{r}"
    if v is None: continue
    if isinstance(v, int): cells.append(f'<c r="{ref}" s="1"><v>{v}</v></c>')
    elif r == 2 and c == 1: cells.append(f'<c r="{ref}" t="inlineStr"><is><t>{escape(v)}</t></is></c>')
    else: cells.append(f'<c r="{ref}" t="s"><v>{si(v)}</v></c>')
  xml_rows.append(f'<row r="{r}">{"".join(cells)}</row>')
sheet = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
  '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>' + "".join(xml_rows) + '</sheetData></worksheet>')
sst = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
  f'<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="{len(strings)}" uniqueCount="{len(strings)}">'
  + "".join(f'<si><t>{escape(s)}</t></si>' for s in strings) + '</sst>')
workbook = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
  '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
  '<workbookPr/><sheets><sheet name="Seats" sheetId="1" r:id="rId1"/></sheets></workbook>')
rels = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
  '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
  '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
  '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/></Relationships>')
ctypes = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
  '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
  '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>'
  '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
  '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
  '<Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/></Types>')
root_rels = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
  '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
  '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>')
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
  z.writestr("[Content_Types].xml", ctypes)
  z.writestr("_rels/.rels", root_rels)
  z.writestr("xl/workbook.xml", workbook)
  z.writestr("xl/_rels/workbook.xml.rels", rels)
  z.writestr("xl/worksheets/sheet1.xml", sheet)
  z.writestr("xl/sharedStrings.xml", sst)
