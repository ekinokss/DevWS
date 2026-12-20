using System.Text.Json;
using System.Windows;

namespace DevWS.Editor;

public sealed record RectInfo(int X, int Y, int W, int H)
{
    public Rect ToRect() => new(X, Y, W, H);
    public string Display => $"{X},{Y}  {W}x{H}";
}

public sealed class ConfigInfo
{
    public string CanonicalPath { get; init; } = "";
    public string EffectivePath { get; init; } = "";
    public string Source { get; init; } = "";
    public bool CanonicalExists { get; init; }
    public bool Writable { get; init; }
    public string Sha256 { get; init; } = "";
    public long SizeBytes { get; init; }
    public int Version { get; init; }
    public string DefaultSet { get; init; } = "";
    public bool Valid { get; init; }

    public static ConfigInfo Parse(JsonElement element)
    {
        return new ConfigInfo
        {
            CanonicalPath = JsonText.String(element, "canonicalPath"),
            EffectivePath = JsonText.String(element, "effectivePath"),
            Source = JsonText.String(element, "source"),
            CanonicalExists = JsonText.Bool(element, "canonicalExists"),
            Writable = JsonText.Bool(element, "writable"),
            Sha256 = JsonText.String(element, "sha256"),
            SizeBytes = JsonText.Long(element, "sizeBytes"),
            Version = JsonText.Int(element, "version"),
            DefaultSet = JsonText.String(element, "defaultSet"),
            Valid = JsonText.Bool(element, "valid")
        };
    }
}

public sealed class SetInfo
{
    public string Id { get; init; } = "";
    public bool IsDefault { get; init; }
    public int ItemCount { get; init; }
    public IReadOnlyList<string> ProfileIds { get; init; } = Array.Empty<string>();

    public static SetInfo Parse(JsonElement element)
    {
        return new SetInfo
        {
            Id = JsonText.String(element, "id"),
            IsDefault = JsonText.Bool(element, "isDefault"),
            ItemCount = JsonText.Int(element, "itemCount"),
            ProfileIds = JsonText.StringArray(element, "profileIds")
        };
    }
}

public sealed class ProfileMatchInfo
{
    public string Status { get; init; } = "";
    public string? ProfileId { get; init; }
    public string Reason { get; init; } = "";

    public static ProfileMatchInfo Parse(JsonElement element)
    {
        return new ProfileMatchInfo
        {
            Status = JsonText.String(element, "status"),
            ProfileId = JsonText.NullableString(element, "profileId"),
            Reason = JsonText.String(element, "reason")
        };
    }
}

public sealed class MonitorInfo
{
    public string Identity { get; init; } = "";
    public string Instance { get; init; } = "";
    public string FriendlyName { get; init; } = "";
    public bool Primary { get; init; }
    public RectInfo MonitorRect { get; init; } = new(0, 0, 1, 1);
    public RectInfo WorkRect { get; init; } = new(0, 0, 1, 1);
    public int ScalePercent { get; init; } = 100;
    public string OutputTechnology { get; init; } = "";

    public string Display =>
        $"{(string.IsNullOrWhiteSpace(FriendlyName) ? Identity : FriendlyName)}  " +
        $"{MonitorRect.W}x{MonitorRect.H} @ {MonitorRect.X},{MonitorRect.Y}  work {WorkRect.W}x{WorkRect.H} @ {WorkRect.X},{WorkRect.Y}" +
        (Primary ? "  [primary]" : "");

    public override string ToString() => Display;

    public static MonitorInfo Parse(JsonElement element)
    {
        return new MonitorInfo
        {
            Identity = JsonText.String(element, "identity"),
            Instance = JsonText.String(element, "instance"),
            FriendlyName = JsonText.String(element, "friendlyName"),
            Primary = JsonText.Bool(element, "primary"),
            MonitorRect = JsonText.Rect(element, "monitorRect") ?? new RectInfo(0, 0, 1, 1),
            WorkRect = JsonText.Rect(element, "workRect") ?? new RectInfo(0, 0, 1, 1),
            ScalePercent = JsonText.Int(element, "scalePercent"),
            OutputTechnology = JsonText.String(element, "outputTechnology")
        };
    }
}

public sealed class TopologyInfo
{
    public bool Available { get; init; }
    public bool IdentityComplete { get; init; }
    public bool CorrelationComplete { get; init; }
    public bool IdentityAmbiguous { get; init; }
    public string? Signature { get; init; }
    public string? Fingerprint { get; init; }
    public RectInfo? VirtualScreenRect { get; init; }
    public IReadOnlyList<MonitorInfo> Monitors { get; init; } = Array.Empty<MonitorInfo>();
    public string? Error { get; init; }

