using System.Collections.ObjectModel;
using System.IO;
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

public sealed class CaptureExistingManagedWindow
{
    public string WindowId { get; init; } = "";
    public string Name { get; init; } = "";
    public bool Enabled { get; init; } = true;
    public string TitleMatchKind { get; init; } = "";
    public string TitleMatchValue { get; init; } = "";
}

public sealed class CaptureExistingItem
{
    public string SetId { get; init; } = "";
    public string ItemId { get; init; } = "";
    public string WindowHandling { get; init; } = "single";
    public string ManagedWindowAssignment { get; init; } = "";
    public string InstanceMode { get; init; } = "";
    public IReadOnlyList<CaptureExistingManagedWindow> ManagedWindows { get; init; } =
        Array.Empty<CaptureExistingManagedWindow>();

    public string Display => $"{SetId}/{ItemId}";
}

public sealed class CaptureManagedWindowRow : ObservableObject
{
    private bool _included = true;
    private string _name = "";
    private string _titleMatchKind = "contains";
    private string _titleMatchValue = "";
    private bool _suppressManualTracking;

    public string Hwnd { get; init; } = "";
    public string LiveTitle { get; init; } = "";
    public string MonitorLabel { get; init; } = "";
    public string ExistingWindowId { get; init; } = "";

    /// <summary>
    /// True when the user changed an included/name/title-match value after the
    /// row was populated. Mode switches may refresh inherited definitions only
    /// for rows the user has not edited.
    /// </summary>
    public bool HasManualEdits { get; private set; }

    public bool Included
    {
        get => _included;
        set
        {
            if (Set(ref _included, value) && !_suppressManualTracking)
            {
                HasManualEdits = true;
            }
        }
    }

    public string Name
    {
        get => _name;
        set
        {
            if (Set(ref _name, value) && !_suppressManualTracking)
            {
                HasManualEdits = true;
            }
        }
    }

    public string TitleMatchKind
    {
        get => _titleMatchKind;
        set
        {
            if (Set(ref _titleMatchKind, value) && !_suppressManualTracking)
            {
                HasManualEdits = true;
            }
        }
    }

    public string TitleMatchValue
    {
        get => _titleMatchValue;
        set
        {
            if (Set(ref _titleMatchValue, value) && !_suppressManualTracking)
            {
                HasManualEdits = true;
            }
        }
    }

    internal void ApplyInitialValues(bool included, string name, string titleMatchKind, string titleMatchValue)
    {
        _suppressManualTracking = true;
        try
        {
            Included = included;
            Name = name;
            TitleMatchKind = titleMatchKind;
            TitleMatchValue = titleMatchValue;
            HasManualEdits = false;
        }
        finally
        {
            _suppressManualTracking = false;
        }
    }

    internal void ApplyUserValues(bool included, string name, string titleMatchKind, string titleMatchValue)
    {
        _suppressManualTracking = true;
        try
        {
            Included = included;
            Name = name;
            TitleMatchKind = titleMatchKind;
            TitleMatchValue = titleMatchValue;
            HasManualEdits = true;
        }
        finally
        {
            _suppressManualTracking = false;
        }
    }

    public string Info => string.IsNullOrWhiteSpace(MonitorLabel)
        ? LiveTitle
        : $"{MonitorLabel} · {LiveTitle}";
}

public sealed class CaptureApplicationRow : ObservableObject
{
    private bool _include;
    private string _windowHandling;
    private string _managedWindowAssignment = "flexible";
    private bool _canInclude = true;
    private bool _restorePositionAvailable = true;
    private bool _appManagedAvailable = true;
    private bool _manageWindowsAvailable = true;
    private string _targetNote = "";
    private bool _applyingPolicy;
    private bool _excludedByPolicy;
    private bool _includeBeforePolicy;
    private bool _handlingManuallyChosen;
    private bool _managedWindowsManuallyEdited;
    private bool _dedicatedTarget;
    private bool _dedicatedConversionConfirmed;
    private bool _initializingManagedWindows;
    private string? _lastPolicyTargetSetId;
    private bool _lastPolicyCreateNew;

    public string CandidateId { get; init; } = "";
    public string ProcessName { get; init; } = "";
    public string ProcessPath { get; init; } = "";
    public string DisplayName { get; init; } = "";
    public IReadOnlyList<CaptureWindowFact> Windows { get; init; } = Array.Empty<CaptureWindowFact>();
    public IReadOnlyList<CaptureExistingItem> Existing { get; init; } = Array.Empty<CaptureExistingItem>();
    public ImageSource? Icon { get; init; }
    public bool HasIcon => Icon is not null;
    public ObservableCollection<CaptureManagedWindowRow> ManagedWindows { get; } = new();

    public CaptureApplicationRow(bool include, bool appManaged)
        : this(include, appManaged ? "externalSession" : "single")
    {
    }

