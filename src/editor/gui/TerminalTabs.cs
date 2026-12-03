using System.Collections.ObjectModel;
using System.ComponentModel;

namespace DevWS.Editor;

public sealed class TerminalTabValue
{
    public int? SourceIndex { get; init; }
    public string Command { get; init; } = "";
    public IReadOnlyList<string> Args { get; init; } = Array.Empty<string>();
    public string PathOverride { get; init; } = "";
    public string TitleMode { get; init; } = "auto";
    public string CustomTitle { get; init; } = "";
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
    private string _detectionText;
    private TerminalTabEdit? _activeTab;
    private TerminalDirectorySuggestion? _selectedSuggestion;
    private bool _loading;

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
            if (Set(ref _workingDirectory, value) && !_loading)
            {
                OnPropertyChanged(nameof(HasWorkingDirectory));
                RaiseChanged();
            }
        }
    }

    public bool HasWorkingDirectory => !string.IsNullOrWhiteSpace(WorkingDirectory);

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
        string workingDirectory,
        int activeTabIndex)
    {
        _loading = true;

        try
        {
            foreach (var tab in Tabs)
            {
                tab.PropertyChanged -= Tab_PropertyChanged;
            }

            Tabs.Clear();
            _activeTab = null;

            foreach (var value in values)
            {
                var tab = new TerminalTabEdit
                {
                    SourceIndex = value.SourceIndex,
                    Number = Tabs.Count + 1,
                    Command = value.Command,
                    ArgsText = JoinArguments(value.Args),
                    PathOverride = value.PathOverride,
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

            _workingDirectory = workingDirectory;
            OnPropertyChanged(nameof(WorkingDirectory));
            OnPropertyChanged(nameof(HasWorkingDirectory));
            ActiveTab = Tabs[Math.Clamp(activeTabIndex, 0, Tabs.Count - 1)];
            OnPropertyChanged(nameof(HasAtLeastOneTab));
            OnPropertyChanged(nameof(TabCountText));
        }
        finally
        {
            _loading = false;
        }
    }

    public void ApplyDirectoryInfo(
        string detectionText,
        string suggestedPath,
        IEnumerable<TerminalDirectorySuggestion> suggestions)
    {
        _suggestedDirectories.Clear();
        _suggestedDirectories.AddRange(suggestions);
        DetectionText = detectionText;
        OnPropertyChanged(nameof(SuggestedDirectories));
        OnPropertyChanged(nameof(HasSuggestions));

        if (!string.IsNullOrWhiteSpace(WorkingDirectory) || string.IsNullOrWhiteSpace(suggestedPath))
        {
            return;
        }

        WorkingDirectory = suggestedPath;
        SelectedSuggestion = _suggestedDirectories.FirstOrDefault(candidate =>
            string.Equals(candidate.Path, suggestedPath, StringComparison.OrdinalIgnoreCase));
    }

    public TerminalTabEdit AddTab(string command = "", string argsText = "", string pathOverride = "")
    {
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
        if (!_loading)
        {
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
}

