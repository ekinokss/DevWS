using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Text.Json;

namespace DevWS.Editor;

public sealed class TerminalTabValue
{
    public int? SourceIndex { get; init; }
    public string Command { get; init; } = "";
    public IReadOnlyList<string> Args { get; init; } = Array.Empty<string>();
    public string PathOverride { get; init; } = "";
    public string SavedPath { get; init; } = "";
    public string LivePath { get; init; } = "";
    public string LiveStatus { get; init; } = "";
    public string LiveSource { get; init; } = "";
    public string TitleMode { get; init; } = "auto";
    public string CustomTitle { get; init; } = "";
}

public sealed class CaptureTabDirectory
{
    public int Index { get; init; }
    public int? SourceIndex { get; init; }
    public string Path { get; init; } = "";
    public string SavedPath { get; init; } = "";
    public string Status { get; init; } = "";
    public string Reason { get; init; } = "";
    public string Source { get; init; } = "";

    public static CaptureTabDirectory Parse(JsonElement element)
    {
        return new CaptureTabDirectory
        {
            Index = JsonText.Int(element, "index"),
            SourceIndex = JsonText.NullableInt(element, "sourceIndex"),
            Path = JsonText.String(element, "path"),
            SavedPath = JsonText.String(element, "savedPath"),
            Status = JsonText.String(element, "status"),
            Reason = JsonText.String(element, "reason"),
            Source = JsonText.String(element, "source")
        };
    }
}

public sealed class TerminalTabsState
{
    public string WorkingDirectory { get; init; } = "";
    public int ActiveTabIndex { get; init; }
    public IReadOnlyList<TerminalTabValue> Tabs { get; init; } = Array.Empty<TerminalTabValue>();
}

public sealed class TerminalDirectorySuggestion
{
    public string Path { get; init; } = "";
    public string Source { get; init; } = "";
    public string Display => $"{Source}: {Path}";
    public override string ToString() => Display;
}

public sealed class TerminalTabEdit : ObservableObject
{
    private string _command = "";
    private string _argsText = "";
    private string _pathOverride = "";
    private string _savedPath = "";
    private string _livePath = "";
    private string _liveStatus = "";
    private string _liveSource = "";
    private bool _pathManuallyEdited;
    private int _number;
    private bool _isActive;

    public int? SourceIndex { get; init; }

    public int Number
    {
        get => _number;
        internal set
        {
            if (Set(ref _number, value))
            {
                OnPropertyChanged(nameof(DisplayTitle));
            }
        }
    }

    public bool IsActive
    {
        get => _isActive;
        internal set
        {
            if (Set(ref _isActive, value))
            {
                OnPropertyChanged(nameof(ActiveLabel));
            }
        }
    }

    public string Command
    {
        get => _command;
        set
        {
            if (Set(ref _command, value))
            {
                OnPropertyChanged(nameof(DisplayTitle));
            }
        }
    }

    public string ArgsText
    {
        get => _argsText;
        set => Set(ref _argsText, value);
    }

    public string PathOverride
    {
        get => _pathOverride;
        set => Set(ref _pathOverride, value);
    }

    public string SavedPath
    {
        get => _savedPath;
        internal set
        {
            if (Set(ref _savedPath, value))
            {
                OnPropertyChanged(nameof(PathStatusText));
                OnPropertyChanged(nameof(IsLiveDifferent));
                OnPropertyChanged(nameof(HasPathStatus));
            }
        }
    }

    public string LivePath
    {
        get => _livePath;
        internal set
        {
            if (Set(ref _livePath, value))
            {
                OnPropertyChanged(nameof(PathStatusText));
                OnPropertyChanged(nameof(IsLiveDifferent));
            }
        }
    }

    public string LiveStatus
    {
        get => _liveStatus;
        internal set
        {
            if (Set(ref _liveStatus, value))
            {
                OnPropertyChanged(nameof(PathStatusText));
                OnPropertyChanged(nameof(IsLiveDifferent));
                OnPropertyChanged(nameof(IsVerifiedLive));
                OnPropertyChanged(nameof(HasPathStatus));
            }
        }
    }

