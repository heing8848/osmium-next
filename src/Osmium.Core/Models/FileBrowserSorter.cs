namespace Osmium.Core.Models;

public enum FileSortColumn
{
    Name = 0,
    Modified = 1,
    Type = 2,
    Size = 3
}

public readonly record struct FileSortState(FileSortColumn Column, bool Ascending)
{
    public static FileSortState Default => new(FileSortColumn.Name, Ascending: true);

    public FileSortState Toggle(FileSortColumn clicked)
    {
        if (clicked == Column)
        {
            return new FileSortState(Column, !Ascending);
        }

        return new FileSortState(clicked, Ascending: true);
    }
}

public interface ISortableFileEntry
{
    string Name { get; }
    bool IsDirectory { get; }
    bool IsDrive { get; }
    long SizeBytes { get; }
    long ModifiedUtcMs { get; }
    string TypeLabel { get; }
}

public static class FileBrowserSorter
{
    /// <summary>
    /// Windows Explorer natural case-insensitive comparison: compares embedded non-negative
    /// integer runs numerically (e.g. "file2.txt" &lt; "file10.txt") and text case-insensitively.
    /// </summary>
    public static int CompareNatural(string? a, string? b)
    {
        a ??= string.Empty;
        b ??= string.Empty;
        int ia = 0, ib = 0;
        int la = a.Length, lb = b.Length;

        while (ia < la && ib < lb)
        {
            char ca = a[ia];
            char cb = b[ib];
            bool da = char.IsAsciiDigit(ca);
            bool db = char.IsAsciiDigit(cb);

            if (da && db)
            {
                int startA = ia;
                while (ia < la && a[ia] == '0') ia++;
                int numStartA = ia;
                while (ia < la && char.IsAsciiDigit(a[ia])) ia++;

                int startB = ib;
                while (ib < lb && b[ib] == '0') ib++;
                int numStartB = ib;
                while (ib < lb && char.IsAsciiDigit(b[ib])) ib++;

                int lenA = ia - numStartA;
                int lenB = ib - numStartB;
                if (lenA != lenB) return lenA.CompareTo(lenB);

                for (int k = 0; k < lenA; k++)
                {
                    int diff = a[numStartA + k].CompareTo(b[numStartB + k]);
                    if (diff != 0) return diff;
                }

                // Equal numeric value: prefer fewer leading zeros deterministically
                int totalLenA = ia - startA;
                int totalLenB = ib - startB;
                if (totalLenA != totalLenB) return totalLenA.CompareTo(totalLenB);
                continue;
            }

            char uca = char.ToUpperInvariant(ca);
            char ucb = char.ToUpperInvariant(cb);
            if (uca != ucb) return uca.CompareTo(ucb);
            ia++;
            ib++;
        }

        if (ia < la) return 1;
        if (ib < lb) return -1;
        return string.Compare(a, b, StringComparison.Ordinal);
    }

    /// <summary>
    /// Sorts file entries like Windows File Explorer: drives first, then directories, then files.
    /// Within each group, sorts by <paramref name="state"/> (1st click ascending, 2nd click descending)
    /// with deterministic natural Name tie-breaking.
    /// </summary>
    public static List<T> Sort<T>(IEnumerable<T> entries, FileSortState state) where T : ISortableFileEntry
    {
        var list = entries.ToList();
        list.Sort((x, y) => CompareEntries(x, y, state));
        return list;
    }

    public static int CompareEntries<T>(T x, T y, FileSortState state) where T : ISortableFileEntry
    {
        int groupX = x.IsDrive ? 0 : (x.IsDirectory ? 1 : 2);
        int groupY = y.IsDrive ? 0 : (y.IsDirectory ? 1 : 2);
        if (groupX != groupY) return groupX.CompareTo(groupY);

        int cmp = state.Column switch
        {
            FileSortColumn.Name => CompareNatural(x.Name, y.Name),
            FileSortColumn.Modified => x.ModifiedUtcMs.CompareTo(y.ModifiedUtcMs),
            FileSortColumn.Type => CompareNatural(x.TypeLabel, y.TypeLabel),
            FileSortColumn.Size => x.SizeBytes.CompareTo(y.SizeBytes),
            _ => CompareNatural(x.Name, y.Name)
        };

        if (cmp == 0 && state.Column != FileSortColumn.Name)
        {
            int tie = CompareNatural(x.Name, y.Name);
            return state.Ascending ? tie : -tie;
        }

        return state.Ascending ? cmp : -cmp;
    }
}

public readonly record struct WindowPixelRect(int X, int Y, int Width, int Height);

public static class FileBrowserWindowSizing
{
    public const int TargetLogicalWidth = 1280;
    public const int TargetLogicalHeight = 800;
    public const int MinLogicalWidth = 900;
    public const int MinLogicalHeight = 580;

    /// <summary>
    /// Computes DPI-scaled physical pixel bounds for <see cref="FileTransferWindow"/>,
    /// centered within the display work area and guaranteed never to crush the dual file panes.
    /// </summary>
    public static WindowPixelRect ComputeInitialBounds(
        uint dpi,
        int workAreaX,
        int workAreaY,
        int workAreaWidth,
        int workAreaHeight)
    {
        double scale = dpi >= 96 ? dpi / 96.0 : 1.0;
        int desiredW = (int)Math.Round(TargetLogicalWidth * scale);
        int desiredH = (int)Math.Round(TargetLogicalHeight * scale);
        int minW = (int)Math.Round(MinLogicalWidth * scale);
        int minH = (int)Math.Round(MinLogicalHeight * scale);

        int safeWorkW = Math.Max(640, workAreaWidth);
        int safeWorkH = Math.Max(480, workAreaHeight);

        int maxW = Math.Max(640, Math.Min((int)Math.Round(safeWorkW * 0.90), safeWorkW - 24));
        int maxH = Math.Max(480, Math.Min((int)Math.Round(safeWorkH * 0.88), safeWorkH - 24));

        int width = Math.Clamp(desiredW, Math.Min(minW, maxW), maxW);
        int height = Math.Clamp(desiredH, Math.Min(minH, maxH), maxH);

        int x = workAreaX + Math.Max(0, (safeWorkW - width) / 2);
        int y = workAreaY + Math.Max(0, (safeWorkH - height) / 2);
        return new WindowPixelRect(x, y, width, height);
    }
}
