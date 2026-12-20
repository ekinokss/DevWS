using System.Diagnostics;
using System.Text.Json;

namespace DevWS.Editor;

public sealed record EditorLoadMetrics(
    double HandshakeMs,
    double InspectMs,
    double ReadConfigMs,
    double ProjectMs,
    double TotalMs,
    long ProjectResponseBytes,
    double ProjectParseMs,
    double ProjectModelMs);

public sealed record EditorPreviewMetrics(
    double TransportMs,
    double ParseMs,
    double ModelMs,
    double TotalMs);

public sealed record EditorSaveMetrics(
    double TransportMs,
    double ParseMs,
    double ModelMs,
    double TotalMs);

public sealed class EditorSession : IDisposable
{
    private static readonly Dictionary<string, object?> EmptyParameters = new();
    private readonly BackendClient _client;
    private bool _disposed;

    public EditorSession(BackendClient client)
    {
        _client = client;
    }

    public BackendClient Client => _client;
    public EditorLoadMetrics? LastLoadMetrics { get; private set; }
    public EditorPreviewMetrics? LastPreviewMetrics { get; private set; }
    public EditorSaveMetrics? LastSaveMetrics { get; private set; }

    public async Task<EditorSnapshot> LoadAsync(
        string? setId,
        CancellationToken cancellationToken = default)
    {
        if (_disposed)
        {
            throw new ObjectDisposedException(nameof(EditorSession));
        }

        var total = Stopwatch.StartNew();
        var hello = await _client.ConnectAsync(cancellationToken).ConfigureAwait(false);
        var handshakeMs = _client.LastConnectMs;

        var inspectWatch = Stopwatch.StartNew();
        var inspectResponse = await _client
            .SendAsync("inspect", EmptyParameters, cancellationToken)
            .ConfigureAwait(false);
        inspectWatch.Stop();
        var inspect = InspectInfo.Parse(inspectResponse.Result);

        if (string.IsNullOrWhiteSpace(inspect.Config.Sha256))
        {
            throw new EditorException(
                "protocol-error",
                "The editor backend did not return a configuration revision.");
        }

        var readWatch = Stopwatch.StartNew();
        var readResponse = await _client
            .SendAsync(
                "read-config",
                new Dictionary<string, object?> { ["expectedSha256"] = inspect.Config.Sha256 },
                cancellationToken)
            .ConfigureAwait(false);
        readWatch.Stop();

        var readHash = JsonText.String(readResponse.Result, "sha256");
        if (!string.Equals(readHash, inspect.Config.Sha256, StringComparison.Ordinal))
        {
            throw new EditorException(
                "external-change",
                "The configuration changed while the editor was loading. Refresh to load a consistent revision.",
                requiresRefresh: true,
                details: $"inspect={inspect.Config.Sha256}; read-config={readHash}");
        }

        var document = default(JsonElement);
        if (readResponse.Result.ValueKind == JsonValueKind.Object &&
            readResponse.Result.TryGetProperty("document", out var documentElement))
        {
            document = documentElement.Clone();
        }

        var projectWatch = Stopwatch.StartNew();
        var projectResponse = await ProjectCoreAsync(setId, cancellationToken).ConfigureAwait(false);
        var projectParseMs = _client.LastParseMs;
        var projectResponseBytes = _client.LastResponseBytes;
        var projectModelWatch = Stopwatch.StartNew();
        var projection = WorkspaceProjection.Parse(projectResponse.Result, projectResponse.Warnings);
        projectModelWatch.Stop();
        projectWatch.Stop();

        EnsureConsistent(inspect, projection);

        total.Stop();
        LastLoadMetrics = new EditorLoadMetrics(
            handshakeMs,
            inspectWatch.Elapsed.TotalMilliseconds,
            readWatch.Elapsed.TotalMilliseconds,
            projectWatch.Elapsed.TotalMilliseconds,
            total.Elapsed.TotalMilliseconds,
            projectResponseBytes,
            projectParseMs,
            projectModelWatch.Elapsed.TotalMilliseconds);

        return new EditorSnapshot(hello, inspect, projection, readHash, document);
    }

