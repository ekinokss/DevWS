using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;

namespace DevWS.Editor;

public enum CaptureMode
{
    NewWorkspace,
    UpdateSelectedWorkspace
}

public partial class CaptureCurrentDesktopWindow : Window, INotifyPropertyChanged
{
    private readonly CaptureRunner _runner;
    private readonly bool _isDevelopmentConfig;
    private readonly string _configPath;
    private readonly CapturePreviewData? _initialPreview;
    private readonly IReadOnlyDictionary<string, CaptureDirectorySuggestion> _directoryCache;
    private readonly string _preferredSetId;
    private CapturePreviewData? _preview;
    private CaptureSetOption? _selectedTarget;
    private CaptureApplicationRow? _selectedApplication;
    private CaptureTerminalRow? _selectedTerminal;
    private bool _createNewWorkspace;
    private string _newSetId = "";
    private bool _makeDefault;
    private string _statusText = "Finding open windows and displays...";
    private bool _isBusy;
    private bool _isDiscovering = true;
    private bool _hasDiscoveryError;
    private string _discoveryErrorText = "";
    private bool _loading;
    private bool _syncingSelection;
    private CancellationTokenSource? _directoryCts;
    private CancellationTokenSource? _discoveryCts;
    private bool _isEnrichingDirectories;
    private readonly List<(CaptureTerminalRow Terminal, TerminalTabEdit Tab)> _bulkShellTabs = new();

    public CaptureCurrentDesktopWindow(
        CaptureRunner runner,
        CaptureMode mode = CaptureMode.UpdateSelectedWorkspace,
        bool isDevelopmentConfig = false,
        string? configPath = null,
        CapturePreviewData? initialPreview = null,
        IReadOnlyDictionary<string, CaptureDirectorySuggestion>? directoryCache = null,
        string? preferredSetId = null)
    {
        _runner = runner;
        _createNewWorkspace = mode == CaptureMode.NewWorkspace;
        _isDevelopmentConfig = isDevelopmentConfig;
        _configPath = configPath ?? "";
        _initialPreview = initialPreview;
        _directoryCache = directoryCache ?? new Dictionary<string, CaptureDirectorySuggestion>(StringComparer.OrdinalIgnoreCase);
        _preferredSetId = preferredSetId ?? "";
        InitializeComponent();
        DataContext = this;
        SourceInitialized += (_, _) => WindowTheme.ApplyDarkTitleBar(this);
        Loaded += Window_Loaded;
        Closed += (_, _) =>
        {
            _directoryCts?.Cancel();
            _discoveryCts?.Cancel();
        };
        UpdateWindowTitle();
    }

    public CapturePreviewData? LastPreview => _preview;
    public bool IsEnrichingDirectories => _isEnrichingDirectories;

    public event PropertyChangedEventHandler? PropertyChanged;

    public ObservableCollection<CaptureApplicationRow> Applications { get; } = new();
    public ObservableCollection<CaptureTerminalRow> Terminals { get; } = new();
    public ObservableCollection<CaptureSetOption> TargetSets { get; } = new();

    public string SavedSetId { get; private set; } = "";

    public bool CanUndoBulkShellTabs => _bulkShellTabs.Count > 0;

    public bool TemporaryConfigVisible => _isDevelopmentConfig;
    public string TemporaryConfigText => string.IsNullOrWhiteSpace(_configPath)
        ? "Temporary configuration. Production is not touched."
        : $"Temporary configuration — saving writes to {_configPath}, not your production workspace.";

    public CaptureSetOption? SelectedTarget
    {
        get => _selectedTarget;
        set
        {
            if (!Set(ref _selectedTarget, value))
            {
                return;
            }

            NotifySaveState();
            OnPropertyChanged(nameof(ShowNewSetName));
            OnPropertyChanged(nameof(CaptureModeTitle));
            OnPropertyChanged(nameof(CaptureModeSummary));
            OnPropertyChanged(nameof(CaptureModePill));
            OnPropertyChanged(nameof(TargetWorkspaceLabel));
            OnPropertyChanged(nameof(TargetWorkspaceValue));
            UpdateNewSetBox();
            UpdateWindowTitle();

            if (!_loading)
            {
                ApplyTargetPolicies();
            }
        }
    }

    public CaptureApplicationRow? SelectedApplication
    {
        get => _selectedApplication;
        set
        {
            if (!Set(ref _selectedApplication, value))
            {
                return;
            }

            if (!_syncingSelection && value is not null)
            {
                _syncingSelection = true;
                SelectedTerminal = null;
                _syncingSelection = false;
                SelectCanvasWindow(value.FirstWindowId);
            }

            if (value is not null)
            {
                BringRowIntoView(ApplicationsList, value);
            }
        }
    }

    public CaptureTerminalRow? SelectedTerminal
    {
        get => _selectedTerminal;
        set
        {
            if (!Set(ref _selectedTerminal, value))
            {
                return;
            }

            if (!_syncingSelection && value is not null)
            {
                _syncingSelection = true;
                SelectedApplication = null;
                _syncingSelection = false;
                SelectCanvasWindow(value.Hwnd);
            }

            if (value is not null)
            {
                BringRowIntoView(TerminalsList, value);
            }
        }
    }

