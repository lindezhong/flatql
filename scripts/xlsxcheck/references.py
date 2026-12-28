"""A workbook with all that names cells of a sheet, by openpyxl: for scripts/test_xlsx.lua.

    python3 -I references.py FILE.xlsx

Sheet "It's data" has notes, formats by condition, validations, links, a filter, page breaks, a
print area, a chart and a picture; "other" and "calc" have formulas of it, names stand for its
cells; "tab" is an Excel table with a total.
"""

import io
import struct
import sys
import zlib

import openpyxl
from openpyxl.chart import BarChart, Reference
from openpyxl.comments import Comment
from openpyxl.drawing.image import Image
from openpyxl.formatting.rule import CellIsRule, FormulaRule
from openpyxl.styles import PatternFill
from openpyxl.workbook.defined_name import DefinedName
from openpyxl.worksheet.datavalidation import DataValidation
from openpyxl.worksheet.pagebreak import Break
from openpyxl.worksheet.table import Table


def png():
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    raw = b"".join(b"\0" + b"\xff\0\0" * 4 for _ in range(4))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 4, 4, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


book = openpyxl.Workbook()
s = book.active
s.title = "It's data"
s.append(["id", "n", "twice", "sum above", "note"])
for i in range(2, 12):
    s.append([i - 1, i * 10, f"=B{i}*2", f"=SUM(B$2:B{i})", f"n{i}"])
for r in (3, 5, 9):
    s.cell(r, 5).comment = Comment(f"on row {r}", "me")
yellow = PatternFill("solid", bgColor="FFFF00")
s.conditional_formatting.add("B2:B11", CellIsRule(operator="greaterThan", formula=["$B$4"],
                                                  fill=yellow))
s.conditional_formatting.add("A3:A3 A5:A6", FormulaRule(formula=["$B3>5"], fill=yellow))
s.conditional_formatting.add("A4", FormulaRule(formula=["$B4>5"], fill=yellow))
below = DataValidation(type="whole", operator="lessThan", formula1="$B$8")
below.add("B2:B11")
s.add_data_validation(below)
choice = DataValidation(type="list", formula1='"a,b"')
choice.add("E4")
s.add_data_validation(choice)
s["E6"].hyperlink = "https://example.com/a?b=1&c=2"
s["E4"].hyperlink = "https://example.com/gone"
s.auto_filter.ref = "A1:E11"
s.freeze_panes = "A2"
s.row_breaks.append(Break(id=5))
s.row_breaks.append(Break(id=9))
s.row_dimensions[9].height = 33
s.print_area = "A1:E11"
s.print_title_rows = "1:1"
chart = BarChart()
chart.add_data(Reference(s, min_col=2, min_row=1, max_row=11), titles_from_data=True)
chart.set_categories(Reference(s, min_col=1, min_row=2, max_row=11))
s.add_chart(chart, "H6")
s.add_image(Image(io.BytesIO(png())), "H10")

other = book.create_sheet("other")
other.append(["k", "v"])
other.append([2, "='It''s data'!B2"])
for i in range(3, 8):
    other.append([i, f"='It''s data'!B{i}+B2"])

calc = book.create_sheet("calc")
for at, formula in {
    "A1": "note",
    "C3": "=SUM('It''s data'!B2:B11)",
    "C4": "='It''s data'!B4",
    "C5": "=AVERAGE('It''s data'!B:B)",
    "C6": "=SUM(total)",
    "C7": "=INDEX('It''s data'!A2:E11,3,2)",
    "C8": "=SUM(other!B2:B3)",
    "A12": '=C3&"B4"',
    "E3": "=SUM(tab!B2:B6)",
    "E4": "=tab!B7",
}.items():
    calc[at] = formula
calc.merge_cells("A14:B15")
book.defined_names["total"] = DefinedName("total", attr_text="'It''s data'!$B$2:$B$11")
book.defined_names["one"] = DefinedName("one", attr_text="'It''s data'!$B$4")

t = book.create_sheet("tab")
t.append(["q", "w"])
for i in range(1, 6):
    t.append([i, i * i])
t["A7"], t["B7"] = "Total", "=SUM(B2:B6)"
t["A9"], t["B9"] = "under", "=B7"
table = Table(displayName="Tab", ref="A1:B7", totalsRowCount=1)
t.add_table(table)
table._initialise_columns()
for column, name in zip(table.tableColumns, ("q", "w")):
    column.name = name
table.autoFilter.ref = "A1:B6"
book.save(sys.argv[1])