    public static TopologyInfo Parse(JsonElement element)
    {
        var monitors = new List<MonitorInfo>();
        if (element.ValueKind == JsonValueKind.Object &&
            element.TryGetProperty("monitors", out var monitorsElement) &&
            monitorsElement.ValueKind == JsonValueKind.Array)
        {
            foreach (var monitor in monitorsElement.EnumerateArray())
            {
                monitors.Add(MonitorInfo.Parse(monitor));
            }
        }

        return new TopologyInfo
        {
            Available = JsonText.Bool(element, "available"),
            IdentityComplete = JsonText.Bool(element, "identityComplete"),
            CorrelationComplete = JsonText.Bool(element, "correlationComplete"),
            IdentityAmbiguous = JsonText.Bool(element, "identityAmbiguous"),
            Signature = JsonText.NullableString(element, "signature"),
            Fingerprint = JsonText.NullableString(element, "fingerprint"),
            VirtualScreenRect = JsonText.Rect(element, "virtualScreenRect"),
            Monitors = monitors,
            Error = JsonText.NullableString(element, "error")
        };
    }
}

public sealed class RelativeLayoutInfo
{
    public string Identity { get; init; } = "";
    public string? Instance { get; init; }
    public string Basis { get; init; } = "";
    public double X { get; init; }
    public double Y { get; init; }
    public double W { get; init; }
    public double H { get; init; }

    public string Display => $"{Basis} {X:0.######},{Y:0.######}  {W:0.######}x{H:0.######} on {Identity}";

    public static RelativeLayoutInfo? Parse(JsonElement element)
    {
        if (element.ValueKind != JsonValueKind.Object)
        {
            return null;
        }

        var monitor = JsonText.Object(element, "monitor");
        var rect = JsonText.Object(element, "rect");

        return new RelativeLayoutInfo
        {
            Identity = JsonText.String(monitor, "identity"),
            Instance = JsonText.NullableString(monitor, "instance"),
            Basis = JsonText.String(element, "basis"),
            X = JsonText.Double(rect, "x"),
            Y = JsonText.Double(rect, "y"),
            W = JsonText.Double(rect, "w"),
            H = JsonText.Double(rect, "h")
        };
    }
}

public sealed record ProfileEntryInfo(string ProfileId, RectInfo Rect);

public sealed class ProjectedItem
{
    public string ItemId { get; init; } = "";
    public string Label { get; init; } = "";
    public string Type { get; init; } = "";
    public bool Enabled { get; init; }
    public string WindowHandling { get; init; } = "single";
    public bool GeometryControlledByApp { get; init; }
    public bool EditableGeometry { get; init; } = true;
    public string? GeometryNote { get; init; }
    public string LayoutMode { get; init; } = "";
    public RectInfo? Rect { get; init; }
    public RectInfo? OperationalRect { get; init; }
    public string Source { get; init; } = "";
    public string? ProfileId { get; init; }
    public bool ProfileMatched { get; init; }
    public bool ProfileOverridesRelative { get; init; }
    public RectInfo? ProfileEntry { get; init; }
    public IReadOnlyList<ProfileEntryInfo> ProfileEntries { get; init; } = Array.Empty<ProfileEntryInfo>();
    public RelativeLayoutInfo? RelativeLayout { get; init; }
    public string RelativeStatus { get; init; } = "";
    public string? RelativeReason { get; init; }
    public string? RelativeMessage { get; init; }
    public RectInfo? RelativeRect { get; init; }
    public bool? RelativeReachable { get; init; }
    public RectInfo? FallbackRect { get; init; }
    public bool? FallbackReachable { get; init; }
    public bool FallbackUsed { get; init; }
    public bool ApplyGeometry { get; init; }
    public string PlacementStatus { get; init; } = "";
    public string PlacementReason { get; init; } = "";
    public bool? Reachable { get; init; }
    public double? VisibleRatio { get; init; }
    public int? VisibleWidth { get; init; }
    public int? VisibleHeight { get; init; }
    public string LaunchKind { get; init; } = "";
    public string LaunchValue { get; init; } = "";
    public string MatchKind { get; init; } = "";
    public string MatchValue { get; init; } = "";
    public string InstanceMode { get; init; } = "";
    public string ManagedWindowAssignment { get; init; } = "";
    public string Path { get; init; } = "";
    public string Command { get; init; } = "";
    public IReadOnlyList<string> Args { get; init; } = Array.Empty<string>();
    public int TabCount { get; init; }
    public IReadOnlyList<TerminalTabValue> Tabs { get; init; } = Array.Empty<TerminalTabValue>();
    public int ActiveTabIndex { get; init; }
    public string ManagedParentId { get; init; } = "";
    public string ManagedWindowId { get; init; } = "";
    public string ManagedWindowName { get; init; } = "";
    public string TitleMatchKind { get; init; } = "";
    public string TitleMatchValue { get; init; } = "";