    public string LiveSource
    {
        get => _liveSource;
        internal set => Set(ref _liveSource, value);
    }

    public bool PathManuallyEdited
    {
        get => _pathManuallyEdited;
        internal set
        {
            if (Set(ref _pathManuallyEdited, value))
            {
                OnPropertyChanged(nameof(PathStatusText));
                OnPropertyChanged(nameof(HasPathStatus));
            }
        }
    }

    public bool HasPathStatus =>
        PathManuallyEdited ||
        !string.IsNullOrWhiteSpace(LiveStatus) ||
        !string.IsNullOrWhiteSpace(SavedPath);

    public bool IsVerifiedLive =>
        string.Equals(LiveStatus, "verified-live", StringComparison.Ordinal) &&
        !string.IsNullOrWhiteSpace(LivePath);

    public bool IsLiveDifferent =>
        IsVerifiedLive &&
        !string.IsNullOrWhiteSpace(SavedPath) &&
        !string.Equals(LivePath.TrimEnd('\\'), SavedPath.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase);

    public string PathStatusText
    {
        get
        {
            if (PathManuallyEdited)
            {
                return "Edited manually";
            }

            return LiveStatus switch
            {
                "verified-live" when string.IsNullOrWhiteSpace(LivePath) =>
                    string.IsNullOrWhiteSpace(SavedPath) ? "" : "Saved fallback · live directory unavailable",
                "verified-live" when IsLiveDifferent => "Verified live · differs from saved",
                "verified-live" => "Verified live",
                "saved-fallback" => "Saved fallback · live directory unavailable",
                "multiple" => "Multiple live directories · choose one",
                "suggested" => "Suggested · verify before saving",
                "detected" => "Detected from the running process",
                "pending" => "Finding live directory...",
                _ when string.IsNullOrWhiteSpace(PathOverride) && string.IsNullOrWhiteSpace(SavedPath) => "",
                _ => "Saved fallback · live directory unavailable"
            };
        }
    }

    private string _titleMode = "auto";
    private string _customTitle = "";

    public string TitleMode
    {
        get => _titleMode;
        set
        {
            if (Set(ref _titleMode, value))
            {
                OnPropertyChanged(nameof(IsCustomTitle));
                OnPropertyChanged(nameof(DisplayTitle));
            }
        }
    }

    public string CustomTitle
    {
        get => _customTitle;
        set
        {
            if (Set(ref _customTitle, value))
            {
                OnPropertyChanged(nameof(DisplayTitle));
            }
        }
    }

    public bool IsCustomTitle => string.Equals(TitleMode, "custom", StringComparison.Ordinal);

    public string ActiveLabel => IsActive ? "Active" : "";
    public string DisplayTitle => $"Tab {Number}: {(string.IsNullOrWhiteSpace(Command) ? "Shell" : Command)}";
    public string Initial => string.IsNullOrWhiteSpace(Command) ? ">" : Command[..1].ToUpperInvariant();
    public override string ToString() => DisplayTitle;

    public IReadOnlyList<string> Arguments => CapturePreviewData.SplitArguments(ArgsText);
}

public sealed class TerminalTabsEditor : ObservableObject
{
    private readonly List<TerminalDirectorySuggestion> _suggestedDirectories;
    private string _workingDirectory = "";
    private string _savedWorkingDirectory = "";
    private string _workingDirectoryStatus = "";
    private string _workingDirectoryReason = "";
    private bool _workingDirectoryManuallyEdited;
    private string _detectionText;
    private TerminalTabEdit? _activeTab;
    private TerminalDirectorySuggestion? _selectedSuggestion;
    private bool _loading;
    private bool _applyingDirectoryInfo;

