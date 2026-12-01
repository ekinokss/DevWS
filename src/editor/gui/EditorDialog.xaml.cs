using System.Windows;

namespace DevWS.Editor;

public partial class EditorDialog : Window
{
    private EditorDialog(string heading, string message, string confirmText, string? cancelText)
    {
        InitializeComponent();
        Title = heading;
        HeadingText.Text = heading;
        MessageText.Text = message;
        ConfirmButton.Content = confirmText;
        CancelButton.Content = cancelText ?? "Cancel";
        CancelButton.Visibility = cancelText is null ? Visibility.Collapsed : Visibility.Visible;
        SourceInitialized += (_, _) => WindowTheme.ApplyDarkTitleBar(this);
    }

    public static void ShowInfo(Window owner, string heading, string message)
    {
        var dialog = new EditorDialog(heading, message, "OK", null)
        {
            Owner = owner
        };
        dialog.ShowDialog();
    }

    public static void ShowError(Window owner, string heading, string message)
    {
        var dialog = new EditorDialog(heading, message, "OK", null)
        {
            Owner = owner
        };
        dialog.ShowDialog();
    }

    public static bool ShowConfirm(
        Window owner,
        string heading,
        string message,
        string confirmText = "Save",
        string cancelText = "Cancel")
    {
        var dialog = new EditorDialog(heading, message, confirmText, cancelText)
        {
            Owner = owner
        };
        return dialog.ShowDialog() == true;
    }

    private void ConfirmButton_Click(object sender, RoutedEventArgs e)
    {
        DialogResult = true;
        Close();
    }

    private void CancelButton_Click(object sender, RoutedEventArgs e)
    {
        DialogResult = false;
        Close();
    }
}