    public string Display => $"{ItemId}  [{Type}]  {Source}  {(GeometryControlledByApp ? "external session (application-controlled)" : Rect?.Display ?? "no verified rectangle")}";
    public override string ToString() => Display;

    public static ProjectedItem Parse(JsonElement element)
    {
        var handling = JsonText.String(element, "windowHandling");
        var controlled = JsonText.Bool(element, "geometryControlledByApp") ||
                         string.Equals(handling, "externalSession", StringComparison.OrdinalIgnoreCase);
        var editable = JsonText.NullableBool(element, "editableGeometry");
        var tabs = new List<TerminalTabValue>();

        if (element.ValueKind == JsonValueKind.Object &&
            element.TryGetProperty("tabs", out var tabsElement) &&
            tabsElement.ValueKind == JsonValueKind.Array)
        {
            var tabIndex = 0;

            foreach (var tab in tabsElement.EnumerateArray())
            {
                tabs.Add(new TerminalTabValue
                {
                    SourceIndex = tabIndex,
                    Command = JsonText.String(tab, "command"),
                    Args = JsonText.StringArray(tab, "args"),
                    PathOverride = JsonText.String(tab, "path"),
                    TitleMode = string.IsNullOrWhiteSpace(JsonText.String(tab, "titleMode")) ? "auto" : JsonText.String(tab, "titleMode"),
                    CustomTitle = JsonText.String(tab, "title")
                });
                tabIndex++;
            }
        }

        var profileEntries = new List<ProfileEntryInfo>();

        if (element.ValueKind == JsonValueKind.Object &&
            element.TryGetProperty("profileEntries", out var profileEntryElements) &&
            profileEntryElements.ValueKind == JsonValueKind.Array)
        {
            foreach (var profileEntry in profileEntryElements.EnumerateArray())
            {
                var rect = JsonText.Rect(profileEntry, "rect");

                if (rect is not null)
                {
                    profileEntries.Add(new ProfileEntryInfo(
                        JsonText.String(profileEntry, "profileId"),
                        rect));
                }
            }
        }

        return new ProjectedItem
        {
            ItemId = JsonText.String(element, "itemId"),
            Type = JsonText.String(element, "type"),
            Enabled = JsonText.Bool(element, "enabled"),
            WindowHandling = string.IsNullOrWhiteSpace(handling) ? "single" : handling,
            GeometryControlledByApp = controlled,
            EditableGeometry = editable ?? !controlled,
            GeometryNote = JsonText.NullableString(element, "geometryNote"),
            LayoutMode = JsonText.String(element, "layoutMode"),
            Rect = JsonText.Rect(element, "rect"),
            OperationalRect = JsonText.Rect(element, "operationalRect"),
            Source = JsonText.String(element, "source"),
            ProfileId = JsonText.NullableString(element, "profileId"),
            ProfileMatched = JsonText.Bool(element, "profileMatched"),
            ProfileOverridesRelative = JsonText.Bool(element, "profileOverridesRelative"),
            ProfileEntry = JsonText.Rect(element, "profileEntry"),
            ProfileEntries = profileEntries,
            RelativeLayout = RelativeLayoutInfo.Parse(JsonText.Object(element, "relativeLayout")),
            RelativeStatus = JsonText.String(element, "relativeStatus"),
            RelativeReason = JsonText.NullableString(element, "relativeReason"),
            RelativeMessage = JsonText.NullableString(element, "relativeMessage"),
            RelativeRect = JsonText.Rect(element, "relativeRect"),
            RelativeReachable = JsonText.NullableBool(element, "relativeReachable"),
            FallbackRect = JsonText.Rect(element, "fallbackRect"),
            FallbackReachable = JsonText.NullableBool(element, "fallbackReachable"),
            FallbackUsed = JsonText.Bool(element, "fallbackUsed"),
            ApplyGeometry = JsonText.Bool(element, "applyGeometry"),
            PlacementStatus = JsonText.String(element, "placementStatus"),
            PlacementReason = JsonText.String(element, "placementReason"),
            Reachable = JsonText.NullableBool(element, "reachable"),
            VisibleRatio = JsonText.NullableDouble(element, "visibleRatio"),
            VisibleWidth = JsonText.NullableInt(element, "visibleWidth"),
            VisibleHeight = JsonText.NullableInt(element, "visibleHeight"),
            LaunchKind = JsonText.String(element, "launchKind"),
            LaunchValue = JsonText.String(element, "launchValue"),
            MatchKind = JsonText.String(element, "matchKind"),
            MatchValue = JsonText.String(element, "matchValue"),
            InstanceMode = JsonText.String(element, "instanceMode"),
            ManagedWindowAssignment = JsonText.String(element, "managedWindowAssignment"),
            Path = JsonText.String(element, "path"),
            Command = JsonText.String(element, "command"),
            Args = JsonText.StringArray(element, "args"),
            TabCount = JsonText.Int(element, "tabCount"),
            Tabs = tabs.ToArray(),
            ActiveTabIndex = JsonText.Int(element, "activeTab"),
            ManagedParentId = JsonText.String(element, "managedParentId"),
            ManagedWindowId = JsonText.String(element, "managedWindowId"),
            ManagedWindowName = JsonText.String(element, "managedWindowName"),
            TitleMatchKind = JsonText.String(element, "titleMatchKind"),
            TitleMatchValue = JsonText.String(element, "titleMatchValue")
        };
    }
}

