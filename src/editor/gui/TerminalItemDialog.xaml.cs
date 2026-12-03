using System.IO;
using System.Text.RegularExpressions;
using System.Windows;

namespace DevWS.Editor;

public sealed record TerminalItemDraft(
    string Id,
    string Path,
    IReadOnlyList<TerminalTabValue> Tabs,
    int ActiveTab);

public partial class TerminalItemDialog : Window
{
    private readonly TerminalTabsEditor _editor;

    public TerminalItemDialog(string suggestedId)
    {
        InitializeComponent();
        _editor = new TerminalTabsEditor(false, false, "New managed terminal.");
        _editor.Load(Array.Empty<TerminalTabValue>(), "", 0);
        EditorPanel.DataContext = _editor;
        IdBox.Text = suggestedId;
        SourceInitialized += (_, _) => WindowTheme.ApplyDarkTitleBar(this);
        Loaded += (_, _) =>
        {
            IdBox.Focus();
            IdBox.SelectAll();
        };
    }

    public TerminalItemDraft? Result { get; private set; }

    private void AddButton_Click(object sender, RoutedEventArgs e)
    {
        ErrorText.Visibility = Visibility.Collapsed;
        var id = IdBox.Text.Trim();
        var path = _editor.WorkingDirectory.Trim();

        if (!Regex.IsMatch(id, "^[A-Za-z0-9._-]+$"))
        {
            ShowError("Use only letters, digits, '.', '_' and '-' for the item name.");
            return;
        }

        if (string.IsNullOrWhiteSpace(path) || !Path.IsPathRooted(path))
        {
            ShowError("Enter an absolute working directory.");
            return;
        }

        if (!Directory.Exists(path))
        {
            ShowError($"The working directory does not exist: {path}");
            return;
        }

        var tabs = _editor.Snapshot();

        if (tabs.Count == 0)
        {
            ShowError("Add at least one tab.");
            return;
        }

        foreach (var tab in tabs)
        {
            if (!string.IsNullOrWhiteSpace(tab.PathOverride) &&
                (!Path.IsPathRooted(tab.PathOverride) || !Directory.Exists(tab.PathOverride)))
            {
                ShowError($"Tab directory does not exist: {tab.PathOverride}");
                return;
            }
        }

        Result = new TerminalItemDraft(id, path, tabs, _editor.ActiveTabIndex);
        DialogResult = true;
        Close();
    }

    private void ShowError(string message)
    {
        ErrorText.Text = message;
        ErrorText.Visibility = Visibility.Visible;
    }

    private void CancelButton_Click(object sender, RoutedEventArgs e)
    {
        DialogResult = false;
        Close();
    }
}
