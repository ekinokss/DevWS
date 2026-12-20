using System.IO;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;
using Microsoft.Win32;

namespace DevWS.Editor;

public sealed record ApplicationItemDraft(
    string Id,
    string LaunchKind,
    string LaunchValue,
    string MatchKind,
    string MatchValue,
    string InstanceMode,
    string WindowHandling,
    string ManagedWindowAssignment,
    IReadOnlyList<string> Args);

public partial class ApplicationItemDialog : Window
{
    private readonly Func<Task<IReadOnlyList<CaptureApplicationRow>>>? _discoverRunning;
    private bool _discovering;

    public ApplicationItemDialog(
        string suggestedId,
        Func<Task<IReadOnlyList<CaptureApplicationRow>>>? discoverRunning)
    {
        InitializeComponent();
        _discoverRunning = discoverRunning;
        IdBox.Text = suggestedId;
        LaunchKindCombo.SelectedIndex = 0;
        MatchKindCombo.SelectedIndex = 0;
        InstanceModeCombo.SelectedIndex = 0;
        WindowHandlingCombo.SelectedIndex = 0;
        ManagedWindowAssignmentCombo.SelectedIndex = 0;
        SourceInitialized += (_, _) => WindowTheme.ApplyDarkTitleBar(this);
        Loaded += (_, _) =>
        {
            IdBox.Focus();
            IdBox.SelectAll();
        };
    }

    public ApplicationItemDraft? Result { get; private set; }

    private void LaunchKindCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (BrowseButton is not null)
        {
            BrowseButton.IsEnabled = SelectedTag(LaunchKindCombo) == "exe";
        }
    }

    private async void DiscoverRunningButton_Click(object sender, RoutedEventArgs e)
    {
        if (_discovering || _discoverRunning is null)
        {
            return;
        }

        _discovering = true;
        DiscoveryStatus.Text = "Looking for open windows...";
        RunningAppsCombo.Visibility = Visibility.Collapsed;

        try
        {
            var apps = await _discoverRunning();

            if (apps.Count == 0)
            {
                DiscoveryStatus.Text = "No matching application windows were found.";
                return;
            }

            RunningAppsCombo.ItemsSource = apps;
            RunningAppsCombo.Visibility = Visibility.Visible;
            RunningAppsCombo.SelectedIndex = 0;
            DiscoveryStatus.Text = "Choose an application to fill launch and match fields.";
        }
        catch (Exception ex)
        {
            DiscoveryStatus.Text = $"Live discovery failed: {ex.Message}";
        }
        finally
        {
            _discovering = false;
        }
    }

    private void RunningAppsCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (RunningAppsCombo.SelectedItem is not CaptureApplicationRow app)
        {
            return;
        }

        var exe = string.IsNullOrWhiteSpace(app.ProcessPath) ? app.ProcessName : app.ProcessPath;
        var exeName = string.IsNullOrWhiteSpace(app.ProcessName)
            ? Path.GetFileName(exe)
            : app.ProcessName;

        SelectTag(LaunchKindCombo, "exe");
        LaunchValueBox.Text = exe;
        SelectTag(MatchKindCombo, "exe");
        MatchValueBox.Text = exeName;

        if (string.IsNullOrWhiteSpace(IdBox.Text) || IdBox.Text == "new-application")
        {
            var suggestion = Regex.Replace(
                Path.GetFileNameWithoutExtension(exeName).ToLowerInvariant(),
                "[^a-z0-9._-]+",
                "-").Trim('-');
            if (!string.IsNullOrWhiteSpace(suggestion))
            {
                IdBox.Text = suggestion;
            }
        }
    }

    private void BrowseButton_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFileDialog
        {
            Title = "Choose an application executable",
            Filter = "Applications (*.exe)|*.exe|All files (*.*)|*.*",
            CheckFileExists = true,
            Multiselect = false
        };

        if (dialog.ShowDialog(this) == true)
        {
            SelectTag(LaunchKindCombo, "exe");
            LaunchValueBox.Text = dialog.FileName;

            if (string.IsNullOrWhiteSpace(MatchValueBox.Text))
            {
                MatchValueBox.Text = Path.GetFileName(dialog.FileName);
            }
        }
    }

    private void AddButton_Click(object sender, RoutedEventArgs e)
    {
        ErrorText.Visibility = Visibility.Collapsed;
        var id = IdBox.Text.Trim();
        var launchKind = SelectedTag(LaunchKindCombo) ?? "exe";
        var launchValue = LaunchValueBox.Text.Trim();
        var matchKind = SelectedTag(MatchKindCombo) ?? "exe";
        var matchValue = MatchValueBox.Text.Trim();
        var instanceMode = SelectedTag(InstanceModeCombo) ?? "dedicated";
        var windowHandling = SelectedTag(WindowHandlingCombo) ?? "single";
        var managedWindowAssignment = SelectedTag(ManagedWindowAssignmentCombo) ?? "flexible";
        var args = ArgsBox.Text
            .Split(new[] { "\r\n", "\n" }, StringSplitOptions.RemoveEmptyEntries)
            .Select(argument => argument.Trim())
            .Where(argument => argument.Length > 0)
            .ToArray();

        if (!Regex.IsMatch(id, "^[A-Za-z0-9._-]+$") || id.All(char.IsDigit))
        {
            ShowError("Use a descriptive name with letters, digits, '.', '_' or '-' (not digits only).");
            return;
        }

        if (string.IsNullOrWhiteSpace(launchValue))
        {
            ShowError("Choose an executable or enter an application ID.");
            return;
        }

        if (launchKind == "exe" && !File.Exists(launchValue))
        {
            ShowError($"The executable does not exist: {launchValue}");
            return;
        }

        if (string.IsNullOrWhiteSpace(matchValue))
        {
            ShowError("Enter the window matching value.");
            return;
        }

        if ((windowHandling == "externalSession" || windowHandling == "managedWindows") && instanceMode != "shared")
        {
            ShowError("Application-managed and managed windows require shared instance mode.");
            return;
        }

        if (launchKind == "appId" && args.Length > 0)
        {
            ShowError("Application ID launches do not support startup arguments.");
            return;
        }

        Result = new ApplicationItemDraft(
            id,
            launchKind,
            launchValue,
            matchKind,
            matchValue,
            instanceMode,
            windowHandling,
            managedWindowAssignment,
            args);
        DialogResult = true;
        Close();
    }

    private void ShowError(string message)
    {
        ErrorText.Text = message;
        ErrorText.Visibility = Visibility.Visible;
    }

    private static string? SelectedTag(ComboBox combo)
    {
        return (combo.SelectedItem as ComboBoxItem)?.Tag as string;
    }

    private static void SelectTag(ComboBox combo, string tag)
    {
        foreach (var item in combo.Items.OfType<ComboBoxItem>())
        {
            if (string.Equals(item.Tag as string, tag, StringComparison.Ordinal))
            {
                combo.SelectedItem = item;
                return;
            }
        }
    }

    private void CancelButton_Click(object sender, RoutedEventArgs e)
    {
        DialogResult = false;
        Close();
    }
}
