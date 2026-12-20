using System.Diagnostics;
using System.IO;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Windows;
using DevWS.Editor;

namespace DevWS.Editor.Tests;

internal static class Program
{
    private static int _passed;
    private static int _failed;
    private static string _fakeBackend = "";
    private static string _pwsh = "";
    private static string _realBackend = "";
    private static string _tempRoot = "";

    [STAThread]
    public static int Main()
    {
        try
        {
            var repoRoot = FindRepoRoot();
            _pwsh = PwshLocator.Resolve();
            _realBackend = Path.Combine(repoRoot, "src", "editor", "ws-editor-backend.ps1");
            _fakeBackend = ResolveFakeBackend(repoRoot);
            _tempRoot = Path.Combine(Path.GetTempPath(), "devws-editor-tests-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(_tempRoot);

            var tests = new (string Name, Func<Task> Body)[]
            {
                ("fake handshake succeeds", FakeHandshake),
                ("fake unsupported protocol is refused", FakeUnsupportedProtocol),
                ("fake missing validate/convert is refused", FakeMissingDraftOps),
                ("fake sequential requests correlate", FakeSequentialRequests),
                ("fake timeout restarts once", FakeTimeoutRestart),
                ("fake backend exit restarts once", FakeExitRestart),
                ("fake malformed response is protocol-error and recovers", FakeMalformedResponse),
                ("fake save refusal is structured", FakeSaveRefusal),
                ("fake graceful shutdown exits child", FakeGracefulShutdown),
                ("real backend round trip and non-mutation", RealBackendRoundTrip),
                ("real backend deletes a default workspace with replacement and shortcuts", RealBackendDeleteWorkspace),
                ("real backend switches an app to managed windows", RealBackendManagedPolicySwitch),
                ("real backend projects managed window container and children", RealBackendManagedProjection),
                ("real backend validate and convert are read-only", RealBackendValidateConvert),
                ("view model loads sets, monitors, items, warnings", ViewModelLoadAndSelection),
                ("view model terminal inspector edits tabs in the draft", ViewModelTerminalTabs),
                ("view model projects external session without geometry control", ViewModelExternalSessionProjection),
                ("external session item disables all editor geometry paths", ExternalSessionGeometryPaths),
                ("canvas excludes external-session items from hit-testing", CanvasExternalSession),
                ("external session accessibility text is explicit", ExternalSessionAccessibility),
                ("capture preview parses applications, groups and terminals", CapturePreviewModel),
                ("capture terminals load configured tabs and directory suggestions", CaptureTerminalTabs),
                ("capture managed live directories replace saved fallbacks", CaptureManagedLiveDirectories),
                ("capture async discovery preserves manual path edits", CaptureAsyncManualEdits),
                ("terminal tabs editor models an editable tab list", TerminalTabsEditing),
                ("capture arguments preserve quoted values", CaptureArguments),
                ("capture preview excludes owner-conflicted applications by default", CaptureOwnerConflict),
                ("capture preserves compatible window-management policy", CaptureManagementPolicy),
                ("capture retains managed-window identity, names and markers", CaptureManagedWindowPolicy),
                ("draft edits managed child geometry and metadata independently", DraftManagedWindowEditing),
                ("managed window container and child items expose independent identity", ManagedWindowPresentation),
                ("editor item cards expose friendly names and terminal launch details", EditorItemPresentation),
                ("view model rejects revision mismatch", ViewModelRevisionMismatch),
                ("view model recovers from malformed config", ViewModelMalformedConfigRecovery),
                ("view model displays ambiguous and unreachable placement", ViewModelPlacementStates),
                ("draft creation binds revision, topology, and full document", DraftCreation),
                ("draft preserves unknown properties", DraftUnknownProperties),
                ("draft terminal tabs preserve order and unknown tab fields", DraftTerminalTabs),
                ("draft absolute and profile mutations stay scoped", DraftScopedMutations),
                ("draft mutation guard rejects structural changes", DraftRejectsUnsupported),
                ("draft negative coordinates and invalid dimensions", DraftGeometryValidation),
                ("draft revert and discard reset dirty state", DraftRevertDiscard),
                ("draft dirty state returns clean when values are restored", DraftDirtyRoundTrip),
                ("draft mode conversion is coherent", DraftModeConversion),
                ("view model converts absolute to relative and back", ViewModelModeConversion),
                ("rect edit math moves and resizes positively", RectEditMathTests),
                ("view model numeric edit updates draft and validates", ViewModelNumericEdit),
                ("view model relative edit uses backend convert", ViewModelRelativeEdit),
                ("view model convert refusal preserves draft", ViewModelConvertFailure),
                ("view model preview distinguishes saved and proposed", ViewModelPreviewSuccess),
                ("preview review requires explicit acknowledgement and edit invalidates it", ViewModelPreviewReview),
                ("preview refusal is surfaced without a current preview", ViewModelPreviewFailure),
                ("preview topology drift becomes a conflict", ViewModelPreviewTopologyFailure),
                ("preview no-op has no proposed changes", ViewModelPreviewNoOp),
                ("preview invalidates after external revision change", ViewModelPreviewExternalChange),
                ("preview invalidates after backend restart", ViewModelPreviewBackendRestart),
                ("save requires current preview and explicit review", SavePrerequisites),
                ("save success reloads and clears dirty state", ViewModelSaveSuccess),
                ("save refusal preserves the draft and shows the error", ViewModelSaveRefusal),
                ("uncertain save never retries and reports observed revision", ViewModelSaveUncertain),
                ("save after backend exit is uncertain and not replayed", ViewModelSaveBackendExit),
                ("save after malformed response is uncertain and not replayed", ViewModelSaveMalformed),
                ("no-op save reports unchanged without dirty state", ViewModelSaveNoOp),
                ("view model revision conflict preserves draft", ViewModelRevisionConflict),
                ("view model topology conflict blocks relative commit", ViewModelTopologyConflict),
                ("view model discard clears dirty state", ViewModelDiscard),
                ("view model handles 200 synthetic items", ViewModelLargeSet),
                ("canvas transform preserves negative origins", CanvasNegativeOrigin),
                ("canvas handles negative and empty draft data", CanvasDataHandling),
                ("production GUI source keeps draft-only boundaries", SourceBoundaries)
            };

            foreach (var test in tests)
            {
                try
                {
                    test.Body().GetAwaiter().GetResult();
                    _passed++;
                    Console.WriteLine($"PASS {test.Name}");
                }
                catch (Exception ex)
                {
                    _failed++;
                    Console.WriteLine($"FAIL {test.Name}: {ex}");
                }
            }
        }
        catch (Exception ex)
        {
            _failed++;
            Console.WriteLine($"FAIL harness setup: {ex}");
        }
        finally
        {
            try
            {
                if (Directory.Exists(_tempRoot))
                {
                    Directory.Delete(_tempRoot, recursive: true);
                }
            }
            catch
            {
            }
        }

        Console.WriteLine($"editor-gui tests: {_passed} passed, {_failed} failed");
        return _failed == 0 ? 0 : 1;
    }

    private static Task CapturePreviewModel()
    {
        const string json = """
        {
          "baseSha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "topologyFingerprint": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
          "topologyAvailable": true,
          "defaultSet": "main",
          "suggestedSetId": "captured-desktop",
          "sets": [{ "id": "main", "isDefault": true, "itemCount": 4 }, { "id": "secondary", "isDefault": false, "itemCount": 5 }],
          "monitors": [{
            "identity": "edid:left", "instance": "path:left", "friendlyName": "Left", "primary": true,
            "monitorRect": { "x": 0, "y": 0, "w": 1920, "h": 1080 },
            "workRect": { "x": 0, "y": 0, "w": 1920, "h": 1040 },
            "scalePercent": 100, "outputTechnology": "Internal"
          }],
          "virtualScreenRect": { "x": 0, "y": 0, "w": 1920, "h": 1080 },
          "applications": [{
            "candidateId": "app:firefox",
            "processName": "firefox.exe",
            "processPath": "C:\\Program Files\\Mozilla Firefox\\firefox.exe",
            "displayName": "firefox",
            "windows": [
              { "hwnd": "hwnd:1", "pid": 10, "title": "One", "className": "MozillaWindowClass",
                "rect": { "x": 10, "y": 20, "w": 800, "h": 600 },
                "monitorIndex": 0, "monitorLabel": "Left", "placement": "contained", "ownerKey": "", "ownerError": "" },
              { "hwnd": "hwnd:2", "pid": 10, "title": "Two", "className": "MozillaWindowClass",
                "rect": { "x": 820, "y": 20, "w": 800, "h": 600 },
                "monitorIndex": 0, "monitorLabel": "Left", "placement": "contained", "ownerKey": "", "ownerError": "" }
            ],
            "existing": [{ "setId": "main", "itemId": "firefox", "windowHandling": "single", "instanceMode": "shared" }]
          }],
          "terminals": [{
            "hwnd": "hwnd:3", "title": "Admin", "pid": 11, "managed": false,
            "processName": "WindowsTerminal.exe", "processPath": "C:\\Windows\\System32\\WindowsTerminal.exe",
            "rect": { "x": 0, "y": 0, "w": 500, "h": 400 },
            "monitorLabel": "Left", "placement": "contained", "tabCount": 1,
            "tabNames": ["Admin"], "readOk": true, "managedSetId": null, "managedTerminalId": null,
            "managedWindowId": null, "cwdStatus": "unavailable", "cwdReason": "unmanaged",
            "defaultPath": "", "command": "", "args": null
          }]
        }
        """;

        using var document = JsonDocument.Parse(json);
        var preview = CapturePreviewData.Parse(document.RootElement);
        Equal("main", preview.DefaultSet, "default set");
        Equal(2, preview.Sets.Count, "set count");
        Equal(4, preview.Sets[0].ItemCount, "set item count");
        Equal(1, preview.Monitors.Count, "monitor count");
        Equal("edid:left", preview.Monitors[0].Identity, "monitor identity");
        Equal(1920, preview.VirtualScreenRect?.W, "virtual screen width");
        Equal(1, preview.Applications.Count, "application count");
        var application = preview.Applications[0];
        Equal("firefox.exe", application.ProcessName, "process name");
        Equal("app:firefox", application.CandidateId, "application identity");
        Equal(2, application.Windows.Count, "window count");
        Equal(10, application.Windows[0].Pid, "window pid");
        True(application.Include, "unowned app included by default");
        Equal(2, application.ManagedWindows.Count, "managed window rows initialized");
        Equal("Window 1", application.ManagedWindows[0].Name, "first managed window name");
        application.ApplyCaptureMode(null, false);
        True(application.ManageWindows, "new workspace defaults to managed windows");
        Equal("managedWindows", application.WindowHandling, "multi-window payload handling");
        Equal("flexible", application.ManagedWindowAssignment, "new captured managed windows default to flexible assignment");
        True(!application.RestorePositionAvailable, "multi-window restore position is not offered");
        True(application.ManageWindowsAvailable, "managed-window option remains available");
        True(application.AppManagedAvailable, "application-managed option remains available");
        Equal("Existing in main", application.ExistingText, "existing app display");
        True(application.PlacementText.Contains("Left", StringComparison.Ordinal), "monitor display");
        Equal(1, preview.Terminals.Count, "terminal count");
        var terminal = preview.Terminals[0];
        Equal(11, terminal.Pid, "terminal pid");
        Equal(500, terminal.Rect?.W, "terminal rect");
        True(!terminal.Managed, "terminal marked unmanaged");
        True(!terminal.Include, "unmanaged terminal excluded by default");
        Equal("New terminal", terminal.StateText, "unmanaged state text");
        True(terminal.CreationHint.Contains("A new terminal will be created", StringComparison.Ordinal), "creation hint");
        return Task.CompletedTask;
    }

    private static Task CaptureTerminalTabs()
    {
        const string json = """
        {
          "baseSha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "topologyFingerprint": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
          "topologyAvailable": true,
          "defaultSet": "main",
          "sets": [{ "id": "main", "isDefault": true }],
          "terminals": [
            {
              "hwnd": "hwnd:10", "title": "Managed workspace", "pid": 20, "managed": true,
              "managedSetId": "main", "managedTerminalId": "shell",
              "defaultPath": "C:\\Windows", "cwdStatus": "available", "cwdReason": "tracked",
              "tabCount": 2, "tabs": [
                { "command": "pwsh", "args": ["-NoLogo"], "path": "C:\\Windows\\System32" },
                { "command": "", "args": [] }
              ],
              "activeTab": 1,
              "rect": { "x": 0, "y": 0, "w": 500, "h": 400 },
              "monitorLabel": "Left", "placement": "contained"
            },
            {
              "hwnd": "hwnd:11", "title": "OC | Sample project", "pid": 21, "managed": false,
              "isOpenCode": true, "suggestedPath": "C:\\Work\\Sample", "cwdStatus": "detected",
              "cwdCandidates": [
                { "path": "C:\\Work\\Sample", "source": "OpenCode", "processId": 30 },
                { "path": "C:\\Other", "source": "OpenCode", "processId": 31 }
              ],
              "rect": { "x": 0, "y": 0, "w": 500, "h": 400 },
              "monitorLabel": "Left", "placement": "contained"
            },
            {
              "hwnd": "hwnd:12", "title": "Administrator: PowerShell", "pid": 22, "managed": false,
              "isOpenCode": false, "suggestedPath": "", "cwdStatus": "unavailable",
              "cwdCandidates": [],
              "rect": { "x": 0, "y": 0, "w": 500, "h": 400 },
              "monitorLabel": "Left", "placement": "contained"
            },
            {
              "hwnd": "hwnd:13", "title": "OC | Ambiguous", "pid": 23, "managed": false,
              "isOpenCode": true, "suggestedPath": "", "cwdStatus": "multiple",
              "cwdCandidates": [
                { "path": "C:\\One", "source": "Folder", "processId": 0 },
                { "path": "C:\\Two", "source": "Folder", "processId": 0 }
              ],
              "rect": { "x": 0, "y": 0, "w": 500, "h": 400 },
              "monitorLabel": "Left", "placement": "contained"
            }
          ]
        }
        """;

        using var document = JsonDocument.Parse(json);
        var preview = CapturePreviewData.Parse(document.RootElement);
        Equal(4, preview.Terminals.Count, "terminal count");

        var managed = preview.Terminals[0];
        True(managed.Include, "managed terminal included");
        Equal(2, managed.TabsEditor.Tabs.Count, "managed tab count");
        Equal(@"C:\Windows", managed.TabsEditor.WorkingDirectory, "managed working directory");
        Equal(1, managed.TabsEditor.ActiveTabIndex, "managed active tab");
        Equal("pwsh", managed.TabsEditor.Tabs[0].Command, "managed first command");
        Equal(1, managed.TabsEditor.Tabs[0].Arguments.Count, "managed first args");
        Equal("-NoLogo", managed.TabsEditor.Tabs[0].Arguments[0], "managed first arg value");
        Equal(@"C:\Windows\System32", managed.TabsEditor.Tabs[0].PathOverride, "managed first tab path");
        Equal("", managed.TabsEditor.Tabs[1].Command, "managed second command empty");

        var openCode = preview.Terminals[1];
        True(!openCode.Include, "unmanaged terminal excluded by default");
        Equal(2, openCode.TabsEditor.Tabs.Count, "opencode suggestion tab count");
        Equal("opencode", openCode.TabsEditor.Tabs[0].Command, "opencode command suggestion");
        Equal("", openCode.TabsEditor.Tabs[1].Command, "opencode shell suggestion");
        Equal(@"C:\Work\Sample", openCode.TabsEditor.WorkingDirectory, "opencode detected directory");
        Equal(2, openCode.TabsEditor.SuggestedDirectories.Count, "opencode candidate count");
        Equal(@"C:\Work\Sample", openCode.TabsEditor.SelectedSuggestion?.Path ?? "", "suggested candidate preselected");
        True(openCode.TabsEditor.DetectionText.Contains("Detected", StringComparison.Ordinal), "opencode detection text");

        var plain = preview.Terminals[2];
        Equal(1, plain.TabsEditor.Tabs.Count, "plain shell tab");
        Equal("", plain.TabsEditor.Tabs[0].Command, "plain shell command empty");
        Equal(0, plain.TabsEditor.SuggestedDirectories.Count, "plain candidate count");
        Equal("", plain.TabsEditor.WorkingDirectory, "plain working directory empty");
        plain.Include = true;
        True(plain.NeedsPath, "plain row needs a directory");
        True(!plain.CanSaveRow, "plain row cannot save without a directory");
        plain.TabsEditor.WorkingDirectory = @"C:\Windows";
        True(!plain.NeedsPath, "plain row accepts a manual directory");
        True(plain.CanSaveRow, "plain row can save after directory entry");

        var ambiguous = preview.Terminals[3];
        Equal(2, ambiguous.TabsEditor.SuggestedDirectories.Count, "ambiguous candidate count");
        True(ambiguous.TabsEditor.SelectedSuggestion is null, "ambiguous candidates require a selection");
        Equal("", ambiguous.TabsEditor.WorkingDirectory, "ambiguous working directory empty");
        True(ambiguous.TabsEditor.DetectionText.Contains("Multiple", StringComparison.Ordinal), "ambiguous detection text");
        return Task.CompletedTask;
    }

    private static Task CaptureManagedLiveDirectories()
    {
        const string json = """
        {
          "baseSha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "topologyFingerprint": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
          "topologyAvailable": true,
          "defaultSet": "main",
          "sets": [{ "id": "main", "isDefault": true }],
          "terminals": [
            {
              "hwnd": "hwnd:20", "title": "OC | Live project", "pid": 40, "managed": true,
              "managedSetId": "main", "managedTerminalId": "live",
              "defaultPath": "C:\\Live\\Project", "savedDefaultPath": "C:\\Saved\\Project",
              "cwdStatus": "verified-live", "cwdReason": "tracked",
              "defaultPathStatus": "verified-live", "defaultPathReason": "tracked",
              "tabCount": 2, "tabs": [
                { "command": "opencode", "args": [], "savedPath": "C:\\Saved\\Project",
                  "livePath": "C:\\Live\\Project", "liveStatus": "verified-live", "liveSource": "Tracked" },
                { "command": "", "args": [], "savedPath": "C:\\Saved\\Project",
                  "livePath": "", "liveStatus": "saved-fallback", "liveSource": "Saved" }
              ],
              "activeTab": 0,
              "rect": { "x": 0, "y": 0, "w": 500, "h": 400 },
              "monitorLabel": "Left", "placement": "contained"
            }
          ]
        }
        """;

        using var document = JsonDocument.Parse(json);
        var preview = CapturePreviewData.Parse(document.RootElement);
        var terminal = preview.Terminals[0];

        Equal(@"C:\Live\Project", terminal.TabsEditor.WorkingDirectory, "live default path loaded");
        Equal("verified-live", terminal.TabsEditor.WorkingDirectoryStatus, "live default status");
        True(terminal.TabsEditor.IsWorkingDirectoryLiveDifferent, "live default differs from saved");
        Equal("", terminal.TabsEditor.Tabs[0].PathOverride, "tab inheriting live default has no override");
        Equal("verified-live", terminal.TabsEditor.Tabs[0].LiveStatus, "first tab live status");
        True(terminal.TabsEditor.Tabs[0].PathStatusText.Contains("Verified live", StringComparison.Ordinal), "first tab labels verified live");
        Equal(@"C:\Saved\Project", terminal.TabsEditor.Tabs[1].PathOverride, "saved fallback remains a tab override");
        Equal("saved-fallback", terminal.TabsEditor.Tabs[1].LiveStatus, "second tab saved fallback status");
        True(terminal.TabsEditor.Tabs[1].PathStatusText.Contains("Saved fallback", StringComparison.Ordinal), "second tab labels saved fallback");
        Equal(@"C:\Saved\Project", terminal.TabsEditor.Snapshot()[1].PathOverride, "saved fallback survives snapshot");
        return Task.CompletedTask;
    }

    private static Task CaptureAsyncManualEdits()
    {
        var editor = new TerminalTabsEditor(true, true, "Saved fallback.");
        editor.Load(
            new[]
            {
                new TerminalTabValue { SourceIndex = 0, Command = "opencode", SavedPath = @"C:\SavedA" },
                new TerminalTabValue { SourceIndex = 1, Command = "", SavedPath = @"C:\SavedB" }
            },
            @"C:\SavedA",
            0,
            @"C:\SavedA",
            "saved-fallback",
            "live-unavailable");

        editor.WorkingDirectory = @"C:\ManualCommon";
        editor.Tabs[0].PathOverride = @"C:\ManualTab";

        editor.ApplyDirectoryInfo(
            "Verified live directory from the tracked terminal state.",
            @"C:\LiveCommon",
            Array.Empty<TerminalDirectorySuggestion>(),
            "verified-live",
            "tracked",
            new[]
            {
                new CaptureTabDirectory { Index = 0, Path = @"C:\LiveA", SavedPath = @"C:\SavedA", Status = "verified-live", Source = "Tracked" },
                new CaptureTabDirectory { Index = 1, Path = @"C:\LiveB", SavedPath = @"C:\SavedB", Status = "verified-live", Source = "Tracked" }
            });

        Equal(@"C:\ManualCommon", editor.WorkingDirectory, "manual working directory preserved");
        Equal("manual", editor.WorkingDirectoryStatus, "manual working directory status preserved");
        Equal(@"C:\ManualTab", editor.Tabs[0].PathOverride, "manual tab path preserved");
        True(editor.Tabs[0].PathManuallyEdited, "manual tab path is marked");
        Equal(@"C:\LiveB", editor.Tabs[1].PathOverride, "unmodified tab receives live path");
        Equal("verified-live", editor.Tabs[1].LiveStatus, "unmodified tab live status applied");
        True(editor.Tabs[1].PathStatusText.Contains("Verified live", StringComparison.Ordinal), "unmodified tab labels live path");
        return Task.CompletedTask;
    }

    private static Task TerminalTabsEditing()
    {
        var editor = new TerminalTabsEditor(false, false, "Manual entry.");
        editor.Load(
            new[]
            {
                new TerminalTabValue { SourceIndex = 0, Command = "pwsh", Args = new[] { "-NoLogo" }, PathOverride = @"C:\A" },
                new TerminalTabValue { SourceIndex = 1, Command = "", Args = Array.Empty<string>() },
                new TerminalTabValue { SourceIndex = 2, Command = "opencode", Args = new[] { "--path", @"C:\B C" } },
                new TerminalTabValue { SourceIndex = 3, Command = "cmd", Args = Array.Empty<string>(), PathOverride = @"C:\D" }
            },
            @"C:\Root",
            2);

        Equal(4, editor.Tabs.Count, "loaded tab count");
        Equal(2, editor.ActiveTabIndex, "loaded active tab");
        True(editor.Tabs[2].IsActive, "active flag set");
        Equal("opencode", editor.Tabs[2].Command, "loaded command");
        Equal(2, editor.Tabs[2].Arguments.Count, "loaded args");

        editor.MoveTab(editor.Tabs[0], 1);
        Equal("", editor.Snapshot()[0].Command, "move down reorders first");
        Equal("pwsh", editor.Snapshot()[1].Command, "move down reorders second");
        Equal(0, editor.Snapshot()[1].SourceIndex ?? -1, "moved tab keeps source index");

        editor.MoveTab(editor.Tabs[3], -1);
        Equal("cmd", editor.Snapshot()[2].Command, "move up reorders");

        editor.RemoveTab(editor.Tabs[0]);
        Equal(3, editor.Tabs.Count, "remove drops a tab");
        Equal(0, editor.Snapshot()[0].SourceIndex ?? -1, "remove keeps remaining source indexes");
        Equal("cmd", editor.Snapshot()[1].Command, "remove keeps later tabs");

        var added = editor.AddShellTab();
        Equal(4, editor.Tabs.Count, "add shell tab");
        Equal("", added.Command, "added shell tab has no command");
        Equal("Tab 4: Shell", added.DisplayTitle, "added tab display title");

        editor.AddTab("opencode", "--flag \"two words\"", @"C:\New");
        Equal(5, editor.Tabs.Count, "add command tab");
        var last = editor.Snapshot()[^1];
        Equal("opencode", last.Command, "snapshot command");
        Equal(2, last.Args.Count, "snapshot argument count");
        Equal("two words", last.Args[1], "snapshot argument quoting");
        Equal(@"C:\New", last.PathOverride, "snapshot tab path");

        editor.ActiveTab = editor.Tabs[4];
        Equal(4, editor.ActiveTabIndex, "active tab index after selection");

        while (editor.Tabs.Count > 1)
        {
            editor.RemoveTab(editor.Tabs[0]);
        }

        editor.RemoveTab(editor.Tabs[0]);
        Equal(1, editor.Tabs.Count, "last tab is protected");
        True(editor.HasAtLeastOneTab, "editor always keeps a tab");
        return Task.CompletedTask;
    }

    private static Task CaptureArguments()
    {
        var arguments = CapturePreviewData.SplitArguments("\"C:\\Program Files\\Tool\\tool.exe\" --flag value");
        Equal(3, arguments.Count, "argument count");
        Equal("C:\\Program Files\\Tool\\tool.exe", arguments[0], "quoted path");
        Equal("--flag", arguments[1], "flag");
        Equal("value", arguments[2], "value");
        Equal(0, CapturePreviewData.SplitArguments("").Count, "empty arguments");
        return Task.CompletedTask;
    }

    private static Task CaptureOwnerConflict()
    {
        const string json = """
        {
          "baseSha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "topologyFingerprint": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
          "topologyAvailable": true,
          "defaultSet": "main",
          "suggestedSetId": "captured-desktop",
          "sets": [{ "id": "main", "isDefault": true }],
          "applications": [{
            "candidateId": "app:test",
            "processName": "test.exe",
            "processPath": "C:\\test.exe",
            "displayName": "test",
            "windows": [{ "hwnd": "hwnd:1", "pid": 10, "title": "Test",
              "rect": { "x": 0, "y": 0, "w": 500, "h": 400 },
              "monitorLabel": "Left", "placement": "contained", "ownerKey": "main/other", "ownerError": "" }],
            "existing": []
          }],
          "terminals": []
        }
        """;

        using var document = JsonDocument.Parse(json);
        var preview = CapturePreviewData.Parse(document.RootElement);
        Equal(1, preview.Applications.Count, "application count");
        True(!preview.Applications[0].Include, "owner-conflicted app excluded by default");
        return Task.CompletedTask;
    }

    private static Task CaptureManagementPolicy()
    {
        const string json = """
        {
          "baseSha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "topologyFingerprint": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
          "topologyAvailable": true,
          "defaultSet": "main",
          "suggestedSetId": "captured-desktop",
          "sets": [{ "id": "main", "isDefault": true, "itemCount": 3 }],
          "applications": [
            {
              "candidateId": "app:external-single", "processName": "external-single.exe",
              "processPath": "C:\\external-single.exe", "displayName": "external-single",
              "windows": [{ "hwnd": "hwnd:11", "pid": 101, "title": "One",
                "rect": { "x": 0, "y": 0, "w": 500, "h": 400 },
                "monitorLabel": "Left", "placement": "contained", "ownerKey": "", "ownerError": "" }],
              "existing": [{ "setId": "main", "itemId": "external-single", "windowHandling": "externalSession", "instanceMode": "shared" }]
            },
            {
              "candidateId": "app:position-single", "processName": "position-single.exe",
              "processPath": "C:\\position-single.exe", "displayName": "position-single",
              "windows": [{ "hwnd": "hwnd:12", "pid": 102, "title": "Two",
                "rect": { "x": 10, "y": 0, "w": 500, "h": 400 },
                "monitorLabel": "Left", "placement": "contained", "ownerKey": "", "ownerError": "" }],
              "existing": [{ "setId": "main", "itemId": "position-single", "windowHandling": "single", "instanceMode": "shared" }]
            },
            {
              "candidateId": "app:position-multi", "processName": "position-multi.exe",
              "processPath": "C:\\position-multi.exe", "displayName": "position-multi",
              "windows": [
                { "hwnd": "hwnd:13", "pid": 103, "title": "Three",
                  "rect": { "x": 20, "y": 0, "w": 500, "h": 400 },
                  "monitorLabel": "Left", "placement": "contained", "ownerKey": "", "ownerError": "" },
                { "hwnd": "hwnd:14", "pid": 103, "title": "Four",
                  "rect": { "x": 540, "y": 0, "w": 500, "h": 400 },
                  "monitorLabel": "Left", "placement": "contained", "ownerKey": "", "ownerError": "" }
              ],
              "existing": [{ "setId": "main", "itemId": "position-multi", "windowHandling": "single", "instanceMode": "shared" }]
            }
          ],
          "terminals": []
        }
        """;

        using var document = JsonDocument.Parse(json);
        var preview = CapturePreviewData.Parse(document.RootElement);
        Equal(3, preview.Applications.Count, "application count");

        var externalSingle = preview.Applications[0];
        externalSingle.ApplyCaptureMode("main", false);
        True(externalSingle.AppManaged, "existing application-managed policy is retained");
        Equal("externalSession", externalSingle.WindowHandling, "application-managed payload handling");
        True(externalSingle.RestorePositionAvailable, "single window can switch back to position policy");
        True(externalSingle.AppManagedAvailable, "application-managed option remains available");
        True(externalSingle.Include, "compatible existing application stays included");

        var positionSingle = preview.Applications[1];
        positionSingle.ApplyCaptureMode("main", false);
        True(!positionSingle.AppManaged, "existing position policy is retained");
        Equal("single", positionSingle.WindowHandling, "position payload handling");
        True(positionSingle.RestorePositionAvailable, "position option remains available");
        True(positionSingle.AppManagedAvailable, "application-managed option is available for updates");

        var positionMulti = preview.Applications[2];
        positionMulti.ApplyCaptureMode("main", false);
        True(positionMulti.CanInclude, "existing single-window definition can be updated");
        True(positionMulti.Include, "compatible application stays included");
        True(positionMulti.ManageWindows, "multi-window update defaults to managed windows");
        Equal("flexible", positionMulti.ManagedWindowAssignment, "multi-window update defaults to flexible assignment");
        True(!string.IsNullOrWhiteSpace(positionMulti.TargetNote), "policy update is explained");
        return Task.CompletedTask;
    }

    private static Task CaptureManagedWindowPolicy()
    {
        const string json = """
        {
          "baseSha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "topologyFingerprint": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
          "topologyAvailable": true,
          "defaultSet": "main",
          "suggestedSetId": "captured-desktop",
          "sets": [{ "id": "main", "isDefault": true, "itemCount": 2 }],
          "applications": [{
            "candidateId": "app:firefox",
            "processName": "firefox.exe",
            "processPath": "C:\\Program Files\\Mozilla Firefox\\firefox.exe",
            "displayName": "firefox",
            "windows": [
              { "hwnd": "hwnd:31", "pid": 300, "title": "Mozilla Firefox [Work]",
                "rect": { "x": 0, "y": 0, "w": 800, "h": 600 },
                "monitorLabel": "Left", "placement": "contained", "ownerKey": "", "ownerError": "" },
              { "hwnd": "hwnd:32", "pid": 300, "title": "Mozilla Firefox [Docs]",
                "rect": { "x": 820, "y": 0, "w": 800, "h": 600 },
                "monitorLabel": "Left", "placement": "contained", "ownerKey": "", "ownerError": "" }
            ],
            "existing": [{
              "setId": "main", "itemId": "firefox", "windowHandling": "managedWindows", "instanceMode": "shared",
              "managedWindows": [
                { "id": "work", "name": "Work", "enabled": true, "titleMatch": { "kind": "contains", "value": "[Work]" } },
                { "id": "docs", "name": "Docs", "enabled": true, "titleMatch": { "kind": "contains", "value": "[Docs]" } }
              ]
            }]
          }],
          "terminals": []
        }
        """;

        using var document = JsonDocument.Parse(json);
        var preview = CapturePreviewData.Parse(document.RootElement);
        var application = preview.Applications[0];
        application.ApplyCaptureMode("main", false);

        True(application.ManageWindows, "existing managed-window policy is retained");
        Equal("managedWindows", application.WindowHandling, "managed payload handling");
        Equal("strict", application.ManagedWindowAssignment, "legacy managed group without policy keeps strict assignment");
        True(application.ManageWindowsAvailable, "managed windows remain selectable");
        True(!application.RestorePositionAvailable, "single-window policy is locked out");
        Equal(2, application.ManagedWindows.Count, "managed rows loaded");
        Equal("work", application.ManagedWindows[0].ExistingWindowId, "existing child identity retained");
        Equal("Work", application.ManagedWindows[0].Name, "existing child name retained");
        Equal("[Work]", application.ManagedWindows[0].TitleMatchValue, "title marker retained");
        Equal("Docs", application.ManagedWindows[1].Name, "second child name retained");

        foreach (var window in application.ManagedWindows)
        {
            window.Included = false;
        }

        True(!application.CanSaveRow, "at least one managed window is required");

        application.ManagedWindows[0].Included = true;
        True(application.CanSaveRow, "one included managed window is enough");

        application.ManagedWindows[0].Name = "";
        True(!application.CanSaveRow, "included managed windows require names");

        var flexibleJson = json.Replace(
            "\"instanceMode\": \"shared\",",
            "\"instanceMode\": \"shared\", \"managedWindowAssignment\": \"flexible\",");
        using var flexibleDocument = JsonDocument.Parse(flexibleJson);
        var flexiblePreview = CapturePreviewData.Parse(flexibleDocument.RootElement);
        var flexibleApplication = flexiblePreview.Applications[0];
        flexibleApplication.ApplyCaptureMode("main", false);
        Equal("flexible", flexibleApplication.ManagedWindowAssignment, "explicit flexible assignment survives capture target resolution");
        return Task.CompletedTask;
    }

    private static Task DraftManagedWindowEditing()
    {
        const string json = """
        {
          "version": 3,
          "defaultSet": "main",
          "bindings": [],
          "sets": [{
            "id": "main",
            "windows": [{
              "id": "firefox", "type": "app", "enabled": true,
              "instanceMode": "shared", "windowHandling": "managedWindows",
              "match": { "kind": "exe", "value": "firefox.exe" },
              "launch": { "kind": "exe", "value": "C:\\firefox.exe", "args": [] },
              "layout": { "x": 0, "y": 0, "w": 800, "h": 600 },
              "managedWindows": [
                { "id": "work", "name": "Work", "enabled": true,
                  "titleMatch": { "kind": "contains", "value": "[Work]" },
                  "layout": { "x": 0, "y": 0, "w": 800, "h": 600 } },
                { "id": "docs", "name": "Docs", "enabled": true,
                  "layout": { "x": 800, "y": 0, "w": 800, "h": 600 } }
              ]
            }]
          }]
        }
        """;

        using var document = JsonDocument.Parse(json);
        var draft = DraftDocument.Create(document.RootElement, new string('a', 64), null, "main");
        Equal(new RectInfo(0, 0, 800, 600), draft.GetAbsoluteLayout("firefox/work"), "child absolute layout");
        Equal(2, draft.GetManagedWindows("firefox").Count, "managed window list");

        draft.SetAbsoluteLayout("firefox/work", new RectInfo(10, 20, 900, 700));
        draft.SetManagedWindowMetadata("firefox", "docs", "Docs 2", false, "regex", "\\[Docs\\]");
        Equal(new RectInfo(10, 20, 900, 700), draft.GetAbsoluteLayout("firefox/work"), "child geometry edited");
        var docs = draft.GetManagedWindows("firefox").Single(window => window.WindowId == "docs");
        Equal("Docs 2", docs.Name, "child name edited");
        True(!docs.Enabled, "child inclusion edited");
        Equal("regex", docs.TitleMatchKind, "child marker kind edited");
        var violations = draft.ValidateMutationScope();
        Equal(0, violations.Count, "managed child edits stay scoped: " + string.Join(" | ", violations));
        True(draft.IsDirty, "managed child edits dirty the draft");

        draft.RevertItem("firefox");
        Equal(new RectInfo(0, 0, 800, 600), draft.GetAbsoluteLayout("firefox/work"), "revert restores child geometry");
        Equal("Docs", draft.GetManagedWindows("firefox").Single(window => window.WindowId == "docs").Name, "revert restores child metadata");
        True(!draft.IsDirty, "revert restores clean state");
        return Task.CompletedTask;
    }

    private static Task ManagedWindowPresentation()
    {
        const string containerJson = """
        {
          "itemId": "firefox", "type": "app", "enabled": true,
          "windowHandling": "managedWindows", "geometryControlledByApp": true,
          "editableGeometry": false, "source": "managed-windows", "layoutMode": "managed",
          "managedWindowAssignment": "flexible"
        }
        """;
        const string childJson = """
        {
          "itemId": "firefox/work", "type": "app-window", "enabled": true,
          "windowHandling": "managedWindow", "geometryControlledByApp": false,
          "editableGeometry": true, "source": "fallback", "layoutMode": "absolute",
          "rect": { "x": 0, "y": 0, "w": 800, "h": 600 },
          "managedParentId": "firefox", "managedWindowId": "work",
          "managedWindowName": "Work", "titleMatchKind": "contains", "titleMatchValue": "[Work]"
        }
        """;

        using var containerDocument = JsonDocument.Parse(containerJson);
        var container = new ItemOption(ProjectedItem.Parse(containerDocument.RootElement));
        True(container.IsManagedWindows, "managed-windows container classification");
        True(container.CanAdminister, "managed-windows container remains administrable");
        Equal("Managed windows", container.BehaviorText, "container behavior text");
        Equal("flexible", container.Item.ManagedWindowAssignment, "container assignment policy parsed");

        using var childDocument = JsonDocument.Parse(childJson);
        var child = new ItemOption(ProjectedItem.Parse(childDocument.RootElement));
        True(child.IsManagedWindow, "managed child classification");
        True(!child.CanAdminister, "managed child is not a top-level admin target");
        Equal("Work", child.FriendlyName, "managed child uses its user-facing name");
        Equal("Managed window", child.BehaviorText, "child behavior text");
        Equal("contains", child.Item.TitleMatchKind, "title marker kind parsed");
        Equal("[Work]", child.Item.TitleMatchValue, "title marker value parsed");
        Equal(new RectInfo(0, 0, 800, 600), child.Item.Rect, "child geometry parsed");
        return Task.CompletedTask;
    }

    private static Task EditorItemPresentation()
    {
        const string appJson = """
        {
          "itemId": "firefox",
          "type": "app",
          "enabled": true,
          "windowHandling": "single",
          "launchKind": "exe",
          "launchValue": "C:\\Windows\\System32\\notepad.exe",
          "matchKind": "exe",
          "matchValue": "notepad.exe"
        }
        """;
        const string terminalJson = """
        {
          "itemId": "slot",
          "type": "terminal",
          "enabled": true,
          "windowHandling": "single",
          "path": "C:\\Work\\slot",
          "command": "opencode",
          "args": ["--flag", "value"],
          "tabCount": 2
        }
        """;
        const string externalJson = """
        {
          "itemId": "browser",
          "type": "app",
          "enabled": true,
          "windowHandling": "externalSession",
          "launchKind": "exe",
          "launchValue": "C:\\Windows\\System32\\notepad.exe"
        }
        """;

        using var appDocument = JsonDocument.Parse(appJson);
        var app = new ItemOption(ProjectedItem.Parse(appDocument.RootElement));
        Equal("Firefox", app.FriendlyName, "application friendly name");
        Equal("Application", app.TypeLabel, "application type label");
        Equal("Restore position", app.BehaviorText, "application behavior");
        True(app.IsApplication, "application classification");
        True(!app.IsTerminal, "application is not a terminal");

        using var terminalDocument = JsonDocument.Parse(terminalJson);
        var terminal = new ItemOption(ProjectedItem.Parse(terminalDocument.RootElement));
        Equal("Slot", terminal.FriendlyName, "terminal friendly name");
        Equal(">_", terminal.Initial, "terminal fallback icon");
        Equal("C:\\Work\\slot", terminal.WorkingDirectoryText, "terminal working directory");
        Equal("opencode", terminal.CommandText, "terminal startup command");
        Equal("--flag value", terminal.ArgumentsText, "terminal arguments");
        Equal("2 tabs", terminal.TabsText, "terminal tab count");
        True(terminal.IsTerminal, "terminal classification");

        using var externalDocument = JsonDocument.Parse(externalJson);
        var external = new ItemOption(ProjectedItem.Parse(externalDocument.RootElement));
        Equal("Application-managed", external.BehaviorText, "application-managed behavior");
        True(external.IsApplicationManaged, "application-managed classification");
        return Task.CompletedTask;
    }

    private static async Task FakeHandshake()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        var hello = await client.ConnectAsync();
        Equal("devws-editor/1", hello.Protocol, "protocol");
        True(hello.SupportedOps.Contains("inspect"), "inspect advertised");
        True(hello.SupportedOps.Contains("validate"), "validate advertised");
        True(hello.SupportedOps.Contains("convert"), "convert advertised");
        True(hello.SupportedOps.Contains("preview"), "preview advertised");
        True(hello.SupportedOps.Contains("save"), "save advertised");
        True(!hello.ReadOnly, "writable capabilities");
        True(hello.SaveSupported, "save supported");
        Equal(30000L, hello.SaveTimeoutMs, "save timeout advertised");
        True(client.ProcessId is > 0, "backend pid available");
        client.Dispose();
        True(client.HasExited, "backend exited after dispose");
    }

