using System.Collections.ObjectModel;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace DevWS.Editor;

public sealed class CaptureWindowFact
{
    public string Hwnd { get; init; } = "";
    public int Pid { get; init; }
    public string Title { get; init; } = "";
    public string ClassName { get; init; } = "";
    public RectInfo? Rect { get; init; }
    public int MonitorIndex { get; init; } = -1;
    public string MonitorLabel { get; init; } = "";
    public string Placement { get; init; } = "";
    public string OwnerKey { get; init; } = "";
    public string OwnerError { get; init; } = "";

    public static CaptureWindowFact Parse(JsonElement element)
    {
        return new CaptureWindowFact
        {
            Hwnd = JsonText.String(element, "hwnd"),
            Pid = JsonText.Int(element, "pid"),
            Title = JsonText.String(element, "title"),
            ClassName = JsonText.String(element, "className"),
            Rect = JsonText.Rect(element, "rect"),
            MonitorIndex = JsonText.Int(element, "monitorIndex"),
            MonitorLabel = JsonText.String(element, "monitorLabel"),
            Placement = JsonText.String(element, "placement"),
            OwnerKey = JsonText.String(element, "ownerKey"),
            OwnerError = JsonText.String(element, "ownerError")
        };
    }
}

public sealed class CaptureExistingItem
{
    public string SetId { get; init; } = "";
    public string ItemId { get; init; } = "";
    public string WindowHandling { get; init; } = "single";
    public string InstanceMode { get; init; } = "";

    public string Display => $"{SetId}/{ItemId}";
}

public sealed class CaptureApplicationRow : ObservableObject
{
    private bool _include;

    public string CandidateId { get; init; } = "";
    public string ProcessName { get; init; } = "";
    public string ProcessPath { get; init; } = "";
    public string DisplayName { get; init; } = "";
    public IReadOnlyList<CaptureWindowFact> Windows { get; init; } = Array.Empty<CaptureWindowFact>();
    public IReadOnlyList<CaptureExistingItem> Existing { get; init; } = Array.Empty<CaptureExistingItem>();

    public CaptureApplicationRow(bool include)
    {
        _include = include;
    }

    public bool Include
    {
        get => _include;
        set => Set(ref _include, value);
    }

    public bool IsMultiWindow => Windows.Count > 1;
    public bool ExternalSession => Windows.Count > 1;
    public string WindowCountText => Windows.Count.ToString();
    public string ExistingText => Existing.Count == 0
        ? "new"
        : string.Join(", ", Existing.Select(item => item.Display));
    public string PlacementText
    {
        get
        {
            if (Windows.Count == 1)
            {
                var window = Windows[0];
                return $"{window.MonitorLabel} — {window.Placement}";
            }

            var labels = Windows.Select(window => window.MonitorLabel)
                .Where(label => !string.IsNullOrWhiteSpace(label))
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToArray();
            var placements = Windows.Select(window => window.Placement)
                .Where(value => !string.IsNullOrWhiteSpace(value))
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToArray();
            return $"{string.Join(", ", labels)} — {string.Join(", ", placements)}";
        }
    }

    public string GroupText => IsMultiWindow ? "external group" : "single window";
}

public sealed class CaptureTerminalRow : ObservableObject
{
    private bool _include;
    private string _path;
    private string _command;
    private string _argsText;

    public string Hwnd { get; init; } = "";
    public string Title { get; init; } = "";
    public int Pid { get; init; }
    public string MonitorLabel { get; init; } = "";
    public string Placement { get; init; } = "";
    public int TabCount { get; init; }
    public IReadOnlyList<string> TabNames { get; init; } = Array.Empty<string>();
    public bool Managed { get; init; }
    public string ManagedSetId { get; init; } = "";
    public string ManagedTerminalId { get; init; } = "";
    public string CwdStatus { get; init; } = "";
    public string CwdReason { get; init; } = "";

    public CaptureTerminalRow(bool include, string path, string command, string argsText)
    {
        _include = include;
        _path = path;
        _command = command;
        _argsText = argsText;
    }

