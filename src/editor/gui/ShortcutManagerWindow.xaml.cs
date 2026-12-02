using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;

namespace DevWS.Editor;

public sealed record ShortcutApplyOutcome(bool Success, string Message);

public sealed record WorkspaceChoice(string Id, string Label)
{
    public override string ToString() => Label;
}

public sealed class ShortcutBindingRow : ObservableObject
{
    private string _setId = "";
    private string _hotkey = "";
    private string _validationText = "";

    public string SetId
    {
        get => _setId;
        set => Set(ref _setId, value);
    }

    public string Hotkey
    {
        get => _hotkey;
        set => Set(ref _hotkey, value);
    }

    public string ValidationText
    {
        get => _validationText;
        set
        {
            if (Set(ref _validationText, value))
            {
                OnPropertyChanged(nameof(HasValidationText));
            }
        }
    }

    public bool HasValidationText => !string.IsNullOrWhiteSpace(ValidationText);
}

public partial class ShortcutManagerWindow : Window, INotifyPropertyChanged
{
    private readonly Func<IReadOnlyList<ShortcutBindingInfo>, string, Task<ShortcutApplyOutcome>> _apply;
    private readonly string _defaultSetId;
    private string _newBindingHint = "Choose a workspace, press a shortcut, then Add.";

    public ShortcutManagerWindow(
        IReadOnlyList<SetOption> sets,
        string defaultSetId,
        string defaultHotkey,
        IReadOnlyList<ShortcutBindingInfo> bindings,
        Func<IReadOnlyList<ShortcutBindingInfo>, string, Task<ShortcutApplyOutcome>> apply)
    {
        InitializeComponent();
        DataContext = this;
        _apply = apply;
        _defaultSetId = defaultSetId;

        WorkspaceOptions = sets
            .Select(set => new WorkspaceChoice(
                set.Info.Id,
                set.Info.IsDefault ? $"{set.Info.Id}  (default)" : set.Info.Id))
            .ToArray();

        DefaultSetText.Text = string.IsNullOrWhiteSpace(defaultSetId)
            ? "Launches the configured default workspace."
            : $"Launches '{defaultSetId}' when no specific workspace is requested.";
        DefaultHotkeyBox.Text = string.IsNullOrWhiteSpace(defaultHotkey) ? "alt+shift+t" : defaultHotkey;

        foreach (var binding in bindings)
        {
            AddRow(binding.SetId, binding.Hotkey, validate: false);
        }

        NewWorkspaceCombo.ItemsSource = WorkspaceOptions;
        NewWorkspaceCombo.SelectedItem = WorkspaceOptions.FirstOrDefault(choice =>
            string.Equals(choice.Id, defaultSetId, StringComparison.OrdinalIgnoreCase))
            ?? WorkspaceOptions.FirstOrDefault();

        SourceInitialized += (_, _) => WindowTheme.ApplyDarkTitleBar(this);
        ValidateAll();
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    public ObservableCollection<ShortcutBindingRow> Bindings { get; } = new();
    public IReadOnlyList<WorkspaceChoice> WorkspaceOptions { get; }

    public string BindingCountText => Bindings.Count == 1
        ? "1 assignment"
        : $"{Bindings.Count} assignments";

    public string NewBindingHint
    {
        get => _newBindingHint;
        private set
        {
            if (_newBindingHint == value)
            {
                return;
            }

            _newBindingHint = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(NewBindingHint)));
        }
    }

    private void AddRow(string setId, string hotkey, bool validate = true)
    {
        var row = new ShortcutBindingRow
        {
            SetId = setId,
            Hotkey = hotkey
        };

        row.PropertyChanged += Row_PropertyChanged;
        Bindings.Add(row);

        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(BindingCountText)));

        if (validate)
        {
            ValidateAll();
        }
    }

    private void Row_PropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(ShortcutBindingRow.SetId) or nameof(ShortcutBindingRow.Hotkey))
        {
            ValidateAll();
        }
    }

    private void HotkeyBox_GotKeyboardFocus(object sender, KeyboardFocusChangedEventArgs e)
    {
        if (sender is TextBox box)
        {
            box.SelectAll();
        }
    }

    private void DefaultHotkeyBox_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        CaptureHotkey(DefaultHotkeyBox, captured => DefaultHotkeyBox.Text = captured, e);
    }

    private void BindingHotkeyBox_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (sender is not TextBox { DataContext: ShortcutBindingRow row } box)
        {
            return;
        }

        var key = e.Key == Key.System ? e.SystemKey : e.Key;

        if (key is Key.Back or Key.Delete && Keyboard.Modifiers == ModifierKeys.None)
        {
            row.Hotkey = "";
            row.ValidationText = "";
            e.Handled = true;
            ValidateAll();
            return;
        }

        CaptureHotkey(box, captured => row.Hotkey = captured, e);
    }

    private void NewHotkeyBox_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        CaptureHotkey(NewHotkeyBox, captured => NewHotkeyBox.Text = captured, e);
    }

    private void CaptureHotkey(TextBox box, Action<string> assign, KeyEventArgs e)
    {
        e.Handled = true;

        var key = e.Key == Key.System ? e.SystemKey : e.Key;

        if (IsModifierKey(key))
        {
            return;
        }

        var modifiers = Keyboard.Modifiers;
        var token = ToHotkeyToken(key);

        if (token is null)
        {
            SetCaptureStatus("Unsupported key. Use letters, digits, F1-F24, Space, Tab, Enter, Esc, Backspace, arrows, Home, End, PgUp, PgDn, Insert or Delete.");
            return;
        }

        if (modifiers == ModifierKeys.None)
        {
            SetCaptureStatus("Hold at least one of Ctrl, Alt, Shift or Win while pressing the key.");
            return;
        }

        assign(FormatHotkey(modifiers, token));
        SetCaptureStatus("Press Save shortcuts to apply the changes.");
        box.SelectAll();
        ValidateAll();
    }

    private void SetCaptureStatus(string message)
    {
        StatusText.Text = message;
    }

    private void ResetDefaultHotkey_Click(object sender, RoutedEventArgs e)
    {
        DefaultHotkeyBox.Text = "alt+shift+t";
        ValidateAll();
    }

    private void AddBinding_Click(object sender, RoutedEventArgs e)
    {
        if (NewWorkspaceCombo.SelectedItem is not WorkspaceChoice choice)
        {
            NewBindingHint = "Choose a workspace first.";
            return;
        }

        var hotkey = NewHotkeyBox.Text.Trim();

        if (string.IsNullOrWhiteSpace(hotkey))
        {
            NewBindingHint = "Press a shortcut in the field before Add.";
            return;
        }

        AddRow(choice.Id, hotkey);
        NewHotkeyBox.Text = "";
        NewBindingHint = $"Added an assignment for '{choice.Id}'.";
        ValidateAll();
    }

    private void RemoveBinding_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement { DataContext: ShortcutBindingRow row })
        {
            return;
        }

        row.PropertyChanged -= Row_PropertyChanged;
        Bindings.Remove(row);
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(BindingCountText)));
        NewBindingHint = "Assignment removed.";
        ValidateAll();
    }

    private bool ValidateAll()
    {
        var errors = new List<string>();
        var seen = new Dictionary<string, string>(StringComparer.Ordinal);
        var defaultHotkey = DefaultHotkeyBox.Text.Trim();

        if (string.IsNullOrWhiteSpace(defaultHotkey))
        {
            errors.Add("The default workspace shortcut is required.");
        }
        else if (string.Equals(defaultHotkey, "alt+t", StringComparison.OrdinalIgnoreCase))
        {
            errors.Add("Alt+T is reserved by the customized TerminalShortcut (AdminTerminal). Choose another default shortcut.");
        }
        else
        {
            seen[defaultHotkey] = "default workspace";
        }

        foreach (var row in Bindings)
        {
            row.ValidationText = "";
            var setId = row.SetId?.Trim() ?? "";
            var hotkey = row.Hotkey?.Trim() ?? "";

            if (string.IsNullOrWhiteSpace(setId))
            {
                row.ValidationText = "Choose a workspace.";
            }
            else if (string.IsNullOrWhiteSpace(hotkey))
            {
                row.ValidationText = "Press a shortcut or remove this assignment.";
            }
            else if (string.Equals(hotkey, "alt+shift+t", StringComparison.OrdinalIgnoreCase))
            {
                row.ValidationText = "Alt+Shift+T is reserved for the default workspace shortcut.";
            }
            else if (string.Equals(hotkey, "alt+t", StringComparison.OrdinalIgnoreCase))
            {
                row.ValidationText = "Alt+T is reserved by the customized TerminalShortcut (AdminTerminal).";
            }
            else if (seen.TryGetValue(hotkey, out var existing))
            {
                row.ValidationText = $"Already assigned to {existing}.";
            }
            else
            {
                seen[hotkey] = $"workspace '{setId}'";
            }

            if (!string.IsNullOrWhiteSpace(row.ValidationText))
            {
                errors.Add($"{setId}: {row.ValidationText}");
            }
        }

        if (errors.Count == 0)
        {
            ValidationBanner.Visibility = Visibility.Collapsed;
            return true;
        }

        ValidationText.Text = string.Join(Environment.NewLine, errors.Distinct(StringComparer.Ordinal));
        ValidationBanner.Visibility = Visibility.Visible;
        return false;
    }

    private async void SaveButton_Click(object sender, RoutedEventArgs e)
    {
        if (!ValidateAll())
        {
            StatusText.Text = "Fix the highlighted shortcuts before saving.";
            return;
        }

        var bindings = Bindings
            .Select(row => new ShortcutBindingInfo(row.Hotkey.Trim(), row.SetId.Trim()))
            .ToArray();
        var defaultHotkey = DefaultHotkeyBox.Text.Trim();

        SaveButton.IsEnabled = false;
        StatusText.Text = "Saving shortcuts...";

        try
        {
            var outcome = await _apply(bindings, defaultHotkey);

            if (!outcome.Success)
            {
                StatusText.Text = outcome.Message;
                ValidationText.Text = outcome.Message;
                ValidationBanner.Visibility = Visibility.Visible;
                return;
            }

            StatusText.Text = outcome.Message;
            DialogResult = true;
            Close();
        }
        catch (Exception ex)
        {
            StatusText.Text = ex.Message;
            ValidationText.Text = ex.Message;
            ValidationBanner.Visibility = Visibility.Visible;
        }
        finally
        {
            SaveButton.IsEnabled = true;
        }
    }

    private void CancelButton_Click(object sender, RoutedEventArgs e)
    {
        DialogResult = false;
        Close();
    }

    private static bool IsModifierKey(Key key)
    {
        return key is Key.LeftCtrl or Key.RightCtrl or
            Key.LeftAlt or Key.RightAlt or
            Key.LeftShift or Key.RightShift or
            Key.LWin or Key.RWin or
            Key.System;
    }

    private static string? ToHotkeyToken(Key key)
    {
        if (key is >= Key.A and <= Key.Z)
        {
            return ((char)('a' + (key - Key.A))).ToString();
        }

        if (key is >= Key.D0 and <= Key.D9)
        {
            return ((char)('0' + (key - Key.D0))).ToString();
        }

        if (key is >= Key.F1 and <= Key.F24)
        {
            return "f" + (key - Key.F1 + 1);
        }

        return key switch
        {
            Key.Space => "space",
            Key.Tab => "tab",
            Key.Enter => "enter",
            Key.Escape => "esc",
            Key.Back => "backspace",
            Key.Up => "up",
            Key.Down => "down",
            Key.Left => "left",
            Key.Right => "right",
            Key.Home => "home",
            Key.End => "end",
            Key.PageUp => "pgup",
            Key.PageDown => "pgdn",
            Key.Insert => "insert",
            Key.Delete => "delete",
            _ => null
        };
    }

    private static string FormatHotkey(ModifierKeys modifiers, string key)
    {
        var parts = new List<string>();

        if (modifiers.HasFlag(ModifierKeys.Control))
        {
            parts.Add("ctrl");
        }

        if (modifiers.HasFlag(ModifierKeys.Alt))
        {
            parts.Add("alt");
        }

        if (modifiers.HasFlag(ModifierKeys.Shift))
        {
            parts.Add("shift");
        }

        if (modifiers.HasFlag(ModifierKeys.Windows))
        {
            parts.Add("win");
        }

        parts.Add(key);
        return string.Join("+", parts);
    }
}