    public TerminalTabsEditor(
        bool isManaged,
        bool isOpenCode,
        string detectionText,
        IEnumerable<TerminalDirectorySuggestion>? suggestedDirectories = null)
    {
        IsManaged = isManaged;
        IsOpenCode = isOpenCode;
        _detectionText = detectionText;
        _suggestedDirectories = suggestedDirectories?.ToList() ?? new List<TerminalDirectorySuggestion>();
    }

    public ObservableCollection<TerminalTabEdit> Tabs { get; } = new();
    public bool IsManaged { get; }
    public bool IsOpenCode { get; }
    public string DetectionText
    {
        get => _detectionText;
        private set
        {
            if (Set(ref _detectionText, value))
            {
                OnPropertyChanged(nameof(DetectionText));
            }
        }
    }

    public IReadOnlyList<TerminalDirectorySuggestion> SuggestedDirectories => _suggestedDirectories;
    public bool HasSuggestions => _suggestedDirectories.Count > 0;
    public bool HasAtLeastOneTab => Tabs.Count >= 1;
    public string TabCountText => Tabs.Count == 1 ? "1 tab" : $"{Tabs.Count} tabs";

    public event EventHandler? Changed;

    public string WorkingDirectory
    {
        get => _workingDirectory;
        set
        {
            if (Set(ref _workingDirectory, value))
            {
                OnPropertyChanged(nameof(HasWorkingDirectory));
                OnPropertyChanged(nameof(IsWorkingDirectoryLiveDifferent));

                if (!_loading && !_applyingDirectoryInfo)
                {
                    _workingDirectoryManuallyEdited = true;
                    WorkingDirectoryStatus = "manual";
                    WorkingDirectoryReason = "manual";
                }

                RaiseChanged();
            }
        }
    }

    public bool HasWorkingDirectory => !string.IsNullOrWhiteSpace(WorkingDirectory);

    public string WorkingDirectoryStatus
    {
        get => _workingDirectoryStatus;
        private set
        {
            if (Set(ref _workingDirectoryStatus, value))
            {
                OnPropertyChanged(nameof(WorkingDirectoryStatusText));
                OnPropertyChanged(nameof(IsWorkingDirectoryVerifiedLive));
                OnPropertyChanged(nameof(IsWorkingDirectoryLiveDifferent));
            }
        }
    }

    public string WorkingDirectoryReason
    {
        get => _workingDirectoryReason;
        private set => Set(ref _workingDirectoryReason, value);
    }

    public bool IsWorkingDirectoryVerifiedLive =>
        string.Equals(WorkingDirectoryStatus, "verified-live", StringComparison.Ordinal) &&
        !string.IsNullOrWhiteSpace(WorkingDirectory);

    public bool IsWorkingDirectoryLiveDifferent =>
        IsWorkingDirectoryVerifiedLive &&
        !string.IsNullOrWhiteSpace(_savedWorkingDirectory) &&
        !string.Equals(WorkingDirectory.TrimEnd('\\'), _savedWorkingDirectory.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase);

    public string WorkingDirectoryStatusText
    {
        get
        {
            if (_workingDirectoryManuallyEdited)
            {
                return "Edited manually";
            }

            return WorkingDirectoryStatus switch
            {
                "verified-live" => "Verified live directory",
                "saved-fallback" => "Saved fallback · live directory unavailable",
                "multiple" => "Multiple live directories · choose one",
                "suggested" => "Suggested directory · verify before saving",
                "detected" => "Detected from the running process",
                "pending" => "Finding live directory...",
                _ => HasWorkingDirectory ? "" : "Live directory unavailable"
            };
        }
    }

    public bool HasWorkingDirectoryStatus => !string.IsNullOrWhiteSpace(WorkingDirectoryStatusText);

    public TerminalDirectorySuggestion? SelectedSuggestion
    {
        get => _selectedSuggestion;
        set
        {
            if (!Set(ref _selectedSuggestion, value))
            {
                return;
            }

            if (value is not null && !string.IsNullOrWhiteSpace(value.Path))
            {
                WorkingDirectory = value.Path;
            }
        }
    }

