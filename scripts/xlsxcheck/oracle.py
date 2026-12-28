"""LibreOffice as the measure of what flatql does when cells move: the same workbook, changed by
LibreOffice, and as flatql wrote it, said cell by cell. For scripts/test_xlsx.lua.

    python3 oracle.py PROFILE BEFORE AFTER SHEET CHANGE...
        BEFORE with SHEET changed, against AFTER; prints what differs, exits 1 then
        CHANGE: a row's number, column:C, rename:NAME, remove (the sheet)

It needs LibreOffice's python bridge (python3-uno). No -I: uno is where the system has it.
"""

import os
import re
import subprocess
import sys
import time

import uno
from com.sun.star.beans import PropertyValue


def connect(profile):
    pipe = f"flatql{os.getpid()}"
    office = subprocess.Popen(
        ["soffice", f"-env:UserInstallation=file://{profile}", "--headless", "--norestore",
         f"--accept=pipe,name={pipe};urp;"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    local = uno.getComponentContext()
    resolver = local.ServiceManager.createInstanceWithContext(
        "com.sun.star.bridge.UnoUrlResolver", local)
    for _ in range(100):
        try:
            context = resolver.resolve(f"uno:pipe,name={pipe};urp;StarOffice.ComponentContext")
            return office, context.ServiceManager.createInstanceWithContext(
                "com.sun.star.frame.Desktop", context)
        except Exception:
            time.sleep(0.2)
    office.kill()
    sys.exit("LibreOffice does not answer")


def load(desktop, path):
    hidden = PropertyValue()
    hidden.Name, hidden.Value = "Hidden", True
    return desktop.loadComponentFromURL(uno.systemPathToFileUrl(os.path.abspath(path)),
                                        "_blank", 0, (hidden,))


def lost(f):
    """A reference that is gone: B#REF! or #REF!.B2 to LibreOffice, #REF! to Excel."""
    f = re.sub(r"#REF!\.[$A-Z0-9:]+", "#REF!", f)
    return re.sub(r"(\$?('([^']|'')+'|\w+)[.!])?(\$?[A-Z]{1,3})?\$?#ref!", "#REF!", f, flags=re.I)


def cells(ranges):
    return sorted({(r, c) for a in ranges for r in range(a.StartRow, a.EndRow + 1)
                   for c in range(a.StartColumn, a.EndColumn + 1)})


def area(a):
    return (a.Sheet, a.StartColumn, a.StartRow, a.EndColumn, a.EndRow)


def say(doc):
    doc.calculateAll()
    out = {}
    for i in range(doc.NamedRanges.Count):
        n = doc.NamedRanges.getByIndex(i)
        out[f"name {n.Name}"] = lost(n.Content)
    for i in range(doc.DatabaseRanges.Count):
        n = doc.DatabaseRanges.getByIndex(i)
        out[f"table {n.Name}"] = area(n.DataArea)
    for sheet in doc.Sheets:
        cursor = sheet.createCursor()
        cursor.gotoEndOfUsedArea(False)
        last = cursor.RangeAddress
        for r in range(last.EndRow + 1):
            out[f"{sheet.Name} height {r + 1}"] = sheet.Rows.getByIndex(r).Height
            for c in range(last.EndColumn + 1):
                cell = sheet.getCellByPosition(c, r)
                at = f"{sheet.Name} {chr(65 + c)}{r + 1}"
                if cell.Formula:
                    out[at] = (
                        lost(cell.Formula), "error" if cell.getError() else cell.String)
                v = cell.Validation
                if v.Type.value != "ANY":
                    out[at + " validation"] = v.Type.value  # (its formulas LibreOffice leaves)
                for k in range(cell.TextFields.Count if cell.Formula else 0):
                    out[at + " link"] = cell.TextFields.getByIndex(k).URL
        formats = sheet.ConditionalFormats
        listed = []
        for f in formats.ConditionalFormats:
            for k in range(f.Count):
                e = f.getByIndex(k)
                said = e.Formula1 if hasattr(e, "Formula1") else ""
                listed.append((cells(f.Range.RangeAddresses), lost(said)))
        out[f"{sheet.Name} formats"] = sorted(listed)
        out[f"{sheet.Name} notes"] = sorted(
            (a.Position.Row, a.Position.Column, a.String) for a in sheet.Annotations)
        out[f"{sheet.Name} print"] = [area(a) for a in sheet.PrintAreas]
        out[f"{sheet.Name} breaks"] = [b.Position for b in sheet.RowPageBreaks if b.ManualBreak]
        out[f"{sheet.Name} merged"] = sorted(
            area(x.RangeAddress) for x in (
                (lambda k: (k.collapseToMergedArea(), k)[1])(
                    sheet.createCursorByRange(sheet.getCellByPosition(c, r)))
                for r in range(last.EndRow + 1) for c in range(last.EndColumn + 1))
            if x.RangeAddress.StartRow != x.RangeAddress.EndRow
            or x.RangeAddress.StartColumn != x.RangeAddress.EndColumn)
        for i in range(sheet.Charts.Count):
            chart = sheet.Charts.getByIndex(i)
            out[f"{sheet.Name} chart {i}"] = [area(a) for a in chart.Ranges]
        for i in range(sheet.DrawPage.Count):
            shape = sheet.DrawPage.getByIndex(i)
            if shape.supportsService("com.sun.star.drawing.CaptionShape"):
                continue
            anchor = shape.Anchor
            if hasattr(anchor, "CellAddress"):
                out[f"{sheet.Name} shape {i}"] = (anchor.CellAddress.Row, anchor.CellAddress.Column)
    return out


def main():
    profile, before, after, name = sys.argv[1:5]
    changes = sys.argv[5:]
    rows = sorted((int(r) for r in changes if r.isdigit()), reverse=True)
    office, desktop = connect(os.path.abspath(profile))
    try:
        doc = load(desktop, before)
        for r in rows:
            doc.Sheets.getByName(name).Rows.removeByIndex(r - 1, 1)
        for change in changes:
            what, _, arg = change.partition(":")
            if what == "column":
                doc.Sheets.getByName(name).Columns.removeByIndex(ord(arg) - 65, 1)
            elif what == "rename":
                doc.Sheets.getByName(name).Name = arg
            elif what == "remove":
                doc.Sheets.removeByName(name)
        want = say(doc)
        doc.close(True)
        doc = load(desktop, after)
        got = say(doc)
        doc.close(True)
    finally:
        try:
            desktop.terminate()
        except Exception:
            pass
        office.wait(30)
    differs = 0
    for key in sorted(set(want) | set(got)):
        if want.get(key) != got.get(key):
            differs += 1
            print(f"{key}: LibreOffice {want.get(key)!r}, flatql {got.get(key)!r}")
    print(f"{len(want)} things compared, {differs} differ")
    sys.exit(1 if differs else 0)


main()
