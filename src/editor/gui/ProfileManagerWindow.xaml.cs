using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;

namespace DevWS.Editor;

public sealed record ProfileManageOutcome(bool Success, string Message);
public sealed record ProfileCaptureOutcome(bool Success, string Message, string? ProfileId);

public sealed record ProfileManagerItem(
    string ItemId,
    string Type,
    bool Enabled,
    bool ExternalSession,
    RectInfo? Fallback,
    IReadOnlyList<ProfileEntryInfo> ProfileEntries);

public sealed class ProfileRow
{
    public ProfileRow(LayoutProfileInfo info)
    {
        Info = info;
    }

    public LayoutProfileInfo Info { get; }
    public string Id => Info.Id;
    public bool IsCurrent => Info.MatchesCurrent;
    public string Summary => $"{Info.MonitorTokens.Count} monitor(s)  ·  {Info.OverrideCount} override(s)";
}

public sealed class ProfileItemRow : ObservableObject
{
    public string ItemId { get; init; } = "";
    public bool IsDisabled { get; init; }
    public bool IsExternalSession { get; init; }
    public bool CanEditGeometry => !IsExternalSession;
    public bool HasOverride { get; init; }
    public string FallbackText { get; init; } = "";
    public string ProfileText { get; init; } = "";
    public RectInfo? Fallback { get; init; }
    public RectInfo? Entry { get; init; }
    public ProfileManagerItem Source { get; init; } = null!;
}

public partial class ProfileManagerWindow : Window, INotifyPropertyChanged
{
    private readonly Func<Task<ProfileListResult?>> _loadProfiles;
    private readonly Func<IReadOnlyList<ProfileManagerItem>> _getItems;
    private readonly Func<string, string?, string?, string?, object?, Task<ProfileManageOutcome>> _manageProfile;
    private readonly Func<Window, string, Task<ProfileCaptureOutcome>> _captureProfile;
    private readonly string? _initialProfileId;
    private bool _refreshing;
    private string? _selectedProfileId;