    public string NewSetId
    {
        get => _newSetId;
        set
        {
            if (Set(ref _newSetId, value))
            {
                OnPropertyChanged(nameof(TargetWorkspaceValue));
                NotifySaveState();
            }
        }
    }

    public bool MakeDefault
    {
        get => _makeDefault;
        set => Set(ref _makeDefault, value);
    }

    public string StatusText
    {
        get => _statusText;
        private set => Set(ref _statusText, value);
    }

    public bool IsBusy
    {
        get => _isBusy;
        private set
        {
            if (Set(ref _isBusy, value))
            {
                NotifySaveState();
                OnPropertyChanged(nameof(CanRetry));
            }
        }
    }

    public bool IsDiscovering
    {
        get => _isDiscovering;
        private set
        {
            if (Set(ref _isDiscovering, value))
            {
                NotifySaveState();
                OnPropertyChanged(nameof(CanRetry));
                OnPropertyChanged(nameof(CanConfigure));
                OnPropertyChanged(nameof(ShowNewSetName));
            }
        }
    }

    public bool HasDiscoveryError
    {
        get => _hasDiscoveryError;
        private set
        {
            if (Set(ref _hasDiscoveryError, value))
            {
                OnPropertyChanged(nameof(CanRetry));
                OnPropertyChanged(nameof(CanConfigure));
                OnPropertyChanged(nameof(ShowNewSetName));
            }
        }
    }

    public string DiscoveryErrorText
    {
        get => _discoveryErrorText;
        private set => Set(ref _discoveryErrorText, value);
    }

    public bool CanRetry => HasDiscoveryError && !IsDiscovering && !IsBusy;
    public bool CanConfigure => !IsDiscovering && !HasDiscoveryError;
    public bool CreateNewWorkspace
    {
        get => _createNewWorkspace;
        set
        {
            if (!Set(ref _createNewWorkspace, value))
            {
                return;
            }

            OnPropertyChanged(nameof(UpdateExistingWorkspace));
            OnPropertyChanged(nameof(ShowNewSetName));
            OnPropertyChanged(nameof(PrimaryButtonText));
            OnPropertyChanged(nameof(CaptureModeTitle));
            OnPropertyChanged(nameof(CaptureModeSummary));
            OnPropertyChanged(nameof(CaptureModePill));
            OnPropertyChanged(nameof(TargetWorkspaceLabel));
            OnPropertyChanged(nameof(TargetWorkspaceValue));
            NotifySaveState();

            if (!value && SelectedTarget is null)
            {
                SelectPreferredTarget();
            }

            UpdateNewSetBox();
            UpdateWindowTitle();

            if (!_loading)
            {
                ApplyTargetPolicies();
                RefreshPreviewCanvas();
            }
        }
    }

    public bool UpdateExistingWorkspace
    {
        get => !_createNewWorkspace;
        set
        {
            if (value)
            {
                CreateNewWorkspace = false;
            }
        }
    }

    public string PrimaryButtonText => CreateNewWorkspace ? "Create workspace" : "Update workspace";
    public bool ShowNewSetName => CanConfigure && CreateNewWorkspace;

    public string CaptureModeTitle => CreateNewWorkspace
        ? "Capture new workspace"
        : "Update selected workspace";

    public string CaptureModeSummary => CreateNewWorkspace
        ? "Creates an independent workspace. Existing workspace policies, dedicated definitions and managed-window definitions are not inherited."
        : SelectedTarget is null
            ? "Updates the selected workspace. Choose a target workspace."
            : $"Updates '{SelectedTarget.Id}'. Its existing policies and definitions apply.";

    public string CaptureModePill => CreateNewWorkspace ? "NEW" : "UPDATE";

    public string TargetWorkspaceLabel => CreateNewWorkspace ? "New workspace name" : "Selected workspace";
    public string TargetWorkspaceValue => CreateNewWorkspace
        ? (string.IsNullOrWhiteSpace(NewSetId) ? "(name required)" : NewSetId)
        : SelectedTarget?.Id ?? "(choose a workspace)";

    public bool CanSave
    {
        get
        {
            if (IsBusy || IsDiscovering || HasDiscoveryError || _preview is null)
            {
                return false;
            }

            if (!_preview.TopologyAvailable || string.IsNullOrWhiteSpace(_preview.TopologyFingerprint))
            {
                return false;
            }

            if (CreateNewWorkspace)
            {
                if (!Regex.IsMatch(NewSetId.Trim(), "^[A-Za-z0-9._-]+$"))
                {
                    return false;
                }
            }
            else if (SelectedTarget is null || string.IsNullOrWhiteSpace(SelectedTarget.Id))
            {
                return false;
            }

            var apps = Applications.Where(row => row.Include).ToArray();
            var terminals = Terminals.Where(row => row.Include).ToArray();

            return (apps.Length > 0 || terminals.Length > 0) &&
                   apps.All(row => row.CanSaveRow) &&
                   terminals.All(row => !row.HasPathProblem &&
                                        row.TabsEditor.Tabs.Count > 0);
        }
    }

    public IReadOnlyList<CaptureTerminalRow> ProblemTerminals =>
        Terminals.Where(row => row.Include && row.HasPathProblem).ToArray();