    public async Task<InspectInfo> InspectAsync(CancellationToken cancellationToken = default)
    {
        if (_disposed)
        {
            throw new ObjectDisposedException(nameof(EditorSession));
        }

        var response = await _client
            .SendAsync("inspect", EmptyParameters, cancellationToken)
            .ConfigureAwait(false);
        var inspect = InspectInfo.Parse(response.Result);

        if (string.IsNullOrWhiteSpace(inspect.Config.Sha256))
        {
            throw new EditorException(
                "protocol-error",
                "The editor backend did not return a configuration revision.");
        }

        return inspect;
    }

    public async Task<DraftValidationResult> ValidateAsync(
        DraftDocument draft,
        CancellationToken cancellationToken = default)
    {
        if (_disposed)
        {
            throw new ObjectDisposedException(nameof(EditorSession));
        }

        draft.EnsureMutationScope();
        var response = await _client
            .SendAsync(
                "validate",
                new Dictionary<string, object?> { ["draft"] = draft.CreateDraftSnapshot() },
                cancellationToken)
            .ConfigureAwait(false);

        return DraftValidationResult.Parse(response.Result);
    }

    public async Task<PreviewResult> PreviewAsync(
        DraftDocument draft,
        string baseSha256,
        string setId,
        string? baseTopologyFingerprint,
        CancellationToken cancellationToken = default)
    {
        if (_disposed)
        {
            throw new ObjectDisposedException(nameof(EditorSession));
        }

        draft.EnsureMutationScope();
        var parameters = new Dictionary<string, object?>
        {
            ["draft"] = draft.CreateDraftSnapshot(),
            ["baseSha256"] = baseSha256,
            ["setId"] = setId
        };

        if (!string.IsNullOrWhiteSpace(baseTopologyFingerprint))
        {
            parameters["baseTopologyFingerprint"] = baseTopologyFingerprint;
        }

        var totalWatch = Stopwatch.StartNew();
        var response = await _client
            .SendAsync("preview", parameters, cancellationToken)
            .ConfigureAwait(false);
        var transportMs = _client.LastReadMs;
        var parseMs = _client.LastParseMs;
        var modelWatch = Stopwatch.StartNew();
        var result = PreviewResult.Parse(response.Result, response.Warnings);
        modelWatch.Stop();
        totalWatch.Stop();
        LastPreviewMetrics = new EditorPreviewMetrics(
            transportMs,
            parseMs,
            modelWatch.Elapsed.TotalMilliseconds,
            totalWatch.Elapsed.TotalMilliseconds);

        return result;
    }

    public async Task<SaveResult> SaveAsync(
        DraftDocument draft,
        string baseSha256,
        string setId,
        string? topologyFingerprint,
        string? reviewToken,
        CancellationToken cancellationToken = default)
    {
        if (_disposed)
        {
            throw new ObjectDisposedException(nameof(EditorSession));
        }

        draft.EnsureMutationScope();
        var parameters = new Dictionary<string, object?>
        {
            ["draft"] = draft.CreateDraftSnapshot(),
            ["baseSha256"] = baseSha256,
            ["setId"] = setId,
            ["confirm"] = true,
            ["reviewToken"] = reviewToken
        };

        if (!string.IsNullOrWhiteSpace(topologyFingerprint))
        {
            parameters["topologyFingerprint"] = topologyFingerprint;
        }

        var totalWatch = Stopwatch.StartNew();
        var response = await _client
            .SendSaveAsync(parameters, cancellationToken)
            .ConfigureAwait(false);
        var transportMs = _client.LastReadMs;
        var parseMs = _client.LastParseMs;
        var modelWatch = Stopwatch.StartNew();
        var result = SaveResult.Parse(response.Result);
        modelWatch.Stop();
        totalWatch.Stop();
        LastSaveMetrics = new EditorSaveMetrics(
            transportMs,
            parseMs,
            modelWatch.Elapsed.TotalMilliseconds,
            totalWatch.Elapsed.TotalMilliseconds);

        return result;
    }