public sealed class ProjectedSet
{
    public string Id { get; init; } = "";
    public bool IsDefault { get; init; }
    public bool ProfileAware { get; init; }
    public ProfileMatchInfo ProfileMatch { get; init; } = new();
    public string? LifecycleRefusal { get; init; }
    public IReadOnlyList<ProjectedItem> Items { get; init; } = Array.Empty<ProjectedItem>();

    public static ProjectedSet Parse(JsonElement element)
    {
        var items = new List<ProjectedItem>();
        if (element.ValueKind == JsonValueKind.Object &&
            element.TryGetProperty("items", out var itemsElement) &&
            itemsElement.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in itemsElement.EnumerateArray())
            {
                items.Add(ProjectedItem.Parse(item));
            }
        }

        return new ProjectedSet
        {
            Id = JsonText.String(element, "id"),
            IsDefault = JsonText.Bool(element, "isDefault"),
            ProfileAware = JsonText.Bool(element, "profileAware"),
            ProfileMatch = ProfileMatchInfo.Parse(JsonText.Object(element, "profileMatch")),
            LifecycleRefusal = JsonText.NullableString(element, "lifecycleRefusal"),
            Items = items
        };
    }
}

public sealed class WarningDetails
{
    public string? SetId { get; init; }
    public string? ItemId { get; init; }
    public string? ProfileId { get; init; }
    public string? Identity { get; init; }
    public string? Instance { get; init; }
    public string? Reason { get; init; }
    public string? RelativeStatus { get; init; }
    public string? PlacementStatus { get; init; }
    public string? PlacementReason { get; init; }

    public string Summary
    {
        get
        {
            var parts = new List<string>();
            if (!string.IsNullOrWhiteSpace(ItemId)) parts.Add($"item {ItemId}");
            if (!string.IsNullOrWhiteSpace(ProfileId)) parts.Add($"profile {ProfileId}");
            if (!string.IsNullOrWhiteSpace(Identity)) parts.Add($"identity {Identity}");
            if (!string.IsNullOrWhiteSpace(Instance)) parts.Add($"instance {Instance}");
            if (!string.IsNullOrWhiteSpace(RelativeStatus)) parts.Add($"relative {RelativeStatus}");
            if (!string.IsNullOrWhiteSpace(PlacementStatus)) parts.Add($"placement {PlacementStatus}");
            return string.Join("; ", parts);
        }
    }

    public static WarningDetails Parse(JsonElement element)
    {
        return new WarningDetails
        {
            SetId = JsonText.NullableString(element, "setId"),
            ItemId = JsonText.NullableString(element, "itemId"),
            ProfileId = JsonText.NullableString(element, "profileId"),
            Identity = JsonText.NullableString(element, "identity"),
            Instance = JsonText.NullableString(element, "instance"),
            Reason = JsonText.NullableString(element, "reason"),
            RelativeStatus = JsonText.NullableString(element, "relativeStatus"),
            PlacementStatus = JsonText.NullableString(element, "placementStatus"),
            PlacementReason = JsonText.NullableString(element, "placementReason")
        };
    }
}

public sealed class WarningInfo
{
    public string Id { get; init; } = "";
    public string Code { get; init; } = "";
    public string Message { get; init; } = "";
    public bool RequiresAcknowledgement { get; init; }
    public WarningDetails Details { get; init; } = new();

