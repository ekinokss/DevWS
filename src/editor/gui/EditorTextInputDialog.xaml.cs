using System.Windows;
using System.Windows.Controls;

namespace DevWS.Editor;

public partial class EditorTextInputDialog : Window
{
    private readonly Func<string, string?>? _validate;

    private EditorTextInputDialog(
        string heading,
        string message,
        string initialValue,
        string confirmText,
        string fieldLabel,
        Func<string, string?>? validate)
    {
        InitializeComponent();
        Title = heading;
        HeadingText.Text = heading;
        MessageText.Text = message;
        FieldLabel.Text = fieldLabel;
        ValueBox.Text = initialValue;
        ConfirmButton.Content = confirmText;
        _validate = validate;
        SourceInitialized += (_, _) => WindowTheme.ApplyDarkTitleBar(this);
        Loaded += (_, _) =>
        {
            ValueBox.Focus();
            ValueBox.SelectAll();
        };
    }

    public string Value { get; private set; } = "";

    public static string? Show(
        Window owner,
        string heading,
        string message,
        string initialValue,
        string confirmText = "OK",
        string fieldLabel = "Name",
        Func<string, string?>? validate = null)
    {
        var dialog = new EditorTextInputDialog(
            heading,
            message,
            initialValue,
            confirmText,
            fieldLabel,
            validate)
        {
            Owner = owner
        };

        return dialog.ShowDialog() == true ? dialog.Value : null;
    }

    private void ValueBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        ErrorText.Visibility = Visibility.Collapsed;
    }

    private void ConfirmButton_Click(object sender, RoutedEventArgs e)
    {
        var value = ValueBox.Text.Trim();

        if (string.IsNullOrWhiteSpace(value))
        {
            ShowError("A name is required.");
            return;
        }

        var error = _validate?.Invoke(value);

        if (!string.IsNullOrWhiteSpace(error))
        {
            ShowError(error);
            return;
        }

        Value = value;
        DialogResult = true;
        Close();
    }

    private void ShowError(string message)
    {
        ErrorText.Text = message;
        ErrorText.Visibility = Visibility.Visible;
        ValueBox.Focus();
        ValueBox.SelectAll();
    }

    private void CancelButton_Click(object sender, RoutedEventArgs e)
    {
        DialogResult = false;
        Close();
    }
}
