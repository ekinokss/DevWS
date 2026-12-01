using System.Collections.ObjectModel;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Windows.Media;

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
    private bool _appManaged;
    private bool _canInclude = true;
    private bool _restorePositionAvailable = true;
    private bool _appManagedAvailable = true;
    private string _targetNote = "";

    public string CandidateId { get; init; } = "";
    public string ProcessName { get; init; } = "";
    public string ProcessPath { get; init; } = "";
    public string DisplayName { get; init; } = "";
    public IReadOnlyList<CaptureWindowFact> Windows { get; init; } = Array.Empty<CaptureWindowFact>();
    public IReadOnlyList<CaptureExistingItem> Existing { get; init; } = Array.Empty<CaptureExistingItem>();
    public ImageSource? Icon { get; init; }
    public bool HasIcon => Icon is not null;

    public CaptureApplicationRow(bool include, bool appManaged)
    {
        _include = include;
        _appManaged = appManaged;
    }

    public bool Include
    {
        get => _include;
        set
        {
            if (Set(ref _include, value))
            {
                OnPropertyChanged(nameof(CanSaveRow));
            }
        }
    }

    public bool CanSaveRow => !Include || CanInclude;

    public bool CanInclude
    {
        get => _canInclude;
        private set
        {
            if (Set(ref _canInclude, value))
            {
                OnPropertyChanged(nameof(CanSaveRow));
            }
        }
    }

    public string TargetNote
    {
        get => _targetNote;
        private set
        {
            if (Set(ref _targetNote, value))
            {
                OnPropertyChanged(nameof(HasTargetNote));
            }
        }
    }

    public bool HasTargetNote => !string.IsNullOrWhiteSpace(TargetNote);

    public bool RestorePositionAvailable => _restorePositionAvailable;
    public bool AppManagedAvailable => _appManagedAvailable;

    public bool AppManaged
    {
        get => _appManaged;
        set
        {
            if (Set(ref _appManaged, value))
            {
                OnPropertyChanged(nameof(RestorePosition));
                OnPropertyChanged(nameof(ManagementSummary));
                OnPropertyChanged(nameof(PolicyNote));
                OnPropertyChanged(nameof(WindowHandling));
            }
        }
    }

    public bool RestorePosition
    {
        get => !AppManaged;
        set
        {
            if (value)
            {
                AppManaged = false;
            }
        }
    }

    public string WindowHandling => AppManaged ? "externalSession" : "single";
    public string FirstWindowId => Windows.Count > 0 ? Windows[0].Hwnd : "";

    public bool IsMultiWindow => Windows.Count > 1;
    public string WindowCountText => Windows.Count == 1 ? "1 window" : $"{Windows.Count} windows";

    public string Initial
    {
        get
        {
            var character = DisplayName.FirstOrDefault(char.IsLetterOrDigit);
            return character == default ? "?" : char.ToUpperInvariant(character).ToString();
        }
    }

    public string ExistingText
    {
        get
        {
            if (Existing.Count == 0)
            {
                return "New application";
            }

            var sets = Existing.Select(item => item.SetId)
                .Where(id => !string.IsNullOrWhiteSpace(id))
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToArray();
            return sets.Length == 0 ? "Existing application" : "Existing in " + string.Join(", ", sets);
        }
    }

    public string PlacementText
    {
        get
        {
            if (Windows.Count == 0)
            {
                return "Monitor unavailable";
            }

            var labels = Windows.Select(window => window.MonitorLabel)
                .Where(label => !string.IsNullOrWhiteSpace(label))
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToArray();
            var monitorText = labels.Length == 0 ? "Monitor unavailable" : string.Join(", ", labels);

            if (Windows.Count == 1)
            {
                return monitorText + (Windows[0].Placement switch
                {
                    "straddling" => " · spans monitors",
                    "offscreen" => " · off-screen",
                    _ => ""
                });
            }

            return monitorText;
        }
    }

    public string ManagementSummary => AppManaged ? "Application-managed" : "Restore position";

    public override string ToString() => DisplayName;

    public string PolicyNote => AppManaged
        ? (IsMultiWindow
            ? "The application keeps its own window arrangement."
            : "DevWS ensures the app is running and leaves its window arrangement alone.")
        : "DevWS restores this application's position and size.";

    public void ApplyTargetPolicy(string? targetSetId)
    {
        var targetItems = Existing
            .Where(item => string.Equals(item.SetId, targetSetId, StringComparison.OrdinalIgnoreCase))
            .ToArray();

        CanInclude = true;
        TargetNote = "";
        SetManagementAvailability(Windows.Count == 1, true);

        if (targetItems.Length > 1)
        {
            CanInclude = false;
            SetManagementAvailability(false, false);
            TargetNote = "This workspace has multiple definitions for this application. Resolve the duplicate first.";
        }
        else if (targetItems.Length == 1)
        {
            var item = targetItems[0];

            if (!string.Equals(item.InstanceMode, "shared", StringComparison.OrdinalIgnoreCase))
            {
                CanInclude = false;
                SetManagementAvailability(false, false);
                TargetNote = "This workspace has a dedicated app definition that capture cannot reuse. Choose a new workspace.";
            }
            else if (string.Equals(item.WindowHandling, "externalSession", StringComparison.OrdinalIgnoreCase))
            {
                SetManagementAvailability(false, true);
                AppManaged = true;
            }
            else if (IsMultiWindow)
            {
                CanInclude = false;
                SetManagementAvailability(false, false);
                TargetNote = "This workspace has a single-window definition. Choose a new workspace to manage these windows as a group.";
            }
            else
            {
                SetManagementAvailability(true, false);
                AppManaged = false;
            }
        }
        else if (IsMultiWindow)
        {
            AppManaged = true;
        }

        if (!CanInclude)
        {
            Include = false;
        }
    }

    private void SetManagementAvailability(bool restorePosition, bool appManaged)
    {
        if (_restorePositionAvailable != restorePosition)
        {
            _restorePositionAvailable = restorePosition;
            OnPropertyChanged(nameof(RestorePositionAvailable));
        }

        if (_appManagedAvailable != appManaged)
        {
            _appManagedAvailable = appManaged;
            OnPropertyChanged(nameof(AppManagedAvailable));
        }
    }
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
    public string ProcessName { get; init; } = "";
    public string ProcessPath { get; init; } = "";
    public RectInfo? Rect { get; init; }
    public int MonitorIndex { get; init; } = -1;
    public string MonitorLabel { get; init; } = "";
    public string Placement { get; init; } = "";
    public int TabCount { get; init; }
    public IReadOnlyList<string> TabNames { get; init; } = Array.Empty<string>();
    public bool Managed { get; init; }
    public string ManagedSetId { get; init; } = "";
    public string ManagedTerminalId { get; init; } = "";
    public string CwdStatus { get; init; } = "";
    public string CwdReason { get; init; } = "";
    public ImageSource? Icon { get; init; }
    public bool HasIcon => Icon is not null;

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
        set
        {
            if (Set(ref _include, value))
            {
                OnPropertyChanged(nameof(NeedsPath));
                OnPropertyChanged(nameof(CanSaveRow));
            }
        }
    }

    public string Path
    {
        get => _path;
        set
        {
            if (Set(ref _path, value))
            {
                OnPropertyChanged(nameof(NeedsPath));
                OnPropertyChanged(nameof(CanSaveRow));
            }
        }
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

    public string DisplayName => string.IsNullOrWhiteSpace(Title) ? "Terminal" : Title;

    public override string ToString() => DisplayName;

    public string Initial => ">_";

    public string StateText => Managed ? "Managed terminal" : "New terminal";
    public string StateDetail => Managed ? $"{ManagedSetId}/{ManagedTerminalId}" : "Creates a managed definition";
    public string PlacementText => string.IsNullOrWhiteSpace(MonitorLabel)
        ? "Monitor unavailable"
        : MonitorLabel + (Placement switch
        {
            "straddling" => " · spans monitors",
            "offscreen" => " · off-screen",
            _ => ""
        });

    public bool HasTabs => TabCount > 0;
    public string TabText => TabCount <= 0 ? "" : $"{TabCount} tab(s)";
    public string CwdText => string.IsNullOrWhiteSpace(CwdStatus) ? "" : $"{CwdStatus}: {CwdReason}";
    public bool ShowCwdText => !string.IsNullOrWhiteSpace(CwdText);

    public string CreationHint => Managed
        ? "This existing managed terminal definition will be updated."
        : "A new terminal will be created when restoring this workspace.";

    public bool NeedsPath => Include && string.IsNullOrWhiteSpace(Path);
    public bool CanSaveRow => !Include || !string.IsNullOrWhiteSpace(Path);
}