    public CaptureApplicationRow(bool include, string windowHandling)
    {
        _include = include;
        _windowHandling = string.IsNullOrWhiteSpace(windowHandling) ? "single" : windowHandling;
    }

    public void InitializeManagedWindows(string? targetSetId = null, bool useExistingDefinitions = true)
    {
        _initializingManagedWindows = true;

        try
        {
            ManagedWindows.Clear();
            var index = 1;

            foreach (var window in Windows)
            {
                var existing = useExistingDefinitions
                    ? MatchExistingManagedWindow(window.Title, targetSetId)
                    : null;
                var row = new CaptureManagedWindowRow
                {
                    Hwnd = window.Hwnd,
                    LiveTitle = window.Title,
                    MonitorLabel = window.MonitorLabel,
                    ExistingWindowId = existing?.WindowId ?? ""
                };

                row.ApplyInitialValues(
                    included: existing?.Enabled ?? true,
                    name: existing is not null && !string.IsNullOrWhiteSpace(existing.Name)
                        ? existing.Name
                        : $"Window {index}",
                    titleMatchKind: existing is not null && !string.IsNullOrWhiteSpace(existing.TitleMatchKind)
                        ? existing.TitleMatchKind
                        : "contains",
                    titleMatchValue: existing?.TitleMatchValue ?? "");

                row.PropertyChanged += (_, _) =>
                {
                    if (!_initializingManagedWindows && !_applyingPolicy)
                    {
                        _managedWindowsManuallyEdited = true;
                    }

                    OnPropertyChanged(nameof(CanSaveRow));
                };
                ManagedWindows.Add(row);
                index++;
            }

            _managedWindowsManuallyEdited = false;
        }
        finally
        {
            _initializingManagedWindows = false;
        }
    }

    private CaptureExistingManagedWindow? MatchExistingManagedWindow(string title, string? targetSetId)
    {
        var matches = Existing
            .Where(item => string.IsNullOrWhiteSpace(targetSetId) ||
                           string.Equals(item.SetId, targetSetId, StringComparison.OrdinalIgnoreCase))
            .SelectMany(item => item.ManagedWindows)
            .Where(window =>
                !string.IsNullOrWhiteSpace(window.TitleMatchValue) &&
                (!string.Equals(window.TitleMatchKind, "regex", StringComparison.OrdinalIgnoreCase)
                    ? title.Contains(window.TitleMatchValue, StringComparison.OrdinalIgnoreCase)
                    : IsRegexMatch(title, window.TitleMatchValue)))
            .ToArray();

        return matches.Length == 1 ? matches[0] : null;
    }

    private static bool IsRegexMatch(string title, string pattern)
    {
        try
        {
            return Regex.IsMatch(title, pattern, RegexOptions.IgnoreCase);
        }
        catch
        {
            return false;
        }
    }

    public bool Include
    {
        get => _include;
        set
        {
            if (Set(ref _include, value))
            {
                if (!_applyingPolicy)
                {
                    _excludedByPolicy = false;
                }

                OnPropertyChanged(nameof(CanSaveRow));
            }
        }
    }

    public bool CanSaveRow => !Include || (CanInclude &&
        !RequiresDedicatedConversion &&
        (!ManageWindows ||
         (ManagedWindows.Any(window => window.Included) &&
          ManagedWindows.Where(window => window.Included).All(window => !string.IsNullOrWhiteSpace(window.Name)))));

    public bool RequiresDedicatedConversion => _dedicatedTarget && !_dedicatedConversionConfirmed;

    public bool ShowDedicatedConversion => _dedicatedTarget;