    public TerminalTabEdit? ActiveTab
    {
        get => _activeTab;
        set
        {
            if (ReferenceEquals(_activeTab, value))
            {
                return;
            }

            _activeTab = value;

            foreach (var tab in Tabs)
            {
                tab.IsActive = ReferenceEquals(tab, value);
            }

            OnPropertyChanged(nameof(ActiveTab));
            OnPropertyChanged(nameof(ActiveTabIndex));
            RaiseChanged();
        }
    }

    public int ActiveTabIndex
    {
        get
        {
            var index = _activeTab is null ? 0 : Tabs.IndexOf(_activeTab);
            return index < 0 ? 0 : index;
        }
    }

    public void Load(
        IEnumerable<TerminalTabValue> values,
        string savedWorkingDirectory,
        int activeTabIndex,
        string? liveWorkingDirectory = null,
        string? liveWorkingDirectoryStatus = null,
        string? liveWorkingDirectoryReason = null)
    {
        _loading = true;
        _applyingDirectoryInfo = true;

        try
        {
            foreach (var tab in Tabs)
            {
                tab.PropertyChanged -= Tab_PropertyChanged;
            }

            Tabs.Clear();
            _activeTab = null;
            _workingDirectoryManuallyEdited = false;
            _savedWorkingDirectory = savedWorkingDirectory;

            var commonPath = string.Equals(liveWorkingDirectoryStatus, "verified-live", StringComparison.Ordinal) &&
                             !string.IsNullOrWhiteSpace(liveWorkingDirectory)
                ? liveWorkingDirectory
                : savedWorkingDirectory;

            foreach (var value in values)
            {
                var savedPath = !string.IsNullOrWhiteSpace(value.SavedPath)
                    ? value.SavedPath
                    : (!string.IsNullOrWhiteSpace(value.PathOverride) ? value.PathOverride : savedWorkingDirectory);
                var livePath = string.Equals(value.LiveStatus, "verified-live", StringComparison.Ordinal)
                    ? value.LivePath
                    : "";
                var desiredPath = !string.IsNullOrWhiteSpace(livePath) ? livePath : savedPath;

                var tab = new TerminalTabEdit
                {
                    SourceIndex = value.SourceIndex,
                    Number = Tabs.Count + 1,
                    Command = value.Command,
                    ArgsText = JoinArguments(value.Args),
                    PathOverride = PathForCommon(desiredPath, commonPath, value.PathOverride),
                    SavedPath = savedPath,
                    LivePath = livePath,
                    LiveStatus = string.IsNullOrWhiteSpace(value.LiveStatus)
                        ? (string.IsNullOrWhiteSpace(savedPath) ? "unavailable" : "saved-fallback")
                        : value.LiveStatus,
                    LiveSource = value.LiveSource,
                    TitleMode = string.IsNullOrWhiteSpace(value.TitleMode) ? "auto" : value.TitleMode,
                    CustomTitle = value.CustomTitle
                };
                tab.PropertyChanged += Tab_PropertyChanged;
                Tabs.Add(tab);
            }

            if (Tabs.Count == 0)
            {
                AddTabCore("", "", "", null);
            }

            _workingDirectory = commonPath;
            _workingDirectoryStatus = string.IsNullOrWhiteSpace(liveWorkingDirectoryStatus)
                ? (string.IsNullOrWhiteSpace(commonPath) ? "unavailable" : "saved-fallback")
                : liveWorkingDirectoryStatus;
            _workingDirectoryReason = string.IsNullOrWhiteSpace(liveWorkingDirectoryReason)
                ? _workingDirectoryStatus
                : liveWorkingDirectoryReason;

            OnPropertyChanged(nameof(WorkingDirectory));
            OnPropertyChanged(nameof(WorkingDirectoryStatus));
            OnPropertyChanged(nameof(WorkingDirectoryStatusText));
            OnPropertyChanged(nameof(WorkingDirectoryReason));
            OnPropertyChanged(nameof(HasWorkingDirectory));
            OnPropertyChanged(nameof(IsWorkingDirectoryVerifiedLive));
            OnPropertyChanged(nameof(IsWorkingDirectoryLiveDifferent));
            OnPropertyChanged(nameof(HasWorkingDirectoryStatus));
            ActiveTab = Tabs[Math.Clamp(activeTabIndex, 0, Tabs.Count - 1)];
            OnPropertyChanged(nameof(HasAtLeastOneTab));
            OnPropertyChanged(nameof(TabCountText));
        }
        finally
        {
            _applyingDirectoryInfo = false;
            _loading = false;
        }
    }