public sealed class CaptureSetOption
{
    public string Id { get; init; } = "";
    public bool IsDefault { get; init; }
    public bool IsNew { get; init; }
    public int ItemCount { get; init; }

    public string Display => IsNew
        ? "New workspace"
        : Id + (IsDefault ? "  ·  default" : "") + $"  ·  {ItemCount} item(s)";

    public override string ToString() => Display;
}

public sealed class CapturePreviewData
{
    public string BaseSha256 { get; init; } = "";
    public string? TopologyFingerprint { get; init; }
    public bool TopologyAvailable { get; init; }
    public string DefaultSet { get; init; } = "";
    public string SuggestedSetId { get; init; } = "captured-desktop";
    public IReadOnlyList<CaptureSetOption> Sets { get; init; } = Array.Empty<CaptureSetOption>();
    public IReadOnlyList<MonitorInfo> Monitors { get; init; } = Array.Empty<MonitorInfo>();
    public RectInfo? VirtualScreenRect { get; init; }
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
                    IsDefault = JsonText.Bool(set, "isDefault"),
                    ItemCount = JsonText.Int(set, "itemCount")
                });
            }
        }

        var monitors = new List<MonitorInfo>();
        if (root.ValueKind == JsonValueKind.Object &&
            root.TryGetProperty("monitors", out var monitorsElement) &&
            monitorsElement.ValueKind == JsonValueKind.Array)
        {
            foreach (var monitor in monitorsElement.EnumerateArray())
            {
                monitors.Add(MonitorInfo.Parse(monitor));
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
                var existingArray = existing.ToArray();
                var include = windowsArray.Length > 0 &&
                              windowsArray.All(window => string.IsNullOrWhiteSpace(window.OwnerKey) &&
                                                         string.IsNullOrWhiteSpace(window.OwnerError));

                // Default to the application's own window management when the
                // executable has multiple windows, or when every compatible
                // existing definition already uses application-managed windows.
                var appManaged = windowsArray.Length > 1;
                if (windowsArray.Length <= 1 && existingArray.Length > 0)
                {
                    if (existingArray.All(item => string.Equals(item.WindowHandling, "externalSession", StringComparison.OrdinalIgnoreCase)))
                    {
                        appManaged = true;
                    }
                    else if (existingArray.All(item => string.Equals(item.WindowHandling, "single", StringComparison.OrdinalIgnoreCase)))
                    {
                        appManaged = false;
                    }
                }

                var displayName = PrettyDisplayName(JsonText.String(app, "displayName"));
                var processPath = JsonText.String(app, "processPath");

                applications.Add(new CaptureApplicationRow(include, appManaged)
                {
                    CandidateId = JsonText.String(app, "candidateId"),
                    ProcessName = JsonText.String(app, "processName"),
                    ProcessPath = processPath,
                    DisplayName = displayName,
                    Windows = windowsArray,
                    Existing = existingArray,
                    Icon = CaptureIconLoader.Load(processPath)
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
                var processPath = JsonText.String(terminal, "processPath");

                terminals.Add(new CaptureTerminalRow(
                    include: managed && !string.IsNullOrWhiteSpace(defaultPath),
                    path: defaultPath,
                    command: command,
                    argsText: JoinArguments(args))
                {
                    Hwnd = JsonText.String(terminal, "hwnd"),
                    Title = JsonText.String(terminal, "title"),
                    Pid = JsonText.Int(terminal, "pid"),
                    ProcessName = JsonText.String(terminal, "processName"),
                    ProcessPath = processPath,
                    Rect = JsonText.Rect(terminal, "rect"),
                    MonitorIndex = JsonText.Int(terminal, "monitorIndex"),
                    MonitorLabel = JsonText.String(terminal, "monitorLabel"),
                    Placement = JsonText.String(terminal, "placement"),
                    TabCount = JsonText.Int(terminal, "tabCount"),
                    TabNames = tabNames,
                    Managed = managed,
                    ManagedSetId = JsonText.String(terminal, "managedSetId"),
                    ManagedTerminalId = JsonText.String(terminal, "managedTerminalId"),
                    CwdStatus = JsonText.String(terminal, "cwdStatus"),
                    CwdReason = JsonText.String(terminal, "cwdReason"),
                    Icon = null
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
            Monitors = monitors.ToArray(),
            VirtualScreenRect = JsonText.Rect(root, "virtualScreenRect"),
            Applications = applications.ToArray(),
            Terminals = terminals.ToArray()
        };
    }

    private static string PrettyDisplayName(string value)
    {
        if (string.IsNullOrWhiteSpace(value))
        {
            return "Application";
        }

        return char.ToUpperInvariant(value[0]) + value[1..];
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