    public string Display =>
        $"[{Code}] {Message}" +
        (string.IsNullOrWhiteSpace(Details.Summary) ? "" : $"  ({Details.Summary})");

    public override string ToString() => Display;

    public static WarningInfo Parse(JsonElement element)
    {
        return new WarningInfo
        {
            Id = JsonText.String(element, "id"),
            Code = JsonText.String(element, "code"),
            Message = JsonText.String(element, "message"),
            RequiresAcknowledgement = JsonText.Bool(element, "requiresAcknowledgement"),
            Details = WarningDetails.Parse(JsonText.Object(element, "details"))
        };
    }
}

public sealed class WorkspaceProjection
{
    public string ConfigRevision { get; init; } = "";
    public string SetId { get; init; } = "";
    public ProjectedSet Set { get; init; } = new();
    public TopologyInfo Topology { get; init; } = new();
    public IReadOnlyList<WarningInfo> Warnings { get; init; } = Array.Empty<WarningInfo>();

    public static WorkspaceProjection Parse(JsonElement result, JsonElement warnings)
    {
        var warningList = new List<WarningInfo>();
        if (warnings.ValueKind == JsonValueKind.Array)
        {
            foreach (var warning in warnings.EnumerateArray())
            {
                warningList.Add(WarningInfo.Parse(warning));
            }
        }

        return new WorkspaceProjection
        {
            ConfigRevision = JsonText.String(result, "configRevision"),
            SetId = JsonText.String(result, "setId"),
            Set = ProjectedSet.Parse(JsonText.Object(result, "set")),
            Topology = TopologyInfo.Parse(JsonText.Object(result, "topology")),
            Warnings = warningList
        };
    }
}

public sealed class InspectInfo
{
    public ConfigInfo Config { get; init; } = new();
    public IReadOnlyList<SetInfo> Sets { get; init; } = Array.Empty<SetInfo>();
    public TopologyInfo Topology { get; init; } = new();

    public static InspectInfo Parse(JsonElement result)
    {
        var sets = new List<SetInfo>();
        if (result.ValueKind == JsonValueKind.Object &&
            result.TryGetProperty("sets", out var setsElement) &&
            setsElement.ValueKind == JsonValueKind.Array)
        {
            foreach (var set in setsElement.EnumerateArray())
            {
                sets.Add(SetInfo.Parse(set));
            }
        }

        return new InspectInfo
        {
            Config = ConfigInfo.Parse(JsonText.Object(result, "config")),
            Sets = sets,
            Topology = TopologyInfo.Parse(JsonText.Object(result, "topology"))
        };
    }
}

public sealed record EditorSnapshot(
    BackendHello Hello,
    InspectInfo Inspect,
    WorkspaceProjection Projection,
    string ReadConfigSha256,
    JsonElement Document);

public sealed class DraftErrorInfo
{
    public string Code { get; init; } = "";
    public string Message { get; init; } = "";
    public string? SetId { get; init; }
    public string? ItemId { get; init; }
    public string? Field { get; init; }

    public string Display
    {
        get
        {
            var context = new List<string>();

            if (!string.IsNullOrWhiteSpace(SetId)) context.Add($"set {SetId}");
            if (!string.IsNullOrWhiteSpace(ItemId)) context.Add($"item {ItemId}");
            if (!string.IsNullOrWhiteSpace(Field)) context.Add(Field!);

            return context.Count == 0
                ? $"[{Code}] {Message}"
                : $"[{Code}] {Message}  ({string.Join("; ", context)})";
        }
    }

    public override string ToString() => Display;

    public static DraftErrorInfo Parse(JsonElement element)
    {
        return new DraftErrorInfo
        {
            Code = JsonText.String(element, "code"),
            Message = JsonText.String(element, "message"),
            SetId = JsonText.NullableString(element, "setId"),
            ItemId = JsonText.NullableString(element, "itemId"),
            Field = JsonText.NullableString(element, "field")
        };
    }
}

public sealed class DraftValidationResult
{
    public bool Valid { get; init; }
    public bool SaveEligible { get; init; }
    public IReadOnlyList<DraftErrorInfo> Errors { get; init; } = Array.Empty<DraftErrorInfo>();

    public static DraftValidationResult Parse(JsonElement result)
    {
        var errors = new List<DraftErrorInfo>();

        if (result.ValueKind == JsonValueKind.Object &&
            result.TryGetProperty("errors", out var errorElements) &&
            errorElements.ValueKind == JsonValueKind.Array)
        {
            foreach (var error in errorElements.EnumerateArray())
            {
                errors.Add(DraftErrorInfo.Parse(error));
            }
        }

        return new DraftValidationResult
        {
            Valid = JsonText.Bool(result, "valid"),
            SaveEligible = JsonText.Bool(result, "saveEligible"),
            Errors = errors
        };
    }
}