    public ProfileManagerWindow(
        Func<Task<ProfileListResult?>> loadProfiles,
        Func<IReadOnlyList<ProfileManagerItem>> getItems,
        Func<string, string?, string?, string?, object?, Task<ProfileManageOutcome>> manageProfile,
        Func<Window, string, Task<ProfileCaptureOutcome>> captureProfile,
        bool captureEnabled,
        string? initialProfileId)
    {
        InitializeComponent();
        DataContext = this;
        _loadProfiles = loadProfiles;
        _getItems = getItems;
        _manageProfile = manageProfile;
        _captureProfile = captureProfile;
        _initialProfileId = initialProfileId;
        CaptureEnabled = captureEnabled;
        SourceInitialized += (_, _) => WindowTheme.ApplyDarkTitleBar(this);
        Loaded += async (_, _) => await RefreshAsync(initialProfileId);
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    public ObservableCollection<ProfileRow> Profiles { get; } = new();
    public ObservableCollection<ProfileItemRow> ItemRows { get; } = new();
    public bool CaptureEnabled { get; }
    public string ProfileCountText => Profiles.Count == 1 ? "1 profile" : $"{Profiles.Count} profiles";
    public string ItemCountText => ItemRows.Count == 1 ? "1 item" : $"{ItemRows.Count} items";

    private async Task RefreshAsync(string? selectProfileId)
    {
        _refreshing = true;
        StatusText.Text = "Loading display profiles...";

        try
        {
            var state = await _loadProfiles();

            if (state is null)
            {
                StatusText.Text = "Could not load display profiles.";
                return;
            }

            var prior = selectProfileId ?? (ProfileList.SelectedItem as ProfileRow)?.Id ?? _selectedProfileId;
            Profiles.Clear();

            foreach (var profile in state.Profiles)
            {
                Profiles.Add(new ProfileRow(profile));
            }

            NotifyCounts();
            TopologyText.Text = state.TopologyAvailable
                ? $"Current topology has {state.TopologyTokens.Count} monitor(s). Matched profile: {state.MatchedProfileId ?? "none"}."
                : $"Current topology is not safely matchable ({state.TopologyReason}). Capture and association are unavailable.";

            var target = Profiles.FirstOrDefault(profile =>
                    string.Equals(profile.Id, prior, StringComparison.OrdinalIgnoreCase))
                ?? Profiles.FirstOrDefault(profile => profile.IsCurrent)
                ?? Profiles.FirstOrDefault();

            ProfileList.SelectedItem = target;
            _selectedProfileId = target?.Id;
        }
        finally
        {
            _refreshing = false;
        }

        LoadItems();
        StatusText.Text = Profiles.Count == 0
            ? "No display profiles configured. Create one from the current live layout."
            : "Select a profile to inspect its monitor matcher and geometry.";
    }

    private void NotifyCounts()
    {
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(ProfileCountText)));
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(ItemCountText)));
    }

    private void ProfileList_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_refreshing)
        {
            return;
        }

        _selectedProfileId = (ProfileList.SelectedItem as ProfileRow)?.Id;
        LoadItems();
    }

    private void LoadItems()
    {
        var profile = ProfileList.SelectedItem as ProfileRow ?? Profiles.FirstOrDefault();
        _selectedProfileId = profile?.Id;
        ItemRows.Clear();

        if (profile is null)
        {
            SelectedProfileText.Text = "Select a profile";
            SelectedProfileMonitors.Text = "";
            SelectedProfileMatch.Text = "";
            ProfileHint.Text = "";
            NotifyCounts();
            return;
        }

        SelectedProfileText.Text = $"Profile: {profile.Id}";
        SelectedProfileMonitors.Text = profile.Info.MonitorTokens.Count == 0
            ? "No monitor tokens"
            : string.Join("  ·  ", profile.Info.MonitorTokens);
        SelectedProfileMatch.Text = profile.IsCurrent
            ? "This profile exactly matches the current monitor topology."
            : "This profile matches a different monitor topology. Associate it with the current topology before updating it from live geometry.";
        ProfileHint.Text = "Profile entries override only the listed items; unlisted items keep their universal fallback geometry.";

        foreach (var item in _getItems())
        {
            var entry = item.ProfileEntries.FirstOrDefault(profileEntry =>
                string.Equals(profileEntry.ProfileId, profile.Id, StringComparison.OrdinalIgnoreCase));

            ItemRows.Add(new ProfileItemRow
            {
                ItemId = item.ItemId,
                IsDisabled = !item.Enabled,
                IsExternalSession = item.ExternalSession,
                HasOverride = entry is not null,
                Fallback = item.Fallback,
                Entry = entry?.Rect,
                FallbackText = item.Fallback?.Display ?? "—",
                ProfileText = entry?.Rect.Display ?? "inherits fallback",
                Source = item
            });
        }

        NotifyCounts();
    }

    private async void NewProfileButton_Click(object sender, RoutedEventArgs e)
    {
        var suggested = SuggestProfileId();
        var id = EditorTextInputDialog.Show(
            this,
            "New display profile",
            "Capture the current live layout into a new exact-topology profile. All enabled managed windows must resolve.",
            suggested,
            "Capture",
            "Profile name",
            ValidateProfileId);

        if (id is null)
        {
            return;
        }

        await CaptureProfileAsync(id);
    }

    private async void UpdateProfileButton_Click(object sender, RoutedEventArgs e)
    {
        var profile = ProfileList.SelectedItem as ProfileRow;

        if (profile is null)
        {
            return;
        }

        if (!profile.IsCurrent)
        {
            EditorDialog.ShowInfo(
                this,
                "Update display profile",
                "The selected profile matches a different monitor topology. Associate it with the current topology first.");
            return;
        }

        var confirmed = EditorDialog.ShowConfirm(
            this,
            "Update display profile",
            $"Capture the current live layout into profile '{profile.Id}'?\n\nLive windows are read, not moved. Disabled or unresolved windows cause the capture to fail.",
            "Capture",
            "Cancel");

        if (confirmed)
        {
            await CaptureProfileAsync(profile.Id);
        }
    }

    private async Task CaptureProfileAsync(string profileId)
    {
        StatusText.Text = "Capturing the current live layout...";
        var outcome = await _captureProfile(this, profileId);

        if (!outcome.Success)
        {
            StatusText.Text = outcome.Message;
            return;
        }

        await RefreshAsync(outcome.ProfileId ?? profileId);
        StatusText.Text = outcome.Message;
    }

    private async void RenameProfileButton_Click(object sender, RoutedEventArgs e)
    {
        var profile = ProfileList.SelectedItem as ProfileRow;

        if (profile is null)
        {
            return;
        }

        var id = EditorTextInputDialog.Show(
            this,
            "Rename display profile",
            "Rename this profile. Monitor matching and stored geometry are preserved.",
            profile.Id,
            "Rename",
            "Profile name",
            ValidateProfileId);

        if (id is null || string.Equals(id, profile.Id, StringComparison.Ordinal))
        {
            return;
        }

        await RunManageAsync("rename", profile.Id, id, null, null, id);
    }

    private async void AssociateProfileButton_Click(object sender, RoutedEventArgs e)
    {
        var profile = ProfileList.SelectedItem as ProfileRow;

        if (profile is null)
        {
            return;
        }

        var confirmed = EditorDialog.ShowConfirm(
            this,
            "Associate display profile",
            $"Associate profile '{profile.Id}' with the exact current monitor topology?\n\nStored overrides are preserved; no live window is moved.",
            "Associate",
            "Cancel");

        if (confirmed)
        {
            await RunManageAsync("associate", profile.Id, null, null, null, profile.Id);
        }
    }

    private async void RemoveProfileButton_Click(object sender, RoutedEventArgs e)
    {
        var profile = ProfileList.SelectedItem as ProfileRow;

        if (profile is null)
        {
            return;
        }

        var confirmed = EditorDialog.ShowConfirm(
            this,
            "Remove display profile",
            $"Remove profile '{profile.Id}'?\n\nOnly this profile is removed. Fallback geometry and other profiles are unchanged.",
            "Remove",
            "Cancel");

        if (confirmed)
        {
            await RunManageAsync("remove", profile.Id, null, null, null, null);
        }
    }

    private async void EditOverrideButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement { DataContext: ProfileItemRow row } || !row.CanEditGeometry)
        {
            return;
        }

        var initial = row.Entry ?? row.Fallback;

        if (initial is null)
        {
            EditorDialog.ShowInfo(this, "Profile geometry", "This item has no stored fallback rectangle to start from.");
            return;
        }

        var rect = ProfileGeometryDialog.Show(
            this,
            $"Profile geometry: {row.ItemId}",
            "Edit only the sparse profile override. The universal fallback is unchanged.",
            initial);

        if (rect is not null)
        {
            await RunManageAsync("set-entry", _selectedProfileId, null, row.ItemId, rect, _selectedProfileId);
        }
    }

    private async void RemoveOverrideButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement { DataContext: ProfileItemRow row } || !row.HasOverride)
        {
            return;
        }

        var confirmed = EditorDialog.ShowConfirm(
            this,
            "Use fallback geometry",
            $"Remove the '{_selectedProfileId}' override for '{row.ItemId}'? The item will use its fallback in this profile.",
            "Use fallback",
            "Cancel");

        if (confirmed)
        {
            await RunManageAsync("remove-entry", _selectedProfileId, null, row.ItemId, null, _selectedProfileId);
        }
    }

    private async void EditFallbackButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement { DataContext: ProfileItemRow row } || !row.CanEditGeometry)
        {
            return;
        }

        if (row.Fallback is null)
        {
            EditorDialog.ShowInfo(this, "Fallback geometry", "This item has no stored fallback rectangle.");
            return;
        }

        var rect = ProfileGeometryDialog.Show(
            this,
            $"Fallback geometry: {row.ItemId}",
            "Edit the universal fallback rectangle. Profile overrides and relative placement are unchanged.",
            row.Fallback);

        if (rect is not null)
        {
            await RunManageAsync("set-fallback", _selectedProfileId, null, row.ItemId, rect, _selectedProfileId);
        }
    }

    private async Task RunManageAsync(
        string action,
        string? profileId,
        string? newId,
        string? itemId,
        RectInfo? rect,
        string? selectProfileId)
    {
        StatusText.Text = "Applying display profile change...";
        var outcome = await _manageProfile(action, profileId, newId, itemId, rect);

        if (!outcome.Success)
        {
            StatusText.Text = outcome.Message;
            EditorDialog.ShowError(this, "Display profile change failed", outcome.Message);
            return;
        }

        await RefreshAsync(selectProfileId);
        StatusText.Text = outcome.Message;
    }

    private string SuggestProfileId()
    {
        var index = 1;

        while (Profiles.Any(profile =>
                   string.Equals(profile.Id, $"layout-{index}", StringComparison.OrdinalIgnoreCase)))
        {
            index++;
        }

        return $"layout-{index}";
    }

    private static string? ValidateProfileId(string value)
    {
        if (value.Equals("fallback", StringComparison.OrdinalIgnoreCase))
        {
            return "'fallback' is reserved for universal fallback geometry.";
        }

        if (!System.Text.RegularExpressions.Regex.IsMatch(value, "^[A-Za-z0-9._-]+$"))
        {
            return "Use only letters, digits, '.', '_' and '-'.";
        }

        return null;
    }

    private void CloseButton_Click(object sender, RoutedEventArgs e)
    {
        Close();
    }
}
