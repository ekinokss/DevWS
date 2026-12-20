using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace DevWS.Editor;

public partial class MainWindow : Window
{
    private readonly EditorViewModel _viewModel;
    private readonly Stopwatch _appStopwatch;
    private Task? _loadTask;
    private bool _syncingSelection;
    private bool _allowClose;
    private CanvasMode _canvasMode = CanvasMode.Saved;
    private CapturePreviewData? _livePreview;
    private DateTimeOffset? _liveCapturedAt;
    private int _liveRequestId;
    private bool _liveBusy;
    private int _liveWindowCount;
    private string _liveStatusText = "";
    private readonly Dictionary<string, CaptureDirectorySuggestion> _directorySuggestionCache =
        new(StringComparer.OrdinalIgnoreCase);

    private enum CanvasMode
    {
        Saved,
        Live
    }

    public MainWindow(EditorViewModel viewModel, Stopwatch appStopwatch)
    {
        InitializeComponent();
        _viewModel = viewModel;
        _appStopwatch = appStopwatch;
        DataContext = viewModel;
        SourceInitialized += (_, _) => WindowTheme.ApplyDarkTitleBar(this);
        SizeChanged += (_, _) =>
        {
            if (IsLoaded)
            {
                Canvas.Fit();
            }
        };

        Canvas.SelectionChanged += Canvas_SelectionChanged;
        Canvas.PointerWorldChanged += Canvas_PointerWorldChanged;
        Canvas.DraftRectChanging += Canvas_DraftRectChanging;
        Canvas.DraftRectCommitted += Canvas_DraftRectCommitted;
        Canvas.DraftRectCancelled += Canvas_DraftRectCancelled;
        BasisCombo.SelectedItem = _viewModel.SelectedBasis;
        AppLaunchKindCombo.SelectedIndex = 0;
        AppMatchKindCombo.SelectedIndex = 0;
        AppInstanceModeCombo.SelectedIndex = 0;
        AppWindowHandlingCombo.SelectedIndex = 0;
        AppManagedWindowAssignmentCombo.SelectedIndex = 0;
        SavedModeButton.IsChecked = true;
        UpdateModeChrome();
        Loaded += Window_Loaded;
    }

    private async void Window_Loaded(object sender, RoutedEventArgs e)
    {
        await EnsureLoadedAsync();
    }

    private Task EnsureLoadedAsync()
    {
        return _loadTask ??= LoadInitialAsync();
    }

    private async Task LoadInitialAsync()
    {
        await _viewModel.LoadAsync();
        UpdateCanvasFromViewModel(resetView: true);
        SyncSelectionFromViewModel();
        SyncScopeSelection();
        _viewModel.RefreshEditFields();
        PopulateAppSettingsFields();
        UpdateModeChrome();
        UpdateStatus();
    }