    public bool DedicatedConversionConfirmed
    {
        get => _dedicatedConversionConfirmed;
        set
        {
            if (!Set(ref _dedicatedConversionConfirmed, value))
            {
                return;
            }

            TargetNote = _dedicatedTarget && value
                ? "Saving will convert this dedicated application to shared managed windows and remove its DevWS ownership markers."
                : _dedicatedTarget
                    ? "This workspace defines the application as dedicated. Confirm the conversion to shared managed windows before saving."
                    : TargetNote;
            OnPropertyChanged(nameof(RequiresDedicatedConversion));
            OnPropertyChanged(nameof(CanSaveRow));
            OnPropertyChanged(nameof(PolicyNote));
        }
    }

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
        get => string.Equals(_windowHandling, "externalSession", StringComparison.Ordinal);
        set
        {
            if (value)
            {
                SetWindowHandling("externalSession");
            }
        }
    }

    public bool RestorePosition
    {
        get => string.Equals(_windowHandling, "single", StringComparison.Ordinal);
        set
        {
            if (value)
            {
                SetWindowHandling("single");
            }
        }
    }

    public bool ManageWindows
    {
        get => string.Equals(_windowHandling, "managedWindows", StringComparison.Ordinal);
        set
        {
            if (value)
            {
                SetWindowHandling("managedWindows");
            }
        }
    }

    private void SetWindowHandling(string handling, bool fromPolicy = false)
    {
        if (string.Equals(_windowHandling, handling, StringComparison.Ordinal))
        {
            return;
        }

        if (!fromPolicy)
        {
            _handlingManuallyChosen = true;
        }

        _windowHandling = handling;

        OnPropertyChanged(nameof(AppManaged));
        OnPropertyChanged(nameof(RestorePosition));
        OnPropertyChanged(nameof(ManageWindows));
        OnPropertyChanged(nameof(ManagementSummary));
        OnPropertyChanged(nameof(PolicyNote));
        OnPropertyChanged(nameof(WindowHandling));
        OnPropertyChanged(nameof(CanSaveRow));
    }

    private bool IsHandlingAvailable(string handling)
    {
        return handling switch
        {
            "single" => RestorePositionAvailable,
            "externalSession" => AppManagedAvailable,
            "managedWindows" => ManageWindowsAvailable,
            _ => false
        };
    }

    private void ApplyPolicyHandling(string handling)
    {
        if (!IsHandlingAvailable(handling))
        {
            return;
        }

        if (_handlingManuallyChosen && IsHandlingAvailable(_windowHandling))
        {
            return;
        }

        SetWindowHandling(handling, fromPolicy: true);
    }

    public string WindowHandling => _windowHandling;
    public string ManagedWindowAssignment
    {
        get => _managedWindowAssignment;
        set
        {
            var normalized = string.Equals(value, "strict", StringComparison.OrdinalIgnoreCase) ? "strict" : "flexible";
            if (Set(ref _managedWindowAssignment, normalized))
            {
                OnPropertyChanged(nameof(ManagementSummary));
                OnPropertyChanged(nameof(PolicyNote));
            }
        }
    }

    private void SetManagedWindowAssignment(string value)
    {
        var normalized = string.Equals(value, "strict", StringComparison.OrdinalIgnoreCase) ? "strict" : "flexible";
        if (string.Equals(_managedWindowAssignment, normalized, StringComparison.Ordinal))
        {
            return;
        }

        _managedWindowAssignment = normalized;
        OnPropertyChanged(nameof(ManagedWindowAssignment));
        OnPropertyChanged(nameof(ManagementSummary));
        OnPropertyChanged(nameof(PolicyNote));
    }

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

            if (_lastPolicyCreateNew)
            {
                return "New independent definition";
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

    public string ManagementSummary => ManageWindows
        ? $"Managed windows ({_managedWindowAssignment})"
        : AppManaged
            ? "Application-managed"
            : "Restore position";

    public override string ToString() => DisplayName;

    public string PolicyNote => RequiresDedicatedConversion
        ? "This workspace defines the application as dedicated. Confirm 'Convert to shared managed windows' to convert it. Existing DevWS ownership markers for this app are removed during the update."
        : ManageWindows
            ? (_managedWindowAssignment == "strict"
                ? "Strict assignment honors explicit title markers and refuses ambiguous windows. Missing windows are still created; excess windows are left untouched."
                : "Flexible assignment honors markers, prefers saved geometry for unmarked windows, resolves ties deterministically, creates missing windows, and leaves excess windows untouched. DevWS never closes windows or manipulates browser tabs.")
            : AppManaged
                ? (IsMultiWindow
                    ? "The application keeps its own window arrangement."
                    : "DevWS ensures the app is running and leaves its window arrangement alone.")
                : "DevWS restores this application's position and size.";

    public void ApplyCaptureMode(string? targetSetId, bool createNewWorkspace)
    {
        var targetChanged = _lastPolicyCreateNew != createNewWorkspace ||
            !string.Equals(_lastPolicyTargetSetId, targetSetId, StringComparison.OrdinalIgnoreCase);
        var preserveConversionConfirmation = !targetChanged && _dedicatedTarget;
        var previousConversionConfirmation = _dedicatedConversionConfirmed;

        _applyingPolicy = true;

        try
        {
            // Mode is chosen before discovery. Refresh inherited managed-window
            // definitions only when the target really changed; per-row manual
            // edits are reapplied afterwards and always survive a mode switch.
            if (targetChanged)
            {
                var manualEdits = ManagedWindows
                    .Where(window => window.HasManualEdits)
                    .ToDictionary(
                        window => window.Hwnd,
                        window => (window.Included, window.Name, window.TitleMatchKind, window.TitleMatchValue),
                        StringComparer.OrdinalIgnoreCase);

                InitializeManagedWindows(
                    createNewWorkspace ? null : targetSetId,
                    useExistingDefinitions: !createNewWorkspace);

                foreach (var window in ManagedWindows)
                {
                    if (manualEdits.TryGetValue(window.Hwnd, out var edit))
                    {
                        window.ApplyUserValues(edit.Included, edit.Name, edit.TitleMatchKind, edit.TitleMatchValue);
                    }
                }

                _managedWindowsManuallyEdited = manualEdits.Count > 0;
            }

            _dedicatedTarget = false;
            _dedicatedConversionConfirmed = preserveConversionConfirmation && previousConversionConfirmation;
            CanInclude = true;
            TargetNote = "";
            SetManagementAvailability(Windows.Count == 1, true, true);
            var desiredAssignment = "flexible";

            if (createNewWorkspace)
            {
                var owned = Windows.FirstOrDefault(window => !string.IsNullOrWhiteSpace(window.OwnerKey));

                if (owned is not null)
                {
                    CanInclude = false;
                    SetManagementAvailability(false, false, false);
                    TargetNote = $"This window is owned by '{owned.OwnerKey}'. A new workspace cannot take over an owned window; release it from its current workspace first.";
                }
                else if (IsMultiWindow)
                {
                    ApplyPolicyHandling("managedWindows");
                }
                else
                {
                    ApplyPolicyHandling("single");
                }
            }
            else
            {
                var targetItems = Existing
                    .Where(item => string.Equals(item.SetId, targetSetId, StringComparison.OrdinalIgnoreCase))
                    .ToArray();

                if (targetItems.Length > 1)
                {
                    CanInclude = false;
                    SetManagementAvailability(false, false, false);
                    TargetNote = "This workspace has multiple definitions for this application. Resolve the duplicate first.";
                }
                else if (targetItems.Length == 1)
                {
                    var item = targetItems[0];

                    if (string.Equals(item.WindowHandling, "managedWindows", StringComparison.OrdinalIgnoreCase))
                    {
                        desiredAssignment = string.IsNullOrWhiteSpace(item.ManagedWindowAssignment)
                            ? "strict"
                            : item.ManagedWindowAssignment;
                    }

                    var targetKey = $"{targetSetId}/{item.ItemId}";
                    var foreignOwner = Windows.FirstOrDefault(window =>
                        !string.IsNullOrWhiteSpace(window.OwnerKey) &&
                        !string.Equals(window.OwnerKey, targetKey, StringComparison.OrdinalIgnoreCase));

                    if (foreignOwner is not null)
                    {
                        CanInclude = false;
                        SetManagementAvailability(false, false, false);
                        TargetNote = $"This window is owned by '{foreignOwner.OwnerKey}', not by '{targetKey}'. Release it from its current workspace before updating this one.";
                    }
                    else if (!string.Equals(item.InstanceMode, "shared", StringComparison.OrdinalIgnoreCase))
                    {
                        // Dedicated apps can be converted, but only after an
                        // explicit confirmation. The conversion is the only
                        // available policy and becomes shared managed windows.
                        _dedicatedTarget = true;

                        if (targetChanged)
                        {
                            _dedicatedConversionConfirmed = false;
                        }

                        SetManagementAvailability(false, false, true);
                        ApplyPolicyHandling("managedWindows");
                        TargetNote = "This workspace defines the application as dedicated. Confirm the conversion to shared managed windows before saving.";
                    }
                    else if (IsMultiWindow)
                    {
                        SetManagementAvailability(false, true, true);

                        if (string.Equals(item.WindowHandling, "externalSession", StringComparison.OrdinalIgnoreCase))
                        {
                            ApplyPolicyHandling("externalSession");
                        }
                        else
                        {
                            ApplyPolicyHandling("managedWindows");

                            if (!string.Equals(item.WindowHandling, "managedWindows", StringComparison.OrdinalIgnoreCase))
                            {
                                TargetNote = "Updating this workspace changes its policy for this application to managed windows.";
                            }
                        }
                    }
                    else if (string.Equals(item.WindowHandling, "externalSession", StringComparison.OrdinalIgnoreCase))
                    {
                        ApplyPolicyHandling("externalSession");
                    }
                    else if (string.Equals(item.WindowHandling, "managedWindows", StringComparison.OrdinalIgnoreCase))
                    {
                        ApplyPolicyHandling("managedWindows");
                    }
                    else
                    {
                        ApplyPolicyHandling("single");
                    }
                }
                else if (IsMultiWindow)
                {
                    SetManagementAvailability(false, true, true);
                    ApplyPolicyHandling("managedWindows");
                }
                else
                {
                    ApplyPolicyHandling("single");
                }
            }

            if (!CanInclude)
            {
                if (Include && !_excludedByPolicy)
                {
                    _includeBeforePolicy = Include;
                    _excludedByPolicy = true;
                }

                Include = false;
            }
            else if (_excludedByPolicy)
            {
                Include = _includeBeforePolicy;
                _excludedByPolicy = false;
                _includeBeforePolicy = false;
            }

            SetManagedWindowAssignment(desiredAssignment);
            _lastPolicyTargetSetId = targetSetId;
            _lastPolicyCreateNew = createNewWorkspace;
        }
        finally
        {
            _applyingPolicy = false;
        }

        OnPropertyChanged(nameof(CanInclude));
        OnPropertyChanged(nameof(CanSaveRow));
        OnPropertyChanged(nameof(RequiresDedicatedConversion));
        OnPropertyChanged(nameof(ShowDedicatedConversion));
        OnPropertyChanged(nameof(DedicatedConversionConfirmed));
        OnPropertyChanged(nameof(TargetNote));
        OnPropertyChanged(nameof(HasTargetNote));
        OnPropertyChanged(nameof(PolicyNote));
        OnPropertyChanged(nameof(ExistingText));
    }

    private void SetManagementAvailability(bool restorePosition, bool appManaged, bool manageWindows)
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

        if (_manageWindowsAvailable != manageWindows)
        {
            _manageWindowsAvailable = manageWindows;
            OnPropertyChanged(nameof(ManageWindowsAvailable));
        }
    }

    public bool ManageWindowsAvailable => _manageWindowsAvailable;
}