    public async Task<ReloadHotkeysResult> ReloadHotkeysAsync(CancellationToken cancellationToken = default)
    {
        var response = await _client
            .SendAsync("reload-hotkeys", EmptyParameters, cancellationToken)
            .ConfigureAwait(false);

        return ReloadHotkeysResult.Parse(response.Result);
    }

    public async Task<ProfileListResult> GetProfilesAsync(
        string setId,
        string baseSha256,
        CancellationToken cancellationToken = default)
    {
        var response = await _client
            .SendAsync(
                "profile-admin",
                new Dictionary<string, object?>
                {
                    ["action"] = "list",
                    ["setId"] = setId,
                    ["expectedSha256"] = baseSha256
                },
                cancellationToken)
            .ConfigureAwait(false);

        return ProfileListResult.Parse(response.Result);
    }

    public async Task<ProfileAdminResult> ManageProfileAsync(
        string action,
        string setId,
        string? profileId,
        string? newId,
        string? itemId,
        object? rect,
        string baseSha256,
        CancellationToken cancellationToken = default)
    {
        var parameters = new Dictionary<string, object?>
        {
            ["action"] = action,
            ["setId"] = setId,
            ["expectedSha256"] = baseSha256
        };

        if (!string.IsNullOrWhiteSpace(profileId)) parameters["profileId"] = profileId;
        if (!string.IsNullOrWhiteSpace(newId)) parameters["newId"] = newId;
        if (!string.IsNullOrWhiteSpace(itemId)) parameters["itemId"] = itemId;
        if (rect is not null) parameters["rect"] = rect;

        var response = await _client
            .SendMutationAsync("profile-admin", parameters, cancellationToken)
            .ConfigureAwait(false);

        return ProfileAdminResult.Parse(response.Result);
    }

    public async Task<ItemAdminResult> SaveAppSettingsAsync(
        string setId,
        string itemId,
        string launchKind,
        string launchValue,
        IReadOnlyList<string> launchArgs,
        string matchKind,
        string matchValue,
        string instanceMode,
        string windowHandling,
        string baseSha256,
        CancellationToken cancellationToken = default)
    {
        return await SaveAppSettingsAsync(
            setId,
            itemId,
            launchKind,
            launchValue,
            launchArgs,
            matchKind,
            matchValue,
            instanceMode,
            windowHandling,
            "",
            baseSha256,
            cancellationToken).ConfigureAwait(false);
    }

    public async Task<ItemAdminResult> SaveAppSettingsAsync(
        string setId,
        string itemId,
        string launchKind,
        string launchValue,
        IReadOnlyList<string> launchArgs,
        string matchKind,
        string matchValue,
        string instanceMode,
        string windowHandling,
        string managedWindowAssignment,
        string baseSha256,
        CancellationToken cancellationToken = default)
    {
        if (_disposed)
        {
            throw new ObjectDisposedException(nameof(EditorSession));
        }

        var parameters = new Dictionary<string, object?>
        {
            ["setId"] = setId,
            ["itemId"] = itemId,
            ["launchKind"] = launchKind,
            ["launchValue"] = launchValue,
            ["launchArgs"] = launchArgs.ToArray(),
            ["matchKind"] = matchKind,
            ["matchValue"] = matchValue,
            ["instanceMode"] = instanceMode,
            ["windowHandling"] = windowHandling,
            ["expectedSha256"] = baseSha256
        };

        if (!string.IsNullOrWhiteSpace(managedWindowAssignment))
        {
            parameters["managedWindowAssignment"] = managedWindowAssignment;
        }

        var response = await _client
            .SendMutationAsync("app-settings", parameters, cancellationToken)
            .ConfigureAwait(false);

        return ItemAdminResult.Parse(response.Result);
    }