public sealed class RelativeConversionResult
{
    public string Identity { get; init; } = "";
    public string? Instance { get; init; }
    public string Basis { get; init; } = "";
    public RectInfo BasisRect { get; init; } = new(0, 0, 1, 1);
    public RelativeRectValues Normalized { get; init; } = new(0, 0, 1, 1);
    public RectInfo RoundTripRect { get; init; } = new(0, 0, 1, 1);
    public bool Reachable { get; init; }
    public double? VisibleRatio { get; init; }

    public static RelativeConversionResult Parse(JsonElement result)
    {
        var anchor = JsonText.Object(result, "anchor");
        var basisRect = JsonText.Rect(result, "basisRect") ?? new RectInfo(0, 0, 1, 1);
        var normalized = JsonText.Object(result, "normalized");
        var roundTrip = JsonText.Rect(result, "roundTripRect") ?? new RectInfo(0, 0, 1, 1);

        return new RelativeConversionResult
        {
            Identity = JsonText.String(anchor, "identity"),
            Instance = JsonText.NullableString(anchor, "instance"),
            Basis = JsonText.String(result, "basis"),
            BasisRect = basisRect,
            Normalized = new RelativeRectValues(
                JsonText.Double(normalized, "x"),
                JsonText.Double(normalized, "y"),
                JsonText.Double(normalized, "w"),
                JsonText.Double(normalized, "h")),
            RoundTripRect = roundTrip,
            Reachable = JsonText.Bool(result, "reachable"),
            VisibleRatio = JsonText.NullableDouble(result, "visibleRatio")
        };
    }
}

public sealed class ReloadHotkeysResult
{
    public bool BindingsChanged { get; init; }
    public string BindingsPath { get; init; } = "";
    public bool HotkeysReloaded { get; init; }
    public int? OldPid { get; init; }
    public int? NewPid { get; init; }
    public string Warning { get; init; } = "";
    public string Message { get; init; } = "";

    public static ReloadHotkeysResult Parse(JsonElement element)
    {
        return new ReloadHotkeysResult
        {
            BindingsChanged = JsonText.Bool(element, "bindingsChanged"),
            BindingsPath = JsonText.String(element, "bindingsPath"),
            HotkeysReloaded = JsonText.Bool(element, "hotkeysReloaded"),
            OldPid = JsonText.NullableInt(element, "oldPid"),
            NewPid = JsonText.NullableInt(element, "newPid"),
            Warning = JsonText.String(element, "warning"),
            Message = JsonText.String(element, "message")
        };
    }
}

public sealed class ProfileAdminResult
{
    public bool Saved { get; init; }
    public bool Changed { get; init; }
    public string Action { get; init; } = "";
    public string SetId { get; init; } = "";
    public string ProfileId { get; init; } = "";
    public string NewSha256 { get; init; } = "";
    public string Message { get; init; } = "";

    public static ProfileAdminResult Parse(JsonElement element)
    {
        return new ProfileAdminResult
        {
            Saved = JsonText.Bool(element, "saved"),
            Changed = JsonText.Bool(element, "changed"),
            Action = JsonText.String(element, "action"),
            SetId = JsonText.String(element, "setId"),
            ProfileId = JsonText.String(element, "profileId"),
            NewSha256 = JsonText.String(element, "newSha256"),
            Message = JsonText.String(element, "message")
        };
    }
}

public sealed class LayoutProfileInfo
{
    public string Id { get; init; } = "";
    public IReadOnlyList<string> MonitorTokens { get; init; } = Array.Empty<string>();
    public int OverrideCount { get; init; }
    public bool MatchesCurrent { get; init; }

    public string MonitorText => MonitorTokens.Count == 0
        ? "No monitor tokens"
        : string.Join("  ·  ", MonitorTokens);
}

public sealed class ProfileListResult
{
    public string SetId { get; init; } = "";
    public bool TopologyAvailable { get; init; }
    public string TopologyReason { get; init; } = "";
    public IReadOnlyList<string> TopologyTokens { get; init; } = Array.Empty<string>();
    public string TopologyFingerprint { get; init; } = "";
    public string SelectionStatus { get; init; } = "";
    public string SelectionReason { get; init; } = "";
    public string? MatchedProfileId { get; init; }
    public IReadOnlyList<LayoutProfileInfo> Profiles { get; init; } = Array.Empty<LayoutProfileInfo>();

