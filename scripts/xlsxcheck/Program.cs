// Whether workbooks are what Excel's file format says, by Microsoft's Open XML SDK: a line
// "ok FILE" or "bad FILE" for each argument, and under a bad one a line for each error, two
// spaces before it. The exit code is 1 when one is bad.
using DocumentFormat.OpenXml;
using DocumentFormat.OpenXml.Packaging;
using DocumentFormat.OpenXml.Validation;

var bad = 0;
foreach (var path in args)
{
    var errors = new List<string>();
    try
    {
        using var doc = SpreadsheetDocument.Open(path, false);
        foreach (var e in new OpenXmlValidator(FileFormatVersions.Microsoft365).Validate(doc))
        {
            errors.Add($"{e.Part?.Uri} {e.Path?.XPath}: {e.Description}".ReplaceLineEndings(" "));
        }
    }
    catch (Exception e)
    {
        errors.Add($"cannot open: {e.Message}".ReplaceLineEndings(" "));
    }
    Console.WriteLine($"{(errors.Count == 0 ? "ok" : "bad")} {path}");
    foreach (var e in errors)
    {
        Console.WriteLine($"  {e}");
    }
    if (errors.Count > 0)
    {
        bad = 1;
    }
}
return bad;