public sealed class CaptureTerminalRow : ObservableObject
{
    private bool _include;
    private bool _isExpanded;
    private TerminalTabsEditor? _tabsEditor;

    public string Hwnd { get; init; } = "";
    public string Title { get; init; } = "";
    public int Pid { get; init; }
    public string ProcessName { get; init; } = "";
    public string ProcessPath { get; init; } = "";
    public RectInfo? Rect { get; init; }
    public int MonitorIndex { get; init; } = -1;
    public string MonitorLabel { get; init; } = "";
    public string Placement { get; init; } = "";
    public bool Managed { get; init; }
    public string ManagedSetId { get; init; } = "";
    public string ManagedTerminalId { get; init; } = "";
    public string CwdStatus { get; init; } = "";
    public string CwdReason { get; init; } = "";
    public string InitialDefaultPath { get; init; } = "";
    public string SavedDefaultPath { get; init; } = "";
    public string DefaultPathStatus { get; init; } = "";
    public string DefaultPathReason { get; init; } = "";
    public ImageSource? Icon { get; init; }
    public bool HasIcon => Icon is not null;
    public IReadOnlyList<TerminalTabValue> ConfiguredTabs { get; init; } = Array.Empty<TerminalTabValue>();
    public int ActiveTabIndex { get; init; }
    public bool IsOpenCode { get; init; }
    public string ConfiguredPath { get; init; } = "";
    public string SuggestedPath { get; init; } = "";
    public IReadOnlyList<TerminalDirectorySuggestion> SuggestedDirectories { get; init; } = Array.Empty<TerminalDirectorySuggestion>();
    public static string DirectoryCacheKey(string hwnd, string title) => $"{hwnd}|{title}";