    private static async Task FakeMissingDraftOps()
    {
        var scenario = NormalScenario();
        scenario["hello"] = Hello(
            supportedOps: new[] { "hello", "inspect", "read-config", "project", "shutdown" });
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        var error = await CatchAsync(() => client.ConnectAsync());
        Equal("unsupported-operation", error.Code, "missing validate/convert refusal");
    }

    private static async Task FakeUnsupportedProtocol()
    {
        var scenario = NormalScenario();
        scenario["hello"] = Hello(protocol: "devws-editor/2");
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(10));
        var error = await CatchAsync(() => client.ConnectAsync());
        Equal("protocol-version-unsupported", error.Code, "protocol refusal");
    }

    private static async Task FakeSequentialRequests()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        await client.ConnectAsync();

        var inspect = await client.SendAsync("inspect");
        Equal("user", ReadNestedString(inspect.Result, "config", "source"), "inspect source");

        var read = await client.SendAsync(
            "read-config",
            new Dictionary<string, object?> { ["expectedSha256"] = Sha });
        Equal(Sha, ReadNestedString(read.Result, "", "sha256"), "read hash");

        var project = await client.SendAsync("project");
        Equal(Sha, JsonText.String(project.Result, "configRevision"), "project revision");
        Equal("main", JsonText.String(project.Result, "setId"), "project set");
    }

    private static async Task FakeTimeoutRestart()
    {
        var scenario = NormalScenario();
        scenario["mode"] = "timeout-once";
        scenario["marker"] = NewPath("timeout.marker");
        using var client = CreateFakeClient(scenario, TimeSpan.FromMilliseconds(900));
        await client.ConnectAsync();
        var response = await client.SendAsync("inspect");
        Equal("user", ReadNestedString(response.Result, "config", "source"), "restarted inspect result");
    }

    private static async Task FakeExitRestart()
    {
        var scenario = NormalScenario();
        scenario["mode"] = "exit-once";
        scenario["marker"] = NewPath("exit.marker");
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        await client.ConnectAsync();
        var response = await client.SendAsync("inspect");
        Equal("user", ReadNestedString(response.Result, "config", "source"), "restarted inspect result");
    }

    private static async Task FakeMalformedResponse()
    {
        var scenario = NormalScenario();
        scenario["mode"] = "malformed-once";
        scenario["marker"] = NewPath("malformed.marker");
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        await client.ConnectAsync();

        var first = await CatchAsync(() => client.SendAsync("inspect"));
        Equal("protocol-error", first.Code, "malformed response code");

        var second = await client.SendAsync("inspect");
        Equal("user", ReadNestedString(second.Result, "config", "source"), "recovered inspect");
    }

    private static async Task FakeSaveRefusal()
    {
        var scenario = NormalScenario();
        scenario["saveError"] = Error("warnings-not-acknowledged", "Review the warnings before saving.");
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(10));
        await client.ConnectAsync();
        var error = await CatchAsync(() => client.SendSaveAsync(new Dictionary<string, object?> { ["confirm"] = true }));
        Equal("warnings-not-acknowledged", error.Code, "save refusal");
        var inspect = await client.SendAsync("inspect");
        True(inspect.Result.ValueKind == JsonValueKind.Object, "backend still usable");
    }

    private static async Task FakeGracefulShutdown()
    {
        var scenario = NormalScenario();
        var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        await client.ConnectAsync();
        var response = await client.SendAsync("shutdown");
        True(JsonText.Bool(response.Result, "stopped"), "shutdown result");
        client.Dispose();
        True(client.HasExited, "backend exited");
    }

    private static async Task RealBackendRoundTrip()
    {
        var configPath = NewPath("real-config.json");
        var config = RealConfig();
        File.WriteAllText(configPath, JsonSerializer.Serialize(config), new System.Text.UTF8Encoding(false));
        var before = Hash(configPath);
        var canonical = new[]
        {
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".config", "devws", "workspace.json")
        }.FirstOrDefault(File.Exists);
        var canonicalBefore = canonical is null ? null : Hash(canonical);
        var initialFiles = Directory.GetFiles(Path.GetDirectoryName(configPath)!).OrderBy(path => path).ToArray();

        var options = new BackendLaunchOptions(
            _pwsh,
            _realBackend,
            configPath,
            TimeSpan.FromSeconds(20),
            TimeSpan.FromSeconds(30));
        using var client = new BackendClient(options);
        await client.ConnectAsync();

        var inspect = await client.SendAsync("inspect");
        Equal("env", ReadNestedString(inspect.Result, "config", "source"), "inspect source");
        Equal(Path.GetFullPath(configPath), ReadNestedString(inspect.Result, "config", "effectivePath"), "inspect effective path");
        Equal(before, ReadNestedString(inspect.Result, "config", "sha256"), "inspect hash");
        Equal("main", ReadNestedString(inspect.Result, "config", "defaultSet"), "inspect default set");

        var read = await client.SendAsync(
            "read-config",
            new Dictionary<string, object?> { ["expectedSha256"] = before });
        Equal(before, JsonText.String(read.Result, "sha256"), "read hash");
        Equal(2, ReadArrayLength(JsonText.Object(read.Result, "document"), "sets"), "document set count");

        var project = await client.SendAsync("project");
        Equal(before, JsonText.String(project.Result, "configRevision"), "project revision");
        Equal("main", JsonText.String(project.Result, "setId"), "project set");
        var projectSet = JsonText.Object(project.Result, "set");
        Equal(2, ReadArrayLength(projectSet, "items"), "project item count");

        var saveError = await CatchAsync(() => client.SendAsync("save"));
        Equal("request-invalid", saveError.Code, "save requires draft and baseSha256");

        client.Dispose();
        Equal(before, Hash(configPath), "real config unchanged");
        if (canonical is not null && canonicalBefore is not null)
        {
            Equal(canonicalBefore, Hash(canonical), "canonical config unchanged");
        }

        var afterFiles = Directory.GetFiles(Path.GetDirectoryName(configPath)!).OrderBy(path => path).ToArray();
        Equal(string.Join("|", initialFiles), string.Join("|", afterFiles), "no unexpected config files");
        True(client.HasExited, "real backend exited");
    }

    private static async Task RealBackendDeleteWorkspace()
    {
        var configPath = NewPath("real-delete-workspace.json");
        var config = RealConfig();
        config["bindings"] = new object?[]
        {
            new Dictionary<string, object?> { ["hotkey"] = "alt+shift+y", ["setId"] = "main" }
        };
        File.WriteAllText(configPath, JsonSerializer.Serialize(config), new System.Text.UTF8Encoding(false));
        var before = Hash(configPath);

        var options = new BackendLaunchOptions(
            _pwsh,
            _realBackend,
            configPath,
            TimeSpan.FromSeconds(20),
            TimeSpan.FromSeconds(30));
        using var client = new BackendClient(options);
        await client.ConnectAsync();
        using var session = new EditorSession(client);

        var result = await session.ManageSetAsync(
            "delete",
            "main",
            null,
            before,
            replacementDefault: "empty",
            removeBindings: true);
        True(result.Saved, "delete saved");
        Equal("empty", result.SetId, "replacement default selected");
        True(result.Message.Contains("Removed 1 shortcut", StringComparison.Ordinal), "shortcut removal reported");

        var after = Hash(configPath);
        var read = await client.SendAsync(
            "read-config",
            new Dictionary<string, object?> { ["expectedSha256"] = after });
        var document = JsonText.Object(read.Result, "document");
        Equal(1, ReadArrayLength(document, "sets"), "one workspace remains");
        Equal(0, ReadArrayLength(document, "bindings"), "workspace shortcut removed");
        Equal("empty", JsonText.String(document, "defaultSet"), "replacement default persisted");

        var sets = JsonText.ArrayElements(document, "sets").ToArray();
        Equal("empty", JsonText.String(sets[0], "id"), "deleted workspace absent");
    }

    private static async Task RealBackendManagedPolicySwitch()
    {
        var configPath = NewPath("real-managed-switch.json");
        File.WriteAllText(
            configPath,
            JsonSerializer.Serialize(RealConfig()),
            new System.Text.UTF8Encoding(false));
        var before = Hash(configPath);
        var options = new BackendLaunchOptions(
            _pwsh,
            _realBackend,
            configPath,
            TimeSpan.FromSeconds(20),
            TimeSpan.FromSeconds(30));
        using var client = new BackendClient(options);
        await client.ConnectAsync();
        using var session = new EditorSession(client);

        var result = await session.SaveAppSettingsAsync(
            "main",
            "demo-app",
            "exe",
            @"C:\Windows\System32\notepad.exe",
            Array.Empty<string>(),
            "exe",
            "notepad.exe",
            "shared",
            "managedWindows",
            "flexible",
            before);
        True(result.Saved, "managed policy switch saved");

        var project = await client.SendAsync("project");
        var items = JsonText.ArrayElements(JsonText.Object(project.Result, "set"), "items").ToArray();
        var container = items.Single(item => JsonText.String(item, "itemId") == "demo-app");
        var child = items.Single(item => JsonText.String(item, "itemId") == "demo-app/window-1");
        Equal("managedWindows", JsonText.String(container, "windowHandling"), "switched container policy");
        Equal("flexible", JsonText.String(container, "managedWindowAssignment"), "switched managed-window assignment");
        Equal("app-window", JsonText.String(child, "type"), "default child projected");
        Equal("Window 1", JsonText.String(child, "managedWindowName"), "default child name");
        True(JsonText.Bool(child, "enabled"), "default child enabled");
        True(Hash(configPath) != before, "managed policy wrote the config");
    }

    private static async Task RealBackendManagedProjection()
    {
        var configPath = NewPath("real-managed-config.json");
        var config = new Dictionary<string, object?>
        {
            ["version"] = 3,
            ["defaultSet"] = "main",
            ["bindings"] = Array.Empty<object?>(),
            ["sets"] = new object?[]
            {
                new Dictionary<string, object?>
                {
                    ["id"] = "main",
                    ["windows"] = new object?[]
                    {
                        new Dictionary<string, object?>
                        {
                            ["id"] = "firefox",
                            ["type"] = "app",
                            ["enabled"] = true,
                            ["instanceMode"] = "shared",
                            ["windowHandling"] = "managedWindows",
                            ["match"] = new Dictionary<string, object?> { ["kind"] = "exe", ["value"] = "firefox.exe" },
                            ["launch"] = new Dictionary<string, object?>
                            {
                                ["kind"] = "exe",
                                ["value"] = @"C:\Program Files\Mozilla Firefox\firefox.exe",
                                ["args"] = Array.Empty<object?>()
                            },
                            ["newWindowArgs"] = new object?[] { "-new-window", "about:blank" },
                            ["layout"] = Rect(0, 0, 800, 600),
                            ["managedWindows"] = new object?[]
                            {
                                new Dictionary<string, object?>
                                {
                                    ["id"] = "work",
                                    ["name"] = "Work",
                                    ["enabled"] = true,
                                    ["titleMatch"] = new Dictionary<string, object?> { ["kind"] = "contains", ["value"] = "[Work]" },
                                    ["layout"] = Rect(0, 0, 900, 700)
                                },
                                new Dictionary<string, object?>
                                {
                                    ["id"] = "docs",
                                    ["name"] = "Docs",
                                    ["enabled"] = false,
                                    ["layout"] = Rect(900, 0, 900, 700)
                                }
                            }
                        }
                    }
                }
            }
        };

        File.WriteAllText(configPath, JsonSerializer.Serialize(config), new System.Text.UTF8Encoding(false));
        var before = Hash(configPath);
        var options = new BackendLaunchOptions(
            _pwsh,
            _realBackend,
            configPath,
            TimeSpan.FromSeconds(20),
            TimeSpan.FromSeconds(30));
        using var client = new BackendClient(options);
        await client.ConnectAsync();

        var project = await client.SendAsync("project");
        var projectSet = JsonText.Object(project.Result, "set");
        Equal(3, ReadArrayLength(projectSet, "items"), "managed container plus two children project");

        var items = JsonText.ArrayElements(projectSet, "items").ToArray();
        var container = items.Single(item => JsonText.String(item, "itemId") == "firefox");
        var work = items.Single(item => JsonText.String(item, "itemId") == "firefox/work");
        var docs = items.Single(item => JsonText.String(item, "itemId") == "firefox/docs");

        Equal("managedWindows", JsonText.String(container, "windowHandling"), "container policy");
        Equal("strict", JsonText.String(container, "managedWindowAssignment"), "legacy container policy defaults to strict");
        Equal("strict", JsonText.String(work, "managedWindowAssignment"), "managed child carries parent assignment policy");
        True(JsonText.Bool(container, "geometryControlledByApp"), "container has no geometry");
        Equal("app-window", JsonText.String(work, "type"), "child type");
        Equal("firefox", JsonText.String(work, "managedParentId"), "child parent identity");
        Equal("work", JsonText.String(work, "managedWindowId"), "child stable identity");
        Equal("Work", JsonText.String(work, "managedWindowName"), "child display name");
        Equal("[Work]", JsonText.String(work, "titleMatchValue"), "child marker");
        True(JsonText.Bool(work, "enabled"), "included child enabled");
        True(!JsonText.Bool(docs, "enabled"), "excluded child disabled");

        var workRect = JsonText.Rect(work, "rect");
        Equal(new RectInfo(0, 0, 900, 700), workRect, "child effective rectangle");
        Equal(before, Hash(configPath), "projection is read-only");
        client.Dispose();
        True(client.HasExited, "managed projection backend exited");
    }

    private static async Task DraftCreation()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        True(!vm.HasError, "draft load error");
        var draft = vm.Draft;
        True(draft is not null, "draft exists");
        Equal(Sha, draft!.BaseSha256, "draft base revision");
        Equal(Fingerprint, draft.BaseTopologyFingerprint, "draft base topology");
        Equal("main", draft.SetId, "draft selected set");
        Equal(new RectInfo(100, 100, 600, 500), draft.GetAbsoluteLayout("profile"), "draft absolute layout");
        Equal("relative", draft.GetLayoutMode("relative"), "draft relative mode");
        Equal(new RectInfo(100, 100, 600, 500), draft.GetProfileEntry("profile", "docked"), "draft profile entry");
        True(!draft.IsDirty, "new draft is clean");
        True(!vm.IsDraftDirty, "view model reports clean draft");
        Equal(0, draft.ValidateMutationScope().Count, "new draft passes mutation guard");
    }

    private static async Task DraftUnknownProperties()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        var draft = vm.Draft!;
        draft.SetAbsoluteLayout("profile", new RectInfo(-5, 7, 640, 480));
        var root = draft.CreateDraftSnapshot();
        Equal(true, root["x-unknown"]!["keep"]!.GetValue<bool>(), "top-level unknown preserved");
        Equal(3, ((JsonArray)root["x-unknown"]!["nested"]!).Count, "nested unknown preserved");
        var mainSet = (JsonObject)((JsonArray)root["sets"]!)[0]!;
        var windows = (JsonArray)mainSet["windows"]!;
        var profile = (JsonObject)windows[0]!;
        Equal("keep", profile["x-item-note"]!.GetValue<string>(), "item unknown preserved");
        Equal(@"C:\Windows", profile["path"]!.GetValue<string>(), "item path preserved");
        Equal(0, draft.ValidateMutationScope().Count, "geometry-only mutation authorized");
        True(draft.IsDirty, "geometry mutation marks dirty");
    }

    private static Task DraftTerminalTabs()
    {
        const string json = """
        {
          "version": 3,
          "defaultSet": "main",
          "sets": [
            {
              "id": "main",
              "windows": [
                {
                  "id": "term",
                  "type": "terminal",
                  "enabled": true,
                  "windowId": "DEVWS-TERM",
                  "path": "C:\\Windows",
                  "elevated": false,
                  "activeTab": 1,
                  "tabs": [
                    { "command": "pwsh", "args": ["-NoLogo"], "path": "C:\\Windows\\System32", "x-tab-note": "first" },
                    { "command": null, "args": [], "x-tab-note": "second" }
                  ],
                  "x-item-note": "keep",
                  "layout": { "x": 0, "y": 0, "w": 800, "h": 600 }
                }
              ]
            }
          ]
        }
        """;

        using var document = JsonDocument.Parse(json);
        var draft = DraftDocument.Create(document.RootElement, Sha, Fingerprint, "main");
        var state = draft.GetTerminalTabs("term");
        True(state is not null, "terminal tabs state");
        Equal(@"C:\Windows", state!.WorkingDirectory, "terminal working directory");
        Equal(1, state.ActiveTabIndex, "terminal active tab");
        Equal(2, state.Tabs.Count, "terminal tab count");
        Equal("pwsh", state.Tabs[0].Command, "terminal first command");
        Equal(@"C:\Windows\System32", state.Tabs[0].PathOverride, "terminal first tab path");
        Equal("", state.Tabs[1].Command, "null command reads as empty");

        draft.SetTerminalTabs(
            "term",
            @"C:\Windows\System32",
            new[]
            {
                new TerminalTabValue { SourceIndex = 1, Command = "", Args = Array.Empty<string>() },
                new TerminalTabValue { SourceIndex = 0, Command = "pwsh", Args = new[] { "-NoProfile" }, PathOverride = @"C:\Windows\System32" },
                new TerminalTabValue { SourceIndex = null, Command = "opencode", Args = new[] { "--flag" }, PathOverride = @"C:\Temp" }
            },
            2);

        var snapshot = draft.CreateDraftSnapshot();
        var term = (JsonObject)((JsonArray)((JsonObject)((JsonArray)snapshot["sets"]!)[0]!)["windows"]!)[0]!;
        var tabs = (JsonArray)term["tabs"]!;
        Equal(3, tabs.Count, "written tab count");
        Equal("second", ((JsonObject)tabs[0]!)["x-tab-note"]!.GetValue<string>(), "reordered tab keeps unknown field");
        Equal("first", ((JsonObject)tabs[1]!)["x-tab-note"]!.GetValue<string>(), "original tab keeps unknown field");
        Equal("keep", term["x-item-note"]!.GetValue<string>(), "terminal unknown field preserved");
        Equal(@"C:\Windows\System32", term["path"]!.GetValue<string>(), "terminal path updated");
        Equal(2, term["activeTab"]!.GetValue<int>(), "active tab updated");
        Equal(@"C:\Windows\System32", ((JsonObject)tabs[1]!)["path"]?.GetValue<string>() ?? "", "untouched tab path preserved");
        Equal("opencode", ((JsonObject)tabs[2]!)["command"]!.GetValue<string>(), "new tab command");
        Equal(@"C:\Temp", ((JsonObject)tabs[2]!)["path"]!.GetValue<string>(), "new tab path");
        True(tabs[2] is JsonObject newTab && newTab["x-tab-note"] is null, "new tab has no stale unknown field");
        True(draft.IsDirty, "tab edit marks the draft dirty");
        var tabViolations = draft.ValidateMutationScope();
        True(tabViolations.Count == 0, "tab edit authorized: " + string.Join(" | ", tabViolations));

        draft.SetTerminalTabs(
            "term",
            @"C:\Windows",
            new[] { new TerminalTabValue { SourceIndex = 1, Command = "", Args = Array.Empty<string>() } },
            0);
        var single = draft.GetTerminalTabs("term")!;
        Equal(1, single.Tabs.Count, "single tab written");
        Equal(0, single.ActiveTabIndex, "single tab active index");

        draft.SetTerminalTabs(
            "term",
            @"C:\Windows",
            new[]
            {
                new TerminalTabValue { SourceIndex = 0, Command = "a", Args = Array.Empty<string>() },
                new TerminalTabValue { SourceIndex = 1, Command = "b", Args = Array.Empty<string>() },
                new TerminalTabValue { SourceIndex = null, Command = "c", Args = Array.Empty<string>() },
                new TerminalTabValue { SourceIndex = null, Command = "d", Args = Array.Empty<string>() }
            },
            3);
        Equal(4, draft.GetTerminalTabs("term")!.Tabs.Count, "four tabs written");

        var noTabs = CatchEditor(() => draft.SetTerminalTabs("term", @"C:\Windows", Array.Empty<TerminalTabValue>(), 0));
        Equal("draft-invalid", noTabs.Code, "empty tab list refused");

        var notTerminal = CatchEditor(() => draft.GetTerminalTabs("missing"));
        Equal("item-not-found", notTerminal.Code, "missing terminal refused");

        draft.RevertItem("term");
        var reverted = draft.GetTerminalTabs("term")!;
        Equal(2, reverted.Tabs.Count, "revert restores tab count");
        Equal(1, reverted.ActiveTabIndex, "revert restores active tab");
        Equal(@"C:\Windows", reverted.WorkingDirectory, "revert restores path");
        True(!draft.IsDirty, "revert clears dirty state");
        return Task.CompletedTask;
    }

    private static async Task DraftScopedMutations()
    {
        var scenario = NormalScenario();
        var readConfig = (Dictionary<string, object?>)scenario["readConfig"]!;
        var document = (Dictionary<string, object?>)readConfig["document"]!;
        var sets = (object?[])document["sets"]!;
        var secondary = (Dictionary<string, object?>)sets[1]!;
        secondary["windows"] = new object?[]
        {
            new Dictionary<string, object?>
            {
                ["id"] = "other-only",
                ["type"] = "terminal",
                ["layout"] = Rect(0, 0, 10, 10)
            }
        };

        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        var draft = vm.Draft!;
        var relativeBefore = draft.GetRelativeRect("relative");
        draft.SetAbsoluteLayout("fallback", new RectInfo(-3000, -120, 700, 500));
        Equal(new RectInfo(-3000, -120, 700, 500), draft.GetAbsoluteLayout("fallback"), "negative absolute mutation");
        Equal(relativeBefore, draft.GetRelativeRect("relative"), "other item relative geometry unchanged");
        Equal(0, draft.ValidateMutationScope().Count, "absolute mutation authorized");

        draft.SetProfileEntry("profile", "docked", new RectInfo(130, 140, 650, 550));
        Equal(new RectInfo(130, 140, 650, 550), draft.GetProfileEntry("profile", "docked"), "profile entry mutation");
        Equal(new RectInfo(100, 100, 600, 500), draft.GetAbsoluteLayout("profile"), "profile edit leaves fallback unchanged");
        Equal(0, draft.ValidateMutationScope().Count, "profile mutation authorized");

        var missingProfileEntry = CatchEditor(() => draft.SetProfileEntry("relative", "docked", new RectInfo(1, 2, 3, 4)));
        Equal("unsupported-mutation", missingProfileEntry.Code, "profile entry creation refused");

        var crossSet = CatchEditor(() => draft.SetAbsoluteLayout("other-only", new RectInfo(1, 2, 3, 4)));
        Equal("unsupported-mutation", crossSet.Code, "cross-set mutation refused");
        True(draft.DirtyItemIds().Contains("fallback"), "fallback dirty");
        True(draft.DirtyItemIds().Contains("profile"), "profile dirty");
        True(!draft.DirtyItemIds().Contains("other-only"), "other set stays clean");
    }

    private static async Task DraftRejectsUnsupported()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        var baseline = vm.Draft!.CreateDraftSnapshot();
        var allowed = (JsonObject)baseline.DeepClone();
        var allowedWindows = (JsonArray)((JsonObject)((JsonArray)allowed["sets"]!)[0]!)["windows"]!;
        ((JsonObject)allowedWindows[0]!)["layout"]!["x"] = 101;
        Equal(0, DraftDocument.FindViolations(baseline, allowed, "main").Count, "geometry change is authorized");

        var bindingChange = (JsonObject)baseline.DeepClone();
        bindingChange["bindings"] = JsonNode.Parse("[{\"hotkey\":\"ctrl+1\",\"setId\":\"main\"}]");
        True(DraftDocument.FindViolations(baseline, bindingChange, "main").Any(path => path.Contains("/bindings", StringComparison.Ordinal)), "binding change refused");

        var commandChange = (JsonObject)baseline.DeepClone();
        var commandWindows = (JsonArray)((JsonObject)((JsonArray)commandChange["sets"]!)[0]!)["windows"]!;
        ((JsonObject)commandWindows[0]!)["path"] = @"C:\Windows\System32";
        Equal(0, DraftDocument.FindViolations(baseline, commandChange, "main").Count, "terminal path change authorized");

        var tabChange = (JsonObject)baseline.DeepClone();
        var tabWindows = (JsonArray)((JsonObject)((JsonArray)tabChange["sets"]!)[0]!)["windows"]!;
        ((JsonObject)((JsonObject)tabWindows[0]!)["tabs"]![0]!)["args"] = JsonNode.Parse("[\"-NoLogo\"]");
        ((JsonObject)tabWindows[0]!)["activeTab"] = 0;
        Equal(0, DraftDocument.FindViolations(baseline, tabChange, "main").Count, "tab argument change authorized");

        var tabsExpanded = (JsonObject)baseline.DeepClone();
        var expandedWindows = (JsonArray)((JsonObject)((JsonArray)tabsExpanded["sets"]!)[0]!)["windows"]!;
        var expandedTabs = (JsonArray)((JsonObject)expandedWindows[0]!)["tabs"]!;
        expandedTabs.Add(JsonNode.Parse("{\"command\":\"opencode\",\"args\":[\"--flag\"]}"));
        Equal(0, DraftDocument.FindViolations(baseline, tabsExpanded, "main").Count, "tab count change authorized");

        var tabUnknownChange = (JsonObject)baseline.DeepClone();
        var tabUnknownWindows = (JsonArray)((JsonObject)((JsonArray)tabUnknownChange["sets"]!)[0]!)["windows"]!;
        ((JsonObject)((JsonObject)tabUnknownWindows[0]!)["tabs"]![0]!)["x-tab-note"] = "changed";
        True(DraftDocument.FindViolations(baseline, tabUnknownChange, "main").Any(path => path.Contains("/tabs", StringComparison.Ordinal)), "tab unknown field change refused");

        var elevatedChange = (JsonObject)baseline.DeepClone();
        var elevatedWindows = (JsonArray)((JsonObject)((JsonArray)elevatedChange["sets"]!)[0]!)["windows"]!;
        ((JsonObject)elevatedWindows[0]!)["elevated"] = false;
        True(DraftDocument.FindViolations(baseline, elevatedChange, "main").Any(path => path.Contains("/elevated", StringComparison.Ordinal)), "terminal elevation change refused");

        var idChange = (JsonObject)baseline.DeepClone();
        var idWindows = (JsonArray)((JsonObject)((JsonArray)idChange["sets"]!)[0]!)["windows"]!;
        ((JsonObject)idWindows[0]!)["id"] = "renamed";
        True(DraftDocument.FindViolations(baseline, idChange, "main").Any(path => path.Contains("/id", StringComparison.Ordinal)), "item identity change refused");

        var profileChange = (JsonObject)baseline.DeepClone();
        var profileSet = (JsonObject)((JsonArray)profileChange["sets"]!)[0]!;
        var profiles = (JsonArray)profileSet["layoutProfiles"]!;
        ((JsonObject)profiles[0]!)["layouts"]!.AsObject()["new-entry"] = JsonNode.Parse("{\"x\":1,\"y\":2,\"w\":3,\"h\":4}");
        True(DraftDocument.FindViolations(baseline, profileChange, "main").Any(path => path.Contains("/layoutProfiles/", StringComparison.Ordinal)), "profile entry creation refused");

        var crossSetChange = (JsonObject)baseline.DeepClone();
        var crossSet = (JsonObject)((JsonArray)crossSetChange["sets"]!)[1]!;
        crossSet["windows"] = JsonNode.Parse("[{\"id\":\"x\",\"type\":\"terminal\",\"layout\":{\"x\":0,\"y\":0,\"w\":1,\"h\":1}}]");
        True(DraftDocument.FindViolations(baseline, crossSetChange, "main").Count > 0, "cross-set structural change refused");

        var unknownChange = (JsonObject)baseline.DeepClone();
        unknownChange["x-new"] = true;
        True(DraftDocument.FindViolations(baseline, unknownChange, "main").Any(path => path.Contains("/x-new", StringComparison.Ordinal)), "new unknown property refused");

        var modeOnly = (JsonObject)baseline.DeepClone();
        var modeWindows = (JsonArray)((JsonObject)((JsonArray)modeOnly["sets"]!)[0]!)["windows"]!;
        ((JsonObject)modeWindows[0]!)["layoutMode"] = "relative";
        True(DraftDocument.FindViolations(baseline, modeOnly, "main").Any(path => path.Contains("mode", StringComparison.OrdinalIgnoreCase)), "mode-only change refused");
    }

    private static async Task DraftGeometryValidation()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        var draft = vm.Draft!;
        draft.SetAbsoluteLayout("fallback", new RectInfo(-2500, -1200, 400, 300));
        Equal(new RectInfo(-2500, -1200, 400, 300), draft.GetAbsoluteLayout("fallback"), "negative draft coordinates");
        var invalid = CatchEditor(() => draft.SetAbsoluteLayout("fallback", new RectInfo(0, 0, 0, 100)));
        Equal("invalid-rect", invalid.Code, "zero width refused");
        Equal(new RectInfo(-2500, -1200, 400, 300), draft.GetAbsoluteLayout("fallback"), "invalid mutation left draft unchanged");

        var invalidHeight = CatchEditor(() => draft.SetAbsoluteLayout("fallback", new RectInfo(0, 0, 100, -1)));
        Equal("invalid-rect", invalidHeight.Code, "negative height refused");
    }

    private static async Task DraftRevertDiscard()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        var draft = vm.Draft!;
        draft.SetAbsoluteLayout("fallback", new RectInfo(1, 2, 3, 4));
        draft.SetAbsoluteLayout("profile", new RectInfo(5, 6, 7, 8));
        Equal(2, draft.DirtyItemIds().Count, "two dirty items");
        draft.RevertItem("fallback");
        Equal(1, draft.DirtyItemIds().Count, "one dirty item after revert");
        Equal(new RectInfo(-1920, 0, 960, 1080), draft.GetAbsoluteLayout("fallback"), "reverted layout restored");
        draft.DiscardAll();
        True(!draft.IsDirty, "discard clears dirty state");
        Equal(0, draft.ValidateMutationScope().Count, "discard leaves an authorized document");
        Equal(new RectInfo(100, 100, 600, 500), draft.GetAbsoluteLayout("profile"), "discard restores all geometry");
    }

    private static async Task DraftDirtyRoundTrip()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        var draft = vm.Draft!;
        draft.SetAbsoluteLayout("fallback", new RectInfo(-1920, 0, 960, 1080));
        True(!draft.IsDirty, "writing the baseline value stays clean");
        draft.SetAbsoluteLayout("fallback", new RectInfo(1, 2, 3, 4));
        True(draft.IsDirty, "different value is dirty");
        draft.SetAbsoluteLayout("fallback", new RectInfo(-1920, 0, 960, 1080));
        True(!draft.IsDirty, "restoring the exact value clears dirty state");
    }

    private static async Task ViewModelModeConversion()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        var fallback = vm.Items.First(item => item.Item.ItemId == "fallback");
        vm.SelectItem(fallback);
        vm.SelectScope(vm.GeometryScopes.First(scope => scope.Kind == GeometryScopeKind.AbsoluteFallback));
        True(vm.CanConvertToRelative, "absolute item can convert to relative");
        True(!vm.CanConvertToAbsolute, "absolute item cannot convert to absolute");

        await vm.ConvertToRelativeAsync();
        Equal("relative", vm.Draft!.GetLayoutMode("fallback"), "view model relative conversion");
        Equal("path:TEST/RIGHT", vm.Draft.GetRelativeAnchor("fallback")?.Identity, "converted anchor");
        True(vm.IsDraftDirty, "mode conversion marks dirty");
        True(vm.CanConvertToAbsolute, "relative item can convert back");
        True(!vm.CanConvertToRelative, "relative item cannot convert to relative");
        Equal(GeometryScopeKind.Relative, vm.SelectedScope?.Kind, "relative scope selected after conversion");
        Equal(0, vm.Draft.ValidateMutationScope().Count, "view model relative conversion is authorized");

        await vm.ConvertToAbsoluteAsync();
        Equal("absolute", vm.Draft.GetLayoutMode("fallback"), "view model absolute conversion");
        True(vm.Draft.GetRelativeAnchor("fallback") is null, "absolute conversion removed relative");
        Equal(new RectInfo(0, 0, 1280, 1400), vm.Draft.GetAbsoluteLayout("fallback"), "absolute conversion used round-trip rect");
        Equal(GeometryScopeKind.AbsoluteFallback, vm.SelectedScope?.Kind, "absolute scope selected after conversion");
        Equal(0, vm.Draft.ValidateMutationScope().Count, "view model absolute conversion is authorized");
    }

    private static async Task DraftModeConversion()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        var draft = vm.Draft!;
        draft.SetRelativeMode("fallback", "path:TEST/LEFT", null, "monitor", new RelativeRectValues(0.1, 0.2, 0.3, 0.4));
        Equal("relative", draft.GetLayoutMode("fallback"), "relative mode written");
        Equal("path:TEST/LEFT", draft.GetRelativeAnchor("fallback")?.Identity, "relative anchor written");
        Equal(0, draft.ValidateMutationScope().Count, "coherent relative conversion authorized");

        draft.SetAbsoluteMode("fallback", new RectInfo(9, 8, 7, 6));
        Equal("absolute", draft.GetLayoutMode("fallback"), "absolute mode restored");
        True(draft.GetRelativeAnchor("fallback") is null, "relative object removed");
        Equal(new RectInfo(9, 8, 7, 6), draft.GetAbsoluteLayout("fallback"), "absolute layout written");
        Equal(0, draft.ValidateMutationScope().Count, "coherent absolute conversion authorized");
    }

    private static Task RectEditMathTests()
    {
        var moved = RectEditMath.Move(new RectInfo(-100, -50, 200, 100), 10, -20);
        Equal(new RectInfo(-90, -70, 200, 100), moved, "move preserves size and negative origins");

        var northwest = RectEditMath.Resize(new RectInfo(-100, -50, 200, 100), ResizeHandle.NorthWest, 500, 500);
        Equal(1, northwest.W, "northwest resize clamps width");
        Equal(1, northwest.H, "northwest resize clamps height");

        var southeast = RectEditMath.Resize(new RectInfo(-100, -50, 200, 100), ResizeHandle.SouthEast, -500, -500);
        Equal(1, southeast.W, "southeast resize clamps width");
        Equal(1, southeast.H, "southeast resize clamps height");

        var east = RectEditMath.Resize(new RectInfo(10, 20, 100, 80), ResizeHandle.East, 25, 0);
        Equal(new RectInfo(10, 20, 125, 80), east, "east resize changes width only");

        var screen = new Rect(0, 0, 200, 100);
        Equal(ResizeHandle.NorthWest, RectEditMath.HandleAt(screen, new Point(2, 3)), "northwest handle");
        Equal(ResizeHandle.SouthEast, RectEditMath.HandleAt(screen, new Point(198, 97)), "southeast handle");
        Equal(ResizeHandle.East, RectEditMath.HandleAt(screen, new Point(200, 50)), "east handle");
        Equal(ResizeHandle.None, RectEditMath.HandleAt(screen, new Point(120, 70)), "interior is not a handle");
        return Task.CompletedTask;
    }

    private static async Task ViewModelNumericEdit()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        var profile = vm.Items.First(item => item.Item.ItemId == "profile");
        vm.SelectItem(profile);
        var absoluteScope = vm.GeometryScopes.First(scope => scope.Kind == GeometryScopeKind.AbsoluteFallback);
        vm.SelectScope(absoluteScope);

        var applied = await vm.ApplyGeometryAsync("-40", "-25", "640", "480");
        True(applied, "numeric edit applied");
        Equal(new RectInfo(-40, -25, 640, 480), vm.Draft!.GetAbsoluteLayout("profile"), "draft absolute value");
        True(vm.IsDraftDirty, "dirty after numeric edit");
        True(vm.IsDraftValid, "valid after numeric edit");
        True(vm.DraftPreviewRects.ContainsKey("profile"), "preview rect recorded");
        True(vm.DetailRows.Any(row => row.Label == "Local draft" && row.Value.Contains("640x480", StringComparison.Ordinal)), "proposed draft detail");
        True(vm.LastValidateMs >= 0, "validate timing recorded");

        var invalid = await vm.ApplyGeometryAsync("abc", "0", "100", "100");
        True(!invalid, "malformed X refused");
        True(vm.EditErrorText.Contains("integer", StringComparison.OrdinalIgnoreCase), "malformed input explanation");
        Equal(new RectInfo(-40, -25, 640, 480), vm.Draft.GetAbsoluteLayout("profile"), "malformed input left draft unchanged");

        var zero = await vm.ApplyGeometryAsync("0", "0", "0", "100");
        True(!zero, "zero width refused");
        True(vm.EditErrorText.Contains("greater than 0", StringComparison.Ordinal), "zero width explanation");

        var profileScope = vm.GeometryScopes.First(scope => scope.Kind == GeometryScopeKind.ProfileEntry);
        vm.SelectScope(profileScope);
        var profileApplied = await vm.ApplyGeometryAsync("110", "120", "610", "510");
        True(profileApplied, "profile entry edit applied");
        Equal(new RectInfo(110, 120, 610, 510), vm.Draft.GetProfileEntry("profile", "docked"), "profile entry value");
        Equal(new RectInfo(-40, -25, 640, 480), vm.Draft.GetAbsoluteLayout("profile"), "profile edit did not touch fallback");
        Equal(0, vm.Draft.ValidateMutationScope().Count, "view-model edits stay authorized");
    }

    private static async Task ViewModelRelativeEdit()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        var relative = vm.Items.First(item => item.Item.ItemId == "relative");
        vm.SelectItem(relative);
        Equal(GeometryScopeKind.Relative, vm.SelectedScope?.Kind, "relative scope is default");

        var applied = await vm.ApplyGeometryAsync("25", "0", "900", "700");
        True(applied, "relative edit applied");
        Equal("relative", vm.Draft!.GetLayoutMode("relative"), "relative mode preserved");
        var relativeRect = vm.Draft.GetRelativeRect("relative");
        True(relativeRect is not null, "relative rect stored");
        Close(0.5, relativeRect!.W, 0.000001, "backend normalized width used");
        Equal(new RectInfo(20, 20, 500, 400), vm.Draft.GetAbsoluteLayout("relative"), "relative edit left fallback unchanged");
        Equal(new RectInfo(0, 0, 1280, 1400), vm.DraftPreviewRects["relative"], "convert round-trip preview used");
        True(vm.LastConvertMs >= 0, "convert timing recorded");
        True(vm.IsDraftValid, "relative edit validated");
    }

    private static async Task ViewModelConvertFailure()
    {
        var scenarioPath = NewPath("convert-failure-scenario.json");
        var scenario = NormalScenario();
        scenario["convertError"] = Error("topology-changed", "The monitor topology changed.");
        WriteScenario(scenarioPath, scenario);

        using var client = CreateFakeClient(scenarioPath, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        vm.SelectItem(vm.Items.First(item => item.Item.ItemId == "relative"));
        var applied = await vm.ApplyGeometryAsync("25", "0", "900", "700");
        True(!applied, "convert refusal reported");
        True(!vm.IsDraftDirty, "refused relative edit left draft clean");
        True(vm.HasDraftConflict, "convert refusal becomes a conflict");
        True(vm.EditErrorText.Contains("topology-changed", StringComparison.Ordinal), "structured convert error visible");
    }

    private static async Task ViewModelPreviewSuccess()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        True(await vm.PreviewAsync(), "preview succeeds");
        True(vm.IsPreviewCurrent, "preview is current");
        Equal(1, vm.PreviewDiffCount, "preview diff count");
        True(!vm.PreviewNoChanges, "preview has proposed changes");
        Equal(1, vm.PreviewWarningCount, "preview warning count");
        True(vm.CanAcknowledgePreview, "preview requires explicit review");
        True(!vm.IsPreviewAcknowledged, "preview is not automatically acknowledged");
        Equal(new RectInfo(-1920, 0, 960, 1080), vm.Preview!.SavedSet.Items.First(item => item.ItemId == "fallback").Rect, "preview saved rect");
        Equal(new RectInfo(-1900, 0, 960, 1080), vm.Preview.DraftSet.Items.First(item => item.ItemId == "fallback").Rect, "preview draft rect");
        True(vm.CanvasPreviewRects.ContainsKey("fallback"), "canvas has proposed preview rect");
        Equal(new RectInfo(-1900, 0, 960, 1080), vm.CanvasPreviewRects["fallback"], "canvas proposed rect");
        True(vm.CanvasDraftRects.Count == 0, "local overlay hidden while preview is current");
        True(vm.PreviewSummaryText.Contains("stored change", StringComparison.OrdinalIgnoreCase), "preview summary");
        True(vm.DetailRows.Any(row => row.Label == "Preview proposed effective"), "details include preview effective");

        var fallbackItem = vm.Items.First(item => item.Item.ItemId == "fallback");
        vm.SelectItem(fallbackItem);
        Equal(1, vm.ItemPreviewDiffs.Count, "per-item preview diff selection");
        True(vm.DetailRows.Any(row => row.Label == "Stored change"), "details include selected stored change");
        vm.SelectItem(vm.Items.First(item => item.Item.ItemId == "profile"));
        Equal(0, vm.ItemPreviewDiffs.Count, "unrelated item has no preview diff");
    }

    private static async Task ViewModelPreviewReview()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        True(await vm.PreviewAsync(), "review preview succeeds");
        True(!vm.IsPreviewAcknowledged, "review is not automatic");
        True(vm.ReviewStatusText.Contains("Explicit review", StringComparison.OrdinalIgnoreCase), "explicit review status");
        True(vm.AcknowledgePreviewWarnings(), "explicit acknowledgement accepted");
        True(vm.IsPreviewAcknowledged, "review state acknowledged");
        True(vm.ReviewStatusText.Contains("reviewed", StringComparison.OrdinalIgnoreCase), "reviewed status");
        True(vm.PreviewReviewToken == new string('d', 64), "review token retained");

        var fallback = vm.Items.First(item => item.Item.ItemId == "fallback");
        vm.SelectItem(fallback);
        vm.SelectScope(vm.GeometryScopes.First(scope => scope.Kind == GeometryScopeKind.AbsoluteFallback));
        True(await vm.ApplyGeometryAsync("-1900", "0", "960", "1080"), "edit after acknowledgement");
        True(!vm.IsPreviewCurrent, "edit invalidates preview");
        True(!vm.IsPreviewAcknowledged, "edit invalidates acknowledgement");
        True(!vm.CanAcknowledgePreview, "stale preview cannot be acknowledged");
        True(vm.PreviewSummaryText.Contains("stale", StringComparison.OrdinalIgnoreCase), "stale summary");
    }

    private static async Task ViewModelPreviewFailure()
    {
        var scenario = NormalScenario();
        scenario["previewError"] = Error("unsupported-mutation", "The draft changes an unauthorized field.");
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        True(!await vm.PreviewAsync(), "preview refusal reported");
        True(vm.HasPreviewError, "preview error state");
        True(vm.PreviewErrorText.Contains("unsupported-mutation", StringComparison.Ordinal), "structured preview error");
        True(!vm.IsPreviewCurrent, "failed preview is not current");
        True(!vm.CanAcknowledgePreview, "failed preview cannot be acknowledged");
        True(!vm.HasDraftConflict, "unsupported mutation is not a revision conflict");
    }

    private static async Task ViewModelPreviewTopologyFailure()
    {
        var scenario = NormalScenario();
        scenario["previewError"] = Error("topology-changed", "The monitor topology changed.");
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        True(!await vm.PreviewAsync(), "topology drift preview refused");
        True(vm.HasDraftConflict, "topology drift becomes a conflict");
        True(vm.PreviewErrorText.Contains("topology-changed", StringComparison.Ordinal), "topology drift error");
        True(!vm.IsPreviewCurrent, "topology drift preview not current");
        True(!vm.CanAcknowledgePreview, "topology drift review blocked");
    }

    private static async Task ViewModelPreviewNoOp()
    {
        var scenario = NormalScenario();
        var preview = (Dictionary<string, object?>)scenario["preview"]!;
        preview["diff"] = Array.Empty<object?>();
        preview["draftSet"] = preview["savedSet"];
        preview["review"] = new Dictionary<string, object?>
        {
            ["baseSha256"] = Sha,
            ["topologyFingerprint"] = Fingerprint,
            ["warningIds"] = Array.Empty<string>(),
            ["warningDigest"] = null,
            ["requiresAcknowledgement"] = false,
            ["reviewToken"] = null
        };
        scenario["previewWarnings"] = Array.Empty<object?>();

        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        True(await vm.PreviewAsync(), "no-op preview succeeds");
        True(vm.PreviewNoChanges, "no-op preview reports no changes");
        Equal(0, vm.PreviewDiffCount, "no-op diff count");
        True(!vm.CanAcknowledgePreview, "no-op does not require acknowledgement");
        True(!vm.IsPreviewAcknowledged, "no-op is not acknowledged");
        True(vm.ReviewStatusText.Contains("No acknowledgement", StringComparison.Ordinal), "no-op review status");
        Equal(0, vm.CanvasPreviewRects.Count, "no-op has no proposed canvas rectangles");
    }

    private static async Task ViewModelPreviewExternalChange()
    {
        var scenarioPath = NewPath("preview-external-scenario.json");
        WriteScenario(scenarioPath, NormalScenario());

        using var client = CreateFakeClient(scenarioPath, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();
        True(await vm.PreviewAsync(), "external-change preview baseline");
        True(vm.IsPreviewCurrent, "preview current before external change");
        True(vm.AcknowledgePreviewWarnings(), "baseline acknowledgement");

        var scenario = NormalScenario();
        var inspect = (Dictionary<string, object?>)scenario["inspect"]!;
        var config = (Dictionary<string, object?>)inspect["config"]!;
        config["sha256"] = new string('e', 64);
        WriteScenario(scenarioPath, scenario);

        await vm.RefreshAsync();
        True(!vm.IsPreviewCurrent, "external change invalidates preview");
        True(!vm.IsPreviewAcknowledged, "external change invalidates review");
        True(vm.HasDraftConflict || vm.HasError, "external change is reported");
        True(vm.PreviewSummaryText.Contains("stale", StringComparison.OrdinalIgnoreCase), "external stale summary");
    }

    private static async Task ViewModelPreviewBackendRestart()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();
        True(await vm.PreviewAsync(), "restart preview baseline");
        True(vm.IsPreviewCurrent, "preview current before backend exit");
        True(vm.BackendPid is > 0, "backend pid available for restart test");

        using (var process = Process.GetProcessById(vm.BackendPid!.Value))
        {
            process.Kill(entireProcessTree: true);
            process.WaitForExit(3000);
        }

        var deadline = DateTime.UtcNow.AddSeconds(3);

        while (vm.IsPreviewCurrent && DateTime.UtcNow < deadline)
        {
            await Task.Delay(50);
        }

        True(!vm.IsPreviewCurrent, "backend restart invalidates preview");
        True(!vm.IsPreviewAcknowledged, "backend restart invalidates review");
    }

    private static async Task SavePrerequisites()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        True(!vm.CanSave, "save is disabled before preview");
        True(await vm.PreviewAsync(), "preview available before save");
        True(!vm.CanSave, "save requires explicit warning review");
        True(vm.SaveAvailabilityText.Contains("Review", StringComparison.OrdinalIgnoreCase), "save explains review prerequisite");
        True(vm.AcknowledgePreviewWarnings(), "warning review accepted");
        True(vm.CanSave, "save enabled after preview and review");

        var fallback = vm.Items.First(item => item.Item.ItemId == "fallback");
        vm.SelectItem(fallback);
        vm.SelectScope(vm.GeometryScopes.First(scope => scope.Kind == GeometryScopeKind.AbsoluteFallback));
        True(await vm.ApplyGeometryAsync("-1900", "0", "960", "1080"), "edit before save");
        True(!vm.CanSave, "edit after preview disables save");
        True(vm.SaveAvailabilityText.Contains("Preview", StringComparison.OrdinalIgnoreCase), "save explains preview prerequisite");
    }

    private static async Task ViewModelSaveSuccess()
    {
        var scenarioPath = NewPath("save-success-scenario.json");
        var scenario = NormalScenario();
        WriteScenario(scenarioPath, scenario);

        using var client = CreateFakeClient(scenarioPath, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();
        True(await PrepareDirtyPreviewAsync(vm), "save-success preview");
        True(vm.AcknowledgePreviewWarnings(), "save-success review");
        True(vm.CanSave, "save-success ready");

        ApplySavedRevision(scenario, new string('1', 64));
        WriteScenario(scenarioPath, scenario);

        True(await vm.SaveAsync(), "save succeeds and reloads");
        True(vm.HasSaveResult, "save result retained");
        Equal(new string('1', 64), vm.SaveResult!.NewSha256, "save returns the confirmed revision");
        True(vm.SaveResult.Changed, "save reports changed");
        True(!vm.IsDraftDirty, "save clears dirty state after reload");
        True(!vm.HasSaveError, "save has no error");
        True(vm.SaveStatusText.Contains("Saved", StringComparison.Ordinal), "save status confirms persistence");
        True(vm.DetailRows.Any(row => row.Label == "Saved revision"), "details include the saved revision");
        True(vm.LastSaveMs > 0, "save latency recorded");
    }

    private static async Task ViewModelSaveRefusal()
    {
        var scenario = NormalScenario();
        scenario["saveError"] = Error("external-change", "The canonical configuration changed.");
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();
        True(await PrepareDirtyPreviewAsync(vm), "refusal preview");
        True(vm.AcknowledgePreviewWarnings(), "refusal review");
        True(await vm.SaveAsync() == false, "save refusal returns false");
        True(vm.HasSaveError, "save refusal is displayed");
        True(vm.SaveErrorText.Contains("external-change", StringComparison.Ordinal), "save refusal carries the code");
        True(vm.HasDraftConflict, "external-change save refusal blocks the draft");
        True(vm.IsDraftDirty, "save refusal preserves the draft");
        True(!vm.CanSave, "refused save cannot be retried without resolving the conflict");
    }

    private static async Task ViewModelSaveUncertain()
    {
        var scenarioPath = NewPath("save-uncertain-scenario.json");
        var countPath = NewPath("save-uncertain-count.txt");
        var scenario = NormalScenario();
        scenario["saveMode"] = "timeout";
        scenario["saveCountPath"] = countPath;
        WriteScenario(scenarioPath, scenario);

        using var client = CreateFakeClient(scenarioPath, TimeSpan.FromSeconds(10), TimeSpan.FromMilliseconds(400));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();
        True(await PrepareDirtyPreviewAsync(vm), "uncertain preview");
        True(vm.AcknowledgePreviewWarnings(), "uncertain review");
        True(await vm.SaveAsync() == false, "uncertain save returns false");
        True(vm.SaveOutcomeUncertain, "save outcome is flagged uncertain");
        True(vm.SaveErrorText.Contains("timeout", StringComparison.OrdinalIgnoreCase), "uncertain save reports the transport failure");
        True(vm.SaveObservedRevisionText.Contains(Sha, StringComparison.Ordinal), "uncertain save reports the observed base revision");
        Equal("1", File.ReadAllText(countPath).Trim(), "uncertain save is not automatically retried");
        True(vm.IsDraftDirty, "uncertain save preserves the draft");
        True(!vm.CanSave, "uncertain save blocks another submission");
    }

    private static async Task ViewModelSaveBackendExit()
    {
        var scenarioPath = NewPath("save-exit-scenario.json");
        var countPath = NewPath("save-exit-count.txt");
        var scenario = NormalScenario();
        scenario["saveMode"] = "exit";
        scenario["saveCountPath"] = countPath;
        WriteScenario(scenarioPath, scenario);

        using var client = CreateFakeClient(scenarioPath, TimeSpan.FromSeconds(10));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();
        True(await PrepareDirtyPreviewAsync(vm), "exit preview");
        True(vm.AcknowledgePreviewWarnings(), "exit review");
        True(await vm.SaveAsync() == false, "backend exit save returns false");
        True(vm.SaveOutcomeUncertain, "backend exit save is uncertain");
        True(vm.SaveErrorText.Contains("backend-exited", StringComparison.Ordinal), "backend exit is identified");
        Equal("1", File.ReadAllText(countPath).Trim(), "backend exit save is not replayed");
        True(vm.IsDraftDirty, "backend exit preserves the draft");
    }

    private static async Task ViewModelSaveMalformed()
    {
        var scenarioPath = NewPath("save-malformed-scenario.json");
        var countPath = NewPath("save-malformed-count.txt");
        var scenario = NormalScenario();
        scenario["saveMode"] = "malformed";
        scenario["saveCountPath"] = countPath;
        WriteScenario(scenarioPath, scenario);

        using var client = CreateFakeClient(scenarioPath, TimeSpan.FromSeconds(10));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();
        True(await vm.PreviewAsync(), "malformed preview");
        True(vm.AcknowledgePreviewWarnings(), "malformed review");
        True(await vm.SaveAsync() == false, "malformed save returns false");
        True(vm.SaveOutcomeUncertain, "malformed save is uncertain");
        True(vm.SaveErrorText.Contains("protocol-error", StringComparison.Ordinal), "malformed save is identified");
        Equal("1", File.ReadAllText(countPath).Trim(), "malformed save is not replayed");
    }

    private static async Task ViewModelSaveNoOp()
    {
        var scenario = NormalScenario();
        scenario["save"] = SaveResult(false);
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();
        True(await vm.PreviewAsync(), "no-op save preview");
        True(vm.AcknowledgePreviewWarnings(), "no-op save review");
        True(await vm.SaveAsync(), "no-op save succeeds");
        True(vm.HasSaveResult, "no-op save result retained");
        True(!vm.SaveResult!.Changed, "no-op save reports unchanged");
        True(vm.SaveStatusText.Contains("No changes", StringComparison.OrdinalIgnoreCase), "no-op save status");
        True(!vm.IsDraftDirty, "no-op save reloads a clean draft");
    }

    private static async Task<bool> PrepareDirtyPreviewAsync(EditorViewModel vm)
    {
        var fallback = vm.Items.First(item => item.Item.ItemId == "fallback");
        vm.SelectItem(fallback);
        vm.SelectScope(vm.GeometryScopes.First(scope => scope.Kind == GeometryScopeKind.AbsoluteFallback));

        if (!await vm.ApplyGeometryAsync("-1900", "0", "960", "1080"))
        {
            return false;
        }

        return await vm.PreviewAsync();
    }

    private static void ApplySavedRevision(Dictionary<string, object?> scenario, string newSha)
    {
        var inspect = (Dictionary<string, object?>)scenario["inspect"]!;
        ((Dictionary<string, object?>)inspect["config"]!)["sha256"] = newSha;
        var read = (Dictionary<string, object?>)scenario["readConfig"]!;
        read["sha256"] = newSha;
        var projects = (Dictionary<string, object?>)scenario["projects"]!;
        foreach (var projection in projects.Values.OfType<Dictionary<string, object?>>())
        {
            projection["configRevision"] = newSha;
        }
    }

    private static async Task ViewModelRevisionConflict()
    {
        var scenarioPath = NewPath("revision-conflict-scenario.json");
        WriteScenario(scenarioPath, NormalScenario());

        using var client = CreateFakeClient(scenarioPath, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        var fallback = vm.Items.First(item => item.Item.ItemId == "fallback");
        vm.SelectItem(fallback);
        vm.SelectScope(vm.GeometryScopes.First(scope => scope.Kind == GeometryScopeKind.AbsoluteFallback));
        True(await vm.ApplyGeometryAsync("-1900", "10", "900", 1000.ToString()), "baseline edit applied");
        True(vm.IsDraftDirty, "draft dirty before conflict");

        var scenario = NormalScenario();
        var inspect = (Dictionary<string, object?>)scenario["inspect"]!;
        var config = (Dictionary<string, object?>)inspect["config"]!;
        config["sha256"] = new string('c', 64);
        WriteScenario(scenarioPath, scenario);

        await vm.RefreshAsync();
        True(vm.HasDraftConflict, "revision conflict detected");
        True(vm.DraftConflictText.StartsWith("external-change", StringComparison.Ordinal), "conflict text names external-change");
        True(vm.IsDraftDirty, "draft preserved across conflict");
        Equal(3, vm.Items.Count, "view preserved across conflict");
        Equal(new RectInfo(-1900, 10, 900, 1000), vm.Draft!.GetAbsoluteLayout("fallback"), "draft geometry preserved");

        var setBefore = vm.SelectedSet?.Info.Id;
        await vm.SelectSetAsync(vm.Sets.First(set => set.Info.Id == "secondary"));
        Equal(setBefore, vm.SelectedSet?.Info.Id, "dirty draft blocks set switch");
    }

    private static async Task ViewModelTopologyConflict()
    {
        var scenarioPath = NewPath("topology-conflict-scenario.json");
        WriteScenario(scenarioPath, NormalScenario());

        using var client = CreateFakeClient(scenarioPath, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        var relative = vm.Items.First(item => item.Item.ItemId == "relative");
        vm.SelectItem(relative);
        True(await vm.ApplyGeometryAsync("10", "0", "900", "700"), "first relative edit");
        var rectAfterFirst = vm.Draft!.GetRelativeRect("relative");

        var scenario = NormalScenario();
        var inspect = (Dictionary<string, object?>)scenario["inspect"]!;
        var topology = (Dictionary<string, object?>)inspect["topology"]!;
        topology["fingerprint"] = new string('A', 64);
        WriteScenario(scenarioPath, scenario);

        var applied = await vm.ApplyGeometryAsync("20", "0", "900", "700");
        True(!applied, "topology drift blocks relative commit");
        True(vm.HasDraftConflict, "topology conflict detected");
        True(vm.DraftConflictText.Contains("topology-changed", StringComparison.Ordinal), "conflict text names topology-changed");
        Equal(rectAfterFirst, vm.Draft.GetRelativeRect("relative"), "relative draft unchanged after refusal");
        True(!vm.CanEditSelectedScope, "relative scope blocked after topology drift");
    }

    private static async Task ViewModelDiscard()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        vm.SelectItem(vm.Items.First(item => item.Item.ItemId == "fallback"));
        vm.SelectScope(vm.GeometryScopes.First(scope => scope.Kind == GeometryScopeKind.AbsoluteFallback));
        True(await vm.ApplyGeometryAsync("-1800", "0", "900", "1000"), "discard setup edit");
        True(vm.IsDraftDirty, "discard setup dirty");

        await vm.DiscardDraftAsync(reload: false);
        True(!vm.IsDraftDirty, "discard clears dirty flag");
        Equal(0, vm.DraftPreviewRects.Count, "discard clears previews");
        Equal(new RectInfo(-1920, 0, 960, 1080), vm.Draft!.GetAbsoluteLayout("fallback"), "discard restores baseline");
        True(vm.DraftValidationText.Contains("not run", StringComparison.Ordinal), "discard clears validation state");

        True(await vm.ApplyGeometryAsync("-1800", "0", "900", "1000"), "reload discard setup edit");
        await vm.DiscardDraftAndReloadAsync();
        True(!vm.IsDraftDirty, "discard and reload clean");
        Equal(3, vm.Items.Count, "discard and reload keeps items");
    }

    private static async Task RealBackendValidateConvert()
    {
        var configPath = NewPath("real-validate-config.json");
        File.WriteAllText(
            configPath,
            JsonSerializer.Serialize(RealConfig()),
            new System.Text.UTF8Encoding(false));
        var before = Hash(configPath);
        var canonical = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            ".config",
            "devws",
            "workspace.json");
        var canonicalBefore = File.Exists(canonical) ? Hash(canonical) : null;

        var options = new BackendLaunchOptions(
            _pwsh,
            _realBackend,
            configPath,
            TimeSpan.FromSeconds(20),
            TimeSpan.FromSeconds(30));
        using var client = new BackendClient(options);
        var hello = await client.ConnectAsync();
        True(hello.SupportedOps.Contains("validate"), "real backend advertises validate");
        True(hello.SupportedOps.Contains("convert"), "real backend advertises convert");
        True(hello.SupportedOps.Contains("save"), "real backend advertises save");
        True(hello.SupportedOps.Contains("preview"), "real backend advertises preview");

        var inspectResponse = await client.SendAsync("inspect");
        var inspect = InspectInfo.Parse(inspectResponse.Result);
        var read = await client.SendAsync(
            "read-config",
            new Dictionary<string, object?> { ["expectedSha256"] = before });
        var document = JsonText.Object(read.Result, "document");

        var validResponse = await client.SendAsync(
            "validate",
            new Dictionary<string, object?> { ["draft"] = document });
        var valid = DraftValidationResult.Parse(validResponse.Result);
        True(valid.Valid, "real backend accepts the canonical draft");
        Equal(0, valid.Errors.Count, "valid draft has no errors");

        var invalidRoot = JsonNode.Parse(document.GetRawText())!.AsObject();
        var invalidWindows = (JsonArray)((JsonObject)((JsonArray)invalidRoot["sets"]!)[0]!)["windows"]!;
        ((JsonObject)invalidWindows[0]!)["layout"]!["w"] = -5;
        var invalidResponse = await client.SendAsync(
            "validate",
            new Dictionary<string, object?> { ["draft"] = invalidRoot });
        var invalid = DraftValidationResult.Parse(invalidResponse.Result);
        True(!invalid.Valid, "real backend rejects negative width");
        True(invalid.Errors.Count >= 1, "real backend returns canonical error");
        True(invalid.Errors[0].Message.Contains("layout.w", StringComparison.Ordinal), "canonical layout.w message");
        Equal("main", invalid.Errors[0].SetId, "canonical set context");
        Equal("demo-terminal", invalid.Errors[0].ItemId, "canonical item context");

        if (inspect.Topology.Available && inspect.Topology.Monitors.Count > 0)
        {
        var monitor = inspect.Topology.Monitors.FirstOrDefault(item => item.Primary)
                      ?? inspect.Topology.Monitors[0];
        var anchor = new Dictionary<string, object?> { ["identity"] = monitor.Identity };
        var rect = monitor.WorkRect;
        var convertResponse = await client.SendAsync(
            "convert",
            new Dictionary<string, object?>
            {
                ["rect"] = new Dictionary<string, object?>
                {
                    ["x"] = rect.X,
                    ["y"] = rect.Y,
                    ["w"] = rect.W,
                    ["h"] = rect.H
                },
                ["anchor"] = anchor,
                ["basis"] = "workArea",
                ["topologyFingerprint"] = inspect.Topology.Fingerprint
            });
        var converted = RelativeConversionResult.Parse(convertResponse.Result);
        Equal(monitor.Identity, converted.Identity, "convert anchor identity");
        Close(0.0, converted.Normalized.X, 0.000001, "convert normalized x");
        Close(0.0, converted.Normalized.Y, 0.000001, "convert normalized y");
        Close(1.0, converted.Normalized.W, 0.000001, "convert normalized w");
        Close(1.0, converted.Normalized.H, 0.000001, "convert normalized h");
        Equal(rect, converted.RoundTripRect, "convert round-trip rect");
        True(converted.Reachable, "convert reachability");
        Equal(converted.Identity, monitor.Identity, "monitor identity matches");

        var selectedResponse = await client.SendAsync(
            "convert",
            new Dictionary<string, object?>
            {
                ["rect"] = new Dictionary<string, object?>
                {
                    ["x"] = rect.X,
                    ["y"] = rect.Y,
                    ["w"] = rect.W,
                    ["h"] = rect.H
                },
                ["selectAnchor"] = true,
                ["basis"] = "workArea",
                ["topologyFingerprint"] = inspect.Topology.Fingerprint
            });
        var selected = RelativeConversionResult.Parse(selectedResponse.Result);
        Equal(monitor.Identity, selected.Identity, "selectAnchor chooses the visible monitor");

        var invalidRectError = await CatchAsync(() => client.SendAsync(
            "convert",
            new Dictionary<string, object?>
            {
                ["rect"] = new Dictionary<string, object?> { ["x"] = 0, ["y"] = 0, ["w"] = 0, ["h"] = 10 },
                ["anchor"] = anchor,
                ["basis"] = "workArea"
            }));
        Equal("invalid-rect", invalidRectError.Code, "convert invalid-rect refusal");

        var missingAnchorError = await CatchAsync(() => client.SendAsync(
            "convert",
            new Dictionary<string, object?>
            {
                ["rect"] = new Dictionary<string, object?>
                {
                    ["x"] = rect.X,
                    ["y"] = rect.Y,
                    ["w"] = rect.W,
                    ["h"] = rect.H
                },
                ["anchor"] = new Dictionary<string, object?> { ["identity"] = "path:DEVWS-TEST/MISSING" },
                ["basis"] = "workArea"
            }));
        Equal("anchor-missing", missingAnchorError.Code, "convert missing anchor refusal");

        var fingerprintError = await CatchAsync(() => client.SendAsync(
            "convert",
            new Dictionary<string, object?>
            {
                ["rect"] = new Dictionary<string, object?>
                {
                    ["x"] = rect.X,
                    ["y"] = rect.Y,
                    ["w"] = rect.W,
                    ["h"] = rect.H
                },
                ["anchor"] = anchor,
                ["basis"] = "workArea",
                ["topologyFingerprint"] = new string('A', 64)
            }));
        Equal("topology-changed", fingerprintError.Code, "convert fingerprint refusal");
        }
        else
        {
            Console.WriteLine("INFO convert tests skipped: host topology unavailable");
        }

        var saveError = await CatchAsync(() => client.SendAsync("save"));
        Equal("request-invalid", saveError.Code, "save requires draft and baseSha256");

        client.Dispose();
        Equal(before, Hash(configPath), "validate/convert left the real config unchanged");
        if (canonicalBefore is not null)
        {
            Equal(canonicalBefore, Hash(canonical), "validate/convert left the canonical config unchanged");
        }
        True(client.HasExited, "validate/convert backend exited");
    }


    private static async Task ViewModelLoadAndSelection()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");

        await vm.LoadAsync();
        True(!vm.HasError, "no load error");
        Equal(2, vm.Sets.Count, "set count");
        Equal("main", vm.SelectedSet?.Info.Id, "default set");
        Equal(2, vm.Monitors.Count, "monitor count");
        Equal(3, vm.Items.Count, "item count");
        True(vm.Warnings.Count >= 1, "warning count");
        Equal<int?>(-1920, vm.VirtualScreenRect?.X, "negative virtual origin");
        Equal(-1920, vm.Items.First(item => item.Item.ItemId == "fallback").Item.Rect!.X, "negative item origin");
        True(vm.DetailRows.Any(row => row.Label == "Placement source"), "details include source");
        True(vm.DetailRows.Any(row => row.Label == "Fallback used"), "details include fallback");
        Equal("profile", vm.DetailRows.First(row => row.Label == "Placement source").Value, "profile source detail");
        True(vm.DetailRows.First(row => row.Label == "Set profile").Value.Contains("matched", StringComparison.Ordinal), "set profile match detail");
        True(vm.DetailRows.First(row => row.Label == "Profile").Value.Contains("docked", StringComparison.Ordinal), "profile id detail");

        var relative = vm.Items.First(item => item.Item.ItemId == "relative");
        vm.SelectItem(relative);
        Equal("relative", vm.DetailRows.First(row => row.Label == "Placement source").Value, "relative source detail");
        True(vm.DetailRows.First(row => row.Label == "Relative anchor").Value.Contains("resolved", StringComparison.Ordinal), "relative status detail");
        True(vm.DetailRows.First(row => row.Label == "Relative rect").Value.Contains("1280x1400", StringComparison.Ordinal), "relative rect detail");

        var fallback = vm.Items.First(item => item.Item.ItemId == "fallback");
        vm.SelectItem(fallback);
        True(vm.ItemWarnings.Count >= 1, "selected item warning");

        var secondary = vm.Sets.First(set => set.Info.Id == "secondary");
        await vm.SelectSetAsync(secondary);
        Equal(0, vm.Items.Count, "empty set item count");
        True(vm.SelectedItem is null, "empty set selection");
        True(vm.DetailRows.Any(row => row.Value.Contains("No item selected", StringComparison.Ordinal)), "empty details");

        await vm.SelectSetAsync(vm.Sets.First(set => set.Info.Id == "main"));
        await vm.RefreshAsync();
        Equal(3, vm.Items.Count, "refresh item count");
        vm.Dispose();
        True(vm.BackendExited, "view model backend exited");
    }

    private static async Task ViewModelTerminalTabs()
    {
        var scenario = NormalScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        var profile = vm.Items.First(item => item.Item.ItemId == "profile");
        vm.SelectItem(profile);
        True(vm.HasTerminalTabs, "terminal inspector has an editor");
        var editor = vm.TerminalTabs!;
        Equal(1, editor.Tabs.Count, "terminal starts with one tab");
        Equal(@"C:\Windows", editor.WorkingDirectory, "terminal inspector working directory");

        editor.WorkingDirectory = @"C:\Windows\System32";
        var shell = editor.AddShellTab();
        var openCode = editor.AddTab("opencode", "--flag \"two words\"", @"C:\Temp");
        editor.ActiveTab = openCode;
        Equal(3, editor.Tabs.Count, "tabs added in the inspector");
        True(vm.IsDraftDirty, "inspector edit marks the draft dirty");

        var state = vm.Draft!.GetTerminalTabs("profile")!;
        Equal(@"C:\Windows\System32", state.WorkingDirectory, "draft working directory updated");
        Equal(3, state.Tabs.Count, "draft tab count updated");
        Equal(2, state.ActiveTabIndex, "draft active tab updated");
        Equal("opencode", state.Tabs[2].Command, "draft tab command updated");
        Equal("two words", state.Tabs[2].Args[1], "draft tab argument updated");
        Equal(@"C:\Temp", state.Tabs[2].PathOverride, "draft tab path updated");
        Equal("", state.Tabs[1].Command, "shell tab stays command-free");

        var relative = vm.Items.First(item => item.Item.ItemId == "relative");
        vm.SelectItem(relative);
        True(vm.HasTerminalTabs, "second terminal has an editor");
        True(!ReferenceEquals(editor, vm.TerminalTabs), "selection swaps the inspector editor");
        Equal(1, vm.TerminalTabs!.Tabs.Count, "second terminal tab count");

        vm.SelectItem(profile);
        Equal(3, vm.TerminalTabs!.Tabs.Count, "returning keeps inspector tabs");
        Equal(2, vm.TerminalTabs!.ActiveTabIndex, "returning keeps the active tab");

        await vm.RevertSelectedAsync();
        Equal(1, vm.TerminalTabs!.Tabs.Count, "revert restores inspector tabs");
        Equal(@"C:\Windows", vm.TerminalTabs!.WorkingDirectory, "revert restores inspector directory");
        True(!vm.IsDraftDirty, "revert clears the draft");
        vm.Dispose();
    }

    private static async Task ViewModelExternalSessionProjection()
    {
        var scenario = ExternalSessionScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        True(!vm.HasError, "external-session projection loads");
        var browser = vm.Items.First(item => item.Item.ItemId == "browser");
        Equal("externalSession", browser.Item.WindowHandling, "window handling is projected");
        True(browser.Item.GeometryControlledByApp, "group geometry is application-controlled");
        True(!browser.Item.EditableGeometry, "group geometry is not editable");
        True(browser.Item.Rect is null, "no fabricated effective rectangle");
        True(browser.Item.OperationalRect is null, "operational rectangle is absent");
        True(browser.Item.FallbackRect is not null, "fallback compatibility geometry is preserved");
        True(browser.Item.ProfileEntry is not null, "profile compatibility geometry is preserved");
        True(browser.Item.RelativeLayout is not null, "relative compatibility geometry is preserved");
        True(browser.Display.Contains("external session", StringComparison.Ordinal), "item list labels the group");
        True(browser.Item.GeometryNote?.Contains("controlled by the application", StringComparison.Ordinal) == true, "projection carries the explanation");

        var terminal = vm.Items.First(item => item.Item.ItemId == "term");
        True(!terminal.Item.GeometryControlledByApp, "terminal remains DevWS-managed");
        True(terminal.Item.Rect is not null, "terminal keeps its effective rectangle");
    }

    private static async Task ExternalSessionGeometryPaths()
    {
        var scenario = ExternalSessionScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        var browser = vm.Items.First(item => item.Item.ItemId == "browser");
        vm.SelectItem(browser);
        var draft = vm.Draft!;
        var baselineFallback = draft.GetAbsoluteLayout("browser");
        var baselineProfile = draft.GetProfileEntry("browser", "docked");
        var baselineRelative = draft.GetRelativeRect("browser");

        True(vm.IsExternalSessionSelected, "group selection is explicit");
        True(!vm.CanEditGeometry, "numeric/canvas editing disabled");
        True(!vm.CanEditSelectedScope, "selected scope editing disabled");
        True(!vm.CanConvertToRelative, "relative conversion disabled");
        True(!vm.CanConvertToAbsolute, "absolute conversion disabled");
        Equal(0, vm.GeometryScopes.Count, "no editable geometry scopes");
        True(vm.ScopeDescription.Contains("controlled by the application", StringComparison.Ordinal), "scope text explains the policy");
        True(vm.GeometryPolicyText.Contains("Geometry editing is unavailable", StringComparison.Ordinal), "policy text is explicit");
        Equal("", vm.EditX, "X field is blank");
        Equal("", vm.EditY, "Y field is blank");
        Equal("", vm.EditW, "W field is blank");
        Equal("", vm.EditH, "H field is blank");
        True(vm.GetScopeEditableRect() is null, "no editable rectangle");

        True(!await vm.ApplyGeometryAsync("1", "2", "300", "200"), "numeric apply is refused");
        True(vm.HasEditError, "numeric refusal has a diagnostic");
        True(!await vm.CommitCanvasRectAsync(new RectInfo(1, 2, 300, 200)), "canvas commit is refused");
        await vm.ConvertToRelativeAsync();
        True(vm.HasEditError, "relative conversion is refused");
        await vm.ConvertToAbsoluteAsync();
        True(vm.HasEditError, "absolute conversion is refused");
        True(!draft.IsDirty, "refused UI paths leave the draft clean");

        var absoluteError = CatchEditor(() => draft.SetAbsoluteLayout("browser", new RectInfo(1, 2, 300, 200)));
        Equal("external-session-geometry", absoluteError.Code, "absolute fallback mutation is refused locally");
        var profileError = CatchEditor(() => draft.SetProfileEntry("browser", "docked", new RectInfo(3, 4, 500, 400)));
        Equal("external-session-geometry", profileError.Code, "profile entry mutation is refused locally");
        var relativeError = CatchEditor(() => draft.SetRelativeRect("browser", new RelativeRectValues(0.1, 0.1, 0.2, 0.2)));
        Equal("external-session-geometry", relativeError.Code, "relative rectangle mutation is refused locally");
        var modeError = CatchEditor(() => draft.SetRelativeMode("browser", "path:TEST/RIGHT", null, "workArea", new RelativeRectValues(0.1, 0.1, 0.2, 0.2)));
        Equal("external-session-geometry", modeError.Code, "relative mode conversion is refused locally");
        var absoluteModeError = CatchEditor(() => draft.SetAbsoluteMode("browser", new RectInfo(5, 6, 700, 600)));
        Equal("external-session-geometry", absoluteModeError.Code, "absolute mode conversion is refused locally");

        Equal(baselineFallback, draft.GetAbsoluteLayout("browser"), "fallback compatibility geometry unchanged");
        Equal(baselineProfile, draft.GetProfileEntry("browser", "docked"), "profile compatibility geometry unchanged");
        Equal(baselineRelative, draft.GetRelativeRect("browser"), "relative compatibility geometry unchanged");

        var terminal = vm.Items.First(item => item.Item.ItemId == "term");
        vm.SelectItem(terminal);
        True(vm.CanEditGeometry, "ordinary terminal remains editable");
        True(vm.GeometryScopes.Count > 0, "ordinary terminal keeps geometry scopes");
        True(await vm.ApplyGeometryAsync("-90", "30", "800", "600"), "ordinary terminal edit succeeds");
        True(vm.IsDraftDirty, "ordinary terminal edit marks the draft dirty");
        Equal(baselineFallback, vm.Draft!.GetAbsoluteLayout("browser"), "ordinary edit leaves group fallback untouched");

        var notes = vm.Items.First(item => item.Item.ItemId == "notes");
        vm.SelectItem(notes);
        True(vm.CanEditGeometry, "ordinary single-window app remains editable");
        True(await vm.ApplyGeometryAsync("120", "110", "500", "400"), "ordinary single-window app edit succeeds");
        Equal(baselineFallback, vm.Draft.GetAbsoluteLayout("browser"), "single-app edit leaves group fallback untouched");
    }

    private static Task CanvasExternalSession()
    {
        var canvas = new WorkspaceCanvas();
        var monitors = new[]
        {
            new MonitorInfo
            {
                Identity = "path:TEST/RIGHT",
                FriendlyName = "Right",
                Primary = true,
                MonitorRect = new RectInfo(0, 0, 2560, 1440),
                WorkRect = new RectInfo(0, 0, 2560, 1400)
            }
        };
        var items = new[]
        {
            new ProjectedItem
            {
                ItemId = "term",
                Type = "terminal",
                Enabled = true,
                WindowHandling = "single",
                LayoutMode = "absolute",
                Rect = new RectInfo(100, 100, 500, 400),
                Source = "fallback",
                PlacementStatus = "fallback"
            },
            new ProjectedItem
            {
                ItemId = "browser",
                Type = "app",
                Enabled = true,
                WindowHandling = "externalSession",
                GeometryControlledByApp = true,
                EditableGeometry = false,
                GeometryNote = "External session — window positions are controlled by the application.",
                LayoutMode = "external",
                Rect = null,
                FallbackRect = new RectInfo(700, 0, 600, 500),
                Source = "external-session",
                PlacementStatus = "external-session"
            }
        };

        canvas.SetData(monitors, items, new RectInfo(0, 0, 2560, 1440), null);
        canvas.Measure(new Size(1000, 700));
        canvas.Arrange(new Rect(0, 0, 1000, 700));
        canvas.Fit();

        canvas.SelectItem(1);
        Equal(1, canvas.SelectedItemIndex, "group remains selectable");
        True(canvas.GetSelectedDisplayRect() is null, "group has no draggable rectangle");
        True(canvas.SelectionAutomationText.Contains("controlled by the application", StringComparison.Ordinal), "canvas accessibility explains the group");
        True(canvas.SelectionAutomationText.Contains("geometry editing is unavailable", StringComparison.Ordinal), "canvas accessibility states editing is unavailable");

        canvas.SetDraftRects(new Dictionary<string, RectInfo>(StringComparer.Ordinal)
        {
            ["browser"] = new RectInfo(700, 0, 600, 500)
        });
        Equal(1, canvas.SelectedItemIndex, "draft overlay cannot select the group");
        True(canvas.GetSelectedDisplayRect() is null, "draft overlay cannot create a group rectangle");

        var browserHit = (int)InvokePrivate(canvas, "HitTestItem", canvas.Transform.WorldToScreen(new Point(800, 200)))!;
        Equal(-1, browserHit, "group is excluded from canvas hit-testing");
        var terminalHit = (int)InvokePrivate(canvas, "HitTestItem", canvas.Transform.WorldToScreen(new Point(200, 200)))!;
        Equal(0, terminalHit, "ordinary item remains hit-testable");
        return Task.CompletedTask;
    }

    private static async Task ExternalSessionAccessibility()
    {
        var scenario = ExternalSessionScenario();
        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        var browser = vm.Items.First(item => item.Item.ItemId == "browser");
        vm.SelectItem(browser);

        True(browser.Display.Contains("external session", StringComparison.Ordinal), "item display names the external session");
        True(vm.GeometryPolicyText.Contains("positions are controlled by the application", StringComparison.Ordinal), "policy text names the controlling application");
        True(vm.GeometryPolicyText.Contains("Geometry editing is unavailable", StringComparison.Ordinal), "policy text names the disabled action");
        Equal("external session", vm.DetailRows.First(row => row.Label == "Layout mode").Value, "details label the mode");
        Equal("application", vm.DetailRows.First(row => row.Label == "Geometry owner").Value, "details name the owner");
        Equal("unavailable (application-controlled)", vm.DetailRows.First(row => row.Label == "Geometry editing").Value, "details state editing is unavailable");
        True(vm.DetailRows.First(row => row.Label == "External session").Value.Contains("controlled by the application", StringComparison.Ordinal), "details carry the explanation");
    }

    private static Dictionary<string, object?> ExternalSessionScenario()
    {
        var scenario = NormalScenario();
        var projects = (Dictionary<string, object?>)scenario["projects"]!;
        var main = (Dictionary<string, object?>)projects["main"]!;
        var set = (Dictionary<string, object?>)main["set"]!;
        var relativeLayout = new Dictionary<string, object?>
        {
            ["monitor"] = new Dictionary<string, object?> { ["identity"] = "path:TEST/RIGHT" },
            ["basis"] = "workArea",
            ["rect"] = new Dictionary<string, object?> { ["x"] = 0.1, ["y"] = 0.1, ["w"] = 0.4, ["h"] = 0.4 }
        };

        set["items"] = new object?[]
        {
            Item("term", "terminal", "fallback", Rect(-100, 20, 800, 600), "fallback", "absolute"),
            Item("notes", "app", "fallback", Rect(100, 100, 500, 400), "fallback", "absolute"),
            Item(
                "browser",
                "app",
                "external-session",
                null,
                "external-session",
                "external",
                profileId: "docked",
                profileEntry: Rect(900, 0, 600, 500),
                fallbackRect: Rect(700, 0, 300, 400),
                applyGeometry: false,
                reachable: null,
                windowHandling: "externalSession",
                geometryNote: "External session — window positions are controlled by the application.",
                relativeCompatibility: true)
        };

        var browserItem = (Dictionary<string, object?>)((object?[])set["items"]!)[2]!;
        browserItem["relativeLayout"] = relativeLayout;
        ((Dictionary<string, object?>)browserItem["compatibilityGeometry"]!)["relativeLayout"] = relativeLayout;

        var readConfig = (Dictionary<string, object?>)scenario["readConfig"]!;
        var document = (Dictionary<string, object?>)readConfig["document"]!;
        var documentSets = (object?[])document["sets"]!;
        var documentMain = (Dictionary<string, object?>)documentSets[0]!;

        documentMain["windows"] = new object?[]
        {
            new Dictionary<string, object?>
            {
                ["id"] = "term",
                ["type"] = "terminal",
                ["enabled"] = true,
                ["windowId"] = "DEVWS-R2C3-TERM",
                ["path"] = @"C:\Windows",
                ["elevated"] = true,
                ["tabs"] = new object?[]
                {
                    new Dictionary<string, object?> { ["command"] = null, ["args"] = Array.Empty<object?>() }
                },
                ["activeTab"] = 0,
                ["layout"] = Rect(-100, 20, 800, 600)
            },
            new Dictionary<string, object?>
            {
                ["id"] = "notes",
                ["type"] = "app",
                ["enabled"] = true,
                ["match"] = new Dictionary<string, object?> { ["kind"] = "exe", ["value"] = "notes.exe" },
                ["launch"] = new Dictionary<string, object?>
                {
                    ["kind"] = "exe",
                    ["value"] = @"C:\Windows\System32\notepad.exe",
                    ["args"] = Array.Empty<object?>()
                },
                ["instanceMode"] = "dedicated",
                ["layout"] = Rect(100, 100, 500, 400)
            },
            new Dictionary<string, object?>
            {
                ["id"] = "browser",
                ["type"] = "app",
                ["enabled"] = true,
                ["match"] = new Dictionary<string, object?> { ["kind"] = "exe", ["value"] = "firefox.exe" },
                ["launch"] = new Dictionary<string, object?>
                {
                    ["kind"] = "exe",
                    ["value"] = @"C:\Program Files\Mozilla Firefox\firefox.exe",
                    ["args"] = Array.Empty<object?>()
                },
                ["instanceMode"] = "shared",
                ["windowHandling"] = "externalSession",
                ["layoutMode"] = "relative",
                ["layoutRelative"] = relativeLayout,
                ["layout"] = Rect(700, 0, 300, 400)
            }
        };

        documentMain["layoutProfiles"] = new object?[]
        {
            new Dictionary<string, object?>
            {
                ["id"] = "docked",
                ["match"] = new Dictionary<string, object?>
                {
                    ["mode"] = "exact",
                    ["monitors"] = new object?[]
                    {
                        "path:TEST/LEFT@-1920,0,1920x1080",
                        "path:TEST/RIGHT@0,0,2560x1440"
                    }
                },
                ["layouts"] = new Dictionary<string, object?>
                {
                    ["browser"] = Rect(900, 0, 600, 500),
                    ["term"] = Rect(-90, 30, 800, 600)
                }
            }
        };

        return scenario;
    }

    private static object? InvokePrivate(object target, string methodName, params object?[] args)
    {
        var method = target.GetType().GetMethod(
            methodName,
            System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic);
        True(method is not null, $"private method {methodName} exists");
        return method!.Invoke(target, args);
    }

    private static async Task ViewModelRevisionMismatch()
    {
        var scenario = NormalScenario();
        var projects = (Dictionary<string, object?>)scenario["projects"]!;
        var main = (Dictionary<string, object?>)projects["main"]!;
        main["configRevision"] = new string('b', 64);

        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        True(vm.HasError, "revision mismatch error");
        Equal("external-change", vm.ErrorCode, "revision mismatch code");
        Equal(0, vm.Items.Count, "no mixed items");
        True(vm.RequiresRefresh, "refresh required");
    }

    private static async Task ViewModelMalformedConfigRecovery()
    {
        var scenarioPath = NewPath("recover-scenario.json");
        var scenario = NormalScenario();
        scenario["inspectError"] = Error("config-invalid", "Invalid workspace config.");
        WriteScenario(scenarioPath, scenario);

        using var client = CreateFakeClient(scenarioPath, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();
        True(vm.HasError, "malformed config error");
        Equal("config-invalid", vm.ErrorCode, "malformed config code");
        Equal(0, vm.Items.Count, "no items after malformed config");

        WriteScenario(scenarioPath, NormalScenario());
        await vm.RefreshAsync();
        True(!vm.HasError, "recovered after refresh");
        Equal(3, vm.Items.Count, "recovered item count");
    }

    private static async Task ViewModelPlacementStates()
    {
        var scenario = NormalScenario();
        var projects = (Dictionary<string, object?>)scenario["projects"]!;
        var main = (Dictionary<string, object?>)projects["main"]!;
        var set = (Dictionary<string, object?>)main["set"]!;
        set["items"] = new object?[]
        {
            Item(
                "ambiguous",
                "terminal",
                "fallback",
                Rect(10, 10, 400, 300),
                "anchor-ambiguous",
                "relative",
                relativeStatus: "anchor-ambiguous",
                relativeReason: "duplicate-identity",
                relativeMessage: "Multiple monitors share the relative identity.",
                fallbackUsed: true,
                fallbackReachable: true,
                applyGeometry: false),
            Item(
                "unreachable",
                "terminal",
                "fallback",
                Rect(500, 10, 400, 300),
                "fallback-unreachable",
                "absolute",
                fallbackReachable: false,
                applyGeometry: false,
                reachable: false)
        };
        scenario["warnings"] = new object?[]
        {
            Warning(
                "anchor-ambiguous|main|ambiguous|path:TEST/DUP",
                "anchor-ambiguous",
                "Multiple monitors share the relative identity.",
                "main",
                "ambiguous",
                "path:TEST/DUP"),
            Warning(
                "fallback-unreachable|main|unreachable|",
                "fallback-unreachable",
                "The absolute fallback is not reachable.",
                "main",
                "unreachable",
                "")
        };

        var readConfig = (Dictionary<string, object?>)scenario["readConfig"]!;
        var document = (Dictionary<string, object?>)readConfig["document"]!;
        var documentSets = (object?[])document["sets"]!;
        var documentMain = (Dictionary<string, object?>)documentSets[0]!;
        documentMain["windows"] = new object?[]
        {
            new Dictionary<string, object?>
            {
                ["id"] = "ambiguous",
                ["type"] = "terminal",
                ["layout"] = Rect(10, 10, 400, 300),
                ["layoutMode"] = "relative",
                ["layoutRelative"] = new Dictionary<string, object?>
                {
                    ["monitor"] = new Dictionary<string, object?> { ["identity"] = "path:TEST/DUP" },
                    ["basis"] = "workArea",
                    ["rect"] = new Dictionary<string, object?>
                    {
                        ["x"] = 0.0,
                        ["y"] = 0.0,
                        ["w"] = 0.4,
                        ["h"] = 0.4
                    }
                }
            },
            new Dictionary<string, object?>
            {
                ["id"] = "unreachable",
                ["type"] = "terminal",
                ["layout"] = Rect(500, 10, 400, 300)
            }
        };
        documentMain.Remove("layoutProfiles");

        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(2));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        await vm.LoadAsync();

        vm.SelectItem(vm.Items.First(item => item.Item.ItemId == "ambiguous"));
        True(vm.DetailRows.First(row => row.Label == "Relative anchor").Value.Contains("duplicate-identity", StringComparison.Ordinal), "ambiguous reason detail");
        True(vm.DetailRows.First(row => row.Label == "Apply geometry").Value == "no", "ambiguous apply state");
        True(vm.ItemWarnings.Any(warning => warning.Info.Code == "anchor-ambiguous"), "ambiguous warning visible");

        vm.SelectItem(vm.Items.First(item => item.Item.ItemId == "unreachable"));
        Equal("fallback", vm.DetailRows.First(row => row.Label == "Placement source").Value, "unreachable source");
        Equal("no", vm.DetailRows.First(row => row.Label == "Apply geometry").Value, "unreachable apply state");
        Equal("no", vm.DetailRows.First(row => row.Label == "Reachable").Value, "unreachable reachability");
        True(vm.ItemWarnings.Any(warning => warning.Info.Code == "fallback-unreachable"), "unreachable warning visible");
    }

    private static Task SourceBoundaries()
    {
        var repoRoot = FindRepoRoot();
        var guiRoot = Path.Combine(repoRoot, "src", "editor", "gui");
        var source = string.Join(
            "\n",
            Directory.GetFiles(guiRoot, "*.cs", SearchOption.AllDirectories)
                .Concat(Directory.GetFiles(guiRoot, "*.xaml", SearchOption.AllDirectories))
                .Where(path => !path.Contains($"{Path.DirectorySeparatorChar}bin{Path.DirectorySeparatorChar}", StringComparison.OrdinalIgnoreCase) &&
                               !path.Contains($"{Path.DirectorySeparatorChar}obj{Path.DirectorySeparatorChar}", StringComparison.OrdinalIgnoreCase))
                .Select(File.ReadAllText));

        foreach (var forbidden in new[]
        {
            "NamedPipeClientStream",
            "DevWorkspace-Elevated",
            "DevWS.Coordinator",
            "Invoke-DevWSWorkerRequest",
            "Start-Process",
            "SetWindowPos",
            "GetWindowRect",
            "Invoke-Expression",
            "System.Windows.Forms.Screen",
            "GetSystemMetrics",
            "GetDpiForMonitor",
            "-Command"
        })
        {
            True(!source.Contains(forbidden, StringComparison.Ordinal), $"forbidden source token: {forbidden}");
        }

        foreach (var forbiddenCall in new[]
        {
            "SendAsync(\"save\""
        })
        {
            True(!source.Contains(forbiddenCall, StringComparison.Ordinal), $"production GUI must not call {forbiddenCall}");
        }

        var canvasSource = File.ReadAllText(Path.Combine(guiRoot, "WorkspaceCanvas.cs"));
        True(!canvasSource.Contains("BackendClient", StringComparison.Ordinal), "canvas has no backend client");
        True(!canvasSource.Contains("SendAsync", StringComparison.Ordinal), "canvas never sends requests during drag/resize");
        True(source.Contains("\"validate\"", StringComparison.Ordinal), "session calls structural validate");
        True(source.Contains("\"convert\"", StringComparison.Ordinal), "session calls backend convert");
        True(source.Contains("\"preview\"", StringComparison.Ordinal), "session calls backend preview");
        True(source.Contains("SendSaveAsync", StringComparison.Ordinal), "session uses the non-retried save path");

        True(source.Contains("ArgumentList.Add(\"-File\")", StringComparison.Ordinal), "backend uses -File");
        True(source.Contains("-NoProfile", StringComparison.Ordinal), "backend uses -NoProfile");
        True(source.Contains("-NonInteractive", StringComparison.Ordinal), "backend uses -NonInteractive");
        return Task.CompletedTask;
    }

    private static async Task ViewModelLargeSet()
    {
        var scenario = NormalScenario();
        var largeItems = Enumerable.Range(0, 200)
            .Select(index => Item(
                $"item-{index:000}",
                "terminal",
                "fallback",
                new Dictionary<string, object?> { ["x"] = index * 4, ["y"] = 0, ["w"] = 100, ["h"] = 80 },
                "fallback",
                "absolute"))
            .ToArray();
        var main = (Dictionary<string, object?>)((Dictionary<string, object?>)scenario["projects"]!)["main"]!;
        var set = (Dictionary<string, object?>)main["set"]!;
        set["items"] = largeItems;

        var readConfig = (Dictionary<string, object?>)scenario["readConfig"]!;
        var document = (Dictionary<string, object?>)readConfig["document"]!;
        var documentSets = (object?[])document["sets"]!;
        var documentMain = (Dictionary<string, object?>)documentSets[0]!;
        documentMain["windows"] = Enumerable.Range(0, 200)
            .Select(index => (object?)new Dictionary<string, object?>
            {
                ["id"] = $"item-{index:000}",
                ["type"] = "terminal",
                ["enabled"] = true,
                ["layout"] = new Dictionary<string, object?> { ["x"] = index * 4, ["y"] = 0, ["w"] = 100, ["h"] = 80 }
            })
            .ToArray();

        using var client = CreateFakeClient(scenario, TimeSpan.FromSeconds(3));
        using var session = new EditorSession(client);
        using var vm = new EditorViewModel(session, false, "Medium");
        var watch = Stopwatch.StartNew();
        await vm.LoadAsync();
        watch.Stop();
        Equal(200, vm.Items.Count, "200 item count");
        vm.SelectItemAt(199);
        Equal<string?>("item-199", vm.SelectedItem?.Item.ItemId, "last item selection");
        True(vm.SelectedScope?.Kind == GeometryScopeKind.AbsoluteFallback, "large set defaults to absolute scope");
        True(await vm.ApplyGeometryAsync("900", "0", "100", "80"), "large set numeric edit");
        Equal(new RectInfo(900, 0, 100, 80), vm.Draft!.GetAbsoluteLayout("item-199"), "large set draft edit");
        Console.WriteLine($"INFO 200-item view-model load: {watch.Elapsed.TotalMilliseconds:0.0} ms, draft create: {vm.LastDraftCreateMs:0.0} ms, items update: {vm.LastItemsUpdateMs:0.0} ms, validate: {vm.LastValidateMs:0.0} ms");
    }

    private static Task CanvasNegativeOrigin()
    {
        var transform = new CanvasTransform();
        transform.Fit(new Rect(-1920, -1080, 4480, 2520), new Size(1000, 700), 20);
        Equal(-1920.0, transform.VirtualScreen.X, "negative X");
        Equal(-1080.0, transform.VirtualScreen.Y, "negative Y");
        True(transform.Zoom > 0, "positive zoom");

        var world = new Point(-1920, -1080);
        var screen = transform.WorldToScreen(world);
        var roundTrip = transform.ScreenToWorld(screen);
        Close(world.X, roundTrip.X, 0.0001, "X round trip");
        Close(world.Y, roundTrip.Y, 0.0001, "Y round trip");

        var before = transform.WorldToScreen(world);
        transform.ZoomAt(before, 1.5);
        var after = transform.WorldToScreen(world);
        Close(before.X, after.X, 0.0001, "zoom anchor X");
        Close(before.Y, after.Y, 0.0001, "zoom anchor Y");

        transform.PanBy(new Vector(10, -20));
        var panned = transform.WorldToScreen(world);
        Close(before.X + 10, panned.X, 0.0001, "pan X");
        Close(before.Y - 20, panned.Y, 0.0001, "pan Y");
        return Task.CompletedTask;
    }

    private static Task CanvasDataHandling()
    {
        var canvas = new WorkspaceCanvas();
        var monitors = new[]
        {
            new MonitorInfo
            {
                Identity = "path:TEST/LEFT",
                FriendlyName = "Left",
                MonitorRect = new RectInfo(-1920, 0, 1920, 1080),
                WorkRect = new RectInfo(-1920, 0, 1920, 1040)
            },
            new MonitorInfo
            {
                Identity = "path:TEST/RIGHT",
                FriendlyName = "Right",
                Primary = true,
                MonitorRect = new RectInfo(0, 0, 2560, 1440),
                WorkRect = new RectInfo(0, 0, 2560, 1400)
            }
        };
        var items = new[]
        {
            new ProjectedItem
            {
                ItemId = "negative",
                Type = "terminal",
                Enabled = true,
                LayoutMode = "absolute",
                Rect = new RectInfo(-100, 10, 800, 600),
                Source = "fallback",
                PlacementStatus = "fallback"
            },
            new ProjectedItem
            {
                ItemId = "relative",
                Type = "terminal",
                Enabled = true,
                LayoutMode = "relative",
                Rect = new RectInfo(100, 100, 500, 500),
                Source = "relative",
                PlacementStatus = "resolved"
            }
        };

        canvas.SetData(monitors, items, new RectInfo(-1920, 0, 4480, 1440), new HashSet<string> { "negative" });
        canvas.Measure(new Size(1000, 700));
        canvas.Arrange(new Rect(0, 0, 1000, 700));
        canvas.Fit();
        Equal(-1920.0, canvas.Transform.VirtualScreen.X, "canvas negative origin");
        canvas.SelectItem(1);
        Equal(1, canvas.SelectedItemIndex, "canvas item selection");
        canvas.SelectMonitor(0);
        Equal(0, canvas.SelectedMonitorIndex, "canvas monitor selection");

        canvas.SetData(Array.Empty<MonitorInfo>(), Array.Empty<ProjectedItem>(), null, null);
        canvas.Fit();
        Equal(-1, canvas.SelectedItemIndex, "empty canvas selection");
        return Task.CompletedTask;
    }

    private static BackendClient CreateFakeClient(Dictionary<string, object?> scenario, TimeSpan timeout)
    {
        var path = NewPath("scenario-" + Guid.NewGuid().ToString("N") + ".json");
        WriteScenario(path, scenario);
        return CreateFakeClient(path, timeout);
    }

    private static BackendClient CreateFakeClient(string scenarioPath, TimeSpan timeout, TimeSpan? saveTimeout = null)
    {
        var environment = new Dictionary<string, string?>
        {
            ["DEVWS_TEST_SCENARIO"] = scenarioPath
        };
        var options = new BackendLaunchOptions(
            _pwsh,
            _fakeBackend,
            null,
            timeout,
            saveTimeout ?? TimeSpan.FromSeconds(30),
            environment);
        return new BackendClient(options);
    }

    private static void WriteScenario(string path, Dictionary<string, object?> scenario)
    {
        File.WriteAllText(path, JsonSerializer.Serialize(scenario), new System.Text.UTF8Encoding(false));
    }

    private static Dictionary<string, object?> NormalScenario()
    {
        var warnings = new object?[]
        {
            Warning(
                "anchor-missing|main|fallback|path:TEST/MISSING",
                "anchor-missing",
                "The relative monitor identity 'path:TEST/MISSING' is not present in the current topology.",
                "main",
                "fallback",
                "path:TEST/MISSING")
        };

        return new Dictionary<string, object?>
        {
            ["hello"] = Hello(),
            ["inspect"] = Inspect(),
            ["readConfig"] = ReadConfig(),
            ["validate"] = ValidateResult(),
            ["convert"] = ConvertResult(),
            ["preview"] = PreviewResult(),
            ["previewWarnings"] = warnings,
            ["save"] = SaveResult(),
            ["defaultSet"] = "main",
            ["warnings"] = warnings,
            ["projects"] = new Dictionary<string, object?>
            {
                ["main"] = Projection("main", MainItems(), Sha, true),
                ["secondary"] = Projection("secondary", Array.Empty<object?>(), Sha, false)
            }
        };
    }

    private static Dictionary<string, object?> PreviewResult()
    {
        var savedProjection = Projection("main", MainItems(), Sha, true);
        var savedSet = (Dictionary<string, object?>)savedProjection["set"]!;
        var draftItems = MainItems();
        var fallback = (Dictionary<string, object?>)draftItems.First(item =>
            item is Dictionary<string, object?> dictionary &&
            string.Equals(dictionary["itemId"] as string, "fallback", StringComparison.Ordinal))!;
        fallback["rect"] = Rect(-1900, 0, 960, 1080);

        var draftProjection = Projection("main", draftItems, Sha, true);
        var draftSet = (Dictionary<string, object?>)draftProjection["set"]!;

        return new Dictionary<string, object?>
        {
            ["baseSha256"] = Sha,
            ["currentSha256"] = Sha,
            ["baseMatches"] = true,
            ["setId"] = "main",
            ["topologyFingerprint"] = Fingerprint,
            ["savedSet"] = savedSet,
            ["draftSet"] = draftSet,
            ["diff"] = new object?[]
            {
                new Dictionary<string, object?>
                {
                    ["setId"] = "main",
                    ["itemId"] = "fallback",
                    ["scope"] = "fallback",
                    ["field"] = "layout",
                    ["before"] = Rect(-1920, 0, 960, 1080),
                    ["after"] = Rect(-1900, 0, 960, 1080)
                }
            },
            ["review"] = new Dictionary<string, object?>
            {
                ["baseSha256"] = Sha,
                ["topologyFingerprint"] = Fingerprint,
                ["warningIds"] = new[] { "anchor-missing|main|fallback|path:TEST/MISSING" },
                ["warningDigest"] = new string('c', 64),
                ["requiresAcknowledgement"] = true,
                ["reviewToken"] = new string('d', 64)
            }
        };
    }

    private static Dictionary<string, object?> SaveResult(bool changed = true)
    {
        return new Dictionary<string, object?>
        {
            ["saved"] = true,
            ["changed"] = changed,
            ["previousSha256"] = Sha,
            ["newSha256"] = new string('1', 64),
            ["canonicalPath"] = @"C:\DevWS-Fixture\workspace.json"
        };
    }

    private static Dictionary<string, object?> ValidateResult(bool valid = true)
    {
        return new Dictionary<string, object?>
        {
            ["valid"] = valid,
            ["saveEligible"] = false,
            ["errors"] = valid
                ? Array.Empty<object?>()
                : new object?[]
                {
                    new Dictionary<string, object?>
                    {
                        ["code"] = "config-schema-invalid",
                        ["message"] = "sets[0] ('main') windows[0] ('profile') layout.w must be greater than 0 (got 0).",
                        ["setId"] = "main",
                        ["itemId"] = "profile",
                        ["field"] = "layout.w"
                    }
                }
        };
    }

    private static Dictionary<string, object?> ConvertResult()
    {
        return new Dictionary<string, object?>
        {
            ["anchor"] = new Dictionary<string, object?>
            {
                ["identity"] = "path:TEST/RIGHT",
                ["instance"] = "TEST/RIGHT"
            },
            ["basis"] = "workArea",
            ["basisRect"] = Rect(0, 0, 2560, 1400),
            ["normalized"] = new Dictionary<string, object?>
            {
                ["x"] = 0.0,
                ["y"] = 0.0,
                ["w"] = 0.5,
                ["h"] = 1.0
            },
            ["roundTripRect"] = Rect(0, 0, 1280, 1400),
            ["reachable"] = true,
            ["visibleRatio"] = 1.0
        };
    }

    private static Dictionary<string, object?> Hello(
        string protocol = "devws-editor/1",
        string[]? supportedOps = null,
        bool readOnly = false)
    {
        return new Dictionary<string, object?>
        {
            ["backendVersion"] = "test-editor-1",
            ["protocol"] = protocol,
            ["supportedOps"] = supportedOps ?? new[] { "hello", "inspect", "read-config", "project", "validate", "preview", "convert", "save", "shutdown" },
            ["limits"] = new Dictionary<string, object?>
            {
                ["maxRequestBytes"] = 4194304,
                ["maxResponseBytes"] = 16777216,
                ["maxJsonDepth"] = 32,
                ["maxConfigBytes"] = 4194304,
                ["maxInflight"] = 1,
                ["readTimeoutMs"] = 10000,
                ["saveTimeoutMs"] = 30000
            },
            ["capabilities"] = new Dictionary<string, object?>
            {
                ["configWritable"] = true,
                ["topologyReadable"] = true,
                ["readOnly"] = readOnly,
                ["saveSupported"] = true,
                ["validateSupported"] = true,
                ["previewSupported"] = true,
                ["convertSupported"] = true
            }
        };
    }

    private static Dictionary<string, object?> Inspect()
    {
        return new Dictionary<string, object?>
        {
            ["config"] = new Dictionary<string, object?>
            {
                ["canonicalPath"] = @"C:\DevWS-Fixture\.config\devws\workspace.json",
                ["effectivePath"] = @"C:\DevWS-Fixture\workspace.json",
                ["source"] = "user",
                ["canonicalExists"] = true,
                ["writable"] = true,
                ["sha256"] = Sha,
                ["sizeBytes"] = 1024,
                ["version"] = 3,
                ["defaultSet"] = "main",
                ["valid"] = true
            },
            ["sets"] = new object?[]
            {
                new Dictionary<string, object?>
                {
                    ["id"] = "main",
                    ["isDefault"] = true,
                    ["itemCount"] = 3,
                    ["profileIds"] = new[] { "docked" }
                },
                new Dictionary<string, object?>
                {
                    ["id"] = "secondary",
                    ["isDefault"] = false,
                    ["itemCount"] = 0,
                    ["profileIds"] = Array.Empty<string>()
                }
            },
            ["topology"] = Topology()
        };
    }

    private static Dictionary<string, object?> ReadConfig()
    {
        return new Dictionary<string, object?>
        {
            ["sha256"] = Sha,
            ["sizeBytes"] = 1024,
            ["document"] = new Dictionary<string, object?>
            {
                ["version"] = 3,
                ["defaultSet"] = "main",
                ["bindings"] = Array.Empty<object?>(),
                ["x-unknown"] = new Dictionary<string, object?>
                {
                    ["keep"] = true,
                    ["nested"] = new object?[] { 1, "two", false }
                },
                ["sets"] = new object?[]
                {
                    new Dictionary<string, object?>
                    {
                        ["id"] = "main",
                        ["windows"] = new object?[]
                        {
                            new Dictionary<string, object?>
                            {
                                ["id"] = "profile",
                                ["type"] = "terminal",
                                ["enabled"] = true,
                                ["windowId"] = "DEVWS-P5-PROFILE",
                                ["path"] = @"C:\Windows",
                                ["elevated"] = true,
                                ["tabs"] = new object?[]
                                {
                                    new Dictionary<string, object?> { ["command"] = null, ["args"] = Array.Empty<object?>() }
                                },
                                ["activeTab"] = 0,
                                ["x-item-note"] = "keep",
                                ["layout"] = Rect(100, 100, 600, 500)
                            },
                            new Dictionary<string, object?>
                            {
                                ["id"] = "relative",
                                ["type"] = "terminal",
                                ["enabled"] = true,
                                ["windowId"] = "DEVWS-P5-RELATIVE",
                                ["path"] = @"C:\Windows",
                                ["elevated"] = true,
                                ["tabs"] = new object?[]
                                {
                                    new Dictionary<string, object?> { ["command"] = null, ["args"] = Array.Empty<object?>() }
                                },
                                ["activeTab"] = 0,
                                ["layout"] = Rect(20, 20, 500, 400),
                                ["layoutMode"] = "relative",
                                ["layoutRelative"] = new Dictionary<string, object?>
                                {
                                    ["monitor"] = new Dictionary<string, object?> { ["identity"] = "path:TEST/RIGHT" },
                                    ["basis"] = "workArea",
                                    ["rect"] = new Dictionary<string, object?>
                                    {
                                        ["x"] = 0.0,
                                        ["y"] = 0.0,
                                        ["w"] = 0.5,
                                        ["h"] = 1.0
                                    }
                                }
                            },
                            new Dictionary<string, object?>
                            {
                                ["id"] = "fallback",
                                ["type"] = "terminal",
                                ["enabled"] = true,
                                ["windowId"] = "DEVWS-P5-FALLBACK",
                                ["path"] = @"C:\Windows",
                                ["elevated"] = true,
                                ["tabs"] = new object?[]
                                {
                                    new Dictionary<string, object?> { ["command"] = null, ["args"] = Array.Empty<object?>() }
                                },
                                ["activeTab"] = 0,
                                ["layout"] = Rect(-1920, 0, 960, 1080)
                            }
                        },
                        ["layoutProfiles"] = new object?[]
                        {
                            new Dictionary<string, object?>
                            {
                                ["id"] = "docked",
                                ["match"] = new Dictionary<string, object?>
                                {
                                    ["mode"] = "exact",
                                    ["monitors"] = new[]
                                    {
                                        "path:TEST/LEFT@-1920,0,1920x1080",
                                        "path:TEST/RIGHT@0,0,2560x1440"
                                    }
                                },
                                ["layouts"] = new Dictionary<string, object?>
                                {
                                    ["profile"] = Rect(100, 100, 600, 500)
                                }
                            }
                        }
                    },
                    new Dictionary<string, object?>
                    {
                        ["id"] = "secondary",
                        ["windows"] = Array.Empty<object?>()
                    }
                }
            }
        };
    }

    private static Dictionary<string, object?> Projection(
        string setId,
        object?[] items,
        string revision = Sha,
        bool isDefault = false)
    {
        return new Dictionary<string, object?>
        {
            ["configRevision"] = revision,
            ["setId"] = setId,
            ["set"] = new Dictionary<string, object?>
            {
                ["id"] = setId,
                ["isDefault"] = isDefault,
                ["profileAware"] = true,
                ["profileMatch"] = new Dictionary<string, object?>
                {
                    ["status"] = "matched",
                    ["profileId"] = "docked",
                    ["reason"] = "matched"
                },
                ["lifecycleRefusal"] = null,
                ["items"] = items
            },
            ["topology"] = Topology()
        };
    }

    private static object?[] MainItems()
    {
        return new object?[]
        {
            Item(
                "profile",
                "terminal",
                "profile",
                Rect(100, 100, 600, 500),
                "profile",
                "absolute",
                profileId: "docked",
                profileEntry: Rect(100, 100, 600, 500),
                profileOverridesRelative: true),
            Item(
                "relative",
                "terminal",
                "relative",
                Rect(0, 0, 1280, 1400),
                "resolved",
                "relative",
                relativeRect: Rect(0, 0, 1280, 1400),
                fallbackRect: Rect(20, 20, 500, 400)),
            Item(
                "fallback",
                "terminal",
                "fallback",
                Rect(-1920, 0, 960, 1080),
                "fallback",
                "absolute",
                fallbackUsed: true,
                fallbackReachable: true)
        };
    }

    private static Dictionary<string, object?> Item(
        string itemId,
        string type,
        string source,
        Dictionary<string, object?>? rect,
        string placementStatus,
        string layoutMode,
        string? profileId = null,
        Dictionary<string, object?>? profileEntry = null,
        bool profileOverridesRelative = false,
        Dictionary<string, object?>? relativeRect = null,
        Dictionary<string, object?>? fallbackRect = null,
        bool fallbackUsed = false,
        bool? fallbackReachable = null,
        string? relativeStatus = null,
        string? relativeReason = null,
        string? relativeMessage = null,
        bool applyGeometry = true,
        bool? reachable = true,
        string windowHandling = "single",
        bool? geometryControlledByApp = null,
        bool? editableGeometry = null,
        string? geometryNote = null,
        bool relativeCompatibility = false)
    {
        var isRelative = string.Equals(layoutMode, "relative", StringComparison.Ordinal);
        var hasRelativeData = isRelative || relativeCompatibility;
        var controlled = geometryControlledByApp ??
                         string.Equals(windowHandling, "externalSession", StringComparison.OrdinalIgnoreCase);
        return new Dictionary<string, object?>
        {
            ["itemId"] = itemId,
            ["type"] = type,
            ["enabled"] = true,
            ["windowHandling"] = windowHandling,
            ["geometryControlledByApp"] = controlled,
            ["editableGeometry"] = editableGeometry ?? !controlled,
            ["geometryNote"] = geometryNote,
            ["layoutMode"] = layoutMode,
            ["rect"] = rect,
            ["operationalRect"] = rect,
            ["source"] = source,
            ["profileId"] = profileId,
            ["profileMatched"] = profileId is not null,
            ["profileOverridesRelative"] = profileOverridesRelative,
            ["profileEntry"] = profileEntry,
            ["relativeLayout"] = hasRelativeData
                ? new Dictionary<string, object?>
                {
                    ["monitor"] = new Dictionary<string, object?> { ["identity"] = "path:TEST/RIGHT" },
                    ["basis"] = "workArea",
                    ["rect"] = new Dictionary<string, object?> { ["x"] = 0.0, ["y"] = 0.0, ["w"] = 0.5, ["h"] = 1.0 }
                }
                : null,
            ["relativeStatus"] = relativeStatus ?? (isRelative ? "resolved" : "not-applicable"),
            ["relativeReason"] = relativeReason ?? (isRelative ? "identity" : null),
            ["relativeMessage"] = relativeMessage,
            ["relativeRect"] = relativeRect,
            ["relativeReachable"] = isRelative ? true : null,
            ["fallbackRect"] = fallbackRect ?? rect,
            ["fallbackReachable"] = fallbackReachable,
            ["fallbackUsed"] = fallbackUsed,
            ["compatibilityGeometry"] = new Dictionary<string, object?>
            {
                ["kind"] = "stored-compatibility",
                ["fallbackRect"] = fallbackRect ?? rect,
                ["relativeLayout"] = hasRelativeData ? new Dictionary<string, object?> { ["basis"] = "workArea" } : null,
                ["profileEntry"] = profileEntry,
                ["profileId"] = profileId,
                ["note"] = controlled
                    ? "Stored fallback, relative and profile rectangles are compatibility data only."
                    : null
            },
            ["applyGeometry"] = applyGeometry,
            ["placementStatus"] = placementStatus,
            ["placementReason"] = placementStatus,
            ["reachable"] = reachable,
            ["visibleRatio"] = 1.0,
            ["visibleWidth"] = 100,
            ["visibleHeight"] = 100
        };
    }

    private static Dictionary<string, object?> Topology(string? fingerprint = null)
    {
        return new Dictionary<string, object?>
        {
            ["available"] = true,
            ["identityComplete"] = true,
            ["correlationComplete"] = true,
            ["identityAmbiguous"] = false,
            ["signature"] = "path:TEST/LEFT@-1920,0,1920x1080;path:TEST/RIGHT@0,0,2560x1440",
            ["fingerprint"] = fingerprint ?? Fingerprint,
            ["virtualScreenRect"] = Rect(-1920, 0, 4480, 1440),
            ["monitors"] = new object?[]
            {
                new Dictionary<string, object?>
                {
                    ["identity"] = "path:TEST/LEFT",
                    ["instance"] = "TEST/LEFT",
                    ["friendlyName"] = "Left",
                    ["primary"] = false,
                    ["monitorRect"] = Rect(-1920, 0, 1920, 1080),
                    ["workRect"] = Rect(-1920, 0, 1920, 1040),
                    ["scalePercent"] = 100,
                    ["outputTechnology"] = "Synthetic"
                },
                new Dictionary<string, object?>
                {
                    ["identity"] = "path:TEST/RIGHT",
                    ["instance"] = "TEST/RIGHT",
                    ["friendlyName"] = "Right",
                    ["primary"] = true,
                    ["monitorRect"] = Rect(0, 0, 2560, 1440),
                    ["workRect"] = Rect(0, 0, 2560, 1400),
                    ["scalePercent"] = 100,
                    ["outputTechnology"] = "Synthetic"
                }
            },
            ["error"] = null
        };
    }

    private static Dictionary<string, object?> Warning(
        string id,
        string code,
        string message,
        string setId,
        string itemId,
        string identity)
    {
        return new Dictionary<string, object?>
        {
            ["id"] = id,
            ["code"] = code,
            ["message"] = message,
            ["requiresAcknowledgement"] = true,
            ["details"] = new Dictionary<string, object?>
            {
                ["setId"] = setId,
                ["itemId"] = itemId,
                ["identity"] = identity,
                ["relativeStatus"] = code,
                ["placementStatus"] = "fallback",
                ["placementReason"] = "anchor-missing"
            }
        };
    }

    private static Dictionary<string, object?> Error(string code, string message)
    {
        return new Dictionary<string, object?>
        {
            ["code"] = code,
            ["message"] = message,
            ["retryable"] = false,
            ["details"] = new Dictionary<string, object?> { ["source"] = "test" }
        };
    }

    private static Dictionary<string, object?> RealConfig()
    {
        return new Dictionary<string, object?>
        {
            ["version"] = 3,
            ["defaultSet"] = "main",
            ["bindings"] = Array.Empty<object?>(),
            ["sets"] = new object?[]
            {
                new Dictionary<string, object?>
                {
                    ["id"] = "main",
                    ["windows"] = new object?[]
                    {
                        new Dictionary<string, object?>
                        {
                            ["id"] = "demo-terminal",
                            ["type"] = "terminal",
                            ["enabled"] = true,
                            ["windowId"] = "DEVWS-P4-DEMO",
                            ["path"] = @"C:\Windows",
                            ["elevated"] = true,
                            ["tabs"] = new object?[]
                            {
                                new Dictionary<string, object?> { ["command"] = null, ["args"] = Array.Empty<object?>() }
                            },
                            ["activeTab"] = 0,
                            ["layout"] = new Dictionary<string, object?> { ["x"] = -100, ["y"] = 20, ["w"] = 800, ["h"] = 600 }
                        },
                        new Dictionary<string, object?>
                        {
                            ["id"] = "demo-app",
                            ["type"] = "app",
                            ["enabled"] = true,
                            ["match"] = new Dictionary<string, object?> { ["kind"] = "exe", ["value"] = "notepad.exe" },
                            ["launch"] = new Dictionary<string, object?> { ["kind"] = "exe", ["value"] = @"C:\Windows\System32\notepad.exe", ["args"] = Array.Empty<object?>() },
                            ["instanceMode"] = "dedicated",
                            ["layout"] = new Dictionary<string, object?> { ["x"] = 100, ["y"] = 100, ["w"] = 500, ["h"] = 400 }
                        }
                    }
                },
                new Dictionary<string, object?>
                {
                    ["id"] = "empty",
                    ["windows"] = Array.Empty<object?>()
                }
            }
        };
    }

    private static Dictionary<string, object?> Rect(int x, int y, int w, int h)
    {
        return new Dictionary<string, object?> { ["x"] = x, ["y"] = y, ["w"] = w, ["h"] = h };
    }

    private static string ReadNestedString(JsonElement element, string container, string property)
    {
        if (!string.IsNullOrWhiteSpace(container))
        {
            element = JsonText.Object(element, container);
        }

        return JsonText.String(element, property);
    }

    private static int ReadArrayLength(JsonElement element, string property)
    {
        if (element.ValueKind == JsonValueKind.Object &&
            element.TryGetProperty(property, out var value) &&
            value.ValueKind == JsonValueKind.Array)
        {
            return value.GetArrayLength();
        }

        return -1;
    }

    private static async Task<BackendException> CatchAsync(Func<Task> action)
    {
        try
        {
            await action();
        }
        catch (BackendException ex)
        {
            return ex;
        }

        throw new InvalidOperationException("Expected a BackendException, but the call succeeded.");
    }

    private static EditorException CatchEditor(Action action)
    {
        try
        {
            action();
        }
        catch (EditorException ex)
        {
            return ex;
        }

        throw new InvalidOperationException("Expected an EditorException, but the call succeeded.");
    }

    private static string FindRepoRoot()
    {
        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        while (directory is not null)
        {
            if (File.Exists(Path.Combine(directory.FullName, "src", "editor", "ws-editor-backend.ps1")))
            {
                return directory.FullName;
            }

            directory = directory.Parent;
        }

        throw new DirectoryNotFoundException("Repository root was not found.");
    }

    private static string ResolveFakeBackend(string repoRoot)
    {
        var copied = Path.Combine(AppContext.BaseDirectory, "fixtures", "fake-editor-backend.ps1");
        if (File.Exists(copied))
        {
            return copied;
        }

        var repo = Path.Combine(repoRoot, "tests", "editor-gui", "fixtures", "fake-editor-backend.ps1");
        if (File.Exists(repo))
        {
            return repo;
        }

        throw new FileNotFoundException("Fake editor backend fixture was not found.");
    }

    private static string NewPath(string name)
    {
        return Path.Combine(_tempRoot, name);
    }

    private static string Hash(string path)
    {
        using var stream = File.OpenRead(path);
        var hash = System.Security.Cryptography.SHA256.HashData(stream);
        return Convert.ToHexString(hash).ToLowerInvariant();
    }

    private static void Equal<T>(T expected, T actual, string message)
    {
        if (!EqualityComparer<T>.Default.Equals(expected, actual))
        {
            throw new InvalidOperationException($"{message}: expected '{expected}', got '{actual}'");
        }
    }

    private static void True(bool condition, string message)
    {
        if (!condition)
        {
            throw new InvalidOperationException($"{message}: condition was false");
        }
    }

    private static void Close(double expected, double actual, double tolerance, string message)
    {
        if (Math.Abs(expected - actual) > tolerance)
        {
            throw new InvalidOperationException($"{message}: expected {expected}, got {actual}");
        }
    }

    private const string Sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    private static readonly string Fingerprint = new('F', 64);
}
