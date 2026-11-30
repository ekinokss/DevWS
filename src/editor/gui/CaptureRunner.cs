using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.Json;

namespace DevWS.Editor;

public static class WorkspaceScriptLocator
{
    public static string Resolve()
    {
        // Installed layout: <install>\app\editor\DevWS.Editor.exe -> <install>\app\ws.ps1.
        var installed = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", "ws.ps1"));
        if (File.Exists(installed))
        {
            return installed;
        }

        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        for (var depth = 0; depth < 8 && directory is not null; depth++, directory = directory.Parent)
        {
            var candidate = Path.Combine(directory.FullName, "src", "ws.ps1");
            if (File.Exists(candidate))
            {
                return Path.GetFullPath(candidate);
            }
        }

        throw new CaptureCommandException(
            "The DevWS workspace script (ws.ps1) was not found next to the editor or in the repository layout.");
    }
}

public sealed class CaptureRunner
{
    private readonly string _pwshPath;
    private readonly string _workspaceScriptPath;
    private readonly string? _configPath;

    public CaptureRunner(string pwshPath, string workspaceScriptPath, string? configPath)
    {
        _pwshPath = pwshPath;
        _workspaceScriptPath = workspaceScriptPath;
        _configPath = string.IsNullOrWhiteSpace(configPath) ? null : Path.GetFullPath(configPath);
    }

    public async Task<CapturePreviewData> PreviewAsync(CancellationToken cancellationToken = default)
    {
        using var document = await RunAsync("--preview", null, cancellationToken).ConfigureAwait(false);
        return CapturePreviewData.Parse(document.RootElement);
    }

    public async Task<CaptureSaveResult> SaveAsync(object payload, CancellationToken cancellationToken = default)
    {
        var tempPath = Path.Combine(Path.GetTempPath(), $"devws-capture-{Guid.NewGuid():N}.json");
        try
        {
            await File.WriteAllTextAsync(
                tempPath,
                JsonSerializer.Serialize(payload),
                new UTF8Encoding(false),
                cancellationToken).ConfigureAwait(false);

            using var document = await RunAsync("--save", tempPath, cancellationToken).ConfigureAwait(false);
            return CaptureSaveResult.Parse(document.RootElement);
        }
        finally
        {
            try
            {
                if (File.Exists(tempPath))
                {
                    File.Delete(tempPath);
                }
            }
            catch
            {
                // Disposable request input only; never mask the capture result.
            }
        }
    }

    private async Task<JsonDocument> RunAsync(
        string mode,
        string? payloadPath,
        CancellationToken cancellationToken)
    {
        var startInfo = new ProcessStartInfo
        {
            FileName = _pwshPath,
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true,
            StandardOutputEncoding = new UTF8Encoding(false),
            StandardErrorEncoding = new UTF8Encoding(false)
        };

        startInfo.ArgumentList.Add("-NoLogo");
        startInfo.ArgumentList.Add("-NoProfile");
        startInfo.ArgumentList.Add("-NonInteractive");
        startInfo.ArgumentList.Add("-ExecutionPolicy");
        startInfo.ArgumentList.Add("Bypass");
        startInfo.ArgumentList.Add("-File");
        startInfo.ArgumentList.Add(_workspaceScriptPath);
        startInfo.ArgumentList.Add("capture-desktop");
        startInfo.ArgumentList.Add(mode);
        if (!string.IsNullOrWhiteSpace(payloadPath))
        {
            startInfo.ArgumentList.Add("--payload");
            startInfo.ArgumentList.Add(payloadPath);
        }
        startInfo.ArgumentList.Add("--json");

        if (_configPath is not null)
        {
            startInfo.Environment["DEVWS_CONFIG"] = _configPath;
        }
        else
        {
            startInfo.Environment.Remove("DEVWS_CONFIG");
        }

        using var process = new Process { StartInfo = startInfo };
        if (!process.Start())
        {
            throw new CaptureCommandException("The capture process could not be started.");
        }

        var stdoutTask = process.StandardOutput.ReadToEndAsync(cancellationToken);
        var stderrTask = process.StandardError.ReadToEndAsync(cancellationToken);
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeout.CancelAfter(TimeSpan.FromSeconds(90));

        try
        {
            await process.WaitForExitAsync(timeout.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            try
            {
                if (!process.HasExited)
                {
                    process.Kill(entireProcessTree: true);
                }
            }
            catch
            {
            }

            throw new CaptureCommandException("Desktop capture timed out. No workspace was saved.");
        }

        var stdout = (await stdoutTask.ConfigureAwait(false)).Trim();
        var stderr = (await stderrTask.ConfigureAwait(false)).Trim();

        if (string.IsNullOrWhiteSpace(stdout))
        {
            throw new CaptureCommandException(
                string.IsNullOrWhiteSpace(stderr)
                    ? "The capture process returned no result."
                    : stderr);
        }

        JsonDocument document;
        try
        {
            document = JsonDocument.Parse(stdout);
        }
        catch (JsonException ex)
        {
            throw new CaptureCommandException(
                $"The capture process returned invalid JSON: {ex.Message}\n{stderr}".Trim());
        }

        if (document.RootElement.ValueKind == JsonValueKind.Object &&
            document.RootElement.TryGetProperty("ok", out var ok) &&
            ok.ValueKind == JsonValueKind.False)
        {
            var message = "Desktop capture failed.";
            if (document.RootElement.TryGetProperty("error", out var error) &&
                error.ValueKind == JsonValueKind.Object)
            {
                message = JsonText.String(error, "message");
            }
            document.Dispose();
            throw new CaptureCommandException(string.IsNullOrWhiteSpace(message) ? "Desktop capture failed." : message);
        }

        if (process.ExitCode != 0)
        {
            document.Dispose();
            throw new CaptureCommandException(
                string.IsNullOrWhiteSpace(stderr)
                    ? $"The capture process exited with code {process.ExitCode}."
                    : stderr);
        }

        return document;
    }
}