    public void ApplyDirectoryInfo(
        string detectionText,
        string suggestedPath,
        IEnumerable<TerminalDirectorySuggestion> suggestions,
        string? defaultStatus = null,
        string? defaultReason = null,
        IEnumerable<CaptureTabDirectory>? tabDirectories = null)
    {
        _suggestedDirectories.Clear();
        _suggestedDirectories.AddRange(suggestions);
        DetectionText = detectionText;
        OnPropertyChanged(nameof(SuggestedDirectories));
        OnPropertyChanged(nameof(HasSuggestions));

        _applyingDirectoryInfo = true;

        try
        {
            var byIndex = (tabDirectories ?? Array.Empty<CaptureTabDirectory>())
                .Where(entry => !entry.SourceIndex.HasValue)
                .GroupBy(entry => entry.Index)
                .ToDictionary(group => group.Key, group => group.First());
            var bySourceIndex = (tabDirectories ?? Array.Empty<CaptureTabDirectory>())
                .Where(entry => entry.SourceIndex.HasValue)
                .GroupBy(entry => entry.SourceIndex!.Value)
                .ToDictionary(group => group.Key, group => group.First());
            var liveDefault = string.Equals(defaultStatus, "verified-live", StringComparison.Ordinal) &&
                              !string.IsNullOrWhiteSpace(suggestedPath);

            if (liveDefault && !_workingDirectoryManuallyEdited)
            {
                _workingDirectory = suggestedPath;
                _workingDirectoryStatus = "verified-live";
                _workingDirectoryReason = string.IsNullOrWhiteSpace(defaultReason) ? "live" : defaultReason;
                OnPropertyChanged(nameof(WorkingDirectory));
                OnPropertyChanged(nameof(WorkingDirectoryStatus));
                OnPropertyChanged(nameof(WorkingDirectoryStatusText));
                OnPropertyChanged(nameof(WorkingDirectoryReason));
                OnPropertyChanged(nameof(HasWorkingDirectory));
                OnPropertyChanged(nameof(IsWorkingDirectoryVerifiedLive));
                OnPropertyChanged(nameof(IsWorkingDirectoryLiveDifferent));
                OnPropertyChanged(nameof(HasWorkingDirectoryStatus));
            }
            else if (!_workingDirectoryManuallyEdited && !string.IsNullOrWhiteSpace(defaultStatus))
            {
                _workingDirectoryStatus = defaultStatus;
                _workingDirectoryReason = string.IsNullOrWhiteSpace(defaultReason) ? defaultStatus : defaultReason;
                OnPropertyChanged(nameof(WorkingDirectoryStatus));
                OnPropertyChanged(nameof(WorkingDirectoryStatusText));
                OnPropertyChanged(nameof(WorkingDirectoryReason));
                OnPropertyChanged(nameof(IsWorkingDirectoryVerifiedLive));
                OnPropertyChanged(nameof(IsWorkingDirectoryLiveDifferent));
                OnPropertyChanged(nameof(HasWorkingDirectoryStatus));
            }

            for (var index = 0; index < Tabs.Count; index++)
            {
                var tab = Tabs[index];
                CaptureTabDirectory? entry = null;

                if (tab.SourceIndex.HasValue && bySourceIndex.TryGetValue(tab.SourceIndex.Value, out var sourceEntry))
                {
                    entry = sourceEntry;
                }
                else if (byIndex.TryGetValue(index, out var indexEntry))
                {
                    entry = indexEntry;
                }

                if (entry is not null)
                {
                    if (!string.IsNullOrWhiteSpace(entry.SavedPath))
                    {
                        tab.SavedPath = entry.SavedPath;
                    }

                    if (string.Equals(entry.Status, "verified-live", StringComparison.Ordinal) &&
                        !string.IsNullOrWhiteSpace(entry.Path))
                    {
                        tab.LivePath = entry.Path;
                        tab.LiveStatus = "verified-live";
                        tab.LiveSource = entry.Source;
                    }
                    else if (!tab.IsVerifiedLive)
                    {
                        tab.LiveStatus = string.Equals(entry.Status, "multiple", StringComparison.Ordinal)
                            ? "multiple"
                            : (string.IsNullOrWhiteSpace(tab.SavedPath) ? "unavailable" : "saved-fallback");
                        tab.LivePath = "";
                        tab.LiveSource = "";
                    }
                }
                else if (!tab.IsVerifiedLive && !string.IsNullOrWhiteSpace(defaultStatus))
                {
                    tab.LiveStatus = string.Equals(defaultStatus, "verified-live", StringComparison.Ordinal)
                        ? (string.IsNullOrWhiteSpace(tab.SavedPath) ? "unavailable" : "saved-fallback")
                        : defaultStatus;
                }

                if (!tab.PathManuallyEdited)
                {
                    var desired = tab.IsVerifiedLive
                        ? tab.LivePath
                        : (!string.IsNullOrWhiteSpace(tab.SavedPath) ? tab.SavedPath : tab.PathOverride);
                    tab.PathOverride = PathForCommon(desired, _workingDirectory, tab.PathOverride);
                }
            }

            if (!IsManaged)
            {
                var hasMappedLiveTab = Tabs.Any(tab => tab.IsVerifiedLive);
                var canPopulate = liveDefault || hasMappedLiveTab;

                if (canPopulate && !_workingDirectoryManuallyEdited && string.IsNullOrWhiteSpace(_workingDirectory))
                {
                    var preferredPath = liveDefault
                        ? suggestedPath
                        : Tabs.First(tab => tab.IsVerifiedLive).LivePath;
                    WorkingDirectory = preferredPath;
                    WorkingDirectoryStatus = "verified-live";

                    foreach (var tab in Tabs)
                    {
                        if (!tab.IsVerifiedLive || tab.PathManuallyEdited)
                        {
                            continue;
                        }

                        tab.PathOverride = PathForCommon(tab.LivePath, preferredPath, tab.PathOverride);
                    }

                    NotifyWorkingDirectoryPathState();
                }
            }
        }
        finally
        {
            _applyingDirectoryInfo = false;
        }

        RaiseChanged();
    }