    public async Task<ItemAdminResult> ManageItemAsync(
        string action,
        string setId,
        string? itemId,
        string? newId,
        object? terminal,
        object? app,
        bool? enabled,
        string baseSha256,
        CancellationToken cancellationToken = default)
    {
        if (_disposed)
        {
            throw new ObjectDisposedException(nameof(EditorSession));
        }

        var parameters = new Dictionary<string, object?>
        {
            ["action"] = action,
            ["setId"] = setId,
            ["expectedSha256"] = baseSha256
        };

        if (!string.IsNullOrWhiteSpace(itemId))
        {
            parameters["itemId"] = itemId;
        }

        if (!string.IsNullOrWhiteSpace(newId))
        {
            parameters["newId"] = newId;
        }

        if (terminal is not null)
        {
            parameters["terminal"] = terminal;
        }

        if (app is not null)
        {
            parameters["app"] = app;
        }

        if (enabled is not null)
        {
            parameters["enabled"] = enabled.Value;
        }

        var response = await _client
            .SendMutationAsync("item-admin", parameters, cancellationToken)
            .ConfigureAwait(false);

        return ItemAdminResult.Parse(response.Result);
    }

    public async Task<WorkspaceAdminResult> ManageSetAsync(
        string action,
        string? setId,
        string? newId,
        string baseSha256,
        string? replacementDefault = null,
        bool removeBindings = false,
        CancellationToken cancellationToken = default)
    {
        if (_disposed)
        {
            throw new ObjectDisposedException(nameof(EditorSession));
        }

        var parameters = new Dictionary<string, object?>
        {
            ["action"] = action,
            ["expectedSha256"] = baseSha256
        };

        if (!string.IsNullOrWhiteSpace(setId))
        {
            parameters["setId"] = setId;
        }

        if (!string.IsNullOrWhiteSpace(newId))
        {
            parameters["newId"] = newId;
        }

        if (!string.IsNullOrWhiteSpace(replacementDefault))
        {
            parameters["replacementDefault"] = replacementDefault;
        }

        if (removeBindings)
        {
            parameters["removeBindings"] = true;
        }

        var response = await _client
            .SendMutationAsync("set-admin", parameters, cancellationToken)
            .ConfigureAwait(false);

        return WorkspaceAdminResult.Parse(response.Result);
    }

    public async Task<ShortcutSaveResult> SaveShortcutsAsync(
        IReadOnlyList<ShortcutBindingInfo> bindings,
        string defaultHotkey,
        string baseSha256,
        CancellationToken cancellationToken = default)
    {
        if (_disposed)
        {
            throw new ObjectDisposedException(nameof(EditorSession));
        }

        var parameters = new Dictionary<string, object?>
        {
            ["bindings"] = bindings
                .Select(binding => new { hotkey = binding.Hotkey, setId = binding.SetId })
                .ToArray(),
            ["defaultHotkey"] = defaultHotkey,
            ["expectedSha256"] = baseSha256
        };

        var response = await _client
            .SendMutationAsync("shortcuts", parameters, cancellationToken)
            .ConfigureAwait(false);

        return ShortcutSaveResult.Parse(response.Result);
    }

    public async Task<RelativeConversionResult> ConvertAsync(
        RectInfo rect,
        RelativeAnchorInfo anchor,
        string basis,
        string? topologyFingerprint,
        CancellationToken cancellationToken = default)
    {
        if (_disposed)
        {
            throw new ObjectDisposedException(nameof(EditorSession));
        }

        var parameters = new Dictionary<string, object?>
        {
            ["rect"] = new Dictionary<string, object?>
            {
                ["x"] = rect.X,
                ["y"] = rect.Y,
                ["w"] = rect.W,
                ["h"] = rect.H
            },
            ["anchor"] = BuildAnchorParameter(anchor),
            ["basis"] = basis
        };

        if (!string.IsNullOrWhiteSpace(topologyFingerprint))
        {
            parameters["topologyFingerprint"] = topologyFingerprint;
        }

        var response = await _client
            .SendAsync("convert", parameters, cancellationToken)
            .ConfigureAwait(false);

        return RelativeConversionResult.Parse(response.Result);
    }