    public bool HasValidationWarnings => ProblemTerminals.Count > 0;

    public string ValidationWarningText
    {
        get
        {
            var terminals = ProblemTerminals;
            if (terminals.Count == 0)
            {
                return "";
            }

            var verb = terminals.Count == 1 ? "needs" : "need";
            return $"{FormatTerminalNames(terminals)} {verb} a valid working directory before this workspace can be saved.";
        }
    }

    public string SaveDisabledExplanation
    {
        get
        {
            if (CanSave)
            {
                return "";
            }

            var terminals = ProblemTerminals;
            if (terminals.Count > 0)
            {
                var verb = terminals.Count == 1 ? "needs" : "need";
                return $"Save is disabled: {FormatTerminalNames(terminals)} {verb} a valid working directory.";
            }

            if (IsDiscovering || IsBusy)
            {
                return "Save is disabled while desktop discovery is running.";
            }

            if (HasDiscoveryError)
            {
                return "Save is disabled because desktop discovery failed. Retry the capture.";
            }

            if (_preview is null)
            {
                return "Save is disabled until a desktop capture is available.";
            }

            if (SelectedTarget is null)
            {
                return "Save is disabled: choose a workspace target.";
            }

            if (!_preview.TopologyAvailable || string.IsNullOrWhiteSpace(_preview.TopologyFingerprint))
            {
                return "Save is disabled: monitor topology is unavailable. Retry the capture.";
            }

            if (CreateNewWorkspace && !Regex.IsMatch(NewSetId.Trim(), "^[A-Za-z0-9._-]+$"))
            {
                return "Save is disabled: enter a workspace name using letters, digits, '.', '_' or '-'.";
            }

            if (!CreateNewWorkspace && SelectedTarget is null)
            {
                return "Save is disabled: choose the workspace to update.";
            }

            var apps = Applications.Where(row => row.Include).ToArray();
            var includedTerminals = Terminals.Where(row => row.Include).ToArray();

            if (apps.Length == 0 && includedTerminals.Length == 0)
            {
                return "Save is disabled: include at least one application or terminal.";
            }

            if (apps.Any(row => row.RequiresDedicatedConversion))
            {
                return "Save is disabled: confirm 'Convert to shared managed windows' for the dedicated application.";
            }

            if (apps.Any(row => !row.CanInclude))
            {
                return "Save is disabled: one or more included applications cannot be added to this set.";
            }

            if (includedTerminals.Any(row => row.TabsEditor.Tabs.Count == 0))
            {
                return "Save is disabled: every included terminal needs at least one tab.";
            }

            return "Save is disabled until the current selection is valid.";
        }
    }

    public bool HasSaveDisabledExplanation => !string.IsNullOrEmpty(SaveDisabledExplanation);

    private static string FormatTerminalNames(IReadOnlyList<CaptureTerminalRow> terminals)
    {
        const int limit = 3;
        var names = terminals
            .Take(limit)
            .Select(row =>
            {
                var name = row.DisplayName;
                return name.Length <= 60 ? $"\"{name}\"" : $"\"{name[..57]}...\"";
            })
            .ToArray();

        var suffix = terminals.Count > limit
            ? $" and {terminals.Count - limit} more"
            : "";

        if (names.Length == 1)
        {
            return names[0] + suffix;
        }

        return string.Join(", ", names) + suffix;
    }

    private void NotifySaveState()
    {
        OnPropertyChanged(nameof(CanSave));
        OnPropertyChanged(nameof(ProblemTerminals));
        OnPropertyChanged(nameof(HasValidationWarnings));
        OnPropertyChanged(nameof(ValidationWarningText));
        OnPropertyChanged(nameof(SaveDisabledExplanation));
        OnPropertyChanged(nameof(HasSaveDisabledExplanation));
    }

    private async void Window_Loaded(object sender, RoutedEventArgs e)
    {
        if (_initialPreview is not null)
        {
            ApplyPreview(_initialPreview, TimeSpan.Zero, "recent desktop snapshot");
            IsDiscovering = false;
            IsBusy = false;
            NotifySaveState();
            StartDirectoryEnrichment();
            return;
        }

        await DiscoverAsync();
        StartDirectoryEnrichment();
    }

    private async Task DiscoverAsync()
    {
        if (IsDiscovering && _preview is not null)
        {
            return;
        }

        _discoveryCts?.Cancel();
        _discoveryCts?.Dispose();
        _discoveryCts = new CancellationTokenSource();
        var discoveryToken = _discoveryCts.Token;

        IsDiscovering = true;
        IsBusy = true;
        HasDiscoveryError = false;
        DiscoveryErrorText = "";
        StatusText = "Finding open windows and displays...";
        _preview = null;
        _loading = true;

        try
        {
            SelectedTarget = null;
            SelectedApplication = null;
            SelectedTerminal = null;
            TargetSets.Clear();
            Applications.Clear();
            Terminals.Clear();

            var watch = Stopwatch.StartNew();
            var preview = await _runner.PreviewBasicAsync(discoveryToken);
            watch.Stop();
            ApplyPreview(preview, watch.Elapsed, null);
        }
        catch (OperationCanceledException)
        {
            _loading = false;
        }
        catch (Exception ex)
        {
            _loading = false;
            HasDiscoveryError = true;
            DiscoveryErrorText = ex.Message;
            StatusText = "Could not discover the desktop.";
        }
        finally
        {
            _loading = false;
            IsBusy = false;
            IsDiscovering = false;
            NotifySaveState();
        }
    }

