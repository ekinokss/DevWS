using System.ComponentModel;
using System.Windows;
using System.Windows.Threading;

namespace DevWS.Editor;

public sealed record OperationDialogResult(bool Success, string Message);

public partial class OperationDialog : Window
{
    private readonly Func<IProgress<string>, CancellationToken, Task<OperationDialogResult>> _action;
    private readonly CancellationTokenSource _cancellation = new();
    private bool _running;

    public OperationDialog(
        string title,
        string heading,
        string description,
        Func<IProgress<string>, CancellationToken, Task<OperationDialogResult>> action)
    {
        InitializeComponent();
        Title = title;
        HeadingText.Text = heading;
        DescriptionText.Text = description;
        _action = action;
        SourceInitialized += (_, _) => WindowTheme.ApplyDarkTitleBar(this);
        Loaded += OperationDialog_Loaded;
    }

    public OperationDialogResult? Result { get; private set; }

    public static OperationDialogResult? Run(
        Window owner,
        string title,
        string heading,
        string description,
        Func<IProgress<string>, CancellationToken, Task<OperationDialogResult>> action)
    {
        var dialog = new OperationDialog(title, heading, description, action)
        {
            Owner = owner
        };
        dialog.ShowDialog();
        return dialog.Result;
    }

    private async void OperationDialog_Loaded(object sender, RoutedEventArgs e)
    {
        if (_running)
        {
            return;
        }

        _running = true;
        CancelButton.Content = "Cancel";
        CancelButton.Visibility = Visibility.Visible;
        CloseButton.Visibility = Visibility.Collapsed;
        StatusText.Text = "Running...";
        var progress = new Progress<string>(message =>
        {
            if (!string.IsNullOrWhiteSpace(message))
            {
                StatusText.Text = message;
                AppendOutput(message);
            }
        });

        try
        {
            Result = await _action(progress, _cancellation.Token);

            if (!string.IsNullOrWhiteSpace(Result.Message))
            {
                AppendOutput(Result.Message);
            }

            StatusText.Text = Result.Message;
            Progress.IsIndeterminate = false;
            Progress.Value = Result.Success ? 100 : 0;
        }
        catch (OperationCanceledException)
        {
            Result = new OperationDialogResult(false, "Cancelled.");
            StatusText.Text = "Cancelled.";
            AppendOutput("Cancelled.");
            Progress.IsIndeterminate = false;
            Progress.Value = 0;
        }
        catch (Exception ex)
        {
            Result = new OperationDialogResult(false, ex.Message);
            StatusText.Text = ex.Message;
            AppendOutput(ex.ToString());
            Progress.IsIndeterminate = false;
            Progress.Value = 0;
        }
        finally
        {
            _running = false;
            CancelButton.Visibility = Visibility.Collapsed;
            CloseButton.Visibility = Visibility.Visible;
            CloseButton.Focus();
            _cancellation.Dispose();
        }
    }

    private void AppendOutput(string text)
    {
        if (Dispatcher.CheckAccess())
        {
            OutputBox.AppendText(text + Environment.NewLine);
            OutputBox.ScrollToEnd();
        }
        else
        {
            Dispatcher.BeginInvoke(
                new Action(() =>
                {
                    OutputBox.AppendText(text + Environment.NewLine);
                    OutputBox.ScrollToEnd();
                }),
                DispatcherPriority.Background);
        }
    }

    private void CancelButton_Click(object sender, RoutedEventArgs e)
    {
        if (_running)
        {
            StatusText.Text = "Cancelling...";
            CancelButton.IsEnabled = false;
            _cancellation.Cancel();
        }
    }

    private void CloseButton_Click(object sender, RoutedEventArgs e)
    {
        Close();
    }

    protected override void OnClosing(CancelEventArgs e)
    {
        if (_running)
        {
            _cancellation.Cancel();
            e.Cancel = true;
            return;
        }

        base.OnClosing(e);
    }
}