    public async Task<RelativeConversionResult> SelectAnchorAndConvertAsync(
        RectInfo rect,
        string basis,
        string? topologyFingerprint,
        CancellationToken cancellationToken = default)
    {
        if (_disposed)
        {
            throw new ObjectDisposedException(nameof(EditorSession));
        }

        var parameters = new Dictionary<string, object?>
        {
            ["rect"] = new Dictionary<string, object?>
            {
                ["x"] = rect.X,
                ["y"] = rect.Y,
                ["w"] = rect.W,
                ["h"] = rect.H
            },
            ["selectAnchor"] = true,
            ["basis"] = basis
        };

        if (!string.IsNullOrWhiteSpace(topologyFingerprint))
        {
            parameters["topologyFingerprint"] = topologyFingerprint;
        }

        var response = await _client
            .SendAsync("convert", parameters, cancellationToken)
            .ConfigureAwait(false);

        return RelativeConversionResult.Parse(response.Result);
    }

    private static Dictionary<string, object?> BuildAnchorParameter(RelativeAnchorInfo anchor)
    {
        var parameter = new Dictionary<string, object?>
        {
            ["identity"] = anchor.Identity
        };

        if (!string.IsNullOrWhiteSpace(anchor.Instance))
        {
            parameter["instance"] = anchor.Instance;
        }

        return parameter;
    }

    public async Task<WorkspaceProjection> ProjectAsync(
        string setId,
        string expectedRevision,
        string? expectedFingerprint,
        CancellationToken cancellationToken = default)
    {
        if (_disposed)
        {
            throw new ObjectDisposedException(nameof(EditorSession));
        }

        if (string.IsNullOrWhiteSpace(setId))
        {
            throw new EditorException("set-not-found", "A workspace set id is required.");
        }

        var response = await _client
            .SendAsync(
                "project",
                new Dictionary<string, object?> { ["setId"] = setId },
                cancellationToken)
            .ConfigureAwait(false);
        var projection = WorkspaceProjection.Parse(response.Result, response.Warnings);

        if (!string.Equals(projection.ConfigRevision, expectedRevision, StringComparison.Ordinal))
        {
            throw new EditorException(
                "external-change",
                "The configuration changed before the selected set could be projected. Refresh to load a consistent revision.",
                requiresRefresh: true,
                details: $"expected={expectedRevision}; actual={projection.ConfigRevision}");
        }

        if (!string.Equals(
                projection.Topology.Fingerprint ?? "",
                expectedFingerprint ?? "",
                StringComparison.Ordinal))
        {
            throw new EditorException(
                "topology-changed",
                "The monitor topology changed before the selected set could be projected. Refresh to load a consistent topology.",
                requiresRefresh: true,
                details: $"expected={expectedFingerprint ?? "<none>"}; actual={projection.Topology.Fingerprint ?? "<none>"}");
        }

        return projection;
    }

    private Task<BackendResponse> ProjectCoreAsync(string? setId, CancellationToken cancellationToken)
    {
        var parameters = string.IsNullOrWhiteSpace(setId)
            ? EmptyParameters
            : new Dictionary<string, object?> { ["setId"] = setId };
        return _client.SendAsync("project", parameters, cancellationToken);
    }

    private static void EnsureConsistent(InspectInfo inspect, WorkspaceProjection projection)
    {
        if (!string.Equals(projection.ConfigRevision, inspect.Config.Sha256, StringComparison.Ordinal))
        {
            throw new EditorException(
                "external-change",
                "The configuration changed between inspect and project. Refresh to load a consistent revision.",
                requiresRefresh: true,
                details: $"inspect={inspect.Config.Sha256}; project={projection.ConfigRevision}");
        }

        if (!string.Equals(
                inspect.Topology.Fingerprint,
                projection.Topology.Fingerprint,
                StringComparison.Ordinal))
        {
            throw new EditorException(
                "topology-changed",
                "The monitor topology changed between inspect and project. Refresh to load a consistent topology.",
                requiresRefresh: true,
                details: $"inspect={inspect.Topology.Fingerprint ?? "<none>"}; project={projection.Topology.Fingerprint ?? "<none>"}");
        }
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
        _client.Dispose();
    }
}