    private void ApplyPreview(CapturePreviewData preview, TimeSpan elapsed, string? sourceNote)
    {
        _loading = true;

        try
        {
            SelectedTarget = null;
            SelectedApplication = null;
            SelectedTerminal = null;
            TargetSets.Clear();
            Applications.Clear();
            Terminals.Clear();
            _bulkShellTabs.Clear();
            OnPropertyChanged(nameof(CanUndoBulkShellTabs));
            _preview = preview;

            foreach (var set in preview.Sets)
            {
                TargetSets.Add(set);
            }

            if (TargetSets.Count == 0 && !string.IsNullOrWhiteSpace(_preferredSetId))
            {
                TargetSets.Add(new CaptureSetOption { Id = _preferredSetId });
            }

            if (!CreateNewWorkspace)
            {
                SelectPreferredTarget();
            }
            else
            {
                SelectedTarget = null;
            }

            OnPropertyChanged(nameof(CreateNewWorkspace));
            OnPropertyChanged(nameof(UpdateExistingWorkspace));
            OnPropertyChanged(nameof(ShowNewSetName));
            OnPropertyChanged(nameof(PrimaryButtonText));
            OnPropertyChanged(nameof(CaptureModeTitle));
            OnPropertyChanged(nameof(CaptureModeSummary));
            OnPropertyChanged(nameof(CaptureModePill));
            OnPropertyChanged(nameof(TargetWorkspaceLabel));
            UpdateWindowTitle();
            NewSetId = preview.SuggestedSetId;

            foreach (var application in preview.Applications)
            {
                application.PropertyChanged -= Row_PropertyChanged;
                application.PropertyChanged += Row_PropertyChanged;

                foreach (var managedWindow in application.ManagedWindows)
                {
                    managedWindow.PropertyChanged -= Row_PropertyChanged;
                    managedWindow.PropertyChanged += Row_PropertyChanged;
                }

                Applications.Add(application);
            }

            foreach (var terminal in preview.Terminals)
            {
                terminal.PropertyChanged -= Row_PropertyChanged;
                terminal.PropertyChanged += Row_PropertyChanged;
                Terminals.Add(terminal);

                if (!terminal.Managed &&
                    _directoryCache.TryGetValue(CaptureTerminalRow.DirectoryCacheKey(terminal.Hwnd, terminal.Title), out var cached))
                {
                    terminal.ApplyDirectoryInfo(cached);
                }
            }

            _loading = false;
            ApplyTargetPolicies();
            RefreshPreviewCanvas();
            SelectedApplication = Applications.FirstOrDefault(row => row.Include);
            FitPreview();

            var topologyNote = preview.TopologyAvailable
                ? ""
                : " Monitor topology is unavailable, so saving is disabled.";
            var applicationLabel = Applications.Count == 1 ? "application" : "applications";
            var terminalLabel = Terminals.Count == 1 ? "terminal window" : "terminal windows";
            var timing = elapsed > TimeSpan.Zero ? $" in {elapsed.TotalSeconds:0.0}s" : "";
            var pendingNote = preview.CwdPending
                ? " Working directories are loading in the background."
                : "";

            StatusText = sourceNote is null
                ? $"Found {Applications.Count} {applicationLabel} and {Terminals.Count} {terminalLabel}{timing}. Review the selection, then save the workspace.{pendingNote}{topologyNote}"
                : $"Using the {sourceNote}: {Applications.Count} {applicationLabel} and {Terminals.Count} {terminalLabel}. Review the selection, then save the workspace.{pendingNote}{topologyNote}";

            UpdateNewSetBox();
        }
        finally
        {
            _loading = false;
        }
    }

    private void StartDirectoryEnrichment()
    {
        _directoryCts?.Cancel();
        _directoryCts?.Dispose();
        _directoryCts = new CancellationTokenSource();

        var terminals = Terminals
            .OrderByDescending(terminal => ReferenceEquals(terminal, SelectedTerminal))
            .ThenByDescending(terminal => terminal.Include)
            .ToArray();

        var needsDirectoryInfo = terminals.Any(terminal =>
            string.Equals(terminal.CwdStatus, "pending", StringComparison.OrdinalIgnoreCase) ||
            string.Equals(terminal.DefaultPathStatus, "pending", StringComparison.OrdinalIgnoreCase) ||
            terminal.TabsEditor.Tabs.Any(tab =>
                string.Equals(tab.LiveStatus, "pending", StringComparison.OrdinalIgnoreCase)));
        var needsTopology = _preview?.TopologyAvailable != true;

        if (!needsDirectoryInfo && !needsTopology)
        {
            var ready = terminals.Count(terminal => terminal.TabsEditor.IsWorkingDirectoryVerifiedLive);
            StatusText = terminals.Length == 0
                ? "Review the selection, then save the workspace."
                : $"Verified live directories for {ready} of {terminals.Length} terminal(s); saved fallbacks are marked. Review the selection, then save the workspace.";
            NotifySaveState();
            return;
        }

        _ = EnrichDirectoriesAsync(terminals, _directoryCts.Token);
    }