    public bool Include
    {
        get => _include;
        set => Set(ref _include, value);
    }

    public string Path
    {
        get => _path;
        set => Set(ref _path, value);
    }

    public string Command
    {
        get => _command;
        set => Set(ref _command, value);
    }

    public string ArgsText
    {
        get => _argsText;
        set => Set(ref _argsText, value);
    }

    public string StateText => Managed
        ? $"Managed — {ManagedSetId}/{ManagedTerminalId}"
        : "Unmanaged — creates a new definition";
    public string PlacementText => $"{MonitorLabel} — {Placement}";
    public string TabText => TabCount <= 0 ? "no tabs" : $"{TabCount} tab(s)";
    public string CwdText => string.IsNullOrWhiteSpace(CwdStatus) ? "" : $"{CwdStatus}: {CwdReason}";
}

public sealed class CaptureSetOption
{
    public string Id { get; init; } = "";
    public bool IsDefault { get; init; }
    public bool IsNew { get; init; }

    public string Display => IsNew
        ? "New workspace"
        : Id + (IsDefault ? "  (default)" : "");
}

public sealed class CapturePreviewData
{
    public string BaseSha256 { get; init; } = "";
    public string? TopologyFingerprint { get; init; }
    public bool TopologyAvailable { get; init; }
    public string DefaultSet { get; init; } = "";
    public string SuggestedSetId { get; init; } = "captured-desktop";
    public IReadOnlyList<CaptureSetOption> Sets { get; init; } = Array.Empty<CaptureSetOption>();
    public IReadOnlyList<CaptureApplicationRow> Applications { get; init; } = Array.Empty<CaptureApplicationRow>();
    public IReadOnlyList<CaptureTerminalRow> Terminals { get; init; } = Array.Empty<CaptureTerminalRow>();