    public string LastCwdStatus { get; private set; } = "";
    public string LastSuggestedPath { get; private set; } = "";
    public IReadOnlyList<TerminalDirectorySuggestion> LastDirectoryCandidates { get; private set; } =
        Array.Empty<TerminalDirectorySuggestion>();

    public CaptureTerminalRow(bool include)
    {
        _include = include;
    }

    public TerminalTabsEditor TabsEditor => _tabsEditor
        ?? throw new InvalidOperationException("Terminal tabs were not initialized.");

    public void InitializeTabs()
    {
        var detectionText = DirectoryDetectionText(
            string.IsNullOrWhiteSpace(DefaultPathStatus) ? CwdStatus : DefaultPathStatus,
            DefaultPathReason);

        _tabsEditor = new TerminalTabsEditor(Managed, IsOpenCode, detectionText, SuggestedDirectories);
        _tabsEditor.Changed += (_, _) =>
        {
            OnPropertyChanged(nameof(NeedsPath));
            OnPropertyChanged(nameof(CanSaveRow));
            OnPropertyChanged(nameof(HasTabs));
            OnPropertyChanged(nameof(TabText));
            OnPropertyChanged(nameof(IsPathMissing));
            OnPropertyChanged(nameof(IsPathInvalid));
            OnPropertyChanged(nameof(HasPathProblem));
            OnPropertyChanged(nameof(PathProblemLabel));
        };

        if (Managed)
        {
            _tabsEditor.Load(
                ConfiguredTabs,
                string.IsNullOrWhiteSpace(SavedDefaultPath) ? ConfiguredPath : SavedDefaultPath,
                ActiveTabIndex,
                InitialDefaultPath,
                DefaultPathStatus,
                DefaultPathReason);
            return;
        }

        if (IsOpenCode)
        {
            _tabsEditor.AddTab("opencode");
            _tabsEditor.AddShellTab();
        }
        else
        {
            _tabsEditor.AddShellTab();
        }

        var initialStatus = string.IsNullOrWhiteSpace(DefaultPathStatus) ? CwdStatus : DefaultPathStatus;
        var canApplySuggestion = string.Equals(initialStatus, "verified-live", StringComparison.Ordinal) ||
                                 string.Equals(initialStatus, "detected", StringComparison.Ordinal);

        if (canApplySuggestion && !string.IsNullOrWhiteSpace(SuggestedPath))
        {
            var suggestion = _tabsEditor.SuggestedDirectories.FirstOrDefault(candidate =>
                string.Equals(candidate.Path, SuggestedPath, StringComparison.OrdinalIgnoreCase));
            _tabsEditor.SetInitialDirectory(SuggestedPath, initialStatus, suggestion);
        }
        else if (canApplySuggestion && _tabsEditor.SuggestedDirectories.Count == 1)
        {
            _tabsEditor.SetInitialDirectory(
                _tabsEditor.SuggestedDirectories[0].Path,
                initialStatus,
                _tabsEditor.SuggestedDirectories[0]);
        }
    }