    private async Task EnrichDirectoriesAsync(
        IReadOnlyList<CaptureTerminalRow> terminals,
        CancellationToken cancellationToken)
    {
        _isEnrichingDirectories = true;

        try
        {
            var discovery = await _runner.DiscoverDirectoriesAsync(terminals, cancellationToken);

            if (cancellationToken.IsCancellationRequested)
            {
                return;
            }

            ApplyTopologyUpdate(discovery.Topology);

            var byHwnd = discovery.Suggestions
                .GroupBy(suggestion => suggestion.Hwnd, StringComparer.OrdinalIgnoreCase)
                .ToDictionary(group => group.Key, group => group.First(), StringComparer.OrdinalIgnoreCase);

            foreach (var terminal in terminals
                .OrderByDescending(terminal => ReferenceEquals(terminal, SelectedTerminal))
                .ThenByDescending(terminal => terminal.Include))
            {
                if (byHwnd.TryGetValue(terminal.Hwnd, out var suggestion))
                {
                    terminal.ApplyDirectoryInfo(suggestion);
                }
            }

            var ready = terminals.Count(terminal => terminal.TabsEditor.IsWorkingDirectoryVerifiedLive);
            var topologyNote = _preview?.TopologyAvailable == true
                ? ""
                : " Monitor topology is still unavailable; save remains disabled.";
            StatusText = terminals.Count == 0
                ? $"Review the selection, then save the workspace.{topologyNote}"
                : $"Verified live directories for {ready} of {terminals.Count} terminal(s); saved fallbacks are marked. Review the selection, then save the workspace.{topologyNote}";
            NotifySaveState();
            UpdateNewSetBox();
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            try
            {
                var topologyOnly = await _runner.DiscoverDirectoriesAsync(
                    Array.Empty<CaptureTerminalRow>(),
                    cancellationToken);
                ApplyTopologyUpdate(topologyOnly.Topology);
            }
            catch
            {
            }

            StatusText = $"Working directories are unavailable for now: {ex.Message}";
            NotifySaveState();
        }
        finally
        {
            _isEnrichingDirectories = false;
        }
    }

    private void ApplyTopologyUpdate(CaptureTopologyUpdate topology)
    {
        if (_preview is null || !topology.Available || string.IsNullOrWhiteSpace(topology.Fingerprint))
        {
            return;
        }

        _preview.TopologyFingerprint = topology.Fingerprint;
        _preview.TopologyAvailable = true;
        _preview.CwdPending = false;

        if (topology.Monitors.Count > 0)
        {
            _preview.Monitors = topology.Monitors;
        }

        if (topology.VirtualScreenRect is not null)
        {
            _preview.VirtualScreenRect = topology.VirtualScreenRect;
        }

        RefreshPreviewCanvas();
        FitPreview();
        NotifySaveState();
    }

    private async void RetryButton_Click(object sender, RoutedEventArgs e)
    {
        await DiscoverAsync();
        StartDirectoryEnrichment();
    }

    private void Row_PropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (_loading)
        {
            return;
        }

        NotifySaveState();

