using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;

namespace DevWS.Editor;

public partial class CaptureCurrentDesktopWindow : Window, INotifyPropertyChanged
{
    private readonly CaptureRunner _runner;
    private readonly bool _isDevelopmentConfig;
    private readonly string _configPath;
    private readonly CapturePreviewData? _initialPreview;
    private CapturePreviewData? _preview;
    private CaptureSetOption? _selectedTarget;
    private CaptureApplicationRow? _selectedApplication;
    private CaptureTerminalRow? _selectedTerminal;
    private string _newSetId = "";
    private bool _makeDefault;
    private string _statusText = "Finding open windows and displays...";
    private bool _isBusy;
    private bool _isDiscovering = true;
    private bool _hasDiscoveryError;
    private string _discoveryErrorText = "";
    private bool _loading;
    private bool _syncingSelection;

    public CaptureCurrentDesktopWindow(
        CaptureRunner runner,
        bool isDevelopmentConfig = false,
        string? configPath = null,
        CapturePreviewData? initialPreview = null)
    {
        _runner = runner;
        _isDevelopmentConfig = isDevelopmentConfig;
        _configPath = configPath ?? "";
        _initialPreview = initialPreview;
        InitializeComponent();
        DataContext = this;
        SourceInitialized += (_, _) => WindowTheme.ApplyDarkTitleBar(this);
        Loaded += Window_Loaded;
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    public ObservableCollection<CaptureApplicationRow> Applications { get; } = new();
    public ObservableCollection<CaptureTerminalRow> Terminals { get; } = new();
    public ObservableCollection<CaptureSetOption> TargetSets { get; } = new();

    public string SavedSetId { get; private set; } = "";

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

            OnPropertyChanged(nameof(CanSave));
            OnPropertyChanged(nameof(ShowNewSetName));
            UpdateNewSetBox();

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
                OnPropertyChanged(nameof(CanSave));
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
                OnPropertyChanged(nameof(CanSave));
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
                OnPropertyChanged(nameof(CanSave));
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
    public bool ShowNewSetName => CanConfigure && SelectedTarget?.IsNew == true;

    public bool CanSave
    {
        get
        {
            if (IsBusy || IsDiscovering || HasDiscoveryError || _preview is null || SelectedTarget is null)
            {
                return false;
            }

            if (!_preview.TopologyAvailable || string.IsNullOrWhiteSpace(_preview.TopologyFingerprint))
            {
                return false;
            }

            if (SelectedTarget.IsNew)
            {
                if (!Regex.IsMatch(NewSetId.Trim(), "^[A-Za-z0-9._-]+$"))
                {
                    return false;
                }
            }
            else if (string.IsNullOrWhiteSpace(SelectedTarget.Id))
            {
                return false;
            }

            var apps = Applications.Where(row => row.Include).ToArray();
            var terminals = Terminals.Where(row => row.Include).ToArray();

            return (apps.Length > 0 || terminals.Length > 0) &&
                   apps.All(row => row.CanInclude) &&
                   terminals.All(row => row.TabsEditor.HasWorkingDirectory &&
                                        row.TabsEditor.Tabs.Count > 0);
        }
    }

    private async void Window_Loaded(object sender, RoutedEventArgs e)
    {
        if (_initialPreview is not null)
        {
            ApplyPreview(_initialPreview, TimeSpan.Zero, "live desktop snapshot");
            IsDiscovering = false;
            IsBusy = false;
            OnPropertyChanged(nameof(CanSave));
            return;
        }

        await DiscoverAsync();
    }

    private async Task DiscoverAsync()
    {
        if (IsDiscovering && _preview is not null)
        {
            return;
        }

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
            var preview = await _runner.PreviewAsync();
            watch.Stop();
            ApplyPreview(preview, watch.Elapsed, null);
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
            OnPropertyChanged(nameof(CanSave));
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
            _preview = preview;

            TargetSets.Add(new CaptureSetOption { IsNew = true, Id = "" });
            foreach (var set in preview.Sets)
            {
                TargetSets.Add(set);
            }

            SelectedTarget = TargetSets[0];
            NewSetId = preview.SuggestedSetId;

            foreach (var application in preview.Applications)
            {
                application.PropertyChanged -= Row_PropertyChanged;
                application.PropertyChanged += Row_PropertyChanged;
                Applications.Add(application);
            }

            foreach (var terminal in preview.Terminals)
            {
                terminal.PropertyChanged -= Row_PropertyChanged;
                terminal.PropertyChanged += Row_PropertyChanged;
                Terminals.Add(terminal);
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

            StatusText = sourceNote is null
                ? $"Found {Applications.Count} {applicationLabel} and {Terminals.Count} {terminalLabel}{timing}. Review the selection, then save the workspace.{topologyNote}"
                : $"Using the {sourceNote}: {Applications.Count} {applicationLabel} and {Terminals.Count} {terminalLabel}. Review the selection, then save the workspace.{topologyNote}";

            UpdateNewSetBox();
        }
        finally
        {
            _loading = false;
        }
    }

    private async void RetryButton_Click(object sender, RoutedEventArgs e)
    {
        await DiscoverAsync();
    }

    private void Row_PropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (_loading)
        {
            return;
        }

        OnPropertyChanged(nameof(CanSave));

        if (e.PropertyName is nameof(CaptureApplicationRow.Include) or nameof(CaptureTerminalRow.Include))
        {
            RefreshPreviewCanvas();
        }
    }