    public void ApplyDirectoryInfo(CaptureDirectorySuggestion suggestion)
    {
        LastCwdStatus = suggestion.CwdStatus;
        LastSuggestedPath = suggestion.SuggestedPath;
        LastDirectoryCandidates = suggestion.Candidates;
        var status = string.IsNullOrWhiteSpace(suggestion.CwdStatus) ? CwdStatus : suggestion.CwdStatus;
        TabsEditor.ApplyDirectoryInfo(
            DirectoryDetectionText(status, suggestion.CwdReason),
            suggestion.SuggestedPath,
            suggestion.Candidates,
            suggestion.CwdStatus,
            suggestion.CwdReason,
            suggestion.TabDirectories);
        OnPropertyChanged(nameof(NeedsPath));
        OnPropertyChanged(nameof(CanSaveRow));
        OnPropertyChanged(nameof(IsPathMissing));
        OnPropertyChanged(nameof(IsPathInvalid));
        OnPropertyChanged(nameof(HasPathProblem));
        OnPropertyChanged(nameof(PathProblemLabel));
    }

    private string DirectoryDetectionText(string status, string reason) => status switch
    {
        "verified-live" => reason == "tracked"
            ? "Verified live directory from the tracked terminal state."
            : "Verified live directory from a running terminal process.",
        "saved-fallback" => "Saved directory from the terminal definition. Live discovery was unavailable.",
        "detected" => "Detected from the running OpenCode process.",
        "suggested" => "Suggested from a running process. Verify it before saving.",
        "multiple" => "Multiple live directories detected. Choose one below.",
        "pending" => "Finding the working directory in the background...",
        _ => Managed
            ? "No live directory detected. The saved directory remains the fallback."
            : "No folder detected. Enter one manually."
    };

    public bool Include
    {
        get => _include;
        set
        {
            if (Set(ref _include, value))
            {
                OnPropertyChanged(nameof(NeedsPath));
                OnPropertyChanged(nameof(CanSaveRow));
                OnPropertyChanged(nameof(IsPathMissing));
                OnPropertyChanged(nameof(IsPathInvalid));
                OnPropertyChanged(nameof(HasPathProblem));
                OnPropertyChanged(nameof(PathProblemLabel));
            }
        }
    }

    public bool IsExpanded
    {
        get => _isExpanded;
        set
        {
            if (Set(ref _isExpanded, value))
            {
                OnPropertyChanged(nameof(ExpandGlyph));
                OnPropertyChanged(nameof(ExpandToolTip));
            }
        }
    }

    public string ExpandGlyph => IsExpanded ? "▼" : "▶";
    public string ExpandToolTip => IsExpanded ? "Collapse terminal card" : "Expand terminal card";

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

    public string CreationHint => Managed
        ? "This existing managed terminal definition will be updated."
        : (IsOpenCode
            ? "OpenCode detected. Suggested tabs are editable; a new managed terminal will be created."
            : "A new terminal will be created when restoring this workspace.");

    public bool IsPathMissing => Include && !(_tabsEditor?.HasWorkingDirectory == true);
    public bool IsPathInvalid => Include &&
        _tabsEditor?.HasWorkingDirectory == true &&
        !Directory.Exists(_tabsEditor.WorkingDirectory.Trim());
    public bool HasPathProblem => IsPathMissing || IsPathInvalid;
    public bool NeedsPath => IsPathMissing;
    public bool CanSaveRow => !Include || !HasPathProblem;

    public string PathProblemLabel => IsPathMissing
        ? "Working directory required"
        : IsPathInvalid
            ? "Working directory does not exist"
            : "";

    public bool HasTabs => _tabsEditor?.Tabs.Count > 0;
    public string TabText => _tabsEditor?.TabCountText ?? "";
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

public sealed class CaptureDirectorySuggestion
{
    public string Hwnd { get; init; } = "";
    public bool IsOpenCode { get; init; }
    public string SuggestedPath { get; init; } = "";
    public string CwdStatus { get; init; } = "";
    public string CwdReason { get; init; } = "";
    public IReadOnlyList<TerminalDirectorySuggestion> Candidates { get; init; } =
        Array.Empty<TerminalDirectorySuggestion>();
    public IReadOnlyList<CaptureTabDirectory> TabDirectories { get; init; } =
        Array.Empty<CaptureTabDirectory>();