        if (e.PropertyName is nameof(CaptureApplicationRow.Include)
            or nameof(CaptureTerminalRow.Include)
            or nameof(CaptureApplicationRow.ManageWindows)
            or nameof(CaptureApplicationRow.AppManaged)
            or nameof(CaptureApplicationRow.RestorePosition)
            or nameof(CaptureManagedWindowRow.Included)
            or nameof(CaptureManagedWindowRow.Name))
        {
            RefreshPreviewCanvas();
        }
    }

    private void TargetSetCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        UpdateNewSetBox();
    }

    private void SelectPreferredTarget()
    {
        if (TargetSets.Count == 0)
        {
            return;
        }

        var preferred = !string.IsNullOrWhiteSpace(_preferredSetId)
            ? TargetSets.FirstOrDefault(set => string.Equals(set.Id, _preferredSetId, StringComparison.OrdinalIgnoreCase))
            : null;
        preferred ??= TargetSets.FirstOrDefault();

        if (preferred is null)
        {
            return;
        }

        _selectedTarget = preferred;
        OnPropertyChanged(nameof(SelectedTarget));
    }

    private void UpdateNewSetBox()
    {
        if (NewSetIdBox is null)
        {
            return;
        }

        NewSetIdBox.IsEnabled = CreateNewWorkspace;
    }

    private void UpdateWindowTitle()
    {
        Title = CreateNewWorkspace
            ? "Capture New Workspace — DevWS"
            : $"Update Workspace — {SelectedTarget?.Id ?? "choose a workspace"} — DevWS";
    }

    private void ApplyTargetPolicies()
    {
        var targetSetId = CreateNewWorkspace ? null : SelectedTarget?.Id;

        foreach (var application in Applications)
        {
            application.ApplyCaptureMode(targetSetId, CreateNewWorkspace);
        }

        OnPropertyChanged(nameof(CaptureModeTitle));
        OnPropertyChanged(nameof(CaptureModeSummary));
        OnPropertyChanged(nameof(CaptureModePill));
        OnPropertyChanged(nameof(TargetWorkspaceLabel));
        OnPropertyChanged(nameof(TargetWorkspaceValue));
        UpdateWindowTitle();
        NotifySaveState();
        RefreshPreviewCanvas();
    }

    private void RefreshPreviewCanvas()
    {
        if (_preview is null || PreviewCanvas is null)
        {
            return;
        }

        var items = new List<ProjectedItem>();

        foreach (var application in Applications)
        {
            if (!application.Include)
            {
                continue;
            }

            var includedHwnds = application.ManageWindows
                ? application.ManagedWindows.Where(row => row.Included).Select(row => row.Hwnd).ToHashSet(StringComparer.OrdinalIgnoreCase)
                : null;

            foreach (var window in application.Windows)
            {
                if (window.Rect is null)
                {
                    continue;
                }

                if (includedHwnds is not null && !includedHwnds.Contains(window.Hwnd))
                {
                    continue;
                }

                var managedRow = application.ManageWindows
                    ? application.ManagedWindows.FirstOrDefault(row => string.Equals(row.Hwnd, window.Hwnd, StringComparison.OrdinalIgnoreCase))
                    : null;

                items.Add(new ProjectedItem
                {
                    ItemId = window.Hwnd,
                    Label = managedRow is not null && !string.IsNullOrWhiteSpace(managedRow.Name)
                        ? managedRow.Name
                        : string.IsNullOrWhiteSpace(application.DisplayName) ? application.ProcessName : application.DisplayName,
                    Type = application.ManageWindows ? "app-window" : "app",
                    Enabled = application.Include,
                    WindowHandling = application.WindowHandling,
                    Rect = window.Rect,
                    Source = application.Include ? "relative" : "fallback",
                    GeometryControlledByApp = false,
                    EditableGeometry = false
                });
            }
        }

        foreach (var terminal in Terminals)
        {
            if (!terminal.Include || terminal.Rect is null)
            {
                continue;
            }

            items.Add(new ProjectedItem
            {
                ItemId = terminal.Hwnd,
                Label = terminal.DisplayName,
                Type = "terminal",
                Enabled = terminal.Include,
                WindowHandling = "single",
                Rect = terminal.Rect,
                Source = terminal.Include ? "profile" : "fallback",
                GeometryControlledByApp = false,
                EditableGeometry = false
            });
        }

        var selectedId = SelectedApplication?.FirstWindowId ?? SelectedTerminal?.Hwnd;

        _syncingSelection = true;
        PreviewCanvas.SetData(_preview.Monitors, items, _preview.VirtualScreenRect, null);
        if (!string.IsNullOrWhiteSpace(selectedId))
        {
            PreviewCanvas.SelectItemById(selectedId);
        }
        _syncingSelection = false;
    }

    private void FitPreview()
    {
        if (PreviewCanvas is null)
        {
            return;
        }

        PreviewCanvas.UpdateLayout();
        PreviewCanvas.Fit();
    }

    private void FitPreviewButton_Click(object sender, RoutedEventArgs e)
    {
        FitPreview();
    }

    private void PreviewCanvas_SelectionChanged(object? sender, EventArgs e)
    {
        if (_syncingSelection || _preview is null || PreviewCanvas is null)
        {
            return;
        }

        var itemId = PreviewCanvas.SelectedItemId;
        if (string.IsNullOrWhiteSpace(itemId))
        {
            return;
        }

        var application = Applications.FirstOrDefault(row =>
            row.Windows.Any(window => string.Equals(window.Hwnd, itemId, StringComparison.OrdinalIgnoreCase)));

        if (application is not null)
        {
            _syncingSelection = true;
            SelectedTerminal = null;
            SelectedApplication = application;
            _syncingSelection = false;
            BringRowIntoView(ApplicationsList, application);
            return;
        }

        var terminal = Terminals.FirstOrDefault(row =>
            string.Equals(row.Hwnd, itemId, StringComparison.OrdinalIgnoreCase));

        if (terminal is not null)
        {
            _syncingSelection = true;
            SelectedApplication = null;
            SelectedTerminal = terminal;
            _syncingSelection = false;
            BringRowIntoView(TerminalsList, terminal);
        }
    }

    private void BringRowIntoView(ListBox list, object item)
    {
        if (list is null)
        {
            return;
        }

        Dispatcher.BeginInvoke(
            new Action(() =>
            {
                list.UpdateLayout();
                if (list.ItemContainerGenerator.ContainerFromItem(item) is FrameworkElement container)
                {
                    container.BringIntoView();
                }
            }),
            DispatcherPriority.Background);
    }

    private void SelectCanvasWindow(string itemId)
    {
        if (PreviewCanvas is null || string.IsNullOrWhiteSpace(itemId))
        {
            return;
        }

        var prior = _syncingSelection;
        _syncingSelection = true;
        PreviewCanvas.SelectItemById(itemId);
        _syncingSelection = prior;
    }

    private void IncludeAllApplications_Click(object sender, RoutedEventArgs e)
    {
        foreach (var application in Applications.Where(row => row.CanInclude))
        {
            application.Include = true;
        }
    }

    private void ClearApplications_Click(object sender, RoutedEventArgs e)
    {
        foreach (var application in Applications)
        {
            application.Include = false;
        }
    }

    private void AddShellTabToIncluded_Click(object sender, RoutedEventArgs e)
    {
        var terminals = Terminals.Where(row => row.Include).ToArray();

        if (terminals.Length == 0)
        {
            StatusText = "Include at least one terminal before adding a shell tab.";
            return;
        }

        _bulkShellTabs.Clear();

        foreach (var terminal in terminals)
        {
            var tab = terminal.TabsEditor.AddShellTab();
            _bulkShellTabs.Add((terminal, tab));
        }

        OnPropertyChanged(nameof(CanUndoBulkShellTabs));
        StatusText = $"Added a shell tab to {terminals.Length} terminal(s). Undo is available.";
    }

    private void UndoAddShellTab_Click(object sender, RoutedEventArgs e)
    {
        if (_bulkShellTabs.Count == 0)
        {
            return;
        }

        var removed = 0;

        foreach (var entry in _bulkShellTabs)
        {
            if (entry.Terminal.TabsEditor.Tabs.Contains(entry.Tab) &&
                entry.Terminal.TabsEditor.Tabs.Count > 1)
            {
                entry.Terminal.TabsEditor.RemoveTab(entry.Tab);
                removed++;
            }
        }

        _bulkShellTabs.Clear();
        OnPropertyChanged(nameof(CanUndoBulkShellTabs));
        StatusText = $"Removed {removed} shell tab(s) added by the last bulk action.";
    }

    private void SelectTerminalCard(CaptureTerminalRow terminal)
    {
        SelectedTerminal = terminal;
        TerminalsList.SelectedItem = terminal;
    }

    private void ReviewFirstTerminal_Click(object sender, RoutedEventArgs e)
    {
        ReviewFirstProblemTerminal();
    }

    private void ValidationWarning_Click(object sender, MouseButtonEventArgs e)
    {
        ReviewFirstProblemTerminal();
        e.Handled = true;
    }

    private void ReviewFirstProblemTerminal()
    {
        var terminal = Terminals.FirstOrDefault(row => row.Include && row.HasPathProblem)
            ?? Terminals.FirstOrDefault(row => row.HasPathProblem);

        if (terminal is null)
        {
            return;
        }

        SelectTerminalCard(terminal);
        terminal.IsExpanded = true;
        BringRowIntoView(TerminalsList, terminal);

        Dispatcher.BeginInvoke(
            new Action(() =>
            {
                if (TerminalsList.ItemContainerGenerator.ContainerFromItem(terminal) is not DependencyObject container)
                {
                    return;
                }

                var box = FindVisualChild<TextBox>(container);
                if (box is not null)
                {
                    box.Focus();
                    box.SelectAll();
                }
            }),
            DispatcherPriority.ContextIdle);
    }

    private static T? FindVisualChild<T>(DependencyObject parent) where T : DependencyObject
    {
        var count = VisualTreeHelper.GetChildrenCount(parent);
        for (var i = 0; i < count; i++)
        {
            var child = VisualTreeHelper.GetChild(parent, i);
            if (child is T match)
            {
                return match;
            }

            var nested = FindVisualChild<T>(child);
            if (nested is not null)
            {
                return nested;
            }
        }

        return null;
    }

    private void TerminalName_Click(object sender, MouseButtonEventArgs e)
    {
        if (sender is FrameworkElement { DataContext: CaptureTerminalRow terminal })
        {
            SelectTerminalCard(terminal);
            terminal.IsExpanded = true;
            e.Handled = true;
        }
    }

    private void TerminalExpandButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { DataContext: CaptureTerminalRow terminal })
        {
            SelectTerminalCard(terminal);
            terminal.IsExpanded = !terminal.IsExpanded;
        }
    }

    private void TerminalEditButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { DataContext: CaptureTerminalRow terminal })
        {
            SelectTerminalCard(terminal);
            terminal.IsExpanded = true;
        }
    }

    private async void SaveButton_Click(object sender, RoutedEventArgs e)
    {
        if (!CanSave || _preview is null)
        {
            StatusText = "Choose at least one application or terminal and complete every selected terminal path.";
            return;
        }

        var newSetId = NewSetId.Trim();
        if (CreateNewWorkspace && !Regex.IsMatch(newSetId, "^[A-Za-z0-9._-]+$"))
        {
            StatusText = "The workspace name may contain only letters, digits, '.', '_' and '-'.";
            return;
        }

        if (!CreateNewWorkspace && (SelectedTarget is null || string.IsNullOrWhiteSpace(SelectedTarget.Id)))
        {
            StatusText = "Choose the existing workspace to update.";
            return;
        }

        var applications = Applications.Where(row => row.Include).ToArray();
        var terminals = Terminals.Where(row => row.Include).ToArray();

        if (applications.Length == 0 && terminals.Length == 0)
        {
            StatusText = "Select at least one application or terminal.";
            return;
        }

        var targetName = CreateNewWorkspace ? newSetId : SelectedTarget!.Id;
        var actionText = CreateNewWorkspace ? "Create" : "Update";
        var unmarkedManagedApps = applications
            .Where(application => application.ManageWindows)
            .Where(application => string.Equals(application.ManagedWindowAssignment, "strict", StringComparison.OrdinalIgnoreCase))
            .Where(application => application.ManagedWindows.Count(window => window.Included) > 1)
            .Where(application => application.ManagedWindows
                .Where(window => window.Included)
                .Any(window => string.IsNullOrWhiteSpace(window.TitleMatchValue)))
            .Select(application => string.IsNullOrWhiteSpace(application.DisplayName)
                ? application.ProcessName
                : application.DisplayName)
            .ToArray();
        var identityNote = unmarkedManagedApps.Length == 0
            ? ""
            : $"\n\nWarning: {string.Join(", ", unmarkedManagedApps)} uses Strict managed-window assignment without persistent title markers. Strict can only claim a sole unmarked window and may refuse after reboot. Choose Flexible assignment to match remaining windows by saved geometry, or set a unique title marker per window.";
        var confirmed = EditorDialog.ShowConfirm(
            this,
            $"{actionText} workspace",
            $"{actionText} workspace '{targetName}' with {applications.Length} application(s) and {terminals.Length} terminal(s)?\n\n" +
            "Only the configuration file is written. Live windows are not launched, closed, focused or moved." +
            identityNote,
            $"{actionText} workspace",
            "Cancel");

        if (!confirmed)
        {
            return;
        }

        var payload = new Dictionary<string, object?>
        {
            ["baseSha256"] = _preview.BaseSha256,
            ["topologyFingerprint"] = _preview.TopologyFingerprint,
            ["setId"] = CreateNewWorkspace ? null : SelectedTarget!.Id,
            ["newSetId"] = CreateNewWorkspace ? newSetId : null,
            ["makeDefault"] = MakeDefault,
            ["applications"] = applications.Select(application =>
            {
                var selectedWindows = application.Windows.AsEnumerable();

                if (application.ManageWindows)
                {
                    var included = application.ManagedWindows
                        .Where(window => window.Included)
                        .Select(window => window.Hwnd)
                        .ToHashSet(StringComparer.OrdinalIgnoreCase);
                    selectedWindows = selectedWindows.Where(window => included.Contains(window.Hwnd));
                }

                return new Dictionary<string, object?>
                {
                    ["candidateId"] = application.CandidateId,
                    ["windows"] = selectedWindows.Select(window => new Dictionary<string, object?>
                    {
                        ["hwnd"] = window.Hwnd,
                        ["pid"] = window.Pid
                    }).ToArray(),
                    ["windowHandling"] = application.WindowHandling,
                    ["managedWindowAssignment"] = application.ManageWindows ? application.ManagedWindowAssignment : null,
                    ["externalSession"] = application.AppManaged,
                    ["managedWindows"] = application.ManageWindows
                        ? application.ManagedWindows
                            .Where(window => window.Included)
                            .Select(window => new Dictionary<string, object?>
                            {
                                ["hwnd"] = window.Hwnd,
                                ["windowId"] = window.ExistingWindowId,
                                ["name"] = window.Name.Trim(),
                                ["titleMatchKind"] = window.TitleMatchKind,
                                ["titleMatchValue"] = window.TitleMatchValue.Trim()
                            })
                            .ToArray()
                        : null
                };
            }).ToArray(),
            ["terminals"] = terminals.Select(terminal => new Dictionary<string, object?>
            {
                ["hwnd"] = terminal.Hwnd,
                ["pid"] = terminal.Pid,
                ["path"] = terminal.TabsEditor.WorkingDirectory.Trim(),
                ["activeTab"] = terminal.TabsEditor.ActiveTabIndex,
                ["tabs"] = terminal.TabsEditor.Snapshot().Select(tab =>
                {
                    var entry = new Dictionary<string, object?>
                    {
                        ["command"] = tab.Command,
                        ["args"] = tab.Args.ToArray(),
                        ["path"] = tab.PathOverride,
                        ["titleMode"] = string.IsNullOrWhiteSpace(tab.TitleMode) ? "auto" : tab.TitleMode,
                        ["title"] = tab.CustomTitle
                    };

                    if (tab.SourceIndex is int sourceIndex)
                    {
                        entry["sourceIndex"] = sourceIndex;
                    }

                    return entry;
                }).ToArray()
            }).ToArray()
        };

        try
        {
            IsBusy = true;
            StatusText = "Saving workspace...";
            var result = await _runner.SaveAsync(payload);
            SavedSetId = result.SetId;
            DialogResult = true;
            Close();
        }
        catch (Exception ex)
        {
            StatusText = ex.Message;
            EditorDialog.ShowError(this, "Capture save failed", ex.Message);
        }
        finally
        {
            IsBusy = false;
        }
    }

    private void CancelButton_Click(object sender, RoutedEventArgs e)
    {
        DialogResult = false;
        Close();
    }

    private bool Set<T>(ref T field, T value, [CallerMemberName] string? propertyName = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value))
        {
            return false;
        }

        field = value;
        OnPropertyChanged(propertyName);
        return true;
    }

    private void OnPropertyChanged([CallerMemberName] string? propertyName = null)
    {
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
    }
}