    public void SetInitialDirectory(string path, string status, TerminalDirectorySuggestion? suggestion)
    {
        _applyingDirectoryInfo = true;

        try
        {
            if (!string.IsNullOrWhiteSpace(path))
            {
                WorkingDirectory = path;
                WorkingDirectoryStatus = string.IsNullOrWhiteSpace(status) ? "saved-fallback" : status;
                WorkingDirectoryReason = WorkingDirectoryStatus;
            }

            if (suggestion is not null)
            {
                _selectedSuggestion = suggestion;
                OnPropertyChanged(nameof(SelectedSuggestion));
            }
        }
        finally
        {
            _applyingDirectoryInfo = false;
        }
    }

    public TerminalTabEdit AddTab(string command = "", string argsText = "", string pathOverride = "")    {
        var tab = AddTabCore(command, argsText, pathOverride, null);

        if (_activeTab is null)
        {
            ActiveTab = tab;
        }

        RaiseChanged();
        return tab;
    }

    public TerminalTabEdit AddShellTab() => AddTab();

    public void RemoveTab(TerminalTabEdit tab)
    {
        if (Tabs.Count <= 1 || !Tabs.Contains(tab))
        {
            return;
        }

        var wasActive = ReferenceEquals(_activeTab, tab);
        tab.PropertyChanged -= Tab_PropertyChanged;
        Tabs.Remove(tab);
        Renumber();

        if (wasActive)
        {
            _activeTab = Tabs[0];
            foreach (var candidate in Tabs)
            {
                candidate.IsActive = ReferenceEquals(candidate, _activeTab);
            }
            OnPropertyChanged(nameof(ActiveTab));
            OnPropertyChanged(nameof(ActiveTabIndex));
        }

        RaiseChanged();
    }

