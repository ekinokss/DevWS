using System.Globalization;
using System.Windows;

namespace DevWS.Editor;

public partial class ProfileGeometryDialog : Window
{
    public ProfileGeometryDialog(
        string heading,
        string message,
        RectInfo initial)
    {
        InitializeComponent();
        Title = heading;
        HeadingText.Text = heading;
        MessageText.Text = message;
        XBox.Text = initial.X.ToString(CultureInfo.InvariantCulture);
        YBox.Text = initial.Y.ToString(CultureInfo.InvariantCulture);
        WBox.Text = initial.W.ToString(CultureInfo.InvariantCulture);
        HBox.Text = initial.H.ToString(CultureInfo.InvariantCulture);
        SourceInitialized += (_, _) => WindowTheme.ApplyDarkTitleBar(this);
        Loaded += (_, _) =>
        {
            XBox.Focus();
            XBox.SelectAll();
        };
    }

    public RectInfo? Result { get; private set; }

    public static RectInfo? Show(Window owner, string heading, string message, RectInfo initial)
    {
        var dialog = new ProfileGeometryDialog(heading, message, initial)
        {
            Owner = owner
        };

        return dialog.ShowDialog() == true ? dialog.Result : null;
    }

    private void ApplyButton_Click(object sender, RoutedEventArgs e)
    {
        ErrorText.Visibility = Visibility.Collapsed;

        if (!int.TryParse(XBox.Text.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var x) ||
            !int.TryParse(YBox.Text.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var y) ||
            !int.TryParse(WBox.Text.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var w) ||
            !int.TryParse(HBox.Text.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var h))
        {
            ShowError("Enter integer X, Y, width and height values.");
            return;
        }

        if (w <= 0 || h <= 0)
        {
            ShowError("Width and height must be greater than 0.");
            return;
        }

        Result = new RectInfo(x, y, w, h);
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