    public static CaptureDirectorySuggestion Parse(JsonElement element)
    {
        var candidates = new List<TerminalDirectorySuggestion>();
        var tabDirectories = new List<CaptureTabDirectory>();

        foreach (var candidate in JsonText.ArrayElements(element, "cwdCandidates"))
        {
            var path = JsonText.String(candidate, "path");

            if (!string.IsNullOrWhiteSpace(path))
            {
                candidates.Add(new TerminalDirectorySuggestion
                {
                    Path = path,
                    Source = JsonText.String(candidate, "source")
                });
            }
        }

        foreach (var directory in JsonText.ArrayElements(element, "tabCwd"))
        {
            tabDirectories.Add(CaptureTabDirectory.Parse(directory));
        }

        return new CaptureDirectorySuggestion
        {
            Hwnd = JsonText.String(element, "hwnd"),
            IsOpenCode = JsonText.Bool(element, "isOpenCode"),
            SuggestedPath = JsonText.String(element, "suggestedPath"),
            CwdStatus = JsonText.String(element, "cwdStatus"),
            CwdReason = JsonText.String(element, "cwdReason"),
            Candidates = candidates,
            TabDirectories = tabDirectories
        };
    }
}

public sealed class CaptureDirectoryDiscoveryResult
{
    public IReadOnlyList<CaptureDirectorySuggestion> Suggestions { get; init; } =
        Array.Empty<CaptureDirectorySuggestion>();
    public CaptureTopologyUpdate Topology { get; init; } = new();
}

public sealed class CaptureTopologyUpdate
{
    public bool Available { get; init; }
    public string Fingerprint { get; init; } = "";
    public IReadOnlyList<MonitorInfo> Monitors { get; init; } = Array.Empty<MonitorInfo>();
    public RectInfo? VirtualScreenRect { get; init; }
    public string Error { get; init; } = "";

