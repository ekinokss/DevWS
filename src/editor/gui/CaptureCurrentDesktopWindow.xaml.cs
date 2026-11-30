using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;

namespace DevWS.Editor;

public partial class CaptureCurrentDesktopWindow : Window, INotifyPropertyChanged
{
    private readonly CaptureRunner _runner;
    private CapturePreviewData? _preview;
    private CaptureSetOption? _selectedTarget;
    private string _newSetId = "";
    private bool _makeDefault;
    private string _statusText = "Discovering visible windows...";
    private bool _isBusy;

    public CaptureCurrentDesktopWindow(CaptureRunner runner)
    {
        _runner = runner;
        InitializeComponent();
        DataContext = this;
        Loaded += Window_Loaded;
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    public ObservableCollection<CaptureApplicationRow> Applications { get; } = new();
    public ObservableCollection<CaptureTerminalRow> Terminals { get; } = new();
    public ObservableCollection<CaptureSetOption> TargetSets { get; } = new();

    public string SavedSetId { get; private set; } = "";

    public CaptureSetOption? SelectedTarget
    {
        get => _selectedTarget;
        set
        {
            if (Set(ref _selectedTarget, value))
            {
                OnPropertyChanged(nameof(CanSave));
                UpdateNewSetBox();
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
            }
        }
    }

    public bool CanSave =>
        !IsBusy &&
        SelectedTarget is not null &&
        (SelectedTarget.IsNew ? !string.IsNullOrWhiteSpace(NewSetId) : !string.IsNullOrWhiteSpace(SelectedTarget.Id)) &&
        (Applications.Any(row => row.Include) || Terminals.Any(row => row.Include));

    private async void Window_Loaded(object sender, RoutedEventArgs e)
    {
        try
        {
            IsBusy = true;
            StatusText = "Discovering visible windows...";
            _preview = await _runner.PreviewAsync();

            TargetSets.Clear();
            TargetSets.Add(new CaptureSetOption { IsNew = true, Id = "" });
            foreach (var set in _preview.Sets)
            {
                TargetSets.Add(set);
            }

            SelectedTarget = TargetSets[0];
            NewSetId = _preview.SuggestedSetId;

            Applications.Clear();
            foreach (var application in _preview.Applications)
            {
                application.PropertyChanged += Row_PropertyChanged;
                Applications.Add(application);
            }

            Terminals.Clear();
            foreach (var terminal in _preview.Terminals)
            {
                terminal.PropertyChanged += Row_PropertyChanged;
                Terminals.Add(terminal);
            }

            StatusText = $"Found {Applications.Count} application group(s) and {Terminals.Count} terminal window(s). " +
                         "Select what to include; unmanaged terminals need a working directory.";
            UpdateNewSetBox();
        }
        catch (Exception ex)
        {
            StatusText = ex.Message;
            MessageBox.Show(
                this,
                ex.Message,
                "Capture discovery failed",
                MessageBoxButton.OK,
                MessageBoxImage.Warning);
        }
        finally
        {
            IsBusy = false;
            OnPropertyChanged(nameof(CanSave));
        }
    }

    private void Row_PropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        OnPropertyChanged(nameof(CanSave));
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

    private async void SaveButton_Click(object sender, RoutedEventArgs e)
    {
        if (IsBusy || _preview is null)
        {
            return;
        }

        if (SelectedTarget is null)
        {
            StatusText = "Choose a target workspace.";
            return;
        }

        var newSetId = NewSetId.Trim();
        if (SelectedTarget.IsNew)
        {
            if (string.IsNullOrWhiteSpace(newSetId))
            {
                StatusText = "Enter a new workspace id.";
                return;
            }

            if (!Regex.IsMatch(newSetId, "^[A-Za-z0-9._-]+$"))
            {
                StatusText = "The workspace id may contain only letters, digits, '.', '_' and '-'.";
                return;
            }
        }

        var applications = Applications.Where(row => row.Include).ToArray();
        var terminals = Terminals.Where(row => row.Include).ToArray();

        if (applications.Length == 0 && terminals.Length == 0)
        {
            StatusText = "Select at least one application or terminal.";
            return;
        }

        foreach (var terminal in terminals)
        {
            if (string.IsNullOrWhiteSpace(terminal.Path))
            {
                StatusText = $"Enter a working directory for terminal '{terminal.Title}'.";
                return;
            }
        }

        var targetName = SelectedTarget.IsNew ? newSetId : SelectedTarget.Id;
        var confirmation = MessageBox.Show(
            this,
            $"Create or update workspace '{targetName}' with {applications.Length} application group(s) and {terminals.Length} terminal(s)?\n\n" +
            "Only the configuration file will be written. Live windows will not be launched, closed, focused or rearranged.",
            "Confirm capture",
            MessageBoxButton.YesNo,
            MessageBoxImage.Question,
            MessageBoxResult.No);

        if (confirmation != MessageBoxResult.Yes)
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
                ["externalSession"] = application.ExternalSession
            }).ToArray(),
            ["terminals"] = terminals.Select(terminal => new Dictionary<string, object?>
            {
                ["hwnd"] = terminal.Hwnd,
                ["pid"] = terminal.Pid,
                ["path"] = terminal.Path.Trim(),
                ["command"] = terminal.Command.Trim(),
                ["args"] = CapturePreviewData.SplitArguments(terminal.ArgsText).ToArray()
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
            MessageBox.Show(
                this,
                ex.Message,
                "Capture save failed",
                MessageBoxButton.OK,
                MessageBoxImage.Warning);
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