    public static CapturePreviewData Parse(JsonElement root)
    {
        var sets = new List<CaptureSetOption>();
        if (root.ValueKind == JsonValueKind.Object &&
            root.TryGetProperty("sets", out var setsElement) &&
            setsElement.ValueKind == JsonValueKind.Array)
        {
            foreach (var set in setsElement.EnumerateArray())
            {
                sets.Add(new CaptureSetOption
                {
                    Id = JsonText.String(set, "id"),
                    IsDefault = JsonText.Bool(set, "isDefault")
                });
            }
        }

        var applications = new List<CaptureApplicationRow>();
        if (root.ValueKind == JsonValueKind.Object &&
            root.TryGetProperty("applications", out var appsElement) &&
            appsElement.ValueKind == JsonValueKind.Array)
        {
            foreach (var app in appsElement.EnumerateArray())
            {
                var windows = new List<CaptureWindowFact>();
                if (app.TryGetProperty("windows", out var windowsElement) &&
                    windowsElement.ValueKind == JsonValueKind.Array)
                {
                    foreach (var window in windowsElement.EnumerateArray())
                    {
                        windows.Add(CaptureWindowFact.Parse(window));
                    }
                }

                var existing = new List<CaptureExistingItem>();
                if (app.TryGetProperty("existing", out var existingElement) &&
                    existingElement.ValueKind == JsonValueKind.Array)
                {
                    foreach (var item in existingElement.EnumerateArray())
                    {
                        existing.Add(new CaptureExistingItem
                        {
                            SetId = JsonText.String(item, "setId"),
                            ItemId = JsonText.String(item, "itemId"),
                            WindowHandling = JsonText.String(item, "windowHandling"),
                            InstanceMode = JsonText.String(item, "instanceMode")
                        });
                    }
                }

                var windowsArray = windows.ToArray();
                applications.Add(new CaptureApplicationRow(
                    include: windowsArray.Length > 0 &&
                             windowsArray.All(window => string.IsNullOrWhiteSpace(window.OwnerKey) &&
                                                        string.IsNullOrWhiteSpace(window.OwnerError)))
                {
                    CandidateId = JsonText.String(app, "candidateId"),
                    ProcessName = JsonText.String(app, "processName"),
                    ProcessPath = JsonText.String(app, "processPath"),
                    DisplayName = JsonText.String(app, "displayName"),
                    Windows = windowsArray,
                    Existing = existing.ToArray()
                });
            }
        }

        var terminals = new List<CaptureTerminalRow>();
        if (root.ValueKind == JsonValueKind.Object &&
            root.TryGetProperty("terminals", out var terminalsElement) &&
            terminalsElement.ValueKind == JsonValueKind.Array)
        {
            foreach (var terminal in terminalsElement.EnumerateArray())
            {
                var managed = JsonText.Bool(terminal, "managed");
                var defaultPath = JsonText.String(terminal, "defaultPath");
                var command = JsonText.String(terminal, "command");
                var args = JsonText.StringArray(terminal, "args");
                var tabNames = JsonText.StringArray(terminal, "tabNames");
                terminals.Add(new CaptureTerminalRow(
                    include: managed && !string.IsNullOrWhiteSpace(defaultPath),
                    path: defaultPath,
                    command: command,
                    argsText: JoinArguments(args))
                {
                    Hwnd = JsonText.String(terminal, "hwnd"),
                    Title = JsonText.String(terminal, "title"),
                    Pid = JsonText.Int(terminal, "pid"),
                    MonitorLabel = JsonText.String(terminal, "monitorLabel"),
                    Placement = JsonText.String(terminal, "placement"),
                    TabCount = JsonText.Int(terminal, "tabCount"),
                    TabNames = tabNames,
                    Managed = managed,
                    ManagedSetId = JsonText.String(terminal, "managedSetId"),
                    ManagedTerminalId = JsonText.String(terminal, "managedTerminalId"),
                    CwdStatus = JsonText.String(terminal, "cwdStatus"),
                    CwdReason = JsonText.String(terminal, "cwdReason")
                });
            }
        }

        return new CapturePreviewData
        {
            BaseSha256 = JsonText.String(root, "baseSha256"),
            TopologyFingerprint = JsonText.NullableString(root, "topologyFingerprint"),
            TopologyAvailable = JsonText.Bool(root, "topologyAvailable"),
            DefaultSet = JsonText.String(root, "defaultSet"),
            SuggestedSetId = JsonText.String(root, "suggestedSetId"),
            Sets = sets.ToArray(),
            Applications = applications.ToArray(),
            Terminals = terminals.ToArray()
        };
    }

    private static string JoinArguments(IReadOnlyList<string> arguments)
    {
        return string.Join(" ", arguments.Select(QuoteArgument));
    }

    public static string QuoteArgument(string value)
    {
        if (string.IsNullOrEmpty(value))
        {
            return "\"\"";
        }

        return value.Any(char.IsWhiteSpace) || value.Contains('"')
            ? "\"" + value.Replace("\"", "\\\"") + "\""
            : value;
    }

    public static IReadOnlyList<string> SplitArguments(string text)
    {
        if (string.IsNullOrWhiteSpace(text))
        {
            return Array.Empty<string>();
        }

        var values = new List<string>();
        foreach (Match match in Regex.Matches(text, "\"((?:\\\\.|[^\"])*)\"|(\\S+)"))
        {
            var value = match.Groups[1].Success ? match.Groups[1].Value : match.Groups[2].Value;
            values.Add(value.Replace("\\\"", "\""));
        }

        return values;
    }
}

public sealed class CaptureSaveResult
{
    public string SetId { get; init; } = "";
    public string NewSha256 { get; init; } = "";

    public static CaptureSaveResult Parse(JsonElement root)
    {
        return new CaptureSaveResult
        {
            SetId = JsonText.String(root, "setId"),
            NewSha256 = JsonText.String(root, "newSha256")
        };
    }
}

public sealed class CaptureCommandException : Exception
{
    public CaptureCommandException(string message) : base(message)
    {
    }
}