    private void TargetSetCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        UpdateNewSetBox();
    }

    private void UpdateNewSetBox()
    {
        if (NewSetIdBox is null)
        {
            return;
        }

        NewSetIdBox.IsEnabled = SelectedTarget?.IsNew == true;
    }

    private void ApplyTargetPolicies()
    {
        var targetSetId = SelectedTarget is { IsNew: false } ? SelectedTarget.Id : null;

        foreach (var application in Applications)
        {
            application.ApplyTargetPolicy(targetSetId);
        }

        OnPropertyChanged(nameof(CanSave));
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
            foreach (var window in application.Windows)
            {
                if (window.Rect is null)
                {
                    continue;
                }

                items.Add(new ProjectedItem
                {
                    ItemId = window.Hwnd,
                    Label = string.IsNullOrWhiteSpace(application.DisplayName) ? application.ProcessName : application.DisplayName,
                    Type = "app",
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
            if (terminal.Rect is null)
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

        foreach (var terminal in terminals)
        {
            terminal.TabsEditor.AddShellTab();
        }

        StatusText = $"Added a shell tab to {terminals.Length} terminal(s).";
    }

    private async void SaveButton_Click(object sender, RoutedEventArgs e)
    {
        if (!CanSave || _preview is null || SelectedTarget is null)
        {
            StatusText = "Choose at least one application or terminal and complete every selected terminal path.";
            return;
        }

        var newSetId = NewSetId.Trim();
        if (SelectedTarget.IsNew && !Regex.IsMatch(newSetId, "^[A-Za-z0-9._-]+$"))
        {
            StatusText = "The workspace name may contain only letters, digits, '.', '_' and '-'.";
            return;
        }

        var applications = Applications.Where(row => row.Include).ToArray();
        var terminals = Terminals.Where(row => row.Include).ToArray();

        if (applications.Length == 0 && terminals.Length == 0)
        {
            StatusText = "Select at least one application or terminal.";
            return;
        }

        var targetName = SelectedTarget.IsNew ? newSetId : SelectedTarget.Id;
        var confirmed = EditorDialog.ShowConfirm(
            this,
            "Save workspace",
            $"Save workspace '{targetName}' with {applications.Length} application(s) and {terminals.Length} terminal(s)?\n\n" +
            "Only the configuration file is written. Live windows are not launched, closed, focused or moved.",
            "Save workspace",
            "Cancel");

        if (!confirmed)
        {
            return;
        }

        var payload = new Dictionary<string, object?>
        {
            ["baseSha256"] = _preview.BaseSha256,
            ["topologyFingerprint"] = _preview.TopologyFingerprint,
            ["setId"] = SelectedTarget.IsNew ? null : SelectedTarget.Id,
            ["newSetId"] = SelectedTarget.IsNew ? newSetId : null,
            ["makeDefault"] = MakeDefault,
            ["applications"] = applications.Select(application => new Dictionary<string, object?>
            {
                ["candidateId"] = application.CandidateId,
                ["windows"] = application.Windows.Select(window => new Dictionary<string, object?>
                {
                    ["hwnd"] = window.Hwnd,
                    ["pid"] = window.Pid
                }).ToArray(),
                ["windowHandling"] = application.WindowHandling,
                ["externalSession"] = application.AppManaged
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
                        ["path"] = tab.PathOverride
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
