using System.IO;
using System.Windows;
using System.Windows.Controls;
using Microsoft.Win32;

namespace DevWS.Editor;

public partial class TerminalTabsEditorControl : UserControl
{
    public TerminalTabsEditorControl()
    {
        InitializeComponent();
    }

    private TerminalTabsEditor? Editor => DataContext as TerminalTabsEditor;

    private void BrowseWorkingDirectory_Click(object sender, RoutedEventArgs e)
    {
        if (Editor is null)
        {
            return;
        }

        var dialog = new OpenFolderDialog
        {
            Title = "Select the terminal working directory",
            Multiselect = false
        };

        if (!string.IsNullOrWhiteSpace(Editor.WorkingDirectory) && Directory.Exists(Editor.WorkingDirectory))
        {
            dialog.InitialDirectory = Editor.WorkingDirectory;
        }

        if (dialog.ShowDialog(Window.GetWindow(this)) == true && !string.IsNullOrWhiteSpace(dialog.FolderName))
        {
            Editor.WorkingDirectory = dialog.FolderName;
        }
    }

    private void BrowseTabPath_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement { DataContext: TerminalTabEdit tab })
        {
            return;
        }

        var dialog = new OpenFolderDialog
        {
            Title = "Select the tab working directory",
            Multiselect = false
        };

        if (!string.IsNullOrWhiteSpace(tab.PathOverride) && Directory.Exists(tab.PathOverride))
        {
            dialog.InitialDirectory = tab.PathOverride;
        }

        if (dialog.ShowDialog(Window.GetWindow(this)) == true && !string.IsNullOrWhiteSpace(dialog.FolderName))
        {
            tab.PathOverride = dialog.FolderName;
        }
    }

    private void AddTab_Click(object sender, RoutedEventArgs e)
    {
        Editor?.AddTab();
    }

    private void AddShellTab_Click(object sender, RoutedEventArgs e)
    {
        Editor?.AddShellTab();
    }

    private void RemoveTab_Click(object sender, RoutedEventArgs e)
    {
        if (Editor is not null && sender is FrameworkElement { DataContext: TerminalTabEdit tab })
        {
            Editor.RemoveTab(tab);
        }
    }

    private void MoveUp_Click(object sender, RoutedEventArgs e)
    {
        if (Editor is not null && sender is FrameworkElement { DataContext: TerminalTabEdit tab })
        {
            Editor.MoveTab(tab, -1);
        }
    }

    private void MoveDown_Click(object sender, RoutedEventArgs e)
    {
        if (Editor is not null && sender is FrameworkElement { DataContext: TerminalTabEdit tab })
        {
            Editor.MoveTab(tab, 1);
        }
    }
}