    public static ProfileListResult Parse(JsonElement element)
    {
        var profiles = new List<LayoutProfileInfo>();
        if (element.ValueKind == JsonValueKind.Object &&
            element.TryGetProperty("profiles", out var profileElements) &&
            profileElements.ValueKind == JsonValueKind.Array)
        {
            foreach (var profile in profileElements.EnumerateArray())
            {
                profiles.Add(new LayoutProfileInfo
                {
                    Id = JsonText.String(profile, "id"),
                    MonitorTokens = JsonText.StringArray(profile, "monitorTokens"),
                    OverrideCount = JsonText.Int(profile, "overrideCount"),
                    MatchesCurrent = JsonText.Bool(profile, "matchesCurrent")
                });
            }
        }

        return new ProfileListResult
        {
            SetId = JsonText.String(element, "setId"),
            TopologyAvailable = JsonText.Bool(element, "topologyAvailable"),
            TopologyReason = JsonText.String(element, "topologyReason"),
            TopologyTokens = JsonText.StringArray(element, "topologyTokens"),
            TopologyFingerprint = JsonText.String(element, "topologyFingerprint"),
            SelectionStatus = JsonText.String(element, "selectionStatus"),
            SelectionReason = JsonText.String(element, "selectionReason"),
            MatchedProfileId = JsonText.NullableString(element, "matchedProfileId"),
            Profiles = profiles
        };
    }
}

public sealed class ItemAdminResult
{
    public bool Saved { get; init; }
    public bool Changed { get; init; }
    public string Action { get; init; } = "";
    public string SetId { get; init; } = "";
    public string ItemId { get; init; } = "";
    public string NewSha256 { get; init; } = "";
    public string Message { get; init; } = "";

    public static ItemAdminResult Parse(JsonElement element)
    {
        return new ItemAdminResult
        {
            Saved = JsonText.Bool(element, "saved"),
            Changed = JsonText.Bool(element, "changed"),
            Action = JsonText.String(element, "action"),
            SetId = JsonText.String(element, "setId"),
            ItemId = JsonText.String(element, "itemId"),
            NewSha256 = JsonText.String(element, "newSha256"),
            Message = JsonText.String(element, "message")
        };
    }
}

public sealed record ShortcutBindingInfo(string Hotkey, string SetId);

public sealed class WorkspaceAdminResult
{
    public bool Saved { get; init; }
    public bool Changed { get; init; }
    public string Action { get; init; } = "";
    public string SetId { get; init; } = "";
    public string NewSha256 { get; init; } = "";
    public string Message { get; init; } = "";
    public bool BindingsChanged { get; init; }
    public bool HotkeysReloaded { get; init; }
    public string BindingsWarning { get; init; } = "";

    public static WorkspaceAdminResult Parse(JsonElement element)
    {
        return new WorkspaceAdminResult
        {
            Saved = JsonText.Bool(element, "saved"),
            Changed = JsonText.Bool(element, "changed"),
            Action = JsonText.String(element, "action"),
            SetId = JsonText.String(element, "setId"),
            NewSha256 = JsonText.String(element, "newSha256"),
            Message = JsonText.String(element, "message"),
            BindingsChanged = JsonText.Bool(element, "bindingsChanged"),
            HotkeysReloaded = JsonText.Bool(element, "hotkeysReloaded"),
            BindingsWarning = JsonText.String(element, "bindingsWarning")
        };
    }
}

public sealed class ShortcutSaveResult
{
    public bool Saved { get; init; }
    public bool Changed { get; init; }
    public string NewSha256 { get; init; } = "";
    public string DefaultHotkey { get; init; } = "";
    public bool BindingsChanged { get; init; }
    public string BindingsPath { get; init; } = "";
    public bool HotkeysReloaded { get; init; }
    public string Warning { get; init; } = "";
    public string Message { get; init; } = "";

    public static ShortcutSaveResult Parse(JsonElement element)
    {
        return new ShortcutSaveResult
        {
            Saved = JsonText.Bool(element, "saved"),
            Changed = JsonText.Bool(element, "changed"),
            NewSha256 = JsonText.String(element, "newSha256"),
            DefaultHotkey = JsonText.String(element, "defaultHotkey"),
            BindingsChanged = JsonText.Bool(element, "bindingsChanged"),
            BindingsPath = JsonText.String(element, "bindingsPath"),
            HotkeysReloaded = JsonText.Bool(element, "hotkeysReloaded"),
            Warning = JsonText.String(element, "warning"),
            Message = JsonText.String(element, "message")
        };
    }
}