    public void MoveTab(TerminalTabEdit tab, int delta)
    {
        var index = Tabs.IndexOf(tab);
        var target = index + delta;

        if (index < 0 || target < 0 || target >= Tabs.Count)
        {
            return;
        }

        Tabs.Move(index, target);
        Renumber();
        RaiseChanged();
    }

    public IReadOnlyList<TerminalTabValue> Snapshot()
    {
        return Tabs.Select(tab => new TerminalTabValue
        {
            SourceIndex = tab.SourceIndex,
            Command = tab.Command.Trim(),
            Args = tab.Arguments,
            PathOverride = tab.PathOverride.Trim(),
            TitleMode = string.IsNullOrWhiteSpace(tab.TitleMode) ? "auto" : tab.TitleMode,
            CustomTitle = tab.CustomTitle.Trim()
        }).ToArray();
    }

    private TerminalTabEdit AddTabCore(
        string command,
        string argsText,
        string pathOverride,
        int? sourceIndex)
    {
        var tab = new TerminalTabEdit
        {
            SourceIndex = sourceIndex,
            Number = Tabs.Count + 1,
            Command = command,
            ArgsText = argsText,
            PathOverride = pathOverride
        };
        tab.PropertyChanged += Tab_PropertyChanged;
        Tabs.Add(tab);
        OnPropertyChanged(nameof(HasAtLeastOneTab));
        OnPropertyChanged(nameof(TabCountText));
        return tab;
    }

    private void Renumber()
    {
        for (var index = 0; index < Tabs.Count; index++)
        {
            Tabs[index].Number = index + 1;
        }
    }

    private void Tab_PropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (!_loading && !_applyingDirectoryInfo)
        {
            if (e.PropertyName == nameof(TerminalTabEdit.PathOverride) &&
                sender is TerminalTabEdit editedTab)
            {
                editedTab.PathManuallyEdited = true;
            }

            RaiseChanged();
        }
    }

    private void RaiseChanged()
    {
        if (_loading)
        {
            return;
        }

        OnPropertyChanged(nameof(HasAtLeastOneTab));
        OnPropertyChanged(nameof(TabCountText));
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private static string JoinArguments(IReadOnlyList<string> arguments)
    {
        return string.Join(" ", arguments.Select(CapturePreviewData.QuoteArgument));
    }

    private static string PathForCommon(string? desiredPath, string commonPath, string savedOverride)
    {
        if (string.IsNullOrWhiteSpace(desiredPath))
        {
            return savedOverride;
        }

        return string.Equals(desiredPath.TrimEnd('\\'), commonPath.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase)
            ? ""
            : desiredPath;
    }

    private void NotifyWorkingDirectoryPathState()
    {
        OnPropertyChanged(nameof(WorkingDirectory));
        OnPropertyChanged(nameof(WorkingDirectoryStatus));
        OnPropertyChanged(nameof(WorkingDirectoryStatusText));
        OnPropertyChanged(nameof(WorkingDirectoryReason));
        OnPropertyChanged(nameof(HasWorkingDirectory));
        OnPropertyChanged(nameof(IsWorkingDirectoryVerifiedLive));
        OnPropertyChanged(nameof(IsWorkingDirectoryLiveDifferent));
        OnPropertyChanged(nameof(HasWorkingDirectoryStatus));
    }
}