    private async void SetList_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_syncingSelection || SetList.SelectedItem is not SetOption set)
        {
            return;
        }

        await _viewModel.SelectSetAsync(set);
        UpdateCanvasFromViewModel(resetView: true);
        SyncSelectionFromViewModel();
        SyncScopeSelection();
        _viewModel.RefreshEditFields();
        PopulateAppSettingsFields();
        UpdateStatus();
    }

    private void MonitorList_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_syncingSelection)
        {
            return;
        }

        _viewModel.SelectMonitorAt(MonitorList.SelectedIndex);
        Canvas.SelectMonitor(MonitorList.SelectedIndex);
        UpdateStatus();
    }

    private void ItemList_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_syncingSelection)
        {
            return;
        }

        _viewModel.SelectItemAt(ItemList.SelectedIndex);
        Canvas.SelectItem(ItemList.SelectedIndex);
        SyncScopeSelection();
        _viewModel.RefreshEditFields();
        PopulateAppSettingsFields();
        UpdateStatus();
    }

    private void ScopeCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_syncingSelection || ScopeCombo.SelectedItem is not GeometryScopeOption scope)
        {
            return;
        }

        _viewModel.SelectScope(scope);
        _viewModel.RefreshEditFields();
        UpdateStatus();
    }

    private void Canvas_SelectionChanged(object? sender, EventArgs e)
    {
        if (_syncingSelection)
        {
            return;
        }

        if (_canvasMode == CanvasMode.Live)
        {
            LiveSelectionText.Text = string.IsNullOrWhiteSpace(Canvas.SelectedItemLabel)
                ? "Read-only snapshot. Windows cannot be moved or resized from this view."
                : $"Selected live window: {Canvas.SelectedItemLabel}. Read-only snapshot.";
            return;
        }

        _syncingSelection = true;

        try
        {
            MonitorList.SelectedIndex = Canvas.SelectedMonitorIndex;
            ItemList.SelectedIndex = Canvas.SelectedItemIndex;
        }
        finally
        {
            _syncingSelection = false;
        }

        _viewModel.SelectMonitorAt(Canvas.SelectedMonitorIndex);
        _viewModel.SelectItemAt(Canvas.SelectedItemIndex);
        SyncScopeSelection();
        _viewModel.RefreshEditFields();
        PopulateAppSettingsFields();
        UpdateStatus();
    }

    private void Canvas_PointerWorldChanged(object? sender, Point point)
    {
        PointerText.Text = $"Pointer: {point.X:0} , {point.Y:0}";
    }

    private void Canvas_DraftRectChanging(object? sender, RectInfo rect)
    {
        _viewModel.EditX = rect.X.ToString(CultureInfo.InvariantCulture);
        _viewModel.EditY = rect.Y.ToString(CultureInfo.InvariantCulture);
        _viewModel.EditW = rect.W.ToString(CultureInfo.InvariantCulture);
        _viewModel.EditH = rect.H.ToString(CultureInfo.InvariantCulture);
    }

    private async void Canvas_DraftRectCommitted(object? sender, RectInfo rect)
    {
        var committed = await _viewModel.CommitCanvasRectAsync(rect);
        UpdateDraftOverlay();
        SyncScopeSelection();
        _viewModel.RefreshEditFields();
        UpdateStatus();

        if (!committed)
        {
            _viewModel.RefreshEditFields();
        }
    }

    private void Canvas_DraftRectCancelled(object? sender, EventArgs e)
    {
        UpdateDraftOverlay();
        _viewModel.RefreshEditFields();
        UpdateStatus();
    }

    private async void CaptureNewWorkspaceButton_Click(object sender, RoutedEventArgs e)
    {
        await OpenCaptureAsync(GetRecentCapturePreview(), CaptureMode.NewWorkspace);
    }

    private async void CaptureUpdateWorkspaceButton_Click(object sender, RoutedEventArgs e)
    {
        await OpenCaptureAsync(GetRecentCapturePreview(), CaptureMode.UpdateSelectedWorkspace);
    }

    private void WorkspaceActionsButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { ContextMenu: not null } button)
        {
            button.ContextMenu.PlacementTarget = button;
            button.ContextMenu.IsOpen = true;
        }
    }

    private async void RestoreWorkspaceMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (!EnsureWorkspaceActionAllowed())
        {
            return;
        }

        await RunWorkspaceCliActionAsync(
            "Restore workspace",
            "Restoring the selected workspace",
            "DevWS will ensure applications are running and move or create the configured windows. Existing unrelated windows are not closed.",
            new[] { "launch", CurrentSetId() },
            TimeSpan.FromSeconds(480),
            reloadAfter: false,
            successMessage: "Workspace restore completed.");
    }

    private async void FocusWorkspaceMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (!EnsureWorkspaceActionAllowed())
        {
            return;
        }

        await RunWorkspaceCliActionAsync(
            "Focus workspace",
            "Focusing existing workspace windows",
            "This brings existing windows forward and selects configured terminal tabs. It does not create, move or resize windows.",
            new[] { "focus", CurrentSetId() },
            TimeSpan.FromSeconds(180),
            reloadAfter: false,
            successMessage: "Workspace focus completed.");
    }

    private async void SaveLiveLayoutMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (!EnsureWorkspaceActionAllowed())
        {
            return;
        }

        var confirmed = EditorDialog.ShowConfirm(
            this,
            "Save current live layout",
            "Capture the current live geometry into the canonical workspace configuration?\n\nAll enabled managed windows must resolve; unresolved windows or topology changes abort the save.",
            "Save layout",
            "Cancel");

        if (!confirmed)
        {
            return;
        }

        await RunWorkspaceCliActionAsync(
            "Save live layout",
            "Saving the current live layout",
            "Reading enabled terminal and application geometry. No live window is moved.",
            new[] { "save-layout", CurrentSetId() },
            TimeSpan.FromSeconds(180),
            reloadAfter: true,
            successMessage: "Live layout saved.");
    }

    private async void SaveLiveWorkspaceMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (!EnsureWorkspaceActionAllowed())
        {
            return;
        }

        var confirmed = EditorDialog.ShowConfirm(
            this,
            "Save live layout and terminal state",
            "Capture live geometry plus reliably tracked terminal working directories and active tabs?\n\nAll enabled managed windows must resolve; unavailable optional terminal state preserves the existing value.",
            "Save workspace",
            "Cancel");

        if (!confirmed)
        {
            return;
        }

        await RunWorkspaceCliActionAsync(
            "Save live workspace",
            "Saving live layout and terminal state",
            "Reading window geometry and tracked terminal state. No live window is moved.",
            new[] { "save", CurrentSetId() },
            TimeSpan.FromSeconds(180),
            reloadAfter: true,
            successMessage: "Live workspace state saved.");
    }

    private async void RecreateAllTerminalsMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (!EnsureWorkspaceActionAllowed())
        {
            return;
        }

        var confirmed = EditorDialog.ShowConfirm(
            this,
            "Recreate all enabled terminals",
            "This closes every enabled managed Windows Terminal window for this workspace and starts fresh terminals from configuration.\n\nAll running processes and tabs in those terminals are terminated. This cannot be undone. Save live terminal state first if needed.",
            "Recreate terminals",
            "Cancel");

        if (!confirmed)
        {
            return;
        }

        await RunWorkspaceCliActionAsync(
            "Recreate terminals",
            "Recreating all enabled terminals",
            "Closing and recreating managed terminal windows through the existing privileged reset route.",
            new[] { "reset-terminals", CurrentSetId(), "-Force" },
            TimeSpan.FromSeconds(240),
            reloadAfter: false,
            successMessage: "Terminal recreation completed.");
    }

    private async void ItemRecreateTerminal_Click(object sender, RoutedEventArgs e)
    {
        var item = GetContextItem(sender);

        if (item is null)
        {
            return;
        }

        SelectItemForAction(item);
        await RecreateTerminalAsync(item);
    }

    private async void RecreateSelectedTerminal_Click(object sender, RoutedEventArgs e)
    {
        if (_viewModel.SelectedItem is { IsTerminal: true } item)
        {
            await RecreateTerminalAsync(item);
        }
    }

    private async Task RecreateTerminalAsync(ItemOption item)
    {
        if (!EnsureWorkspaceActionAllowed())
        {
            return;
        }

        var confirmed = EditorDialog.ShowConfirm(
            this,
            "Recreate terminal",
            $"Close and recreate terminal '{item.Item.ItemId}'?\n\nAll running tabs and processes in this terminal are terminated and a fresh terminal starts from configuration. This cannot be undone.",
            "Recreate terminal",
            "Cancel");

        if (!confirmed)
        {
            return;
        }

        await RunWorkspaceCliActionAsync(
            "Recreate terminal",
            $"Recreating terminal '{item.Item.ItemId}'",
            "Closing the exact managed terminal identity and starting a fresh terminal through the existing privileged reset route.",
            new[] { "reset", $"{CurrentSetId()}/{item.Item.ItemId}" },
            TimeSpan.FromSeconds(240),
            reloadAfter: false,
            successMessage: $"Terminal '{item.Item.ItemId}' recreated.");
    }

    private bool EnsureWorkspaceActionAllowed()
    {
        if (_viewModel.CanExecuteWorkspace)
        {
            return true;
        }

        EditorDialog.ShowInfo(
            this,
            "Workspace action unavailable",
            _viewModel.IsDevelopmentConfig
                ? "Live workspace actions require the canonical installed configuration. Temporary editor configurations are read-only for lifecycle operations."
                : "Save or discard the current draft before running a live workspace action.");
        return false;
    }

    private string CurrentSetId()
    {
        return _viewModel.SelectedSet?.Info.Id ?? "";
    }

    private Task RunWorkspaceCliActionAsync(
        string title,
        string heading,
        string description,
        IReadOnlyList<string> arguments,
        TimeSpan timeout,
        bool reloadAfter,
        string successMessage)
    {
        var setId = CurrentSetId();
        var runner = new WorkspaceCommandRunner(
            PwshLocator.Resolve(),
            WorkspaceScriptLocator.Resolve(),
            null);

        OperationDialog.Run(
            this,
            title,
            heading,
            description,
            async (progress, cancellationToken) =>
            {
                progress.Report($"Running: ws {string.Join(" ", arguments)}");
                var result = await runner.RunAsync(arguments, timeout, cancellationToken);

                if (!string.IsNullOrWhiteSpace(result.Combined))
                {
                    progress.Report(result.Combined);
                }

                if (!result.Success)
                {
                    return new OperationDialogResult(false, $"Command failed with exit code {result.ExitCode}.");
                }

                if (string.Equals(result.Output.Trim(), "Cancelled.", StringComparison.OrdinalIgnoreCase))
                {
                    return new OperationDialogResult(false, "Cancelled.");
                }

                if (reloadAfter && !string.IsNullOrWhiteSpace(setId))
                {
                    progress.Report("Reloading the saved configuration...");
                    await _viewModel.LoadAsync(setId);
                    RefreshAfterAdminChange();
                }

                return new OperationDialogResult(true, successMessage);
            });

        return Task.CompletedTask;
    }

    private void ToolsButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { ContextMenu: not null } button)
        {
            button.ContextMenu.PlacementTarget = button;
            button.ContextMenu.IsOpen = true;
        }
    }

    private async void HealthCheckMenuItem_Click(object sender, RoutedEventArgs e)
    {
        await RunDiagnosticCommandAsync(
            "Installation health",
            "Running the DevWS installation health check",
            "Read-only checks of installed files, tasks, protected runtime, configuration and generated hotkeys.",
            new[] { "doctor" },
            TimeSpan.FromSeconds(120));
    }

    private async void LiveStatusMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrWhiteSpace(CurrentSetId()))
        {
            return;
        }

        await RunDiagnosticCommandAsync(
            "Live workspace status",
            $"Live status for '{CurrentSetId()}'",
            "Read-only observation of managed terminals, applications, host readiness and cwd tracking.",
            new[] { "status", CurrentSetId() },
            TimeSpan.FromSeconds(60));
    }

    private async void MonitorTopologyMenuItem_Click(object sender, RoutedEventArgs e)
    {
        await RunDiagnosticCommandAsync(
            "Monitor topology",
            "Reading monitor topology",
            "Read-only monitor identities, rectangles, work areas and exact topology fingerprint.",
            new[] { "monitors" },
            TimeSpan.FromSeconds(30));
    }

    private async void EditConfigurationMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_viewModel.IsDraftDirty || _viewModel.HasDraftConflict)
        {
            EditorDialog.ShowInfo(this, "Edit configuration", "Save or discard the current draft before editing the canonical configuration externally.");
            return;
        }

        await RunDiagnosticCommandAsync(
            "Edit configuration",
            "Safe configuration editing",
            "The external editor opens a validated copy. Close the editor to validate and commit changes; invalid JSON or schema leaves the canonical file unchanged.",
            new[] { "edit" },
            TimeSpan.FromHours(2),
            reloadAfter: true,
            successMessage: "Configuration editing session completed.");
    }

    private void ReloadShortcutsMenuItem_Click(object sender, RoutedEventArgs e)
    {
        OperationDialog.Run(
            this,
            "Reload shortcuts",
            "Reloading the managed shortcut handler",
            "Regenerates the derived bindings from canonical configuration and reloads the running customized TerminalShortcut process. It does not start the disabled Startup script.",
            async (progress, cancellationToken) =>
            {
                progress.Report("Reloading TerminalShortcut.ahk...");
                var result = await _viewModel.ReloadHotkeysAsync();

                if (result is null)
                {
                    return new OperationDialogResult(false, _viewModel.ErrorText);
                }

                if (!result.HotkeysReloaded)
                {
                    var warning = string.IsNullOrWhiteSpace(result.Warning)
                        ? "A replacement AutoHotkey process was not confirmed."
                        : result.Warning;
                    progress.Report(warning);
                    return new OperationDialogResult(false, warning);
                }

                var message = $"Shortcuts reloaded. AutoHotkey PID {result.OldPid} -> {result.NewPid}.";
                progress.Report(message);

                if (!string.IsNullOrWhiteSpace(result.Warning))
                {
                    progress.Report(result.Warning);
                }

                return new OperationDialogResult(true, message);
            });
    }

    private async void ResetFallbackLayoutMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_viewModel.IsDraftDirty || _viewModel.HasDraftConflict)
        {
            EditorDialog.ShowInfo(this, "Restore fallback layout", "Save or discard the current draft before resetting canonical layout defaults.");
            return;
        }

        var confirmed = EditorDialog.ShowConfirm(
            this,
            "Restore bundled fallback layout",
            "Restore universal fallback rectangles for matching items from the bundled default workspace?\n\nDisplay profiles and all other configuration are preserved. No live window is moved.",
            "Restore fallbacks",
            "Cancel");

        if (!confirmed)
        {
            return;
        }

        await RunDiagnosticCommandAsync(
            "Restore fallback layout",
            "Restoring bundled fallback geometry",
            "Only universal fallback item.layout rectangles are restored. Display profiles, commands, paths and workspace membership are unchanged.",
            new[] { "reset-layout", CurrentSetId(), "-Force" },
            TimeSpan.FromSeconds(60),
            reloadAfter: true,
            successMessage: "Bundled fallback layout defaults restored.");
    }

    private Task RunDiagnosticCommandAsync(
        string title,
        string heading,
        string description,
        IReadOnlyList<string> arguments,
        TimeSpan timeout,
        bool reloadAfter = false,
        string successMessage = "Command completed.")
    {
        var setId = CurrentSetId();
        var runner = new WorkspaceCommandRunner(
            PwshLocator.Resolve(),
            WorkspaceScriptLocator.Resolve(),
            _viewModel.IsDevelopmentConfig ? _viewModel.ConfigEffectivePath : null);

        OperationDialog.Run(
            this,
            title,
            heading,
            description,
            async (progress, cancellationToken) =>
            {
                progress.Report($"Running: ws {string.Join(" ", arguments)}");
                var result = await runner.RunAsync(arguments, timeout, cancellationToken);

                if (!string.IsNullOrWhiteSpace(result.Combined))
                {
                    progress.Report(result.Combined);
                }

                if (!result.Success)
                {
                    return new OperationDialogResult(false, $"Command failed with exit code {result.ExitCode}.");
                }

                if (reloadAfter && !string.IsNullOrWhiteSpace(setId))
                {
                    progress.Report("Reloading the saved configuration...");
                    await _viewModel.LoadAsync(setId);
                    RefreshAfterAdminChange();
                }

                return new OperationDialogResult(true, successMessage);
            });

        return Task.CompletedTask;
    }

    private void ShortcutsButton_Click(object sender, RoutedEventArgs e)
    {
        if (_viewModel.Draft is null || _viewModel.SelectedSet is null)
        {
            return;
        }

        var defaultSetId = _viewModel.Sets
            .FirstOrDefault(set => set.Info.IsDefault)?.Info.Id ?? _viewModel.SelectedSet.Info.Id;
        var dialog = new ShortcutManagerWindow(
            _viewModel.Sets,
            defaultSetId,
            _viewModel.Draft.GetDefaultHotkey(),
            _viewModel.Draft.GetShortcutBindings(),
            async (bindings, defaultHotkey) =>
            {
                var result = await _viewModel.SaveShortcutsAsync(bindings, defaultHotkey);

                if (result is null)
                {
                    return new ShortcutApplyOutcome(false, _viewModel.ErrorText);
                }

                RefreshAfterAdminChange();

                var message = string.IsNullOrWhiteSpace(result.Warning)
                    ? result.Message
                    : $"{result.Message} {result.Warning}";

                return new ShortcutApplyOutcome(true, message);
            })
        {
            Owner = this
        };

        dialog.ShowDialog();
    }

    private void ProfilesButton_Click(object sender, RoutedEventArgs e)
    {
        if (_viewModel.Draft is null || _viewModel.SelectedSet is null)
        {
            return;
        }

        var dialog = new ProfileManagerWindow(
            () => _viewModel.LoadProfilesAsync(),
            GetProfileManagerItems,
            async (action, profileId, newId, itemId, rect) =>
            {
                var result = await _viewModel.ManageProfileAsync(action, profileId, newId, itemId, rect);

                if (result is null)
                {
                    return new ProfileManageOutcome(false, _viewModel.ErrorText);
                }

                RefreshAfterAdminChange();
                return new ProfileManageOutcome(true, result.Message);
            },
            CaptureLiveLayoutIntoProfileAsync,
            !_viewModel.IsDevelopmentConfig,
            null)
        {
            Owner = this
        };

        dialog.ShowDialog();
    }

    private IReadOnlyList<ProfileManagerItem> GetProfileManagerItems()
    {
        return _viewModel.Items.Select(item => new ProfileManagerItem(
            item.Item.ItemId,
            item.Item.Type,
            item.Item.Enabled,
            item.Item.GeometryControlledByApp,
            item.Item.FallbackRect ?? item.Item.Rect,
            item.Item.ProfileEntries)).ToArray();
    }

    private Task<ProfileCaptureOutcome> CaptureLiveLayoutIntoProfileAsync(Window owner, string profileId)
    {
        if (_viewModel.IsDevelopmentConfig || _viewModel.SelectedSet is null)
        {
            return Task.FromResult(new ProfileCaptureOutcome(
                false,
                "Live layout capture requires the canonical installed configuration.",
                null));
        }

        var setId = _viewModel.SelectedSet.Info.Id;
        var runner = new WorkspaceCommandRunner(
            PwshLocator.Resolve(),
            WorkspaceScriptLocator.Resolve(),
            null);

        var result = OperationDialog.Run(
            owner,
            "Capture display profile",
            $"Capture live layout into '{profileId}'",
            "All enabled managed windows must resolve on a stable exact monitor topology. No live window is moved.",
            async (progress, cancellationToken) =>
            {
                progress.Report("Reading live window geometry...");
                var command = await runner.RunAsync(
                    new[] { "save-layout", setId, "--profile", profileId },
                    TimeSpan.FromSeconds(180),
                    cancellationToken);

                var output = command.Combined;

                if (!command.Success)
                {
                    progress.Report(output);
                    return new OperationDialogResult(false, $"Capture failed with exit code {command.ExitCode}.");
                }

                if (output.Contains("Nothing was saved", StringComparison.OrdinalIgnoreCase) ||
                    output.Contains("Nothing was changed", StringComparison.OrdinalIgnoreCase) ||
                    output.Contains("No enabled workspace items", StringComparison.OrdinalIgnoreCase) ||
                    output.Contains("No managed geometry targets", StringComparison.OrdinalIgnoreCase))
                {
                    progress.Report(output);
                    return new OperationDialogResult(false, "The capture did not save a complete profile.");
                }

                if (!output.Contains("Storage: profile", StringComparison.OrdinalIgnoreCase))
                {
                    progress.Report(output);
                    return new OperationDialogResult(false, "The capture did not report profile storage.");
                }

                progress.Report("Reloading the saved configuration...");
                await _viewModel.LoadAsync(setId);
                RefreshAfterAdminChange();
                progress.Report(output);
                return new OperationDialogResult(true, $"Captured display profile '{profileId}'.");
            });

        return Task.FromResult(new ProfileCaptureOutcome(
            result?.Success == true,
            result?.Message ?? "Capture was cancelled.",
            result?.Success == true ? profileId : null));
    }

    private async void NewWorkspaceButton_Click(object sender, RoutedEventArgs e)
    {
        var suggested = SuggestWorkspaceId("new-workspace");
        var id = EditorTextInputDialog.Show(
            this,
            "Create empty workspace",
            "Create a configuration-only workspace with no windows. Nothing is launched or captured.",
            suggested,
            "Create",
            "Workspace name",
            ValidateWorkspaceId);

        if (id is null)
        {
            return;
        }

        await RunWorkspaceAdminAsync("create", null, id);
    }

    private async void DuplicateWorkspaceButton_Click(object sender, RoutedEventArgs e)
    {
        var current = _viewModel.SelectedSet?.Info.Id;

        if (string.IsNullOrWhiteSpace(current))
        {
            return;
        }

        var suggested = SuggestWorkspaceId($"{current}-copy");
        var id = EditorTextInputDialog.Show(
            this,
            "Duplicate workspace",
            $"Create a copy of '{current}', including its items, tabs, geometry and layout profiles.",
            suggested,
            "Duplicate",
            "New workspace name",
            ValidateWorkspaceId);

        if (id is null)
        {
            return;
        }

        await RunWorkspaceAdminAsync("duplicate", current, id);
    }

    private async void RenameWorkspaceButton_Click(object sender, RoutedEventArgs e)
    {
        var current = _viewModel.SelectedSet?.Info.Id;

        if (string.IsNullOrWhiteSpace(current))
        {
            return;
        }

        var id = EditorTextInputDialog.Show(
            this,
            "Rename workspace",
            "Rename the workspace in configuration. Running windows are not closed, moved or relaunched.",
            current,
            "Rename",
            "Workspace name",
            ValidateWorkspaceId);

        if (id is null)
        {
            return;
        }

        await RunWorkspaceAdminAsync("rename", current, id);
    }

    private async void DefaultWorkspaceButton_Click(object sender, RoutedEventArgs e)
    {
        var current = _viewModel.SelectedSet?.Info.Id;

        if (string.IsNullOrWhiteSpace(current))
        {
            return;
        }

        if (_viewModel.SelectedSet?.Info.IsDefault == true)
        {
            EditorDialog.ShowInfo(this, "Default workspace", $"'{current}' is already the default workspace.");
            return;
        }

        var confirmed = EditorDialog.ShowConfirm(
            this,
            "Make default workspace",
            $"Make '{current}' the workspace restored by the default shortcut and bare 'ws launch'?",
            "Make default",
            "Cancel");

        if (!confirmed)
        {
            return;
        }

        await RunWorkspaceAdminAsync("set-default", current, null);
    }

    private async void DeleteWorkspaceButton_Click(object sender, RoutedEventArgs e)
    {
        var selected = _viewModel.SelectedSet;
        var current = selected?.Info.Id;

        if (string.IsNullOrWhiteSpace(current))
        {
            return;
        }

        if (_viewModel.Sets.Count <= 1)
        {
            EditorDialog.ShowInfo(this, "Delete workspace", "At least one workspace must remain configured.");
            return;
        }

        var boundHotkeys = _viewModel.Draft?.GetShortcutBindings()
            .Where(binding => string.Equals(binding.SetId, current, StringComparison.OrdinalIgnoreCase))
            .Select(binding => binding.Hotkey)
            .ToArray() ?? Array.Empty<string>();
        var replacements = _viewModel.Sets
            .Where(set => !string.Equals(set.Info.Id, current, StringComparison.OrdinalIgnoreCase))
            .ToArray();

        var dialog = new WorkspaceDeleteDialog(
            current,
            selected?.Info.IsDefault == true,
            replacements,
            boundHotkeys)
        {
            Owner = this
        };

        if (dialog.ShowDialog() != true)
        {
            return;
        }

        var result = await _viewModel.ManageWorkspaceAsync(
            "delete",
            current,
            null,
            dialog.ReplacementDefault,
            removeBindings: boundHotkeys.Length > 0);

        if (result is null)
        {
            EditorDialog.ShowError(this, "Delete workspace failed", _viewModel.ErrorText);
            return;
        }

        RefreshAfterAdminChange();

        if (!string.IsNullOrWhiteSpace(result.BindingsWarning))
        {
            EditorDialog.ShowInfo(this, "Workspace deleted", result.BindingsWarning);
        }
    }

    private void AddItemButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { ContextMenu: not null } button)
        {
            button.ContextMenu.PlacementTarget = button;
            button.ContextMenu.IsOpen = true;
        }
    }

    private async void AddTerminalItem_Click(object sender, RoutedEventArgs e)
    {
        if (!_viewModel.CanManageWorkspace || _viewModel.SelectedSet is null)
        {
            EditorDialog.ShowInfo(this, "Add item unavailable", "Save or discard the current draft first.");
            return;
        }

        var dialog = new TerminalItemDialog(SuggestItemId("new-terminal"))
        {
            Owner = this
        };

        if (dialog.ShowDialog() != true || dialog.Result is null)
        {
            return;
        }

        var draft = dialog.Result;
        var terminal = new
        {
            path = draft.Path,
            activeTab = draft.ActiveTab,
            tabs = draft.Tabs.Select(tab => new
            {
                command = string.IsNullOrWhiteSpace(tab.Command) ? null : tab.Command,
                args = tab.Args,
                path = string.IsNullOrWhiteSpace(tab.PathOverride) ? null : tab.PathOverride,
                titleMode = string.IsNullOrWhiteSpace(tab.TitleMode) ? "auto" : tab.TitleMode,
                title = tab.CustomTitle
            }).ToArray()
        };

        await RunItemAdminAsync("add-terminal", null, draft.Id, terminal, null, null);
    }

    private async void AddApplicationItem_Click(object sender, RoutedEventArgs e)
    {
        if (!_viewModel.CanManageWorkspace || _viewModel.SelectedSet is null)
        {
            EditorDialog.ShowInfo(this, "Add item unavailable", "Save or discard the current draft first.");
            return;
        }

        var dialog = new ApplicationItemDialog(
            SuggestItemId("new-application"),
            DiscoverRunningApplicationsAsync)
        {
            Owner = this
        };

        if (dialog.ShowDialog() != true || dialog.Result is null)
        {
            return;
        }

        var draft = dialog.Result;
        var app = new
        {
            launchKind = draft.LaunchKind,
            launchValue = draft.LaunchValue,
            matchKind = draft.MatchKind,
            matchValue = draft.MatchValue,
            instanceMode = draft.InstanceMode,
            windowHandling = draft.WindowHandling,
            managedWindowAssignment = draft.ManagedWindowAssignment,
            args = draft.Args
        };

        await RunItemAdminAsync("add-app", null, draft.Id, null, app, null);
    }

    private async void ItemRename_Click(object sender, RoutedEventArgs e)
    {
        var item = GetContextItem(sender);

        if (item is null)
        {
            return;
        }

        SelectItemForAction(item);
        var id = EditorTextInputDialog.Show(
            this,
            "Rename item",
            $"Rename '{item.Item.ItemId}'. Terminal window identities are preserved and live windows are not changed.",
            item.Item.ItemId,
            "Rename",
            "Item name",
            ValidateItemId);

        if (id is null)
        {
            return;
        }

        await RunItemAdminAsync("rename", item.Item.ItemId, id, null, null, null);
    }

    private async void ItemDuplicate_Click(object sender, RoutedEventArgs e)
    {
        var item = GetContextItem(sender);

        if (item is null)
        {
            return;
        }

        SelectItemForAction(item);
        var suggested = SuggestItemId($"{item.Item.ItemId}-copy");
        var id = EditorTextInputDialog.Show(
            this,
            "Duplicate item",
            $"Duplicate '{item.Item.ItemId}'. Cloned terminals receive new window identities; cloned applications start disabled.",
            suggested,
            "Duplicate",
            "New item name",
            ValidateItemId);

        if (id is null)
        {
            return;
        }

        await RunItemAdminAsync("duplicate", item.Item.ItemId, id, null, null, null);
    }

    private async void ItemToggleEnabled_Click(object sender, RoutedEventArgs e)
    {
        var item = GetContextItem(sender);

        if (item is null)
        {
            return;
        }

        SelectItemForAction(item);
        await RunItemAdminAsync(
            "set-enabled",
            item.Item.ItemId,
            null,
            null,
            null,
            !item.Item.Enabled);
    }

    private async void ItemRemove_Click(object sender, RoutedEventArgs e)
    {
        var item = GetContextItem(sender);

        if (item is null)
        {
            return;
        }

        SelectItemForAction(item);
        var confirmed = EditorDialog.ShowConfirm(
            this,
            "Remove item",
            $"Remove '{item.Item.ItemId}' from the workspace configuration?\n\nRunning windows are not closed and no files are deleted.",
            "Remove",
            "Cancel");

        if (!confirmed)
        {
            return;
        }

        await RunItemAdminAsync("remove", item.Item.ItemId, null, null, null, null);
    }

    private async Task RunItemAdminAsync(
        string action,
        string? itemId,
        string? newId,
        object? terminal,
        object? app,
        bool? enabled)
    {
        if (_viewModel.SelectedSet is null)
        {
            return;
        }

        var result = await _viewModel.ManageItemAsync(
            action,
            _viewModel.SelectedSet.Info.Id,
            itemId,
            newId,
            terminal,
            app,
            enabled);

        if (result is null)
        {
            EditorDialog.ShowError(this, "Item action failed", _viewModel.ErrorText);
            return;
        }

        RefreshAfterAdminChange();
    }

    private async Task<IReadOnlyList<CaptureApplicationRow>> DiscoverRunningApplicationsAsync()
    {
        var runner = new CaptureRunner(
            PwshLocator.Resolve(),
            WorkspaceScriptLocator.Resolve(),
            _viewModel.IsDevelopmentConfig ? _viewModel.ConfigEffectivePath : null);
        var preview = await runner.PreviewBasicAsync();
        return preview.Applications
            .Where(app => !string.IsNullOrWhiteSpace(app.ProcessPath) ||
                          !string.IsNullOrWhiteSpace(app.ProcessName))
            .OrderBy(app => app.DisplayName, StringComparer.OrdinalIgnoreCase)
            .ToArray();
    }

    private static ItemOption? GetContextItem(object sender)
    {
        return (sender as FrameworkElement)?.DataContext as ItemOption;
    }

    private void SelectItemForAction(ItemOption item)
    {
        _viewModel.SelectItem(item);
        SyncSelectionFromViewModel();
        SyncScopeSelection();
        _viewModel.RefreshEditFields();
        UpdateStatus();
    }

    private string SuggestItemId(string baseId)
    {
        var id = baseId;
        var suffix = 2;

        while (_viewModel.Items.Any(item =>
                   string.Equals(item.Item.ItemId, id, StringComparison.OrdinalIgnoreCase)))
        {
            id = $"{baseId}-{suffix++}";
        }

        return id;
    }

    private static string? ValidateItemId(string value)
    {
        if (!Regex.IsMatch(value, "^[A-Za-z0-9._-]+$"))
        {
            return "Use only letters, digits, '.', '_' and '-'.";
        }

        return null;
    }

    private void AppLaunchKindCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (AppBrowseButton is not null)
        {
            AppBrowseButton.IsEnabled = SelectedTag(AppLaunchKindCombo) == "exe";
        }
    }

    private void AppBrowseButton_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new Microsoft.Win32.OpenFileDialog
        {
            Title = "Choose an application executable",
            Filter = "Applications (*.exe)|*.exe|All files (*.*)|*.*",
            CheckFileExists = true,
            Multiselect = false
        };

        if (dialog.ShowDialog(this) == true)
        {
            SelectTag(AppLaunchKindCombo, "exe");
            AppLaunchValueBox.Text = dialog.FileName;

            if (string.IsNullOrWhiteSpace(AppMatchValueBox.Text))
            {
                AppMatchValueBox.Text = Path.GetFileName(dialog.FileName);
            }
        }
    }

    private async void ApplyAppSettingsButton_Click(object sender, RoutedEventArgs e)
    {
        var item = _viewModel.SelectedItem;

        if (item is null || !item.IsApplication || _viewModel.SelectedSet is null)
        {
            return;
        }

        var launchKind = SelectedTag(AppLaunchKindCombo) ?? "exe";
        var launchValue = AppLaunchValueBox.Text.Trim();
        var matchKind = SelectedTag(AppMatchKindCombo) ?? "exe";
        var matchValue = AppMatchValueBox.Text.Trim();
        var instanceMode = SelectedTag(AppInstanceModeCombo) ?? "dedicated";
        var windowHandling = SelectedTag(AppWindowHandlingCombo) ?? "single";
        var managedWindowAssignment = SelectedTag(AppManagedWindowAssignmentCombo) ?? "flexible";
        var args = AppArgsBox.Text
            .Split(new[] { "\r\n", "\n" }, StringSplitOptions.RemoveEmptyEntries)
            .Select(argument => argument.Trim())
            .Where(argument => argument.Length > 0)
            .ToArray();

        if (string.IsNullOrWhiteSpace(launchValue))
        {
            EditorDialog.ShowError(this, "Application settings", "A launch value is required.");
            return;
        }

        if (launchKind == "exe" && !File.Exists(launchValue))
        {
            EditorDialog.ShowError(this, "Application settings", $"The executable does not exist:\n{launchValue}");
            return;
        }

        if (string.IsNullOrWhiteSpace(matchValue))
        {
            EditorDialog.ShowError(this, "Application settings", "A window matching value is required.");
            return;
        }

        if (launchKind == "appId" && args.Length > 0)
        {
            EditorDialog.ShowError(this, "Application settings", "Application ID launches do not support startup arguments.");
            return;
        }

        if ((windowHandling == "externalSession" || windowHandling == "managedWindows") && instanceMode != "shared")
        {
            EditorDialog.ShowError(this, "Application settings", "Application-managed and managed windows require shared instance mode.");
            return;
        }

        var result = await _viewModel.SaveAppSettingsAsync(
            _viewModel.SelectedSet.Info.Id,
            item.Item.ItemId,
            launchKind,
            launchValue,
            args,
            matchKind,
            matchValue,
            instanceMode,
            windowHandling,
            managedWindowAssignment);

        if (result is null)
        {
            EditorDialog.ShowError(this, "Application settings failed", _viewModel.ErrorText);
            return;
        }

        RefreshAfterAdminChange();
        PopulateAppSettingsFields();
    }

    private void PopulateAppSettingsFields()
    {
        var item = _viewModel.SelectedItem;

        PopulateManagedWindowFields();

        if (item is null || !item.IsApplication)
        {
            return;
        }

        SelectTag(AppLaunchKindCombo, string.IsNullOrWhiteSpace(item.Item.LaunchKind) ? "exe" : item.Item.LaunchKind);
        AppLaunchValueBox.Text = item.Item.LaunchValue;
        AppArgsBox.Text = string.Join(Environment.NewLine, item.Item.Args);
        SelectTag(AppMatchKindCombo, string.IsNullOrWhiteSpace(item.Item.MatchKind) ? "exe" : item.Item.MatchKind);
        AppMatchValueBox.Text = item.Item.MatchValue;
        SelectTag(AppInstanceModeCombo, string.IsNullOrWhiteSpace(item.Item.InstanceMode) ? "dedicated" : item.Item.InstanceMode);
        SelectTag(AppWindowHandlingCombo, string.IsNullOrWhiteSpace(item.Item.WindowHandling) ? "single" : item.Item.WindowHandling);
        var assignment = string.Equals(item.Item.WindowHandling, "managedWindows", StringComparison.OrdinalIgnoreCase)
            ? (string.IsNullOrWhiteSpace(item.Item.ManagedWindowAssignment) ? "strict" : item.Item.ManagedWindowAssignment)
            : "flexible";
        SelectTag(AppManagedWindowAssignmentCombo, assignment);
        AppBrowseButton.IsEnabled = SelectedTag(AppLaunchKindCombo) == "exe";
    }

    private void PopulateManagedWindowFields()
    {
        var state = _viewModel.GetSelectedManagedWindow();
        var item = _viewModel.SelectedItem;

        if (state is null || item is null)
        {
            return;
        }

        ManagedWindowNameBox.Text = state.Name;
        SelectTag(ManagedWindowMatchKindCombo, string.IsNullOrWhiteSpace(state.TitleMatchKind) ? "contains" : state.TitleMatchKind);
        ManagedWindowMatchValueBox.Text = state.TitleMatchValue;
        ManagedWindowEnabledCheck.IsChecked = state.Enabled;
    }

    private void ApplyManagedWindowSettingsButton_Click(object sender, RoutedEventArgs e)
    {
        var item = _viewModel.SelectedItem;
        var state = _viewModel.GetSelectedManagedWindow();

        if (item is null || state is null ||
            string.IsNullOrWhiteSpace(item.Item.ManagedParentId) ||
            string.IsNullOrWhiteSpace(item.Item.ManagedWindowId))
        {
            return;
        }

        var applied = _viewModel.ApplyManagedWindowSettings(
            item.Item.ManagedParentId,
            item.Item.ManagedWindowId,
            ManagedWindowNameBox.Text,
            ManagedWindowEnabledCheck.IsChecked == true,
            SelectedTag(ManagedWindowMatchKindCombo) ?? "contains",
            ManagedWindowMatchValueBox.Text);

        if (!applied)
        {
            EditorDialog.ShowError(this, "Managed window settings failed", _viewModel.ErrorText);
            return;
        }

        UpdateStatus();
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

    private async Task RunWorkspaceAdminAsync(string action, string? setId, string? newId)
    {
        var result = await _viewModel.ManageWorkspaceAsync(action, setId, newId);

        if (result is null)
        {
            EditorDialog.ShowError(this, "Workspace action failed", _viewModel.ErrorText);
            return;
        }

        RefreshAfterAdminChange();

        if (!string.IsNullOrWhiteSpace(result.BindingsWarning))
        {
            EditorDialog.ShowInfo(this, "Workspace updated", $"{result.Message}\n\n{result.BindingsWarning}");
        }
    }

    private void RefreshAfterAdminChange()
    {
        UpdateCanvasFromViewModel(resetView: true);
        SyncSelectionFromViewModel();
        SyncScopeSelection();
        _viewModel.RefreshEditFields();
        UpdateModeChrome();
        UpdateStatus();
    }

    private string SuggestWorkspaceId(string baseId)
    {
        var id = baseId;
        var suffix = 2;

        while (_viewModel.Sets.Any(set => string.Equals(set.Info.Id, id, StringComparison.OrdinalIgnoreCase)))
        {
            id = $"{baseId}-{suffix++}";
        }

        return id;
    }

    private static string? ValidateWorkspaceId(string value)
    {
        if (!Regex.IsMatch(value, "^[A-Za-z0-9._-]+$"))
        {
            return "Use only letters, digits, '.', '_' and '-'.";
        }

        return null;
    }

    private async void CaptureLiveUpdateWorkspace_Click(object sender, RoutedEventArgs e)
    {
        if (_canvasMode != CanvasMode.Live)
        {
            return;
        }

        await OpenCaptureAsync(GetRecentCapturePreview(), CaptureMode.UpdateSelectedWorkspace);
    }

    private async void CaptureLiveNewWorkspace_Click(object sender, RoutedEventArgs e)
    {
        if (_canvasMode != CanvasMode.Live)
        {
            return;
        }

        await OpenCaptureAsync(GetRecentCapturePreview(), CaptureMode.NewWorkspace);
    }

    private CapturePreviewData? GetRecentCapturePreview()
    {
        return _livePreview is not null &&
               _liveCapturedAt is not null &&
               string.Equals(_livePreview.BaseSha256, _viewModel.ConfigRevision, StringComparison.Ordinal) &&
               DateTimeOffset.Now - _liveCapturedAt.Value < TimeSpan.FromSeconds(60)
            ? _livePreview
            : null;
    }

    private void SetRecentCapturePreview(CapturePreviewData? preview)
    {
        if (preview is null)
        {
            return;
        }

        _livePreview = preview;
        _liveCapturedAt = DateTimeOffset.Now;
        _liveWindowCount = preview.Applications.Sum(application => application.Windows.Count) +
                           preview.Terminals.Count;

        foreach (var terminal in preview.Terminals)
        {
            if (terminal.Managed || string.IsNullOrWhiteSpace(terminal.LastCwdStatus))
            {
                continue;
            }

            _directorySuggestionCache[CaptureTerminalRow.DirectoryCacheKey(terminal.Hwnd, terminal.Title)] =
                new CaptureDirectorySuggestion
                {
                    Hwnd = terminal.Hwnd,
                    IsOpenCode = terminal.IsOpenCode,
                    SuggestedPath = terminal.LastSuggestedPath,
                    CwdStatus = terminal.LastCwdStatus,
                    Candidates = terminal.LastDirectoryCandidates
                };
        }
    }

    private async Task OpenCaptureAsync(CapturePreviewData? preloadedPreview, CaptureMode mode)
    {
        if (_viewModel.IsDraftDirty || _viewModel.HasDraftConflict)
        {
            EditorDialog.ShowInfo(this, "Capture unavailable", "Save or discard the current draft before capturing the desktop.");
            return;
        }

        if (!_viewModel.Writable)
        {
            EditorDialog.ShowInfo(this, "Capture unavailable", "This configuration is read-only. Capture needs a writable workspace configuration.");
            return;
        }

        if (mode == CaptureMode.UpdateSelectedWorkspace && _viewModel.SelectedSet is null)
        {
            EditorDialog.ShowInfo(this, "Capture unavailable", "Select a workspace to update, or use Capture new workspace.");
            return;
        }

        try
        {
            var runner = new CaptureRunner(
                PwshLocator.Resolve(),
                WorkspaceScriptLocator.Resolve(),
                _viewModel.ConfigEffectivePath);
            var dialog = new CaptureCurrentDesktopWindow(
                runner,
                mode,
                _viewModel.IsDevelopmentConfig,
                _viewModel.ConfigEffectivePath,
                preloadedPreview,
                _directorySuggestionCache,
                _viewModel.SelectedSet?.Info.Id)
            {
                Owner = this
            };

            var result = dialog.ShowDialog();

            if (result != true || string.IsNullOrWhiteSpace(dialog.SavedSetId))
            {
                SetRecentCapturePreview(dialog.LastPreview);
                RefreshLiveBannerState();
                return;
            }

            // The preview used to build this save has the pre-save revision.
            // Keeping it as a recent capture would make the next update fail
            // with an avoidable stale-base refusal.
            _livePreview = null;
            _liveCapturedAt = null;
            _liveWindowCount = 0;
            SwitchToSavedMode();

            await _viewModel.LoadAsync(dialog.SavedSetId);
            UpdateCanvasFromViewModel(resetView: true);
            SyncSelectionFromViewModel();
            SyncScopeSelection();
            _viewModel.RefreshEditFields();
            UpdateModeChrome();
            UpdateStatus();
        }
        catch (Exception ex)
        {
            EditorDialog.ShowError(this, "Capture failed", ex.Message);
        }
    }

    private void SavedModeButton_Checked(object sender, RoutedEventArgs e)
    {
        if (_canvasMode == CanvasMode.Saved)
        {
            UpdateModeChrome();
            return;
        }

        SwitchToSavedMode();
        UpdateCanvasFromViewModel(resetView: true);
        SyncSelectionFromViewModel();
        SyncScopeSelection();
        _viewModel.RefreshEditFields();
        UpdateStatus();
    }

    private void SavedModeButton_Unchecked(object sender, RoutedEventArgs e)
    {
        if (_canvasMode == CanvasMode.Saved)
        {
            SavedModeButton.IsChecked = true;
        }
    }

    private async void LiveModeButton_Checked(object sender, RoutedEventArgs e)
    {
        if (_canvasMode == CanvasMode.Live)
        {
            UpdateModeChrome();
            return;
        }

        _canvasMode = CanvasMode.Live;
        _liveBusy = false;
        UpdateModeChrome();
        LiveBannerText.Text = "Discovering the live desktop...";
        LiveSelectionText.Text = "Read-only snapshot. Windows cannot be moved or resized from this view.";
        await RefreshLiveAsync();
    }

    private void LiveModeButton_Unchecked(object sender, RoutedEventArgs e)
    {
        if (_canvasMode == CanvasMode.Live)
        {
            LiveModeButton.IsChecked = true;
        }
    }

    private void SwitchToSavedMode()
    {
        _canvasMode = CanvasMode.Saved;
        _liveRequestId++;
        _liveBusy = false;
        Canvas.IsLivePreview = false;
        UpdateModeChrome();
    }

    private async Task RefreshLiveAsync()
    {
        if (_canvasMode != CanvasMode.Live || _liveBusy)
        {
            return;
        }

        var request = ++_liveRequestId;
        _liveBusy = true;
        _liveStatusText = "Discovering the live desktop...";
        LiveBannerText.Text = "Discovering the live desktop...";
        LiveSelectionText.Text = "Read-only snapshot. Windows cannot be moved or resized from this view.";
        UpdateStatus();

        try
        {
            var runner = new CaptureRunner(
                PwshLocator.Resolve(),
                WorkspaceScriptLocator.Resolve(),
                _viewModel.ConfigEffectivePath);
            var preview = await runner.PreviewBasicAsync();

            if (request != _liveRequestId || _canvasMode != CanvasMode.Live)
            {
                return;
            }

            SetRecentCapturePreview(preview);
            RenderLivePreview(preview);
        }
        catch (Exception ex)
        {
            if (request != _liveRequestId || _canvasMode != CanvasMode.Live)
            {
                return;
            }

            _livePreview = null;
            _liveCapturedAt = null;
            _liveWindowCount = 0;
            RenderLiveFailure();
            LiveBannerText.Text = "Live desktop discovery failed: " + ex.Message;
            LiveSelectionText.Text = "Switch to Saved workspace or try Refresh again.";
            _liveStatusText = "Live desktop discovery failed.";
            UpdateStatus();
        }
        finally
        {
            if (request == _liveRequestId)
            {
                _liveBusy = false;
                UpdateModeChrome();
            }
        }
    }

    private void RenderLivePreview(CapturePreviewData preview)
    {
        var items = new List<ProjectedItem>();
        var icons = new Dictionary<string, ImageSource>(StringComparer.Ordinal);

        foreach (var application in preview.Applications)
        {
            foreach (var window in application.Windows)
            {
                if (window.Rect is null || string.IsNullOrWhiteSpace(window.Hwnd))
                {
                    continue;
                }

                items.Add(new ProjectedItem
                {
                    ItemId = window.Hwnd,
                    Label = string.IsNullOrWhiteSpace(window.Title) ? application.DisplayName : window.Title,
                    Type = "app",
                    Enabled = true,
                    WindowHandling = "single",
                    EditableGeometry = false,
                    GeometryNote = "Live window snapshot. Read-only.",
                    Rect = window.Rect,
                    Source = application.DisplayName
                });

                if (application.Icon is not null)
                {
                    icons[window.Hwnd] = application.Icon;
                }
            }
        }

        foreach (var terminal in preview.Terminals)
        {
            if (terminal.Rect is null || string.IsNullOrWhiteSpace(terminal.Hwnd))
            {
                continue;
            }

            items.Add(new ProjectedItem
            {
                ItemId = terminal.Hwnd,
                Label = terminal.DisplayName,
                Type = "terminal",
                Enabled = true,
                WindowHandling = "single",
                EditableGeometry = false,
                GeometryNote = "Live terminal snapshot. Read-only.",
                Rect = terminal.Rect,
                Source = "terminal"
            });
        }

        _syncingSelection = true;

        try
        {
            Canvas.IsLivePreview = true;
            Canvas.SetData(
                preview.Monitors,
                items,
                preview.VirtualScreenRect,
                null,
                null,
                null,
                icons);
            Canvas.SelectItem(-1);
            Canvas.SelectMonitor(-1);
            Canvas.Fit();
        }
        finally
        {
            _syncingSelection = false;
        }

        _liveWindowCount = items.Count;
        var captured = _liveCapturedAt?.ToString("HH:mm:ss") ?? "now";
        LiveBannerText.Text = $"Actual open windows - {items.Count} windows - captured {captured} - read-only snapshot";
        LiveSelectionText.Text = "Read-only snapshot. Windows cannot be moved or resized from this view.";
        _liveStatusText = $"Live desktop: {items.Count} windows captured at {captured}.";
        UpdateStatus();
    }

    private void RenderLiveFailure()
    {
        _syncingSelection = true;

        try
        {
            Canvas.IsLivePreview = true;
            Canvas.SetData(
                _viewModel.Monitors.Select(monitor => monitor.Info).ToList(),
                Array.Empty<ProjectedItem>(),
                _viewModel.VirtualScreenRect,
                null);
            Canvas.SelectItem(-1);
            Canvas.SelectMonitor(-1);
            Canvas.Fit();
        }
        finally
        {
            _syncingSelection = false;
        }
    }

    private void RefreshLiveBannerState()
    {
        if (_canvasMode != CanvasMode.Live)
        {
            return;
        }

        if (_livePreview is not null && _liveCapturedAt is not null)
        {
            LiveBannerText.Text = $"Actual open windows - {_liveWindowCount} windows - captured {_liveCapturedAt.Value:HH:mm:ss} - read-only snapshot";
        }

        UpdateModeChrome();
    }

    private void UpdateModeChrome()
    {
        var live = _canvasMode == CanvasMode.Live;
        SavedModeButton.IsChecked = !live;
        LiveModeButton.IsChecked = live;
        CanvasTitleText.Text = live ? "Live desktop" : "Saved workspace";
        CanvasSetLabel.Visibility = live ? Visibility.Collapsed : Visibility.Visible;
        LiveBanner.Visibility = live ? Visibility.Visible : Visibility.Collapsed;
        ItemList.IsEnabled = !live;
        ItemList.Opacity = live ? 0.45 : 1.0;
        InspectorPanel.IsEnabled = !live;
        InspectorPanel.Opacity = live ? 0.45 : 1.0;
        AutomationProperties.SetName(CanvasRefreshButton, live ? "Refresh live desktop" : "Refresh saved workspace");
        UpdateStatus();
    }

    private async void SaveButton_Click(object sender, RoutedEventArgs e)
    {
        if (_viewModel.IsBusy || _viewModel.Draft is null)
        {
            EditorDialog.ShowInfo(this, "Save unavailable", _viewModel.SaveAvailabilityText);
            return;
        }

        if (_viewModel.HasDraftConflict || !_viewModel.Writable || _viewModel.SaveOutcomeUncertain)
        {
            EditorDialog.ShowInfo(this, "Save unavailable", _viewModel.SaveAvailabilityText);
            return;
        }

        if (!_viewModel.IsPreviewCurrent)
        {
            var previewed = await _viewModel.PreviewAsync();
            UpdateDraftOverlay();
            SyncScopeSelection();
            _viewModel.RefreshEditFields();
            UpdateStatus();

            if (!previewed)
            {
                ShowReview(2);
                EditorDialog.ShowError(
                    this,
                    "Could not prepare the save",
                    string.IsNullOrWhiteSpace(_viewModel.PreviewErrorText)
                        ? "The workspace preview failed. Review the details and try again."
                        : _viewModel.PreviewErrorText);
                return;
            }
        }

        if (_viewModel.PreviewNoChanges)
        {
            EditorDialog.ShowInfo(this, "Nothing to save", "This workspace already matches the saved configuration.");
            return;
        }

        if (_viewModel.Preview?.Review.RequiresAcknowledgement == true &&
            !_viewModel.IsPreviewAcknowledged)
        {
            ShowReview(2);
            EditorDialog.ShowInfo(this, "Review required", "Review the warnings in the Review panel, then choose Save changes again.");
            return;
        }

        if (!_viewModel.CanSave)
        {
            EditorDialog.ShowInfo(this, "Save unavailable", _viewModel.SaveAvailabilityText);
            return;
        }

        var setId = _viewModel.Draft.SetId;
        var path = string.IsNullOrWhiteSpace(_viewModel.ConfigEffectivePath)
            ? _viewModel.CanonicalPath
            : _viewModel.ConfigEffectivePath;
        var changes = _viewModel.PreviewDiffCount;
        var warningText = _viewModel.PreviewWarningCount > 0
            ? $"\n{_viewModel.PreviewWarningCount} warning(s) were reviewed."
            : "";
        var confirmed = EditorDialog.ShowConfirm(
            this,
            "Save workspace",
            $"Save {changes} change(s) to workspace '{setId}'?\n\n{path}{warningText}\n\n" +
            "Only the configuration file is written. Live windows are not moved, focused, or relaunched.",
            "Save workspace",
            "Cancel");

        if (!confirmed)
        {
            return;
        }

        var saved = await _viewModel.SaveAsync();
        UpdateDraftOverlay();
        SyncSelectionFromViewModel();
        SyncScopeSelection();
        _viewModel.RefreshEditFields();
        Canvas.Fit();
        UpdateStatus();

        if (!saved)
        {
            ShowReview(2);
        }

        if (!saved && _viewModel.SaveOutcomeUncertain)
        {
            EditorDialog.ShowError(
                this,
                "Save outcome uncertain",
                "The editor did not retry. Inspect the observed revision before editing or saving again.\n\n" +
                _viewModel.SaveObservedRevisionText);
        }
    }

    private async void PreviewButton_Click(object sender, RoutedEventArgs e)
    {
        var ok = await _viewModel.PreviewAsync();
        UpdateDraftOverlay();
        SyncScopeSelection();
        _viewModel.RefreshEditFields();

        if (!ok || _viewModel.PreviewWarningCount > 0)
        {
            ShowReview(2);
        }
        else
        {
            ShowReview(1);
        }

        UpdateStatus();
    }

    private void ShowReview(int tabIndex)
    {
        ReviewExpander.IsExpanded = true;
        PreviewTabControl.SelectedIndex = Math.Clamp(tabIndex, 0, PreviewTabControl.Items.Count - 1);
        Dispatcher.BeginInvoke(new Action(() => ReviewExpander.BringIntoView()));
    }

    private void ReviewWarningsButton_Click(object sender, RoutedEventArgs e)
    {
        _viewModel.AcknowledgePreviewWarnings();
        UpdateStatus();
    }

    private async void RefreshButton_Click(object sender, RoutedEventArgs e)
    {
        if (_canvasMode == CanvasMode.Live)
        {
            await RefreshLiveAsync();
            return;
        }

        await _viewModel.RefreshAsync();
        UpdateCanvasAfterRefresh();
        UpdateStatus();
    }

    private async void ApplyGeometryButton_Click(object sender, RoutedEventArgs e)
    {
        var applied = await _viewModel.ApplyGeometryAsync(
            _viewModel.EditX,
            _viewModel.EditY,
            _viewModel.EditW,
            _viewModel.EditH);

        if (applied)
        {
            UpdateDraftOverlay();
            SyncScopeSelection();
            _viewModel.RefreshEditFields();
        }

        UpdateStatus();
    }

    private async void RevertItemButton_Click(object sender, RoutedEventArgs e)
    {
        await _viewModel.RevertSelectedAsync();
        UpdateDraftOverlay();
        SyncScopeSelection();
        _viewModel.RefreshEditFields();
        UpdateStatus();
    }

    private async void DiscardDraftButton_Click(object sender, RoutedEventArgs e)
    {
        await _viewModel.DiscardDraftAsync(reload: _viewModel.HasDraftConflict);
        UpdateCanvasAfterRefresh();
        UpdateStatus();
    }

    private async void DiscardAndReloadButton_Click(object sender, RoutedEventArgs e)
    {
        await _viewModel.DiscardDraftAndReloadAsync();
        UpdateCanvasFromViewModel(resetView: true);
        SyncSelectionFromViewModel();
        SyncScopeSelection();
        _viewModel.RefreshEditFields();
        UpdateStatus();
    }

    private async void ConvertToRelativeButton_Click(object sender, RoutedEventArgs e)
    {
        await _viewModel.ConvertToRelativeAsync();
        UpdateDraftOverlay();
        SyncScopeSelection();
        _viewModel.RefreshEditFields();
        UpdateStatus();
    }

    private async void ConvertToAbsoluteButton_Click(object sender, RoutedEventArgs e)
    {
        await _viewModel.ConvertToAbsoluteAsync();
        UpdateDraftOverlay();
        SyncScopeSelection();
        _viewModel.RefreshEditFields();
        UpdateStatus();
    }

    private void GeometryField_PreviewKeyDown(object sender, System.Windows.Input.KeyEventArgs e)
    {
        if (e.Key == System.Windows.Input.Key.Enter)
        {
            ApplyGeometryButton_Click(sender, new RoutedEventArgs());
            e.Handled = true;
        }
    }

    private void FitButton_Click(object sender, RoutedEventArgs e)
    {
        Canvas.Fit();
        UpdateStatus();
    }

    private void ZoomInButton_Click(object sender, RoutedEventArgs e)
    {
        Canvas.ZoomBy(1.15);
        UpdateStatus();
    }

    private void ZoomOutButton_Click(object sender, RoutedEventArgs e)
    {
        Canvas.ZoomBy(1 / 1.15);
        UpdateStatus();
    }

    private void ResetViewButton_Click(object sender, RoutedEventArgs e)
    {
        Canvas.ResetView();
        UpdateStatus();
    }

    private void UpdateCanvasAfterRefresh()
    {
        if (_viewModel.HasDraftConflict)
        {
            UpdateDraftOverlay();
            UpdateStatus();
            return;
        }

        UpdateCanvasFromViewModel(resetView: false);
        SyncSelectionFromViewModel();
        SyncScopeSelection();
        _viewModel.RefreshEditFields();
    }

    private void UpdateCanvasFromViewModel(bool resetView)
    {
        if (_canvasMode == CanvasMode.Live)
        {
            UpdateStatus();
            return;
        }

        _syncingSelection = true;

        try
        {
            var icons = _viewModel.Items
                .Where(item => item.Icon is not null)
                .ToDictionary(item => item.Item.ItemId, item => item.Icon!, StringComparer.Ordinal);

            Canvas.SetData(
                _viewModel.Monitors.Select(monitor => monitor.Info).ToList(),
                _viewModel.Items.Select(item => item.Item).ToList(),
                _viewModel.VirtualScreenRect,
                _viewModel.WarningItemIds,
                _viewModel.CanvasDraftRects,
                _viewModel.CanvasPreviewRects,
                icons);

            if (resetView)
            {
                Canvas.Fit();
            }

            Canvas.SelectItem(_viewModel.SelectedItem is null ? -1 : _viewModel.Items.IndexOf(_viewModel.SelectedItem));
            Canvas.SelectMonitor(_viewModel.SelectedMonitor is null ? -1 : _viewModel.Monitors.IndexOf(_viewModel.SelectedMonitor));
        }
        finally
        {
            _syncingSelection = false;
        }

        UpdateStatus();
    }

    private void UpdateDraftOverlay()
    {
        if (_canvasMode == CanvasMode.Live)
        {
            UpdateStatus();
            return;
        }

        _syncingSelection = true;

        try
        {
            Canvas.SetDraftRects(_viewModel.CanvasDraftRects);
            Canvas.SetPreviewRects(_viewModel.CanvasPreviewRects);
            Canvas.SelectItem(_viewModel.SelectedItem is null ? -1 : _viewModel.Items.IndexOf(_viewModel.SelectedItem));
            Canvas.SelectMonitor(_viewModel.SelectedMonitor is null ? -1 : _viewModel.Monitors.IndexOf(_viewModel.SelectedMonitor));
        }
        finally
        {
            _syncingSelection = false;
        }
    }

    private void SyncSelectionFromViewModel()
    {
        if (_canvasMode == CanvasMode.Live)
        {
            UpdateStatus();
            return;
        }

        _syncingSelection = true;

        try
        {
            SetList.SelectedItem = _viewModel.SelectedSet;
            MonitorList.SelectedItem = _viewModel.SelectedMonitor;
            ItemList.SelectedItem = _viewModel.SelectedItem;
            Canvas.SelectItem(_viewModel.SelectedItem is null ? -1 : _viewModel.Items.IndexOf(_viewModel.SelectedItem));
            Canvas.SelectMonitor(_viewModel.SelectedMonitor is null ? -1 : _viewModel.Monitors.IndexOf(_viewModel.SelectedMonitor));
        }
        finally
        {
            _syncingSelection = false;
        }

        PopulateAppSettingsFields();
    }

    private void SyncScopeSelection()
    {
        _syncingSelection = true;

        try
        {
            ScopeCombo.SelectedIndex = _viewModel.SelectedScope is null
                ? -1
                : _viewModel.GeometryScopes.IndexOf(_viewModel.SelectedScope);
        }
        finally
        {
            _syncingSelection = false;
        }
    }

    private void UpdateStatus()
    {
        if (_canvasMode == CanvasMode.Live)
        {
            StatusText.Text = _liveStatusText;
            CanvasSubtitleText.Text = "Actual open windows on all connected monitors";
        }
        else
        {
            StatusText.Text = _viewModel.StatusMessage;
            CanvasSubtitleText.Text = _viewModel.MonitorSummaryText;
        }

        CanvasSubtitleText.ToolTip = CanvasSubtitleText.Text;
        ZoomText.Text = $"Zoom {Canvas.Transform.Zoom * 100:0}%";
    }

    protected override void OnClosing(CancelEventArgs e)
    {
        if (!_allowClose && _viewModel.IsDraftDirty)
        {
            var discard = EditorDialog.ShowConfirm(
                this,
                "Unsaved changes",
                "This window has unsaved changes.\n\nDiscard them and close the editor?",
                "Discard and close",
                "Stay");

            if (!discard)
            {
                e.Cancel = true;
                return;
            }
        }

        _viewModel.Dispose();
        base.OnClosing(e);
    }

    public async Task<bool> RunSmokeAsync(string? snapshotPath, string? logPath, bool saveSmoke = false)
    {
        try
        {
            await EnsureLoadedAsync();

            if (_viewModel.HasError || _viewModel.SelectedItem is null)
            {
                WriteSmokeLog(logPath, new
                {
                    success = false,
                    error = _viewModel.ErrorText,
                    integrity = _viewModel.IntegrityText,
                    timestampUtc = DateTime.UtcNow
                });
                _allowClose = true;
                _viewModel.Dispose();
                Close();
                return false;
            }

            var initialHandshakeMs = _viewModel.HandshakeMs;
            var initialLoadMs = _viewModel.LoadMs;
            var initialMetrics = _viewModel.LoadMetrics;

            if (_viewModel.Sets.Count > 1)
            {
                await _viewModel.SelectSetAsync(_viewModel.Sets[1]);
                await _viewModel.SelectSetAsync(_viewModel.Sets[0]);
                UpdateCanvasFromViewModel(resetView: true);
                SyncSelectionFromViewModel();
                SyncScopeSelection();
            }

            var refreshWatch = Stopwatch.StartNew();
            await _viewModel.RefreshAsync();
            refreshWatch.Stop();
            UpdateCanvasAfterRefresh();
            SyncSelectionFromViewModel();
            SyncScopeSelection();

            var editItem = _viewModel.Items.FirstOrDefault(item =>
                               string.Equals(item.Item.LayoutMode, "absolute", StringComparison.Ordinal))
                           ?? _viewModel.Items.FirstOrDefault();
            _viewModel.SelectItem(editItem);
            UpdateDraftOverlay();
            SyncSelectionFromViewModel();
            SyncScopeSelection();
            _viewModel.RefreshEditFields();

            var editScope = _viewModel.SelectedScope?.Display;
            var editBeforeRect = _viewModel.GetScopeEditableRect();
            var editBefore = editBeforeRect?.Display;
            var applyWatch = Stopwatch.StartNew();
            var applied = editBeforeRect is not null &&
                await _viewModel.ApplyGeometryAsync(
                    (editBeforeRect.X + 40).ToString(CultureInfo.InvariantCulture),
                    (editBeforeRect.Y + 20).ToString(CultureInfo.InvariantCulture),
                    editBeforeRect.W.ToString(CultureInfo.InvariantCulture),
                    editBeforeRect.H.ToString(CultureInfo.InvariantCulture));
            applyWatch.Stop();
            var editAfter = _viewModel.GetScopeEditableRect()?.Display;
            var draftDirtyAfterApply = _viewModel.IsDraftDirty;
            var draftValidation = _viewModel.DraftValidationText;
            var draftErrorCount = _viewModel.DraftErrors.Count;
            UpdateDraftOverlay();
            SyncScopeSelection();
            _viewModel.RefreshEditFields();

            var canvasCommit = false;
            string? canvasBefore = null;
            string? canvasAfter = null;

            if (applied && _viewModel.GetScopeEditableRect() is { } current)
            {
                canvasBefore = current.Display;
                var canvasTarget = new RectInfo(current.X + 10, current.Y + 5, current.W, current.H);
                canvasCommit = await _viewModel.CommitCanvasRectAsync(canvasTarget);
                canvasAfter = _viewModel.GetScopeEditableRect()?.Display;
                UpdateDraftOverlay();
                SyncScopeSelection();
                _viewModel.RefreshEditFields();
            }

            await _viewModel.RevertSelectedAsync();
            var revertedDirty = _viewModel.IsDraftDirty;
            UpdateDraftOverlay();
            SyncScopeSelection();
            _viewModel.RefreshEditFields();

            var relativeEditOk = false;
            string? relativeBefore = null;
            string? relativeAfter = null;
            string? relativeNormalized = null;
            var relativeError = "";

            var relativeItem = _viewModel.Items.FirstOrDefault(item =>
                string.Equals(item.Item.LayoutMode, "relative", StringComparison.Ordinal));
            GeometryScopeOption? relativeOption = null;

            if (relativeItem is not null)
            {
                _viewModel.SelectItem(relativeItem);
                UpdateDraftOverlay();
                SyncSelectionFromViewModel();
                SyncScopeSelection();
                relativeOption = _viewModel.GeometryScopes.FirstOrDefault(scope => scope.Kind == GeometryScopeKind.Relative);
            }

            if (relativeOption is not null)
            {
                _viewModel.SelectScope(relativeOption);
                SyncScopeSelection();
                _viewModel.RefreshEditFields();
                var relativeRect = _viewModel.GetScopeEditableRect();
                relativeBefore = relativeRect?.Display;

                if (relativeRect is not null)
                {
                    relativeEditOk = await _viewModel.ApplyGeometryAsync(
                        (relativeRect.X + 25).ToString(CultureInfo.InvariantCulture),
                        relativeRect.Y.ToString(CultureInfo.InvariantCulture),
                        relativeRect.W.ToString(CultureInfo.InvariantCulture),
                        relativeRect.H.ToString(CultureInfo.InvariantCulture));
                    relativeAfter = _viewModel.GetScopeEditableRect()?.Display;
                    relativeNormalized = System.Text.Json.JsonSerializer.Serialize(
                        relativeItem is null ? null : _viewModel.Draft?.GetRelativeRect(relativeItem.Item.ItemId));
                    relativeError = _viewModel.EditErrorText;
                    UpdateDraftOverlay();
                    SyncScopeSelection();
                    _viewModel.RefreshEditFields();
                }
            }

            // Keep a visible draft edit for the screenshot and dirty-close test.
            _viewModel.SelectItem(editItem ?? _viewModel.Items.FirstOrDefault());
            UpdateDraftOverlay();
            SyncSelectionFromViewModel();
            SyncScopeSelection();
            _viewModel.RefreshEditFields();
            var finalRect = _viewModel.GetScopeEditableRect();

            if (finalRect is not null)
            {
                await _viewModel.ApplyGeometryAsync(
                    (finalRect.X + 15).ToString(CultureInfo.InvariantCulture),
                    (finalRect.Y + 10).ToString(CultureInfo.InvariantCulture),
                    finalRect.W.ToString(CultureInfo.InvariantCulture),
                    finalRect.H.ToString(CultureInfo.InvariantCulture));
            }

            UpdateDraftOverlay();
            SyncSelectionFromViewModel();
            SyncScopeSelection();
            _viewModel.RefreshEditFields();

            var previewOk = await _viewModel.PreviewAsync();
            var previewReviewRequired = _viewModel.Preview?.Review.RequiresAcknowledgement == true;
            var previewAcknowledged = previewReviewRequired && _viewModel.AcknowledgePreviewWarnings();
            var previewAckOk = !previewReviewRequired || previewAcknowledged;
            var previewDiffCount = _viewModel.PreviewDiffCount;
            var previewNoChanges = _viewModel.PreviewNoChanges;
            var previewWarningCount = _viewModel.PreviewWarningCount;
            var previewWarningDigest = _viewModel.PreviewWarningDigest;
            var previewReviewToken = _viewModel.PreviewReviewToken;
            var previewSavedRect = _viewModel.GetPreviewSavedItem()?.Rect?.Display;
            var previewProposedRect = _viewModel.GetPreviewDraftItem()?.Rect?.Display;
            var previewEffectiveChanged = previewSavedRect is null || previewProposedRect is null
                ? (bool?)null
                : !string.Equals(previewSavedRect, previewProposedRect, StringComparison.Ordinal);
            PreviewTabControl.SelectedIndex = previewReviewRequired ? 2 : 1;

            var saveOk = true;
            var saveDraftClean = true;
            var saveChanged = false;
            string? saveError = null;
            string? saveNewSha256 = null;
            string? savePersistedSelectedRect = null;

            if (saveSmoke)
            {
                saveOk = await _viewModel.SaveAsync();
                saveDraftClean = !_viewModel.IsDraftDirty;
                saveChanged = _viewModel.SaveResult?.Changed == true;
                saveError = _viewModel.SaveErrorText;
                saveNewSha256 = _viewModel.SaveResult?.NewSha256;
                savePersistedSelectedRect = _viewModel.SelectedItem?.Item.Rect?.Display;
            }

            UpdateDraftOverlay();
            SyncSelectionFromViewModel();
            SyncScopeSelection();
            _viewModel.RefreshEditFields();
            Canvas.Fit();
            UpdateLayout();

            var finalDraftDirty = _viewModel.IsDraftDirty;
            var finalDraftItemCount = _viewModel.Draft?.DirtyItemIds().Count ?? 0;
            var finalProposed = _viewModel.SelectedItem is null
                ? null
                : _viewModel.DraftPreviewRects.TryGetValue(_viewModel.SelectedItem.Item.ItemId, out var proposed)
                    ? proposed.Display
                    : null;
            if (!string.IsNullOrWhiteSpace(snapshotPath))
            {
                SaveWindowSnapshot(snapshotPath);
            }

            string? previewDiffSnapshotPath = null;

            if (!string.IsNullOrWhiteSpace(snapshotPath))
            {
                var snapshotDirectory = Path.GetDirectoryName(Path.GetFullPath(snapshotPath));
                previewDiffSnapshotPath = Path.Combine(
                    snapshotDirectory ?? ".",
                    Path.GetFileNameWithoutExtension(snapshotPath) + "-diff" + Path.GetExtension(snapshotPath));
                PreviewTabControl.SelectedIndex = 1;
                UpdateLayout();
                SaveWindowSnapshot(previewDiffSnapshotPath);
                PreviewTabControl.SelectedIndex = previewReviewRequired ? 2 : 1;
                UpdateLayout();
            }

            var selected = _viewModel.SelectedItem?.Item;
            var evidence = new
            {
                success = applied && canvasCommit &&
                    (saveSmoke ? (saveOk && saveDraftClean) : finalDraftDirty) &&
                    previewOk && previewAckOk,
                integrity = _viewModel.IntegrityText,
                processId = Environment.ProcessId,
                backendPid = _viewModel.BackendPid,
                backendVersion = _viewModel.BackendText,
                protocol = "devws-editor/1",
                isDevelopmentConfig = _viewModel.IsDevelopmentConfig,
                configSource = _viewModel.ConfigSource,
                configRevision = _viewModel.ConfigRevision,
                configEffectivePath = _viewModel.ConfigEffectivePath,
                canonicalPath = _viewModel.CanonicalPath,
                canonicalExists = _viewModel.CanonicalExists,
                configWritable = _viewModel.Writable,
                setCount = _viewModel.Sets.Count,
                selectedSetId = _viewModel.SelectedSet?.Info.Id,
                monitorCount = _viewModel.Monitors.Count,
                itemCount = _viewModel.Items.Count,
                warningCount = _viewModel.Warnings.Count,
                selectedItemId = selected?.ItemId,
                selectedItemSource = selected?.Source,
                selectedItemPlacement = selected?.PlacementStatus,
                selectedItemRect = selected?.Rect?.Display ?? (selected?.GeometryControlledByApp == true ? "application-controlled" : null),
                editScope,
                editBefore,
                editAfter,
                applied,
                draftDirtyAfterApply,
                draftValidation,
                draftErrorCount,
                canvasCommit,
                canvasBefore,
                canvasAfter,
                revertedDirty,
                relativeEditOk,
                relativeBefore,
                relativeAfter,
                relativeNormalized,
                relativeError,
                finalDraftDirty,
                finalDraftItemCount,
                finalProposed,
                previewOk,
                previewReviewRequired,
                previewAcknowledged,
                previewAckOk,
                previewDiffCount,
                previewNoChanges,
                previewSavedRect,
                previewProposedRect,
                previewEffectiveChanged,
                previewWarningCount,
                previewWarningDigest,
                previewReviewToken,
                previewMs = Math.Round(_viewModel.LastPreviewMs, 1),
                saveSmoke,
                saveOk,
                saveDraftClean,
                saveChanged,
                saveError,
                saveNewSha256,
                savePersistedSelectedRect,
                saveMs = Math.Round(_viewModel.LastSaveMs, 1),
                saveTransportMs = Math.Round(_viewModel.LastSaveTransportMs, 1),
                saveParseMs = Math.Round(_viewModel.LastSaveParseMs, 1),
                saveModelMs = Math.Round(_viewModel.LastSaveModelMs, 1),
                previewTransportMs = Math.Round(_viewModel.LastPreviewTransportMs, 1),
                previewParseMs = Math.Round(_viewModel.LastPreviewParseMs, 1),
                previewModelMs = Math.Round(_viewModel.LastPreviewModelMs, 1),
                previewDiffSnapshotPath,
                editApplyMs = Math.Round(applyWatch.Elapsed.TotalMilliseconds, 1),
                editCommitMs = Math.Round(_viewModel.LastEditCommitMs, 1),
                validateMs = Math.Round(_viewModel.LastValidateMs, 1),
                convertMs = Math.Round(_viewModel.LastConvertMs, 1),
                draftCreateMs = Math.Round(_viewModel.LastDraftCreateMs, 1),
                projectionApplyMs = Math.Round(_viewModel.LastProjectionApplyMs, 1),
                itemsUpdateMs = Math.Round(_viewModel.LastItemsUpdateMs, 1),
                handshakeMs = Math.Round(initialHandshakeMs, 1),
                loadMs = Math.Round(initialLoadMs, 1),
                refreshMs = Math.Round(refreshWatch.Elapsed.TotalMilliseconds, 1),
                smokeElapsedMs = Math.Round(_appStopwatch.Elapsed.TotalMilliseconds, 1),
                workingSetMB = _viewModel.WorkingSetMb,
                cpuTotalMs = _viewModel.CpuTotalMs,
                projectResponseBytes = initialMetrics?.ProjectResponseBytes,
                projectParseMs = initialMetrics is null ? (double?)null : Math.Round(initialMetrics.ProjectParseMs, 1),
                projectModelMs = initialMetrics is null ? (double?)null : Math.Round(initialMetrics.ProjectModelMs, 1),
                projectRequestMs = initialMetrics is null ? (double?)null : Math.Round(initialMetrics.ProjectMs, 1),
                canvasRenderMs = Math.Round(Canvas.LastRenderMs, 2),
                canvasRenderCount = Canvas.RenderCount,
                cachedTextCount = Canvas.CachedTextCount,
                zoom = Canvas.Transform.Zoom,
                virtualScreen = _viewModel.VirtualScreenRect,
                monitors = _viewModel.Monitors.Select(monitor => new
                {
                    identity = monitor.Info.Identity,
                    friendlyName = monitor.Info.FriendlyName,
                    primary = monitor.Info.Primary,
                    monitorRect = monitor.Info.MonitorRect,
                    workRect = monitor.Info.WorkRect,
                    scalePercent = monitor.Info.ScalePercent
                }).ToArray(),
                warnings = _viewModel.Warnings.Select(warning => new
                {
                    code = warning.Info.Code,
                    message = warning.Info.Message,
                    itemId = warning.Info.Details.ItemId
                }).ToArray(),
                snapshotPath = snapshotPath,
                timestampUtc = DateTime.UtcNow
            };

            var backendPid = _viewModel.BackendPid;
            _allowClose = true;
            _viewModel.Dispose();
            var exitCode = _viewModel.BackendExitCode;
            var backendExited = _viewModel.BackendExited;

            WriteSmokeLog(logPath, new
            {
                evidence.success,
                evidence.integrity,
                evidence.processId,
                backendPid,
                backendExited,
                backendExitCode = exitCode,
                backendStderr = _viewModel.BackendStderr,
                evidence.backendVersion,
                evidence.protocol,
                evidence.isDevelopmentConfig,
                evidence.configSource,
                evidence.configRevision,
                evidence.configEffectivePath,
                evidence.canonicalPath,
                evidence.canonicalExists,
                evidence.configWritable,
                evidence.setCount,
                evidence.selectedSetId,
                evidence.monitorCount,
                evidence.itemCount,
                evidence.warningCount,
                evidence.selectedItemId,
                evidence.selectedItemSource,
                evidence.selectedItemPlacement,
                evidence.selectedItemRect,
                evidence.editScope,
                evidence.editBefore,
                evidence.editAfter,
                evidence.applied,
                evidence.draftDirtyAfterApply,
                evidence.draftValidation,
                evidence.draftErrorCount,
                evidence.canvasCommit,
                evidence.canvasBefore,
                evidence.canvasAfter,
                evidence.revertedDirty,
                evidence.relativeEditOk,
                evidence.relativeBefore,
                evidence.relativeAfter,
                evidence.relativeNormalized,
                evidence.relativeError,
                evidence.finalDraftDirty,
                evidence.finalDraftItemCount,
                evidence.finalProposed,
                evidence.previewOk,
                evidence.previewReviewRequired,
                evidence.previewAcknowledged,
                evidence.previewAckOk,
                evidence.previewDiffCount,
                evidence.previewNoChanges,
                evidence.previewSavedRect,
                evidence.previewProposedRect,
                evidence.previewEffectiveChanged,
                evidence.previewWarningCount,
                evidence.previewWarningDigest,
                evidence.previewReviewToken,
                evidence.previewMs,
                evidence.saveSmoke,
                evidence.saveOk,
                evidence.saveDraftClean,
                evidence.saveChanged,
                evidence.saveError,
                evidence.saveNewSha256,
                evidence.savePersistedSelectedRect,
                evidence.saveMs,
                evidence.saveTransportMs,
                evidence.saveParseMs,
                evidence.saveModelMs,
                evidence.previewTransportMs,
                evidence.previewParseMs,
                evidence.previewModelMs,
                evidence.previewDiffSnapshotPath,
                evidence.editApplyMs,
                evidence.editCommitMs,
                evidence.validateMs,
                evidence.convertMs,
                evidence.draftCreateMs,
                evidence.projectionApplyMs,
                evidence.itemsUpdateMs,
                evidence.handshakeMs,
                evidence.loadMs,
                evidence.refreshMs,
                evidence.smokeElapsedMs,
                evidence.workingSetMB,
                evidence.cpuTotalMs,
                evidence.projectResponseBytes,
                evidence.projectParseMs,
                evidence.projectModelMs,
                evidence.projectRequestMs,
                evidence.canvasRenderMs,
                evidence.canvasRenderCount,
                evidence.cachedTextCount,
                evidence.zoom,
                evidence.virtualScreen,
                evidence.monitors,
                evidence.warnings,
                evidence.snapshotPath,
                evidence.timestampUtc
            });

            Close();
            return true;
        }
        catch (Exception ex)
        {
            WriteSmokeLog(logPath, new
            {
                success = false,
                error = ex.Message,
                errorType = ex.GetType().Name,
                integrity = _viewModel.IntegrityText,
                timestampUtc = DateTime.UtcNow
            });
            _allowClose = true;
            _viewModel.Dispose();
            Close();
            return false;
        }
    }

    public void SaveWindowSnapshot(string path)
    {
        if (Content is not FrameworkElement root)
        {
            return;
        }

        var width = Math.Max(1, (int)Math.Ceiling(root.ActualWidth));
        var height = Math.Max(1, (int)Math.Ceiling(root.ActualHeight));
        root.Measure(new Size(width, height));
        root.Arrange(new Rect(0, 0, width, height));
        root.UpdateLayout();

        var bitmap = new RenderTargetBitmap(width, height, 96, 96, PixelFormats.Pbgra32);
        bitmap.Render(root);

        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(bitmap));

        var directory = Path.GetDirectoryName(Path.GetFullPath(path));
        if (!string.IsNullOrWhiteSpace(directory))
        {
            Directory.CreateDirectory(directory);
        }

        using var stream = File.Create(path);
        encoder.Save(stream);
    }

    private static void WriteSmokeLog(string? path, object value)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            return;
        }

        var directory = Path.GetDirectoryName(Path.GetFullPath(path));
        if (!string.IsNullOrWhiteSpace(directory))
        {
            Directory.CreateDirectory(directory);
        }

        var json = JsonSerializer.Serialize(value, new JsonSerializerOptions { WriteIndented = true });
        File.WriteAllText(path, json);
    }
}


