"""What openpyxl reads of workbooks, as text, for scripts/test_xlsx.lua.

    python3 -I read.py FILE...     each sheet, each cell with a value: its reference, type,
                                   value, number format and note; merged cells, defined names
    python3 -I read.py --sample GOOD BAD
                                   write a workbook, and one that is not valid
"""

import re
import sys
import zipfile

import openpyxl
from openpyxl.comments import Comment


def show(path):
    print("file", path)
    book = openpyxl.load_workbook(path)
    for name, defined in sorted(book.defined_names.items()):
        print("name", name, defined.attr_text)
    for sheet in book.worksheets:
        print("sheet", sheet.title, sheet.dimensions)
        for area in sorted(str(r) for r in sheet.merged_cells.ranges):
            print("merged", area)
        for row in sheet.iter_rows():
            for cell in row:
                if cell.value is None and cell.comment is None:
                    continue
                line = f"{cell.coordinate} {cell.data_type} {cell.value!r} [{cell.number_format}]"
                if cell.comment is not None:
                    line += f" note {cell.comment.text!r}"
                print(line)


FONT = '<font><sz val="11"/><name val="Calibri"/></font>'


def rewrite(source, target, part, change):
    """A copy of a workbook with one of its parts changed."""
    with zipfile.ZipFile(source) as src, zipfile.ZipFile(target, "w") as dst:
        for item in src.infolist():
            data = src.read(item)
            if item.filename == part:
                data = change(data.decode())
            dst.writestr(item, data)


def sample(good, bad):
    book = openpyxl.Workbook()
    sheet = book.active
    sheet["A1"], sheet["A2"], sheet["A3"] = "amount", 12.5, 8
    sheet["A4"] = "=SUM(A2:A3)"
    sheet["A1"].comment = Comment("decimal(8,2)", "flatql")
    book.save(bad)
    # openpyxl's own fonts have their parts in an order the format does not allow.
    rewrite(bad, good, "xl/styles.xml", lambda s: re.sub(r"<font>.*?</font>", FONT, s, flags=re.S))
    # The rows moved to the end of the sheet: the order of its parts is fixed.
    rows = re.compile(r"<sheetData>.*</sheetData>", re.S)
    rewrite(
        good,
        bad,
        "xl/worksheets/sheet1.xml",
        lambda s: rows.sub("", s).replace("</worksheet>", rows.search(s).group(0) + "</worksheet>"),
    )


if sys.argv[1] == "--sample":
    sample(sys.argv[2], sys.argv[3])
else:
    for arg in sys.argv[1:]:
        show(arg)