public sealed class EditorException : Exception
{
    public EditorException(
        string code,
        string message,
        bool requiresRefresh = false,
        string? details = null,
        Exception? inner = null)
        : base(message, inner)
    {
        Code = code;
        RequiresRefresh = requiresRefresh;
        DetailsText = details;
    }

    public string Code { get; }
    public bool RequiresRefresh { get; }
    public string? DetailsText { get; }
}

public static class JsonText
{
    public static string String(JsonElement element, string name)
    {
        return element.ValueKind == JsonValueKind.Object &&
               element.TryGetProperty(name, out var value) &&
               value.ValueKind == JsonValueKind.String
            ? value.GetString() ?? ""
            : "";
    }

    public static string? NullableString(JsonElement element, string name)
    {
        if (element.ValueKind != JsonValueKind.Object || !element.TryGetProperty(name, out var value))
        {
            return null;
        }

        return value.ValueKind switch
        {
            JsonValueKind.String => value.GetString(),
            JsonValueKind.Null => null,
            _ => null
        };
    }

    public static bool Bool(JsonElement element, string name)
    {
        return element.ValueKind == JsonValueKind.Object &&
               element.TryGetProperty(name, out var value) &&
               value.ValueKind is JsonValueKind.True or JsonValueKind.False &&
               value.GetBoolean();
    }

    public static bool? NullableBool(JsonElement element, string name)
    {
        if (element.ValueKind != JsonValueKind.Object || !element.TryGetProperty(name, out var value))
        {
            return null;
        }

        return value.ValueKind switch
        {
            JsonValueKind.True => true,
            JsonValueKind.False => false,
            _ => null
        };
    }

    public static int Int(JsonElement element, string name)
    {
        return element.ValueKind == JsonValueKind.Object &&
               element.TryGetProperty(name, out var value) &&
               value.ValueKind == JsonValueKind.Number &&
               value.TryGetInt32(out var number)
            ? number
            : 0;
    }

    public static int? NullableInt(JsonElement element, string name)
    {
        if (element.ValueKind != JsonValueKind.Object || !element.TryGetProperty(name, out var value))
        {
            return null;
        }

        return value.ValueKind == JsonValueKind.Number && value.TryGetInt32(out var number)
            ? number
            : null;
    }

    public static long Long(JsonElement element, string name)
    {
        return element.ValueKind == JsonValueKind.Object &&
               element.TryGetProperty(name, out var value) &&
               value.ValueKind == JsonValueKind.Number &&
               value.TryGetInt64(out var number)
            ? number
            : 0;
    }

    public static double Double(JsonElement element, string name)
    {
        return element.ValueKind == JsonValueKind.Object &&
               element.TryGetProperty(name, out var value) &&
               value.ValueKind == JsonValueKind.Number &&
               value.TryGetDouble(out var number)
            ? number
            : 0;
    }

    public static double? NullableDouble(JsonElement element, string name)
    {
        if (element.ValueKind != JsonValueKind.Object || !element.TryGetProperty(name, out var value))
        {
            return null;
        }

        return value.ValueKind == JsonValueKind.Number && value.TryGetDouble(out var number)
            ? number
            : null;
    }

    public static JsonElement Object(JsonElement element, string name)
    {
        return element.ValueKind == JsonValueKind.Object &&
               element.TryGetProperty(name, out var value) &&
               value.ValueKind == JsonValueKind.Object
            ? value
            : default;
    }

    public static RectInfo? Rect(JsonElement element, string name)
    {
        var rect = Object(element, name);
        return rect.ValueKind == JsonValueKind.Object
            ? new RectInfo(Int(rect, "x"), Int(rect, "y"), Int(rect, "w"), Int(rect, "h"))
            : null;
    }

    public static IReadOnlyList<JsonElement> ArrayElements(JsonElement element, string name)
    {
        if (element.ValueKind != JsonValueKind.Object ||
            !element.TryGetProperty(name, out var value) ||
            value.ValueKind != JsonValueKind.Array)
        {
            return new JsonElement[0];
        }

        return value.EnumerateArray().ToArray();
    }

    public static IReadOnlyList<string> StringArray(JsonElement element, string name)
    {
        if (element.ValueKind != JsonValueKind.Object ||
            !element.TryGetProperty(name, out var value) ||
            value.ValueKind != JsonValueKind.Array)
        {
            return Array.Empty<string>();
        }

        var result = new List<string>();
        foreach (var item in value.EnumerateArray())
        {
            if (item.ValueKind == JsonValueKind.String)
            {
                result.Add(item.GetString() ?? "");
            }
        }

        return result;
    }
}
