using System.Windows;
using System.Windows.Controls;

namespace DevWS.Editor;

public partial class WorkspaceDeleteDialog : Window
{
    private readonly bool _requiresReplacement;

    public WorkspaceDeleteDialog(
        string workspaceId,
        bool isDefault,
        IReadOnlyList<SetOption> replacementChoices,
        IReadOnlyList<string> boundHotkeys)
    {
        _requiresReplacement = isDefault;
        InitializeComponent();
        Title = $"Delete workspace '{workspaceId}'";

        MessageText.Text =
            $"Delete workspace '{workspaceId}'?\n\n" +
            "Its item definitions, display profiles, relative layouts and saved geometry will be removed. " +
            "Running windows and terminal sessions are not closed.";

        ReplacementPanel.Visibility = isDefault ? Visibility.Visible : Visibility.Collapsed;

        if (isDefault)
        {
            ReplacementCombo.ItemsSource = replacementChoices;
            ReplacementCombo.SelectedIndex = replacementChoices.Count > 0 ? 0 : -1;
        }

        if (boundHotkeys.Count > 0)
        {
            ShortcutsText.Text =
                $"This also removes {boundHotkeys.Count} shortcut assignment(s): {string.Join(", ", boundHotkeys)}.";
            ShortcutsText.Visibility = Visibility.Visible;
        }
        else
        {
            ShortcutsText.Visibility = Visibility.Collapsed;
        }

        SourceInitialized += (_, _) => WindowTheme.ApplyDarkTitleBar(this);
        UpdateDeleteState();
    }

    public string ReplacementDefault { get; private set; } = "";

    private void ReplacementCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        UpdateDeleteState();
    }

    private void UpdateDeleteState()
    {
        DeleteButton.IsEnabled = !_requiresReplacement || ReplacementCombo.SelectedItem is SetOption;
    }

    private void DeleteButton_Click(object sender, RoutedEventArgs e)
    {
        if (_requiresReplacement && ReplacementCombo.SelectedItem is not SetOption)
        {
            return;
        }

        ReplacementDefault = _requiresReplacement && ReplacementCombo.SelectedItem is SetOption selected
            ? selected.Info.Id
            : "";

        DialogResult = true;
        Close();
    }

    private void CancelButton_Click(object sender, RoutedEventArgs e)
    {
        DialogResult = false;
        Close();
    }
}