    public static CaptureTopologyUpdate Parse(JsonElement element)
    {
        var monitors = new List<MonitorInfo>();

        foreach (var monitor in JsonText.ArrayElements(element, "monitors"))
        {
            monitors.Add(MonitorInfo.Parse(monitor));
        }

        return new CaptureTopologyUpdate
        {
            Available = JsonText.Bool(element, "available"),
            Fingerprint = JsonText.String(element, "fingerprint"),
            Monitors = monitors,
            VirtualScreenRect = JsonText.Rect(element, "virtualScreenRect"),
            Error = JsonText.String(element, "error")
        };
    }
}

public sealed class CapturePreviewData
{
    public string BaseSha256 { get; init; } = "";
    public string? TopologyFingerprint { get; set; }
    public bool TopologyAvailable { get; set; }
    public string DefaultSet { get; init; } = "";
    public string SuggestedSetId { get; init; } = "captured-desktop";
    public bool CwdPending { get; set; }
    public IReadOnlyList<CaptureSetOption> Sets { get; init; } = Array.Empty<CaptureSetOption>();
    public IReadOnlyList<MonitorInfo> Monitors { get; set; } = Array.Empty<MonitorInfo>();
    public RectInfo? VirtualScreenRect { get; set; }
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
                            ManagedWindowAssignment = JsonText.String(item, "managedWindowAssignment"),
                            InstanceMode = JsonText.String(item, "instanceMode"),
                            ManagedWindows = JsonText.ArrayElements(item, "managedWindows")
                                .Select(window => new CaptureExistingManagedWindow
                                {
                                    WindowId = JsonText.String(window, "id"),
                                    Name = JsonText.String(window, "name"),
                                    Enabled = !window.TryGetProperty("enabled", out _) || JsonText.Bool(window, "enabled"),
                                    TitleMatchKind = JsonText.String(JsonText.Object(window, "titleMatch"), "kind"),
                                    TitleMatchValue = JsonText.String(JsonText.Object(window, "titleMatch"), "value")
                                })
                                .ToArray()
                        });
                    }
                }

                var windowsArray = windows.ToArray();
                var existingArray = existing.ToArray();
                var include = windowsArray.Length > 0 &&
                              windowsArray.All(window => string.IsNullOrWhiteSpace(window.OwnerKey) &&
                                                         string.IsNullOrWhiteSpace(window.OwnerError));

                // Multiple live windows default to independent managed windows.
                // A compatible existing definition keeps its established policy.
                var windowHandling = windowsArray.Length > 1 ? "managedWindows" : "single";
                if (existingArray.Length > 0)
                {
                    if (existingArray.All(item => string.Equals(item.WindowHandling, "externalSession", StringComparison.OrdinalIgnoreCase)))
                    {
                        windowHandling = "externalSession";
                    }
                    else if (existingArray.All(item => string.Equals(item.WindowHandling, "managedWindows", StringComparison.OrdinalIgnoreCase)))
                    {
                        windowHandling = "managedWindows";
                    }
                    else if (existingArray.All(item => string.Equals(item.WindowHandling, "single", StringComparison.OrdinalIgnoreCase)))
                    {
                        windowHandling = "single";
                    }
                }

                var displayName = PrettyDisplayName(JsonText.String(app, "displayName"));
                var processPath = JsonText.String(app, "processPath");
                var applicationRow = new CaptureApplicationRow(include, windowHandling)
                {
                    CandidateId = JsonText.String(app, "candidateId"),
                    ProcessName = JsonText.String(app, "processName"),
                    ProcessPath = processPath,
                    DisplayName = displayName,
                    Windows = windowsArray,
                    Existing = existingArray,
                    Icon = CaptureIconLoader.Load(processPath)
                };
                applicationRow.InitializeManagedWindows();
                applications.Add(applicationRow);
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
                var processPath = JsonText.String(terminal, "processPath");
                var configuredTabs = new List<TerminalTabValue>();
                var configuredTabsElement = JsonText.ArrayElements(terminal, "tabs");
                var configuredTabIndex = 0;

                foreach (var tab in configuredTabsElement)
                {
                    configuredTabs.Add(new TerminalTabValue
                    {
                        SourceIndex = configuredTabIndex,
                        Command = JsonText.String(tab, "command"),
                        Args = JsonText.StringArray(tab, "args"),
                        PathOverride = JsonText.String(tab, "path"),
                        SavedPath = JsonText.String(tab, "savedPath"),
                        LivePath = JsonText.String(tab, "livePath"),
                        LiveStatus = JsonText.String(tab, "liveStatus"),
                        LiveSource = JsonText.String(tab, "liveSource"),
                        TitleMode = string.IsNullOrWhiteSpace(JsonText.String(tab, "titleMode")) ? "auto" : JsonText.String(tab, "titleMode"),
                        CustomTitle = JsonText.String(tab, "title")
                    });
                    configuredTabIndex++;
                }

                var suggestedDirectories = new List<TerminalDirectorySuggestion>();
                foreach (var candidate in JsonText.ArrayElements(terminal, "cwdCandidates"))
                {
                    var path = JsonText.String(candidate, "path");
                    if (!string.IsNullOrWhiteSpace(path))
                    {
                        suggestedDirectories.Add(new TerminalDirectorySuggestion
                        {
                            Path = path,
                            Source = JsonText.String(candidate, "source")
                        });
                    }
                }

                var row = new CaptureTerminalRow(include: managed && !string.IsNullOrWhiteSpace(defaultPath))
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
                    Managed = managed,
                    ManagedSetId = JsonText.String(terminal, "managedSetId"),
                    ManagedTerminalId = JsonText.String(terminal, "managedTerminalId"),
                    CwdStatus = JsonText.String(terminal, "cwdStatus"),
                    CwdReason = JsonText.String(terminal, "cwdReason"),
                    InitialDefaultPath = defaultPath,
                    SavedDefaultPath = string.IsNullOrWhiteSpace(JsonText.String(terminal, "savedDefaultPath"))
                        ? defaultPath
                        : JsonText.String(terminal, "savedDefaultPath"),
                    DefaultPathStatus = string.IsNullOrWhiteSpace(JsonText.String(terminal, "defaultPathStatus"))
                        ? JsonText.String(terminal, "cwdStatus")
                        : JsonText.String(terminal, "defaultPathStatus"),
                    DefaultPathReason = string.IsNullOrWhiteSpace(JsonText.String(terminal, "defaultPathReason"))
                        ? JsonText.String(terminal, "cwdReason")
                        : JsonText.String(terminal, "defaultPathReason"),
                    ConfiguredTabs = configuredTabs,
                    ActiveTabIndex = JsonText.Int(terminal, "activeTab"),
                    IsOpenCode = JsonText.Bool(terminal, "isOpenCode"),
                    ConfiguredPath = defaultPath,
                    SuggestedPath = JsonText.String(terminal, "suggestedPath"),
                    SuggestedDirectories = suggestedDirectories
                };

                row.InitializeTabs();
                terminals.Add(row);
            }
        }

        return new CapturePreviewData
        {
            BaseSha256 = JsonText.String(root, "baseSha256"),
            TopologyFingerprint = JsonText.NullableString(root, "topologyFingerprint"),
            TopologyAvailable = JsonText.Bool(root, "topologyAvailable"),
            DefaultSet = JsonText.String(root, "defaultSet"),
            SuggestedSetId = JsonText.String(root, "suggestedSetId"),
            CwdPending = JsonText.Bool(root, "cwdPending"),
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
